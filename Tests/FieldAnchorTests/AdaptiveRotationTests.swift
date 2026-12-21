import Foundation
import simd
import Testing
@testable import FieldAnchor

@Suite("Adaptive 3D rotation")
struct AdaptiveRotationTests {
    private func settings(_ model: TurnModel?, preset: StabilizerPreset = .balanced) -> StabilizerParameters {
        var result = preset.parameters
        result.turnModel = model
        return result
    }

    private func turn(at t: Double) -> simd_quatf {
        let start = simd_quatf(angle: 2.97, axis: simd_normalize(SIMD3<Float>(3, 2, 1)))
        let spin = simd_quatf(angle: 0.7 * Float(t), axis: simd_normalize(SIMD3<Float>(1, 2, -1)))
        return start * spin
    }

    private func input(at t: Double, _ q: simd_quatf) -> RawTrackedObservation {
        observation(t, kind: .phone, transform: simd_float4x4(q))
    }

    @Test(arguments: [5, 15, 30, 60, 100, 120])
    func followABodyRateAcrossTheQuaternionSeam(hz: Int) {
        var filter = TrackingStabilizer(parameters: settings(.adaptive))
        var peak: Float = 0
        let delay = 0.04
        for i in 0...(4 * hz) {
            let t = Double(i) / Double(hz)
            let q = turn(at: t)
            let raw = input(at: t, i.isMultiple(of: 2) ? q : simd_quatf(vector: -q.vector))
            let decision = filter.ingest(raw, receivedAt: t + delay)
            #expect(decision != .outlier)
            guard i >= hz else { continue }
            let shown = simd_quatf(filter.sample(at: t + delay).displayWorldTransform)
            peak = max(peak, angularDistance(shown, turn(at: t + delay)))
        }
        #expect(peak < 0.002)
    }

    @Test(arguments: StabilizerPreset.allCases)
    func changingBothCoordinateBasesPreservesTheRotationAndCaps(preset: StabilizerPreset) {
        let parameters = settings(.adaptive, preset: preset)
        var a = TrackingStabilizer(parameters: parameters)
        var b = TrackingStabilizer(parameters: parameters)
        let world = simd_quatf(angle: 1.3, axis: SIMD3<Float>(0, 0, 1))
        let body = simd_quatf(angle: -0.8, axis: SIMD3<Float>(0, 1, 0))
        var peak: Float = 0
        for i in 0...180 {
            let t = Double(i) / 60
            let q = turn(at: t) * simd_quatf(angle: sin(Float(t) * 3), axis: [1, 0, 0])
            a.ingest(input(at: t, q))
            b.ingest(input(at: t, world * q * body))
            let corrected = simd_quatf(a.sample(at: t).displayWorldTransform)
            let x = simd_quatf(a.sample(at: t + 0.4).displayWorldTransform)
            let y = simd_quatf(b.sample(at: t + 0.4).displayWorldTransform)
            #expect(angularDistance(corrected, x) < 0.10001)
            peak = max(peak, angularDistance(world * x * body, y))
        }
        #expect(peak < 0.0001)
    }

    @Test func aQuietObjectDoesNotExtrapolateAlternatingNoise() {
        var filter = TrackingStabilizer(parameters: settings(.adaptive))
        for i in 0...180 {
            let t = Double(i) / 60
            let jitter = simd_quatf(angle: i.isMultiple(of: 2) ? 0.012 : -0.012, axis: [1, 0, 0])
            filter.ingest(input(at: t, jitter))
            if i >= 60 {
                let now = filter.sample(at: t)
                let later = filter.sample(at: t + 0.08)
                #expect(now.displayWorldTransform == later.displayWorldTransform)
                #expect(abs(now.displayWorldTransform.columns.1.z) < 0.001)
            }
        }
    }

    @Test func provisionalJumpsHaveNoAuthorityAndResetClearsBothModels() {
        let parameters = settings(.adaptive)
        var filter = TrackingStabilizer(parameters: parameters)
        for i in 0...60 {
            let t = Double(i) / 60
            filter.ingest(input(at: t, turn(at: t)))
        }
        let clean = filter
        let bad = turn(at: 1.01) * simd_quatf(angle: 2.1, axis: [0, 0, 1])
        #expect(filter.ingest(input(at: 1.01, bad)) == .outlier)
        #expect(filter.sample(at: 1.08).displayWorldTransform == clean.sample(at: 1.08).displayWorldTransform)
        #expect(filter.miss(at: 1.02) == .missed)
        var fresh = TrackingStabilizer(parameters: parameters)
        for i in 0...60 {
            let t = 1.36 + Double(i) / 60
            let raw = input(at: t, turn(at: t))
            filter.ingest(raw)
            fresh.ingest(raw)
            #expect(filter.sample(at: t + 0.05).displayWorldTransform == fresh.sample(at: t + 0.05).displayWorldTransform)
        }
    }

    @Test func uprightSymmetryAndLegacyReconstructionRemainAvailable() throws {
        let take = try TrackingScenario.yawFlipStress.makeTake()
        let original = PreparedReplay(take)
        let adaptive = PreparedReplay(retuning: original, parameters: settings(.adaptive))
        for i in take.frames.indices {
            #expect(adaptive.state(atDelivery: i).displayWorldTransform ==
                    original.state(atDelivery: i).displayWorldTransform)
            #expect(adaptive.checkpoints[i].decision == original.checkpoints[i].decision)
        }
    }

    @Test(arguments: [TrackingScenario.phoneLift, .delayedSlide])
    func reconstructionPolicySurvivesEitherClock(scenario: TrackingScenario) throws {
        let take = try scenario.makeTake()
        let legacy = try take.encode()
        var p = take.parameters
        p.turnModel = .adaptive
        let edited = try take.withParameters(p)
        let bytes = try edited.encode()
        let reopened = try SpatialTake.decode(bytes)
        #expect(reopened.version == 4 && reopened.parameters.turnModel == .adaptive)
        #expect(reopened.frames == take.frames && reopened.timing == take.timing)
        #expect(try reopened.withParameters(take.parameters).encode() == legacy)
        for version in [1, 2, 3, 5] {
            let broken = String(decoding: bytes, as: UTF8.self).replacingOccurrences(of: #""version":4"#,
                with: #""version":\#(version)"#)
            #expect(throws: SpatialTake.Problem.version) { try SpatialTake.decode(Data(broken.utf8)) }
        }
        let wrong = String(decoding: bytes, as: UTF8.self).replacingOccurrences(of: "adaptive", with: "sustained")
        #expect(throws: SpatialTake.Problem.version) { try SpatialTake.decode(Data(wrong.utf8)) }
        let prepared = PreparedReplay(reopened)
        let retuned = PreparedReplay(retuning: PreparedReplay(take), parameters: p)
        var cursor = 0
        for frame in take.frames {
            let sequential = prepared.sample(at: frame.seconds, cursor: &cursor)
            let random = retuned.sample(at: frame.seconds)
            #expect(random.decision == sequential.decision)
            #expect(random.state.displayWorldTransform == sequential.state.displayWorldTransform)
        }
    }
}
