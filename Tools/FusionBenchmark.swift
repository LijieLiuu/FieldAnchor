import Foundation
import simd

/// Matched queries for delayed optical updates and a second, body-mounted
/// rate stream. The estimator sees arrivals only. Neither interpolation of
/// the original pose nor the next gyro sample is used for scoring.
#if !SOURCE_ORDER
@main
#endif
enum FusionBenchmark {
    typealias Pose = TUMVisualInertial.Pose

    enum Trial: String, CaseIterable {
        case zero, short, nominal, long, sparse, occlusion, clock, mount, bias, outage, late, forceBias
        var lag: Int {
            switch self {
            case .zero: 0
            case .short: 20_000
            case .long: 80_000
            default: 40_000
            }
        }
        func delivers(_ i: Int, _ time: Int) -> Bool {
            switch self {
            case .sparse: i.isMultiple(of: 4)
            case .occlusion: time % 2_000_000 < 1_800_000
            default: true
            }
        }
        var gyroLag: Int { self == .late ? 35_000 : 5_000 }

        func modify(_ sample: BodyRateHistory.Sample) -> BodyRateHistory.Sample? {
            var t = sample.time
            var rate = sample.radiansPerSecond
            var force = sample.specificForce
            switch self {
            case .outage where t % 1_000_000 >= 900_000: return nil
            case .clock: t -= 10_000
            case .mount:
                let error = simd_quatd(angle: .pi / 12, axis: [0, 0, 1])
                rate = error.act(rate)
                force = error.act(force)
            case .forceBias: force.x += 0.25
            case .bias: rate.x += 0.06
            default: break
            }
            return .init(time: t, radiansPerSecond: rate, specificForce: force)
        }
    }

    struct Estimate {
        var position: SIMD3<Double>
        var rotation: simd_quatd
        var fallback = false, clipped = false
        init(_ pose: Pose) { position = pose.position; rotation = pose.rotation }
        init(_ state: StabilizedTrackedState) {
            position = SIMD3(state.displayWorldTransform.translation)
            rotation = simd_quatd(vector: SIMD4(simd_quatf(state.displayWorldTransform).vector)).normalized
        }
        func rotated(_ q: simd_quatd?) -> Self {
            var copy = self
            if let q { copy.rotation = q } else { copy.fallback = true }
            return copy
        }
        func propagated(_ forecast: PositionObserver.Forecast?, force: Bool, tight: Bool) -> Self {
            var copy = self
            guard let forecast else { copy.fallback = true; return copy }
            let point = forecast.point(usingForce: force, tight: tight)
            copy.position = point.position
            copy.rotation = forecast.rotation
            copy.clipped = point.clipped
            return copy
        }
        var arm: SIMD3<Double> { rotation.act([0, 0.081, 0]) }
        var center: SIMD3<Double> { position + arm }
    }

    private struct Metrics {
        var angle: [Double] = [], center: [Double] = []
        var visible = 0, fallback = 0, predicted = 0, rejected = 0, clipped = 0
        var originSSE = 0.0, armSSE = 0.0, fallbackSSE = 0.0
        mutating func add(_ estimate: Estimate, _ truth: Estimate) {
            let error = (estimate.rotation.inverse * truth.rotation).normalized
            angle.append(2 * atan2(simd_length(error.imag), abs(error.real)) * 180 / .pi)
            center.append(1_000 * simd_distance(estimate.center, truth.center))
            originSSE += simd_distance_squared(estimate.position, truth.position) * 1e6
            armSSE += simd_distance_squared(estimate.arm, truth.arm) * 1e6
            if estimate.clipped { clipped += 1 }
            if estimate.fallback {
                fallback += 1
                fallbackSSE += simd_distance_squared(estimate.center, truth.center) * 1e6
            }
        }
        var results: String {
            precondition(!angle.isEmpty && angle.count == center.count && angle.count <= visible)
            var columns = [angle, center].flatMap { a -> [Double] in
                let sorted = a.sorted()
                let rms = (a.reduce(0) { $0 + $1 * $1 } / Double(a.count)).squareRoot()
                return [rms, sorted[(a.count * 95 - 1) / 100], sorted.last!]
            }
            let n = Double(angle.count)
            // The mean squared distance over both endpoints cancels
            // the cross term between translation and rotation error.
            columns += [(originSSE / n).squareRoot(), ((originSSE + armSSE) / n).squareRoot(), fallbackSSE]
            return "\(visible),\(predicted),\(rejected),\(angle.count),\(fallback)," +
                columns.map { String(format: "%.6f", $0) }.joined(separator: ",") + ",\(clipped)"
        }
    }

    private static func velocity(_ previous: Pose, _ recent: Pose, now: Int, limited: Bool) -> Estimate {
        let age = now - recent.time
        let span = recent.time - previous.time
        precondition(span > 0 && age >= 0)
        let scale = Double(limited ? min(80_000, age) : age) / Double(span)
        var motion = scale * (recent.position - previous.position)
        if limited, simd_length(motion) > 0.045 { motion = simd_normalize(motion) * 0.045 }
        var q = (previous.rotation.inverse * recent.rotation).normalized
        if q.real < 0 { q = simd_quatd(vector: -q.vector) }
        var result = Estimate(recent)
        result.position += motion
        let length = simd_length(q.imag)
        if length > 0 {
            let angle = 2 * atan2(length, q.real) * scale
            result.rotation *= simd_quatd(angle: limited ? min(0.1, angle) : angle, axis: q.imag / length)
        }
        return result
    }

    /// The scheduler holds no truth reference. Optical and rate streams
    /// advance on delivery, then the exact query time samples all estimators.
    struct Pipeline {
        let trial: Trial
        let id = UUID()
        private var latest: Pose?
        private var previous: Pose?
        private var rates = BodyRateHistory()
        private var fixed = GyroAttitude(learnBias: false)
        private var learned = GyroAttitude(learnBias: true)
        private var position = PositionObserver()
        private var resetModel = PositionObserver(model: .kalmanReset)
        private var carryModel = PositionObserver(model: .kalmanCarry)

        var lastDeliverySourceTime: Int? { latest?.time }

        var audits: [InnovationAudit] {
            [resetModel.constantAudit, resetModel.inertialAudit, carryModel.constantAudit, carryModel.inertialAudit]
        }
        var filters: [TrackingStabilizer] = [nil, TurnModel.sustained, .adaptive].map { model in
            var p = StabilizerParameters.defaults
            p.turnModel = model
            return TrackingStabilizer(parameters: p)
        }
        var rejected = [0, 0, 0]
        var poseIndex = 0
        var gyroIndex = 0
        private var lastGyroSourceTime: Int?

        struct Cursor: Equatable {
            let poses: Int, poseTime: Int?
            let rates: Int, rateTime: Int?
        }

        var cursor: Cursor {
            Cursor(poses: poseIndex, poseTime: latest?.time, rates: gyroIndex, rateTime: lastGyroSourceTime)
        }

        init(trial: Trial) { self.trial = trial }

        private mutating func advanceRates(_ gyro: [BodyRateHistory.Sample], to now: Int) {
            while gyroIndex < gyro.count, gyro[gyroIndex].time + trial.gyroLag <= now {
                lastGyroSourceTime = gyro[gyroIndex].time
                if let packet = trial.modify(gyro[gyroIndex]) { rates.append(packet) }
                gyroIndex += 1
            }
        }

        mutating func deliver(_ poses: [Pose], _ gyro: [BodyRateHistory.Sample], through now: Int) {
            deliver(poses, gyro, through: now) { _ in }
        }

        mutating func deliver(_ poses: [Pose], _ gyro: [BodyRateHistory.Sample], through now: Int,
                              beforeCorrection: (Cursor) throws -> Void) rethrows {
            while poseIndex < poses.count, poses[poseIndex].time + trial.lag <= now {
                let pose = poses[poseIndex]
                defer { poseIndex += 1 }
                guard trial.delivers(poseIndex, pose.time) else { continue }
                let delivery = pose.time + trial.lag
                advanceRates(gyro, to: delivery)
                previous = latest
                latest = pose
                // The loop advances poseIndex on exit. This correction already consumes the pose.
                try beforeCorrection(Cursor(poses: poseIndex + 1, poseTime: pose.time,
                                            rates: gyroIndex, rateTime: lastGyroSourceTime))
                let report = pose.observation(id)
                for i in filters.indices {
                    let decision = filters[i].ingest(report, receivedAt: Double(delivery) * 1e-6)
                    if decision == .outlier { rejected[i] += 1 }
                    guard i == 2, [.corrected, .acquired, .reacquired].contains(decision) else { continue }
                    let reset = decision != .corrected
                    fixed.correct(pose.rotation, at: pose.time, rates: rates, reset: reset)
                    learned.correct(pose.rotation, at: pose.time, rates: rates, reset: reset)
                    if let attitude = fixed.orientation(at: pose.time, rates: rates) {
                        position.correct(pose.position, at: pose.time, attitude: attitude, rates: rates, reset: reset)
                        let acquired = decision == .acquired
                        let returning = decision == .reacquired
                        let score = delivery >= 1_000_000
                        resetModel.correct(pose.position, at: pose.time, attitude: attitude, rates: rates,
                                           reset: acquired, returning: returning, scoring: score)
                        carryModel.correct(pose.position, at: pose.time, attitude: attitude, rates: rates,
                                           reset: acquired, returning: returning, scoring: score)
                    }
                }
            }
            advanceRates(gyro, to: now)
        }

        // The optional outage study also samples at each IMU arrival. Avoid
        // evaluating all 19 references on those additional ticks. Its control
        // compares this path with the original matched estimate.
        func outageCarry(_ now: Int, adaptive: Estimate) -> Estimate {
            adaptive.propagated(carryModel.forecast(at: now, rates: rates, bridge: true),
                                force: true, tight: false)
        }

        func estimates(_ now: Int, states: [StabilizedTrackedState]) -> [Estimate] {
            guard let previous, let latest else { preconditionFailure("Insufficient warm-up") }
            precondition(latest.time + trial.lag <= now)
            let adaptive = Estimate(states[2])
            let short = position.forecast(at: now, rates: rates, bridge: false)
            let long = short ?? position.forecast(at: now, rates: rates, bridge: true)
            let resetForecast = resetModel.forecast(at: now, rates: rates, bridge: true)
            let carryForecast = carryModel.forecast(at: now, rates: rates, bridge: true)
            return [
                Estimate(latest), velocity(previous, latest, now: now, limited: false),
                velocity(previous, latest, now: now, limited: true),
                Estimate(states[0]), Estimate(states[1]), adaptive,
                adaptive.rotated(fixed.orientation(at: now, rates: rates, direct: true)),
                adaptive.rotated(fixed.orientation(at: now, rates: rates)),
                adaptive.rotated(learned.orientation(at: now, rates: rates)),
                adaptive.propagated(short, force: false, tight: true),
                adaptive.propagated(short, force: true, tight: true),
                adaptive.propagated(short, force: false, tight: false),
                adaptive.propagated(short, force: true, tight: false),
                adaptive.propagated(long, force: false, tight: false),
                adaptive.propagated(long, force: true, tight: false),
                adaptive.propagated(resetForecast, force: false, tight: false),
                adaptive.propagated(resetForecast, force: true, tight: false),
                adaptive.propagated(carryForecast, force: false, tight: false),
                adaptive.propagated(carryForecast, force: true, tight: false)
            ]
        }
    }

    static let methods = [
        "hold", "velocity", "limited", "standard", "sustained", "adaptive", "integrated", "corrected", "biasAware",
        "cv45", "inertial45", "cv", "inertial", "cvBridge", "inertialBridge",
        "kalmanCVReset", "kalmanReset", "kalmanCV", "kalman"
    ]

    /// Independent arrival schedule for the nominal trace only. Neither an
    /// ArraySlice nor a query-wide batch goes into an earlier optical correction.
    final class Trace {
        static let header = "room,input,query_us,pose_count,pose_us,imu_count,imu_us,visible_mask,temporary_mask,"
            + "velocity_mm,adaptive_mm,kalmanCV_mm,kalman_mm,kalmanCV_fallback,kalman_fallback"

        let label: String
        private var poses = [Pose]()
        private var gyro = [BodyRateHistory.Sample]()
        private var restricted = Pipeline(trial: .nominal)
        private var matched = 0
        private let selected = ["velocity", "adaptive", "kalmanCV", "kalman"].map { methods.firstIndex(of: $0)! }

        init(_ label: String) { self.label = label }

        private func failure(_ now: Int, _ detail: String) -> NSError {
            NSError(domain: "FusionTrace", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "Trace \(label) at \(now) us: \(detail)"
            ])
        }

        private func supplyRates(_ samples: [BodyRateHistory.Sample], by time: Int) {
            while gyro.count < samples.count, samples[gyro.count].time <= time - 5_000 {
                gyro.append(samples[gyro.count])
            }
        }

        private var expected: Pipeline.Cursor {
            .init(poses: poses.count, poseTime: poses.last?.time, rates: gyro.count, rateTime: gyro.last?.time)
        }

        func advance(_ normal: inout Pipeline, _ optical: [Pose], _ rates: [BodyRateHistory.Sample],
                     through now: Int) throws {
            // Process every optical arrival separately even when a long gap
            // leaves several reports to consume at the next scoring instant.
            var corrections = [Pipeline.Cursor]()
            while poses.count < optical.count, optical[poses.count].time <= now - 40_000 {
                let pose = optical[poses.count]
                let delivery = pose.time + 40_000
                supplyRates(rates, by: delivery)
                poses.append(pose)
                restricted.deliver(poses, gyro, through: delivery)
                guard restricted.cursor == expected else {
                    throw failure(now, "restricted correction at \(delivery): \(restricted.cursor) vs \(expected)")
                }
                corrections.append(expected)
            }
            supplyRates(rates, by: now)
            restricted.deliver(poses, gyro, through: now)
            var pending = corrections.makeIterator()
            try normal.deliver(optical, rates, through: now) { cursor in
                let arrival = pending.next()
                guard arrival == cursor else {
                    throw failure(now, "full correction \(cursor) vs \(String(describing: arrival))")
                }
            }
            guard pending.next() == nil, normal.cursor == expected, restricted.cursor == expected else {
                throw failure(now, "query delivery \(normal.cursor), restricted \(restricted.cursor), expected \(expected)")
            }
        }

        func masks(_ states: [StabilizedTrackedState]) -> (Int, Int) {
            var visible = 0, temporary = 0
            for (index, state) in states.enumerated() {
                if state.hasPose { visible |= 1 << index }
                if state.trackingState == .temporarilyLost { temporary |= 1 << index }
            }
            return (visible, temporary)
        }

        // No truth argument. Compare every unrounded component, even for
        // methods whose point errors are not exported in the smaller CSV.
        func verify(_ now: Int, _ states: [StabilizedTrackedState], _ answers: [Estimate]) throws -> String {
            let other = restricted.filters.map { $0.sample(at: Double(now) * 1e-6) }
            let (visible, temporary) = masks(states)
            guard states.count == 3, other.count == 3, masks(other) == (visible, temporary),
                  let poseTime = poses.last?.time, let rateTime = gyro.last?.time else {
                throw failure(now, "incomplete prefix or different visibility/temporary masks")
            }
            if visible == 7 {
                let prefix = restricted.estimates(now, states: other)
                guard answers.count == 19, prefix.count == 19, methods.count == 19 else {
                    throw failure(now, "expected 19 estimates")
                }
                for k in methods.indices {
                    let a = answers[k], b = prefix[k]
                    guard a.position == b.position, a.rotation.vector == b.rotation.vector,
                          a.fallback == b.fallback, a.clipped == b.clipped else {
                        throw failure(now, "estimate mismatch for \(methods[k])")
                    }
                }
                matched += 1
            } else if !answers.isEmpty {
                throw failure(now, "unexpected unpaired estimate")
            }
            return "\(label),\(now),\(poses.count),\(poseTime),\(gyro.count),\(rateTime),\(visible),\(temporary)"
        }

        func emit(_ fields: String, _ answers: [Estimate], truth: Estimate) {
            let models = selected.map { answers[$0] }
            let errors = models.map { String(1_000 * simd_distance($0.center, truth.center)) }
            let flags = models.suffix(2).map { $0.fallback ? "1" : "0" }
            print(fields + "," + (errors + flags).joined(separator: ","))
        }

        func report(_ count: Int) {
            let line = "\(label): \(matched)/\(count) paired, \(matched * methods.count) estimates checked.\n"
            FileHandle.standardError.write(Data(line.utf8))
        }
    }

    /// Post-estimation diagnostics only. Sorting a pooled array preserves
    /// nearest-rank quantiles that cannot be combined from room summaries.
    private struct Tails {
        var errors = [SIMD4<Double>]()
        var worst = -1.0
        var event = ""

        mutating func append(_ estimate: Estimate, truth: Estimate, room: Int, now: Int, age: Int) {
            let q = (estimate.rotation.inverse * truth.rotation).normalized
            let angle = 2 * atan2(simd_length(q.imag), abs(q.real)) * 180 / .pi
            let origin = simd_distance_squared(estimate.position, truth.position)
            let symmetric = origin + simd_distance_squared(estimate.arm, truth.arm)
            let point = simd_distance(estimate.center, truth.center) * 1_000
            errors.append([point, angle, origin.squareRoot() * 1_000, symmetric.squareRoot() * 1_000])
            if point > worst {
                worst = point
                event = "\(room),\(now),\(age),\(estimate.fallback ? 1 : 0)"
            }
        }

        mutating func merge(_ other: Self) {
            errors.append(contentsOf: other.errors)
            if other.worst > worst { worst = other.worst; event = other.event }
        }

        var results: String {
            precondition(!errors.isEmpty && !event.isEmpty)
            var fields = [String(errors.count)]
            var topShare = 0.0
            for axis in 0..<4 {
                let values = errors.map { $0[axis] }.sorted()
                let rank = (values.count * 95 - 1) / 100
                fields += [values[rank], values.last!].map { String(format: "%.6f", $0) }
                if axis == 0 {
                    let sse = values.reduce(0) { $0 + $1 * $1 }
                    let top = values.suffix((values.count + 99) / 100).reduce(0) { $0 + $1 * $1 }
                    topShare = sse > 0 ? top / sse : 0
                }
            }
            return fields.joined(separator: ",") + "," + String(format: "%.8f", topShare) + "," + event
        }
    }

    // Hold at most one partition × one input × one trial. Keep separate
    // runs for development and held-out, and reinitialize the pipeline in
    // every room. Results are *never* fed back into the filter.
    private static func reportTails(_ folder: URL) throws {
        print("rooms,input,condition,method,paired,point_p95_mm,point_peak_mm,angle_p95_deg,angle_peak_deg,"
            + "origin_p95_mm,origin_peak_mm,symmetric_p95_mm,symmetric_peak_mm,top_point_share,"
            + "peak_room,peak_query_us,peak_optical_age_us,peak_fallback")
        for partition in [1...3, 4...6] {
            let recordings = try partition.map { room in
                let data = try TUMVisualInertial(folder: folder, room: room)
                return (room, data, data.noisy(seed: 81_200 + UInt64(room)))
            }
            for input in ["optical", "noisy"] {
                for trial in Trial.allCases {
                    func emit(_ rows: [Tails], group: String) {
                        for i in methods.indices {
                            print("\(group),\(input),\(trial.rawValue),\(methods[i]),\(rows[i].results)")
                        }
                    }
                    var pool = methods.map { _ in Tails() }
                    for (room, data, noisy) in recordings {
                        let poses = input == "optical" ? data.optical : noisy
                        let samples = try evaluate(data, poses: poses, trial: trial, prefix: "", room: room)
                        emit(samples, group: String(room))
                        for k in methods.indices { pool[k].merge(samples[k]) }
                    }
                    emit(pool, group: partition.map(String.init).joined())
                }
            }
        }
    }

    @discardableResult
    private static func evaluate(_ data: TUMVisualInertial, poses: [Pose], trial: Trial, prefix: String,
                                 room: Int? = nil, trace: Trace? = nil) throws -> [Tails] {
        var tails = methods.map { _ in Tails() }
        var pipeline = Pipeline(trial: trial)
        var queries = 0
        var stats = methods.map { _ in Metrics() }
        for index in data.optical.indices {
            let now = data.optical[index].time
            if let trace { try trace.advance(&pipeline, poses, data.gyro, through: now) }
            else { pipeline.deliver(poses, data.gyro, through: now) }
            guard now >= 1_000_000 else { continue }
            queries += 1
            let states = pipeline.filters.map { $0.sample(at: Double(now) * 1e-6) }
            for k in methods.indices {
                if k < 3 { stats[k].visible += 1; continue }
                let model = min(k - 3, 2)
                if states[model].hasPose { stats[k].visible += 1 }
                if states[model].trackingState == .temporarilyLost { stats[k].predicted += 1 }
                stats[k].rejected = pipeline.rejected[model]
            }
            let paired = states.allSatisfy(\.hasPose)
            let answers = paired ? pipeline.estimates(now, states: states) : []
            if let trace {
                let fields = try trace.verify(now, states, answers)
                if paired { trace.emit(fields, answers, truth: Estimate(data.optical[index])) }
                else { print(fields + ",,,,,,") }
                continue
            }
            guard paired else { continue }
            let truth = Estimate(data.optical[index])
            if let room, let last = pipeline.lastDeliverySourceTime {
                for k in methods.indices {
                    tails[k].append(answers[k], truth: truth, room: room, now: now, age: now - last)
                }
            } else {
                for k in methods.indices { stats[k].add(answers[k], truth) }
            }
        }
        trace?.report(queries)
        guard room == nil, trace == nil else { return tails }
        let audits = pipeline.audits
        let firstAudit = methods.count - audits.count
        let empty = String(repeating: ",", count: InnovationAudit.header.split(separator: ",").count - 1)
        for k in methods.indices {
            let fields = k >= firstAudit ? audits[k - firstAudit].fields : empty
            print("\(prefix),\(trial.rawValue),\(trial.lag),\(trial.gyroLag),\(methods[k]),\(queries),\(stats[k].results),\(fields)")
        }
        return []
    }

    static func main() throws {
        try checkGyroControls()
        try checkInertialControls()
        try checkCovarianceControls()
        try FusionOutages.check()
        let args = CommandLine.arguments
        if args.count == 2, args[1] == "--check" { print("Gyro and position controls passed."); return }
        guard (2...3).contains(args.count),
              args.count == 2 || ["--development", "--held-out", "--trace", "--tails", "--outages"].contains(args[2])
        else { throw CocoaError(.fileReadInvalidFileName) }
        let folder = URL(fileURLWithPath: args[1], isDirectory: true)
        if args.last == "--trace" {
            do {
                print(Trace.header)
                for room in 4...6 {
                    let data = try TUMVisualInertial(folder: folder, room: room)
                    let noisy = data.noisy(seed: 81_200 + UInt64(room))
                    for (input, poses) in [("optical", data.optical), ("noisy", noisy)] {
                        let trace = Trace("\(room),\(input)")
                        try evaluate(data, poses: poses, trial: .nominal, prefix: "", trace: trace)
                    }
                }
            } catch {
                FileHandle.standardError.write(Data((error.localizedDescription + "\n").utf8))
                exit(1)
            }
            return
        }
        if args.last == "--tails" { try reportTails(folder); return }
        if args.last == "--outages" { try FusionOutages.report(folder); return }
        let rooms = args.count == 2 ? 1...6 : args[2] == "--development" ? 1...3 : 4...6
        print("room,input,condition,pose_delay_us,gyro_delay_us,method,queries,visible,predicting,rejected,paired,"
            + "fallback,angle_rms_deg,angle_p95_deg,angle_peak_deg,point_rms_mm,point_p95_mm,point_peak_mm,"
            + "origin_rms_mm,symmetric_rms_mm,fallback_point_sse_mm2,clipped," + InnovationAudit.header)
        for room in rooms {
            let data = try TUMVisualInertial(folder: folder, room: room)
            let perturbed = data.noisy(seed: 81_200 + UInt64(room))
            for (input, poses) in [("optical", data.optical), ("noisy", perturbed)] {
                for trial in Trial.allCases { try evaluate(data, poses: poses, trial: trial, prefix: "room\(room),\(input)") }
            }
        }
    }
}
