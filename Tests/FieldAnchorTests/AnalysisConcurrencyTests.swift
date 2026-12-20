import Testing
import simd
@testable import FieldAnchor

@Suite("Replay summary groups")
struct AnalysisConcurrencyTests {
    private func check(_ name: String, _ result: Statistics, _ samples: [Float]) throws {
        try #require(!samples.isEmpty)
        let sorted = samples.sorted()
        var sum: Float = 0
        var squares = 0.0
        for sample in sorted {
            sum += sample
            squares += Double(sample) * Double(sample)
        }
        #expect(result.count == sorted.count, "\(name) count")
        #expect(result.mean == sum / Float(sorted.count), "\(name) mean")
        #expect(result.rms == Float((squares / Double(sorted.count)).squareRoot()), "\(name) RMS")
        #expect(result.p95 == sorted[(95 * sorted.count - 1) / 100], "\(name) p95")
        #expect(result.peak == sorted.last, "\(name) peak")
    }

    // Only the lost tail changes length across the sequential and concurrent paths.
    @Test(arguments: [2_047, 2_048, 2_049])
    func summariesMatchIndependentSeeksAcrossTheCutoff(count: Int) throws {
        func tick(_ i: Int) -> Int { (i * 1_000_000 + 45) / 90 }
        let tilt = simd_quatf(angle: 0.4, axis: [1, 0, 0]).vector
        let truth = SpatialTake.Pose(position: [0.005, 0, 0],
                                     rotation: simd_quatf(angle: 0.2, axis: [0, 1, 0]).vector)
        let start = SpatialTake.Pose(position: .zero, rotation: tilt)
        let flip = SpatialTake.Pose(position: [0.012, 0, 0], rotation: [0, 1, 0, 0])
        let spike = SpatialTake.Pose(position: [1, 0, 0], rotation: tilt)
        let accepted = SpatialTake.Pose(position: [0.018, 0, 0], rotation: tilt)
        let events: [SpatialTake.Frame] = [
            .init(timeUs: 0, event: .pose, observation: start, reference: truth, sensorTimeUs: -10_000),
            .init(timeUs: 33_000, event: .pose, observation: flip, reference: truth, sensorTimeUs: 35_000),
            .init(timeUs: 50_000, event: .pose, observation: spike, reference: truth, sensorTimeUs: 47_000),
            .init(timeUs: 52_000, event: .pose, observation: accepted, reference: truth, sensorTimeUs: 50_000),
            .init(timeUs: 75_000, event: .unavailable, observation: nil, reference: truth, sensorTimeUs: 72_000),
            .init(timeUs: tick(count - 1), event: .end, observation: nil, reference: truth)
        ]
        let take = try SpatialTake(source: .synthetic, kind: .box, center: .zero, extent: [0.1, 0.2, 0.1],
                                   parameters: .defaults, frames: events, timing: .simulated)
        let replay = PreparedReplay(take)
        let report = ReplayAnalysis(replay)
        #expect(report.points.count == count)
        #expect(report.yawRejects == 1 && report.outliers == 1)
        #expect(report.gaps == 1 && report.lostCount == 1)
        #expect(abs(report.lostSeconds - (take.duration - 0.811111)) < 1e-9)
        #expect(report.waveform.contains { $0.time == 0.05 && ($0.correction ?? 0) > 900 })

        // The miss starts at tick 7. The last accepted 50 ms source pose
        // expires just after tick 72. The 50 ms spike fits between ticks.
        let visible = (0...72).map { replay.sample(at: Double(tick($0)) / 1_000_000) }
        let held = visible.indices.map { ($0 < 3 ? start : $0 < 5 ? flip : accepted).matrix }
        let heldErrors = held.map { simd_distance($0.translation, truth.matrix.translation) * 1_000 }
        let heldAngles = try visible.indices.map { index in
            let reference = try #require(visible[index].reference)
            return radiansToDegrees(angularDistance(simd_quatf(held[index]), simd_quatf(reference)))
        }
        try check("tracked", report.observedError, visible.prefix(7).compactMap(\.positionErrorMM))
        try check("gap", report.gapError, visible.dropFirst(7).compactMap(\.positionErrorMM))
        try check("held tracked", report.heldTracked, Array(heldErrors.prefix(7)))
        try check("held gap", report.heldGap, Array(heldErrors.dropFirst(7)))
        try check("angle", report.angularError, visible.compactMap(\.angularErrorDegrees))
        try check("held angle", report.heldAngle, heldAngles)
        try check("correction", report.correction, visible.compactMap(\.state.correctionMM))
        try check("angle correction", report.angleCorrection, visible.compactMap(\.state.angleCorrectionDegrees))
        try check("yaw correction", report.yawCorrection, visible.compactMap(\.state.yawCorrectionDegrees))
        try check("age", report.poseAgeMS, visible.compactMap { $0.age.map { Float($0 * 1_000) } })
        try check("delivery", report.deliveryOffsetMS, [10, -2, 2])
    }
}
