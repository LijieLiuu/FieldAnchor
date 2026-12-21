import AVFoundation
import Foundation
import Testing
import VideoToolbox
@testable import FieldAnchor

@Suite("Native stereo movie inspection", .serialized)
struct ExternalStereoMovieTests {
    private static let supported = VTIsStereoMVHEVCEncodeSupported() && VTIsStereoMVHEVCDecodeSupported()

    @Test func eyeIdentityComesFromTagsAndRejectsAmbiguity() throws {
        let left: [CMTag] = [.mediaType(.video), .videoLayerID(3), .stereoView(.leftEye)]
        let right: [CMTag] = [.stereoView(.rightEye), .videoLayerID(0)]
        let layout = try #require(ExternalStereoMovie.Layout([right, left]))
        #expect(layout.leftIndex == 1 && layout.rightIndex == 0)
        #expect(layout.layerIDs == [3, 0])
        let wrong = CMTag(rawCategory: right[1].rawCategory, rawTagValue: .float64(0))
        let invalid: [[CMTag]] = [
            [], left, [right[0]], [right[1]], right + [.videoLayerID(5)], right + [.stereoView(.leftEye)],
            [right[0], .videoLayerID(3)], [right[0], .videoLayerID(-1)], [right[0], .videoLayerID(64)],
            [right[0], wrong], [.stereoView([.leftEye, .rightEye]), right[1]]
        ]
        for group in invalid { #expect(ExternalStereoMovie.Layout([left, group]) == nil) }
        #expect(ExternalStereoMovie.Layout([left, right, left]) == nil)
    }

    @Test func openGOPPrerollOnlyAffectsLeadingPictures() throws {
        func index(_ decode: [Int], sync: [Int]) throws -> [Int] {
            var samples = try ExternalStereoMovie.SampleIndex(end: CMTime(value: 60, timescale: 1))
            for (index, tick) in decode.enumerated() {
                _ = try samples.append(pts: CMTime(value: Int64(index * 1_001), timescale: 30_000),
                                       dts: CMTime(value: Int64(tick * 1_001), timescale: 30_000),
                                       sync: sync.contains(index))
            }
            return samples.starts
        }
        // Sync pictures 4 and 8 precede the previous three pictures in decode
        // order. A direct one-picture read at 5–7 can miss them.
        let reordered = [0, 3, 2, 4, 1, 7, 6, 8, 5, 10, 9]
        #expect(try index(reordered, sync: [0, 4, 8]) == [0, 0, 0, 0, 4, 4, 4, 4, 8, 9, 10])
        #expect(try index(Array(0..<48), sync: [0, 15]) == Array(0..<48))
        #expect(throws: ExternalStereoMovie.Problem.reordering) {
            try index(Array(1...17) + [0], sync: [17])
        }
    }

    @Test func postrollReferenceSurvivesACutWithoutExposingHiddenTimes() throws {
        func t(_ value: Int64) -> CMTime { CMTime(value: value, timescale: 30_000) }
        var samples = try ExternalStereoMovie.SampleIndex(end: t(25_999))
        for i in Int64(0)...24 { _ = try samples.append(pts: t(i * 1_001), dts: t(i * 1_001), sync: i == 0) }
        // The last visible picture needs a later sync picture for decoding.
        let visible = try samples.append(pts: t(25_025), dts: t(27_027), sync: false)
        let hidden = try samples.append(pts: t(26_026), dts: t(26_026), sync: false)
        let reference = try samples.append(pts: t(28_028), dts: t(25_025), sync: true)
        #expect(visible && hidden && !reference)
        #expect(samples.times.count == 26 && samples.times.last == t(25_025))
        #expect(samples.starts.count == 26 && samples.starts.last == 24)
    }

    @Test func malformedAndExcessiveSampleTablesAreBounded() throws {
        typealias Index = ExternalStereoMovie.SampleIndex
        let minute = CMTime(value: 60, timescale: 1)
        let otherEpoch = CMTime(value: 1, timescale: 1, flags: .valid, epoch: 1)
        for end in [CMTime.invalid, .indefinite, .zero, otherEpoch, CMTime(value: 60_001, timescale: 1_000)] {
            #expect(throws: ExternalStereoMovie.Problem.timing) { try Index(end: end) }
        }
        var samples = try Index(end: minute)
        for start in [CMTime.invalid, .indefinite, otherEpoch, CMTime(value: 1, timescale: 30_000)] {
            #expect(throws: ExternalStereoMovie.Problem.timing) {
                try samples.append(pts: start, dts: .invalid, sync: true)
            }
        }
        for i in Int64(0)..<3_600 {
            _ = try samples.append(pts: CMTime(value: i, timescale: 120), dts: .invalid, sync: false)
        }
        for pts in [CMTime.zero, CMTime(value: 3_599, timescale: 120), CMTime(value: 3_600, timescale: 120)] {
            #expect(throws: ExternalStereoMovie.Problem.timing) {
                try samples.append(pts: pts, dts: .invalid, sync: false)
            }
        }
        var short = try Index(end: CMTime(value: 1, timescale: 60))
        for i in Int64(0)...16 {
            let more = try short.append(pts: CMTime(value: i, timescale: 60), dts: .invalid, sync: false)
            #expect(more == (i < 16))
        }
        #expect(short.times == [.zero] && short.starts == [0])
    }

    @Test func baseVideoIsAnExplicitCapabilityChoice() throws {
        typealias Policy = ExternalStereoMovie.ViewPolicy
        #expect(throws: ExternalStereoMovie.Problem.decoder) { try Policy.stereo.usesStereo(supported: false) }
        #expect(try Policy.stereo.usesStereo(supported: true))
        for supported in [false, true] {
            #expect(try Policy.available.usesStereo(supported: supported) == supported)
            #expect(try !Policy.baseOnly.usesStereo(supported: supported))
        }
    }

    enum Fixture { case native, rightFirst, marked, stripped, rotated, color }

    /// Author a square clip with variable intervals, distinct luminance per
    /// eye and picture, a short tail and no FieldAnchor pose or original file.
    @available(macOS 26, *)
    static func writeFixture(to url: URL, profile: Fixture = .native) async throws {
        let reserved = profile == .stripped
        let leftLayer = profile == .rightFirst ? 1 : 0
        let width = 320, height = reserved ? 180 : 320
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        defer { if writer.status == .writing { writer.cancelWriting() } }
        writer.movieTimeScale = 30_000
        if profile == .marked {
            let metadata = AVMutableMetadataItem()
            metadata.keySpace = .quickTimeMetadata
            metadata.key = "com.fieldanchor.spatial-take.v99" as NSString
            metadata.value = "malformed future take" as NSString
            metadata.dataType = kCMMetadataBaseDataType_UTF8 as String
            writer.metadata = [metadata]
        }
        let compression: [String: Any] = [
            kVTCompressionPropertyKey_MVHEVCVideoLayerIDs as String: [0, 1],
            kVTCompressionPropertyKey_MVHEVCViewIDs as String: [0, 1],
            kVTCompressionPropertyKey_MVHEVCLeftAndRightViewIDs as String: [leftLayer, 1 - leftLayer],
            kVTCompressionPropertyKey_HasLeftStereoEyeView as String: true,
            kVTCompressionPropertyKey_HasRightStereoEyeView as String: true,
            kVTCompressionPropertyKey_StereoCameraBaseline as String: reserved ? 12_000 : 11_800,
            kVTCompressionPropertyKey_HorizontalFieldOfView as String: reserved ? 54_000 : 46_900,
            kVTCompressionPropertyKey_HorizontalDisparityAdjustment as String: 200
        ]
        let settings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.hevc, AVVideoWidthKey: width, AVVideoHeightKey: height,
            AVVideoColorPropertiesKey: [
                AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
                AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
                AVVideoYCbCrMatrixKey: profile == .color ? AVVideoYCbCrMatrix_ITU_R_601_4 : AVVideoYCbCrMatrix_ITU_R_709_2
            ],
            AVVideoCompressionPropertiesKey: compression
        ]
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
        input.mediaTimeScale = writer.movieTimeScale
        if profile == .rotated { input.transform = CGAffineTransform(rotationAngle: .pi) }
        var attributes = CVPixelBufferCreationAttributes(pixelFormatType: .init(rawValue: kCVPixelFormatType_32BGRA),
                                                         size: .init(width: width, height: height))
        attributes.backing = .ioSurface
        let receiver = writer.inputTaggedPixelBufferGroupReceiver(for: input, pixelBufferAttributes: attributes)
        try writer.start()
        writer.startSession(atSourceTime: .zero)
        let pool = try #require(receiver.pixelBufferPool)
        let times: [Int64] = reserved ? [0, 1000, 2000, 3000, 4000] : [0, 1001, 2500, 3700, 5300]
        for (index, tick) in times.enumerated() {
            var pair: [CMTaggedDynamicBuffer] = []
            for layer in 0..<2 {
                var buffer = try pool.makeMutablePixelBuffer()
                let gray = UInt32(25 + 19 * index + 125 * layer)
                buffer.accessUnsafeMutableRawPlaneBytes { planes in
                    for plane in planes {
                        plane.bytes.initializeMemory(as: UInt32.self, repeating: 0xFF00_0000 | gray * 0x010101)
                    }
                }
                pair.append(CMTaggedDynamicBuffer(tags: [.videoLayerID(Int64(layer)),
                    .stereoView(layer == leftLayer ? .leftEye : .rightEye)], content: CVReadOnlyPixelBuffer(buffer)))
            }
            let pts = CMTime(value: tick, timescale: 30_000)
            try await TakeMovie.appendWhenReady { try receiver.appendImmediately(pair, with: pts) }
        }
        writer.endSession(atSourceTime: CMTime(value: reserved ? 5000 : 5301, timescale: 30_000))
        receiver.finish()
        await writer.finishWriting()
        try #require(writer.status == .completed)
    }

    @available(macOS 26, *)
    @Test(.enabled(if: supported, "Requires stereo MV-HEVC encoding and decoding"),
          arguments: [Fixture.native, .rightFirst])
    func baseVideoMayBelongToEitherEyeAndNeverEnablesStereoInspection(_ profile: Fixture) async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".mov")
        defer { try? FileManager.default.removeItem(at: url) }
        try await Self.writeFixture(to: url, profile: profile)
        let file = ScopedFile(url)
        let stereo = try await ExternalStereoMovie.open(file, policy: .available)
        let base = try await ExternalStereoMovie.open(file, policy: .baseOnly)
        #expect(stereo.stereoEnabled && !base.stereoEnabled)
        #expect(stereo.timestamps == base.timestamps && stereo.duration == base.duration)
        #expect(try await base.validatedFile() === file)
        await #expect(throws: ExternalStereoMovie.Problem.decoder) { try await base.decode(0) }
        await #expect(throws: ExternalStereoMovie.Problem.decoder) { try await base.leftImage(0) }
        for index in [-1, base.timestamps.count] {
            await #expect(throws: ExternalStereoMovie.Problem.baseFrame) { try await base.timingImage(index) }
        }
        // The untagged base layer is 0 in these fixtures. The two files
        // deliberately assign its pixels to opposite eyes.
        for i in base.timestamps.indices.reversed() {
            let pair = try await stereo.decode(i)
            let single = try await base.timingImage(i)
            let timed = try await stereo.timingImage(i)
            let left = try #require(pair.left.dataProvider?.data as Data?)
            let right = try #require(pair.right.dataProvider?.data as Data?)
            let bytes = try #require(single.dataProvider?.data as Data?)
            #expect((timed.dataProvider?.data as Data?) == left)
            #expect(left != right)
            #expect(bytes == (profile == .rightFirst ? right : left))
        }
        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await base.timingImage(0)
        }
        await #expect(throws: CancellationError.self) { try await cancelled.value }
        try Data([0]).write(to: url, options: .atomic)
        await #expect(throws: ExternalStereoMovie.Problem.changed) { try await base.timingImage(0) }
    }

    @available(macOS 26, *)
    @Test(.enabled(if: supported, "Requires stereo MV-HEVC encoding and decoding"))
    @MainActor func retryPreservesSelectionAndRefusesAnIdenticalReplacement() async throws {
        let files = FileManager.default
        let url = files.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".mov")
        let offline = url.appendingPathExtension("offline")
        defer { try? files.removeItem(at: url); try? files.removeItem(at: offline) }
        try await Self.writeFixture(to: url)
        let file = ScopedFile(url)
        let movie = try await ExternalStereoMovie.open(file)
        let request = StereoReadRequest(index: 3, needsPair: false)
        let before = try await movie.timingImage(request.index)
        let pixels = try #require(before.dataProvider?.data as Data?)

        try files.moveItem(at: url, to: offline)
        do {
            _ = try await movie.timingImage(request.index)
            Issue.record("Unavailable file served a cached frame")
        } catch { #expect(StereoReadIssue.canRetry(error)) }

        try files.moveItem(at: offline, to: url)
        var retry = request
        retry.attempt += 1
        #expect(retry != request)
        #expect(try await movie.validatedFile() === file)
        let restored = try await movie.timingImage(retry.index)
        #expect((restored.dataProvider?.data as Data?) == pixels)

        try files.moveItem(at: url, to: offline)
        try files.copyItem(at: offline, to: url)
        await #expect(throws: ExternalStereoMovie.Problem.changed) { try await movie.timingImage(retry.index) }
        #expect(!StereoReadIssue.canRetry(ExternalStereoMovie.Problem.changed))
    }

    @available(macOS 26, *)
    @Test(.enabled(if: supported, "Requires stereo MV-HEVC encoding and decoding"))
    func randomAccessUsesNativePTSAndDoesNotInferDepth() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".mov")
        defer { try? FileManager.default.removeItem(at: url) }
        try await Self.writeFixture(to: url)
        let file = ScopedFile(url)
        #expect(try await ExternalStereoMovie.recognizes(file))
        await #expect(throws: MovieProblem.unsupported) { try await TakeMovie.inspect(url) }
        let movie = try await ExternalStereoMovie.open(file)
        #expect(try await movie.validatedFile() === file)
        #expect(movie.width == 320 && movie.height == 320)
        #expect(movie.timestamps == [0, 1001, 2500, 3700, 5300].map { CMTime(value: $0, timescale: 30_000) })
        #expect(movie.duration == CMTime(value: 5301, timescale: 30_000))
        #expect(movie.baselineMeters == 0.0118 && movie.horizontalFOVDegrees == 46.9 && movie.adjustment == 0.02)
        var levels: [Int: UInt8] = [:]
        for i in [4, 1, 3, 2, 0, 4] {
            let pair = try await movie.decode(i)
            let l = try #require((pair.left.dataProvider?.data as Data?)?.first)
            let r = try #require((pair.right.dataProvider?.data as Data?)?.first)
            #expect(Int(r) > Int(l) + 80)
            if let previous = levels[i] { #expect(previous == l) }
            levels[i] = l
            let candidate = StereoInspection.Match(leftPoint: .init(x: 100, y: 100), rightPoint: .init(x: 95, y: 100))
            #expect(pair.isExternal && pair.estimatedDepth(for: candidate) == nil && pair.roundingSensitivity(for: candidate) == nil)
        }
        for i in 1...4 { #expect(try #require(levels[i]) > #require(levels[i - 1])) }
        for index in [Int.min, -1, 5, Int.max] {
            await #expect(throws: ExternalStereoMovie.Problem.frame) { try await movie.decode(index) }
        }
        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await movie.decode(0)
        }
        await #expect(throws: CancellationError.self) { try await cancelled.value }
        let cancelledFile = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await movie.validatedFile()
        }
        await #expect(throws: CancellationError.self) { try await cancelledFile.value }
        try Data([0]).write(to: url, options: .atomic)
        await #expect(throws: ExternalStereoMovie.Problem.changed) { try await movie.validatedFile() }
        await #expect(throws: ExternalStereoMovie.Problem.changed) { try await movie.decode(0) }
    }

    @available(macOS 26, *)
    @Test(.enabled(if: supported, "Requires stereo MV-HEVC encoding and decoding"),
          arguments: [Fixture.marked, .stripped, .rotated, .color])
    func incompatibleMoviesCannotBypassTheTakeReader(_ profile: Fixture) async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".mov")
        defer { try? FileManager.default.removeItem(at: url) }
        try await Self.writeFixture(to: url, profile: profile)
        let file = ScopedFile(url)
        if profile == .marked { #expect(try await !ExternalStereoMovie.recognizes(file)) }
        let expected: ExternalStereoMovie.Problem = switch profile {
        case .rotated: .raster
        case .color: .color
        default: .reserved
        }
        for policy: ExternalStereoMovie.ViewPolicy in [.stereo, .available, .baseOnly] {
            await #expect(throws: expected) { try await ExternalStereoMovie.open(file, policy: policy) }
        }
    }

    @available(macOS 26, *)
    @Test(.enabled(if: supported, "Requires stereo MV-HEVC encoding and decoding"))
    func leadingEditsKeepTheFirstVisiblePictureAndItsActualInterval() async throws {
        let source = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".mov")
        defer { try? FileManager.default.removeItem(at: source) }
        try await Self.writeFixture(to: source)
        let original = try await ExternalStereoMovie.open(ScopedFile(source))

        func t(_ tick: Int64) -> CMTime { CMTime(value: tick, timescale: 30_000) }
        for start: Int64 in [1, 1_000, 1_001, 1_002] {
            let cut = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".mov")
            defer { try? FileManager.default.removeItem(at: cut) }
            let session = try #require(AVAssetExportSession(asset: TakeMovie.asset(source),
                                                           presetName: AVAssetExportPresetPassthrough))
            session.timeRange = CMTimeRange(start: t(start), end: t(4_800))
            try await session.export(to: cut, as: .mov)
            let file = ScopedFile(cut)
            let edited = try await ExternalStereoMovie.open(file)
            let base = try await ExternalStereoMovie.open(file, policy: .baseOnly)
            #expect(base.timestamps == edited.timestamps && base.duration == edited.duration)

            // In this VFR fixture, the second picture begins at tick 1,001.
            // The trim may leave exactly one tick of the original first pair.
            let first = start < 1_001 ? 0 : 1
            let indices = Array(first...3)
            let expected = indices.map { max(.zero, original.timestamps[$0] - t(start)) }
            try #require(edited.timestamps == expected)
            #expect(edited.duration == t(4_800 - start))
            for i in indices.indices.reversed() {
                let pair = try await edited.decode(i)
                let reference = try await original.decode(indices[i])
                let timing = try await base.timingImage(i)
                #expect((timing.dataProvider?.data as Data?) == (reference.left.dataProvider?.data as Data?))
                for (actual, target) in [(pair.left, reference.left), (pair.right, reference.right)] {
                    let actualBytes = try #require(actual.dataProvider?.data as Data?)
                    let referenceBytes = try #require(target.dataProvider?.data as Data?)
                    #expect(actualBytes == referenceBytes)
                }
            }
        }
    }

    @available(macOS 26, *)
    @Test(.enabled(if: supported, "Requires stereo MV-HEVC encoding and decoding"))
    func clippedFirstIntervalCannotDisguiseAStrippedTake() async throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let source = base.appendingPathExtension("mov"), cut = base.appendingPathExtension("trim.mov")
        defer { try? FileManager.default.removeItem(at: source); try? FileManager.default.removeItem(at: cut) }
        try await Self.writeFixture(to: source, profile: .stripped)
        let session = try #require(AVAssetExportSession(asset: TakeMovie.asset(source),
                                                       presetName: AVAssetExportPresetPassthrough))
        session.timeRange = CMTimeRange(start: CMTime(value: 499, timescale: 30_000),
                                        duration: CMTime(value: 3_501, timescale: 30_000))
        try await session.export(to: cut, as: .mov)
        await #expect(throws: ExternalStereoMovie.Problem.reserved) {
            try await ExternalStereoMovie.open(ScopedFile(cut))
        }
    }
}
