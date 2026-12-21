import Foundation
import simd

/// Controlled replay of measured trajectories. Only delivered samples reach the filters.
/// Fresh truth at each query is reserved for scoring. See ROTATION_RETURNS.md.
@main enum RotationReturn {
    typealias Matrix = simd_float4x4
    static let center = SIMD3<Float>(0, 0.081, 0)
    static let id = UUID()

    static func phone(_ policy: GapPolicy, turn: TurnModel? = .adaptive) -> TrackingStabilizer {
        var parameters = StabilizerParameters.defaults
        parameters.turnModel = turn
        var filter = TrackingStabilizer(parameters: parameters)
        filter.gapPolicy = policy
        return filter
    }

    static func observation(_ x: Matrix, _ source: Double) -> RawTrackedObservation {
        .init(kind: .phone, observationID: id, timestamp: source, rawWorldTransform: x,
              rawBoundingBoxCenter: center, rawBoundingBoxExtent: [0.08, 0.162, 0.012], isCurrentlyDetected: true)
    }

    struct Errors {
        var angles: [Double] = []
        var points: [Double] = []
        var queries = 0
        var temporary = 0

        mutating func score(_ state: StabilizedTrackedState, _ reference: Matrix) {
            queries += 1
            guard state.trackingState == .tracked || state.trackingState == .temporarilyLost else { return }
            if state.trackingState == .temporarilyLost { temporary += 1 }
            let x = state.displayWorldTransform
            let radians = angularDistance(simd_quatf(x).normalized, simd_quatf(reference).normalized)
            angles.append(Double(radians) * 180 / .pi)
            points.append(Double(simd_distance(x.transformPoint(center), reference.transformPoint(center))) * 1000)
        }

        static let columns = "queries,visible,temporary,angleRMS,angleP95,angleP99,anglePeak,pointRMS,pointP95,pointP99,pointPeak"
        var row: String {
            var fields = [String(queries), String(angles.count), String(temporary)]
            for values in [angles, points] {
                let sorted = values.sorted()
                let n = sorted.count
                precondition(n > 0)
                let rms = sqrt(values.reduce(0.0) { $0 + $1 * $1 } / Double(n))
                let scores = [rms, sorted[(n * 95 - 1) / 100], sorted[(n * 99 - 1) / 100], sorted[n - 1]]
                fields += scores.map { String(format: "%.6f", $0) }
            }
            return fields.joined(separator: ",")
        }
    }

    // Boundaries use the same microsecond representation as the recording.
    static func checkTriggers() {
        for hz in [5, 8, 10, 20, 30, 60, 100, 120] {
            let tick = Int((1e6 / Double(hz)).rounded())
            for gap in [tick, 100000, 100001, 100003, 100004, 125000, 125003, 125004, 200000, 250000, 250001, 800000] {
                for missing in [false, true] {
                    var a = phone(.original), b = phone(.memory)
                    for i in 0...hz {
                        let t = Double(tick * i) / 1e6
                        let packet = observation(Matrix(simd_quatf(angle: Float(t), axis: [0, 1, 0])), t)
                        let receipt = t + (i == hz ? 0.19 : 0.01)
                        let original = a.ingest(packet, receivedAt: receipt)
                        let trial = b.ingest(packet, receivedAt: receipt)
                        precondition(original == trial)
                        precondition(a.sample(at: receipt).displayWorldTransform == b.sample(at: receipt).displayWorldTransform)
                    }
                    precondition(b.returnCount == 0)
                    let last = Double(tick * hz) / 1e6
                    if missing {
                        let original = a.miss(at: last + 0.001)
                        let trial = b.miss(at: last + 0.001)
                        precondition(original == trial)
                    }
                    let t = last + Double(gap) / 1e6
                    let packet = observation(Matrix(simd_quatf(angle: Float(t), axis: [0, 1, 0])), t)
                    let original = a.ingest(packet, receivedAt: t + 0.19)
                    let trial = b.ingest(packet, receivedAt: t + 0.19)
                    precondition(original == trial)
                    precondition(a.sample(at: t + 0.19).displayWorldTransform == b.sample(at: t + 0.19).displayWorldTransform)
                    let expected = Double(gap) > max(100000, 2.5 * Double(tick)) + 3.5 && gap <= 250000
                    precondition(b.returnCount == (expected ? 1 : 0), "Trigger \(hz) Hz, \(gap) µs, loss \(missing)")
                }
            }
        }
    }

    static func synthetic(challenge: Bool) {
        checkTriggers()
        print("axis,motion,hz,speed,gapMS,delayMS,impulse,policy,\(Errors.columns)")
        if challenge {
            turns(axis: "y", speeds: [0.2])
            turns(axis: "x", speeds: [0, 0.2, 0.4, 1, 2])
        } else { turns(axis: "y", speeds: [0, 0.4, 1, 2]) }
    }

    static func turns(axis: String, speeds: [Float]) {
        let methods = GapPolicy.allCases
        let direction = axis == "x" ? SIMD3<Float>(1, 0, 0) : SIMD3<Float>(0, 1, 0)
        let other = axis == "x" ? SIMD3<Float>(0, 1, 0) : SIMD3<Float>(1, 0, 0)
        for hz in [30, 100] {
            for speed in speeds {
                for gap in [120, 200, 240] {
                    let offset = speed * Float(gap) / 1000
                    let moving = [("continue", offset, speed), ("stopBefore", 0, 0), ("stopAfter", offset, 0),
                                  ("turnBack", offset, -speed), ("reverse", -offset, -speed), ("restartBack", 0, -speed),
                                  ("reverseStop", -offset, 0), ("partial", offset / 2, 0), ("switchAxis", offset, speed)]
                    let still: [(String, Float, Float)] = [("still", 0, 0), ("nudge", 0.04, 0),
                                                           ("pickup", 1.2 * Float(gap) / 1000, 1.2)]
                    for (name, angle, rate) in speed == 0 ? still : moving {
                        let pivot = simd_quatf(angle: angle, axis: direction)
                        func actual(_ t: Double) -> simd_quatf {
                            pivot * simd_quatf(angle: rate * Float(t), axis: name == "switchAxis" ? other : direction)
                        }
                        for delay in [0, 40, 80] {
                            for impulse: Float in [0, 0.04] {
                                var filters = methods.map { phone($0) }
                                var errors = methods.map { _ in Errors() }
                                for n in -hz...0 {
                                    let t = Double(n) / Double(hz)
                                    let raw = Matrix(simd_quatf(angle: speed * Float(t), axis: direction))
                                    let packet = observation(raw, 1 + t)
                                    for m in methods.indices {
                                        filters[m].ingest(packet, receivedAt: 1 + t + Double(delay) / 1000)
                                    }
                                }
                                for i in 0..<((hz + 3) / 4) {
                                    let t = Double(i) / Double(hz)
                                    let source = 1 + Double(gap) / 1000 + t
                                    let receipt = source + Double(delay) / 1000
                                    let measured = actual(t) * simd_quatf(angle: i == 0 ? impulse : 0, axis: other)
                                    let packet = observation(Matrix(measured), source)
                                    let reference = Matrix(actual(t + Double(delay) / 1000))
                                    for m in methods.indices {
                                        let decision = filters[m].ingest(packet, receivedAt: receipt)
                                        precondition(decision == .corrected || decision == .reacquired)
                                        let result = filters[m].sample(at: receipt)
                                        if i == 0 && (methods[m] == .memory || methods[m] == .supported) {
                                            precondition(filters[0].sample(at: receipt).displayWorldTransform == result.displayWorldTransform)
                                        }
                                        errors[m].score(result, reference)
                                    }
                                }
                                for m in methods.indices {
                                    precondition(filters[m].returnCount == 1 && errors[m].angles.count == errors[m].queries)
                                    print("\(axis),\(name),\(hz),\(speed),\(gap),\(delay),\(impulse),\(methods[m].rawValue),\(errors[m].row)")
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    // Public TUM RGB-D optical poses, Sturm et al., IROS 2012. CC BY 4.0.
    static let streams: [(String, Int, String)] = [
        ("fr2_rpy", 2252591, "e62810c806e3513ffea573780c1bd47c2c0d1d6169918d8f30f7b1ec818e755d"),
        ("fr2_360_hemisphere", 1848779, "a77459c62e5dece665f646103c8e7eac362744138a5fc67ef391e3edd0592dac"),
        ("fr2_pioneer_360", 1489279, "1338bae01eb0219fcfc59b0c1a28c2ee091e36a6490f0cc022846328cebc1a60"),
        ("fr3_long_office_household", 592911, "e255d5d9c5bab915132c7ac5ec4e23f9f1efe98f765b0c9b26ac74e40b02533f"),
        ("fr3_walking_static", 173185, "e18b9028ab473d1ed150a621c32b09a68c630290088f49abfac4f329b81fdc46"),
        ("fr3_walking_rpy", 211641, "9a565a8ea40b6c009c861c955341dd92c2c05924bca33909d0d5283f7bd59739")
    ]
    typealias Sample = TUMTrajectory.Sample
    static let delay = 40_000
    static let gaps = [120, 180, 230]

    struct Trial {
        let start: Int
        let before: Int
        let arrivals: [Int]
    }

    // Use the same disjoint trials for every requested gap length. A trial never
    // straddles a natural hole in the samples. None of these boundaries is a
    // model input. The next trial starts after the longest scoring window.
    static func design(_ samples: [Sample]) -> [Trial] {
        guard samples.count >= 2 else { return [] }
        let times = samples.map(\.timeUs)
        var trials = [Trial]()
        var begin = 0
        for end in 1...times.count where end == times.count || times[end] - times[end - 1] > 50_000 {
            while times[end - 1] - times[begin] >= 2_000_000 {
                guard let before = times[begin..<end].firstIndex(where: { $0 >= times[begin] + 1_000_000 }) else { break }
                let returns = gaps.compactMap { gap in
                    times[before..<end].firstIndex { $0 >= times[before] + gap * 1000 }
                }
                guard let last = returns.last, returns.count == gaps.count else { break }
                let stop = times[last] + delay + 750_000
                guard times[end - 1] >= stop else { break }
                if times[last] - times[before] <= 250_000 {
                    trials.append(Trial(start: begin, before: before, arrivals: returns))
                }
                let next = max(stop, times[begin] + 2_000_000)
                guard let index = times[last..<end].firstIndex(where: { $0 >= next }) else { break }
                begin = index
            }
            begin = end
        }
        return trials
    }

    static func perturb(_ samples: [Sample], seed: UInt64) -> [Matrix] {
        var noise = BenchmarkNoise(seed: seed)
        func vector() -> SIMD3<Float> { [noise.normal(), noise.normal(), noise.normal()] }
        return samples.map { e in
            let p = e.pose.position + 0.002 * vector()
            let v = (Float.pi / 720) * vector()
            var q = simd_quatf(vector: e.pose.rotation)
            if simd_length(v) > 0 { q *= simd_quatf(angle: simd_length(v), axis: simd_normalize(v)) }
            return SpatialTake.Pose(position: p, rotation: q.normalized.vector).matrix
        }
    }

    static func measured(_ root: URL, _ ties: TUMTrajectory.Ties) throws {
        let methods = ["original", "memory", "supported", "sustained", "standard"]
        let phases = ["silent", "return", "settled"]
        print("ties,recording,input,gapMS,withheld,phase,policy,samples,trials,crossings,different,\(Errors.columns)")
        for (number, stream) in streams.enumerated() {
            let (name, bytes, hash) = stream
            let truth = try TUMTrajectory.read(root.appendingPathComponent(name + ".txt"),
                                               expected: (bytes, hash), ties: ties)
            let trials = design(truth)
            guard !trials.isEmpty else { throw CocoaError(.fileReadCorruptFile) }
            let times = truth.map(\.timeUs)
            let exact = truth.map { $0.pose.matrix }
            let noisy = perturb(truth, seed: UInt64(64091 + number))
            for signal in ["recorded", "perturbed"] {
                let input = signal == "recorded" ? exact : noisy
                for (level, gap) in gaps.enumerated() {
                    for withhold in [false, true] {
                        var errors = phases.map { _ in methods.map { _ in Errors() } }
                        var different = phases.map { _ in methods.map { _ in 0 } }
                        var crossings = 0
                        for trial in trials {
                            let after = trial.arrivals[level]
                            let start = times[trial.before] + delay
                            let resume = times[after] + delay
                            var fs = [phone(.original), phone(.memory), phone(.supported),
                                      phone(.original, turn: .sustained), phone(.original, turn: nil)]
                            var cursor = trial.start
                            var returnChecked = false
                            // Only delivered observations reach the estimator. Sample on the actual
                            // reference grid, never interpolate the missing reports across the gap.
                            for i in trial.before..<times.count {
                                let t = times[i]
                                if t < start { continue }
                                if t >= resume + 750_000 { break }
                                while cursor <= i && times[cursor] + delay <= t {
                                    defer { cursor += 1 }
                                    if withhold && cursor > trial.before && cursor < after { continue }
                                    let packet = observation(input[cursor], Double(times[cursor]) / 1e6)
                                    let receipt = Double(times[cursor] + delay) / 1e6
                                    let original = fs[0].ingest(packet, receivedAt: receipt)
                                    for m in 1..<methods.count {
                                        let decision = fs[m].ingest(packet, receivedAt: receipt)
                                        precondition(original == decision, "Changed tracking gate")
                                    }
                                    // The next truth query can already include several receipts.
                                    // Check the very first correction separately, without scoring it.
                                    if withhold && cursor == after {
                                        let initial = fs[0].sample(at: receipt)
                                        for m in 1...2 {
                                            let candidate = fs[m].sample(at: receipt)
                                            precondition(candidate.trackingState == initial.trackingState &&
                                                         candidate.displayWorldTransform == initial.displayWorldTransform,
                                                         "Changed a first return")
                                        }
                                        returnChecked = true
                                    }
                                }
                                let phase = t < resume ? 0 : t < resume + 250_000 ? 1 : 2
                                let now = Double(t) / 1e6
                                let baseline = fs[0].sample(at: now)
                                for m in methods.indices {
                                    let result = m == 0 ? baseline : fs[m].sample(at: now)
                                    let same = result.displayWorldTransform == baseline.displayWorldTransform
                                    precondition(result.trackingState == baseline.trackingState &&
                                                 result.displayWorldTransform.translation == baseline.displayWorldTransform.translation)
                                    if m == 1 || m == 2 {
                                        if !withhold || cursor <= after + 1 { precondition(same, "Changed a control or first return") }
                                    }
                                    if !same { different[phase][m] += 1 }
                                    errors[phase][m].score(result, exact[i])
                                }
                            }
                            precondition(returnChecked == withhold)
                            crossings += fs[0].returnCount
                        }
                        for p in phases.indices {
                            for m in methods.indices {
                                let prefix = "\(ties.rawValue),\(name),\(signal),\(gap),\(withhold ? 1 : 0),"
                                print(prefix + "\(phases[p]),\(methods[m]),\(truth.count),\(trials.count),"
                                      + "\(crossings),\(different[p][m]),\(errors[p][m].row)")
                            }
                        }
                    }
                }
            }
        }
    }

    // Use the same exported take as the interactive demonstration. Here the
    // reference at non-event instants is interpolated, as in the application.
    static func plant(_ url: URL) throws {
        let take = try SpatialTake.decode(Data(contentsOf: url))
        var parameters = StabilizerParameters.defaults
        parameters.turnModel = .adaptive
        let replay = PreparedReplay(take, parameters: parameters)
        for tick in [11_432_499, 11_432_500, 11_462_499, 11_462_500, 11_582_600] {
            let sample = replay.sample(at: Double(tick) / 1e6)
            let event = take.frames[sample.index]
            guard let ref = sample.reference, let angle = sample.angularErrorDegrees, let source = event.sensorTimeUs
            else { throw CocoaError(.fileReadCorruptFile) }
            let point = sample.state.displayWorldTransform.transformPoint(take.center)
            let mm = simd_distance(point, ref.transformPoint(take.center)) * 1000
            print("\(GapPolicy.selection.rawValue),\(tick),\(source),\(event.timeUs),\(sample.decision.rawValue),"
                  + String(format: "%.6f,%.6f", angle, mm))
        }
    }

    static func main() {
        let args = CommandLine.arguments
        if args.count == 2 && ["--synthetic", "--challenge"].contains(args[1]) {
            synthetic(challenge: args[1] == "--challenge")
            return
        }
        do {
            if args.count == 3, args[1] == "--plant" {
                try plant(URL(fileURLWithPath: args[2]))
                return
            }
            guard args.count == 3, let ties = TUMTrajectory.Ties(rawValue: args[2]), ties != .reject else {
                let usage = "Use --synthetic, --challenge, --plant <replay> or <TUM folder> first|last\n"
                FileHandle.standardError.write(Data(usage.utf8))
                exit(64)
            }
            try measured(URL(fileURLWithPath: args[1], isDirectory: true), ties)
        } catch {
            FileHandle.standardError.write(Data("Return study failed. \(error.localizedDescription)\n".utf8))
            exit(1)
        }
    }
}
