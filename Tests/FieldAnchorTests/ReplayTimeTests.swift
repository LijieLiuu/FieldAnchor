import Foundation
import Testing
@testable import FieldAnchor

@Suite("Go to time")
struct ReplayTimeTests {
    @Test func exactInputAndDuration() {
        for (text, us) in [("0", 0), (" .35 ", 350_000), ("1.", 1_000_000), ("01,02", 1_020_000),
                           ("1.623456", 1_623_456), ("0,000001", 1), ("\n60,000000", 60_000_000)] {
            #expect(ReplayTime.parse(text, duration: 60) == Double(us) / 1_000_000)
        }
        #expect(ReplayTime.parse(".143456", duration: 0.143456) == 0.143456)
        #expect(ReplayTime.parse(".143457", duration: 0.143456) == nil)
        for invalid in ["", " ", ".", ",", "1 2", "NaN", "+2", "1e-3", "inf", "0.0000001",
                        "1,23.4", "-0.2", "1..0", "600000", "60.000001", "1:23", "2 s",
                        String(repeating: "9", count: 1_024)] {
            #expect(ReplayTime.parse(invalid, duration: 60) == nil)
        }
    }

    @Test func openingEditorCannotRoundAcrossAFrame() throws {
        for index in 1...1800 {
            let us = (index * 1_000_000 + 15) / 30
            let time = Double(us) / 1_000_000
            let before = try #require(ReplayTime.parse(ReplayTime.text(time.nextDown), duration: 60))
            #expect(before == Double(us - 1) / 1_000_000)
            #expect(ReplayTime.parse(ReplayTime.text(time), duration: 60) == time)
            #expect(ReplayTime.parse(ReplayTime.text(time.nextUp), duration: 60) == time)
        }
    }

    @Test @MainActor func pendingEditCannotMoveAReplacementTakeOrALiveTarget() {
        let studio = AppModel()
        defer { studio.disappear() }
        studio.startDemo(.blind)
        studio.play()
        guard case let .time(first, seconds) = StudioSheet.editingTime(studio) else {
            Issue.record("Expected a time editor for the current take")
            return
        }
        #expect(!studio.playing && seconds == studio.frame.time)
        studio.startDemo(.delay)
        let second = studio.takeID
        #expect(first != second)
        studio.go(to: 0, in: first)
        studio.go(to: .nan, in: second)
        studio.go(to: studio.replay.duration.nextUp, in: second)
        #expect(studio.frame.time == 4.5)
        studio.play()
        studio.go(to: 1.623456, in: second)
        #expect(studio.frame.time == 1.623456 && !studio.playing)
        studio.select(.manualScripted)
        #expect(StudioSheet.editingTime(studio) == nil)
        let manual = studio.frame.time
        studio.go(to: 0, in: second)
        #expect(studio.frame.time == manual)
    }

    @Test func estimatedMotionUsesBothCentersWithTheCurrentFilter() throws {
        let hidden = PreparedReplay(try TrackingScenario.hiddenStop.makeTake())
        let slide = try #require(hidden.motion(from: 1.6, to: hidden.sample(at: 1.623456)))
        #expect(abs(slide.centerMM - 300 * 0.023456) < 0.01)
        #expect(slide.degrees < 0.001)
        let phone = PreparedReplay(try TrackingScenario.phoneLift.makeTake())
        let turn = try #require(phone.motion(from: 1.6, to: phone.sample(at: 1.623456)))
        #expect(abs(turn.centerMM - 5.824) < 0.01)
        #expect(abs(turn.degrees - 1.439) < 0.01)

        let take = try TrackingScenario.delayedSlide.makeTake()
        // A 300 mm/s slide at ages 80 and 103.456 ms. The integral
        // of the easing tail over this interval varies with each horizon.
        for (preset, expectedMM) in [(StabilizerPreset.balanced, Float(2.084)),
                                     (.smooth, 1.165), (.responsive, 2.956)] {
            let tuned = PreparedReplay(take, parameters: preset.parameters)
            let at = tuned.sample(at: 4.5)
            let same = try #require(tuned.motion(from: 4.5, to: at))
            #expect(same.centerMM == 0 && same.degrees < 0.001)
            let delta = try #require(tuned.motion(from: 4.5, to: tuned.sample(at: 4.523456)))
            #expect(abs(delta.centerMM - expectedMM) < 0.01)
        }
        let faded = hidden.sample(at: 4.216667)
        #expect(faded.state.opacity(lossDuration: hidden.parameters.temporaryLossDuration) == 0)
        #expect(hidden.motion(from: 4.2, to: faded) == nil)
        #expect(hidden.motion(from: faded.time, to: hidden.sample(at: hidden.duration)) == nil)
        let loss = try #require(hidden.take.frames.first { !hidden.sample(at: $0.seconds).state.hasPose })
        #expect(hidden.motion(from: 0, to: hidden.sample(at: loss.seconds)) == nil)
        #expect(hidden.motion(from: loss.seconds, to: hidden.sample(at: hidden.duration)) == nil)
    }
}
