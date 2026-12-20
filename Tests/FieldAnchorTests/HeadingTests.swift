import Testing
import simd
@testable import FieldAnchor

@Suite("Spatial pose diagnostics")
struct HeadingTests {
    private func pair(_ raw: simd_float4x4, _ display: simd_float4x4) -> StabilizedTrackedState {
        StabilizedTrackedState(kind: .phone, timestamp: 1, rawWorldTransform: raw,
            displayWorldTransform: display, rawBoundingBoxCenter: [0, 0.08, 0],
            rawBoundingBoxExtent: [0.08, 0.16, 0.012], trackingState: .tracked,
            rawTimestamp: 0.98, lastSeenTimestamp: 0.98)
    }

    @Test func flatPhoneRetains3DCorrectionAndTimingWithoutSpuriousYaw() throws {
        let axis = SIMD3<Float>(1, 0, 0)
        let before = simd_float4x4(simd_quatf(angle: -.pi / 2 - 0.002, axis: axis))
        let after = simd_float4x4(simd_quatf(angle: -.pi / 2 + 0.002, axis: axis))
        let state = pair(before, after)
        #expect(state.yawCorrectionDegrees == nil)
        #expect(pair(before, matrix_identity_float4x4).yawCorrectionDegrees == nil)
        #expect(pair(matrix_identity_float4x4, after).yawCorrectionDegrees == nil)
        var stats = LiveDiagnostics()
        let frame = ReplayFrame(index: 0, time: 1, state: state, decision: .corrected, reference: nil)
        let sampled = stats.sample(frame)
        let metrics = try #require(sampled)
        #expect(metrics.sampleCount == 1 && metrics.ageP95MS == 20)
        #expect(metrics.peakYawDegrees == nil)
        let peak = try #require(metrics.peakAngleDegrees)
        #expect(abs(peak - 0.229) < 0.001)
        #expect(metrics.peakCorrectionMM == 0)
    }

    @Test func visibleHeadingStillWrapsAndCenterTracksLeverArm() throws {
        let a = simd_float4x4.worldUp(position: .zero, yaw: .pi - 0.01)
        let b = simd_float4x4.worldUp(position: .zero, yaw: -.pi + 0.01)
        let yaw = try #require(pair(a, b).yawCorrectionDegrees)
        #expect(abs(yaw - radiansToDegrees(0.02)) < 0.001)
        let roll = simd_float4x4(simd_quatf(angle: .pi, axis: [0, 0, 1]))
        let state = pair(matrix_identity_float4x4, roll)
        #expect(state.correctionMM == 0)
        let center = try #require(state.centerCorrectionMM)
        #expect(abs(center - 160) < 0.001)
        #expect(StabilizedTrackedState.notSeen(kind: .phone).centerCorrectionMM == nil)
    }

    @Test func phoneLiftCSVSeparatesUndefinedHeadingFromTrueRotation() throws {
        let replay = PreparedReplay(try TrackingScenario.phoneLift.makeTake())
        let report = ReplayAnalysis(replay)
        let rows = ReplayAnalysis.csv(replay).split(separator: "\n")
        let first = rows[1].split(separator: ",", omittingEmptySubsequences: false)
        #expect(first[13].isEmpty && !first[14].isEmpty)
        #expect(report.yawCorrection.count < report.angleCorrection.count)
        let cue = replay.sample(at: 3.5).state
        #expect((cue.yawCorrectionDegrees ?? 0) > 120)
        #expect((cue.correctionMM ?? 1) < 1)
        #expect((cue.centerCorrectionMM ?? 0) > 80)
    }
}
