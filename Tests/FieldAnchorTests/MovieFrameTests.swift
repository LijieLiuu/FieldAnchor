import AVFoundation
import Foundation
import Testing
import VideoToolbox
@testable import FieldAnchor

@Suite("Authored image and pose timing", .serialized)
struct MovieFrameTests {
    @Test @MainActor func playbackRequiresALocalMovie() {
        let json = FileManager.default.temporaryDirectory.appendingPathComponent("input.json")
        let file = ScopedFile(json)
        #expect(file.movieAsset == nil)
        #expect(MoviePlayback(file: file, duration: 1) == nil)
    }

    @Test func everyBoundaryOverOneMinute() {
        for index in 1..<1800 {
            let time = (Double(index) / 30 * 1_000_000).rounded() / 1_000_000
            let before = MovieFrameTime(at: time - 1e-6, duration: 60)
            let current = MovieFrameTime(at: time, duration: 60)
            #expect(before.index == index - 1 && before.offsetMS > 33)
            // Scrubbing may stop a single representable value before the
            // arrival. Replay holds the preceding pose up to the exact tick.
            let justBefore = MovieFrameTime(at: time.nextDown, duration: 60)
            #expect(justBefore.index == index - 1 && justBefore.playheadSeconds < time)
            #expect(current.playheadSeconds == time)
            #expect(MovieFrameTime(at: time.nextUp, duration: 60).index == index)
            #expect(current.index == index && current.offsetMS == 0)
            #expect(current.count == 1800 && current.poseSampleTime == time)
        }
        let end = MovieFrameTime(at: 60, duration: 60)
        #expect(end.index == 1799 && end.offsetMS > 33)
    }

    @Test func aFractionOfAMediaTickCanDecideTheLastImage() {
        let exact = MovieFrameTime(at: 0.100008, duration: 0.100008)
        let tail = MovieFrameTime(at: 0.100009, duration: 0.100009)
        #expect(exact.count == 3 && exact.index == 2)
        #expect(tail.count == 4 && tail.index == 3)
        #expect(abs(tail.offsetMS - 0.009) < 1e-8)
    }

    @Test func aRoundedAwayPoseDoesNotMoveTheCamera() throws {
        func replay(end: Int, motion: Float) throws -> PreparedReplay {
            let start = SpatialTake.Pose(position: .zero, rotation: [0, 0, 0, 1])
            let moved = SpatialTake.Pose(position: [0, motion, 0], rotation: start.rotation)
            return PreparedReplay(try SpatialTake(source: .arkit, kind: .box, center: [0, 0.05, 0],
                extent: [0.15, 0.1, 0.15], parameters: .defaults, frames: [
                    .init(timeUs: 0, event: .pose, observation: start, reference: nil),
                    .init(timeUs: 100_000, event: .pose, observation: moved, reference: nil),
                    .init(timeUs: end, event: .end, observation: nil, reference: nil)
                ]))
        }
        let still = try replay(end: 100_008, motion: 0)
        let rounded = try replay(end: 100_008, motion: 0.04)
        let lastTick = try replay(end: 100_009, motion: 0.04)
        #expect(StageCamera(movie: still) == StageCamera(movie: rounded))
        #expect(StageCamera(movie: still) != StageCamera(movie: lastTick))
        #expect(StageCamera(movie: rounded, including: 0.1) == StageCamera(movie: lastTick))
    }

    @Test @MainActor func frameSelectionKeepsTheOriginalTakeAfterRetuningOrSwitchingWindows() throws {
        let model = AppModel()
        defer { model.disappear() }
        model.startDemo(.blind)
        #expect(StudioSheet.inspectingMovie(model) == nil)
        let source = model.replay
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".mov")
        let file = ScopedFile(url)
        model.install(source, name: "Original", file: file, format: .spatial)
        model.apply(StabilizerPreset.smooth.parameters)
        model.seek(1.623456)
        guard case let .movieFrame(snapshot) = StudioSheet.inspectingMovie(model) else {
            Issue.record("A spatial movie must allow a frame snapshot")
            return
        }
        #expect(!model.playing)
        model.startDemo(.delay)
        #expect(model.movie == nil)
        #expect(snapshot.file === file && snapshot.take == source.take)
        #expect(snapshot.timing.time == 1.623456)
        #expect(snapshot.timing.index == 48 && snapshot.timing.count == 240)
        #expect(snapshot.timing.poseSampleTime == 1.6)
        #expect(abs(snapshot.timing.offsetMS - 23.456) < 1e-8)
    }

    @available(macOS 26.0, *)
    @Test(.enabled(if: VTIsStereoMVHEVCEncodeSupported() && VTIsStereoMVHEVCDecodeSupported(),
                   "Needs both MV-HEVC encoding and decoding"))
    @MainActor func snapshotUsesTheImportedAssetWhenThePathIsReplaced() async throws {
        let src = try TrackingScenario.hiddenStop.makeTake()
        let take = try SpatialTake(source: .synthetic, kind: src.kind, center: src.center, extent: src.extent,
                                   parameters: src.parameters, frames: Array(src.frames.prefix(5)))
        let replay = PreparedReplay(take)
        let dir = FileManager.default.temporaryDirectory
        let url = dir.appendingPathComponent(UUID().uuidString + ".mov")
        let replacement = dir.appendingPathComponent(UUID().uuidString + ".mov")
        defer {
            try? FileManager.default.removeItem(at: url)
            try? FileManager.default.removeItem(at: replacement)
        }
        try await TakeMovie(replay, format: .spatial, width: 320).write(to: url)
        try await TakeMovie(replay, format: .spatial, width: 640).write(to: replacement)
        let file = ScopedFile(url)
        let original = try await file.take()
        let playback = try #require(MoviePlayback(file: file, duration: original.duration, format: .spatial))
        #expect(playback.player.currentItem?.asset === file.movieAsset)
        let frame = StereoMovieFrame(file: file, take: original, time: 0)
        let captured = try await StereoStill(frame: frame)
        #expect(captured.belongs(to: frame))
        let second = try #require(frame.selecting(1))
        #expect(!captured.belongs(to: second))
        let another = try await StereoStill(frame: second)
        #expect(another.index == 1 && another.pts == second.timing.pts)
        if SpatialPhoto.isSupported {
            let photo = try await another.prepare()
            #expect(!photo.decoded.isExternal && photo.quality == .standard)
        }
        try Data(contentsOf: replacement).write(to: url, options: .atomic)
        playback.close()
        // Keep the already-open read-only snapshot, but never freeze it
        // under a newer path identity, even on returning from the timeline.
        await #expect(throws: ExternalStereoMovie.Problem.changed) { try await captured.prepare() }
        let reopened = try await StereoStill(frame: frame)
        await #expect(throws: ExternalStereoMovie.Problem.changed) { try await reopened.prepare() }
        let before = try await frame.decode()
        let after = try await StereoMovieFrame(file: ScopedFile(url), take: original, time: 0).decode()
        #expect(before.left.width == 320 && after.left.width == 640)
    }

    @available(macOS 26.0, *)
    @Test(.enabled(if: VTIsStereoMVHEVCEncodeSupported() && VTIsStereoMVHEVCDecodeSupported(),
                   "Needs both MV-HEVC encoding and decoding"))
    func exactPTSForBothEyesAndPartialLastImage() async throws {
        let source = try TrackingScenario.hiddenStop.makeTake()
        var frames = Array(source.frames.prefix(5))
        frames.append(.init(timeUs: 166_676, event: .removed, observation: nil, reference: frames.last?.reference))
        let take = try SpatialTake(source: .synthetic, kind: source.kind, center: source.center, extent: source.extent,
                                   parameters: source.parameters, frames: frames)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".mov")
        defer { try? FileManager.default.removeItem(at: url) }
        try await TakeMovie(PreparedReplay(take), format: .spatial, width: 640).write(to: url)
        let file = ScopedFile(url)
        for time in [0.0, 0.033332, 0.033333, 0.099999, 0.1, 0.166666, 0.166667, take.duration] {
            let frame = StereoMovieFrame(file: file, take: take, time: time)
            let pair = try await frame.decode()
            #expect(pair.left.width == 640 && pair.right.height == 360)
            #expect(abs(pair.focalPixels - 320 / tan(27 * Double.pi / 180)) < 0.001)
            #expect(pair.baselineMeters == 0.012 && pair.adjustment > 0)
            #expect((pair.medianDisparity ?? 0) > 0)
        }
        let wrong = StereoMovieFrame(file: file, take: source, time: 0)
        await #expect(throws: StereoMovieFrame.Problem.changed) { try await wrong.decode() }
        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await wrong.decode()
        }
        await #expect(throws: CancellationError.self) { try await cancelled.value }
    }
}
