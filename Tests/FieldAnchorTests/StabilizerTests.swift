import Foundation
import Testing
import simd
@testable import FieldAnchor

let boxID = UUID(uuidString: "11111111-1111-1111-1111-111111111111")!

func observation(_ time: Double, x: Float = 0, yaw: Float = 0, id: UUID = boxID,
                 kind: TrackedObjectKind = .box, detected: Bool = true,
                 transform: simd_float4x4? = nil) -> RawTrackedObservation {
    .init(kind: kind, observationID: id, timestamp: time,
          rawWorldTransform: transform ?? .worldUp(position: [x, 1, -1], yaw: yaw),
          rawBoundingBoxCenter: [0, 0.06, 0], rawBoundingBoxExtent: [0.18, 0.12, 0.18],
          isCurrentlyDetected: detected)
}

@Suite("Sensor time and bounded prediction")
struct StabilizerTests {
    @Test func staleObservationCannotRefreshTracking() {
        var filter = TrackingStabilizer()
        filter.ingest(observation(0))
        for i in 1...60 {
            #expect(filter.ingest(observation(0)) == .ignored)
            _ = filter.sample(at: Double(i) / 30)
        }
        let state = filter.sample(at: 2)
        #expect(state.trackingState == .lost)
        #expect(state.lastSeenTimestamp == 0)
    }

    @Test func lossAndRemovalAreIndependentOfCorrection() {
        var filter = TrackingStabilizer()
        filter.ingest(observation(1))
        #expect(filter.sample(at: 1.015).trackingState == .tracked)
        #expect(filter.ingest(observation(1, detected: false)) == .missed)
        #expect(filter.ingest(observation(1)) == .ignored)
        #expect(filter.sample(at: 1).trackingState == .temporarilyLost)
        #expect(filter.remove(id: UUID(), at: 1.05) == .ignored)
        #expect(filter.remove(id: boxID, at: 1.1) == .removed)
        #expect(filter.sample(at: 1.1).trackingState == .lost)
        #expect(filter.ingest(observation(1.2, x: 0.5, id: UUID())) == .acquired)
        #expect(filter.sample(at: 1.2).displayWorldTransform.translation.x == 0.5)
    }

    @Test func hardLossResetsHeadingAndVelocity() {
        var filter = moving()
        #expect(filter.sample(at: 2).trackingState == .lost)
        let turn: Float = 2 * .pi / 3
        filter.ingest(observation(2.2, x: -0.4, yaw: turn))
        let state = filter.sample(at: 2.25)
        #expect(abs(state.displayWorldTransform.yawRadians - turn) < 0.00001)
        #expect(state.displayWorldTransform.translation.x == -0.4)
    }

    @Test func holdOneTargetAndIgnoreStaleInputs() {
        var filter = moving()
        let other = UUID()
        #expect(filter.ingest(observation(1.01, id: other)) == .ignored)
        #expect(filter.ingest(observation(1.04, id: other, detected: false)) == .ignored)
        #expect(filter.ingest(observation(0.9, detected: false)) == .ignored)
        #expect(filter.ingest(observation(1.02, x: .nan)) == .ignored)
        #expect(filter.ingest(observation(.infinity)) == .ignored)
        #expect(filter.remove(id: boxID, at: 0.95) == .ignored)
        #expect(filter.sample(at: 1.04).trackingState == .tracked)
        #expect(filter.ingest(observation(2.1, x: 4, id: other)) == .acquired)
        #expect(filter.sample(at: 2.1).displayWorldTransform.translation.x == 4)
    }

    @Test func predictingDoesNotAdvanceTheFilter() {
        var a = moving()
        var b = a
        for i in 1...500 {
            let state = a.sample(at: 1 + Double(i) / 1000)
            #expect(abs(state.displayWorldTransform.translation.x - 0.3) <= a.parameters.maxPredictionStepMeters + 1e-6)
        }
        #expect(abs(a.sample(at: 1.5).displayWorldTransform.translation.x - 0.3) < 0.03)
        a.ingest(observation(1.51, x: 0.3))
        b.ingest(observation(1.51, x: 0.3))
        #expect(a.sample(at: 1.51).displayWorldTransform == b.sample(at: 1.51).displayWorldTransform)
        #expect(abs(a.sample(at: 1.51).displayWorldTransform.translation.x - 0.3) < 0.002)
    }

    @Test(arguments: [5, 8, 15, 30, 60, 90, 120])
    func constantVelocityConvergesAtDifferentCadences(hz: Int) {
        let filter = moving(hz: hz, speed: 0.5, seconds: 2)
        #expect(abs(filter.sample(at: 2).displayWorldTransform.translation.x - 1.0) < 0.003)
        let interpolated = filter.sample(at: 2.02).displayWorldTransform.translation.x
        #expect(abs(interpolated - 1.01) < 0.004)
    }

    @Test(arguments: [5, 8])
    func rareReportsRecoverMotionWithoutMistakingSpikesForVelocity(hz: Int) {
        for speed: Float in [0.3, 0.5] {
            var filter = TrackingStabilizer()
            for i in 0...30 where i != 20 {
                let now = Double(i) / Double(hz)
                let x = Float(now) * speed
                let result = filter.ingest(observation(now, x: x))
                if i < 10 { continue }
                let after = filter.sample(at: now + 0.03)
                #expect(result != .outlier)
                #expect(after.trackingState == .tracked)
                #expect(abs(after.displayWorldTransform.translation.x - (x + speed * 0.03)) < 0.008)
            }
        }
        var still = moving(hz: hz, speed: 0, seconds: 3)
        #expect(still.ingest(observation(3 + 1 / Double(hz), x: 0.15)) == .outlier)
        still.ingest(observation(3 + 2 / Double(hz)))
        #expect(still.sample(at: 3 + 2.5 / Double(hz)).displayWorldTransform.translation.x == 0)
    }

    @Test(arguments: [24, 30, 60, 90], [Float(0), 0.0015, 0.003])
    func correlatedNoiseDoesNotLaunchAStationaryTarget(hz: Int, jitter: Float) {
        // Two consecutive noisy measurements fit inside the jump gate.
        // Check the forecast against the envelope of the observed disturbance.
        let driftMM: [Float] = [0, -2, -5, -3, -1, 15, 18, 10, 4, 0]
        for preset in StabilizerPreset.allCases {
            var filter = TrackingStabilizer(parameters: preset.parameters)
            for i in 0..<(hz * 6) {
                filter.ingest(observation(Double(i) / Double(hz), x: i.isMultiple(of: 2) ? jitter : -jitter))
            }
            var peak: Float = 0
            for (i, mm) in driftMM.enumerated() {
                let t = 6 + Double(i) / Double(hz)
                filter.ingest(observation(t, x: mm / 1000))
                for lead in [0.04, 0.08] {
                    let x = filter.sample(at: t + lead).displayWorldTransform.translation.x
                    peak = max(peak, abs(x))
                }
            }
            #expect(peak <= 0.018)
        }
    }

    @Test(arguments: [15, 30, 60, 90], [Float(-0.5), 0.5])
    func anIsolatedSidewaysSpikeDoesNotInheritForwardSpeed(hz: Int, speed: Float) {
        var filter = moving(hz: hz, speed: speed, seconds: 2)
        let next = 2 + 1 / Double(hz)
        let jump = simd_float4x4.worldUp(position: [Float(next) * speed, 1.08, -1], yaw: 0)
        #expect(filter.ingest(observation(next, transform: jump)) == .outlier)
        let during = filter.sample(at: next + 0.005)
        #expect(during.rawWorldTransform.translation.y == 1.08)
        #expect(during.displayWorldTransform.translation.y == 1)
        let returned = 2 + 2 / Double(hz)
        #expect(filter.ingest(observation(returned, x: Float(returned) * speed)) != .outlier)
        let after = filter.sample(at: returned + 0.025)
        #expect(after.trackingState == .tracked && after.displayWorldTransform.translation.y == 1)
        #expect(abs(after.displayWorldTransform.translation.x - Float(returned + 0.025) * speed) < 0.004)
    }

    @Test(arguments: [5, 30, 90], [true, false])
    func briefHalfTurnOnReturnRequiresOneMoreReport(hz: Int, realTurn: Bool) {
        var filter = TrackingStabilizer()
        filter.ingest(observation(0))
        filter.miss(at: 0.01)
        #expect(filter.ingest(observation(0.3, x: 0.02, yaw: .pi)) == .outlier)
        let waiting = filter.sample(at: 0.305)
        #expect(waiting.trackingState == .temporarilyLost && waiting.lastSeenTimestamp == 0)
        #expect(abs(waiting.displayWorldTransform.yawRadians) < 1e-6)
        let t = 0.3 + 1 / Double(hz)
        let angle: Float = realTurn ? -.pi + 0.01 : 0
        #expect(filter.ingest(observation(t, x: 0.03, yaw: angle)) == .reacquired)
        #expect(abs(shortestAngleDifference(from: angle, to: filter.sample(at: t).displayWorldTransform.yawRadians)) < 1e-5)
    }

    @Test func yawAmbiguityOnlyAppliesToUprightTargetsDuringAShortGap() {
        for (kind, angle, gap) in [(TrackedObjectKind.box, Float.pi, 0.8),
                                   (.box, .pi, 0.65), (.phone, .pi, 0.3), (.box, .pi * 2 / 3, 0.3)] {
            var filter = TrackingStabilizer()
            filter.ingest(observation(0, kind: kind))
            filter.miss(at: 0.01)
            #expect(filter.ingest(observation(gap, yaw: angle, kind: kind)) == .reacquired)
            let state = filter.sample(at: gap)
            #expect(abs(shortestAngleDifference(from: angle, to: state.displayWorldTransform.yawRadians)) < 1e-5)
        }
    }

    @Test func flippedBoxIsRejectedButPersistentTurnRecovers() {
        var filter = TrackingStabilizer()
        filter.ingest(observation(0))
        for i in 1...12 {
            #expect(filter.ingest(observation(Double(i)/30, yaw: .pi)) == .yawRejected)
        }
        #expect(abs(filter.sample(at: 0.4).displayWorldTransform.yawRadians) < 1e-6)
        for i in 13...32 { filter.ingest(observation(Double(i)/30, yaw: .pi)) }
        #expect(abs(abs(filter.sample(at: 1.1).displayWorldTransform.yawRadians) - .pi) < 0.001)
    }

    @Test func phoneUsesFullAttitudeAndNoYawRejection() {
        var filter = TrackingStabilizer()
        filter.ingest(observation(0, kind: .phone))
        let rotation = simd_float4x4(simd_quatf(angle: 2.2, axis: [1,0,0]))
        for i in 1...30 {
            #expect(filter.ingest(observation(Double(i)/30, kind: .phone, transform: rotation)) != .yawRejected)
        }
        let pose = filter.sample(at: 1).displayWorldTransform
        #expect(abs(pose.columns.1.z - sin(2.2)) < 0.01)
        #expect(abs(pose.determinant - 1) < 1e-5)
    }

    @Test func outlierDoesNotPoisonVelocityButTwoSamplesCanRelocate() {
        var filter = TrackingStabilizer()
        filter.ingest(observation(0))
        #expect(filter.ingest(observation(0.03, x: 0.9)) == .outlier)
        #expect(filter.sample(at: 0.04).displayWorldTransform.translation.x == 0)
        #expect(filter.ingest(observation(0.06, x: 0)) == .corrected)
        #expect(filter.ingest(observation(0.09, x: 1)) == .outlier)
        #expect(filter.ingest(observation(0.12, x: 1.01)) == .reacquired)
        #expect(filter.sample(at: 0.125).displayWorldTransform.translation.x == 1.01)
    }

    @Test func invalidRotationAndReflectionNeverReachTheDisplay() {
        var filter = TrackingStabilizer()
        for scale: Float in [-1, 0, 2, .infinity, .nan] {
            var t = matrix_identity_float4x4
            t.columns.0.x = scale
            #expect(filter.ingest(observation(0.1, transform: t)) == .ignored)
        }
        #expect(filter.sample(at: 0.12).trackingState == .notSeen)
    }

    @Test(arguments: [5, 8])
    func canReturnImmediatelyAfterTwoCoherentFalseReports(hz: Int) {
        var filter = TrackingStabilizer()
        let dt = 1 / Double(hz)
        for i in 0...10 { filter.ingest(observation(Double(i) * dt)) }
        #expect(filter.ingest(observation(11 * dt, x: 0.07)) == .outlier)
        #expect(filter.ingest(observation(12 * dt, x: 0.14)) == .reacquired)
        #expect(filter.ingest(observation(13 * dt)) == .corrected)
        #expect(abs(filter.sample(at: 13 * dt).displayWorldTransform.translation.x) < 0.001)
    }

    @Test(arguments: [false, true])
    func sparseReversalAfterBrakingDoesNotRequireATurn(turn: Bool) {
        var filter = TrackingStabilizer()
        for i in 0...10 {
            let x = Float(min(i, 8)) * 0.09
            filter.ingest(observation(Double(i) * 0.2, x: x, yaw: turn ? 3 * x : 0))
        }
        #expect(filter.ingest(observation(2.2, x: 0.63, yaw: turn ? 1.89 : 0)) == .corrected)
        #expect(abs(filter.sample(at: 2.2).displayWorldTransform.translation.x - 0.63) < 0.001)
    }

    @Test func aStalePositionIsTooFarForOneEighthOfASecond() {
        var filter = TrackingStabilizer()
        for i in 0...12 { filter.ingest(observation(Double(i) / 8, x: Float(min(i, 8)) * 0.05625)) }
        var plausible = filter
        #expect(plausible.ingest(observation(1.625, x: 0.39375)) == .corrected)
        #expect(filter.ingest(observation(1.625, x: 0.36)) == .outlier)
    }

    @Test func recentMotionDoesNotExcuseUnrelatedReports() {
        var stopped = TrackingStabilizer()
        for i in 0...10 { stopped.ingest(observation(Double(i) * 0.2, x: Float(min(i, 8)) * 0.09)) }
        for position: SIMD3<Float> in [[0.72, 1.09, -1], [0.81, 1, -1], [0.55, 1, -1]] {
            var test = stopped
            let jump = observation(2.2, transform: .worldUp(position: position, yaw: 0))
            #expect(test.ingest(jump) == .outlier)
        }
        var gap = stopped
        #expect(gap.miss(at: 2.1) == .missed)
        #expect(gap.ingest(observation(2.2, x: 0.63)) == .outlier)
        #expect(gap.sample(at: 2.2).trackingState == .temporarilyLost)
        for i in 11...20 { stopped.ingest(observation(Double(i) * 0.2, x: 0.72)) }
        #expect(stopped.ingest(observation(4.2, x: 0.63)) == .outlier)
    }

    @Test(arguments: [Float(0.45), 0.9, 2.5])
    func falseContinuationAfterAStopIsNotEvidenceOfMotion(speed: Float) {
        var filter = TrackingStabilizer()
        for i in 0...20 {
            let t = Double(i) / 5
            filter.ingest(observation(t, x: Float(t - 4) * speed))
        }
        // The first post-stop report says the target is stationary. A single
        // false report then lands exactly on the old constant-velocity path.
        #expect(filter.ingest(observation(4.2)) == .corrected)
        #expect(filter.ingest(observation(4.4, x: 0.4 * speed)) == .outlier)
        #expect(abs(filter.sample(at: 4.44).displayWorldTransform.translation.x) < 0.045)
        #expect(filter.ingest(observation(4.6)) == .reacquired)
        #expect(abs(filter.sample(at: 4.6).displayWorldTransform.translation.x) < 0.001)
    }

    private func moving(hz: Int = 30, speed: Float = 0.3, seconds: Int = 1) -> TrackingStabilizer {
        var filter = TrackingStabilizer()
        for i in 0...(seconds * hz) {
            let t = Double(i) / Double(hz)
            filter.ingest(observation(t, x: Float(t) * speed))
        }
        return filter
    }
}
