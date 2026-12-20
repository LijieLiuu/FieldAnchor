import Foundation
import Testing
@testable import FieldAnchor

@Suite("Evaluation and coverage")
struct AnalysisTests {
    @Test func neverClaimTruthFromHardwareOrHideSilence() throws {
        var recorder = try TakeRecorder(first: observation(0), parameters: .defaults)
        try recorder.append(observation(2))
        try recorder.mark(.removed, at: 2.05)
        let replay = PreparedReplay(try recorder.finish())
        let report = ReplayAnalysis(replay)
        #expect(report.lostSeconds > 1.23)
        #expect(report.observedError.rms == nil && report.gapError.rms == nil)
        #expect(report.angularError.peak == nil)
        #expect(report.gaps == 1)
        #expect(report.lostCount == 2)
        let lines = ReplayAnalysis.csv(replay).split(separator: "\n")
        #expect(lines.count == 4)
        let removed = lines[3].split(separator: ",", omittingEmptySubsequences: false)
        #expect(removed.count == 17)
        #expect(removed[4] == "lost")
        #expect(removed[6...].allSatisfy { $0.isEmpty })
        #expect(replay.sample(at: 0.2).state.opacity(lossDuration: 0.75) >
                replay.sample(at: 0.6).state.opacity(lossDuration: 0.75))
        #expect(replay.sample(at: 0.8).state.opacity(lossDuration: 0.75) == 0)
    }

    @Test func roundedEndpointIsNeverScoredTwice() throws {
        var recorder = try TakeRecorder(first: observation(0), parameters: .defaults)
        try recorder.append(observation(0.066667, x: 0.15))
        let analysis = ReplayAnalysis(PreparedReplay(try recorder.finish()))
        let times = analysis.points.map(\.time)
        #expect(times.count == 7 && times.last == 0.066667)
        #expect(zip(times, times.dropFirst()).allSatisfy { $0 < $1 })
        let rms = try #require(analysis.correction.rms)
        #expect(abs(rms - 150 / sqrt(7)) < 0.001)
    }

    @Test func matchedCoverageDoesNotRewardEarlierExpiry() async throws {
        let rows = try await ValidationResult.runAll()
        let pair = rows.filter { $0.scenario == .hiddenStop }
        let balanced = try #require(pair.first { $0.preset == .balanced })
        let smooth = try #require(pair.first { $0.preset == .smooth })
        let responsive = try #require(pair.first { $0.preset == .responsive })
        #expect(smooth.analysis.lostSeconds < responsive.analysis.lostSeconds)
        #expect(smooth.analysis.gapError.count > responsive.analysis.gapError.count)
        let common = try #require(smooth.shared)
        #expect(common.gap.count == responsive.shared?.gap.count)
        #expect(common.gap.count == balanced.shared?.gap.count)
        let reference = zip(smooth.analysis.points, responsive.analysis.points).compactMap {
            a, b -> Float? in
            guard a.time == b.time, a.state == .temporarilyLost, b.state == .temporarilyLost else { return nil }
            return a.error
        }
        #expect(common.gap.rms == Statistics(reference).rms)
        #expect(common.gap.count == reference.count)
        let all = try #require(ValidationResult.Summary(.smooth, results: rows))
        let shared = try #require(ValidationResult.Summary(.smooth, results: rows, sharedOnly: true))
        #expect(all.lostSeconds == shared.lostSeconds && all.angleDegrees != shared.angleDegrees)
        let csv = ValidationResult.csv(rows).split(separator: "\n").map {
            $0.split(separator: ",", omittingEmptySubsequences: false)
        }
        #expect(csv.allSatisfy { $0.count == csv[0].count })
        let key = try #require(csv[0].firstIndex(of: "shared_gap_samples"))
        let values = csv.filter { $0[0] == "hiddenStop" }.map { $0[key] }
        #expect(Set(values) == [Substring(String(reference.count))])
    }

    @Test func validationIncludesEveryPairAndSeparatesCosts() async throws {
        let suite = try await ValidationResult.runAll()
        #expect(Set(suite.map(\.id)).count == ValidationResult.pairCount)
        for result in suite {
            #expect(result.issues.isEmpty, "\(result.id) \(result.issues)")
        }
        let blind = suite.filter { $0.scenario == .hiddenMotion }
        #expect(blind.count == 3)
        #expect(blind.allSatisfy { ($0.analysis.gapError.peak ?? 0) > 100 })
        #expect(ValidationResult.csv(suite).split(separator: "\n").count == ValidationResult.pairCount + 1)
    }

    @Test func compareAgainstAnIndependentHoldAndReportCoverage() async throws {
        let stop = ReplayAnalysis(PreparedReplay(try TrackingScenario.hiddenStop.makeTake()))
        let moving = ReplayAnalysis(PreparedReplay(try TrackingScenario.hiddenMotion.makeTake()))
        let a = try #require(stop.points.first { $0.time == 2.5 })
        let b = try #require(moving.points.first { $0.time == 2.5 })
        #expect(a.heldError == 0)
        #expect(abs(try #require(b.heldError) - 150) < 0.001)
        #expect((a.error ?? 0) > 20 && (b.error ?? 999) < 130)
        let lost = try #require(stop.points.first { $0.time == 4.5 })
        #expect(lost.heldError == nil && lost.error == nil)

        let phone = ReplayAnalysis(PreparedReplay(try TrackingScenario.phoneLift.makeTake()))
        #expect((phone.heldAngle.peak ?? 0) > 120)
        #expect(ReplayAnalysis.Metric.angleError.limit(for: phone, compareHold: true) > 120)
        let suite = try await ValidationResult.runAll()
        let summary = try #require(ValidationResult.Summary(.balanced, results: suite))
        let pooled = Statistics(suite.filter { $0.preset == .balanced }.flatMap {
            $0.analysis.points.compactMap { $0.state == .tracked ? $0.error : nil }
        })
        let rms = try #require(summary.trackedMM)
        #expect(abs(try #require(pooled.rms) - rms) < 0.0001)
        #expect(summary.lostSeconds > 0)
        #expect(summary.total == TrackingScenario.allCases.count)
        #expect(ValidationResult.Summary(.smooth, results: []) == nil)
        #expect(ValidationResult.report(suite).contains("synthetic"))
    }

    @Test func eventLogMeasuresRejectedPoseAndLeavesGapsBlank() throws {
        var recorder = try TakeRecorder(first: observation(1), parameters: .defaults)
        try recorder.append(observation(1.03, x: 0.12, yaw: 1))
        try recorder.mark(.unavailable, at: 1.05)
        let replay = PreparedReplay(try recorder.finish(at: 1.25))
        let rows = ReplayAnalysis.csv(replay).split(separator: "\n").map {
            $0.split(separator: ",", omittingEmptySubsequences: false)
        }
        #expect(rows[2][3] == "outlier")
        #expect(abs(try #require(Float(rows[2][12])) - 120) < 0.01)
        #expect(abs(try #require(Float(rows[2][14])) - 57.29578) < 0.01)
        for i in [3, 4] {
            #expect(rows[i][12...14].allSatisfy { $0.isEmpty })
            #expect(!rows[i][9].isEmpty)
        }
        let rejected = replay.sample(at: 0.03).state
        #expect(rejected.lastSeenTimestamp == 0)
        #expect(rejected.displayWorldTransform.translation.x == 0)
        #expect(rejected.rawWorldTransform.translation.x == 0.12)
    }

    @Test func statisticsAreReproducible() throws {
        let stats = Statistics((1...20).map(Float.init).reversed())
        #expect(stats.mean == 10.5 && stats.p95 == 19 && stats.peak == 20)
        #expect(abs(try #require(stats.rms) - Float(143.5).squareRoot()) < 0.001)
    }

    @Test func decoderRejectsEmptyFramesEvenViaStandardDecodable() throws {
        let take = try TrackingScenario.steadyOrbit.makeTake()
        var object = try #require(JSONSerialization.jsonObject(with: take.encode()) as? [String:Any])
        object["frames"] = []
        let data = try JSONSerialization.data(withJSONObject: object)
        #expect(throws: SpatialTake.Problem.duration) { try JSONDecoder().decode(SpatialTake.self, from: data) }
    }
}
