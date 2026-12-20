import Testing
import simd
@testable import FieldAnchor

@Suite("Pose thresholds across relative recording")
struct PoseTieTests {
    @Test(arguments: [Float(-0.00001), 0, 0.00001])
    func gateAtExactlyFiveCentimeters(shift: Float) throws {
        let start = SIMD3<Float>(0, 0, -1.05)
        let end = start + SIMD3<Float>(0, 0, 0.05 + shift)
        try compare(.worldUp(position: start, yaw: 0), .worldUp(position: end, yaw: 0),
                    decision: shift > 0 ? .outlier : .corrected)
    }

    @Test(arguments: [Float(-0.00001), 0, 0.00001])
    func gateAtFlipThreshold(shift: Float) throws {
        let yaw: Float = -3.137
        let delta = StabilizerParameters.defaults.yawFlipThresholdRadians
        try compare(.worldUp(position: .zero, yaw: yaw), .worldUp(position: .zero, yaw: yaw + delta + shift),
                    decision: shift > 0 ? .yawRejected : .corrected)
    }

    private func compare(_ first: simd_float4x4, _ second: simd_float4x4, decision: TrackingDecision) throws {
        var live = LiveTracking(parameters: .defaults)
        live.arm()
        live.consume(.update(observation(0, transform: first)), receivedAt: 0.01)
        live.consume(.update(observation(0.03, transform: second)), receivedAt: 0.04)
        let actual = live.sample(at: 0.04, relative: true)
        live.stopRecording(at: 0.04)
        let take = try #require(live.recording)
        let frame = PreparedReplay(take).sample(at: take.duration)
        #expect(actual.decision == decision)
        #expect(frame.decision == decision)
        let a = actual.state.displayWorldTransform
        let b = frame.state.displayWorldTransform
        #expect(simd_distance(a.translation, b.translation) < 0.00001)
        #expect(angularDistance(simd_quatf(a), simd_quatf(b)) < 0.00001)
    }
}
