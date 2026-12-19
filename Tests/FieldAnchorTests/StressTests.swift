import Foundation
import Testing
import simd
@testable import FieldAnchor

@Suite("Motion, cadence and capture boundaries")
struct StressTests {
    @Test(arguments: [10.01, 60.000008, 127.3, 70_000.07])
    func minuteLimitIsIndependentOfEpoch(start: Double) throws {
        var recorder = try TakeRecorder(first: observation(start), parameters: .defaults)
        try recorder.append(observation(start + 1))
        let take = try recorder.finish(at: start + 61)
        #expect(take.frames.last?.timeUs == SpatialTake.maximumDurationUs)
        #expect(take.frames.last?.event == .end)
        #expect(throws: SpatialTake.Problem.duration) {
            try recorder.append(observation(start + 60.01))
        }
    }

    @Test(arguments: [5, 8])
    func normalSlowCadenceDoesNotLookLikeAnOutage(hz: Int) {
        var filter = TrackingStabilizer()
        let interval = 1 / Double(hz)
        for i in 0...24 {
            filter.ingest(observation(Double(i) * interval))
        }
        let last = 24 * interval
        #expect(filter.sample(at: last + 0.95 * interval).trackingState == .tracked)
        #expect(filter.sample(at: last + 0.3).trackingState == .temporarilyLost)
        #expect(filter.sample(at: last + 1).trackingState == .lost)
        let flip = filter.ingest(observation(last + interval, yaw: .pi))
        #expect(flip == .yawRejected)
        #expect(abs(filter.sample(at: last + interval).displayWorldTransform.yawRadians) < 0.001)
    }

    @Test func tinyRotationAndQuaternionSigns() {
        let a = simd_quatf(angle: 2.1, axis: [1, 0, 0])
        let delta = Float.pi / 9_000  // 0.02 degrees
        let b = a * simd_quatf(angle: delta, axis: [0, 1, 0])
        let negative = simd_quatf(vector: -b.vector)
        #expect(abs(angularDistance(a, b) - delta) < 1e-6)
        #expect(abs(angularDistance(a, negative) - delta) < 1e-6)
        #expect(angularDistance(b, negative) < 1e-6)
    }

    @Test(arguments: [15, 30, 60, 90])
    func stationaryImpulseCannotDriveExtrapolation(hz: Int) {
        var filter = TrackingStabilizer()
        let dt = 1 / Double(hz)
        for i in 0...hz { filter.ingest(observation(Double(i) * dt)) }
        let spike = observation(1 + dt, x: 0.08, yaw: .pi)
        #expect(filter.ingest(spike) == .outlier)
        #expect(filter.ingest(spike) == .ignored)
        let before = filter.sample(at: 1 + 1.9 * dt)
        #expect(before.lastSeenTimestamp == 1)
        #expect(before.displayWorldTransform.translation.x == 0)
        #expect(before.displayWorldTransform.yawRadians == 0)
        filter.ingest(observation(1 + 2 * dt))
        let after = filter.sample(at: 1 + 2 * dt + 0.05)
        #expect(after.displayWorldTransform.translation.x == 0)
    }

    @Test(arguments: [-1.0, 1.0])
    func projectionCrossesPiAndStopsAtAngularCap(sign: Double) {
        var filter = TrackingStabilizer()
        let rate = Float(sign * 4)
        for i in 0...60 {
            let t = Double(i) / 60
            let decision = filter.ingest(observation(t, yaw: rate * Float(t)))
            #expect(decision != .yawRejected)
        }
        let yaw = filter.sample(at: 1).displayWorldTransform.yawRadians
        let shortly = filter.sample(at: 1.01).displayWorldTransform.yawRadians
        let later = filter.sample(at: 1.6).displayWorldTransform.yawRadians
        let first = shortestAngleDifference(from: yaw, to: shortly)
        let last = shortestAngleDifference(from: yaw, to: later)
        #expect(abs(first - 0.01 * rate) < 0.01)
        #expect(abs(last - Float(sign) * 0.1) < 1e-5)
        #expect(filter.ingest(observation(1.7, yaw: -0.5)) == .reacquired)
        let reset = filter.sample(at: 1.8).displayWorldTransform.yawRadians
        #expect(abs(reset + 0.5) < 1e-6)
    }

    @Test(arguments: [true, false])
    func synchronizedMissingEventsCannotStarveANewAnchor(missingFirst: Bool) {
        var filter = TrackingStabilizer()
        let replacement = UUID()
        filter.ingest(observation(0))
        for i in 1...60 {
            let t = Double(i) / 30
            let absent = observation(t, detected: false)
            if missingFirst { filter.ingest(absent) }
            filter.ingest(observation(t, x: 1.5, id: replacement, kind: .phone))
            if !missingFirst { filter.ingest(absent) }
            if i == 1 { #expect(filter.activeID == boxID) }
        }
        #expect(filter.activeID == replacement)
        #expect(filter.remove(id: boxID, at: 2) == .ignored)
        let state = filter.sample(at: 2)
        #expect(state.trackingState == .tracked && state.kind == .phone)
        #expect(state.displayWorldTransform.translation.x == 1.5)
        #expect(filter.remove(id: replacement, at: 2) == .removed)
        #expect(filter.ingest(observation(2, id: replacement, kind: .phone)) == .ignored)
    }

    @Test func repeatedLossCancelsPendingJumpInLiveAndReplay() throws {
        var live = LiveTracking(parameters: .defaults)
        live.arm()
        live.consume(.update(observation(0)))
        for t in [0.02, 0.06] {
            live.consume(.update(observation(t, detected: false)))
            live.consume(.update(observation(t + 0.02, x: 0.1)))
        }
        live.stopRecording(at: 0.1)
        let take = try #require(live.recording)
        let played = PreparedReplay(take).sample(at: 0.1)
        let observed = live.sample(at: 0.1, relative: true)
        #expect(observed.decision == .outlier)
        #expect(observed.state.lastSeenTimestamp == 0)
        #expect(played.state.lastSeenTimestamp == observed.state.lastSeenTimestamp)
        #expect(played.state.trackingState == observed.state.trackingState)
        #expect(played.state.displayWorldTransform.translation == observed.state.displayWorldTransform.translation)
    }

    @Test(arguments: [TrackedObjectKind.phone, .box])
    func tiltedSpinUsesBodyLocalRotationAndRejectsIsolatedTurns(kind: TrackedObjectKind) {
        var filter = TrackingStabilizer()
        filter.parameters.fullOrientation = kind == .box
        let start = simd_quatf(angle: 1.7, axis: [1, 0, 0])
        let axis = simd_normalize(SIMD3<Float>(1, 2, -1))
        func rotation(_ angle: Float) -> simd_quatf { simd_quatf(angle: angle, axis: axis) }
        func input(_ t: Double, _ angle: Float) -> RawTrackedObservation {
            observation(t, kind: kind, transform: simd_float4x4(start * rotation(angle)))
        }
        func shown(_ t: Double) -> simd_quatf { simd_quatf(filter.sample(at: t).displayWorldTransform) }
        for i in 0...60 {
            filter.ingest(input(Double(i) / 60, 4 * Float(i) / 60))
        }
        let corrected = shown(1)
        #expect(angularDistance(shown(1.01), corrected * rotation(0.04)) < 0.005)
        #expect(angularDistance(shown(1.6), corrected * rotation(0.1)) < 1e-4)
        #expect(filter.ingest(input(1.02, 6)) == .outlier)
        #expect(filter.sample(at: 1.02).lastSeenTimestamp == 1)
        #expect(filter.ingest(input(1.04, 4.16)) == .corrected)
        #expect(filter.ingest(input(1.06, 6)) == .outlier)
        #expect(filter.ingest(input(1.08, 6)) == .reacquired)
        #expect(angularDistance(shown(1.2), start * rotation(6)) < 1e-5)
    }

    @Test func coherentPickupRecoversBoundedMotionAfterTwoSamples() {
        var filter = TrackingStabilizer()
        filter.ingest(observation(0))
        #expect(filter.ingest(observation(0.05, x: 0.08)) == .outlier)
        #expect(filter.sample(at: 0.09).displayWorldTransform.translation.x == 0)
        #expect(filter.ingest(observation(0.10, x: 0.16)) == .reacquired)
        let corrected = filter.sample(at: 0.10).displayWorldTransform.translation.x
        let projected = filter.sample(at: 0.12).displayWorldTransform.translation.x
        let coasting = filter.sample(at: 0.4).displayWorldTransform.translation.x
        #expect(corrected == 0.16)
        #expect(projected > corrected && projected < corrected + 0.032)
        #expect(coasting >= projected && coasting <= corrected + filter.parameters.maxPredictionStepMeters)
    }

    @Test func conflictingDisplacementsRelocateWithoutInventingVelocity() {
        for point in [SIMD3<Float>(0.12, 1, -1), SIMD3<Float>(0.2, 1.08, -1)] {
            var filter = TrackingStabilizer()
            filter.ingest(observation(0))
            #expect(filter.ingest(observation(0.05, x: 0.2)) == .outlier)
            let next = observation(0.10, transform: .worldUp(position: point, yaw: 0))
            #expect(filter.ingest(next) == .reacquired)
            #expect(filter.sample(at: 0.15).displayWorldTransform.translation == point)
        }
    }
}
