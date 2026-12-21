import Foundation
import Testing
@testable import FieldAnchor

@Suite("Accepted pose timing at report boundaries")
struct PoseTimingTests {
    private func inspect(_ scenario: TrackingScenario, at time: Double) throws -> PoseTimeline {
        PoseTimeline(title: scenario.label, replay: PreparedReplay(try scenario.makeTake()), time: time)
    }

    @Test func playheadSplitsAgeOverTwoClocksWithoutRoundingForward() throws {
        let t = try inspect(.delayedSlide, at: 4.523456)
        let now = t.read(t.opening)
        #expect(now.tick == 4_523_456 && now.age == 103_456)
        #expect(now.accepted?.source == 4_420_000)
        #expect(now.accepted?.event.deliveryOffsetUs == 80_000)
        #expect(now.sinceArrival == 23_456)
        #expect(now.frame.index == 135 && t.opening.focus == 136)
        let pre = try inspect(.delayedSlide, at: Double(4.5).nextDown)
        #expect(pre.opening.tick == 4_499_999)
        #expect(pre.read(pre.opening).frame.index == 134)
        #expect(pre.opening == pre.cursor(event: 135, before: true))
        #expect(pre.read(pre.cursor(event: 135)).age == 80_000)
        #expect(pre.cursor(event: -1, before: true) == pre.cursor(event: 0))
        #expect(pre.cursor(event: Int.max).focus == pre.count - 1)
        #expect(try inspect(.delayedSlide, at: .nan).opening.tick == 0)
    }

    @Test func acceptedPositionAndHeldObservationCanBeDifferent() throws {
        let phone = try inspect(.phoneLift, at: 3.5)
        let now = phone.read(phone.opening)
        #expect(now.latest?.index == 105 && now.latest?.decision == .outlier)
        #expect(phone.firstRejection == 105)
        #expect(now.accepted?.index == 104 && now.age == 33_333)
        #expect(phone.replay.checkpoints[now.frame.index].heldIndex == 105)
        #expect(now.sinceArrival == nil && phone.step(at: 105) == nil)
        let yaw = try inspect(.yawFlipStress, at: 2.6)
        let turn = yaw.read(yaw.opening)
        #expect(turn.latest?.decision == .yawRejected)
        #expect(turn.latest?.index == 78 && turn.accepted?.index == 78)
        #expect(turn.age == 0 && turn.sinceArrival == nil)
    }

    @Test func disappearanceDoesNotInventAReplacementMeasurement() throws {
        let t = try inspect(.hiddenStop, at: 2.5)
        let now = t.read(t.opening)
        #expect(now.latest?.event.event == .unavailable && now.latest?.decision == .ignored)
        #expect(now.accepted?.index == 60 && now.age == 500_000)
        let faded = try inspect(.hiddenStop, at: 4.216667)
        let invisible = faded.read(faded.opening)
        #expect(invisible.frame.state.trackingState == .temporarilyLost)
        #expect(invisible.signedAge == 750_000 && invisible.age == nil)
        let lost = try inspect(.hiddenStop, at: 4.216668)
        let expired = lost.read(lost.opening)
        #expect(expired.frame.state.trackingState == .lost && expired.age == nil)
        #expect(expired.latest?.index == invisible.latest?.index)
        let index = try #require(t.largestInterval)
        #expect(t.read(t.cursor(event: index)).accepted?.index == index)
        #expect(try #require(t.step(at: index)).source > 750_000)
    }

    @Test func leftLimitCanItselfBeAnEventAndSourceTiesDoNotReplaceIt() throws {
        var recorder = try TakeRecorder(first: observation(10), parameters: .defaults, receivedAt: 10)
        try recorder.append(observation(10.1), receivedAt: 10.12)
        try recorder.mark(.unavailable, at: 10.1, receivedAt: 10.12)
        try recorder.mark(.removed, at: 10.1, receivedAt: 10.13)
        let t = PoseTimeline(title: "", replay: PreparedReplay(try recorder.finish()), time: 0.12)
        let before = t.cursor(event: 2, before: true)
        #expect(before.tick == t.opening.tick && before.focus == 2 && t.opening.focus == 1)
        #expect(t.read(before).frame.state.trackingState == .tracked)
        let loss = t.read(t.cursor(event: 2))
        #expect(loss.latest?.index == 2 && loss.accepted?.index == 1)
        #expect(loss.age == 20_001 && loss.sinceArrival == 1)
        let removed = t.read(t.cursor(event: 3))
        #expect(removed.latest?.event.event == .removed && removed.accepted?.index == 1)
        #expect(removed.age == nil && !removed.atEndMarker)
        #expect(t.step(at: 2) == nil && t.step(at: 3) == nil)
    }

    @Test func signedSourceTimeAndStopMarker() throws {
        var recorder = try TakeRecorder(first: observation(8999.96), parameters: .defaults, receivedAt: 9000)
        try recorder.append(observation(9000.01, x: 0.01), receivedAt: 9000.09)
        try recorder.append(observation(9000.06, x: 0.02), receivedAt: 9000.11)
        let t = PoseTimeline(title: "", replay: PreparedReplay(try recorder.finish(at: 9000.25)), time: 30)
        let before = t.read(t.cursor(event: 1, before: true))
        #expect(before.accepted?.source == -40_000 && before.age == 129_999)
        let step = try #require(t.step(at: 1))
        #expect(step.source == 50_000 && step.event == 90_000)
        let terminal = t.read(t.opening)
        #expect(terminal.atEndMarker && terminal.latest?.index == 2)
        #expect(terminal.tick == 250_000 && terminal.sinceArrival == 140_000)
        #expect(terminal.age == 190_000 && t.step(at: 3) == nil)
        #expect(t.firstRejection == nil && t.largestInterval == 1)
    }

    @Test func futureTimestampDoesNotBecomeNegativePrediction() throws {
        let pose = SpatialTake.Pose(position: .zero, rotation: [0, 0, 0, 1])
        let take = try SpatialTake(source: .arkit, kind: .box, center: .zero, extent: .init(repeating: 0.1),
                                   parameters: .defaults, frames: [
            .init(timeUs: 0, event: .pose, observation: pose, reference: nil, sensorTimeUs: 150_000),
            .init(timeUs: 250_000, event: .end, observation: nil, reference: nil)
        ], timing: .aligned)
        let t = PoseTimeline(title: "", replay: PreparedReplay(take), time: 0.03)
        let partial = t.read(t.opening)
        #expect(t.largestInterval == nil)
        #expect(partial.signedAge == -120_000 && partial.age == 0)
        #expect(partial.sinceArrival == 30_000 && partial.accepted?.event.deliveryOffsetUs == -150_000)
        let last = t.read(t.cursor(event: 1))
        #expect(last.signedAge == 100_000 && last.age == 100_000)
        var recorder = try TakeRecorder(first: observation(0), parameters: .defaults, receivedAt: 0)
        try recorder.append(observation(0.08, x: 0.102), receivedAt: 0.04)
        let jump = PoseTimeline(title: "", replay: PreparedReplay(try recorder.finish(at: 0.15)), time: 0.04)
        let rejected = jump.read(jump.opening)
        #expect(rejected.latest?.source == 80_000 && rejected.accepted?.source == 0)
        #expect(rejected.age == 40_000 && rejected.sinceArrival == 40_000)
    }

    @Test(arguments: TrackingScenario.allCases)
    func everyBoundaryMatchesTheFilterInBothDirections(_ scenario: TrackingScenario) throws {
        let t = try inspect(scenario, at: 0)
        for i in (0..<t.count).reversed() {
            for before in [false, true] {
                let cursor = t.cursor(event: i, before: before)
                let reading = t.read(cursor)
                let sample = t.replay.sample(at: Double(cursor.tick) / 1_000_000)
                let expected = before && i > 0 ? i - 1 : i
                #expect(reading.frame.index == expected)
                #expect(reading.frame.state.displayWorldTransform == sample.state.displayWorldTransform)
                #expect(reading.accepted?.event.sensorSeconds == sample.state.lastSeenTimestamp)
                if let latest = reading.latest { #expect(latest.event.timeUs <= cursor.tick) }
                if let offset = reading.accepted?.event.deliveryOffsetUs {
                    let elapsed = try #require(reading.sinceArrival)
                    #expect(offset + elapsed == reading.signedAge && elapsed >= 0)
                } else { #expect(reading.sinceArrival == nil) }
            }
        }
    }

    @MainActor @Test func openingPausesAndNavigationCannotRetuneReplaceOrSeek() throws {
        let studio = AppModel()
        defer { studio.disappear() }
        studio.startDemo(.delay)
        studio.play()
        studio.files.inspectPoseTiming(in: studio)
        guard case let .poseTiming(timeline) = studio.files.sheet else {
            Issue.record("Missing pose snapshot")
            return
        }
        let original = studio.frame.time
        #expect(!studio.playing && Int64(timeline.opening.tick) == ReplayTime.elapsedMicroseconds(original))
        _ = timeline.read(timeline.cursor(event: 0))
        #expect(studio.frame.time == original)
        studio.files.inspectPoseTiming(in: studio)
        guard case let .poseTiming(same) = studio.files.sheet else {
            Issue.record("Second command dismissed the open snapshot")
            return
        }
        #expect(same.id == timeline.id)
        let selected = timeline.read(timeline.opening)
        studio.startDemo(.rotation)
        #expect(studio.replay.take.kind == .phone && timeline.replay.take.kind == .box)
        #expect(selected.accepted?.source == timeline.read(timeline.opening).accepted?.source)
        let other = StudioFiles()
        studio.select(TrackingInputMode.manualScripted)
        other.inspectPoseTiming(in: studio)
        #expect(other.sheet == nil)
    }
}
