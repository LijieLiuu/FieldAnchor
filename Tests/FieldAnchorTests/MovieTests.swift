import AVFoundation
import Foundation
import Testing
import VideoToolbox
@testable import FieldAnchor

@Suite("QuickTime round trip", .serialized)
struct MovieTests {
    private func shortTake() throws -> SpatialTake {
        let source = try TrackingScenario.hiddenStop.makeTake()
        return try .init(source: .synthetic, kind: source.kind, center: source.center, extent: source.extent,
                         parameters: source.parameters, frames: Array(source.frames.prefix(15)))
    }

    @Test func localFileAndReferencePoliciesPrecedeMediaReads() async throws {
        let local = URL(fileURLWithPath: "/tmp/FieldAnchor-test.mov")
        #expect(local.isLocalStudioFile)
        #expect(try #require(URL(string: "file://localhost/tmp/FieldAnchor-test.mov")).isLocalStudioFile)
        #expect(TakeMovie.asset(local).referenceRestrictions.contains(.forbidAll))
        for text in ["file://example.invalid/demo.mov", "https://example.invalid/demo.mov",
                     "file://example.invalid/demo.heic", "file:relative.json"] {
            let url = try #require(URL(string: text))
            #expect(!url.isLocalStudioFile)
            let file = ScopedFile(url)
            #expect(file.movieAsset == nil)
            await #expect(throws: MovieProblem.unsupported) { try await file.take() }
        }
        let unrestricted = AVURLAsset(url: local, options: [
            AVURLAssetReferenceRestrictionsKey: NSNumber(value: 0)
        ])
        await #expect(throws: MovieProblem.unsupported) { try await TakeMovie.inspect(asset: unrestricted) }
    }

    @available(macOS 26.0, *)
    @Test(arguments: [TakeMovie.Format.standard, .spatial])
    func encodesAndReimportsSelectedFilter(_ format: TakeMovie.Format) async throws {
        if format == .spatial && !VTIsStereoMVHEVCEncodeSupported() { return }
        let original = try shortTake()
        let settings = StabilizerPreset.smooth.parameters
        let replay = PreparedReplay(original, parameters: settings)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".mov")
        defer { try? FileManager.default.removeItem(at: url) }
        try await TakeMovie(replay, format: format, width: 640).write(to: url)
        let copy = try await TakeMovie.read(url)
        #expect(copy == (try original.withParameters(settings)))
        let asset = AVURLAsset(url: url)
        let tracks = try await asset.loadTracks(withMediaType: .video)
        let track = try #require(tracks.first)
        let formats = try await track.load(.formatDescriptions)
        let description = try #require(formats.first)
        #expect(description.dimensions.width == 640 && description.dimensions.height == 360)
        #expect(description.mediaSubType == (format == .spatial ? .hevc : .h264))
        let info = try #require(CMFormatDescriptionGetExtensions(description) as? [String: Any])
        #expect(info[kCMFormatDescriptionExtension_ColorPrimaries as String] as? String == AVVideoColorPrimaries_ITU_R_709_2)
        #expect(info[kCMFormatDescriptionExtension_TransferFunction as String] as? String == AVVideoTransferFunction_ITU_R_709_2)
        #expect(info[kCMFormatDescriptionExtension_YCbCrMatrix as String] as? String == AVVideoYCbCrMatrix_ITU_R_709_2)
        if format == .spatial {
            #expect(info[kCMFormatDescriptionExtension_StereoCameraBaseline as String] as? Int == 12_000)
            #expect(info[kCMFormatDescriptionExtension_HorizontalFieldOfView as String] as? Int == 54_000)
            let rig = StageCamera(movie: replay)
            #expect(info[kCMFormatDescriptionExtension_HorizontalDisparityAdjustment as String] as? Int32 == rig.disparityAdjustment)
        }
        if format == .standard || VTIsStereoMVHEVCDecodeSupported() {
            try await MovieReaderPool.shared.read {
                try await verifyFrames(asset: asset, stereo: format == .spatial)
            }
        }
        let generator = AVAssetImageGenerator(asset: asset)
        let image = try await generator.image(at: .zero).image
        #expect(image.width == 640 && image.height == 360)
    }

    @available(macOS 26.0, *)
    private func verifyFrames(asset: AVAsset, stereo: Bool) async throws {
        let tracks = try await asset.loadTracks(withMediaType: .video)
        let track = try #require(tracks.first)
        var attributes: [String: Any] = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
        if stereo {
            attributes[AVVideoDecompressionPropertiesKey] = [
                kVTDecompressionPropertyKey_RequestedMVHEVCVideoLayerIDs as String: [0, 1]]
        }
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: attributes)
        let provider = reader.outputProvider(for: output)
        try reader.start()
        defer { if reader.status == .reading { reader.cancelReading() } }
        var count = 0
        var previous: [UInt8]?
        while let sample = try await provider.movieSample() {
            #expect(abs(sample.presentationTimeStamp.seconds - Double(count) / 30) < 0.0001)
            count += 1
            var pixels: [UInt8] = []
            switch sample.content {
            case .pixelBuffer(let surface):
                #expect(!stereo)
                pixels = luminanceSample(surface)
            case .taggedBuffers(let buffers):
                #expect(stereo && buffers.count == 2)
                let left = try #require(buffers.first { $0.tags.contains(.stereoView(.leftEye)) })
                let right = try #require(buffers.first { $0.tags.contains(.stereoView(.rightEye)) })
                guard case let .pixelBuffer(l) = left.content, case let .pixelBuffer(r) = right.content else {
                    Issue.record("Missing decoded eye surface")
                    return
                }
                pixels = luminanceSample(l)
                let other = luminanceSample(r)
                let differences = zip(pixels, other).filter { abs(Int($0) - Int($1)) > 12 }
                #expect(differences.count > 150)
            default:
                Issue.record("Expected a pixel buffer or a stereo pair")
            }
            #expect(pixels.max() ?? 0 > 180)
            if let previous { #expect(previous != pixels) }
            previous = pixels
        }
        #expect(reader.status == .completed)
        #expect(count == 14)
    }

    @available(macOS 26.0, *)
    private func luminanceSample(_ surface: CVReadOnlyPixelBuffer) -> [UInt8] {
        surface.accessUnsafeRawPlaneBytes { planes in
            guard let plane = planes.first else { return [] }
            var values: [UInt8] = []
            for y in stride(from: 20, to: plane.properties.size.height - 20, by: 3) {
                for x in stride(from: 20, to: plane.properties.size.width - 20, by: 3) {
                    values.append(plane.bytes[y * plane.properties.bytesPerRow + x * 4 + 1])
                }
            }
            return values
        }
    }

    @available(macOS 26.0, *)
    @Test(.timeLimit(.minutes(1)))
    @MainActor func externalPauseStopsTransportWithoutFailingOrLooping() async throws {
        let replay = PreparedReplay(try shortTake())
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".mov")
        defer { try? FileManager.default.removeItem(at: url) }
        try await TakeMovie(replay, format: .standard, width: 320).write(to: url)
        let playback = try #require(MoviePlayback(file: ScopedFile(url), duration: replay.duration))
        defer { playback.close() }
        // The fixture has only 14 pictures. Leave headroom for slow main-actor
        // turns under instrumentation and check progress on the media clock.
        playback.setRate(0.1)
        playback.play()
        while playback.time < 0.015 && playback.playing {
            playback.update(loops: true)
            try #require(playback.target == nil && playback.issuedSeeks == 0)
            if playback.time < 0.015 { try await Task.sleep(for: .milliseconds(4)) }
        }
        try #require(playback.playing && playback.time < replay.duration)
        // An external pause can arrive between display updates. Check the
        // actual item and transport until AVPlayer reports the interruption.
        // A rewind, even a transient one, is a failure.
        let seeks = playback.issuedSeeks
        playback.player.pause()
        while playback.playing {
            playback.update(loops: true)
            try #require(playback.issuedSeeks == seeks && playback.target == nil)
            if playback.playing { try await Task.sleep(for: .milliseconds(4)) }
        }
        let paused = playback.time
        #expect(!playback.failed)
        #expect(playback.player.timeControlStatus == .paused)
        #expect(paused >= 0.015 && paused < replay.duration)
        playback.play()
        while playback.playing && playback.time <= paused {
            playback.update(loops: false)
            try #require(playback.issuedSeeks == seeks && playback.target == nil)
            if playback.time <= paused { try await Task.sleep(for: .milliseconds(4)) }
        }
        #expect(playback.playing && playback.time > paused)
    }

    @available(macOS 26.0, *)
    @Test @MainActor func playerCoalescesScrubsAndInvalidatesOldSeeks() async throws {
        let replay = PreparedReplay(try shortTake())
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".mov")
        defer { try? FileManager.default.removeItem(at: url) }
        try await TakeMovie(replay, format: .standard, width: 640).write(to: url)
        let file = ScopedFile(url)
        let take = try await file.take()
        let playback = try #require(MoviePlayback(file: file, duration: take.duration))
        defer { playback.close() }
        playback.seek(0.05)
        await Task.yield()
        for i in 0...100 { playback.seek(0.003 * Double(i)) }
        #expect(abs(playback.time - 0.3) < 0.0001)
        for _ in 0..<300 where playback.target != nil {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(!playback.failed)
        #expect(playback.target == nil)
        #expect(abs(playback.time - 0.3) < 0.001)
        #expect(playback.issuedSeeks <= 2)
        for event in take.frames {
            playback.seek(event.seconds)
            for _ in 0..<300 where playback.target != nil {
                try await Task.sleep(for: .milliseconds(4))
            }
            #expect(playback.target == nil && !playback.failed)
            #expect(playback.time == event.seconds)
            #expect(replay.sample(at: playback.time).index == replay.index(at: event.seconds))
        }
        playback.seek(0.3)
        playback.setRate(0.5)
        playback.play()
        for _ in 0..<300 where playback.time < 0.32 { try await Task.sleep(for: .milliseconds(10)) }
        playback.pause()
        #expect(playback.time >= 0.32)
        let held = playback.time
        try await Task.sleep(for: .milliseconds(50))
        #expect(abs(playback.time - held) < 0.001)
        playback.seek(0.2)
        playback.close()
        await Task.yield()
        #expect(playback.player.currentItem == nil)
        #expect(!playback.playing && playback.target == nil)
    }

    @Test func backpressureRetriesUntilAcceptedAndPropagatesFailure() async throws {
        var attempts = 0
        try await TakeMovie.appendWhenReady {
            attempts += 1
            return attempts == 3
        }
        #expect(attempts == 3)
        await #expect(throws: MovieProblem.pixels) {
            try await TakeMovie.appendWhenReady { throw MovieProblem.pixels }
        }
        await #expect(throws: MovieProblem.stalled) {
            try await TakeMovie.appendWhenReady(timeout: .zero) { false }
        }
        let work = Task {
            try await TakeMovie.appendWhenReady {
                withUnsafeCurrentTask { $0?.cancel() }
                return false
            }
        }
        await #expect(throws: CancellationError.self) { try await work.value }
    }

    @available(macOS 26.0, *)
    @Test func interruptedMovieLeavesNoPartialFile() async throws {
        let replay = PreparedReplay(try shortTake())
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".mov")
        let work = Task {
            try await TakeMovie(replay, format: .standard, width: 640).write(to: url) { progress in
                if progress > 0 { withUnsafeCurrentTask { $0?.cancel() } }
            }
        }
        await #expect(throws: CancellationError.self) { try await work.value }
        #expect(!FileManager.default.fileExists(atPath: url.path))
    }
}
