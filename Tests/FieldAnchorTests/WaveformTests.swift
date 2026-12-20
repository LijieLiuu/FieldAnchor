import Testing
import simd
@testable import FieldAnchor

@Suite("Delivery spikes and the assessment grid")
struct WaveformTests {
    @Test func shortRotationOutlierStaysVisibleWithoutReweightingScores() throws {
        let good = SpatialTake.Pose(position: .zero, rotation: [0, 0, 0, 1])
        let bad = SpatialTake.Pose(position: .zero, rotation: [0, 0, 1, 0])
        let times = [0, 11_111, 15_000, 18_000, 22_222, 33_333]
        let events = times.map { t in
            SpatialTake.Frame(timeUs: t, event: .pose, observation: t == 15_000 ? bad : good, reference: good)
        }
        let take = try SpatialTake(source: .synthetic, kind: .phone, center: [0, 0.081, 0],
                                   extent: [0.08, 0.162, 0.012], parameters: .defaults, frames: events)
        let analysis = ReplayAnalysis(PreparedReplay(take))
        #expect(analysis.points.count == 4)
        #expect(analysis.waveform.map(\.time) == events.map(\.seconds))
        #expect(analysis.outliers == 1)
        #expect(analysis.heldAngle.peak == 0 && analysis.angleCorrection.peak == 0)
        let spike = analysis.waveform[2]
        #expect((spike.centerCorrection ?? 0) > 161)
        #expect((spike.heldCenterError ?? 0) > 161)
        #expect(ReplayAnalysis.Metric.centerCorrection.limit(for: analysis, compareHold: false) >= 162)
        #expect(ReplayAnalysis.Metric.centerError.limit(for: analysis, compareHold: true) >= 162)
        #expect(ReplayAnalysis.Metric.centerError.limit(for: analysis, compareHold: false) == 1)
    }

    @Test func everyDeliveryAppearsExactlyOnceInTheChart() throws {
        for hz in [5, 24, 30, 77, 89, 90, 120] {
            let take = try TrackingScenario.phoneLift.makeTake(hz: hz)
            let analysis = ReplayAnalysis(PreparedReplay(take))
            let times = Set(analysis.points.map(\.time) + take.frames.map(\.seconds))
            #expect(analysis.waveform.map(\.time) == times.sorted())
        }
    }
}
