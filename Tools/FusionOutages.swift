import Foundation
import simd

/// Post hoc stress test. Queries and their truth are scoring inputs only.
/// This never changes the frozen observers or their accept/reject decisions.
enum FusionOutages {
    private typealias Estimate = FusionBenchmark.Estimate
    private typealias Pose = FusionBenchmark.Pose
    private typealias Trial = FusionBenchmark.Trial
    private typealias Rate = BodyRateHistory.Sample
    private static let methods = ["adaptive", "kalman", "cache", "coast"]
    private static let carry = FusionBenchmark.methods.firstIndex(of: "kalman")!
    private static let expiry = StabilizerParameters.defaults.temporaryLossDuration
    private static let adjacent = 12_000 // optical scoring only, exclude holes in the truth clock

    /// Only successful estimates at delivered IMU events enter this cache.
    /// The benchmark has one physical identity. A different accepted optical
    /// source time, including reacquisition, invalidates both support points.
    private struct Support {
        let time: Int
        let source: Int
        let estimate: Estimate
    }

    private struct Cache {
        private var older: Support?
        private var last: Support?

        mutating func update(_ point: Support) {
            guard !point.estimate.fallback, point.source <= point.time,
                  point.time > (last?.time ?? .min) else { return }
            older = last?.source == point.source ? last : nil
            last = point
        }

        /// Explicit ablation. A held value and a bounded two-arrival secant
        /// share identical coverage. Neither renews the optical lifetime.
        func substitutes(at now: Int, source: Int) -> (held: Estimate, coast: Estimate, hasRate: Bool)? {
            guard let last, source == last.source, last.time <= now,
                  Double(now - source) * 1e-6 <= expiry else { return nil }
            var held = last.estimate
            held.fallback = true
            guard let older, last.time - older.time <= 12_000 else { return (held, held, false) }
            let dt = Double(last.time - older.time) * 1e-6
            let horizon = min(0.080, Double(now - last.time) * 1e-6)
            var coast = held
            let step = (last.estimate.position - older.estimate.position) * (horizon / dt)
            let bound = min(0.045, 3 * horizon)
            let limited = simd_length(step) > bound
            coast.position += limited ? simd_normalize(step) * bound : step
            coast.clipped = coast.clipped || limited
            // Right increment, shortest representative in the body's local axes.
            let q = (older.estimate.rotation.inverse * last.estimate.rotation).normalized
            let length = simd_length(q.imag)
            if length > 1e-9 {
                let axis = q.imag * ((q.real < 0 ? -1.0 : 1.0) / length)
                let raw = 2 * atan2(length, abs(q.real)) * horizon / dt
                let angle = min(0.1, 5 * horizon, raw)
                coast.clipped = coast.clipped || angle < raw
                coast.rotation = (held.rotation * simd_quatd(angle: angle, axis: axis)).normalized
            }
            return (held, coast, true)
        }
    }

    private struct Output {
        let source: Int
        let bright: Bool
        let estimates: [Estimate]
        let usedCache: Bool
        let hasRate: Bool
        var fallback: Bool { estimates[1].fallback }
    }

    /// Advance through actual IMU arrivals, never a synthetic display grid.
    /// The observer still consumes optical updates at their own arrival times.
    /// Deliberately dropped IMU packets are absent from 'rates' altogether.
    private struct Stream {
        private var pipeline = FusionBenchmark.Pipeline(trial: .nominal)
        private var through = Int.min
        private var cache = Cache()

        private func sample(at time: Int) -> (state: StabilizedTrackedState, carry: Estimate, source: Int)? {
            guard pipeline.poseIndex >= 2 else { return nil }
            let states = pipeline.filters.map { $0.sample(at: Double(time) * 1e-6) }
            guard states.allSatisfy(\.hasPose), let stamp = states[2].lastSeenTimestamp else { return nil }
            let estimate = pipeline.outageCarry(time, adaptive: Estimate(states[2]))
            return (states[2], estimate, Int((stamp * 1e6).rounded()))
        }

        mutating func query(_ optical: [Pose], _ rates: [Rate], at time: Int) -> Output? {
            guard time >= through else { return nil }
            through = time
            while pipeline.gyroIndex < rates.count {
                let packet = rates[pipeline.gyroIndex]
                let arrival = packet.time + Trial.nominal.gyroLag
                guard arrival <= time else { break }
                pipeline.deliver(optical, rates, through: arrival)
                guard simd_length(packet.radiansPerSecond) <= 12, simd_length(packet.specificForce) <= 80 else { continue }
                guard let value = sample(at: arrival) else {
                    cache = Cache()
                    continue
                }
                cache.update(Support(time: arrival, source: value.source, estimate: value.carry))
            }
            pipeline.deliver(optical, rates, through: time)
            guard let value = sample(at: time) else { return nil }
            let base = value.carry
            let sub = base.fallback ? cache.substitutes(at: time, source: value.source) : nil
            return Output(source: value.source, bright: value.state.opacity(lossDuration: expiry) >= 0.5,
                          estimates: [Estimate(value.state), base, sub?.held ?? base, sub?.coast ?? base],
                          usedCache: sub != nil, hasRate: sub?.hasRate == true)
        }
    }

    private struct Gap {
        let phase: Int
        let length: Int
        func elapsed(_ t: Int) -> Int {
            t < phase || length == 0 ? .max : (t - phase) % 6_100_000
        }
    }

    private struct Pair {
        let time: Int
        let truth: Estimate
        let output: Output
    }

    private struct Magnitude {
        var sum = 0.0
        var peak = 0.0
        mutating func add(_ value: Double) {
            sum += value * value
            peak = max(value, peak)
        }
        func fields(_ count: Int) -> [String] {
            count == 0 ? ["", ""] : [number((sum / Double(count)).squareRoot()), number(peak)]
        }
    }

    private static func number(_ value: Double) -> String { String(format: "%.6f", value) }

    /// A lower pooled RMS can conceal a severe regression on a single
    /// trajectory. Count only matched substitutions and expose both signs.
    private struct Difference {
        var improved = 0, degraded = 0, count = 0
        var worst = 0.0
        mutating func add(_ delta: Double) {
            count += 1
            if delta < -1 { improved += 1 }
            if delta > 1 { degraded += 1 }
            worst = max(worst, delta)
        }
        var fields: [String] {
            count == 0 ? ["", "", ""] : [String(improved), String(degraded), number(worst)]
        }
    }

    private struct Metrics {
        var point = Magnitude(), angle = Magnitude(), origin = Magnitude(), velocity = Magnitude(), relockVelocity = Magnitude()
        var brightStep = Magnitude(), edgeStep = Magnitude()
        var vsCarry = Difference(), vsCache = Difference()
        var truthAtPeak = 0.0
        var samples: [Double] = []

        mutating func add(_ current: Pair, _ previous: Pair?, method: Int, returned: Bool, edge: Bool) {
            let estimate = current.output.estimates[method]
            let truth = current.truth
            let q = (estimate.rotation.inverse * truth.rotation).normalized
            angle.add(2 * atan2(simd_length(q.imag), abs(q.real)) * 180 / .pi)
            origin.add(1_000 * simd_distance(estimate.position, truth.position))
            let error = 1_000 * simd_distance(estimate.center, truth.center)
            point.add(error)
            samples.append(error)
            if current.output.usedCache && method >= 2 {
                let estimates = current.output.estimates
                vsCarry.add(error - 1_000 * simd_distance(estimates[1].center, truth.center))
                if method == 3 { vsCache.add(error - 1_000 * simd_distance(estimates[2].center, truth.center)) }
            }
            guard let previous else { return }
            let old = previous.output.estimates[method]
            let step = estimate.position - old.position
            let actual = truth.position - previous.truth.position
            let speedError = simd_length(step - actual) * 1e6 / Double(current.time - previous.time)
            velocity.add(speedError)
            if returned { relockVelocity.add(speedError) }
            if current.output.bright && previous.output.bright {
                let delta = 1_000 * simd_distance(estimate.center, old.center)
                if delta >= brightStep.peak {
                    truthAtPeak = 1_000 * simd_distance(truth.center, previous.truth.center)
                }
                brightStep.add(delta)
                if edge { edgeStep.add(delta) }
            }
        }
    }

    private struct Results {
        var queries = 0, paired = 0, fallback = 0, cached = 0, secants = 0
        var neighbors = 0, bright = 0, edges = 0, waiting = 0, resumed = 0, linked = 0
        var metrics = methods.map { _ in Metrics() }

        mutating func record(_ current: Pair?, previous: Pair?, end: Int?) {
            queries += 1
            guard let current else { return }
            paired += 1
            let output = current.output
            if output.fallback { fallback += 1 }
            if output.usedCache { cached += 1 }
            if output.hasRate { secants += 1 }
            var returned = false
            if let end {
                if output.source < end { waiting += 1 }
                else if (previous?.output.source ?? .min) < end { returned = true; resumed += 1 }
            }
            let prior = previous.flatMap { current.time > $0.time && current.time - $0.time <= adjacent ? $0 : nil }
            var edge = false
            if let prior {
                neighbors += 1
                if returned { linked += 1 }
                if output.bright && prior.output.bright {
                    bright += 1
                    if output.fallback && !prior.output.fallback && output.source == prior.output.source {
                        edge = true
                        edges += 1
                    }
                }
            }
            for k in methods.indices {
                metrics[k].add(current, prior, method: k, returned: returned, edge: edge)
            }
        }

        static let header = "rooms,input,condition,base_us,gap_ms,window,method,queries,paired,missing,"
            + "carry_fallback,no_cache,held,secant,adjacent,bright,bright_onsets,waiting,resumed,linked,"
            + "point_rms_mm,point_peak_mm,point_p95_mm,origin_rms_mm,origin_peak_mm,angle_rms_deg,angle_peak_deg,"
            + "velocity_rms_mps,velocity_peak_mps,relock_rms_mps,relock_peak_mps,"
            + "step_rms_mm,step_peak_mm,truth_at_peak_mm,onset_rms_mm,onset_peak_mm,"
            + "better_carry,worse_carry,peak_loss_carry_mm,better_cache,worse_cache,peak_loss_cache_mm"

        func printRows(_ prefix: String) {
            for k in methods.indices {
                let m = metrics[k]
                let use = k >= 2 ? cached : 0
                let moving = k == 3 ? secants : 0
                var fields = [queries, paired, queries - paired, fallback, fallback - cached, use - moving,
                              moving, neighbors, bright, edges, waiting, resumed, linked].map(String.init)
                fields += m.point.fields(paired)
                fields.append(paired == 0 ? "" : number(m.samples.sorted()[(95 * paired - 1) / 100]))
                fields += m.origin.fields(paired) + m.angle.fields(paired)
                fields += m.velocity.fields(neighbors) + m.relockVelocity.fields(linked)
                fields += m.brightStep.fields(bright)
                fields.append(bright == 0 ? "" : number(m.truthAtPeak))
                fields += m.edgeStep.fields(edges)
                fields += m.vsCarry.fields + m.vsCache.fields
                print("\(prefix),\(methods[k])," + fields.joined(separator: ","))
            }
        }
    }

    private static func evaluate(_ truth: [Pose], _ input: [Pose], _ rates: [Rate],
                                 gap: Gap, rows: inout [Results]) {
        let optical = input.filter { gap.elapsed($0.time) >= gap.length }
        var stream = Stream()
        var previous: Pair?
        for pose in truth where pose.time >= 1_000_000 {
            let now = pose.time
            let current = stream.query(optical, rates, at: now).map { Pair(time: now, truth: Estimate(pose), output: $0) }
            // Score the commanded delivery gap, not the source interval.
            // Never silently drop a late return, unavailable pose or fallback.
            let sourceTime = now - Trial.nominal.lag
            let elapsed = gap.elapsed(sourceTime)
            var end: Int?
            if elapsed < gap.length {
                rows[1].record(current, previous: previous, end: nil)
            } else if elapsed < gap.length + 100_000 {
                end = sourceTime - elapsed + gap.length
                rows[2].record(current, previous: previous, end: end)
            }
            rows[0].record(current, previous: previous, end: end)
            previous = current
        }
    }

    static func report(_ folder: URL) throws {
        print(Results.header)
        for rooms in [1...3, 4...6] {
            let recordings = try rooms.map { room in
                let data = try TUMVisualInertial(folder: folder, room: room)
                return (data, data.noisy(seed: 81_200 + UInt64(room)))
            }
            for input in ["optical", "noisy"] {
                for length in [0, 250, 700, 900] {
                    let biases: [Trial] = length == 250 ? [.nominal, .bias, .forceBias] : [.nominal]
                    for bias in biases {
                        for outage in [false, true] {
                            let condition = bias.rawValue + (outage ? "+outage" : "")
                            for base in length == 0 ? [0] : [1_250_000, 1_700_000] {
                                var rows = [Results(), Results(), Results()]
                                for (data, noisy) in recordings {
                                    let rates = data.gyro.compactMap { sample -> Rate? in
                                        guard let packet = bias.modify(sample) else { return nil }
                                        return outage ? Trial.outage.modify(packet) : packet
                                    }
                                    for shift in length == 0 ? [0] : [0, 2_000_000, 4_000_000] {
                                        let gap = Gap(phase: base + shift, length: length * 1_000)
                                        evaluate(data.optical, input == "optical" ? data.optical : noisy, rates,
                                                 gap: gap, rows: &rows)
                                    }
                                }
                                let prefix = "\(rooms.lowerBound)-\(rooms.upperBound),\(input),\(condition),\(base),\(length)"
                                rows[0].printRows(prefix + ",all")
                                if length > 0 {
                                    rows[1].printRows(prefix + ",gap")
                                    rows[2].printRows(prefix + ",return")
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    /// Synthetic controls run in the optimized CLI. The paired hidden motions
    /// have identical observations up to a stop, yet opposite best policies.
    static func check() throws {
        struct Failure: LocalizedError {
            let message: String
            var errorDescription: String? { "Outage control failed for \(message)" }
        }
        func require(_ value: Bool, _ message: String) throws {
            if !value { throw Failure(message: message) }
        }
        let base = simd_quatd(angle: 0.6, axis: [0, 0, 1])
        func pose(_ t: Int) -> Pose {
            let s = Double(t) * 1e-6
            let q = base * simd_quatd(angle: 2 * s, axis: [0, 1, 0])
            return Pose(time: t, position: [s, 0, 0], rotation: q)
        }
        var cache = Cache()
        cache.update(Support(time: 0, source: 0, estimate: Estimate(pose(0))))
        var opposite = Estimate(pose(5_000))
        opposite.rotation = simd_quatd(vector: -opposite.rotation.vector)
        cache.update(Support(time: 5_000, source: 0, estimate: opposite))
        guard let result = cache.substitutes(at: 55_000, source: 0) else { throw Failure(message: "support") }
        let moving = Estimate(pose(55_000))
        try require(result.hasRate && simd_distance(result.coast.center, moving.center) < 0.005001
                    && simd_length((moving.rotation.inverse * result.coast.rotation).imag) < 1e-10,
                    "right increment and antipodal signs")
        try require(abs(simd_distance(result.held.center, result.coast.center) - 0.045) < 1e-10,
                    "bounded overshoot after a hidden stop")
        try require(cache.substitutes(at: 4_999, source: 0) == nil
                    && cache.substitutes(at: 55_000, source: 1) == nil
                    && cache.substitutes(at: 750_001, source: 0) == nil, "future, source and expiry")
        cache.update(Support(time: 20_000, source: 0, estimate: Estimate(pose(20_000))))
        try require(cache.substitutes(at: 55_000, source: 0)?.hasRate == false, "missing IMU interval")

        var fast = Cache()
        fast.update(Support(time: 0, source: 0, estimate: Estimate(pose(0))))
        fast.update(Support(time: 5_000, source: 0, estimate: Estimate(pose(50_000))))
        guard let limited = fast.substitutes(at: 15_000, source: 0) else { throw Failure(message: "speed caps") }
        let step = limited.held.rotation.inverse * limited.coast.rotation
        try require(abs(simd_distance(limited.held.position, limited.coast.position) - 0.030) < 1e-10
                    && abs(step.angle - 0.05) < 1e-10 && limited.coast.clipped, "linear and angular speed caps")

        // Exact 20 ms tail, a missing packet run, new optical reports, expiry.
        // Changing query cadence must neither move an answer nor refresh support.
        let times = [215_000, 230_000, 230_001, 260_000, 345_000, 370_000, 380_000, 1_200_000]
        let reports = (Array(0...12) + [33, 34]).map { pose($0 * 10_000) }
        let rates = (Array(0...42) + Array(63...80)).map { Rate(time: $0 * 5_000, radiansPerSecond: [0, 2, 0]) }
        var dense = Stream(), sparse = Stream(), reference = FusionBenchmark.Pipeline(trial: .nominal)
        var tick = 1_000
        for time in times {
            while tick < time {
                _ = dense.query(reports, rates, at: tick)
                tick += 1_000
            }
            let a = dense.query(reports, rates, at: time)
            let b = sparse.query(reports, rates, at: time)
            reference.deliver(reports, rates, through: time)
            let states = reference.filters.map { $0.sample(at: Double(time) * 1e-6) }
            if time == times.last {
                try require(a == nil && b == nil && !states[2].hasPose, "expired visibility")
                continue
            }
            guard let a, let b else { throw Failure(message: "missing query") }
            let original = reference.estimates(time, states: states)[carry]
            func matches(_ x: Estimate, _ y: Estimate) -> Bool {
                x.position == y.position && x.rotation.vector == y.rotation.vector && x.fallback == y.fallback
            }
            try require(matches(a.estimates[1], original) && zip(a.estimates, b.estimates).allSatisfy(matches),
                        "observer and query cadence at \(time)")
            try require(a.usedCache == (time > 230_000 && time < 370_000), "dropout and new source at \(time)")
        }
    }
}
