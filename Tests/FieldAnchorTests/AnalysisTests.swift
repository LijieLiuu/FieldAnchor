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
        #expect(removed.count == 16)
        #expect(removed[4] == "lost")
        #expect(removed[6...].allSatisfy { $0.isEmpty })
        #expect(replay.sample(at: 0.2).state.opacity(lossDuration: 0.75) >
                replay.sample(at: 0.6).state.opacity(lossDuration: 0.75))
        #expect(replay.sample(at: 0.8).state.opacity(lossDuration: 0.75) == 0)
    }

    @Test func validationIncludesEveryPairAndSeparatesCosts() async throws {
        let suite = try await ValidationResult.runAll()
        #expect(Set(suite.map(\.id)).count == 24)
        for result in suite {
            #expect(result.issues.isEmpty, "\(result.id) \(result.issues)")
        }
        let blind = suite.filter { $0.scenario == .hiddenMotion }
        #expect(blind.count == 3)
        #expect(blind.allSatisfy { ($0.analysis.gapError.peak ?? 0) > 100 })
        #expect(ValidationResult.csv(suite).split(separator: "\n").count == 25)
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
