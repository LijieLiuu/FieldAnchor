import Testing
import simd
@testable import FieldAnchor

@Suite("Sliding sensor and display diagnostics")
struct LiveDiagnosticsTests {
    @Test func silenceTransitionsEvenWithoutMoreSensorEvents() throws {
        var stats = LiveDiagnostics()
        var live = LiveTracking(parameters: .defaults)
        #expect(stats.canSleep)
        for i in 0..<100 {
            #expect(stats.sample(live.sample(at: Double(i) / 100, relative: false)) == nil)
        }
        live.consume(.update(observation(1)))
        stats.record(live.decision, at: 1)
        let first = try snapshot(stats.sample(live.sample(at: 1, relative: false)))
        #expect(first.sampleCount == 1 && first.transitions.first?.from == .notSeen)
        #expect(!stats.canSleep)
        let gap = try snapshot(stats.sample(live.sample(at: 1.12, relative: false)))
        #expect(gap.gapCount == 1 && gap.lossCount == 0 && gap.sampleCount == 2)
        let lost = try snapshot(stats.sample(live.sample(at: 1.9, relative: false)))
        #expect(lost.sampleCount == 2 && lost.sourceHz == nil)
        #expect(lost.transitions.map(\.to) == [.tracked, .temporarilyLost, .lost])
        #expect(lost.lossCount == 1)
        #expect(!stats.canSleep)
        let expired = try snapshot(stats.sample(live.sample(at: 10, relative: false)))
        #expect(expired == LiveDiagnostics.Snapshot())
        #expect(stats.canSleep)
        #expect(stats.sample(live.sample(at: 11, relative: false)) == nil)
    }

    @Test func countEachDecisionOnceAndSeparateCadenceFromRefresh() throws {
        var stats = LiveDiagnostics()
        stats.record(.acquired, at: 0)
        stats.record(.yawRejected, at: 0.1)
        stats.record(.yawRejected, at: 0.1)
        stats.record(.outlier, at: 0.15)
        stats.record(.outlier, at: 0.17)
        stats.record(.ignored, at: 0.19)
        stats.record(.corrected, at: 0.2)
        stats.record(.outlier, at: 0.18)
        var publications = [LiveDiagnostics.Snapshot]()
        for i in 0...60 {
            let frame = pose(at: Double(i) / 60)
            if let update = stats.sample(frame) { publications.append(update) }
            #expect(stats.sample(frame) == nil)
        }
        let result = try #require(publications.last)
        #expect(publications.count == 5)
        #expect(result.sampleCount == 61)
        #expect(result.jumpRejects == 2 && result.yawRejects == 1)
        #expect(result.sourceHz == 10)
        stats.record(.missed, at: 1.01)
        stats.record(.reacquired, at: 1.2)
        let resumed = try snapshot(stats.sample(pose(at: 1.25)))
        #expect(resumed.sourceHz == nil)
        stats.record(.corrected, at: 1.3)
        let recovered = try snapshot(stats.sample(pose(at: 1.5)))
        #expect(recovered.sourceHz == 10)
        let stale = try snapshot(stats.sample(pose(at: 3.5)))
        #expect(stale.sourceHz == nil && stale.jumpRejects == 2)
    }

    @Test func sensorAgeUsesNearestRankAndCorrectionsExpireAtEightSeconds() throws {
        var stats = LiveDiagnostics()
        stats.record(.outlier, at: 10)
        for i in 0..<20 { _ = stats.sample(pose(at: 10 + Double(i) / 40, millimeters: Float(i))) }
        let result = try snapshot(stats.sample(pose(at: 10.5, millimeters: 20)))
        #expect(result.sampleCount == 21)
        #expect(result.meanCorrectionMM == 10 && result.peakCorrectionMM == 20)
        #expect(result.ageP95MS == 19)
        #expect(result.peakYawDegrees == 0 && (result.peakAngleDegrees ?? 0) > 22)
        let after = try snapshot(stats.sample(pose(at: 18.5)))
        #expect(after.sampleCount == 1 && after.peakCorrectionMM == 0)
        #expect(after.transitions.isEmpty && after.jumpRejects == 0)
    }

    @Test func providerOffsetsUseAcceptedTranslationsOnceAndExpire() throws {
        var stats = LiveDiagnostics()
        let first = 1.0
        for i in 0..<20 {
            let t = first + Double(i) * 0.05
            let decision: TrackingDecision = i == 0 ? .acquired : i == 18 ? .yawRejected : .corrected
            stats.record(decision, at: t, receivedAt: t + Double(i) / 1000, perceivedOffsetMM: Float(i) / 2)
        }
        stats.record(.ignored, at: 2, receivedAt: 2.7, perceivedOffsetMM: 700)
        stats.record(.outlier, at: 2.1, receivedAt: 2.95, perceivedOffsetMM: 850)
        stats.record(.missed, at: 2.2, receivedAt: 3, perceivedOffsetMM: 800)
        for i in 0..<90 { _ = stats.sample(pose(at: 3 + Double(i) / 90)) }
        let aggregate = try snapshot(stats.sample(pose(at: 4.25)))
        #expect(aggregate.sampleCount == 91)
        #expect(aggregate.deliveryP95MS == 18 && aggregate.perceivedOffsetP95MM == 9)
        #expect(aggregate.yawRejects == 1 && aggregate.jumpRejects == 1)
        let expired = try snapshot(stats.sample(pose(at: 11)))
        #expect(expired.deliveryP95MS == nil && expired.perceivedOffsetP95MM == nil)
    }

    @Test func negativeClockOffsetsRemainSignedAndUnavailableMetricsStayEmpty() throws {
        var stats = LiveDiagnostics()
        stats.record(.acquired, at: 1, receivedAt: 0.997)
        stats.record(.corrected, at: 1.01, receivedAt: .infinity, perceivedOffsetMM: .nan)
        let live = try snapshot(stats.sample(pose(at: 1.5)))
        #expect(live.deliveryP95MS == -3 && live.perceivedOffsetP95MM == nil)
    }

    @Test func eventBacklogAndDenseSamplingAreBounded() throws {
        var stats = LiveDiagnostics()
        for i in 0..<4000 { stats.record(.outlier, at: Double(i) / 4000) }
        for i in 0..<4000 { _ = stats.sample(pose(at: Double(i) / 4000)) }
        let result = try snapshot(stats.sample(pose(at: 1)))
        #expect((1...2048).contains(result.jumpRejects))
        #expect((1...2048).contains(result.sampleCount))
    }

    private func snapshot(_ result: LiveDiagnostics.Snapshot?) throws -> LiveDiagnostics.Snapshot {
        try #require(result)
    }

    private func pose(at time: Double, millimeters: Float = 0) -> ReplayFrame {
        let pitch = simd_quatf(angle: 0.4, axis: [1, 0, 0])
        let pose = simd_float4x4(pitch).replacingTranslation([millimeters / 1000, 0, 0])
        let state = StabilizedTrackedState(
            kind: .phone, timestamp: time, rawWorldTransform: matrix_identity_float4x4,
            displayWorldTransform: pose, rawBoundingBoxCenter: .zero,
            rawBoundingBoxExtent: [0.08, 0.16, 0.01], trackingState: .tracked,
            rawTimestamp: time, lastSeenTimestamp: time - Double(millimeters) / 1000)
        return ReplayFrame(index: 1, time: time, state: state, decision: .outlier, reference: nil)
    }
}
