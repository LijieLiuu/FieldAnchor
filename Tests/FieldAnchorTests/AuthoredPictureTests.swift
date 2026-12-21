import AVFoundation
import CoreImage
import Foundation
import Testing
import VideoToolbox
@testable import FieldAnchor

@Suite("Single-view timing for authored movies", .serialized)
struct AuthoredPictureTests {
    /// Six distinct poses. Frame 6 starts at tick 10,000 and ends at 10,001.
    private func fixture() throws -> SpatialTake {
        var frames = [SpatialTake.Frame]()
        for (index, us) in [0, 33_333, 66_667, 100_000, 133_333, 166_667].enumerated() {
            let t = Float(index)
            let pose = SpatialTake.Pose(position: [0.015 * t, 0.002 * t * t, 0], rotation: [0, 0, 0, 1])
            frames.append(.init(timeUs: us, event: .pose, observation: pose, reference: pose))
        }
        frames.append(.init(timeUs: 166_676, event: .end, observation: nil, reference: frames.last?.reference))
        return try SpatialTake(source: .synthetic, kind: .box, center: [0, 0.05, 0], extent: [0.18, 0.1, 0.12],
                               parameters: .defaults, frames: frames)
    }

    private func raster(_ image: CGImage) throws -> Data {
        try #require(image.width == 320 && image.height == 180 && image.bitsPerPixel == 32)
        try #require(image.colorSpace?.name == CGColorSpace.sRGB)
        let bytes = try #require(image.dataProvider?.data as Data?)
        // Ignore row padding, which need not be identical across allocations.
        let width = image.width * 4
        var result = Data(capacity: width * image.height)
        for y in 0..<image.height {
            let start = y * image.bytesPerRow
            result.append(bytes[start..<(start + width)])
        }
        return result
    }

    /// A separate asset, uninterrupted decode, independent Core Image context
    /// and hard-coded PTS. Neither the indexed reader nor its time math is used.
    @available(macOS 26, *)
    private func sequential(_ url: URL) async throws -> [Data] {
        try await MovieReaderPool.shared.read { try await decodeContinuously(url) }
    }

    @available(macOS 26, *)
    private func decodeContinuously(_ url: URL) async throws -> [Data] {
        let asset = TakeMovie.asset(url)
        let tracks = try await asset.loadTracks(withMediaType: .video)
        let track = try #require(tracks.first)
        let end = try await track.load(.timeRange).end
        try #require(end == CMTime(value: 10_001, timescale: 60_000))
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA
        ])
        let provider = reader.outputProvider(for: output)
        let context = CIContext()
        let rgb = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        try reader.start()
        defer { if reader.status == .reading { reader.cancelReading() } }
        var images = [Data]()
        while let sample = try await provider.movieSample() {
            let pts = CMTime(value: Int64(2_000 * images.count), timescale: 60_000)
            try #require(sample.presentationTimeStamp == pts)
            guard case let .pixelBuffer(surface) = sample.content else { throw StereoMovieFrame.Problem.picture }
            let image = surface.withUnsafeBuffer { raw in
                context.createCGImage(CIImage(cvPixelBuffer: raw), from: CGRect(x: 0, y: 0, width: 320, height: 180),
                                      format: .RGBA8, colorSpace: rgb, deferred: false)
            }
            images.append(try raster(#require(image)))
        }
        try #require(reader.status == .completed && images.count == 6 && Set(images).count == 6)
        return images
    }

    @available(macOS 26, *)
    private func check(_ format: TakeMovie.Format) async throws {
        let take = try fixture()
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".mov")
        defer { try? FileManager.default.removeItem(at: url) }
        try await TakeMovie(PreparedReplay(take), format: format, width: 320).write(to: url)
        let expected = try await sequential(url)
        let file = ScopedFile(url)
        let original = try await file.take()
        let cases = [(0, 0), (33_332, 0), (33_333, 1), (66_667, 2), (100_000, 3),
                     (166_666, 4), (166_667, 5), (166_676, 5)]
        for (us, index) in cases.reversed() {
            let frame = StereoMovieFrame(file: file, take: original, time: Double(us) / 1_000_000)
            let pictures = try await frame.timingImages(format: format)
            #expect(try raster(pictures.active) == expected[index])
            if index == 5 { #expect(pictures.following == nil) }
            else { #expect(try raster(#require(pictures.following)) == expected[index + 1]) }
        }
    }

    @available(macOS 26, *)
    @Test func standardPicturesMatchContinuousDecode() async throws {
        try await check(.standard)
    }

    @available(macOS 26, *)
    @Test(.enabled(if: VTIsStereoMVHEVCEncodeSupported(), "Requires an MV-HEVC encoder to make the fixture"))
    func spatialBasePicturesMatchContinuousDecode() async throws {
        try await check(.spatial)
    }

    @available(macOS 26, *)
    @Test func independentWindowsAgreeWithContinuousDecodeThroughCancellationAndFailure() async throws {
        let take = try fixture()
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".mov")
        defer { try? FileManager.default.removeItem(at: url) }
        try await TakeMovie(PreparedReplay(take), format: .standard, width: 320).write(to: url)
        let expected = try await sequential(url)
        let times = [0.166676, 0.1, 0.133333, 0.066667, 0, 0.033333]
        let indices = [5, 3, 4, 2, 0, 1]
        try await withThrowingTaskGroup(of: Int.self) { group in
            for i in 0..<18 {
                let n = i % indices.count
                let frame = StereoMovieFrame(file: ScopedFile(url), take: take, time: times[n])
                group.addTask {
                    if i == 6 {
                        withUnsafeCurrentTask { $0?.cancel() }
                        await #expect(throws: CancellationError.self) {
                            try await frame.timingImages(format: .standard)
                        }
                        return 0
                    }
                    if i == 11 {
                        await #expect(throws: StereoMovieFrame.Problem.changed) {
                            try await frame.timingImages(format: .spatial)
                        }
                        return 0
                    }
                    let result = try await frame.timingImages(format: .standard)
                    let index = indices[n]
                    #expect(try raster(result.active) == expected[index])
                    if index == 5 { #expect(result.following == nil) }
                    else { #expect(try raster(#require(result.following)) == expected[index + 1]) }
                    return 1
                }
            }
            var complete = 0
            for try await count in group { complete += count }
            #expect(complete == 16)
        }
        let last = StereoMovieFrame(file: ScopedFile(url), take: take, time: 0.166667)
        #expect(try await raster(last.timingImages(format: .standard).active) == expected[5])
    }

    @available(macOS 26, *)
    @Test func missingFileCanRecoverOnItsOriginalGrant() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".mov")
        let away = url.appendingPathExtension("away")
        defer {
            try? FileManager.default.removeItem(at: url)
            try? FileManager.default.removeItem(at: away)
        }
        try await TakeMovie(PreparedReplay(fixture()), format: .standard, width: 320).write(to: url)
        let file = ScopedFile(url)
        let frame = StereoMovieFrame(file: file, take: try await file.take(), time: 0.166666)
        let before = try await frame.timingImages(format: .standard)
        try FileManager.default.moveItem(at: url, to: away)
        await #expect(throws: CocoaError.self) { try await frame.timingImages(format: .standard) }
        try FileManager.default.moveItem(at: away, to: url)
        let after = try await frame.timingImages(format: .standard)
        #expect(try raster(before.active) == raster(after.active))
        #expect(try raster(#require(before.following)) == raster(#require(after.following)))
    }

    @available(macOS 26, *)
    @Test func wrongFormatTakeAndReplacedFileCannotSupplyPictures() async throws {
        let take = try fixture()
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".mov")
        defer { try? FileManager.default.removeItem(at: url) }
        try await TakeMovie(PreparedReplay(take), format: .standard, width: 320).write(to: url)
        let file = ScopedFile(url)
        let original = try await file.take()
        let frame = StereoMovieFrame(file: file, take: original, time: 0.1)
        let wrong = StereoMovieFrame(file: file, take: try original.withParameters(StabilizerPreset.smooth.parameters),
                                     time: 0.1)
        await #expect(throws: StereoMovieFrame.Problem.changed) { try await frame.timingImages(format: .spatial) }
        await #expect(throws: StereoMovieFrame.Problem.changed) { try await wrong.timingImages(format: .standard) }
        try Data(contentsOf: url).write(to: url, options: .atomic)
        await #expect(throws: StereoMovieFrame.Problem.changed) { try await frame.timingImages(format: .standard) }
        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await frame.timingImages(format: .standard)
        }
        await #expect(throws: CancellationError.self) { try await cancelled.value }
    }

    @available(macOS 26, *)
    @Test func aMissingSuccessorCannotMasqueradeAsTheEnd() async throws {
        let take = try fixture()
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".mov")
        defer { try? FileManager.default.removeItem(at: url) }
        try await MovieIntegrityTests.write(take, frames: [0, 2_000, 4_000, 6_000, 8_000], end: 10_001, to: url)
        let frame = StereoMovieFrame(file: ScopedFile(url), take: take, time: 0.166666)
        await #expect(throws: MovieProblem.duration) { try await frame.timingImages(format: .standard) }
    }
}
