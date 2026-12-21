import Foundation
import simd

/// Real handheld motion, simulated observations and delivery. The reference
/// comes from the optical system, never from the display replay's interpolant.
/// See BoxFieldLab/Docs/MOTION.md for data credits and reproduction.
@main
private enum MotionBenchmark {
    private static let adaptive = CommandLine.arguments.last == "--adaptive"
    typealias Pose = SpatialTake.Pose
    typealias Sample = TUMTrajectory.Sample
    typealias Matrix = simd_float4x4

    private struct Errors {
        var position: [Double] = []
        var rotation: [Double] = []
        var point: [Double] = []

        mutating func add(_ estimate: Matrix, reference: Matrix, center: SIMD3<Float>) {
            position.append(Double(simd_distance(estimate.translation, reference.translation)) * 1000)
            let radians = angularDistance(simd_quatf(estimate).normalized, simd_quatf(reference).normalized)
            rotation.append(Double(radians) * 180 / .pi)
            let distance = simd_distance(estimate.transformPoint(center), reference.transformPoint(center))
            point.append(Double(distance) * 1000)
        }

        var summary: String {
            [position, rotation, point].map { values in
                let sorted = values.sorted()
                let rms = sqrt(values.reduce(0) { $0 + $1 * $1 } / Double(values.count))
                let p95 = sorted[(95 * values.count - 1) / 100]
                return [rms, p95, sorted.last!].map(decimal).joined(separator: ",")
            }.joined(separator: ",")
        }
    }

    private static func decimal(_ x: Double) -> String {
        precondition(x.isFinite)
        return String(format: "%.6f", x)
    }

    // One deterministic perturbation per *recorded* sample. All delays,
    // phases and estimators reuse the same observation arrays.
    private static func perturbed(_ samples: [Sample], seed: UInt64) -> [Pose] {
        var noise = BenchmarkNoise(seed: seed)
        func vector() -> SIMD3<Float> { [noise.normal(), noise.normal(), noise.normal()] }
        return samples.map { sample in
            let p = sample.pose.position + 0.002 * vector()
            let turn = (Float.pi / 720) * vector()
            let angle = simd_length(turn)
            var q = simd_quatf(vector: sample.pose.rotation)
            if angle > 0 { q *= simd_quatf(angle: angle, axis: turn / angle) }
            return Pose(position: p, rotation: q.normalized.vector)
        }
    }

    /// Last two delivered observations, without any filter. The bounded
    /// variant caps time, translation and rotation but does no smoothing.
    private static func extrapolate(_ a: Sample, _ b: Sample, at now: Int, limits: StabilizerParameters?) -> Matrix {
        let dt = Double(b.timeUs - a.timeUs)
        let horizon = (limits?.predictionLeadTime ?? .infinity) * 1_000_000
        let lead = Float(min(Double(now - b.timeUs), horizon) / dt)
        var offset = lead * (b.pose.position - a.pose.position)
        if let limits, simd_length(offset) > limits.maxPredictionStepMeters {
            offset = simd_normalize(offset) * limits.maxPredictionStepMeters
        }
        let previous = simd_quatf(vector: a.pose.rotation)
        var q = simd_quatf(vector: b.pose.rotation)
        var delta = (previous.inverse * q).normalized
        if delta.real < 0 { delta = simd_quatf(vector: -delta.vector) }
        let length = simd_length(delta.imag)
        if length > 0 {
            let angle = 2 * atan2(length, delta.real) * lead
            q *= simd_quatf(angle: limits == nil ? angle : min(0.1, angle), axis: delta.imag / length)
        }
        return Pose(position: b.pose.position + offset, rotation: q.normalized.vector).matrix
    }

    /// Delay is counted in recorded poses *before* thinning. This makes the
    /// same time history reproducible at both input rates. A final end event
    /// permits scoring all reference instants after the last sparse report.
    private static func take(_ reference: [Sample], input: [Sample], shape: SpatialTake,
                             lag: Int, every: Int, phase: Int) throws -> SpatialTake {
        let origin = reference[phase + lag].timeUs
        var frames: [SpatialTake.Frame] = []
        for j in stride(from: phase, to: input.count - lag, by: every) {
            let delivery = reference[j + lag]
            frames.append(.init(timeUs: delivery.timeUs - origin, event: .pose, observation: input[j].pose,
                                reference: delivery.pose, sensorTimeUs: input[j].timeUs - origin))
        }
        let last = reference[reference.count - 1]
        if frames.last!.timeUs < last.timeUs - origin {
            frames.append(.init(timeUs: last.timeUs - origin, event: .end, observation: nil, reference: last.pose))
        }
        return try SpatialTake(source: .synthetic, kind: shape.kind, center: shape.center, extent: shape.extent,
                               parameters: .defaults, frames: frames, timing: .simulated)
    }

    private static func evaluate(_ clip: SpatialTake, _ reference: [Sample], _ input: [Sample],
                                 lag: Int, every: Int, phase: Int, label: String) -> [String] {
        var noLead = StabilizerParameters.defaults
        noLead.predictionLeadTime = 0
        let presets = StabilizerPreset.allCases
        let baselines = ["hold", "velocity", "limited"]
        var settings = [noLead] + presets.map(\.parameters)
        var methods = baselines + ["noLead"] + presets.map(\.rawValue)
        let models: [TurnModel] = adaptive ? [.sustained, .adaptive] : [.sustained]
        for model in models {
            for preset in presets {
                var p = preset.parameters
                p.turnModel = model
                settings.append(p)
                methods.append(preset.rawValue + (model == .sustained ? "Turns" : "Adaptive"))
            }
        }
        let filters = settings.map { PreparedReplay(clip, parameters: $0) }
        var errors = methods.map { _ in Errors() }
        var visible = methods.map { _ in 0 }
        var ages: [Int] = [], delays: [Int] = []
        let zero = reference[phase + lag].timeUs
        var cursor = 0
        for (i, truth) in reference.enumerated() where truth.timeUs >= 1_000_000 {
            // Compute the latest eligible sensor index independently of the
            // replay's timestamp search, then check both paths agree.
            let j = i - lag - (i - lag - phase) % every
            let now = Double(truth.timeUs - zero) / 1_000_000
            let held = input[j]
            let views = filters.map { $0.sample(at: now, cursor: &cursor) }
            let index = filters[0].checkpoints[cursor].heldIndex
            precondition(index == (j - phase) / every && j >= every && views.allSatisfy { $0.index == cursor })
            let age = truth.timeUs - held.timeUs
            let delay = reference[j + lag].timeUs - held.timeUs
            precondition(age >= delay && delay >= 0)
            ages.append(age)
            delays.append(delay)
            for b in baselines.indices { visible[b] += 1 }
            var shared = true
            for f in views.indices {
                if views[f].state.hasPose { visible[baselines.count + f] += 1 }
                else { shared = false }
            }
            guard shared else { continue }
            let actual = truth.pose.matrix
            let previous = input[j - every]
            let estimates = [
                held.pose.matrix,
                extrapolate(previous, held, at: truth.timeUs, limits: nil),
                extrapolate(previous, held, at: truth.timeUs, limits: .defaults)
            ] + views.map(\.state.displayWorldTransform)
            for k in methods.indices { errors[k].add(estimates[k], reference: actual, center: clip.center) }
        }
        func timing(_ times: [Int]) -> String {
            let mean = Double(times.reduce(0, +)) / Double(times.count) / 1000
            return decimal(mean) + "," + decimal(Double(times.max()!) / 1000)
        }
        let shared = errors[0].position.count
        precondition(shared > 0 && visible.allSatisfy { (shared...ages.count).contains($0) })
        let stamps = timing(ages) + "," + timing(delays)
        return methods.indices.map { k in
            "\(label),\(lag),\(every),\(phase),\(methods[k]),\(ages.count),\(visible[k]),\(shared),"
                + "\(stamps),\(errors[k].summary)"
        }
    }

    static func main() {
        do {
            let args = CommandLine.arguments.dropLast(adaptive ? 1 : 0)
            guard (2...3).contains(args.count) else { throw CocoaError(.fileReadInvalidFileName) }
            let root = URL(fileURLWithPath: args[1], isDirectory: true)
            let phone = try TrackingScenario.phoneLift.makeTake(hz: 1)
            var demos: [(String, Data)] = []
            var rows = ["sequence,input,delay_samples,stride,phase,method,queries,visible,paired,"
                + "mean_age_ms,max_age_ms,mean_delay_ms,max_delay_ms,"
                + ["translation_mm", "rotation_deg", "point_mm"].flatMap { name in
                    ["rms", "p95", "max"].map { "\(name)_\($0)" }
                }.joined(separator: ",")]
            for (ordinal, name) in TUMTrajectory.names.enumerated() {
                let samples = try TUMTrajectory(root: root, name: name).samples
                let jitter = perturbed(samples, seed: UInt64(271 + ordinal))
                let noisy = zip(samples, jitter).map { Sample(timeUs: $0.timeUs, pose: $1) }
                for (signal, input) in [("asRecorded", samples), ("perturbed", noisy)] {
                    for lag in [0, 2, 4, 8] {
                        for every in [1, 3] {
                            for phase in 0..<every {
                                let clip = try take(samples, input: input, shape: phone, lag: lag, every: every, phase: phase)
                                if lag == 4 && every == 1 && signal == "asRecorded" {
                                    let bytes = try clip.encode()
                                    let roundTrip = try SpatialTake.decode(bytes)
                                    precondition(roundTrip == clip)
                                    demos.append(("TUM-fr1-\(name)-lag4.json", bytes))
                                }
                                rows += evaluate(clip, samples, input, lag: lag, every: every, phase: phase,
                                                 label: "fr1_\(name),\(signal)")
                            }
                        }
                    }
                }
            }
            if args.count == 3 {
                let dir = URL(fileURLWithPath: args[2], isDirectory: true)
                try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
                try Data(credits.utf8).write(to: dir.appendingPathComponent("SOURCE.txt"), options: .withoutOverwriting)
                for (name, bytes) in demos {
                    try bytes.write(to: dir.appendingPathComponent(name), options: .withoutOverwriting)
                }
            }
            print(rows.joined(separator: "\n"))
        } catch {
            FileHandle.standardError.write(Data("Motion benchmark failed. \(error.localizedDescription)\n".utf8))
            exit(1)
        }
    }

    private static let credits = """
    These FieldAnchor simulations adapt optical camera poses from the TUM RGB-D benchmark.
    J. Sturm, N. Engelhard, F. Endres, W. Burgard and D. Cremers, IROS 2012.
    A Benchmark for the Evaluation of RGB-D SLAM Systems.
    https://cvg.cit.tum.de/data/datasets/rgbd-dataset
    Source sequences freiburg1_xyz, freiburg1_rpy, freiburg1_desk, freiburg1_desk2,
    freiburg1_360 and freiburg1_plant.
    The trajectory data and these adaptations are available under CC BY 4.0.
    https://creativecommons.org/licenses/by/4.0/
    Keep this attribution with the data and any derived clips.

    Open a JSON file in FieldAnchor. Each measured camera motion drives a virtual
    phone. Coordinates and timestamps are relative to the first sample. The first
    camera defines +Y up, independent of gravity. Every observation reaches the
    app four recorded poses later (usually 40 ms). Real gaps remain.
    Synthetic refers to the simulated delivery and attachment. The optical poses
    are the reference at event times. Between events the chart interpolates.
    The CSV experiment scores recorded timestamps after the first second only.
    No Vision Pro measurements, RGB images or depth images are included.
    """
}
