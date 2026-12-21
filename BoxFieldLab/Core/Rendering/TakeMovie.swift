import AVFoundation
import Foundation
import VideoToolbox

extension URL {
    /// Limit app file reads to local file URLs. A Files provider can still
    /// synchronize a user-selected local item through its own storage service.
    var isLocalStudioFile: Bool {
        guard isFileURL, user() == nil, password() == nil, port == nil, path().hasPrefix("/") else { return false }
        let authority = host(percentEncoded: false)?.lowercased() ?? ""
        return authority.isEmpty || authority == "localhost"
    }
}

enum MovieProblem: String, LocalizedError {
    case unavailable = "This device has no stereo encoder. Choose a standard movie."
    case stalled = "The video encoder stopped accepting frames. Wait for other exports to finish and try again."
    case writer = "The movie encoder could not finish the requested format."
    case pixels = "The video frame could not be drawn."
    case color = "The encoder did not preserve the movie’s BT.709 color tags."
    case unsupported = "Choose a local FieldAnchor QuickTime movie with its embedded pose take."
    case duration = "The video timeline and embedded pose take do not match."
    case calibration = "The stereo camera metadata does not match FieldAnchor. Open the original movie or the pose take."
    case minimum = "Record at least 0.1 seconds to export a movie."
    case playback = "AVPlayer could not play the movie. Its pose take can still be replayed."
    var errorDescription: String? { rawValue }
}

struct TakeMovie: Sendable {
    enum Format: String, Sendable {
        case standard, spatial
        var name: String { self == .spatial ? "Spatial video" : "Standard movie" }
    }

    private static let metadataPrefix = "com.fieldanchor.spatial-take.v"
    static let metadataKey = metadataPrefix + "1"

    private static func key(for take: SpatialTake) -> String {
        metadataPrefix + String(take.version)
    }
    private static let baselineMicrometers = UInt32((StageCamera.baselineMeters * 1_000_000).rounded())
    private static let fieldOfViewMillidegrees = UInt32((StageCamera.horizontalFOV * 1_000).rounded())

    static let maximumFileBytes = 180 * 1024 * 1024
    let replay: PreparedReplay
    let format: Format
    let width: Int
    var height: Int { width * 9 / 16 }

    init(_ replay: PreparedReplay, format: Format, width: Int = 1280) {
        self.replay = replay
        self.format = format
        self.width = width
    }

    static func asset(_ url: URL) -> AVURLAsset {
        AVURLAsset(url: url, options: [
            AVURLAssetPreferPreciseDurationAndTimingKey: true,
            AVURLAssetReferenceRestrictionsKey: NSNumber(value: AVAssetReferenceRestrictions.forbidAll.rawValue)
        ])
    }

    static func read(_ url: URL) async throws -> SpatialTake {
        try await inspect(url).take
    }

    /// The sample cursor sees media timestamps. AVPlayer follows the edit
    /// list, which can reorder, repeat or stretch the same samples without
    /// changing their timestamps or the movie duration. Allow contiguous
    /// identity segments only, covering the complete embedded take.
    private static func hasIdentityTimeline(_ segments: [AVAssetTrackSegment], end: CMTime) -> Bool {
        var next = CMTime.zero
        for segment in segments {
            let mapping = segment.timeMapping
            guard !segment.isEmpty, mapping.source == mapping.target, mapping.target.start == next,
                  mapping.target.duration.isNumeric, mapping.target.duration > .zero else { return false }
            next = mapping.target.end
            guard next <= end else { return false }
        }
        return next == end
    }

    /// The source tags matter even after conversion to an sRGB bitmap.
    /// Older authored exports may explicitly specify the sRGB transfer curve.
    static func supportsSDR(_ info: [String: Any], allowLegacySRGB: Bool = false) -> Bool {
        guard let transfer = info[kCMFormatDescriptionExtension_TransferFunction as String] as? String,
              info[kCMFormatDescriptionExtension_ColorPrimaries as String] as? String == AVVideoColorPrimaries_ITU_R_709_2,
              info[kCMFormatDescriptionExtension_YCbCrMatrix as String] as? String == AVVideoYCbCrMatrix_ITU_R_709_2
        else { return false }
        return transfer == AVVideoTransferFunction_ITU_R_709_2
            || (allowLegacySRGB && transfer == AVVideoTransferFunction_IEC_sRGB)
    }

    /// The seek contract needs one image at every 30 Hz boundary. Nominal
    /// rate and total duration alone can hide dropped or retimed frames.
    /// Walk the sample table in presentation order without decoding pixels.
    private static func hasExpectedCadence(_ track: AVAssetTrack, end: CMTime) -> Bool {
        guard let cursor = track.makeSampleCursor(presentationTimeStamp: .zero),
              cursor.stepInPresentationOrder(byCount: -1) == 0 else { return false }
        // The validated take bounds this to 1,800 samples, including a
        // final image that may be displayed for as little as one tick.
        let count = MovieFrameTime.frameCount(until: end)
        for index in 0..<count {
            guard cursor.presentationTimeStamp == CMTime(value: Int64(index), timescale: MovieFrameTime.fps) else { return false }
            let advanced = cursor.stepInPresentationOrder(byCount: 1)
            guard advanced == (index + 1 == count ? 0 : 1) else { return false }
        }
        return true
    }

    /// Spatial playback options describe a format. They can be present even
    /// when the declared baseline or field of view is zero. Require the v1
    /// rig and its physical shift envelope before displaying a stereo pair.
    private static func checkCalibration(_ video: CMFormatDescription, expectedAdjustment: Int32?) throws {
        let closest = StageCamera(focus: .zero, distance: StageCamera.minimumDistance)
        guard let info = CMFormatDescriptionGetExtensions(video) as? [String: Any],
              info[kCMFormatDescriptionExtension_StereoCameraBaseline as String] as? UInt32 == baselineMicrometers,
              info[kCMFormatDescriptionExtension_HorizontalFieldOfView as String] as? UInt32 == fieldOfViewMillidegrees,
              let adjustment = info[kCMFormatDescriptionExtension_HorizontalDisparityAdjustment as String] as? Int32,
              (1...closest.disparityAdjustment).contains(adjustment) else { throw MovieProblem.calibration }
        // Only the writer knows the exact camera used for this file. Future
        // filters can fit the same pose stream to a different working distance.
        if let expectedAdjustment, adjustment != expectedAdjustment { throw MovieProblem.calibration }
    }

    /// Accept a self-contained FieldAnchor file. Transcoding or trimming can
    /// invalidate the embedded motion's time axis, even with intact metadata.
    static func inspect(_ url: URL, expectedAdjustment: Int32? = nil) async throws -> (take: SpatialTake, format: Format) {
        try Task.checkCancellation()
        guard url.isLocalStudioFile, url.pathExtension.lowercased() == "mov" else { throw MovieProblem.unsupported }
        return try await inspect(asset: Self.asset(url), expectedAdjustment: expectedAdjustment)
    }

    // A second reader may be created long after an import. Apply the same
    // profile checks to the specific AVURLAsset it will use.
    static func inspect(asset: AVURLAsset, expectedAdjustment: Int32? = nil,
                        requireBT709: Bool = false) async throws -> (take: SpatialTake, format: Format) {
        try Task.checkCancellation()
        let url = asset.url
        guard url.isLocalStudioFile, url.pathExtension.lowercased() == "mov",
              asset.referenceRestrictions.contains(.forbidAll) else { throw MovieProblem.unsupported }
        let file = try url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
        guard file.isRegularFile == true, let size = file.fileSize, size <= maximumFileBytes else {
            throw MovieProblem.unsupported
        }
        let entries = try await asset.loadMetadata(for: .quickTimeMetadata)
        try Task.checkCancellation()
        let matching = entries.filter {
            ($0.key as? String)?.hasPrefix(metadataPrefix) == true
        }
        guard matching.count == 1, let entry = matching.first,
              let value = try await entry.load(.stringValue),
              value.utf8.count <= SpatialTake.maximumFileBytes else { throw MovieProblem.unsupported }
        try Task.checkCancellation()
        let take = try SpatialTake.decode(Data(value.utf8))
        guard entry.key as? String == key(for: take) else { throw MovieProblem.unsupported }
        try Task.checkCancellation()
        let duration = try await asset.load(.duration)
        let videos = try await asset.loadTracks(withMediaType: .video)
        guard videos.count == 1, let track = videos.first else { throw MovieProblem.unsupported }
        let range = try await track.load(.timeRange)
        let segments = try await track.load(.segments)
        let end = MovieFrameTime.timestamp(take.duration)
        try Task.checkCancellation()
        guard take.duration >= 0.1, range.start == .zero, duration == end, range.duration == end,
              hasIdentityTimeline(segments, end: end),
              hasExpectedCadence(track, end: end) else { throw MovieProblem.duration }
        let formats = try await track.load(.formatDescriptions)
        guard formats.count == 1, let video = formats.first,
              (320...1920).contains(video.dimensions.width),
              Int64(video.dimensions.width) * 9 == Int64(video.dimensions.height) * 16,
              try await asset.load(.isPlayable) else { throw MovieProblem.unsupported }
        // Require the current encoder contract on readback only. Earlier
        // exports with different color declarations remain inspectable.
        if requireBT709 {
            guard let info = CMFormatDescriptionGetExtensions(video) as? [String: Any],
                  supportsSDR(info)
            else { throw MovieProblem.color }
        }
        // The projection uses the whole encoded raster with square pixels.
        // A crop and a stretch can cancel out in the final presentation size.
        let raster = CGSize(width: Int(video.dimensions.width), height: Int(video.dimensions.height))
        guard video.cleanAperture(originIsAtTopLeft: true) == CGRect(origin: .zero, size: raster),
              video.presentationDimensions(usePixelAspectRatio: true, useCleanAperture: false) == raster,
              try await track.load(.naturalSize) == raster,
              try await track.load(.preferredTransform).isIdentity else { throw MovieProblem.unsupported }
        try Task.checkCancellation()
        let options = await AVAssetPlaybackAssistant(asset: asset).playbackConfigurationOptions
        if #available(macOS 26, visionOS 26, *), options.contains(.nonRectilinearProjection) {
            throw MovieProblem.unsupported
        }
        if video.mediaSubType == .hevc, options.contains(.spatialVideo), options.contains(.stereoMultiviewVideo) {
            try checkCalibration(video, expectedAdjustment: expectedAdjustment)
            return (take, .spatial)
        }
        guard video.mediaSubType == .h264 && !options.contains(.stereoVideo) else { throw MovieProblem.unsupported }
        return (take, .standard)
    }

    private func settings(camera: StageCamera) -> [String: Any] {
        var compression: [String: Any] = [
            AVVideoExpectedSourceFrameRateKey: MovieFrameTime.fps,
            AVVideoMaxKeyFrameIntervalKey: MovieFrameTime.fps,
            AVVideoAverageBitRateKey: format == .spatial ? 10_000_000 : 6_000_000
        ]
        if format == .spatial {
            // Two optically centered renders, ordered left then right in each access unit.
            compression[kVTCompressionPropertyKey_MVHEVCVideoLayerIDs as String] = [0, 1]
            compression[kVTCompressionPropertyKey_MVHEVCViewIDs as String] = [0, 1]
            compression[kVTCompressionPropertyKey_MVHEVCLeftAndRightViewIDs as String] = [0, 1]
            compression[kVTCompressionPropertyKey_HasLeftStereoEyeView as String] = true
            compression[kVTCompressionPropertyKey_HasRightStereoEyeView as String] = true
            compression[kVTCompressionPropertyKey_StereoCameraBaseline as String] = Self.baselineMicrometers
            compression[kVTCompressionPropertyKey_HorizontalFieldOfView as String] = Self.fieldOfViewMillidegrees
            compression[kVTCompressionPropertyKey_HorizontalDisparityAdjustment as String] = camera.disparityAdjustment
        }
        return [
            AVVideoCodecKey: format == .spatial ? AVVideoCodecType.hevc : AVVideoCodecType.h264,
            AVVideoWidthKey: width, AVVideoHeightKey: height,
            AVVideoColorPropertiesKey: [
                AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
                AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
                AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2
            ],
            AVVideoCompressionPropertiesKey: compression
        ]
    }

    @available(macOS 26.0, visionOS 26.0, *)
    private func render(_ frame: ReplayFrame, camera: StageCamera, eye: StageCamera.Eye,
                        backdrop: StagePainter.Backdrop, pool: CVMutablePixelBuffer.Pool) throws -> CVReadOnlyPixelBuffer {
        var buffer = try pool.makeMutablePixelBuffer()
        // The painter's inputs use sRGB. Describe the producer explicitly so
        // the encoder can convert the transfer curve to the movie's BT.709.
        guard let rgb = CGColorSpace(name: CGColorSpace.sRGB) else { throw MovieProblem.pixels }
        buffer.withUnsafeBuffer { raw in
            CVBufferSetAttachment(raw, kCVImageBufferColorPrimariesKey,
                                  kCVImageBufferColorPrimaries_ITU_R_709_2, .shouldPropagate)
            CVBufferSetAttachment(raw, kCVImageBufferTransferFunctionKey,
                                  kCVImageBufferTransferFunction_sRGB, .shouldPropagate)
            CVBufferSetAttachment(raw, kCVImageBufferYCbCrMatrixKey,
                                  kCVImageBufferYCbCrMatrix_ITU_R_709_2, .shouldPropagate)
        }
        try buffer.accessUnsafeMutableRawPlaneBytes { planes in
            guard let plane = planes.first, let address = plane.bytes.baseAddress,
                  let context = CGContext(data: address, width: width, height: height, bitsPerComponent: 8,
                      bytesPerRow: plane.properties.bytesPerRow, space: rgb,
                      bitmapInfo: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue)
            else { throw MovieProblem.pixels }
            context.translateBy(x: 0, y: CGFloat(height))
            context.scaleBy(x: 1, y: -1)
            // A center marker or a hidden edge drawn over a nearer box face
            // creates conflicting occlusion and disparity. Match spatial photos
            // and retain all comparison overlays in the standard movie.
            let annotated = format == .standard
            let renderer = StagePainter(context, size: CGSize(width: width, height: height),
                                        camera: camera, eye: eye, frame: frame, parameters: replay.parameters,
                                        options: .init(showReference: annotated, showRaw: annotated))
            renderer.draw(backdrop: backdrop)
            // Keep stereo footage free of flat HUD graphics at infinity.
            if annotated { renderer.drawCaptions(take: replay.take, onExportBitmap: true) }
        }
        return CVReadOnlyPixelBuffer(buffer)
    }

    /// appendImmediately returns false only for backpressure. Keep the same
    /// pixels and timestamp until accepted, so cancellation and a stalled
    /// encoder never depend on resuming an indefinitely suspended append.
    static func appendWhenReady(timeout: Duration = .seconds(15), _ attempt: () throws -> Bool) async throws {
        let deadline = ContinuousClock.now + timeout
        var delay = Duration.microseconds(250)
        while true {
            try Task.checkCancellation()
            if try attempt() { return }
            guard ContinuousClock.now < deadline else { throw MovieProblem.stalled }
            try await Task.sleep(for: delay)
            delay = min(delay * 2, .milliseconds(16))
        }
    }

    @available(macOS 26.0, visionOS 26.0, *)
    func write(to url: URL, progress: @Sendable (Double) async -> Void = { _ in }) async throws {
        try Task.checkCancellation()
        guard replay.duration >= 0.1 else { throw MovieProblem.minimum }
        guard (320...1920).contains(width), width.isMultiple(of: 32), url.isLocalStudioFile,
              !FileManager.default.fileExists(atPath: url.path) else { throw MovieProblem.writer }
        guard format == .standard || VTIsStereoMVHEVCEncodeSupported() else { throw MovieProblem.unavailable }
        let take = try replay.take.withParameters(replay.parameters)
        let metadata = AVMutableMetadataItem()
        metadata.keySpace = .quickTimeMetadata
        metadata.key = Self.key(for: take) as NSString
        metadata.value = String(decoding: try take.encode(), as: UTF8.self) as NSString
        metadata.dataType = kCMMetadataBaseDataType_UTF8 as String
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        var completed = false
        defer {
            if !completed {
                if writer.status == .writing { writer.cancelWriting() }
                try? FileManager.default.removeItem(at: url)
            }
        }
        writer.metadata = [metadata]
        writer.movieTimeScale = MovieFrameTime.timeScale
        let camera = StageCamera(movie: replay, captions: format == .standard)
        let settings = settings(camera: camera)
        guard writer.canApply(outputSettings: settings, forMediaType: .video) else { throw MovieProblem.writer }
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
        input.mediaTimeScale = MovieFrameTime.timeScale
        guard writer.canAdd(input) else { throw MovieProblem.writer }
        var attributes = CVPixelBufferCreationAttributes(pixelFormatType: .init(rawValue: kCVPixelFormatType_32BGRA),
                                                         size: .init(width: width, height: height))
        attributes.backing = .ioSurface
        let mono = format == .standard ? writer.inputPixelBufferReceiver(for: input, pixelBufferAttributes: attributes) : nil
        let stereo = format == .spatial ? writer.inputTaggedPixelBufferGroupReceiver(for: input, pixelBufferAttributes: attributes) : nil
        try writer.start()
        writer.startSession(atSourceTime: .zero)
        guard let pool = mono?.pixelBufferPool ?? stereo?.pixelBufferPool else { throw MovieProblem.pixels }
        let endTime = MovieFrameTime.timestamp(take.duration)
        let frames = MovieFrameTime.frameCount(until: endTime)
        // The floor grid has stereo disparity. Each eye reuses its own image.
        let primary = StagePainter.Backdrop()
        let right = StagePainter.Backdrop()
        var cursor = 0
        for i in 0..<frames {
            try Task.checkCancellation()
            let pts = CMTime(value: Int64(i), timescale: MovieFrameTime.fps)
            let frame = replay.sample(at: MovieFrameTime.poseTime(for: i), cursor: &cursor)
            if let mono {
                let pixels = try autoreleasepool {
                    try render(frame, camera: camera, eye: .center, backdrop: primary, pool: pool)
                }
                try await Self.appendWhenReady { try mono.appendImmediately(pixels, with: pts) }
            } else if let stereo {
                let buffers = try autoreleasepool {
                    let l = try render(frame, camera: camera, eye: .left, backdrop: primary, pool: pool)
                    let r = try render(frame, camera: camera, eye: .right, backdrop: right, pool: pool)
                    return [
                        CMTaggedDynamicBuffer(tags: [.videoLayerID(0), .stereoView(.leftEye)], content: l),
                        CMTaggedDynamicBuffer(tags: [.videoLayerID(1), .stereoView(.rightEye)], content: r)
                    ]
                }
                try await Self.appendWhenReady { try stereo.appendImmediately(buffers, with: pts) }
            }
            if i.isMultiple(of: 6) { await progress(Double(i) / Double(frames)) }
        }
        try Task.checkCancellation()
        writer.endSession(atSourceTime: endTime)
        mono?.finish()
        stereo?.finish()
        await writer.finishWriting()
        guard writer.status == .completed else { throw writer.error ?? MovieProblem.writer }
        try Task.checkCancellation()
        let checked = try await Self.inspect(asset: Self.asset(url), expectedAdjustment: camera.disparityAdjustment,
                                             requireBT709: true)
        try Task.checkCancellation()
        guard checked.take == take, checked.format == format else { throw MovieProblem.unsupported }
        completed = true
        await progress(1)
    }
}
