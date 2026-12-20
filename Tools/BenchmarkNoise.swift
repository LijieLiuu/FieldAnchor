import Foundation

/// Identical perturbations for the same seed, independent of the chosen estimator.
struct BenchmarkNoise {
    var seed: UInt64

    mutating func uniform() -> Double {
        seed = seed &* 6364136223846793005 &+ 1442695040888963407
        return (Double(seed >> 32) + 0.5) / 4_294_967_296
    }

    mutating func normal() -> Float {
        let radius = sqrt(-2 * log(uniform()))
        return Float(radius * cos(2 * .pi * uniform()))
    }
}
