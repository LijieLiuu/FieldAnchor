import Foundation
import simd

/// Scalar, position-observed [position, velocity] dynamics repeated on
/// three independent axes. Covariance is divided by the assumed position
/// variance, so a measurement has normalized variance one. This is a gain
/// model, not a covariance estimate for an ARKit pose or the full IMU.
struct PositionCovariance {
    struct Correction {
        let position: Double
        let velocity: Double
        let inverseSigma: Double
    }

    static let sigma = 0.002
    private static let densityRatio = 0.01 / (sigma * sigma)
    private(set) var pp = 1.0
    private(set) var pv = 0.0
    private(set) var vv = 1 / (Self.sigma * Self.sigma) // 1 m/s prior standard deviation

    /// F P Fᵀ + Q for a white acceleration model, followed by a scalar
    /// observation update. Kp and Kv equal the updated first column of P.
    mutating func correct(after dt: Double) -> Correction {
        let qdt = Self.densityRatio * dt
        let a = pp + 2 * dt * pv + dt * dt * (vv + qdt / 3)
        let b = pv + dt * (vv + qdt / 2)
        let c = vv + qdt
        pp = a / (1 + a)
        pv = b / (1 + a)
        vv = c - b * pv
        return Correction(position: pp, velocity: pv,
                          inverseSigma: 1 / (Self.sigma * (1 + a).squareRoot()))
    }
}

/// Pre-update normalized innovation statistics. Save additive moments,
/// not averages of per-room percentages or correlations. The χ²₃ cutoffs
/// are diagnostics only. Acceptance and speed guards censor the data.
struct InnovationAudit {
    private var previous: SIMD3<Double>?
    private var pairs = 0
    private var updates = 0, above95 = 0, above99 = 0, carried = 0, speedClips = 0
    private var nis = 0.0, xy = 0.0, xx = 0.0, yy = 0.0

    mutating func restart() { previous = nil }

    mutating func add(_ value: SIMD3<Double>, gap: Int, returning: Bool, speedClipped: Bool) {
        let magnitude = simd_length_squared(value)
        updates += 1
        nis += magnitude
        if magnitude > 7.814727903251179 { above95 += 1 }
        if magnitude > 11.344866730144373 { above99 += 1 }
        if returning { carried += 1 }
        if speedClipped { speedClips += 1 }
        if !returning, gap <= 50_000, let previous {
            pairs += 1
            xy += simd_dot(value, previous)
            xx += simd_length_squared(previous)
            yy += magnitude
        }
        previous = value
    }

    static let header = "updates,nis_sum,above95,above99,lag_pairs,lag_xy,lag_xx,lag_yy,retained,speed_clips"

    var fields: String {
        [String(updates), String(nis), String(above95), String(above99), String(pairs), String(xy), String(xx), String(yy),
         String(carried), String(speedClips)].joined(separator: ",")
    }
}
