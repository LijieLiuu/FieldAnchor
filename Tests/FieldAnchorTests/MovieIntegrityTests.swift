import AVFoundation
import Foundation
import Testing
import VideoToolbox
@testable import FieldAnchor

@Suite("Movie timing and camera integrity", .serialized)
struct MovieIntegrityTests {
    private func fixture() throws -> SpatialTake {
        let source = try TrackingScenario.hiddenStop.makeTake()
        return try SpatialTake(source: source.source, kind: source.kind, center: source.center,
                               extent: source.extent, parameters: source.parameters,
                               frames: Array(source.frames.prefix(7))) // 0.2 s
    }

    /// Supply optional pose metadata for each clip. A separate
    /// writer lets these tests retime or reframe samples without app-side validation.
    @available(macOS 26, *)
    static func write(_ take: SpatialTake?, frames: [Int64], end: Int64, to url: URL,
                       stretch: Bool = false, crop: Bool = false) async throws {
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        if let take {
            let entry = AVMutableMetadataItem()
            entry.keySpace = .quickTimeMetadata
            entry.key = TakeMovie.metadataKey as NSString
            entry.value = String(decoding: try take.encode(), as: UTF8.self) as NSString
            entry.dataType = kCMMetadataBaseDataType_UTF8 as String
            writer.metadata = [entry]
        }
        writer.movieTimeScale = 60_000
        var settings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: 320, AVVideoHeightKey: 180
        ]
        if stretch {
            settings[AVVideoPixelAspectRatioKey] = [
                AVVideoPixelAspectRatioHorizontalSpacingKey: 2, AVVideoPixelAspectRatioVerticalSpacingKey: 1
            ]
        }
        if crop {
            settings[AVVideoCleanApertureKey] = [
                AVVideoCleanApertureWidthKey: 160, AVVideoCleanApertureHeightKey: 180,
                AVVideoCleanApertureHorizontalOffsetKey: 50, AVVideoCleanApertureVerticalOffsetKey: 0
            ]
        }
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
        input.mediaTimeScale = 60_000
        let attributes = CVPixelBufferCreationAttributes(pixelFormatType: .init(rawValue: kCVPixelFormatType_32BGRA),
                                                         size: .init(width: 320, height: 180))
        let receiver = writer.inputPixelBufferReceiver(for: input, pixelBufferAttributes: attributes)
        try writer.start()
        writer.startSession(atSourceTime: .zero)
        let pool = try #require(receiver.pixelBufferPool)
        for t in frames {
            var buffer = try pool.makeMutablePixelBuffer()
            buffer.accessUnsafeMutableRawPlaneBytes { planes in
                for plane in planes { plane.bytes.initializeMemory(as: UInt8.self, repeating: 0) }
            }
            let pixels = CVReadOnlyPixelBuffer(buffer)
            try await TakeMovie.appendWhenReady {
                try receiver.appendImmediately(pixels, with: CMTime(value: t, timescale: 60_000))
            }
        }
        writer.endSession(atSourceTime: CMTime(value: end, timescale: 60_000))
        receiver.finish()
        await writer.finishWriting()
        try #require(writer.status == .completed)
    }

    @available(macOS 26, *)
    @Test func rejectsReframedMoviesEvenWhenThePresentationSizeIsUnchanged() async throws {
        let take = try fixture()
        let pts: [Int64] = [0, 2000, 4000, 6000, 8000, 10000]
        for (stretch, crop) in [(true, false), (false, true), (true, true)] {
            let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".mov")
            defer { try? FileManager.default.removeItem(at: url) }
            try await Self.write(take, frames: pts, end: 12000, to: url, stretch: stretch, crop: crop)
            let tracks = try await TakeMovie.asset(url).loadTracks(withMediaType: .video)
            let track = try #require(tracks.first)
            let descriptions = try await track.load(.formatDescriptions)
            let video = try #require(descriptions.first)
            #expect(video.dimensions.width == 320 && video.dimensions.height == 180)
            let width = (crop ? 160 : 320) * (stretch ? 2 : 1)
            #expect(video.presentationDimensions() == CGSize(width: width, height: 180))
            #expect(video.cleanAperture(originIsAtTopLeft: true).minX == (crop ? 130 : 0))
            await #expect(throws: MovieProblem.unsupported) { try await TakeMovie.inspect(url) }
        }
    }

    @available(macOS 26, *)
    @Test func rejectsMissingRetimedAndExtraFramesAndIncorrectEnd() async throws {
        let take = try fixture()
        let pts: [Int64] = [0, 2000, 4000, 6000, 8000, 10000]
        let cases: [([Int64], Int64)] = [
            (pts, 12000),
            ([0, 2000, 6000, 8000, 10000], 12000),
            ([0, 2000, 5000, 6000, 8000, 10000], 12000),
            (pts + [11000], 12000),
            (pts, 11999)
        ]
        for (frames, end) in cases {
            let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".mov")
            defer { try? FileManager.default.removeItem(at: url) }
            try await Self.write(take, frames: frames, end: end, to: url)
            let asset = TakeMovie.asset(url)
            try #require(try await asset.load(.duration) == CMTime(value: end, timescale: 60_000))
            if frames == pts && end == 12000 {
                #expect(try await TakeMovie.read(url) == take)
            } else {
                await #expect(throws: MovieProblem.duration) { try await TakeMovie.inspect(url) }
            }
        }
    }

    @Test func cancelledInspectionStopsBeforeOpeningTheFile() async {
        let missing = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".mov")
        let request = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await TakeMovie.inspect(missing)
        }
        await #expect(throws: CancellationError.self) { try await request.value }
    }

    /// Replace exactly one fixed-width field in a generated QuickTime box.
    /// The compressed pictures, timestamps and pose metadata stay intact.
    private func replacing(_ key: String, old: Int32, new: Int32, in data: Data) throws -> Data {
        func bytes(_ value: Int32) -> Data { withUnsafeBytes(of: value.bigEndian) { Data($0) } }
        let flags = key == "hfov" ? Data() : bytes(0)
        // The clean aperture dimensions box has a height after the width.
        let length = 12 + flags.count + (key == "clef" ? 4 : 0)
        let header = bytes(Int32(length)) + Data(key.utf8) + flags
        let target = header + bytes(old)
        let match = try #require(data.range(of: target))
        try #require(data.range(of: target, options: .backwards) == match)
        var copy = data
        copy.replaceSubrange(match, with: header + bytes(new))
        return copy
    }

    @available(macOS 26, *)
    @Test func rejectsScaledTracksWithUnchangedSampleGeometry() async throws {
        let replay = PreparedReplay(try fixture())
        for format in [TakeMovie.Format.standard, .spatial] {
            if format == .spatial && !VTIsStereoMVHEVCEncodeSupported() { continue }
            let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".mov")
            let copy = url.deletingPathExtension().appendingPathExtension("scaled.mov")
            defer {
                try? FileManager.default.removeItem(at: url)
                try? FileManager.default.removeItem(at: copy)
            }
            try await TakeMovie(replay, format: format, width: 320).write(to: url)
            // The track's clef width uses 16.16 fixed point, independent of the sample description.
            try replacing("clef", old: 320 << 16, new: 640 << 16, in: Data(contentsOf: url)).write(to: copy)
            let tracks = try await TakeMovie.asset(copy).loadTracks(withMediaType: .video)
            let track = try #require(tracks.first)
            let descriptions = try await track.load(.formatDescriptions)
            let video = try #require(descriptions.first)
            #expect(video.presentationDimensions() == CGSize(width: 320, height: 180))
            #expect(try await track.load(.naturalSize) == CGSize(width: 640, height: 180))
            await #expect(throws: MovieProblem.unsupported) { try await TakeMovie.inspect(copy) }
        }
    }

    @available(macOS 26, *)
    @Test(.enabled(if: VTIsStereoMVHEVCEncodeSupported(), "Requires spatial MV-HEVC encoding"))
    func checksCameraValuesBeforeStereoPlayback() async throws {
        let replay = PreparedReplay(try fixture())
        let adjustment = StageCamera(movie: replay).disparityAdjustment
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".mov")
        defer { try? FileManager.default.removeItem(at: url) }
        try await TakeMovie(replay, format: .spatial, width: 640).write(to: url)
        let original = try Data(contentsOf: url)
        let cases: [(String, Int32, Int32)] = [
            ("blin", 12_000, 0), ("blin", 12_000, 64_000),
            ("hfov", 54_000, 0), ("hfov", 54_000, 120_000),
            ("dadj", adjustment, -700), ("dadj", adjustment, 0), ("dadj", adjustment, 230)
        ]
        for (key, old, new) in cases {
            let copy = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".mov")
            defer { try? FileManager.default.removeItem(at: copy) }
            try replacing(key, old: old, new: new, in: original).write(to: copy)
            await #expect(throws: MovieProblem.self) { try await TakeMovie.inspect(copy) }
        }

        // A different filter can legitimately have used another camera
        // distance. Enforce an exact adjustment only on writer readback.
        let other = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".mov")
        defer { try? FileManager.default.removeItem(at: other) }
        try replacing("dadj", old: adjustment, new: adjustment - 1, in: original).write(to: other)
        #expect(try await TakeMovie.read(other) == replay.take)
        await #expect(throws: MovieProblem.calibration) {
            try await TakeMovie.inspect(other, expectedAdjustment: adjustment)
        }
    }
}
