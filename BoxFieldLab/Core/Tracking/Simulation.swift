import Foundation
import simd

extension TrackingScenario {
    var pairedScenario: Self? {
        switch self {
        case .hiddenStop: .hiddenMotion
        case .hiddenMotion: .hiddenStop
        default: nil
        }
    }

    var duration: Double {
        switch self {
        case .hiddenStop, .hiddenMotion: 8
        case .phoneLift: 7.5
        case .microJitter: 11
        case .yawFlipStress: 5.5
        case .temporaryLoss, .delayedSlide: 6
        case .hardLoss: 7
        case .reacquireOffset: 7.5
        case .steadyOrbit: 12
        }
    }

    var cues: [(time: Double, title: String)] {
        switch self {
        case .hiddenStop, .hiddenMotion:
            [(1.6, "Moving"), (2.5, "Blind interval"), (4.5, "Lost"), (4.7, "120° return")]
        case .phoneLift: [(1.6, "Pickup"), (2.9, "Tilt"), (3.5, "Bad pose"), (5.2, "Gap")]
        case .delayedSlide: [(1.5, "40 ms out"), (2.6, "Stopped"), (4.5, "80 ms back"), (5.5, "Settled")]
        case .microJitter: [(1, "Settled"), (5.5, "Noise")]
        case .yawFlipStress: [(2, "Turning"), (2.6, "Flip"), (3, "Recovery")]
        case .temporaryLoss: [(3.7, "Visible"), (4.15, "Gap"), (4.3, "Return")]
        case .hardLoss: [(3.2, "Gap"), (4.1, "Lost"), (4.4, "Return")]
        case .reacquireOffset: [(3.3, "Gap"), (4.05, "Offset"), (4.5, "Recovery")]
        case .steadyOrbit: [(0, "Start"), (3, "Peak"), (7, "Turn")]
        }
    }

    func makeTake(hz: Int = 30, parameters: StabilizerParameters = .defaults) throws -> SpatialTake {
        guard (1...120).contains(hz) else { throw SpatialTake.Problem.duration }
        let count = Int(ceil(duration * Double(hz)))
        let frames = (0...count).map { i -> SpatialTake.Frame in
            let t = Double(i) / Double(hz)
            // A partial final interval closes the take without inventing a
            // measurement or extending the scenario to the next sensor tick.
            if t > duration {
                return .init(timeUs: Int((duration * 1_000_000).rounded()), event: .end,
                             observation: nil, reference: signal(at: duration).truth)
            }
            if self == .delayedSlide {
                // Space deliveries uniformly. Change the source offset while
                // the object is stationary, keeping both clocks monotonic.
                let delivered = Int((t * 1_000_000).rounded())
                let delay = 40_000 + Int((40_000 * ease(t - 2.5)).rounded())
                let measured = delivered - delay
                return .init(timeUs: delivered, event: .pose,
                             observation: signal(at: Double(measured) / 1_000_000).measured,
                             reference: signal(at: Double(delivered) / 1_000_000).truth, sensorTimeUs: measured)
            }
            let sample = signal(at: t)
            return SpatialTake.Frame(timeUs: Int((t * 1_000_000).rounded()),
                event: sample.visible ? .pose : .unavailable,
                observation: sample.visible ? sample.measured : nil, reference: sample.truth)
        }
        if self == .phoneLift {
            return try SpatialTake(source: .synthetic, kind: .phone, center: [0, 0.081, 0],
                extent: [0.080, 0.162, 0.012], parameters: parameters, frames: frames)
        }
        return try SpatialTake(source: .synthetic, kind: .box, center: [0, 0.06, 0],
            extent: [0.18, 0.12, 0.18], parameters: parameters, frames: frames,
            timing: self == .delayedSlide ? .simulated : nil)
    }

    private struct Signal {
        var position = SIMD3<Float>.zero
        var yaw: Float = 0
        var pitch: Float = 0
        var roll: Float = 0
        var noise = SIMD3<Float>.zero
        var yawNoise: Float = 0
        var visible = true
        var truth: SpatialTake.Pose { pose(position, yaw) }
        var measured: SpatialTake.Pose { pose(position + noise, yaw + yawNoise) }

        private func pose(_ p: SIMD3<Float>, _ angle: Float) -> SpatialTake.Pose {
            let q = simd_quatf(angle: angle, axis: [0, 1, 0]) *
                simd_quatf(angle: pitch, axis: [1, 0, 0]) *
                simd_quatf(angle: roll, axis: [0, 0, 1])
            return .init(position: p, rotation: q.vector)
        }
    }

    private func signal(at t: Double) -> Signal {
        var signal = Signal()
        switch self {
        case .hiddenStop, .hiddenMotion:
            // Both scenarios have identical observations through 2.5 s.
            // Motion behind the occluder is only known to the synthetic reference.
            let end = self == .hiddenStop ? 2.0 : 2.5
            let travel = Float(min(end - 1, max(0, t - 1))) * 0.3
            let turn = ease((t - 3.5) / 1.2)
            let reset = ease((t - 5.5) / 2.3)
            signal.position = [-0.15 + travel * (1 - reset), 0, -0.06 * turn * (1 - reset)]
            signal.yaw = 2 * .pi / 3 * turn * (1 - reset)
            signal.visible = !(t > 2 && t <= 2.5) && !(t >= 3.5 && t < 4.7)
        case .delayedSlide:
            // Trapezoidal velocity. A 200 ms acceleration ramp is followed
            // by one second at constant speed on each 360 mm traverse.
            func travel(_ seconds: Double) -> Double {
                let t = min(1.4, max(0, seconds))
                if t < 0.2 { return 0.75 * t * t }
                if t > 1.2 { return 0.36 - 0.75 * (1.4 - t) * (1.4 - t) }
                return 0.3 * (t - 0.1)
            }
            signal.position.x = Float(-0.18 + travel(t - 0.7) - travel(t - 3.7))
        case .phoneLift:
            // Lift the phone from a desk and tilt it toward the viewer. Use
            // smooth, zero-velocity endpoints so the loop doesn't jump.
            let lift = ease((t - 0.7) / 1.65) - ease((t - 5.4) / 1.6)
            let turn = ease((t - 1.8) / 1.4) - ease((t - 4.2) / 1.5)
            signal.position = [-0.08 + 0.14 * lift, 0.15 * lift, 0.08 * turn]
            signal.pitch = -0.5 * .pi + 1.18 * lift
            signal.yaw = -0.64 * turn
            signal.roll = 0.46 * turn
            // The 30 Hz reference has exactly one false attitude at 3.50 s.
            signal.yawNoise = abs(t - 3.5) < 0.000_001 ? 2.2 : Float(0.007 * sin(t * 14))
            signal.visible = t < 5 || t > 5.3
        case .steadyOrbit:
            signal.position = [Float(sin(t * 0.45) * 0.07), Float(sin(t * 0.2) * 0.01), Float(cos(t * 0.3) * 0.04)]
            signal.yaw = Float(sin(t * 0.35) * 0.32)
        case .microJitter:
            signal.noise = [Float(sin(t * 14) * 0.004 + sin(t * 23) * 0.002),
                            Float(sin(t * 11) * 0.002),
                            Float(cos(t * 17) * 0.004 + sin(t * 29) * 0.0015)]
            signal.yawNoise = Float(sin(t * 12) * 0.03 + cos(t * 21) * 0.02)
        case .yawFlipStress:
            signal.position = [Float(sin(t * 0.55) * 0.04), 0, Float(cos(t * 0.4) * 0.03)]
            signal.yaw = Float(sin(t * 0.33) * 0.18)
            if t > 2.4 && t < 2.8 { signal.yawNoise = .pi }
        case .temporaryLoss:
            signal.visible = t < 3.8 || t > 4.25
            signal.position.x = Float(sin(t * 0.35) * 0.02)
            signal.yaw = Float(sin(t * 0.26) * 0.18)
        case .hardLoss:
            signal.visible = t < 3 || t > 4.3
            signal.position.z = Float(cos(t * 0.22) * 0.02)
            signal.yaw = Float(sin(t * 0.18) * 0.14)
        case .reacquireOffset:
            signal.visible = t < 3.1 || t > 4
            if t >= 4 {
                signal.position = [0.07, 0, 0.04]
                signal.yaw = 0.22
            }
            signal.position.x += Float(sin(t * 0.25) * 0.01)
        }
        return signal
    }

    private func ease(_ x: Double) -> Float {
        let u = Float(min(1, max(0, x)))
        return u * u * (3 - 2 * u)
    }
}
