import Foundation
import simd

/// An offline experiment with a rate sensor mounted on the tracked body.
/// A headset's IMU is not a substitute for that sensor. No ARKit code calls
/// this observer. All times are relative microseconds on one calibrated axis.
struct BodyRateHistory {
    struct Sample {
        let time: Int
        let radiansPerSecond: SIMD3<Double>
        var specificForce = SIMD3<Double>(0, 0, 9.81)
    }

    // At 200 Hz the longest experiment needs 150 readings for a 750 ms
    // gap. The original rate-only control still sees at most 64.
    private var store = Array(repeating: Sample(time: 0, radiansPerSecond: .zero), count: 160)
    private var next = 0
    private(set) var count = 0

    @discardableResult
    mutating func append(_ sample: Sample) -> Bool {
        guard simd_length(sample.radiansPerSecond) <= 12,
              count == 0 || sample.time > recent(0).time else { return false }
        store[next] = sample
        next = (next + 1) % store.count
        count = min(count + 1, store.count)
        return true
    }

    private func recent(_ offset: Int) -> Sample {
        store[(next + store.count - 1 - offset) % store.count]
    }

    /// Traverse only delivered, left-held samples. A backward walk lets
    /// short forecasts ignore older samples in the ring. Each interval
    /// ends at the previous step's start, including fractional packets.
    func intervals(from start: Int, to end: Int, bridge: Bool,
                   visit: (Sample, Double) -> Bool) -> Bool {
        guard end >= start, end - start <= (bridge ? 750_000 : 250_000) else { return false }
        if end == start { return true }
        var until = end
        var tail = true
        for i in 0..<(bridge ? count : min(count, 64)) {
            let sample = recent(i)
            guard sample.time <= end else { continue }
            // Allow one dropped 200 Hz packet and a short extrapolated
            // tail. An exact endpoint sample still reveals an internal gap.
            guard until - sample.time <= (tail ? 20_000 : 12_000) else { return false }
            tail = false
            let first = max(start, sample.time)
            if until > first, !visit(sample, Double(until - first) * 1e-6) { return false }
            if first == start { return true }
            until = first
        }
        return false
    }

    func delta(from start: Int, to end: Int, bias: SIMD3<Double> = .zero) -> simd_quatd? {
        var q = simd_quatd(ix: 0, iy: 0, iz: 0, r: 1)
        let complete = intervals(from: start, to: end, bridge: false) { sample, dt in
            let rate = sample.radiansPerSecond - bias
            let speed = simd_length(rate)
            if speed > 0 { q = simd_quatd(angle: speed * dt, axis: rate / speed) * q }
            return true
        }
        return complete ? q.normalized : nil
    }
}

/// Correct at optical time, and propagate separately to each display query.
/// The log residual, bias and angular velocity use the same local axes.
struct GyroAttitude {
    private struct Anchor {
        let time: Int
        let measured: simd_quatd
        let corrected: simd_quatd
    }

    private var anchor: Anchor?
    private(set) var bias = SIMD3<Double>.zero
    let learnBias: Bool

    init(learnBias: Bool) { self.learnBias = learnBias }

    mutating func correct(_ measured: simd_quatd, at time: Int, rates: BodyRateHistory,
                          reset: Bool = false) {
        if let old = anchor, time <= old.time { return }
        guard !reset, let old = anchor,
              let increment = rates.delta(from: old.time, to: time, bias: bias) else {
            anchor = Anchor(time: time, measured: measured, corrected: measured)
            if reset { bias = .zero }
            return
        }
        let prior = (old.corrected * increment).normalized
        let dt = Double(time - old.time) * 1e-6
        let gain = -expm1(-dt / 0.035)
        if learnBias {
            let error = (prior.inverse * measured).normalized
            let length = simd_length(error.imag)
            let angle = 2 * atan2(length, abs(error.real))
            // A consistent positive gyro error makes the pose innovation
            // negative. Reject large innovations for bias learning only.
            if length > 1e-12, angle < 0.1, dt <= 0.05 {
                let residual = error.imag * ((error.real < 0 ? -angle : angle) / length)
                bias -= residual * (gain / 0.8)
                let norm = simd_length(bias)
                if norm > 0.25 { bias *= 0.25 / norm }
            }
        }
        anchor = Anchor(time: time, measured: measured,
                        corrected: simd_slerp(prior, measured, gain).normalized)
    }

    func orientation(at time: Int, rates: BodyRateHistory, direct: Bool = false) -> simd_quatd? {
        guard let anchor,
              let delta = rates.delta(from: anchor.time, to: time, bias: direct ? .zero : bias)
        else { return nil }
        return ((direct ? anchor.measured : anchor.corrected) * delta).normalized
    }
}
