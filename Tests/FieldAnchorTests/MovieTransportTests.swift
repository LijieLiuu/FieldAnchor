import AVFoundation
import Foundation
import QuartzCore
import Testing
@testable import FieldAnchor

@Suite("Movie seek recovery", .serialized)
@MainActor
struct MovieTransportTests {
    /// Hold a decoder reply across scrubs, replacement and cancellation.
    /// No timing assumption about the real decoder is needed for these races.
    @MainActor private final class Decoder {
        var ticks: [CMTime] = []
        var pending: CheckedContinuation<Bool, Never>?

        func seek(_ player: AVPlayer, to tick: CMTime) async -> Bool {
            ticks.append(tick)
            return await withCheckedContinuation { pending = $0 }
        }

        func reply(_ success: Bool) {
            let completion = pending
            pending = nil
            completion?.resume(returning: success)
        }
    }

    @available(macOS 26, *)
    private func withMovie(_ body: (URL, PreparedReplay) async throws -> Void) async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".mov")
        defer { try? FileManager.default.removeItem(at: url) }
        let source = try TrackingScenario.hiddenStop.makeTake()
        let take = try SpatialTake(source: source.source, kind: source.kind, center: source.center,
                                   extent: source.extent, parameters: source.parameters,
                                   frames: Array(source.frames.prefix(15)))
        let replay = PreparedReplay(take)
        try await TakeMovie(replay, format: .standard, width: 320).write(to: url)
        try await body(url, replay)
    }

    private func waitFor(_ ready: () -> Bool) async throws {
        let limit = ContinuousClock.now + .seconds(5)
        while !ready() {
            try #require(ContinuousClock.now < limit, "Timed out waiting for movie transport")
            try await Task.sleep(for: .milliseconds(2))
        }
    }

    @Test func movingPlayerCannotBorrowTheFollowingPicture() {
        // A 1.5 GHz test grid expresses the exact thirds of a microsecond at
        // a 30 Hz boundary. Straddle each half-tick that can round forward.
        let offsets: [Int64] = [-1500, -1251, -1249, -751, -749, -251, -249, -1,
                                0, 1, 249, 251, 749, 751, 1249, 1251, 1500]
        var priorErrors = 0
        var mismatches = 0
        for boundary in 1..<1800 {
            for offset in offsets {
                let tick = CMTime(value: Int64(boundary) * 50_000_000 + offset, timescale: 1_500_000_000)
                let expected = offset < 0 ? boundary - 1 : boundary
                let old = (tick.seconds * 1_000_000).rounded() / 1_000_000
                let time = MovieFrameTime.replayTime(at: tick, duration: 60)
                if MovieFrameTime(at: old, duration: 60).index != expected { priorErrors += 1 }
                if MovieFrameTime(at: time, duration: 60).index != expected { mismatches += 1 }
            }
        }
        #expect(priorErrors == 7_196)
        #expect(mismatches == 0)
    }

    @Test func movingClockCannotExposeASensorEventOrRemovalBeforeItsTick() {
        let duration = 0.143459
        let end = MovieFrameTime.timestamp(duration)
        #expect(end.seconds > duration)
        for us in [75_033, 100_024, 130_000, 143_458] {
            let now = CMTime(value: Int64(us), timescale: 1_000_000)
            let before = now - CMTime(value: 1, timescale: 1_000_000_000)
            #expect(MovieFrameTime.replayTime(at: before, duration: duration) == Double(us - 1) / 1_000_000)
            #expect(MovieFrameTime.replayTime(at: now, duration: duration) == Double(us) / 1_000_000)
        }
        let finalPicture = end - CMTime(value: 1, timescale: 60_000_000)
        #expect(MovieFrameTime.replayTime(at: finalPicture, duration: duration) == 0.143458)
        #expect(MovieFrameTime.replayTime(at: end, duration: duration) == duration)
        // This 30 Hz PTS precedes its rounded authoring tick by 1/3 µs.
        let start = CMTime(value: 2, timescale: 30)
        #expect(MovieFrameTime.replayTime(at: start, duration: duration) == 0.066667)
    }

    @Test func playerEndpointCanRestoreAnUnrepresentableRemoval() {
        let duration = 0.143456
        let end = MovieFrameTime.timestamp(duration)
        #expect(end.seconds < duration)
        #expect(MovieFrameTime.replayTime(at: end, duration: duration) == duration)
        let previous = end - CMTime(value: 1, timescale: end.timescale)
        #expect(MovieFrameTime.replayTime(at: previous, duration: duration) < duration)
        // Just one additional microsecond of recording creates a fourth picture.
        let epsilon = CMTime(value: 1, timescale: 60_000_000)
        for (d, last, index) in [(0.100008, 0.099999, 2), (0.100009, 0.100008, 3)] {
            let boundary = MovieFrameTime.timestamp(d)
            let t = MovieFrameTime.replayTime(at: boundary - epsilon, duration: d)
            #expect(t == last && MovieFrameTime(at: t, duration: d).index == index)
            #expect(MovieFrameTime.replayTime(at: boundary, duration: d) == d)
        }
        for invalid in [CMTime.negativeInfinity, .indefinite, .invalid, .zero] {
            #expect(MovieFrameTime.replayTime(at: invalid, duration: duration) == 0)
        }
    }

    @Test func invalidDurationsNeverReachMediaTickArithmetic() {
        let file = ScopedFile(FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".mov"))
        for duration in [Double.nan, .infinity, -.infinity, .greatestFiniteMagnitude, 0, 0.099999, 60.000001] {
            #expect(MoviePlayback(file: file, duration: duration) == nil)
        }
    }

    @available(macOS 26, *)
    @Test func staleRepliesAndAStalledSeekCannotReplaceTheNewestEvent() async throws {
        try await withMovie { url, replay in
            let decoder = Decoder()
            var failures = 0
            let candidate = MoviePlayback(file: ScopedFile(url), duration: replay.duration,
                                          issueSeek: decoder.seek, onFailure: { failures += 1 })
            let movie = try #require(candidate)
            defer { movie.close(); decoder.reply(false) }
            movie.seek(0.033332)
            try await waitFor { decoder.pending != nil }
            let start = ContinuousClock.now
            movie.update(loops: false, at: start)
            movie.update(loops: false, at: start + .milliseconds(1_499))
            #expect(!movie.waitingForMedia)
            movie.seek(0.066667)
            movie.seek(0.143456)
            movie.setRate(0.25)
            movie.update(loops: false, at: start + .milliseconds(1_500))
            #expect(movie.waitingForMedia && !movie.failed && movie.time == 0.143456)
            decoder.reply(false)
            try await waitFor { decoder.pending != nil }
            #expect(failures == 0 && decoder.ticks.count == 2)
            // This edit changes the pose instant but shares the pending media tick.
            movie.play()
            movie.seek(0.143457)
            movie.pause()
            decoder.reply(true)
            try await waitFor { movie.target == nil }
            #expect(movie.issuedSeeks == 2 && !movie.waitingForMedia && !movie.playing)
            #expect(movie.time == 0.143457 && movie.rate == 0.25)
            #expect(decoder.ticks.last == MovieFrameTime.seekTime(for: movie.time, duration: movie.duration))
            movie.update(loops: false, at: start + .seconds(30))
            #expect(!movie.waitingForMedia)

            // Success during an ongoing drag is progress, even when the
            // image now trails the playhead and a replacement is required.
            movie.seek(0.2)
            try await waitFor { decoder.pending != nil }
            movie.update(loops: false, at: start + .seconds(31))
            movie.seek(0.300001)
            decoder.reply(true)
            try await waitFor { decoder.pending != nil }
            movie.update(loops: false, at: start + .seconds(33))
            #expect(!movie.waitingForMedia && movie.target == 0.300001)

            // An interrupted final seek must hand off the newest exact time,
            // never the last successful media tick or a previous paused pose.
            decoder.reply(false)
            try await waitFor { movie.failed }
            movie.update(loops: true)
            movie.play()
            movie.seek(0)
            #expect(failures == 1 && !movie.playing && movie.target == nil)
            #expect(movie.time == 0.300001 && !movie.waitingForMedia)
        }
    }

    @available(macOS 26, *)
    @Test func aPlayingItemWithAFrozenClockRecoversWithoutDetaching() async throws {
        try await withMovie { url, replay in
            let movie = try #require(MoviePlayback(file: ScopedFile(url), duration: replay.duration))
            defer { movie.close() }
            let player = movie.player
            movie.seek(0.111111)
            try await waitFor {
                movie.target == nil && player.status == .readyToPlay && player.currentItem?.status == .readyToPlay
            }
            // Starting the timebase and scheduling a new anchor are asynchronous.
            // Feed the same observation through the stall threshold, then
            // require a real moving AVPlayer to lift the warning.
            let tick = MovieFrameTime.seekTime(for: 0.111111, duration: replay.duration)
            movie.setRate(0.1)
            movie.play()
            let start = ContinuousClock.now
            for ms in [0, 1_499, 1_500] {
                let sample = movie.update(loops: false, at: start + .milliseconds(ms)) { _, _ in (false, tick) }
                #expect(sample == tick)
                #expect(movie.time(at: sample) == 0.111111)
                #expect(movie.time(at: .invalid) == 0.111111)
                #expect(movie.waitingForMedia == (ms == 1_500))
                #expect(movie.playing && !movie.failed)
            }
            let threshold = tick + CMTime(value: 1, timescale: 1_000)
            try await waitFor { player.currentTime() > threshold }
            #expect(movie.waitingForMedia)
            let advanced = movie.update(loops: false, at: start + .seconds(3))
            let resumed = try #require(advanced)
            #expect(resumed > threshold)
            #expect(!movie.waitingForMedia && movie.playing && !movie.failed)
            movie.pause()
            try await waitFor { movie.target == nil }
            movie.update(loops: false, at: start + .seconds(9))
            #expect(!movie.waitingForMedia && !movie.playing)
        }
    }

    @available(macOS 26, *)
    @Test func invalidTicksHoldOneSelectionUntilProgressOrANewSeek() async throws {
        try await withMovie { url, replay in
            let movie = try #require(MoviePlayback(file: ScopedFile(url), duration: replay.duration))
            defer { movie.close() }
            movie.play()
            let start = ContinuousClock.now
            let a = CMTime(value: 1, timescale: 10)
            let b = CMTime(value: 2, timescale: 10)
            movie.update(loops: false, at: start) { _, _ in (false, a) }
            for (ms, missing) in [(100, CMTime.invalid), (800, .indefinite), (1_500, .positiveInfinity)] {
                let tick = movie.update(loops: false, at: start + .milliseconds(ms)) { _, _ in (false, missing) }
                #expect(tick == a && movie.time(at: tick) == 0.1)
                #expect(movie.waitingForMedia == (ms == 1_500))
            }
            movie.update(loops: false, at: start + .seconds(2)) { _, _ in (false, b) }
            #expect(!movie.waitingForMedia && movie.time(at: .invalid) == 0.2)
            movie.update(loops: false, at: start + .seconds(3)) { _, _ in (true, .invalid) }
            #expect(!movie.playing && movie.time == 0.2)

            movie.seek(0.033333)
            #expect(movie.time(at: b) == 0.033333)
            try await waitFor { movie.target == nil }
            movie.play()
            let missing = movie.update(loops: false) { _, _ in (false, .invalid) }
            #expect(movie.time(at: missing) == 0.033333)
        }
    }

    @available(macOS 26, *)
    @Test func observationAtEndWinsOverThePlayersAutomaticPause() async throws {
        try await withMovie { url, replay in
            let movie = try #require(MoviePlayback(file: ScopedFile(url), duration: replay.duration))
            defer { movie.close() }
            let end = MovieFrameTime.timestamp(replay.duration)
            movie.play()
            let sample = movie.update(loops: true) { _, _ in (true, end) }
            #expect(sample == nil && movie.playing && movie.time == 0 && movie.target == 0)
            let pending = movie.update(loops: true) { _, _ in
                Issue.record("A pending loop must own the playhead.")
                return (false, end)
            }
            #expect(pending == nil && movie.time(at: end) == 0)
            try await waitFor { movie.target == nil }
            let stopped = movie.update(loops: false) { _, _ in (true, end) }
            #expect(stopped == nil && !movie.playing && movie.time == replay.duration)
            #expect(movie.issuedSeeks == 1)
        }
    }

    @available(macOS 26, *)
    @Test func movingFrameAndInterruptionUseTheObservedMediaTick() async throws {
        try await withMovie { url, replay in
            let movie = try #require(MoviePlayback(file: ScopedFile(url), duration: replay.duration))
            defer { movie.close() }
            let instant = CMTime(value: 100_000_001, timescale: 1_000_000_000)
            movie.play()
            let moving = movie.update(loops: false) { _, _ in (false, instant) }
            #expect(moving == instant && movie.time(at: moving) == 0.1)
            let interrupted = movie.update(loops: true) { _, _ in (true, instant) }
            #expect(interrupted == nil && !movie.playing && movie.time == 0.1)
            #expect(!movie.failed && movie.issuedSeeks == 0)
        }
    }

    @available(macOS 26, *)
    @Test func aLateDecoderCannotRetainOrRestartAClosedMovie() async throws {
        try await withMovie { url, replay in
            let decoder = Decoder()
            defer { decoder.reply(false) }
            weak var transport: MoviePlayback?
            weak var grant: ScopedFile?
            var failures = 0
            do {
                let file = ScopedFile(url)
                grant = file
                let candidate = MoviePlayback(file: file, duration: replay.duration,
                                              issueSeek: decoder.seek, onFailure: { failures += 1 })
                let movie = try #require(candidate)
                transport = movie
                movie.seek(0.2)
                movie.play()
                try await waitFor { decoder.pending != nil }
                movie.close()
                #expect(movie.player.currentItem == nil && movie.target == nil && !movie.playing)
            }
            try await waitFor { transport == nil && grant == nil }
            decoder.reply(true)
            await Task.yield()
            #expect(failures == 0 && decoder.ticks.count == 1)
        }
    }

    @available(macOS 26, *)
    @Test func detachingAWaitingMoviePreservesThePoseAndInvalidatesTheScrub() async throws {
        try await withMovie { url, replay in
            let studio = AppModel()
            defer { studio.disappear() }
            studio.install(replay, name: "Demo", file: ScopedFile(url))
            let movie = try #require(studio.movie)
            let take = studio.takeID
            studio.setRate(0.25)
            studio.play()
            let drag = try #require(studio.beginScrub(in: take))
            studio.scrub(to: 0.143457, owner: drag)
            // No suspension point until detachment. The queued seek has
            // no chance to complete while we advance the progress clock.
            movie.update(loops: true, at: .now + .seconds(2))
            try #require(movie.waitingForMedia)
            studio.detachMovie()
            studio.finishScrub(drag, at: 0.2)
            await Task.yield()
            #expect(studio.movie == nil && studio.takeID == take && studio.issue == nil)
            #expect(!studio.playing && studio.frame.time == 0.143457 && studio.rate == 0.25)
            #expect(movie.target == nil && !movie.waitingForMedia && movie.issuedSeeks == 0)
            #expect(studio.frame.state.displayWorldTransform == replay.sample(at: 0.143457).state.displayWorldTransform)
        }
    }

    enum Edit: CaseIterable, Equatable, Sendable { case speed, seek, scrub, toggle }

    @available(macOS 26, *)
    @Test(.timeLimit(.minutes(1)), arguments: Edit.allCases)
    func anEditCannotResumeAnExternalPause(_ edit: Edit) async throws {
        try await withMovie { url, replay in
            // No display driver. The edit below runs after AVPlayer paused,
            // but before the next display tick could tell the transport.
            let studio = AppModel()
            defer { studio.disappear() }
            studio.install(replay, name: "Interrupted", file: ScopedFile(url))
            let movie = try #require(studio.movie)
            let player = movie.player
            studio.setRate(0.1)
            studio.play()
            while !(player.currentTime().seconds >= 0.015 && player.currentItem?.status == .readyToPlay) {
                try #require(movie.playing && !movie.failed)
                try await Task.sleep(for: .milliseconds(4))
            }
            if edit == .toggle {
                // A change during playback must preserve real motion.
                let initial = studio.transport.loops
                studio.toggleLoop()
                #expect(studio.transport.loops != initial && studio.playing && player.rate == Float(movie.rate))
            }
            player.pause()
            while player.timeControlStatus != .paused || player.rate != 0 {
                try await Task.sleep(for: .milliseconds(4))
            }
            try #require(movie.playing && movie.target == nil && movie.issuedSeeks == 0)
            try #require((0.015..<replay.duration).contains(player.currentTime().seconds))
            let destination = 0.143457
            switch edit {
            case .speed:
                studio.setRate(0.5)
            case .toggle:
                studio.toggleLoop()
            case .seek:
                studio.seek(destination)
            case .scrub:
                let owner = try #require(studio.beginScrub(in: studio.takeID))
                studio.scrub(to: 0.11, owner: owner)
                studio.finishScrub(owner, at: destination)
            }
            #expect(!movie.playing)
            while movie.target != nil { try await Task.sleep(for: .milliseconds(4)) }
            // Check native state independently. A queued seek could have
            // restarted AVPlayer after the synchronous edit returned.
            let actualRate = player.rate
            #expect(actualRate == 0)
            #expect(player.timeControlStatus == .paused)
            try #require(!movie.playing && !movie.failed && studio.issue == nil)
            #expect(movie.rate == (edit == .speed ? 0.5 : 0.1))
            let repositions = edit == .seek || edit == .scrub
            #expect(movie.issuedSeeks == (repositions ? 1 : 0))
            let held = movie.time
            let displayed = studio.frame.time
            #expect(displayed == held)
            if !repositions { #expect(held >= 0.015 && held < replay.duration) }
            else { #expect(held == destination) }

            studio.play()
            #expect(player.rate == Float(movie.rate))
            while movie.time < min(replay.duration, held + 0.001) {
                try #require(movie.playing && !movie.failed)
                try await Task.sleep(for: .milliseconds(4))
            }
            #expect(movie.playing && !movie.failed)
        }
    }

    @available(macOS 26, *)
    @Test(.timeLimit(.minutes(1)), arguments: Edit.allCases, [false, true])
    func anEditAtNaturalEndHonorsLooping(_ edit: Edit, loops: Bool) async throws {
        try await withMovie { url, replay in
            let studio = AppModel()
            defer { studio.disappear() }
            studio.install(replay, name: "Finished", file: ScopedFile(url))
            if studio.transport.loops != loops { studio.toggleLoop() }
            let movie = try #require(studio.movie)
            studio.setRate(2)
            studio.play()
            let end = MovieFrameTime.timestamp(replay.duration)
            while true {
                let stamp = movie.player.currentTime()
                if stamp.isNumeric && stamp >= end && movie.player.timeControlStatus == .paused { break }
                try #require(!movie.failed)
                try await Task.sleep(for: .milliseconds(4))
            }
            try #require(movie.playing && movie.issuedSeeks == 0)
            switch edit {
            case .speed:
                studio.setRate(0.25)
                #expect(movie.player.rate == 0 && movie.target == nil)
                if !loops {
                    let displayed = studio.frame.time
                    #expect(displayed == replay.duration)
                }
                // Only the next display update may request the natural loop.
                studio.tick(at: CACurrentMediaTime())
            case .toggle:
                // Enabling Repeat cannot restart a completed movie. Disabling
                // it must prevent an unissued loop, even on an immediate retoggle.
                studio.toggleLoop()
                #expect(studio.transport.loops != loops && !studio.playing)
                let displayed = studio.frame.time
                #expect(displayed == replay.duration)
                #expect(movie.player.rate == 0 && movie.target == nil)
                if loops {
                    studio.toggleLoop()
                    #expect(studio.transport.loops && !studio.playing)
                }
                studio.tick(at: CACurrentMediaTime())
            case .seek:
                studio.seek(0)
            case .scrub:
                let owner = try #require(studio.beginScrub(in: studio.takeID))
                studio.finishScrub(owner, at: 0.123456)
            }
            let expected: Double = edit == .scrub ? 0.123456 : 0
            let shouldPlay = loops && edit != .toggle
            let shouldSeek = shouldPlay || edit == .seek || edit == .scrub
            #expect(movie.playing == shouldPlay)
            #expect(movie.target == (shouldSeek ? expected : nil))
            while movie.target != nil { try await Task.sleep(for: .milliseconds(4)) }
            #expect(movie.playing == shouldPlay && !movie.failed)
            #expect(movie.issuedSeeks == (shouldSeek ? 1 : 0))
            if shouldPlay {
                // The app can report Play while the player is still parked.
                // Require real progress beyond the seek, even after a slow turn.
                while !(movie.player.currentTime().seconds >= expected + 0.001) {
                    try #require(movie.playing && !movie.failed && movie.player.rate > 0)
                    try await Task.sleep(for: .milliseconds(4))
                }
            } else {
                #expect(movie.player.rate == 0)
                #expect(movie.time == (shouldSeek ? expected : replay.duration))
            }
        }
    }

    @available(macOS 26, *)
    @Test func movingCloseUpPinsTheSelectedPoseAndRepeatedPauseIsIdle() async throws {
        try await withMovie { url, replay in
            let studio = AppModel()
            defer { studio.disappear() }
            studio.install(replay, name: "Moving", file: ScopedFile(url), format: .standard)
            let movie = try #require(studio.movie)
            studio.seek(0.099999)
            try await waitFor { movie.target == nil }
            studio.setRate(0.25)
            studio.play()
            try await waitFor { movie.player.currentTime().seconds >= 0.1 }
            let count = movie.issuedSeeks
            studio.toggleCloseUp()
            let selected = studio.frame.time
            #expect(!movie.playing && studio.inspectingPose && movie.target == selected)
            studio.pause()
            try await waitFor { movie.target == nil }
            studio.tick(at: CACurrentMediaTime())
            studio.pause()
            let image = MovieFrameTime(at: selected, duration: movie.duration)
            let current = movie.player.currentTime().convertScale(30, method: .roundTowardNegativeInfinity)
            #expect(current.value == Int64(image.index))
            #expect(movie.target == nil && movie.issuedSeeks == count + 1)
            #expect(studio.inspectingPose && studio.frame.time == selected && movie.time == selected)
        }
    }

    @available(macOS 26, *)
    @Test func dragOwnsTheFinalPauseOrResumeWithoutIssuingAnIntermediateSeek() async throws {
        try await withMovie { url, replay in
            let studio = AppModel()
            defer { studio.disappear() }
            studio.install(replay, name: "Scrubbing", file: ScopedFile(url))
            let movie = try #require(studio.movie)
            studio.setRate(0.25)
            for resume in [false, true] {
                studio.go(to: 0.09, in: studio.takeID)
                try await waitFor { movie.target == nil }
                studio.play()
                try await waitFor { movie.player.currentTime().seconds > 0.1 }
                let prior = movie.issuedSeeks
                if !resume { studio.pause() }
                let drag = try #require(studio.beginScrub(in: studio.takeID))
                studio.scrub(to: 0.13, owner: drag)
                studio.finishScrub(drag, at: 0.166666)
                #expect(movie.target == 0.166666 && movie.playing == resume)
                try await waitFor { movie.target == nil && (!resume || movie.time > 0.166666) }
                studio.tick(at: CACurrentMediaTime())
                #expect(movie.playing == resume && movie.issuedSeeks == prior + 1)
                #expect(resume ? studio.frame.time > 0.166666 : studio.frame.time == 0.166666)
            }
        }
    }

    @available(macOS 26, *)
    @Test(.timeLimit(.minutes(1)), arguments: [false, true], [false, true])
    func repeatDoesNotRewriteAnAcceptedSeek(loop: Bool, pause: Bool) async throws {
        try await withMovie { url, replay in
            let studio = AppModel()
            defer { studio.disappear() }
            studio.install(replay, name: "In flight", file: ScopedFile(url))
            let movie = try #require(studio.movie)
            try #require(studio.transport.loops)
            studio.setRate(0.1)
            let destination = loop ? 0.0 : 0.123456
            if loop {
                studio.play()
                // Accept a loop on a display update. The endpoint is injected,
                // the queued seek and the following player clock are real.
                movie.update(loops: true) { _, _ in (true, MovieFrameTime.timestamp(replay.duration)) }
            } else {
                studio.seek(destination)
                studio.play()
            }
            // No suspension until all edits are applied. Repeat owns neither
            // the accepted destination nor the final Play or Pause command.
            try #require(movie.target == destination && movie.issuedSeeks == 0)
            studio.toggleLoop()
            #expect(!studio.transport.loops && movie.target == destination && movie.playing)
            if pause { studio.pause() }
            while movie.target != nil { try await Task.sleep(for: .milliseconds(4)) }
            try #require(!movie.failed && movie.issuedSeeks == 1)
            #expect(movie.playing == !pause)
            if pause {
                #expect(movie.time == destination && movie.player.rate == 0)
            } else {
                while !(movie.player.currentTime().seconds > destination + 0.001) {
                    try #require(!movie.failed && movie.playing)
                    try await Task.sleep(for: .milliseconds(4))
                }
            }
        }
    }

    @available(macOS 26, *)
    @Test func immediateEditReplacesParkingAndResumeWaitsForDecoder() async throws {
        try await withMovie { url, replay in
            let decoder = Decoder()
            let movie = try #require(MoviePlayback(file: ScopedFile(url), duration: replay.duration,
                                                   issueSeek: decoder.seek))
            defer { movie.close(); decoder.reply(false) }
            try await waitFor { movie.player.status == .readyToPlay }
            movie.setRate(0.25)
            movie.play()
            try await waitFor { movie.player.currentTime().seconds > 0 }
            movie.pause()
            try #require(movie.target != nil)
            movie.seek(0.133334)
            movie.play()
            try await waitFor { decoder.pending != nil }
            #expect(movie.playing && movie.player.rate == 0)
            #expect(decoder.ticks == [MovieFrameTime.seekTime(for: 0.133334, duration: movie.duration)])
            // The paused player belongs to our pending seek. A new rate and
            // a second pose at the same media tick must retain Play intent.
            movie.setRate(0.5)
            movie.seek(0.133335)
            #expect(movie.playing && movie.player.rate == 0 && movie.target == 0.133335)
            decoder.reply(true)
            try await waitFor { movie.target == nil }
            #expect(movie.issuedSeeks == 1 && movie.player.rate == 0.5)
        }
    }

    @available(macOS 26, *)
    @Test func restartingWithoutMediaProgressCannotChangeTheSelectedSensorTick() async throws {
        try await withMovie { url, replay in
            let movie = try #require(MoviePlayback(file: ScopedFile(url), duration: replay.duration))
            defer { movie.close() }
            movie.setRate(0.1)
            for time in [0.033332, 0.066666, 0.099999, 0.143456, 0.143459] {
                movie.seek(time)
                try await waitFor { movie.target == nil }
                try #require(!movie.failed && movie.time == time)
                let tick = movie.player.currentTime()
                movie.play()
                let resumed = movie.time
                movie.pause()
                #expect(resumed >= time && movie.time >= time)
                if movie.player.currentTime() == tick {
                    #expect(resumed == time && movie.time == time)
                }
            }
        }
    }
}
