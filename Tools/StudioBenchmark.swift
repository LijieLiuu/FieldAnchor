import Foundation
import simd

/// Main-actor model latency with a paused playhead. No window, movie or live provider.
#if !RETUNE_BENCHMARK
@main
#endif
@MainActor struct StudioBenchmark {
    enum Fixture: String, CaseIterable {
        case hiddenStop, smoothBox, providerPhone, syntheticPhone

        func makeTake() throws -> SpatialTake {
            if self == .hiddenStop { return try TrackingScenario.hiddenStop.makeTake() }
            let count = SpatialTake.maximumFrameCount
            let frames: [SpatialTake.Frame] = (0..<count).map { i in
                let us = Int((Double(i) * Double(SpatialTake.maximumDurationUs) / Double(count - 1)).rounded())
                let t = Float(us) / 1_000_000
                if self == .syntheticPhone {
                    let p = SIMD3<Float>(sin(t * 3) * 0.17, cos(t * 2) * 0.085, 0.1 * sin(t))
                    let q = simd_quatf(angle: 1.4 * sin(t * 2), axis: simd_normalize([cos(t), 1, sin(t)]))
                    let r = 0.002 * sin(t * 63)
                    let observed = SpatialTake.Pose(position: p + SIMD3(r, r / 2, -r),
                        rotation: (q * simd_quatf(angle: 3 * r, axis: [1, 0, 0])).vector)
                    return .init(timeUs: us, event: .pose, observation: observed,
                                 reference: .init(position: p, rotation: q.vector),
                                 sensorTimeUs: us - 17_000 + (i * 2017) % 4103)
                }
                // Same trajectory as MakeDemo's stress take, also encoded as a
                // generated provider-format input with no reference and 17 ms delay.
                let p = SIMD3<Float>(sin(t * 2) * 0.05, cos(t * 3) * 0.012, 0.04 * sin(t))
                let q = simd_quatf(angle: 0.4 * sin(t), axis: [0, 1, 0])
                let pose = SpatialTake.Pose(position: p, rotation: q.vector)
                return .init(timeUs: us, event: .pose, observation: pose,
                             reference: self == .smoothBox ? pose : nil,
                             sensorTimeUs: self == .smoothBox ? nil : us - 17_000)
            }
            if self == .smoothBox {
                return try .init(source: .synthetic, kind: .box, center: [0, 0.06, 0],
                                 extent: [0.18, 0.12, 0.18], parameters: .defaults, frames: frames)
            }
            return try .init(source: self == .providerPhone ? .arkit : .synthetic, kind: .phone,
                             center: [0, 0.081, 0], extent: [0.08, 0.162, 0.012], parameters: .defaults,
                             frames: frames, timing: self == .providerPhone ? .provider : .simulated)
        }
    }

    static func main() throws {
        for fixture in Fixture.allCases {
            try benchmark(fixture)
        }
    }

    static func benchmark(_ fixture: Fixture) throws {
        // Exercise the same validated file format on both versions. Exclude
        // generation, JSON coding and file I/O from the model measurements.
        let take = try SpatialTake.decode(fixture.makeTake().encode())
        let prepared = PreparedReplay(take)
        let analysis = ReplayAnalysis(prepared)
        let studio = AppModel()
        defer { studio.disappear() }

        func measure(_ operation: String, camera: String = "auto", batch: Int = 1,
                     _ action: (Int) -> Double, verify: (Int, Double) -> Void = { _, _ in }) {
            var times: [Double] = []
            var checksum = 0.0
            let trials = 31
            for i in 0..<(trials + 3) {
                let start = DispatchTime.now().uptimeNanoseconds
                let value = action(i)
                let elapsed = DispatchTime.now().uptimeNanoseconds - start
                verify(i, value)
                if i < 3 { continue }
                times.append(Double(elapsed) / (1_000 * Double(batch)))
                checksum += value
            }
            precondition(checksum.isFinite)
            times.sort()
            let median = times[trials / 2]
            let p95 = times[Int(ceil(Double(trials) * 0.95)) - 1]
            print("\(fixture.rawValue),\(take.frames.count),\(operation),\(camera),\(trials),\(batch),\(median),\(p95),\(checksum)")
        }

        // Include pose and scores in the checksum. Camera correctness is checked
        // separately because the archived app kept its old fit after retuning.
        func signal(_ frame: ReplayFrame, _ report: ReplayAnalysis) -> Double {
            let pose = frame.state.displayWorldTransform
            return Double(pose.translation.x + pose.columns.2.x) +
                Double(report.correction.rms ?? 0) + Double(report.angleCorrection.p95 ?? 0)
        }

        let installed = signal(prepared.sample(at: 0), analysis) + Double(StageCamera(preview: prepared).distance)
        measure("install_precomputed") { _ in
            studio.install(prepared, name: fixture.rawValue, analysis: analysis)
            return signal(studio.frame, studio.analysis) + Double(studio.camera.distance)
        } verify: { _, value in
            precondition(value == installed && studio.analysis.id == analysis.id)
        }
        measure("install_sync") { _ in
            studio.install(PreparedReplay(take), name: fixture.rawValue)
            return signal(studio.frame, studio.analysis) + Double(studio.camera.distance)
        } verify: { _, value in
            precondition(value == installed && studio.analysis.id != analysis.id)
        }
        let batch = 512
        func jump(_ index: Int) -> Double {
            Double((index * 1009) % 25013) * take.duration / 25013
        }
        measure("seek", batch: batch) { i in
            var sum = 0.0
            for j in 0..<batch {
                studio.seek(jump(i * batch + j))
                sum += Double(studio.frame.state.displayWorldTransform.translation.x)
            }
            return sum
        } verify: { i, _ in
            let last = prepared.sample(at: jump((i + 1) * batch - 1))
            precondition(studio.frame.time == last.time && studio.frame.state.displayWorldTransform == last.state.displayWorldTransform)
        }

        let playhead = fixture == .hiddenStop ? 2.5 : 17.315
        var noLead = take.parameters
        noLead.predictionLeadTime = 0
        var capped = take.parameters
        capped.maxPredictionStepMeters = 0.001
        let presets = [StabilizerPreset.smooth.parameters, StabilizerPreset.responsive.parameters]
        for (operation, settings) in [("lead", [noLead, take.parameters]), ("cap", [capped, take.parameters]),
                                      ("preset", presets)] {
            // Reconstruct independently, outside timing, to catch skipped or stale edits.
            let expected = settings.map { parameters in
                let replay = PreparedReplay(take, parameters: parameters)
                return (value: signal(replay.sample(at: playhead), ReplayAnalysis(replay)),
                        camera: StageCamera(preview: replay))
            }
            for manual in [false, true] {
                studio.install(prepared, name: fixture.rawValue, time: playhead, analysis: analysis)
                if manual { studio.camera.zoom = 1.25 }
                let original = studio.camera
                measure(operation, camera: manual ? "manual" : "auto") { i in
                    studio.apply(settings[i % 2])
                    return signal(studio.frame, studio.analysis)
                } verify: { i, value in
                    precondition(studio.replay.parameters == settings[i % 2] && studio.frame.time == playhead)
                    precondition(value == expected[i % 2].value)
                    #if BASELINE
                    precondition(studio.camera == original)
                    #else
                    precondition(studio.camera == (manual ? original : expected[i % 2].camera))
                    #endif
                }
            }
        }
    }
}
