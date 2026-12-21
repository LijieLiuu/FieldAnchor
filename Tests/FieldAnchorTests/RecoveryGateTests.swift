import Foundation
import Testing
import simd
@testable import FieldAnchor

@Suite("Plausible returns during a tracking gap")
struct RecoveryGateTests {
    @Test(arguments: [false, true], [TrackedObjectKind.box, .phone])
    func anIsolatedReturnCannotMoveTheAttachment(explicit: Bool, kind: TrackedObjectKind) throws {
        var live = LiveTracking(parameters: .defaults)
        live.arm()
        let origin = 70_000.0
        let delay = 0.04
        func send(_ t: Double, x: Float = 0, seen: Bool = true) {
            let pose = observation(origin + t, x: x, kind: kind, detected: seen)
            live.consume(.update(pose), receivedAt: origin + t + delay)
        }
        send(0)
        if explicit { send(0.01, seen: false) }
        send(0.3, x: 2)
        let rejected = live.sample(at: origin + 0.31 + delay, relative: true)
        #expect(rejected.decision == .outlier)
        #expect(rejected.state.rawWorldTransform.translation.x == 2)
        #expect(rejected.state.displayWorldTransform.translation.x == 0)
        #expect(rejected.state.trackingState == .temporarilyLost)
        #expect(rejected.state.lastSeenTimestamp == origin)
        send(0.333)
        #expect(live.decision == .reacquired)
        live.stopRecording(at: origin + 0.4)

        let take = try #require(live.recording)
        let replay = PreparedReplay(try SpatialTake.decode(take.encode()))
        var cursor = 0
        for time in [0.31, 0.333, 0.4, 0.299999, 0.3, 0.32] {
            let seek = replay.sample(at: time)
            let ordered = replay.sample(at: time, cursor: &cursor)
            #expect(ordered.decision == seek.decision)
            #expect(ordered.state.displayWorldTransform == seek.state.displayWorldTransform)
            #expect(ordered.state.displayWorldTransform.translation.x == 0)
            #expect(ordered.rejectedObservation == (0.3..<0.333).contains(time))
        }
    }

    @Test(arguments: [250_000, 250_001, 300_000, 350_000], [false, true])
    func aFastTiltCannotTeleportTheCenterOnReturn(microseconds: Int, real: Bool) throws {
        let t = Double(microseconds) * 1e-6
        let clock = 70_000.0
        let base = simd_quatf(angle: 0.9, axis: simd_normalize(SIMD3<Float>(2, 1, -1)))
        let flip = simd_quatf(angle: .pi, axis: [1, 0, 0])
        for model: TurnModel? in [nil, .sustained, .adaptive] {
            var parameters = StabilizerParameters.defaults
            parameters.turnModel = model
            var live = LiveTracking(parameters: parameters)
            live.arm()
            func send(_ when: Double, _ rotated: Bool, seen: Bool = true) {
                let q = rotated ? base * flip : base
                let pose = simd_float4x4(q).replacingTranslation([0.25, 1.3, -0.5])
                let input = observation(clock + when, kind: .phone, detected: seen, transform: pose)
                live.consume(.update(input), receivedAt: clock + when + 0.04)
            }
            send(0, false)
            send(0.05, false, seen: false)
            send(t, true)
            let waiting = live.sample(at: clock + t + 0.04, relative: false)
            #expect(waiting.decision == .outlier && waiting.state.lastSeenTimestamp == clock)
            #expect(waiting.state.trackingState == .temporarilyLost)
            #expect(angularDistance(base, simd_quatf(waiting.state.displayWorldTransform)) < 0.001)
            send(t + 0.02, real)
            let after = live.sample(at: clock + t + 0.06, relative: false)
            let expected = real ? base * flip : base
            #expect(after.decision == .reacquired && after.state.trackingState == .tracked)
            #expect(angularDistance(expected, simd_quatf(after.state.displayWorldTransform)) < 0.001)
            live.stopRecording(at: clock + t + 0.1)
            let take = try #require(live.recording)
            let replay = PreparedReplay(try SpatialTake.decode(take.encode()))
            var cursor = 0
            for instant in [t + 0.021, t, t + 0.019, t + 0.02] {
                let ordered = replay.sample(at: instant, cursor: &cursor)
                let seek = replay.sample(at: instant)
                #expect(ordered.decision == seek.decision)
                #expect(seek.rejectedObservation == (instant < t + 0.02))
                #expect(ordered.state.displayWorldTransform == seek.state.displayWorldTransform)
                let center = seek.state.displayWorldTransform.transformPoint(take.center)
                let q = instant < t + 0.02 ? base : expected
                #expect(simd_distance(center, SpatialTake.stageOrigin + q.act(take.center)) < 1e-5)
            }
        }
    }

    @Test func normalTurnsAndExpiredHistoryDoNotWaitForConfirmation() {
        // Turning around the center offset moves no attachment. A half-turn
        // in 400 ms is also inside the existing angular envelope.
        for (axis, time, radians) in [(SIMD3<Float>(0, 1, 0), 0.26, Float.pi),
                                      ([1, 0, 0], 0.30, 2.20), ([1, 0, 0], 0.40, .pi),
                                      ([0, 0, 1], 0.8, .pi)] {
            var filter = TrackingStabilizer()
            filter.ingest(observation(0, kind: .phone))
            filter.miss(at: 0.05)
            let turn = simd_float4x4(simd_quatf(angle: radians, axis: axis))
                .replacingTranslation([0, 1, -1])
            #expect(filter.ingest(observation(time, kind: .phone, transform: turn)) == .reacquired)
        }
    }

    @Test func corroborateTheNewPoseOrReturnToTheOldTrack() {
        var filter = TrackingStabilizer()
        filter.ingest(observation(0))
        filter.miss(at: 0.01)
        #expect(filter.ingest(observation(0.3, x: 2)) == .outlier)
        #expect(filter.ingest(observation(0.3, x: 2)) == .ignored)
        #expect(filter.ingest(observation(0.32, x: -2)) == .outlier)
        #expect(filter.ingest(observation(0.33, x: -2, detected: false)) == .missed)
        #expect(filter.ingest(observation(0.34, x: -2)) == .outlier)
        #expect(filter.ingest(observation(0.36, x: -2.01)) == .reacquired)
        #expect(filter.sample(at: 0.42).displayWorldTransform.translation.x == -2.01)
    }

    @Test func aTranslationOutlierCannotConfirmAnUnrelatedHalfTurn() {
        var filter = TrackingStabilizer()
        filter.ingest(observation(0))
        filter.miss(at: 0.01)
        #expect(filter.ingest(observation(0.29, x: 2)) == .outlier)
        #expect(filter.ingest(observation(0.32, yaw: .pi)) == .outlier)
        #expect(filter.ingest(observation(0.35, yaw: -.pi + 0.01)) == .reacquired)
    }

    @Test func allowPlausibleFastTravelAndFreshAcquisition() {
        var filter = TrackingStabilizer()
        filter.ingest(observation(0))
        filter.miss(at: 0.01)
        var beyond = filter
        #expect(filter.ingest(observation(0.3, x: 0.95)) == .reacquired)
        #expect(beyond.ingest(observation(0.3, x: 0.9501)) == .outlier)
        #expect(beyond.ingest(observation(0.8, x: -3)) == .reacquired)
        #expect(beyond.sample(at: 0.83).displayWorldTransform.translation.x == -3)
        #expect(beyond.remove(id: boxID, at: 0.84) == .removed)
        #expect(beyond.ingest(observation(0.85, x: 4, id: UUID())) == .acquired)
    }
}
