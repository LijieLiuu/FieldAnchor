import Testing
import simd
@testable import FieldAnchor

@Suite("World origin boundaries")
struct RecenterTests {
    @Test func recenterPreservesTheOldTakeWithoutAnArtificialJump() throws {
        var live = LiveTracking(parameters: .defaults)
        live.consume(.update(observation(0.95, x: 1)), receivedAt: 0.96)
        live.arm(at: 0.98)
        live.consume(.update(observation(1, x: 1)), receivedAt: 1.01)
        live.consume(.update(observation(1.05, x: 1.01)), receivedAt: 1.06)
        live.clearSource(at: 1.08, parameters: .defaults, interruption: "Recenter")
        live.clearSource(at: 1.20, parameters: .defaults)
        #expect(!live.recordingActive && live.notice == "Recenter")
        #expect(live.previewOrigin == nil && live.filter.activeID == nil)
        // A stationary object can have a different pose after the frame shifts.
        live.consume(.update(observation(1.25, x: -0.5, yaw: 2.5)), receivedAt: 1.26)
        #expect(live.decision == .acquired && live.count == 1)
        let frame = live.sample(at: 1.3, relative: true)
        #expect(simd_distance(frame.state.displayWorldTransform.translation, SpatialTake.stageOrigin) < 1e-5)
        let prior = try #require(live.recording)
        #expect(prior.frames.map(\.event) == [.pose, .pose, .end])
        #expect(prior.frames.last?.timeUs == 70_000)
        #expect(prior.frames.compactMap(\.observation).allSatisfy { simd_length($0.position) < 0.011 })
    }

    @Test func recenterCancelsPendingRecordingBeforeFirstPose() {
        var live = LiveTracking(parameters: .defaults)
        live.consume(.update(observation(0.95)))
        live.arm(at: 0.98)
        live.clearSource(at: 1, parameters: .defaults, interruption: "Recenter")
        live.consume(.update(observation(1.2, x: -0.5)))
        #expect(!live.recordingActive && live.recording == nil && live.notice == "Recenter")
    }
}
