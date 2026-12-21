import QuartzCore
import Testing
@testable import FieldAnchor

@Suite("Timeline drag ownership")
@MainActor struct ScrubOwnershipTests {
    @Test func onlyACompletedDragFromPlaybackCanResume() throws {
        let studio = AppModel()
        defer { studio.disappear() }
        studio.play()
        let drag = try #require(studio.beginScrub(in: studio.takeID))
        studio.scrub(to: studio.replay.duration + 1, owner: drag)
        #expect(!studio.playing && studio.frame.time == studio.replay.duration)
        // Release back inside the clip without another onChanged.
        studio.finishScrub(drag, at: 1.625)
        #expect(studio.playing && studio.frame.time == 1.625)

        let edge = try #require(studio.beginScrub(in: studio.takeID))
        studio.scrub(to: studio.replay.duration - 0.25, owner: edge)
        studio.finishScrub(edge, at: studio.replay.duration + 1)
        #expect(!studio.playing && studio.frame.time == studio.replay.duration)
        let paused = try #require(studio.beginScrub(in: studio.takeID))
        studio.scrub(to: -1, owner: paused)
        studio.finishScrub(paused, at: -1)
        #expect(!studio.playing && studio.frame.time == 0)
    }

    @Test func cancellationAndLateCallbacksCannotAffectANewerDrag() throws {
        let studio = AppModel()
        defer { studio.disappear() }
        studio.play()
        let cancelled = try #require(studio.beginScrub(in: studio.takeID))
        studio.scrub(to: 2, owner: cancelled)
        studio.finishScrub(cancelled, at: nil)
        studio.finishScrub(cancelled, at: 4)
        #expect(!studio.playing && studio.frame.time == 2)

        studio.play()
        let first = try #require(studio.beginScrub(in: studio.takeID))
        let second = try #require(studio.beginScrub(in: studio.takeID))
        studio.scrub(to: 3, owner: second)
        studio.scrub(to: 1, owner: first)
        studio.finishScrub(first, at: 4)
        #expect(!studio.playing && studio.frame.time == 3)
        studio.scrub(to: 4, owner: second)
        studio.finishScrub(second, at: 4)
        #expect(!studio.playing && studio.frame.time == 4)
    }

    @Test func otherWindowCanPauseInspectOrRepositionDuringADrag() throws {
        let studio = AppModel()
        defer { studio.disappear() }
        for action in 0...4 {
            studio.play()
            let drag = try #require(studio.beginScrub(in: studio.takeID))
            studio.scrub(to: 1.25, owner: drag)
            switch action {
            case 0: studio.pause()
            case 1: _ = StudioSheet.exporting(studio)
            case 2: _ = StudioSheet.editingTime(studio)
            case 3: studio.seek(0)
            default: studio.go(to: 2.5, in: studio.takeID)
            }
            let settled = studio.frame.time
            studio.scrub(to: 4, owner: drag)
            studio.finishScrub(drag, at: 4)
            #expect(!studio.playing && studio.frame.time == settled)
        }
    }

    enum EndEdit: CaseIterable, Sendable { case speed, seek, scrub, toggle, compare }

    @Test(.timeLimit(.minutes(1)), arguments: EndEdit.allCases)
    func anEditAfterTheReplayClockStopsCannotResumeIt(_ edit: EndEdit) async throws {
        let studio = AppModel()
        defer { studio.disappear() }
        if studio.transport.loops { studio.toggleLoop() }
        let end = studio.replay.duration
        studio.seek(end - 0.000001)
        studio.play()
        // No display driver. The playhead is finished but the last displayed
        // pose and Play button have not been updated yet.
        while studio.transport.time(at: CACurrentMediaTime()) < end {
            try await Task.sleep(for: .milliseconds(1))
        }
        try #require(studio.playing && studio.frame.time < end)
        switch edit {
        case .speed: studio.setRate(0.5)
        case .seek: studio.seek(0)
        case .scrub:
            let owner = try #require(studio.beginScrub(in: studio.takeID))
            studio.finishScrub(owner, at: 0.123456)
        case .toggle: studio.toggleLoop()
        case .compare: studio.select(.hiddenMotion, preservingTime: true)
        }
        let immediatelyPlaying = studio.playing
        #expect(!immediatelyPlaying)
        studio.tick(at: CACurrentMediaTime())
        let expected = edit == .seek ? 0 : edit == .scrub ? 0.123456 : end
        let finalTime = studio.frame.time
        #expect(finalTime == expected)
        #expect(!studio.playing)
    }

    @Test func suspendAndReplacementInvalidatePendingInput() throws {
        let studio = AppModel()
        defer { studio.disappear() }
        let take = studio.takeID
        studio.play()
        let abandoned = try #require(studio.beginScrub(in: take))
        studio.scrub(to: 2, owner: abandoned)
        studio.suspend()
        #expect(studio.beginScrub(in: take) == nil)
        studio.resume()
        studio.finishScrub(abandoned, at: 4)
        #expect(!studio.playing && studio.frame.time == 2)

        studio.play()
        let old = try #require(studio.beginScrub(in: take))
        studio.startDemo(.delay)
        #expect(studio.beginScrub(in: take) == nil)
        studio.scrub(to: 0, owner: old)
        studio.finishScrub(old, at: 4)
        #expect(!studio.playing && studio.frame.time == 4.5)
    }
}
