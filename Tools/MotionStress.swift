import Foundation
import simd

/// Synthetic paired trials. All estimators see the same arrival-ordered packets.
/// Truth is used only by the generator and scorer, never as filter input.
private typealias Vector = SIMD3<Float>

/// Independent nearly constant velocity Kalman reference with white acceleration.
/// Axes have the same process and measurement variances, so share one 2×2 covariance.
/// Särkkä, Example 7.1, https://users.aalto.fi/~ssarkka/course_s2014/sde_course_booklet.pdf#page=93
/// Covariance cross-check https://filterpy.readthedocs.io/en/latest/_modules/filterpy/common/discretization.html
private struct Kalman {
    private let gated: Bool

    init(gated: Bool) { self.gated = gated }
    private var time = -Double.infinity
    private var p = Vector.zero
    private var v = Vector.zero
    private var pp: Float = 0
    private var pv: Float = 0
    private var vv: Float = 0
    private let r: Float = 0.002 * 0.002  // Assumed measurement variance, m² per axis
    private let q: Float = 0.08           // White acceleration spectral density, m²/s³

    mutating func ingest(_ measured: Vector, at t: Double) {
        let dt = Float(t - time)
        guard dt > 0 else { return }
        if dt > 0.25 {
            p = measured
            v = .zero
            pp = r
            pv = 0
            vv = 0.25
            time = t
            return
        }
        let predicted = p + v * dt
        let innovation = measured - predicted
        let a = pp + 2 * dt * pv + dt * dt * (vv + q * dt / 3)
        let b = pv + dt * (vv + q * dt / 2)
        let c = vv + q * dt
        // Reject isolated jumps outside a velocity-dependent maneuver allowance.
        if gated && simd_length(innovation) > 0.05 + min(2.5, 3 * simd_length(v)) * dt { return }
        let kp = a / (a + r)
        let kv = b / (a + r)
        p = predicted + kp * innovation
        v += kv * innovation
        pp = kp * r
        pv = kv * r
        vv = c - kv * b
        time = t
    }

    func sample(at t: Double) -> Vector {
        let lead = v * Float(min(t - time, 0.08))
        return p + lead * min(1, 0.045 / max(simd_length(lead), 1e-6))
    }
}

private enum Motion: String {
    case still, noisyStill, slow, sweep, stopGo, reversal, occlusion, impulses
    case reach, fastPickup, tiltStill, tiltNoisy, tiltCarry, tiltTurn, tiltSpike
    case slide300, slide500, interruptedSlide, pairedClutter, pairedRamp
    case lateralSpike, corner, pauseReturn, pauseEcho

    static let standard: [Self] = [
        .still, .noisyStill, .slow, .sweep, .stopGo, .reversal, .occlusion, .impulses,
        .reach, .fastPickup, .tiltStill, .tiltNoisy, .tiltCarry, .tiltTurn, .tiltSpike,
        .lateralSpike, .corner
    ]
    static let sparse: [Self] = [
        .still, .slide300, .slide500, .interruptedSlide, .stopGo, .reversal, .impulses, .pairedClutter, .pairedRamp,
        .pauseReturn, .pauseEcho
    ]

    var sixDOF: Bool {
        switch self {
        case .tiltStill, .tiltNoisy, .tiltCarry, .tiltTurn, .tiltSpike: true
        default: false
        }
    }

    // Minimum-jerk timing inspired by Flash & Hogan, https://pubmed.ncbi.nlm.nih.gov/4020415/
    // The height arc, tremor and durations are synthetic stress inputs.
    func progress(_ t: Float) -> Float {
        let phase = t.truncatingRemainder(dividingBy: 2.4)
        let duration: Float = self == .fastPickup ? 0.32 : 0.74
        let u = min(1, min(phase, 2.4 - phase) / duration)
        return u * u * u * (10 + u * (-15 + u * 6))
    }

    func truth(_ seconds: Double) -> Vector {
        let t = Float(seconds)
        switch self {
        // The slide names encode speed in millimeters per second.
        case .slide300, .interruptedSlide: return [Float(0.3 * seconds), 0, 0]
        case .slide500, .lateralSpike: return [Float(0.5 * seconds), 0, 0]
        case .corner:
            // Contrast false lateral excursions with real right-angle turns.
            // Traverse each 30 cm side of a square in 0.6 seconds.
            let phase = t.truncatingRemainder(dividingBy: 2.4) / 0.6
            let x = min(1, max(0, 1.5 - abs(phase - 1.5)))
            let y = min(1, max(0, 1.5 - abs(phase - 2.5)))
            return [x * 0.3, y * 0.3, 0]
        case .pairedClutter, .pairedRamp: return .zero
        case .still, .noisyStill, .impulses, .tiltStill, .tiltNoisy, .tiltSpike, .tiltTurn: return .zero
        case .reach, .fastPickup, .tiltCarry:
            let u = progress(t)
            let wobble = Vector(sin(t * 58), sin(t * 61), sin(t * 55)) * 0.001
            return Vector(0.23 * u, 0.09 * sin(.pi * u), -0.15 * u) + wobble
        case .slow: return [0.032 * sin(1.3 * t), 0, 0.04 * cos(t)]
        case .stopGo:
            // Slide at 450 mm/s, stop, slide back, stop again.
            let phase = t.truncatingRemainder(dividingBy: 2)
            let travel = min(0.6, max(0, 0.8 - abs(phase - 0.8)))
            return [0.45 * travel, 0, 0]
        case .pauseReturn, .pauseEcho:
            // Keep heading fixed. Slide 36 cm, pause for 0.4 s (or 0.8 s
            // with a stale report during the pause), then slide back.
            let half: Float = self == .pauseEcho ? 1.6 : 1.2
            let phase = t.truncatingRemainder(dividingBy: 2 * half)
            let travel = min(0.8, max(0, half - abs(phase - half)))
            return [0.45 * travel, 0, 0]
        case .reversal:
            let phase = t.truncatingRemainder(dividingBy: 1)
            return [0.55 * abs(phase - 0.5), 0, 0]
        case .sweep, .occlusion:
            let theta = t * 2 + 0.65 * sin(t * 2.3)
            return [0.18 * sin(theta), 0.034 * cos(t * 2.5), 0.09 * cos(theta)]
        }
    }

    func orientation(_ t: Double) -> simd_quatf {
        let x = Float(t)
        let angles: Vector
        switch self {
        case .still, .noisyStill, .impulses, .slide300, .slide500, .interruptedSlide,
             .pairedClutter, .pairedRamp, .lateralSpike, .corner, .pauseReturn, .pauseEcho: angles = .zero
        case .slow: angles = [0, Float(0.19 * sin(t * 1.2)), 0]
        case .stopGo: angles = [0, truth(t).x * 3, 0]
        case .reversal: angles = [0, truth(t).x * 4.5, 0]
        case .sweep, .occlusion: angles = [0, Float(0.75 * sin(t * 2.2)), 0]
        case .reach, .fastPickup: angles = [0, 1.15 * progress(x) + 0.008 * sin(x * 61), 0]
        case .tiltStill, .tiltNoisy, .tiltSpike: angles = [0.31, 2.49, 0.03]
        case .tiltCarry: angles = [1, 1.15, 0.3] * progress(x)
        case .tiltTurn: angles = [0.8 * sin(2 * x), 0.7 * cos(1.8 * x), 0.35 * sin(3 * x)]
        }
        return simd_quatf(angle: angles.z, axis: [0, 0, 1]) * simd_quatf(angle: angles.y, axis: [0, 1, 0])
            * simd_quatf(angle: angles.x, axis: [1, 0, 0])
    }

    struct Packet {
        let received: Double
        let observation: RawTrackedObservation
    }

    // One-axis sparse trials isolate motion across the 50 mm gate at slow
    // sensor rates. Identical random draws for every trajectory within a seed.
    private func clutter(at index: Int) -> Float {
        let slot = index % 16
        switch self {
        case .impulses: return slot == 7 ? 0.075 : 0
        case .pairedClutter: return slot == 7 || slot == 8 ? 0.12 : 0
        case .pairedRamp: return slot == 7 ? 0.07 : slot == 8 ? 0.14 : 0
        default: return 0
        }
    }

    func stream(hz: Int, seed: UInt64, duration: Int, sparse: Bool, geometry: SpatialTake? = nil) -> [Packet] {
        let id = UUID(uuidString: "CB8BD206-F631-4227-857D-7EC15D2578A6")!
        let sigma: Float = self == .noisyStill ? 0.005 : 0.002
        var noise = BenchmarkNoise(seed: seed)
        var events: [Packet] = []
        func observation(at t: Double, position: Vector, rotation: simd_quatf, missing: Bool) -> RawTrackedObservation {
            RawTrackedObservation(kind: sixDOF ? .phone : .box, observationID: id, timestamp: t,
                rawWorldTransform: simd_float4x4(rotation).replacingTranslation(position),
                rawBoundingBoxCenter: geometry?.center ?? [0, 0.06, 0],
                rawBoundingBoxExtent: geometry?.extent ?? [0.18, 0.12, 0.18],
                isCurrentlyDetected: !missing)
        }
        var t = 0.0
        if sparse {
            // 2 mm X noise, ±15% cadence jitter, 4% drops and 8–38 ms latency.
            // .interruptedSlide adds explicit absence for 400 ms every 3 s.
            var index = 0
            var echoTime = 1.2
            while t < Double(duration) {
                let delay = 0.008 + 0.03 * noise.uniform()
                var offset = sigma * noise.normal() + clutter(at: index)
                if self == .pauseEcho && t >= echoTime {
                    offset += truth(t).x > 0.18 ? -0.09 : 0.09
                    echoTime += 1.6
                }
                let missing = self == .interruptedSlide && t.truncatingRemainder(dividingBy: 3) < 0.4
                if noise.uniform() > 0.04 {
                    let event = observation(at: t, position: truth(t) + [offset, 0, 0],
                                            rotation: orientation(t), missing: missing)
                    events.append(Packet(received: t + delay, observation: event))
                }
                t += (0.85 + 0.3 * noise.uniform()) / Double(hz)
                index += 1
            }
            return events.sorted { $0.received < $1.received }
        }

        var previous = -Double.infinity
        var drift = Vector.zero
        var wobble = Vector.zero
        var nextSpike = 1.25
        while t <= Double(duration) {
            defer { t += (0.7 + 0.6 * noise.uniform()) / Double(hz) }
            // Irregular cadence, 5% drops, 8–38 ms latency, 2% delayed duplicates.
            if noise.uniform() < 0.05 { continue }
            let delay = 0.008 + 0.03 * noise.uniform()
            let missing = self == .occlusion && t.truncatingRemainder(dividingBy: 2) < 0.4
            let spike = (self == .impulses || self == .tiltSpike || self == .lateralSpike) && t >= nextSpike
            if spike { nextSpike += 0.8 }

            // Hand trials have larger noise along Z and 60 ms autocorrelation.
            let a = Float(exp(-(t - previous) / 0.06))
            let b = sqrt(1 - a * a)
            previous = t
            let jitter = Vector(noise.normal(), noise.normal(), noise.normal())
            drift = sixDOF || self == .reach || self == .fastPickup
                ? drift * a + jitter * Vector(0.0013, 0.0013, 0.0035) * b : jitter * sigma
            var position = truth(t) + drift
            if spike && self == .impulses { position.x += 0.08 }
            if spike && self == .lateralSpike { position.y += 0.08 }
            let perturbation: simd_quatf
            if sixDOF {
                let std: Float = self == .tiltNoisy ? 0.026 : 0.009
                let vector = Vector(noise.normal(), noise.normal(), noise.normal())
                wobble = wobble * a + vector * (b * std)
                let angle = simd_length(wobble)
                let axis = angle > 0 ? wobble / angle : Vector(1, 0, 0)
                perturbation = simd_quatf(angle: angle + (spike ? 2 : 0), axis: axis)
            } else {
                perturbation = simd_quatf(angle: noise.normal() * 0.01 + (spike && self == .impulses ? Float.pi : 0), axis: [0, 1, 0])
            }
            let rotation = orientation(t) * perturbation
            let event = observation(at: t, position: position, rotation: rotation, missing: missing)
            events.append(Packet(received: t + delay, observation: event))
            if noise.uniform() < 0.02 {
                events.append(Packet(received: t + delay + 0.18, observation: event))
            }
        }
        return events.sorted { $0.received < $1.received }
    }
}

private struct Score {
    var errors: [Double] = []
    var angleSquared = 0.0

    mutating func add(_ offset: Vector, angle: Float = 0) {
        let error = Double(simd_length(offset)) * 1000
        precondition(error.isFinite && angle.isFinite)
        errors.append(error)
        angleSquared += pow(Double(radiansToDegrees(angle)), 2)
    }

    var summary: String {
        let ordered = errors.sorted()
        let n = Double(ordered.count)
        let rms = sqrt(ordered.reduce(0) { $0 + $1 * $1 } / n)
        let p95 = ordered[Int(ceil(n * 0.95)) - 1]
        return String(format: "%.3f,%.3f,%.3f", rms, p95, ordered.last!)
    }
}

@main
private enum MotionStress {
    static let presets = StabilizerPreset.allCases
    // Leave the original columns and bytes alone for existing experiments.
    static let model: TurnModel? = {
        let options = CommandLine.arguments.dropFirst()
        if options.contains("--turns") { return .sustained }
        if options.contains("--adaptive") { return .adaptive }
        return nil
    }()
    static let extraHeader = model == nil ? "" : ",turn_model"
    static let extraField = model.map { "," + $0.rawValue } ?? ""

    static func estimator(_ preset: StabilizerPreset) -> TrackingStabilizer {
        var parameters = preset.parameters
        parameters.turnModel = model
        return TrackingStabilizer(parameters: parameters)
    }

    /// The first observation after an explicit miss is identical in both
    /// trials. Only the next report distinguishes a real turn from a glitch.
    /// Sweep rotation axes over a Fibonacci sphere to include near-axial
    /// turns that move a pin very little despite a large angle.
    static func returns() throws {
        let shape = try TrackingScenario.phoneLift.makeTake(hz: 1)
        let count = 256
        let id = UUID()
        func sample(_ t: Double, _ pose: simd_float4x4) -> RawTrackedObservation {
            .init(kind: shape.kind, observationID: id, timestamp: t, rawWorldTransform: pose,
                  rawBoundingBoxCenter: shape.center, rawBoundingBoxExtent: shape.extent, isCurrentlyDetected: true)
        }
        var initial = TrackingStabilizer()
        initial.ingest(sample(0, matrix_identity_float4x4))
        initial.miss(at: 0.05)
        print("gap_us,hz,rotation_deg,truth,axes,deferred,second_untracked,"
            + "first_rms_mm,first_p95_mm,first_peak_mm,second_rms_mm,second_p95_mm,second_peak_mm,"
            + "third_rms_mm,third_p95_mm,third_peak_mm")
        for us in [250_000, 250_001, 275_000, 300_000, 350_000, 400_000, 750_000, 750_001] {
            for hz in [5, 30, 90] {
                for angle in [90, 120, 150, 180] {
                    for real in [false, true] {
                        var scores = [Score(), Score(), Score()]
                        var deferred = 0, waiting = 0
                        for i in 0..<count {
                            let y = 1 - (Float(i) + 0.5) * 2 / Float(count)
                            let r = sqrt(1 - y * y)
                            let t = Float(i) * .pi * (3 - sqrt(Float(5)))
                            let axis = Vector(r * cos(t), y, r * sin(t))
                            let turn = simd_float4x4(simd_quatf(angle: Float(angle) * .pi / 180, axis: axis))
                            let truth = real ? turn : matrix_identity_float4x4
                            var filter = initial
                            for j in scores.indices {
                                let time = Double(us) * 1e-6 + Double(j) / Double(hz)
                                let result = filter.ingest(sample(time, j == 0 ? turn : truth))
                                if j == 0 && result == .outlier { deferred += 1 }
                                let state = filter.sample(at: time)
                                if j == 1 && state.trackingState != .tracked { waiting += 1 }
                                let estimate = state.displayWorldTransform.transformPoint(shape.center)
                                scores[j].add(estimate - truth.transformPoint(shape.center))
                            }
                        }
                        let label = real ? "genuine" : "spike"
                        let stats = scores.map(\.summary).joined(separator: ",")
                        print("\(us),\(hz),\(angle),\(label),\(count),\(deferred),\(waiting),\(stats)")
                    }
                }
            }
        }
    }

    static func main() throws {
        let args = CommandLine.arguments.dropFirst()
        if args.elementsEqual(["--returns"]) { try returns(); return }
        let sparse = args.contains("--sparse")
        let attachment = args.contains("--attachment")
        let gaps = args.contains("--rotation-gaps")
        let flags = ["--attachment", "--sparse", "--turns", "--adaptive", "--rotation-gaps"]
        let values = args.filter { !flags.contains($0) }
        let trials: UInt64 = sparse || gaps ? 30 : 12
        guard Set(args).count == args.count, values.count <= 1,
              !args.contains("--turns") || !args.contains("--adaptive"),
              !gaps || (!sparse && !attachment && model == nil),
              let seed = UInt64(values.first ?? "1"), seed <= UInt64.max - trials else {
            let usage = """
            Usage: bash Tools/motion-stress.sh [first-seed] [--sparse] [--attachment] [--turns | --adaptive]
                   bash Tools/motion-stress.sh [first-seed] --rotation-gaps
                   bash Tools/motion-stress.sh --returns

            """
            FileHandle.standardError.write(Data(usage.utf8))
            exit(2)
        }
        let seeds = seed..<(seed + trials)
        if gaps {
            print("motion,hz,gap,model,first_seed,trials,total,paired,visible,temporary,outliers,"
                + "angle_rms_deg,angle_p95_deg,angle_peak_deg,center_rms_mm,center_p95_mm,center_peak_mm")
            let center = try TrackingScenario.phoneLift.makeTake(hz: 1).center
            for motion in Motion.standard where motion.sixDOF {
                for hz in [5, 8, 15, 30, 60, 90] {
                    for gap in [false, true] {
                        recovery(motion, hz: hz, seeds: seeds, center: center, gap: gap)
                    }
                }
            }
            return
        }
        if attachment {
            let names = presets.map(\.rawValue)
            let coverage = names.map { "\($0)_visible" }
            let errors = (["held"] + names).map { "\($0)_rms_mm,\($0)_p95_mm,\($0)_peak_mm" }
            print("motion,hz,first_seed,trials,target,center_y_mm,total,paired,union," +
                  (coverage + errors).joined(separator: ",") + extraHeader)
        } else {
            print("motion,hz,scored,held_rms_mm,held_p95_mm,held_peak_mm,kalman_rms_mm,kalman_p95_mm,kalman_peak_mm,display_rms_mm,display_p95_mm,display_peak_mm,held_angle_rms_deg,display_angle_rms_deg,temporary,lost,stale,first_seed,ungated_rms_mm,ungated_p95_mm,ungated_peak_mm" + extraHeader)
        }
        for motion in sparse ? Motion.sparse : Motion.standard {
            for hz in sparse ? [5, 8, 15] : [15, 30, 60, 90] {
                if attachment { try centers(motion, hz: hz, seeds: seeds, sparse: sparse) }
                else { run(motion, hz: hz, seeds: seeds, sparse: sparse) }
            }
        }
    }

    /// Vary only explicit visibility. Keep the 3D noise, dropped packets,
    /// source times and delayed duplicates identical across the two runs.
    /// Outliers include warm-up. Coverage counts display times after warm-up.
    static func recovery(_ motion: Motion, hz: Int, seeds: Range<UInt64>, center: Vector, gap: Bool) {
        let duration = 12
        let models: [TurnModel?] = [nil, .sustained, .adaptive]
        let labels = ["hold", "balanced", "balancedTurns", "balancedAdaptive"]
        var angles = labels.map { _ in Score() }
        var points = angles
        var visible = labels.map { _ in 0 }
        var temporary = visible
        var outliers = visible
        for seed in seeds {
            let stream = motion.stream(hz: hz, seed: seed, duration: duration, sparse: false)
            var filters = models.map { model in
                var settings = StabilizerParameters.defaults
                settings.turnModel = model
                return TrackingStabilizer(parameters: settings)
            }
            var held: RawTrackedObservation?
            var cursor = 0
            var poses: [simd_float4x4] = []
            for i in 0..<(90 * duration) {
                let t = Double(i) / 90
                while cursor < stream.count, stream[cursor].received <= t {
                    let packet = stream[cursor]
                    cursor += 1
                    let event = packet.observation
                    let hidden = gap && event.timestamp.truncatingRemainder(dividingBy: 2) >= 1.6
                    if !hidden && event.timestamp > (held?.timestamp ?? -.infinity) { held = event }
                    for j in filters.indices {
                        let decision = hidden ? filters[j].miss(at: event.timestamp)
                            : filters[j].ingest(event, receivedAt: packet.received)
                        if decision == .outlier { outliers[j + 1] += 1 }
                    }
                }
                guard i >= 90 else { continue }
                poses.removeAll(keepingCapacity: true)
                if let held {
                    visible[0] += 1
                    poses.append(held.rawWorldTransform)
                }
                for j in filters.indices {
                    let state = filters[j].sample(at: t)
                    if state.trackingState == .temporarilyLost { temporary[j + 1] += 1 }
                    guard state.trackingState == .tracked || state.trackingState == .temporarilyLost else { continue }
                    visible[j + 1] += 1
                    poses.append(state.displayWorldTransform)
                }
                guard poses.count == labels.count else { continue }
                let q = motion.orientation(t)
                let reference = motion.truth(t) + q.act(center)
                for k in labels.indices {
                    let error = angularDistance(simd_quatf(poses[k]).normalized, q)
                    angles[k].errors.append(Double(error) * 180 / .pi)
                    points[k].add(poses[k].transformPoint(center) - reference)
                }
            }
        }
        let total = seeds.count * (duration - 1) * 90
        let paired = angles[0].errors.count
        precondition(paired > 0 && visible.allSatisfy { (paired...total).contains($0) })
        for k in labels.indices {
            print("\(motion.rawValue),\(hz),\(gap),\(labels[k]),\(seeds.lowerBound),\(seeds.count),"
                + "\(total),\(paired),\(visible[k]),\(temporary[k]),\(outliers[k]),"
                + angles[k].summary + "," + points[k].summary)
        }
    }

    /// Use the studio's actual geometry. Box yaw leaves its +Y center fixed,
    /// while a phone's pitch and roll move its field even at a fixed origin.
    static func centers(_ motion: Motion, hz: Int, seeds: Range<UInt64>, sparse: Bool) throws {
        let shape = try (motion.sixDOF ? TrackingScenario.phoneLift : .steadyOrbit).makeTake(hz: 1)
        let duration = sparse ? 12 : 9
        var held = Score()
        var scores = presets.map { _ in Score() }
        var visible = Array(repeating: 0, count: presets.count)
        var union = 0
        for seed in seeds {
            let events = motion.stream(hz: hz, seed: seed, duration: duration, sparse: sparse, geometry: shape)
            var filters = presets.map(estimator)
            var centers = Array(repeating: Vector.zero, count: filters.count)
            var cursor = 0
            var latestTime = -Double.infinity
            var latest: Vector?
            for i in 0..<(90 * duration) {
                let t = Double(i) / 90
                while cursor < events.count && events[cursor].received <= t {
                    let packet = events[cursor]
                    let observation = packet.observation
                    cursor += 1
                    for j in filters.indices { filters[j].ingest(observation, receivedAt: packet.received) }
                    guard observation.timestamp > latestTime else { continue }
                    latestTime = observation.timestamp
                    if observation.isCurrentlyDetected {
                        latest = observation.rawWorldTransform.transformPoint(shape.center)
                    }
                }
                guard i >= 90 else { continue }
                // Count visibility independently, including temporary loss.
                // Hold never expires and must not inflate the union.
                var shown = 0
                for j in filters.indices {
                    let state = filters[j].sample(at: t)
                    guard state.trackingState == .tracked || state.trackingState == .temporarilyLost else { continue }
                    visible[j] += 1
                    shown += 1
                    centers[j] = state.displayWorldTransform.transformPoint(shape.center)
                }
                if shown > 0 { union += 1 }
                guard shown == filters.count, let latest else { continue }
                let truth = motion.truth(t) + motion.orientation(t).act(shape.center)
                held.add(latest - truth)
                for j in filters.indices { scores[j].add(centers[j] - truth) }
            }
        }
        let total = seeds.count * (duration - 1) * 90
        let paired = held.errors.count
        precondition(paired > 0 && union <= total && visible.allSatisfy { (paired...union).contains($0) })
        let coverage = visible.map(String.init).joined(separator: ",")
        let errors = ([held] + scores).map(\.summary).joined(separator: ",")
        print("\(motion.rawValue),\(hz),\(seeds.lowerBound),\(seeds.count),\(shape.kind.rawValue),"
            + "\(Int((shape.center.y * 1000).rounded())),\(total),\(paired),\(union),\(coverage),\(errors)" + extraField)
    }

    static func run(_ motion: Motion, hz: Int, seeds: Range<UInt64>, sparse: Bool) {
        let duration = sparse ? 12 : 9
        var held = Score()
        var kalman = Score()
        var ungated = Score()
        var display = Score()
        var stale = 0 // All rejected duplicate/out-of-order packets, including warm-up.
        var temporary = 0
        var lost = 0
        for seed in seeds {
            let events = motion.stream(hz: hz, seed: seed, duration: duration, sparse: sparse)
            var filter = estimator(.balanced)
            // The same covariance model with and without its jump gate.
            // The gate can suppress legitimate motion at sparse input rates.
            var reference = Kalman(gated: true)
            var plain = Kalman(gated: false)
            var cursor = 0
            var latestTime = -Double.infinity
            var latest = Vector.zero
            var latestRotation = simd_quatf()
            // Sample at 90 Hz, discarding one second of warm-up.
            for i in 0..<(90 * duration) {
                let t = Double(i) / 90
                while cursor < events.count && events[cursor].received <= t {
                    let packet = events[cursor]
                    let observation = packet.observation
                    cursor += 1
                    let decision = filter.ingest(observation, receivedAt: packet.received)
                    guard observation.timestamp > latestTime else {
                        precondition(decision == .ignored, "Accepted a stale sensor event")
                        stale += 1
                        continue
                    }
                    latestTime = observation.timestamp
                    if observation.isCurrentlyDetected {
                        latest = observation.rawWorldTransform.translation
                        latestRotation = simd_quatf(observation.rawWorldTransform)
                        reference.ingest(latest, at: observation.timestamp)
                        plain.ingest(latest, at: observation.timestamp)
                    }
                }
                guard i >= 90 else { continue }
                let state = filter.sample(at: t)
                if state.trackingState == .temporarilyLost { temporary += 1 }
                if state.trackingState == .lost || state.trackingState == .notSeen {
                    lost += 1
                    continue
                }
                // Score every method at the same display times, including coasting frames.
                let target = motion.truth(t)
                let rotation = motion.orientation(t)
                held.add(latest - target, angle: angularDistance(rotation, latestRotation))
                kalman.add(reference.sample(at: t) - target)
                ungated.add(plain.sample(at: t) - target)
                display.add(state.displayWorldTransform.translation - target,
                            angle: angularDistance(rotation, simd_quatf(state.displayWorldTransform)))
            }
        }
        let count = display.errors.count
        precondition(count > 0 && count + lost == seeds.count * (duration - 1) * 90)
        let heldAngle = String(format: "%.3f", sqrt(held.angleSquared / Double(count)))
        let angle = String(format: "%.3f", sqrt(display.angleSquared / Double(count)))
        print("\(motion.rawValue),\(hz),\(count),\(held.summary),\(kalman.summary),\(display.summary),"
            + "\(heldAngle),\(angle),\(temporary),\(lost),\(stale),\(seeds.lowerBound),\(ungated.summary)" + extraField)
    }
}
