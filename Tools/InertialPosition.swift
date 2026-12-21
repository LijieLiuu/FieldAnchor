import Foundation
import simd

/// Motion due to acceleration only, expressed in world axes. Rotation is
/// the absolute orientation at the end of the interval. No future samples,
/// image observations or gravity estimates from the optical truth enter it.
struct InertialStep {
    let rotation: simd_quatd
    let velocity: SIMD3<Double>
    let displacement: SIMD3<Double>
}

extension BodyRateHistory {
    func integrate(from start: Int, to end: Int, attitude: simd_quatd, bridge: Bool) -> InertialStep? {
        var turn = simd_quatd(ix: 0, iy: 0, iz: 0, r: 1)
        var dv = SIMD3<Double>.zero, dp = SIMD3<Double>.zero
        var duration = 0.0
        let complete = intervals(from: start, to: end, bridge: bridge) { sample, dt in
            guard simd_length(sample.specificForce) <= 80 else { return false }
            let rate = sample.radiansPerSecond
            let w = simd_length(rate)
            let half = simd_quatd(angle: 0.5 * w * dt, axis: w > 0 ? rate / w : [1, 0, 0])
            let full = half * half
            let impulse = half.act(sample.specificForce) * dt

            // Prepend one interval to the later integrals. Its velocity
            // change persists over the entire suffix, not just half a step.
            dp = full.act(dp) + impulse * (duration + 0.5 * dt)
            dv = full.act(dv) + impulse
            turn = full * turn
            duration += dt
            return true
        }
        guard complete else { return nil }
        let gravity = SIMD3<Double>(0, 0, -9.81)
        return InertialStep(rotation: (attitude * turn).normalized,
                            velocity: attitude.act(dv) + gravity * duration,
                            displacement: attitude.act(dp) + gravity * (0.5 * duration * duration))
    }
}

/// Matched two-state filters distinguish the benefit of specific force
/// from changing the gains, validity mask or displacement limit. The
/// fixed-gain reference starts at a secant. The covariance model starts
/// with zero velocity and a 1 m/s prior standard deviation.
struct PositionObserver {
    enum Model { case reference, kalmanReset, kalmanCarry }
    let model: Model
    private(set) var constantAudit = InnovationAudit()
    private(set) var inertialAudit = InnovationAudit()

    init(model: Model = .reference) { self.model = model }

    private struct State {
        var position: SIMD3<Double>
        var velocity: SIMD3<Double> = .zero

        mutating func correct(_ measurement: SIMD3<Double>, dt: Double, step: InertialStep?,
                              initializing: Bool, gain: PositionCovariance.Correction?)
            -> (innovation: SIMD3<Double>, clipped: Bool) {
            let displacement = step?.displacement ?? .zero
            let dv = step?.velocity ?? .zero
            let prior = position + velocity * dt + displacement
            let residual = measurement - prior
            if let gain {
                position = prior + gain.position * residual
                velocity += dv + gain.velocity * residual
            } else if initializing {
                velocity = (measurement - position - displacement) / dt + dv
                position = measurement
            } else {
                // For constant dt and zero input the error transition has
                // a double pole at exp(-dt/tau). Keep gains time-based.
                let gain = -expm1(-dt / 0.035)
                position = prior + (gain * (2 - gain)) * residual
                velocity += dv + (gain * gain / dt) * residual
            }
            let speed = simd_length(velocity)
            if speed > 3 { velocity *= 3 / speed }
            return (residual, speed > 3)
        }
    }

    private struct Anchor {
        let time: Int
        let measured: SIMD3<Double>
        let attitude: simd_quatd
        var covariance = PositionCovariance()
        var moving: Bool = false
        var constant: State
        var inertial: State

        init(time: Int, measured: SIMD3<Double>, attitude: simd_quatd) {
            self.time = time
            self.measured = measured
            self.attitude = attitude
            self.constant = State(position: measured)
            self.inertial = self.constant
        }
    }

    struct Forecast {
        let rotation: simd_quatd
        let measured: SIMD3<Double>
        let constant: SIMD3<Double>
        let inertial: SIMD3<Double>
        let age: Double

        func point(usingForce: Bool, tight: Bool) -> (position: SIMD3<Double>, clipped: Bool) {
            let predicted = usingForce ? inertial : constant
            let offset = predicted - measured
            let distance = simd_length(offset)
            let bound = tight ? 0.045 : 0.012 + 3 * age
            if distance <= bound { return (predicted, false) }
            return (measured + offset * (bound / distance), true)
        }
    }

    private var anchor: Anchor?

    mutating func correct(_ measured: SIMD3<Double>, at time: Int, attitude: simd_quatd,
                          rates: BodyRateHistory, reset: Bool, returning: Bool = false, scoring: Bool = false) {
        if let old = anchor, time <= old.time { return }
        var updated = Anchor(time: time, measured: measured, attitude: attitude)
        // Only the carry arm may bridge optical loss. Acquisition (including
        // a different target) always resets. Any IMU hole also reinitializes.
        let carry = model == .kalmanCarry
        if !reset, (!returning || carry), let old = anchor,
           let step = rates.integrate(from: old.time, to: time, attitude: old.attitude, bridge: carry) {
            let dt = Double(time - old.time) * 1e-6
            updated.constant = old.constant
            updated.inertial = old.inertial
            updated.covariance = old.covariance
            let gain = model == .reference ? nil : updated.covariance.correct(after: dt)
            let c = updated.constant.correct(measured, dt: dt, step: nil, initializing: !old.moving, gain: gain)
            let i = updated.inertial.correct(measured, dt: dt, step: step, initializing: !old.moving, gain: gain)
            if scoring, let gain {
                constantAudit.add(c.innovation * gain.inverseSigma, gap: time - old.time,
                                  returning: returning, speedClipped: c.clipped)
                inertialAudit.add(i.innovation * gain.inverseSigma, gap: time - old.time,
                                  returning: returning, speedClipped: i.clipped)
            }
            updated.moving = true
        } else {
            constantAudit.restart()
            inertialAudit.restart()
        }
        anchor = updated
    }

    func forecast(at time: Int, rates: BodyRateHistory, bridge: Bool) -> Forecast? {
        guard let a = anchor, a.moving,
              let step = rates.integrate(from: a.time, to: time, attitude: a.attitude, bridge: bridge)
        else { return nil }
        let age = Double(time - a.time) * 1e-6
        return Forecast(rotation: step.rotation, measured: a.measured,
                        constant: a.constant.position + a.constant.velocity * age,
                        inertial: a.inertial.position + a.inertial.velocity * age + step.displacement,
                        age: age)
    }
}
