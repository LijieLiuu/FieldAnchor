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
        let expected = [0] + times.dropFirst().flatMap { [$0 - 1, $0] }
        #expect(analysis.waveform.map(\.time) == expected.map { Double($0) / 1_000_000 })
        #expect(analysis.outliers == 1)
        #expect(analysis.heldAngle.peak == 0 && analysis.angleCorrection.peak == 0)
        let spike = try #require(analysis.waveform.first { $0.time == 0.015 })
        #expect(analysis.peak(.centerError, held: true)?.time == 0.015)
        #expect(analysis.peak(.centerError)?.value == 0)
        #expect(analysis.waveform.first { $0.time == 0.014999 }?.heldCenterError == 0)
        #expect(analysis.waveform.first { $0.time == 0.017999 }?.heldCenterError == spike.heldCenterError)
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
            let before = take.frames.dropFirst().filter { $0.event != .end }.map { Double($0.timeUs - 1) / 1_000_000 }
            let times = Set(analysis.points.map(\.time) + take.frames.map(\.seconds) + before)
            #expect(analysis.waveform.map(\.time) == times.sorted())
            for metric in ReplayAnalysis.Metric.allCases {
                let firstPeak = analysis.waveform.compactMap(metric.value).max()
                #expect(analysis.peak(metric)?.value == firstPeak)
                #expect(analysis.peak(metric, held: true)?.value == analysis.waveform.compactMap(metric.held).max())
                if let peak = analysis.peak(metric) {
                    #expect(peak.time == analysis.waveform.first { metric.value($0) == firstPeak }?.time)
                }
            }
        }
    }

    @Test func synchronizedDisplaySamplesDoNotHideAccumulatingPoseAge() throws {
        let pose = SpatialTake.Pose(position: .zero, rotation: [0, 0, 0, 1])
        let events = (0...90).map { tick in
            SpatialTake.Frame(timeUs: (tick * 1_000_000 + 45) / 90, event: .pose, observation: pose, reference: nil)
        }
        let take = try SpatialTake(source: .arkit, kind: .phone, center: .zero,
                                   extent: [0.08, 0.16, 0.01], parameters: .defaults, frames: events)
        let replay = PreparedReplay(take)
        let report = ReplayAnalysis(replay)
        #expect(report.points.count == 91)
        #expect(report.poseAgeMS.peak == 0)
        #expect(report.waveform.count == 181)
        #expect(report.waveform[1].time == 0.011110)
        #expect(report.waveform[1].poseAgeMS == 11.110)
        let peak = try #require(report.peak(.age))
        #expect(peak.value == 11.111)
        #expect(ReplayAnalysis.Metric.age.limit(for: report, compareHold: false) > peak.value)
        #expect(replay.index(at: peak.time) + 1 == replay.index(at: peak.time + 0.000002))
        #expect(report.peak(.age, held: true) == nil)
        #expect(report.peak(.error) == nil)
    }

    @Test func consecutiveMicrosecondsAndTerminalRemovalMergeWithoutDuplicateTicks() throws {
        let pose = SpatialTake.Pose(position: .zero, rotation: [0, 0, 0, 1])
        let frames = [0, 1, 2, 11_110, 11_112].map {
            SpatialTake.Frame(timeUs: $0, event: .pose, observation: pose, reference: nil)
        } + [.init(timeUs: 11_113, event: .removed, observation: nil, reference: nil)]
        let take = try SpatialTake(source: .arkit, kind: .box, center: .zero, extent: [0.1, 0.1, 0.1],
                                   parameters: .defaults, frames: frames)
        let replay = PreparedReplay(take)
        let report = ReplayAnalysis(replay)
        #expect(report.waveform.map { ReplayTime.elapsedMicroseconds($0.time) } ==
            [0, 1, 2, 11_109, 11_110, 11_111, 11_112, 11_113])
        for point in report.waveform {
            let independent = ReplayAnalysis.Point(replay.sample(at: point.time), comparingWith: replay)
            #expect(point.state == independent.state && point.poseAgeMS == independent.poseAgeMS)
        }
        #expect(report.waveform.last?.state == .lost && report.waveform.last?.poseAgeMS == nil)
    }
}
