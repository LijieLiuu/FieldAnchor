import simd
import Testing
@testable import FieldAnchor

@Suite("Sustained 3D turns")
struct SustainedTurnTests {
    private var enabled: StabilizerParameters {
        var settings = StabilizerParameters.defaults
        settings.turnModel = .sustained
        return settings
    }

    private func orientation(_ seconds: Double) -> simd_quatf {
        let start = simd_quatf(angle: 2.95, axis: [0, 1, 0])
        let axis = simd_normalize(SIMD3<Float>(1, 2, -1))
        return start * simd_quatf(angle: Float(seconds) * 0.26, axis: axis)
    }

    @Test(arguments: [30, 60, 100])
    func slowTurnReducesLagAndKeepsThePredictionCap(hz: Int) {
        var standard = TrackingStabilizer()
        var turns = TrackingStabilizer(parameters: enabled)
        var old: Float = 0, new: Float = 0, peak: Float = 0
        let delay = 0.04
        for i in 0...4 * hz {
            let t = Double(i) / Double(hz)
            // Cross the quaternion sign seam and alternate representations.
            let q = orientation(t)
            let pose = simd_float4x4(i.isMultiple(of: 2) ? q : simd_quatf(vector: -q.vector))
            let event = observation(t, kind: .phone, transform: pose)
            let a = standard.ingest(event, receivedAt: t + delay)
            let b = turns.ingest(event, receivedAt: t + delay)
            #expect(a == b)
            let reference = orientation(t + delay)
            let base = simd_quatf(standard.sample(at: t + delay).displayWorldTransform)
            let forecast = simd_quatf(turns.sample(at: t + delay).displayWorldTransform)
            if i >= hz {
                old += angularDistance(reference, base)
                new += angularDistance(reference, forecast)
            }
            let corrected = simd_quatf(turns.sample(at: t).displayWorldTransform)
            let longGap = simd_quatf(turns.sample(at: t + 0.5).displayWorldTransform)
            peak = max(peak, angularDistance(corrected, longGap))
        }
        #expect(new < 0.75 * old)
        #expect(peak <= 0.10001)
    }

    @Test func turnEvidenceDoesNotCarryOverToAnotherTrack() {
        var used = TrackingStabilizer(parameters: enabled)
        for i in 0...90 {
            let t = Double(i) / 30
            used.ingest(observation(t, kind: .phone, transform: simd_float4x4(orientation(t))))
        }
        #expect(used.remove(id: boxID, at: 3.02) == .removed)
        var fresh = TrackingStabilizer(parameters: enabled)
        for i in 0...10 {
            let t = 3.1 + Double(i) / 60
            let sample = observation(t, kind: .phone, transform: simd_float4x4(orientation(t)))
            used.ingest(sample)
            fresh.ingest(sample)
            #expect(used.sample(at: t + 0.07).displayWorldTransform == fresh.sample(at: t + 0.07).displayWorldTransform)
        }
    }

    @Test func alternatingJitterAndUprightSymmetryDoNotActivateTheTurnBoost() {
        for kind in [TrackedObjectKind.phone, .keyboard] {
            var standard = TrackingStabilizer()
            var turns = TrackingStabilizer(parameters: enabled)
            for i in 0...120 {
                let t = Double(i) / 60
                let yaw: Float = kind == .phone ? (i.isMultiple(of: 2) ? 0.003 : -0.003) :
                    (i == 91 ? .pi : Float(t) * 0.25)
                let event = observation(t, yaw: yaw, kind: kind)
                let a = standard.ingest(event), b = turns.ingest(event)
                #expect(a == b)
                let replayTime = t + 0.055
                #expect(standard.sample(at: replayTime).displayWorldTransform == turns.sample(at: replayTime).displayWorldTransform)
            }
        }
    }

    @Test func presetsKeepTheOptInAndRetuningRebuildsTheCheckpoints() throws {
        for preset in StabilizerPreset.allCases {
            let adjusted = preset.response(for: enabled)
            #expect(adjusted.turnModel == .sustained)
            #expect(StabilizerPreset.matching(adjusted) == preset)
            #expect(preset.parameters.turnModel == nil)
        }
        let take = try TrackingScenario.phoneLift.makeTake()
        let classic = PreparedReplay(take)
        let retuned = PreparedReplay(retuning: classic, parameters: enabled)
        let rebuilt = PreparedReplay(take, parameters: enabled)
        #expect(retuned.sample(at: 3.5).rejectedObservation)
        var changed = 0
        for i in take.frames.indices {
            let frame = retuned.state(atDelivery: i)
            #expect(frame.displayWorldTransform == rebuilt.state(atDelivery: i).displayWorldTransform)
            if frame.displayWorldTransform != classic.state(atDelivery: i).displayWorldTransform { changed += 1 }
        }
        #expect(changed > 0)
    }
}
