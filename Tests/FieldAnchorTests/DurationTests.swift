import Testing
@testable import FieldAnchor

@Suite("Replay duration boundaries")
struct DurationTests {
    @Test(arguments: [0.249999, 0.25, 0.250001])
    func explicitLossResetIsIndependentOfEpoch(interval: Double) throws {
        var live = LiveTracking(parameters: .defaults)
        live.arm()
        // The 8 Hz source loses one report. A 15,604 µs receipt delay puts
        // the same 250 ms subtraction just above the threshold on replay.
        let delay = 0.015604
        for t in [0.5, 0.625, 0.75, 0.875, 1.0] {
            live.consume(.update(observation(t, detected: t != 1)), receivedAt: t + delay)
        }
        let t = 0.875 + interval
        live.consume(.update(observation(t, x: 0.3)), receivedAt: t + delay)
        live.stopRecording(at: t + delay)
        let take = try #require(live.recording)
        let frame = PreparedReplay(take).sample(at: take.duration)
        #expect(live.decision == (interval > 0.25 ? .reacquired : .outlier))
        #expect(frame.decision == live.decision)
        let actual = live.sample(at: t + delay, relative: true)
        #expect(frame.state.displayWorldTransform.translation.x == actual.state.displayWorldTransform.translation.x)
    }

    @Test(arguments: [0.479999, 0.48, 0.480001])
    func persistentFlipConfirmationIsIndependentOfEpoch(interval: Double) throws {
        var live = LiveTracking(parameters: .defaults)
        live.arm()
        let delay = 0.009901
        live.consume(.update(observation(0.04)), receivedAt: 0.04 + delay)
        for i in 0...12 {
            let t = 0.08 + Double(i) * interval / 12
            live.consume(.update(observation(t, yaw: .pi)), receivedAt: t + delay)
        }
        live.stopRecording(at: 0.08 + interval + delay)
        let take = try #require(live.recording)
        let frame = PreparedReplay(take).sample(at: take.duration)
        #expect(live.decision == (interval < 0.48 ? .yawRejected : .turnConfirmed))
        #expect(frame.decision == live.decision)
    }
}
