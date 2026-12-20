import simd
import Testing
@testable import FieldAnchor

@Suite("Object-local probe registration")
struct ProbeRegistrationTests {
    private func frame(shift: Float = 0, raw: simd_float4x4 = matrix_identity_float4x4,
                       reference: simd_float4x4? = matrix_identity_float4x4) -> ReplayFrame {
        // Half a turn about X, followed by translation along world Y.
        var display = simd_float4x4(diagonal: [1, -1, -1, 1])
        display.columns.3.y = shift
        let state = StabilizedTrackedState(
            kind: .box, timestamp: 0, rawWorldTransform: raw, displayWorldTransform: display,
            rawBoundingBoxCenter: [0, 0.06, 0], rawBoundingBoxExtent: [0.1, 0.12, 0.2],
            trackingState: .tracked, rawTimestamp: 0, lastSeenTimestamp: 0)
        return ReplayFrame(index: 0, time: 0, state: state, decision: .corrected, reference: reference)
    }

    @Test func oppositePinsHaveDifferentLeverArmsDespiteZeroOriginError() throws {
        let sample = frame()
        #expect(sample.positionErrorMM == 0 && sample.state.correctionMM == 0)
        // A half-length on the longest side is 100 mm. The two signed Y
        // coordinates are +160 and -40 mm. A half turn doubles each radius.
        let cases: [(Float, Float)] = [(0.5, 320), (-0.5, 80)]
        for (y, expected) in cases {
            let pin = try #require(FieldProbe([0, y, 0]))
            let error = try #require(pin.errorMM(in: sample, for: sample.state.displayWorldTransform))
            let correction = try #require(pin.correctionMM(in: sample.state))
            #expect(abs(error - expected) < 0.001)
            #expect(abs(correction - expected) < 0.001)
            #expect(pin.errorMM(in: sample, for: sample.state.rawWorldTransform) == 0)
        }
    }

    @Test func translationCanCancelRotationAndCorrectionNeedsNoReference() throws {
        let pin = try #require(FieldProbe([0, 0.5, 0]))
        var raw = matrix_identity_float4x4
        raw.columns.3 = [0.03, -0.04, 0, 1]
        // The display returns this pin to its original location. The raw
        // report is displaced by 30 mm horizontally and 40 mm vertically.
        let sample = frame(shift: 0.32, raw: raw)
        let error = try #require(pin.errorMM(in: sample, for: sample.state.displayWorldTransform))
        #expect(error < 0.001)
        let recorded = frame(shift: 0.32, raw: raw, reference: nil)
        #expect(pin.errorMM(in: recorded, for: raw) == nil)
        let correction = try #require(pin.correctionMM(in: recorded.state))
        #expect(abs(correction - 50) < 0.001)
    }

    @Test func predictionsRemainMeasurableUntilThePoseExpires() throws {
        let pin = try #require(FieldProbe([0.8, 0, 0]))
        let replay = PreparedReplay(try TrackingScenario.hiddenStop.makeTake())
        let gap = replay.sample(at: 2.5)
        #expect(gap.state.trackingState == .temporarilyLost)
        #expect(pin.errorMM(in: gap, for: gap.state.displayWorldTransform) != nil)
        #expect(pin.correctionMM(in: gap.state) != nil)
        let unseen = ReplayFrame(index: 0, time: 0, state: .notSeen(kind: .box),
                                 decision: .ignored, reference: matrix_identity_float4x4)
        for sample in [unseen, replay.sample(at: 4.5)] {
            #expect(sample.reference != nil)
            #expect(pin.errorMM(in: sample, for: sample.state.displayWorldTransform) == nil)
            #expect(pin.correctionMM(in: sample.state) == nil)
        }
    }

    @Test func holdIncludesTheRejectedPhoneRotation() throws {
        let replay = PreparedReplay(try TrackingScenario.phoneLift.makeTake())
        let sample = replay.sample(at: 3.5)
        #expect(sample.decision == .outlier)
        let held = try #require(replay.heldObservation(for: sample))
        let pin = try #require(FieldProbe([0, 1, 0]))
        let heldError = try #require(pin.errorMM(in: sample, for: held))
        let displayError = try #require(pin.errorMM(in: sample, for: sample.state.displayWorldTransform))
        let correction = try #require(pin.correctionMM(in: sample.state))
        #expect(heldError > 220 && displayError < 5 && correction > 220)
    }
}
