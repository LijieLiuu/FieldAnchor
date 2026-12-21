import AVFoundation
import Foundation
import QuartzCore
import Testing
import VideoToolbox
@testable import FieldAnchor

@Suite("Movie import and studio transport", .serialized)
@MainActor
struct MediaIntegrationTests {
    /// Crossing either boundary by even one media tick changes the selected event.
    /// The terminal removal at 143456 µs rounds down to 143450 µs on the movie clock.
    private func fixture() throws -> SpatialTake {
        let source = try TrackingScenario.hiddenStop.makeTake()
        var frames = Array(source.frames.prefix(5))
        frames[1] = .init(timeUs: 33_333, event: .unavailable, observation: nil, reference: frames[1].reference)
        frames.append(.init(timeUs: 143_456, event: .removed, observation: nil, reference: frames[4].reference))
        return try SpatialTake(source: source.source, kind: source.kind, center: source.center,
                               extent: source.extent, parameters: source.parameters, frames: frames)
    }

    private func waitFor(_ ready: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while !ready() {
            try #require(ContinuousClock.now < deadline, "Timed out waiting for the media operation")
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    @available(macOS 26.0, *)
    @Test func onlyOnePortalCanPresentTheSamePlayer() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".mov")
        defer { try? FileManager.default.removeItem(at: url) }
        let replay = PreparedReplay(try fixture())
        // Exercise the presentation gate with a local item on Macs without stereo encoding.
        try await TakeMovie(replay, format: .standard, width: 320).write(to: url)
        let movie = try #require(MoviePlayback(file: ScopedFile(url), duration: replay.duration, format: .spatial))
        let a = UUID(), b = UUID()
        movie.claimPortal(a)
        movie.claimPortal(b)
        movie.releasePortal(b)
        #expect(movie.portalOwner == a)
        movie.releasePortal(a)
        movie.claimPortal(b)
        movie.releasePortal(a)
        #expect(movie.portalOwner == b)
        movie.close()
        movie.claimPortal(a)
        #expect(movie.portalOwner == nil)
    }

    @Test func roundedImageBoundariesCoverTheEntireMinute() {
        for i in 1..<1800 {
            let us = Int((Double(i) * 1_000_000 / 30).rounded())
            let before = MovieFrameTime.seekTime(for: Double(us - 1) / 1_000_000, duration: 60)
            let at = MovieFrameTime.seekTime(for: Double(us) / 1_000_000, duration: 60)
            #expect(before.value == Int64(i * 2000 - 1))
            #expect(at.value == Int64(i * 2000))
        }
    }

    @available(macOS 26.0, *)
    @Test func standardMovie() async throws {
        try await exerciseTransport(.standard)
    }

    @available(macOS 26.0, *)
    @Test(.enabled(if: VTIsStereoMVHEVCEncodeSupported() && VTIsStereoMVHEVCDecodeSupported(),
                   "Requires a stereo MV-HEVC encoder and decoder"))
    func spatialMovie() async throws {
        try await exerciseTransport(.spatial)
    }

    @available(macOS 26.0, *)
    private func exerciseTransport(_ format: TakeMovie.Format) async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".mov")
        defer { try? FileManager.default.removeItem(at: url) }
        let replay = PreparedReplay(try fixture())
        try await TakeMovie(replay, format: format, width: 640).write(to: url)
        let studio = AppModel()
        defer { studio.disappear() }
        studio.files.open(url, in: studio)
        try await studio.files.requireFinishedPreparation()
        try #require(studio.files.problem == nil)
        let movie = try #require(studio.movie)
        #expect(movie.format == format)
        #expect(studio.replay.take == replay.take)

        for us in [33_332, 33_333, 66_666, 66_667, 99_999, 100_000] {
            let desired = Double(us) / 1_000_000
            studio.seek(desired)
            try await waitFor { movie.target == nil }
            studio.tick(at: CACurrentMediaTime())
            let expected = us < 33_333 ? 0 : us < 66_667 ? 1 : us < 100_000 ? 2 : 3
            let actual = movie.player.currentTime().convertScale(30, method: .roundTowardNegativeInfinity)
            #expect(actual.value == Int64(expected))
            #expect(studio.frame.time == desired && studio.frame.index == expected)
        }
        let overview = studio.camera
        studio.toggleCloseUp()
        #expect(studio.inspectingPose && !movie.playing && studio.frame.time == 0.1)
        studio.originalVideo = true
        #expect(!studio.inspectingPose && !studio.canInspectPose && studio.previewCamera == overview)
        studio.originalVideo = false

        // A system pause or another window wins over the original drag,
        // including while AVPlayer is still chasing its first seek.
        studio.play()
        let interrupted = try #require(studio.beginScrub(in: studio.takeID))
        studio.scrub(to: 0.043210, owner: interrupted)
        #expect(movie.target == 0.043210)
        studio.toggleCloseUp()
        #expect(!studio.inspectingPose && !studio.canInspectPose)
        studio.pause()
        studio.scrub(to: 0.092, owner: interrupted)
        studio.finishScrub(interrupted, at: 0.096)
        try await waitFor { movie.target == nil }
        studio.tick(at: CACurrentMediaTime())
        #expect(!studio.playing && studio.frame.time == 0.043210)
        #expect(movie.player.currentTime().convertScale(30, method: .roundTowardNegativeInfinity).value == 1)

        let held = try #require(studio.beginScrub(in: studio.takeID))
        let count = movie.issuedSeeks
        studio.finishScrub(held, at: 0.043210)
        #expect(movie.target == nil && count == movie.issuedSeeks)
        studio.seek(0)
        try await waitFor { movie.target == nil }
        for direction in [1, -1] {
            for step in 1..<replay.take.frames.count {
                studio.step(direction)
                try await waitFor { movie.target == nil }
                studio.tick(at: CACurrentMediaTime())
                let index = direction > 0 ? step : replay.take.frames.count - step - 1
                let event = replay.take.frames[index]
                #expect(studio.frame.index == index)
                #expect(studio.frame.time == event.seconds)
                #expect(studio.frame.state.trackingState == replay.sample(at: event.seconds).state.trackingState)
                if index < replay.take.frames.count - 1 {
                    #expect(abs(movie.player.currentTime().seconds - Double(index) / 30) < 0.000001)
                }
            }
        }
        studio.toggleLoop()
        studio.play()
        try await waitFor {
            studio.tick(at: CACurrentMediaTime())
            return !studio.playing
        }
        #expect(!movie.failed)
        #expect(studio.frame.time == replay.duration)
        #expect(studio.frame.state.trackingState == .lost)
        // The last 100 microseconds still belong to this take. With looping
        // off, resume toward the removal instead of rewinding to the start.
        studio.seek(replay.duration - 0.00005)
        try await waitFor { movie.target == nil }
        let issued = movie.issuedSeeks
        studio.play()
        #expect(movie.target == nil)
        try await waitFor {
            studio.tick(at: CACurrentMediaTime())
            return !studio.playing
        }
        #expect(movie.issuedSeeks == issued)
        #expect(!movie.failed)
        #expect(studio.frame.time == replay.duration)
        #expect(studio.frame.state.trackingState == .lost)
        // Play from the end must restart. The following natural end must loop.
        let previous = movie.issuedSeeks
        studio.toggleLoop()
        studio.play()
        try await waitFor {
            studio.tick(at: CACurrentMediaTime())
            return movie.issuedSeeks >= previous + 2 && movie.target == nil
        }
        #expect(studio.playing && !movie.failed)
    }

    @available(macOS 26.0, *)
    @Test func exactTimeAndOriginalCustomFilterStayOnTheSameImage() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".mov")
        defer { try? FileManager.default.removeItem(at: url) }
        var custom = StabilizerParameters.defaults
        custom.predictionBeta = 0.071
        custom.predictionLeadTime = 0.051
        let replay = PreparedReplay(try fixture().withParameters(custom))
        try await TakeMovie(replay, format: .standard, width: 320).write(to: url)
        let studio = AppModel()
        defer { studio.disappear() }
        studio.files.open(url, in: studio)
        try await studio.files.requireFinishedPreparation()
        let movie = try #require(studio.movie)
        let id = studio.takeID
        let seconds = try #require(ReplayTime.parse("0.143455", duration: movie.duration))
        studio.play()
        studio.go(to: seconds, in: id)
        try await waitFor { movie.target == nil }
        let count = movie.issuedSeeks
        let center = studio.frame.state.displayWorldTransform.translation
        studio.apply(StabilizerPreset.smooth.parameters)
        #expect(studio.parameters != custom)
        studio.apply(studio.replay.take.parameters)
        #expect(studio.parameters == custom && studio.preset == nil)
        #expect(studio.takeID == id && studio.movie === movie)
        #expect(!movie.playing && movie.issuedSeeks == count)
        #expect(studio.frame.time == seconds && studio.frame.state.hasPose)
        #expect(studio.frame.state.displayWorldTransform.translation == center)
        let image = MovieFrameTime(at: seconds, duration: movie.duration)
        #expect(image.index == 4)
        studio.go(to: image.poseSampleTime, in: id)
        try await waitFor { movie.target == nil }
        #expect(studio.frame.time == 0.133333)
        #expect(movie.player.currentTime().convertScale(30, method: .roundTowardNegativeInfinity).value == 4)
        studio.go(to: movie.duration, in: id)
        try await waitFor { movie.target == nil }
        #expect(!studio.frame.state.hasPose)
        #expect(studio.replay.motion(from: image.poseSampleTime, to: studio.frame) == nil)
    }

    @available(macOS 26.0, *)
    @Test func notificationOnlyFailureBelongsToOneItemEvenWithDisplayPaused() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".mov")
        defer { try? FileManager.default.removeItem(at: url) }
        let replay = PreparedReplay(try fixture())
        try await TakeMovie(replay, format: .standard, width: 320).write(to: url)
        let studio = AppModel()
        defer { studio.disappear() }
        studio.install(replay, name: "Previous", file: ScopedFile(url))
        let previous = try #require(studio.movie?.player.currentItem)
        let failure = AVPlayerItem.failedToPlayToEndTimeNotification
        NotificationCenter.default.post(name: failure, object: previous)
        // Close before the main actor can deliver the queued notification.
        studio.install(replay, name: "Current", file: ScopedFile(url))
        let player = try #require(studio.movie)
        studio.seek(0.066667)
        try await waitFor { player.target == nil }
        let current = try #require(player.player.currentItem)
        NotificationCenter.default.post(name: failure, object: previous)
        await Task.yield()
        #expect(studio.movie === player && studio.issue == nil)
        try await waitFor { current.status == .readyToPlay }
        #expect(!studio.playing)
        // AVFoundation may deliver this notification on a background queue.
        DispatchQueue.global().async {
            NotificationCenter.default.post(name: failure, object: current)
        }
        // There is no display driver or polling tick to trigger recovery.
        try await waitFor { studio.movie == nil }
        #expect(studio.issue == MovieProblem.playback.localizedDescription)
        #expect(!studio.playing && player.failed && player.player.currentItem == nil)
        #expect(studio.frame.time == 0.066667 && studio.replay.take == replay.take)
        studio.step(1)
        #expect(studio.frame.index == 3)
    }

    @available(macOS 26.0, *)
    @Test func supersededImportsAndClosingDuringSeekReleaseOwnership() async throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let url = base.appendingPathExtension("mov")
        let json = base.appendingPathExtension("json")
        defer {
            try? FileManager.default.removeItem(at: url)
            try? FileManager.default.removeItem(at: json)
        }
        let replay = PreparedReplay(try fixture())
        try await TakeMovie(replay, format: .standard, width: 640).write(to: url)
        try replay.take.encode().write(to: json)
        let studio = AppModel()
        weak var permission: ScopedFile?
        weak var initial: MoviePlayback?
        do {
            let file = ScopedFile(url)
            permission = file
            studio.install(replay, name: "Initial", file: file)
            initial = studio.movie
        }
        studio.select(.manualScripted)
        studio.select(.replayScenario)
        #expect(permission != nil && initial != nil)
        studio.files.open(json, in: studio)
        studio.files.cancel()
        studio.files.open(json, in: studio)
        studio.files.open(url, in: studio)
        try await studio.files.requireFinishedPreparation()
        try await waitFor { permission == nil && initial == nil }
        #expect(studio.files.problem == nil)
        let winner = try #require(studio.movie)
        studio.seek(0.067)
        studio.disappear()
        #expect(winner.player.currentItem == nil && winner.target == nil)
        #expect(studio.movie == nil && !studio.playing)
    }
}
