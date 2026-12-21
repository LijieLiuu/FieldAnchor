import AVFoundation
import Foundation
import VideoToolbox

/// Read-only spatial video. Its presentation times are independent of
/// the active take, synthetic camera and reconstruction clock.
struct ExternalStereoMovie: Sendable {
    /// Select the decode path once, before reading any pictures. A broken
    /// stereo stream must never be reinterpreted as a successful mono read.
    enum ViewPolicy: Sendable {
        case stereo, available, baseOnly

        func usesStereo(supported: Bool) throws -> Bool {
            switch self {
            case .stereo:
                guard supported else { throw Problem.decoder }
                return true
            case .available: return supported
            case .baseOnly: return false
            }
        }
    }

    enum Problem: String, LocalizedError {
        case file = "Choose a local, self-contained MOV up to 180 MiB."
        case changed = "The movie changed during inspection. Open it again."
        case profile = "Choose one calibrated spatial MV-HEVC video track with two eyes and a rectilinear projection."
        case reserved = "This movie uses the FieldAnchor format. Open the original movie with its intact pose data."
        case raster = "Inspection needs uncropped, upright, square-pixel views up to 1,920 pixels per side and 2,073,600 pixels per eye."
        case color = "Inspection supports SDR video with BT.709 color tags."
        case timing = "Choose a movie up to 60 seconds and 3,600 images per eye with increasing presentation times starting at zero."
        case edit = "Inspection supports one continuous video segment at its original speed."
        case lead = "The first frame could not be decoded. Try the original untrimmed movie."
        case reordering = "Inspection supports at most 16 pictures that display before a sync picture but decode after it."
        case decoder = "A stereo MV-HEVC decoder is required to inspect both eyes."
        case frame = "Both eyes could not be decoded at the selected movie timestamp."
        case baseFrame = "The base video frame could not be decoded at the selected timestamp."
        var errorDescription: String? { rawValue }
    }

    let timestamps: [CMTime]
    let duration: CMTime
    let width: Int
    let height: Int
    let baselineMeters: Double
    let horizontalFOVDegrees: Double
    let adjustment: Double
    let stereoEnabled: Bool
    private let file: ScopedFile
    private let stamp: FileStamp
    private let layerIDs: [Int64]
    private let readStarts: [Int]

    /// Keep the original scoped asset alive and also reject detectable file
    /// edits between indexing and a later scrub. This is not authentication.
    private struct FileStamp: Equatable, Sendable {
        let bytes: Int
        let modified: Date?
        let number: UInt64?

        init(_ url: URL) throws {
            guard url.isLocalStudioFile, url.pathExtension.lowercased() == "mov" else { throw Problem.file }
            let info = try FileManager.default.attributesOfItem(atPath: url.path)
            guard info[.type] as? FileAttributeType == .typeRegular, let size = info[.size] as? Int,
                  (1...TakeMovie.maximumFileBytes).contains(size) else { throw Problem.file }
            bytes = size
            modified = info[.modificationDate] as? Date
            number = (info[.systemFileNumber] as? NSNumber)?.uint64Value
        }
    }

    /// A FieldAnchor marker always belongs to the strict take reader, even
    /// with a missing value, malformed JSON or a future version suffix.
    private static func reserved(_ metadata: [AVMetadataItem]) -> Bool {
        metadata.contains { item in
            let key = ((item.key as? String ?? "") + (item.identifier?.rawValue ?? "")).lowercased()
            return key.contains("fieldanchor") || key.contains("spatial-take")
        }
    }

    /// Route before opening the take. Never reinterpret a failed take decode
    /// as external media. Opening a candidate still requires full preflight.
    @available(macOS 26, visionOS 26, *)
    static func recognizes(_ file: ScopedFile) async throws -> Bool {
        try Task.checkCancellation()
        guard let asset = file.movieAsset, asset.referenceRestrictions.contains(.forbidAll) else { throw Problem.file }
        _ = try FileStamp(file.url)
        guard !reserved(try await asset.load(.metadata)) else { return false }
        try Task.checkCancellation()
        let options = await AVAssetPlaybackAssistant(asset: asset).playbackConfigurationOptions
        // A plain movie is neither a take nor inspectable. Only an explicit
        // marker should supersede another window's pending take.
        guard options.contains(.stereoMultiviewVideo) else { throw Problem.profile }
        return true
    }

    /// Map each eye to its declared layer, independently of storage order.
    /// Validate both the format declaration and the tags on every decoded pair.
    struct Layout {
        let leftIndex: Int
        let rightIndex: Int
        let layerIDs: [Int64]

        init?(_ groups: [[CMTag]]) {
            guard groups.count == 2 else { return nil }
            var left: Int?, right: Int?
            var ids: [Int64] = []
            for (index, tags) in groups.enumerated() {
                let eyes = tags.filter { $0.rawCategory == CMTag.stereoView(.leftEye).rawCategory }
                let layers = tags.filter { $0.rawCategory == CMTag.videoLayerID(0).rawCategory }
                guard eyes.count == 1, layers.count == 1,
                      let layer = layers[0].value(onlyIfMatching: .videoLayerID),
                      (0...63).contains(layer) else { return nil }
                if eyes[0] == .stereoView(.leftEye) { left = index }
                if eyes[0] == .stereoView(.rightEye) { right = index }
                ids.append(layer)
            }
            guard let left, let right, ids[left] != ids[right] else { return nil }
            leftIndex = left
            rightIndex = right
            layerIDs = [ids[left], ids[right]]
        }
    }

    /// Keep native times in presentation order. Only the half-open visible
    /// range is seekable, but an edit can leave a required reference picture
    /// just beyond its end. Inspect at most one reorder window of post-roll.
    struct SampleIndex {
        private static let window = 16
        private let end: CMTime
        private var previous: CMTime?
        private var decode: [CMTime] = []
        private(set) var times: [CMTime] = []
        private(set) var starts: [Int] = []

        init(end: CMTime) throws {
            guard end.isNumeric, end.epoch == 0, end > .zero, end <= CMTime(value: 60, timescale: 1)
            else { throw Problem.timing }
            self.end = end
        }

        /// Returns whether another sample table entry might be needed.
        mutating func append(pts: CMTime, dts: CMTime, sync: Bool) throws -> Bool {
            guard pts.isNumeric, pts.epoch == 0, previous.map({ pts > $0 }) ?? (pts == .zero)
            else { throw Problem.timing }
            previous = pts
            let index = decode.count
            if pts < end {
                guard times.count < 3_600 else { throw Problem.timing }
                times.append(pts)
                starts.append(index)
            }

            // An open GOP sync picture may decode before pictures displayed
            // just ahead of it. A direct read of one such picture can return
            // no image. Start one picture earlier and discard the pre-roll.
            if sync && dts.isNumeric {
                var first = index
                while first > 0, decode[first - 1].isNumeric, decode[first - 1] > dts {
                    first -= 1
                    guard index - first <= Self.window else { throw Problem.reordering }
                }
                if first < starts.count {
                    for i in first..<min(index, starts.count) { starts[i] = max(0, first - 1) }
                }
            }
            decode.append(dts)
            return pts < end || (!sync && decode.count - times.count < Self.window)
        }
    }

    /// AVSampleCursor addresses media time. AVAssetReader emits pictures
    /// in the edited timeline. Clip only the first picture crossing the
    /// visible start and map all subsequent PTS by the same exact offset.
    private static func index(_ track: AVAssetTrack, range: CMTimeRange) async throws -> (SampleIndex, CMTime) {
        try Task.checkCancellation()
        var result = try SampleIndex(end: range.duration)
        let segments = try await track.load(.segments)
        try Task.checkCancellation()
        guard segments.count == 1, let segment = segments.first, !segment.isEmpty,
              segment.timeMapping.target == range, segment.timeMapping.source.duration == range.duration
        else { throw Problem.edit }
        let source = segment.timeMapping.source.start
        guard source.isNumeric, source.epoch == 0, source >= .zero,
              let cursor = track.makeSampleCursor(presentationTimeStamp: source) else { throw Problem.timing }
        let first = cursor.presentationTimeStamp
        guard first.isNumeric, first.epoch == 0, first >= .zero, first <= source else { throw Problem.timing }
        if cursor.stepInPresentationOrder(byCount: -1) == -1 {
            guard cursor.presentationTimeStamp < first, cursor.stepInPresentationOrder(byCount: 1) == 1,
                  cursor.presentationTimeStamp == first else { throw Problem.timing }
        }
        repeat {
            try Task.checkCancellation()
            let raw = cursor.presentationTimeStamp
            guard raw.isNumeric, raw.epoch == 0 else { throw Problem.timing }
            let pts = raw < source ? CMTime(value: 0, timescale: source.timescale) : raw - source
            let more = try result.append(pts: pts, dts: cursor.decodeTimeStamp,
                                         sync: cursor.currentSampleSyncInfo.sampleIsFullSync.boolValue)
            if !more { break }
        } while cursor.stepInPresentationOrder(byCount: 1) == 1
        return (result, source - first)
    }

    @available(macOS 26, visionOS 26, *)
    static func open(_ file: ScopedFile, policy: ViewPolicy = .stereo) async throws -> Self {
        try Task.checkCancellation()
        guard let asset = file.movieAsset, asset.referenceRestrictions.contains(.forbidAll) else { throw Problem.file }
        let stamp = try FileStamp(file.url)
        guard !reserved(try await asset.load(.metadata)) else { throw Problem.reserved }
        try Task.checkCancellation()
        let options = await AVAssetPlaybackAssistant(asset: asset).playbackConfigurationOptions
        let tracks = try await asset.loadTracks(withMediaType: .video)
        guard options.contains(.spatialVideo), options.contains(.stereoMultiviewVideo),
              !options.contains(.nonRectilinearProjection), tracks.count == 1, let track = tracks.first,
              try await track.load(.isSelfContained), try await asset.load(.isReadable) else { throw Problem.profile }
        guard !reserved(try await track.load(.metadata)) else { throw Problem.reserved }
        let formats = try await track.load(.formatDescriptions)
        guard formats.count == 1, let format = formats.first, format.mediaSubType == .hevc,
              let tags = format.tagCollections, let layout = Layout(tags) else { throw Problem.profile }
        let width = Int(format.dimensions.width), height = Int(format.dimensions.height)
        let size = CGSize(width: width, height: height)
        guard (320...1920).contains(width), (180...1920).contains(height), width * height <= 1920 * 1080,
              format.cleanAperture(originIsAtTopLeft: true) == CGRect(origin: .zero, size: size),
              format.presentationDimensions(usePixelAspectRatio: true, useCleanAperture: false) == size,
              try await track.load(.naturalSize) == size, try await track.load(.preferredTransform).isIdentity
        else { throw Problem.raster }
        guard try await !track.load(.mediaCharacteristics).contains(.containsHDRVideo),
              let info = CMFormatDescriptionGetExtensions(format) as? [String: Any],
              info[kCMFormatDescriptionExtension_ColorPrimaries as String] as? String == AVVideoColorPrimaries_ITU_R_709_2,
              info[kCMFormatDescriptionExtension_TransferFunction as String] as? String == AVVideoTransferFunction_ITU_R_709_2,
              info[kCMFormatDescriptionExtension_YCbCrMatrix as String] as? String == AVVideoYCbCrMatrix_ITU_R_709_2
        else { throw Problem.color }
        let config = AVSpatialVideoConfiguration(formatDescription: format)
        guard let baseline = config.cameraSystemBaseline, baseline > 0,
              let fov = config.horizontalFieldOfView, (1..<180_000).contains(fov),
              let shift = config.disparityAdjustment, abs(Int64(shift)) < 10_000 else { throw Problem.profile }
        let range = try await track.load(.timeRange)
        let total = try await asset.load(.duration)
        guard total.isNumeric, total.epoch == 0, total <= CMTime(value: 60, timescale: 1),
              range.start == .zero, range.duration <= total else { throw Problem.timing }
        let (samples, clippedHead) = try await index(track, range: range)

        // Also reserve our exact renderer profile when a tool stripped the
        // metadata entirely. A coincidentally identical rig is unsupported.
        let closest = StageCamera(focus: .zero, distance: StageCamera.minimumDistance)
        if baseline == 12_000, fov == 54_000, (1...Int64(closest.disparityAdjustment)).contains(Int64(shift)),
           width * 9 == height * 16, layout.layerIDs == [0, 1] {
            // A leading trim can shorten the first interval. Recognize both
            // the displayed grid and the original grid before clipping.
            func matchesGrid(_ offset: CMTime) -> Bool {
                samples.times.indices.dropFirst().allSatisfy { i in
                    samples.times[i] + offset == CMTime(value: Int64(i), timescale: MovieFrameTime.fps)
                }
            }
            if matchesGrid(.zero) || matchesGrid(clippedHead) { throw Problem.reserved }
        }
        let stereo = try policy.usesStereo(supported: VTIsStereoMVHEVCDecodeSupported())
        guard try FileStamp(file.url) == stamp else { throw Problem.changed }
        let movie = Self(timestamps: samples.times, duration: range.duration, width: width, height: height,
                         baselineMeters: Double(baseline) / 1_000_000, horizontalFOVDegrees: Double(fov) / 1_000,
                         adjustment: Double(shift) / 10_000, stereoEnabled: stereo,
                         file: file, stamp: stamp, layerIDs: layout.layerIDs, readStarts: samples.starts)
        // A passthrough cut can leave pictures before its first decodable
        // sync point. Reject an empty lead instead of shifting pair numbers.
        do { _ = try await movie.pictures(0) }
        catch Problem.frame, Problem.baseFrame {
            try Task.checkCancellation()
            throw Problem.lead
        }
        return movie
    }

    /// Reuse the scoped asset that supplied this index. A second asset
    /// created from the path could resolve to a different movie.
    func validatedFile() async throws -> ScopedFile {
        try Task.checkCancellation()
        guard try FileStamp(file.url) == stamp else { throw Problem.changed }
        try Task.checkCancellation()
        return file
    }

    @available(macOS 26, visionOS 26, *)
    private enum Pictures: Sendable {
        case eyes(CVReadOnlyPixelBuffer, CVReadOnlyPixelBuffer)
        case base(CVReadOnlyPixelBuffer)
    }

    @available(macOS 26, visionOS 26, *)
    private func pictures(_ index: Int) async throws -> Pictures {
        try Task.checkCancellation()
        let invalid = stereoEnabled ? Problem.frame : Problem.baseFrame
        guard timestamps.indices.contains(index) else { throw invalid }
        let source = try await validatedFile()
        guard let asset = source.movieAsset,
              let track = try await asset.loadTracks(withMediaType: .video).first else { throw Problem.changed }
        let reader = try AVAssetReader(asset: asset)
        let end = index + 1 == timestamps.count ? duration : timestamps[index + 1]
        let start = readStarts[index]
        reader.timeRange = CMTimeRange(start: timestamps[start], end: end)
        var settings: [String: Any] = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
        if stereoEnabled {
            settings[AVVideoDecompressionPropertiesKey] = [
                kVTDecompressionPropertyKey_RequestedMVHEVCVideoLayerIDs as String: layerIDs
            ]
        }
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: settings)
        let provider = reader.outputProvider(for: output)
        try Task.checkCancellation()
        try reader.start()
        // AVAssetReader is non-Sendable. Stop it on this path after next()
        // returns, without racing a cancellation handler against its read.
        defer { if reader.status == .reading { reader.cancelReading() } }
        for prior in start..<index {
            try Task.checkCancellation()
            guard try await provider.next()?.presentationTimeStamp == timestamps[prior] else { throw invalid }
        }
        try Task.checkCancellation()
        guard let sample = try await provider.next(), sample.presentationTimeStamp == timestamps[index]
        else { throw invalid }
        let images: Pictures
        switch sample.content {
        case let .taggedBuffers(buffers) where stereoEnabled:
            guard let views = Layout(buffers.map(\.tags)), views.layerIDs == layerIDs,
                  case let .pixelBuffer(left) = buffers[views.leftIndex].content,
                  case let .pixelBuffer(right) = buffers[views.rightIndex].content else { throw invalid }
            images = .eyes(left, right)
        case let .pixelBuffer(base) where !stereoEnabled:
            images = .base(base)
        default: throw invalid
        }
        try Task.checkCancellation()
        guard try await provider.next() == nil, reader.status == .completed else { throw invalid }
        try Task.checkCancellation()
        guard try FileStamp(file.url) == stamp else { throw Problem.changed }
        return images
    }

    /// A timing comparison needs only one consistent view. An untagged
    /// base-layer buffer carries no trustworthy left/right identification.
    @available(macOS 26, visionOS 26, *)
    func timingImage(_ index: Int) async throws -> CGImage {
        let image: CVReadOnlyPixelBuffer
        switch try await pictures(index) {
        case let .eyes(left, _): image = left
        case let .base(base): image = base
        }
        do {
            return try autoreleasepool {
                try StereoMovieFrame.image(image, width: width, height: height)
            }
        } catch StereoMovieFrame.Problem.frame {
            throw stereoEnabled ? Problem.frame : Problem.baseFrame
        }
    }

    @available(macOS 26, visionOS 26, *)
    func leftImage(_ index: Int) async throws -> CGImage {
        guard stereoEnabled else { throw Problem.decoder }
        return try await timingImage(index)
    }

    @available(macOS 26, visionOS 26, *)
    func decode(_ index: Int) async throws -> StereoInspection {
        guard stereoEnabled, case let .eyes(leftBuffer, rightBuffer) = try await pictures(index)
        else { throw Problem.decoder }
        return try autoreleasepool {
            let left = try StereoMovieFrame.image(leftBuffer, width: width, height: height)
            let right = try StereoMovieFrame.image(rightBuffer, width: width, height: height)
            let coverage = try StereoInspection.matchCoverage(left: left, right: right)
            try Task.checkCancellation()
            return StereoInspection(left: left, right: right, coverage: coverage,
                focalPixels: Double(width) / (2 * tan(horizontalFOVDegrees * .pi / 360)),
                baselineMeters: baselineMeters, adjustment: adjustment, isExternal: true)
        }
    }
}

/// A counterfactual diagnostic, never a source of timestamps for playback.
/// Compare frame number i with i/30, then ask which frame a constant-rate
/// lookup would request at the real PTS. These are different questions.
struct StereoCadence: Sendable {
    let offsetMilliseconds: [Double]
    let peakIndex: Int

    init(times: [CMTime]) {
        // ExternalStereoMovie validates increasing nonnegative timestamps,
        // a 60 s duration and no more than 3600 pairs. Subtract as integers
        // before converting to Double so an exact grid reports zero drift.
        var offsets = [Double]()
        var peak = 0
        offsets.reserveCapacity(times.count)
        for (i, t) in times.enumerated() {
            let delta = 30 * t.value - Int64(i) * Int64(t.timescale)
            offsets.append(Double(delta) / (30 * Double(t.timescale)) * 1_000)
            if abs(offsets[i]) > abs(offsets[peak]) { peak = i }
        }
        offsetMilliseconds = offsets
        peakIndex = peak
    }

    /// Selection uses floor at the query, including an exact frame start.
    /// Do not clamp a request past the end to an unrelated last picture.
    static func assumedIndex(at pts: CMTime, count: Int) -> Int? {
        guard pts.isNumeric, pts.epoch == 0, pts >= .zero,
              pts <= CMTime(value: 60, timescale: 1) else { return nil }
        let candidate = Int(pts.convertScale(30, method: .roundTowardZero).value)
        return (0..<count).contains(candidate) ? candidate : nil
    }
}
