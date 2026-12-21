import CoreGraphics
import Foundation

/// Offline consistency check on existing, label-eligible integer matches.
/// An alias can cancel a real brightness change. Compare the signed center
/// differences to the pair's dominant exposure trend. No coordinate changes.
enum StereoPhotometric {
    static let header = "set,scene,width,seed_or_time_s,eligible,retained,wrong,wrong_retained"

    static func row(_ pair: StereoInspection, set: String, scene: String, id: String,
                    incorrect: [Bool]? = nil) throws -> String {
        let matches = pair.matches.filter { pair.estimatedDepth(for: $0) != nil }
        let flags = try conflicts(matches, left: pair.left, right: pair.right)
        let kept = flags.filter { !$0 }.count
        let prefix = "\(set),\(scene),\(pair.left.width),\(id),\(matches.count),\(kept)"
        guard let incorrect else { return prefix + ",," }
        precondition(incorrect.count == matches.count)
        let wrong = incorrect.indices.filter { incorrect[$0] }
        return "\(prefix),\(wrong.count),\(wrong.filter { !flags[$0] }.count)"
    }

    /// Mirror the matcher's DeviceGray conversion for this offline pass.
    static func conflicts(_ matches: [StereoInspection.Match], left: CGImage, right: CGImage) throws -> [Bool] {
        let w = left.width, h = left.height
        func gray(_ image: CGImage) throws -> [UInt8] {
            guard image.width == w, image.height == h else { throw StereoInspection.Problem.invalid }
            var values = [UInt8](repeating: 0, count: w * h)
            try values.withUnsafeMutableBytes { pixels in
                guard let c = CGContext(data: pixels.baseAddress, width: w, height: h, bitsPerComponent: 8,
                    bytesPerRow: w, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0)
                else { throw StereoInspection.Problem.decode }
                c.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
            }
            return values
        }
        func inside(_ p: CGPoint) -> Bool {
            p.x >= 5 && p.x < Double(w - 5) && p.y >= 5 && p.y < Double(h - 5)
        }
        guard matches.allSatisfy({ inside($0.leftPoint) && inside($0.rightPoint) })
        else { throw StereoInspection.Problem.invalid }
        guard matches.count >= 10 else { return Array(repeating: false, count: matches.count) }
        let a = try gray(left), b = try gray(right)
        return a.withUnsafeBytes { l in
            b.withUnsafeBytes { r in conflicts(matches, width: w, left: l, right: r) }
        }
    }

    private static func median(_ values: [Double]) -> Double {
        let s = values.sorted(), n = s.count
        return 0.5 * (s[(n - 1) / 2] + s[n / 2])
    }

    /// Use only interior matches returned by the existing 11x11 search.
    /// Include all eligible points together. A veto provides no calibrated
    /// probability. A lack of agreement can also reflect local lighting.
    private static func conflicts(_ matches: [StereoInspection.Match], width w: Int,
                          left: UnsafeRawBufferPointer, right: UnsafeRawBufferPointer) -> [Bool] {
        let points = matches.map {
            (Int($0.leftPoint.y) * w + Int($0.leftPoint.x), Int($0.rightPoint.y) * w + Int($0.rightPoint.x))
        }

        // Fit right = gain * left + offset on each textured 11x11 patch.
        // Median slope limits the influence of a few mismatched patches.
        var slopes: [Double] = []
        for (i, j) in points {
            var sx = 0, sy = 0, xx = 0, xy = 0
            for row in -5...5 {
                for column in -5...5 {
                    let p = row * w + column
                    let x = Int(left[i + p]), y = Int(right[j + p])
                    sx += x
                    sy += y
                    xx += x * x
                    xy += x * y
                }
            }
            let variance = 121 * xx - sx * sx
            guard variance >= 121 * 121 * 8 * 8 else { continue }
            let gain = Double(121 * xy - sx * sy) / Double(variance)
            if (0.5...2).contains(gain) { slopes.append(gain) }
        }
        let gain = slopes.count >= 10 ? median(slopes) : 1
        var shifts: [Double] = [], scatter: [Double] = []
        shifts.reserveCapacity(matches.count)
        scatter.reserveCapacity(matches.count)
        var samples = [Double](repeating: 0, count: 9)
        for (i, j) in points {
            var k = 0
            for row in -1...1 {
                for column in -1...1 {
                    let p = row * w + column
                    samples[k] = Double(right[j + p]) - gain * Double(left[i + p])
                    k += 1
                }
            }
            samples.sort()
            let m = samples[4]
            shifts.append(m)
            for k in samples.indices { samples[k] = abs(samples[k] - m) }
            samples.sort()
            scatter.append(samples[4])
        }

        // A robust outlier threshold with an empirical two-level noise floor.
        // Avoid vetoes where the 3x3 neighborhood is itself inconsistent.
        let trend = median(shifts)
        let deviations = shifts.map { abs($0 - trend) }
        let limit = max(2, 3 * 1.4826 * median(deviations))
        return deviations.indices.map { deviations[$0] > limit && scatter[$0] <= limit }
    }
}
