import Foundation
import simd

private struct Control: LocalizedError {
    let name: String
    var errorDescription: String? { "Inertial reference check failed: \(name)" }
}

/// Executed by the same optimized binary before every numerical experiment.
func checkGyroControls() throws {
    func check(_ condition: Bool, _ label: String) throws {
        if !condition { throw Control(name: label) }
    }
    let x = SIMD3<Double>(1, 0, 0), y = SIMD3<Double>(0, 1, 0)
    let identity = simd_quatd(angle: 0, axis: x)
    let initial = simd_quatd(angle: -0.8, axis: [0, 0, 1])
    func near(_ a: simd_quatd?, _ b: simd_quatd, _ tolerance: Double = 1e-10) -> Bool {
        guard let a else { return false }
        return simd_length((a.inverse * b).imag) * 2 < tolerance
    }

    var rates = BodyRateHistory()
    try check(rates.delta(from: 0, to: 10) == nil, "no rate history")
    try check(!rates.append(.init(time: -1, radiansPerSecond: [.nan, 0, 0])), "nonfinite")
    try check(rates.append(.init(time: 0, radiansPerSecond: x)), "first")
    try check(!rates.append(.init(time: 0, radiansPerSecond: y)), "duplicate")
    try check(!rates.append(.init(time: -1, radiansPerSecond: y)), "old packet")
    rates.append(.init(time: 5_000, radiansPerSecond: y))
    let known = simd_quatd(angle: 0.004, axis: x) * simd_quatd(angle: 0.009, axis: y)
    try check(near(rates.delta(from: 1_000, to: 14_000), known), "noncommuting partial intervals")
    rates.append(.init(time: 16_000, radiansPerSecond: x))
    try check(near(rates.delta(from: 1_000, to: 14_000), known), "future rate cannot affect a past query")
    try check(rates.delta(from: 0, to: 36_001) == nil, "stale rate")
    rates.append(.init(time: 40_000, radiansPerSecond: x))
    try check(rates.delta(from: 1_000, to: 41_000) == nil, "interior hole")
    var direct = GyroAttitude(learnBias: false)
    direct.correct(initial, at: 1_000, rates: rates)
    try check(near(direct.orientation(at: 14_000, rates: rates), initial * known), "body axes")
    direct.correct(identity, at: 900, rates: rates)
    try check(near(direct.orientation(at: 14_000, rates: rates), initial * known), "old pose")
    direct.correct(identity, at: 41_000, rates: rates)
    try check(near(direct.orientation(at: 41_000, rates: rates), identity), "fresh pose after a hole")

    let knownBias = SIMD3<Double>(0.07, -0.04, 0.015)
    var observer = GyroAttitude(learnBias: true)
    rates = BodyRateHistory()
    for i in 0...2_000 {
        let stamp = i * 5_000
        rates.append(.init(time: stamp, radiansPerSecond: knownBias))
        if i.isMultiple(of: 2) {
            let sign = i.isMultiple(of: 4) ? 1.0 : -1.0
            observer.correct(simd_quatd(vector: initial.vector * sign), at: stamp, rates: rates)
        }
    }
    try check(rates.count == 160 && rates.delta(from: 0, to: 10_000) == nil, "bounded history")
    try check(rates.delta(from: 9_740_000, to: 10_000_000) == nil, "integration horizon")
    try check(simd_distance(observer.bias, knownBias) < 0.00001, "bias sign and convergence")
    let forecast = observer.orientation(at: 10_010_000, rates: rates)
    try check(near(forecast, initial, 1e-6), "stationary rejection")
    observer.correct(identity, at: 10_020_000, rates: rates, reset: true)
    try check(observer.bias == .zero, "new segment")
}

func checkInertialControls() throws {
    func check(_ condition: Bool, _ label: String) throws {
        if !condition { throw Control(name: label) }
    }
    let up = SIMD3<Double>(0, 0, 9.81)
    let acceleration = SIMD3<Double>(0.5, -2, 0.8)
    let x = SIMD3<Double>(1, 0, 0)
    let tilted = simd_quatd(angle: .pi / 3, axis: x)
    var rates = BodyRateHistory()
    rates.append(.init(time: 0, radiansPerSecond: .zero, specificForce: tilted.inverse.act(up)))
    let stationary = rates.integrate(from: 0, to: 12_000, attitude: tilted, bridge: false)
    try check(stationary.map { simd_length($0.velocity) + simd_length($0.displacement) < 1e-12 } == true,
              "tilted gravity cancellation")
    rates.append(.init(time: 5_000, radiansPerSecond: .zero, specificForce: tilted.inverse.act(acceleration + up)))
    rates.append(.init(time: 13_000, radiansPerSecond: .zero, specificForce: tilted.inverse.act(up)))
    let pulse = rates.integrate(from: 1_000, to: 18_000, attitude: tilted, bridge: false)
    try check(pulse.map { simd_distance($0.velocity, acceleration * 0.008) < 1e-12 &&
        simd_distance($0.displacement, acceleration * 0.008 * 0.009) < 1e-12 } == true,
        "impulse and suffix duration")
    rates.append(.init(time: 18_000, radiansPerSecond: x, specificForce: [.nan, 0, 0]))
    try check(rates.integrate(from: 1_000, to: 19_000, attitude: tilted, bridge: false) == nil, "invalid force")
    try check(rates.delta(from: 1_000, to: 19_000) != nil, "invalid force leaves gyro control unaffected")

    let speed = SIMD3<Double>(0.2, -0.3, 0.14)
    func position(_ t: Double) -> SIMD3<Double> { speed * t + acceleration * (0.5 * t * t) }
    var observer = PositionObserver()
    rates = BodyRateHistory()
    for i in 0...160 {
        let stamp = i * 5_000
        let rotation = tilted * simd_quatd(angle: 0.005 * Double(i), axis: x)
        let midpoint = rotation * simd_quatd(angle: 0.0025, axis: x)
        rates.append(.init(time: stamp, radiansPerSecond: x, specificForce: midpoint.inverse.act(up + acceleration)))
        if i <= 10, i.isMultiple(of: 2) {
            observer.correct(position(Double(stamp) * 1e-6), at: stamp, attitude: rotation, rates: rates, reset: i == 0)
        }
        if i == 22 {
            let answer = observer.forecast(at: stamp, rates: rates, bridge: false)
            try check(answer.map { simd_distance($0.inertial, position(0.11)) < 1e-10 &&
                simd_distance($0.constant, position(0.11)) > 0.002 &&
                simd_length(($0.rotation.inverse * rotation).imag) < 1e-10 } == true, "turning body in acceleration")
            observer.correct([3, 0, 0], at: 0, attitude: tilted, rates: rates, reset: false)
        }
    }
    let result = observer.forecast(at: 800_000, rates: rates, bridge: true)
    try check(result.map { simd_distance($0.inertial, position(0.8)) < 1e-10 &&
        $0.point(usingForce: true, tight: true).clipped && !$0.point(usingForce: true, tight: false).clipped } == true,
        "integration endpoint and travel limits")
    try check(observer.forecast(at: 800_001, rates: rates, bridge: true) == nil, "bounded bridge")
    try check(observer.forecast(at: 800_000, rates: rates, bridge: false) == nil, "short horizon")
    observer.correct(.zero, at: 800_000, attitude: tilted, rates: rates, reset: true)
    try check(observer.forecast(at: 800_000, rates: rates, bridge: true) == nil, "reacquisition needs a secant")
}

/// Compare the scalar recursion to a matrix Joseph update in SI units.
/// Exercise arbitrary report intervals and actual reset and gap paths.
func checkCovarianceControls() throws {
    typealias Vector = SIMD2<Double>
    typealias Matrix = simd_double2x2
    var scalar = PositionCovariance()
    var seed = BenchmarkNoise(seed: 4_822)
    let r = 0.002 * 0.002
    var p = Matrix(diagonal: Vector(r, 1.0))
    for i in 0..<50_000 {
        let h = i.isMultiple(of: 32) ? 0.75 : exp(log(1e-6) + seed.uniform() * log(750_000.0))
        let f = Matrix(columns: (Vector(1, 0), Vector(h, 1)))
        let q = Matrix(columns: (Vector(h * h * h / 3, h * h / 2), Vector(h * h / 2, h))) * 0.01
        let predicted = f * p * f.transpose + q
        let variance = predicted[0][0] + r
        let gain = predicted[0] / variance
        let residual = Matrix(columns: (Vector(1, 0) - gain, Vector(0, 1)))
        let outer = Matrix(columns: (gain * gain.x, gain * gain.y))
        p = residual * predicted * residual.transpose + outer * r
        let actual = scalar.correct(after: h)
        guard p.determinant > 0, scalar.pp * scalar.vv - scalar.pv * scalar.pv > 0,
              simd_distance(gain, Vector(actual.position, actual.velocity)) < 1e-9,
              abs(1 / variance.squareRoot() - actual.inverseSigma) < 1e-9 else {
            throw Control(name: "covariance accuracy or definiteness at step \(i)")
        }
    }
    for gap in [100_000, 250_001, 500_000, 749_999, 750_000, 750_001] {
        for hole in [false, true] {
            for reset in [false, true] { try checkReturn(gap: gap, hole: hole, reset: reset) }
        }
    }
}

private func checkReturn(gap: Int, hole: Bool, reset: Bool) throws {
    let identity = simd_quatd(ix: 0, iy: 0, iz: 0, r: 1)
    var carry = PositionObserver(model: .kalmanCarry)
    var standard = PositionObserver(model: .kalmanReset)
    var rates = BodyRateHistory()
    func position(_ time: Int) -> SIMD3<Double> { [Double(time) * 1e-6, 0, 0] }
    let end = 50_000 + gap
    for time in stride(from: 0, through: end, by: 5_000) {
        if hole, time > 70_000, time < 95_000 { continue }
        rates.append(.init(time: time, radiansPerSecond: .zero))
        if time <= 50_000, time.isMultiple(of: 10_000) {
            carry.correct(position(time), at: time, attitude: identity, rates: rates, reset: time == 0)
            standard.correct(position(time), at: time, attitude: identity, rates: rates, reset: time == 0)
        }
    }
    carry.correct(position(end), at: end, attitude: identity, rates: rates, reset: reset, returning: true)
    standard.correct(position(end), at: end, attitude: identity, rates: rates, reset: reset, returning: true)
    let current = carry.forecast(at: end, rates: rates, bridge: true)
    let valid = gap <= 750_000 && !hole && !reset
    guard (current != nil) == valid, standard.forecast(at: end, rates: rates, bridge: true) == nil else {
        throw Control(name: "identity, IMU coverage or horizon")
    }
    if let current {
        guard simd_distance(current.inertial, current.constant) < 1e-11,
              simd_distance(current.inertial, position(end)) < 0.001 else {
            throw Control(name: "reacquisition of constant-speed target")
        }
    }
}
