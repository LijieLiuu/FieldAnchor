import AVFoundation
import Foundation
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
            // Schedule a real future start to hold the media clock steady.
            // Advance only the display's observation times to simulate a delay.
            let tick = player.currentTime()
            player.automaticallyWaitsToMinimizeStalling = false
            movie.play()
            let host = CMClockGetTime(CMClockGetHostTimeClock()) + CMTime(value: 1, timescale: 1)
            player.setRate(0.25, time: tick, atHostTime: host)
            let start = ContinuousClock.now
            movie.update(loops: false, at: start)
            movie.update(loops: false, at: start + .seconds(2))
            #expect(movie.waitingForMedia && movie.playing && !movie.failed)
            movie.setRate(0.5)
            try await waitFor { player.currentTime() > tick }
            movie.update(loops: false, at: start + .seconds(3))
            #expect(!movie.waitingForMedia && movie.playing && !movie.failed)
            movie.pause()
            movie.update(loops: false, at: start + .seconds(9))
            #expect(!movie.waitingForMedia && !movie.playing)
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
