import Foundation
import simd

/// The Hz column gives the synthetic input cadence. Timings exclude sample generation.
@main @MainActor
struct TrackingBenchmark {
    let id = UUID(uuidString: "FB9B9F26-B1D9-462C-AC34-BBA15D8779A5")!
    let name: String
    let parameters: StabilizerParameters

    static func main() {
        #if BASELINE
        let implementation = "b50b556"
        #else
        let implementation = "candidate"
        #endif
        if CommandLine.arguments.contains("--ablation") {
            // Change only nominal velocity gain within each implementation.
            // The candidate can still adapt its effective gain to motion.
            for beta: Float in [0.045, 0.12] {
                var parameters = StabilizerParameters.defaults
                parameters.predictionBeta = beta
                TrackingBenchmark(name: "\(implementation)_beta\(beta)", parameters: parameters).run()
            }
        } else {
            TrackingBenchmark(name: implementation, parameters: .defaults).run()
        }
    }

    func pose(_ time: Double, _ offset: SIMD3<Float>, _ yaw: Float = 0) -> RawTrackedObservation {
        RawTrackedObservation(kind: .box, observationID: id, timestamp: time,
            rawWorldTransform: .worldUp(position: [0,1,-1] + offset, yaw: yaw),
            rawBoundingBoxCenter: [0,0.06,0], rawBoundingBoxExtent: [0.18,0.12,0.18],
            isCurrentlyDetected: true)
    }

    func step(_ filter: inout TrackingStabilizer, _ raw: RawTrackedObservation?,
              _ time: Double) -> StabilizedTrackedState {
        #if BASELINE
        return filter.advance(rawObservation: raw, now: time).state
        #else
        if let raw { filter.ingest(raw) } else { filter.miss(at: time) }
        return filter.sample(at: time)
        #endif
    }

    func row(_ scenario: String, _ hz: Int, _ value: Float, _ units: String = "mm") {
        print("\(name),\(scenario),\(hz),\(String(format: "%.5f", value)),\(units)")
    }

    func run() {
        var filter = TrackingStabilizer(parameters: parameters)
        var display = StabilizedTrackedState.notSeen(kind: .box)
        for i in 0...60 { display = step(&filter, pose(0, .zero), Double(i) / 30) }
        row("silent_provider_age", 30, Float(2 - (display.lastSeenTimestamp ?? 0)), "s")
        filter = TrackingStabilizer(parameters: parameters)
        for i in 0...120 {
            let t = Double(i) / 30
            let sample = i < 30 ? pose(t, .zero) : i < 66 ? nil : pose(t, .zero, 2 * .pi/3)
            display = step(&filter, sample, t)
        }
        row("turn_return_error", 30, abs(120 - radiansToDegrees(display.displayWorldTransform.yawRadians)), "degrees")

        for hz in [30, 60, 90] {
            filter = TrackingStabilizer(parameters: parameters)
            for i in 0...(hz * 2) {
                let t = Double(i) / Double(hz)
                display = step(&filter, pose(t, [Float(t) * 0.5, 0, 0]), t)
            }
            row("signed_position_error", hz, 1000 * (display.displayWorldTransform.translation.x - 1))

            for occluded in [false, true] {
                filter = TrackingStabilizer(parameters: parameters)
                var maxOvershoot: Float = 0
                for i in 0...(hz * 2) {
                    let t = Double(i) / Double(hz)
                    let x = Float(min(t, 1)) * 0.3
                    let sample = occluded && t > 1 && t <= 1.5 ? nil : pose(t, [x,0,0])
                    display = step(&filter, sample, t)
                    let offset = display.displayWorldTransform.translation.x - x
                    if t > 1 { maxOvershoot = max(maxOvershoot, offset) }
                    if t == 1.5 && occluded {
                        row("hidden_stop_error", hz, 1000 * abs(offset))
                        // Same missing inputs, alternative ground truth that kept moving.
                        row("hidden_continuation_error", hz, 1000 * abs(offset - 0.15))
                    }
                }
                if !occluded { row("visible_stop_overshoot", hz, 1000 * maxOvershoot) }
            }

            for motion in ["static", "orbit", "irregular", "reversal"] {
                filter = TrackingStabilizer(parameters: parameters)
                var squared: Double = 0
                var rawSquared: Double = 0
                var count = 0
                var errors = [Float]()
                for i in 0..<(11 * hz) {
                    var t = Double(i) / Double(hz)
                    if motion == "irregular" {
                        if i % 7 == 2 { continue }
                        t += 0.32 * sin(0.77 * Double(i)) / Double(hz)
                    }
                    let noise = SIMD3<Float>(
                        Float(sin(t * 14) * 0.004 + sin(t * 23) * 0.002),
                        Float(sin(t * 11) * 0.002),
                        Float(cos(t * 17) * 0.004 + sin(t * 29) * 0.0015))
                    var truth = SIMD3<Float>.zero
                    if motion == "reversal" {
                        truth.x = 0.4 * abs(Float(t.truncatingRemainder(dividingBy: 1) - 0.5))
                    } else if motion != "static" {
                        truth = [0.14 * sin(Float(t) * 3), 0.03 * cos(Float(t) * 5), 0.065 * cos(Float(t) * 3)]
                    }
                    let raw = pose(t, truth + noise)
                    let state = step(&filter, raw, t)
                    guard t >= 1 else { continue }
                    precondition(state.trackingState == .tracked, "Expected tracked coverage in \(motion)")
                    let measured = state.displayWorldTransform.translation
                    let target = truth + SIMD3<Float>(0,1,-1)
                    let error = simd_distance(measured, target)
                    errors.append(error)
                    squared += Double(error * error)
                    rawSquared += Double(simd_distance_squared(raw.rawWorldTransform.translation, target))
                    count += 1
                }
                row("\(motion)_input_rms", hz, 1000 * Float(sqrt(rawSquared/Double(count))))
                row("\(motion)_display_rms", hz, 1000 * Float(sqrt(squared/Double(count))))
                row("\(motion)_display_p95", hz, 1000 * errors.sorted()[Int(ceil(0.95 * Double(count))) - 1])
            }
        }

        // Separate delivery from presentation. The last delivered pose is the raw-hold baseline.
        for hz in [30, 60, 90] {
            for scenario in ["parked", "sweep", "walking", "abrupt"] {
                presentation(scenario: scenario, hz: hz)
            }
        }
        let inputs = (0..<10_000).map { i in
            let t = Double(i) / 60
            return pose(t, [0.2 * sin(Float(t) * 2),0,0], 0.3 * sin(Float(t) * 3))
        }
        var durations: [Float] = []
        var checksum: Float = 0
        for run in 0...12 {
            filter = TrackingStabilizer(parameters: parameters)
            let begin = DispatchTime.now().uptimeNanoseconds
            for input in inputs {
                let state = step(&filter, input, input.timestamp)
                checksum += state.displayWorldTransform.translation.x + state.displayWorldTransform.yawRadians
            }
            let elapsed = DispatchTime.now().uptimeNanoseconds - begin
            if run > 0 { durations.append(Float(elapsed) / Float(inputs.count)) }
        }
        durations.sort()
        row("update_median_batch", 60, (durations[5] + durations[6]) / 2, "ns_per_sample")
        precondition(checksum.isFinite && checksum != 0)
    }

    func presentation(scenario: String, hz: Int) {
        func path(_ t: Double) -> SIMD3<Float> {
            let t = Float(t)
            switch scenario {
            case "parked": return .zero
            case "walking":
                return [0.28 * sin(1.9 * t), 0.015 * sin(12.4 * t), 0.07 * cos(2.3 * t)]
            case "abrupt":
                return [0.36 * abs(t.truncatingRemainder(dividingBy: 1.25) - 0.625), 0, 0]
            default:
                return [0.12 * sin(2.2 * t), 0.035 * cos(1.5 * t), 0.04 * sin(3.1 * t)]
            }
        }
        var seed: UInt64 = 641
        func noise() -> Float {
            seed = seed &* 6364136223846793005 &+ 1442695040888963407
            return (Float(seed >> 40) / 16777216 - 0.5) * 0.006
        }
        var cursor = 0
        var latest: RawTrackedObservation?
        var filter = TrackingStabilizer(parameters: parameters)
        var errors: [Float] = []
        var rawErrors: [Float] = []
        var travel: Float = 0
        var last: SIMD3<Float>?
        for frame in 0...1080 {
            let time = Double(frame) / 90
            // 12–20 ms delivery latency. Every 19th sensor update is missing.
            while true {
                let t = Double(cursor) / Double(hz)
                let delivery = t + 0.016 + 0.004 * sin(Double(cursor))
                if delivery > time { break }
                cursor += 1
                if cursor % 19 == 0 { continue }
                let point = path(t) + SIMD3(noise(), noise(), noise())
                let measurement = pose(t, point)
                latest = measurement
                #if !BASELINE
                filter.ingest(measurement, receivedAt: delivery)
                #endif
            }
            guard let latest else { continue }
            #if BASELINE
            let state = step(&filter, latest, time)
            #else
            let state = filter.sample(at: time)
            #endif
            if time >= 1 {
                precondition(state.trackingState == .tracked, "Expected tracked coverage in \(scenario)")
                let target = SIMD3<Float>(0, 1, -1) + path(time)
                rawErrors.append(simd_distance(latest.rawWorldTransform.translation, target))
                errors.append(simd_distance(state.displayWorldTransform.translation, target))
                if let last { travel += simd_distance(state.displayWorldTransform.translation, last) }
                last = state.displayWorldTransform.translation
            }
        }
        func rms(_ a: [Float]) -> Float { sqrt(a.reduce(0) { $0 + $1 * $1 } / Float(a.count)) }
        row("\(scenario)_presentation_rms", hz, 1000 * rms(errors))
        row("\(scenario)_hold_rms", hz, 1000 * rms(rawErrors))
        row("\(scenario)_presentation_p95", hz, 1000 * errors.sorted()[Int(ceil(Double(errors.count) * 0.95)) - 1])
        if scenario == "parked" { row("parked_travel", hz, 1000 * travel) }
    }
}
