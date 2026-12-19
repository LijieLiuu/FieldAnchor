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
}
