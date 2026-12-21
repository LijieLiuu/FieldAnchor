import simd
import CoreGraphics
import Foundation
import ImageIO

/// Sparse correspondence diagnostic for SpatialPhoto's rectified stereo pairs.
/// Coordinates are pixel centers, measured right and down from the top left.
/// These integer-pixel shifts describe the encoded pictures, not physical depth.
struct StereoInspection: Sendable {
    struct Match: Equatable, Sendable {
        let leftPoint: CGPoint
        let rightPoint: CGPoint
        // A mutual match may still admit a similar patch after exposure changes.
        var ambiguous = false

        var disparity: Double { leftPoint.x - rightPoint.x }
        var verticalOffset: Double { leftPoint.y - rightPoint.y }
    }

    /// Every textured left-eye candidate ends up in exactly one group. A
    /// quiet residual distribution can also mean the hard regions vanished.
    struct Coverage: Sendable {
        let matches: [Match]
        let unmatched: [CGPoint]
        var attemptedCount: Int { matches.count + unmatched.count }
    }

    static let verticalSearchRadius = 3
    let left: CGImage
    let right: CGImage
    let coverage: Coverage
    var matches: [Match] { coverage.matches }
    var attemptedCount: Int { coverage.attemptedCount }
    let focalPixels: Double
    let baselineMeters: Double
    let adjustment: Double
    // Camera metadata does not imply the parallel virtual rig or its depth envelope.
    var isExternal = false

    /// The virtual cameras are rectified. Summarize all mutual matches,
    /// including poor ones. Avoid showing a precise depth when
    /// the rays miss or the integer-pixel shift is too small to resolve.
    func estimatedDepth(for match: Match) -> Double? {
        guard !isExternal, !match.ambiguous, match.disparity > 1, abs(match.verticalOffset) <= 1 else { return nil }
        if adjustment > 0 {
            // FieldAnchor fits visible geometry inside 0.60d...1.82d,
            // including the grid. Its window shift is ceil-rounded to a
            // ten-thousandth of the width at 0.60d. Allow one pixel of
            // matching error. This is a confidence check for this rig only.
            let width = Double(left.width)
            let near = width * adjustment
            let far = width * (adjustment - 0.0001) * 0.60 / 1.82
            guard match.disparity >= far - 1, match.disparity <= near + 1 else { return nil }
        }
        return focalPixels * baselineMeters / match.disparity
    }

    /// Vary only the final integer disparity. This is not a confidence
    /// interval and does not cover false matches or calibration errors.
    func roundingSensitivity(for match: Match) -> ClosedRange<Double>? {
        guard estimatedDepth(for: match) != nil else { return nil }
        let scale = focalPixels * baselineMeters
        return (scale / (match.disparity + 0.5))...(scale / (match.disparity - 0.5))
    }

    var medianDisparity: Double? {
        guard !matches.isEmpty else { return nil }
        let d = matches.map(\.disparity).sorted()
        return (d[(d.count - 1) / 2] + d[d.count / 2]) / 2
    }

    var verticalP95: Double? {
        guard !matches.isEmpty else { return nil }
        let errors = matches.map { abs($0.verticalOffset) }.sorted()
        return errors[(95 * errors.count - 1) / 100]
    }

    enum Problem: String, LocalizedError {
        case invalid = "Choose a FieldAnchor or compatible calibrated stereo HEIC with upright, parallel views."
        case decode = "Image I/O could not decode both views of the photo."
        var errorDescription: String? { rawValue }
    }

    static func analyze(_ data: Data, allowCalibrated: Bool = false, forComparison: Bool = false) async throws -> Self {
        try Task.checkCancellation()
        guard let (source, calibration) = SpatialPhoto.validatedSource(data, allowCalibrated: allowCalibrated) else { throw Problem.invalid }
        func eye(_ index: Int) throws -> CGImage {
            try Task.checkCancellation()
            let options = [kCGImageSourceShouldCacheImmediately: true] as CFDictionary
            guard let image = CGImageSourceCreateImageAtIndex(source, index, options),
                  CGImageSourceGetStatusAtIndex(source, index) == .statusComplete,
                  image.width == Int(calibration.size.width), image.height == Int(calibration.size.height)
            else { throw Problem.decode }
            // An eight-bit RGB image can still carry an HDR transfer function.
            guard image.bitsPerComponent == 8, let name = image.colorSpace?.name,
                  name == CGColorSpace.sRGB || name == CGColorSpace.displayP3 else { throw Problem.invalid }
            guard forComparison else { return image }
            try Task.checkCancellation()
            // The freeze inspector draws each eye three times for matching,
            // display and scoring. Resolve the Image I/O surface once, in
            // its own color space. Ordinary imports keep their original image.
            guard let space = image.colorSpace,
                  let context = CGContext(data: nil, width: image.width, height: image.height,
                                          bitsPerComponent: 8, bytesPerRow: image.width * 4, space: space,
                                          bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
            else { throw Problem.decode }
            context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
            guard let resolved = context.makeImage() else { throw Problem.decode }
            return resolved
        }

        let l = try eye(0), r = try eye(1)
        guard l.colorSpace == r.colorSpace else { throw Problem.invalid }
        let coverage = try matchCoverage(left: l, right: r)
        return Self(left: l, right: r, coverage: coverage, focalPixels: calibration.focal,
                    baselineMeters: calibration.baseline, adjustment: Double(calibration.adjustment) / 10_000,
                    isExternal: !calibration.isRenderer)
    }

    private static func grayscale(_ image: CGImage) throws -> [UInt8] {
        try Task.checkCancellation()
        let w = image.width, h = image.height
        var pixels = [UInt8](repeating: 0, count: w * h)
        try pixels.withUnsafeMutableBytes { bytes in
            guard let context = CGContext(data: bytes.baseAddress, width: w, height: h,
                                          bitsPerComponent: 8, bytesPerRow: w,
                                          space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0) else {
                throw Problem.decode
            }
            context.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        }
        return pixels
    }

    /// No camera parameters enter this search. Test both signs so swapped views
    /// are visible, and allow vertical residuals up to three source pixels.
    static func matchCoverage(left: CGImage, right: CGImage) throws -> Coverage {
        let w = left.width, h = left.height
        guard w == right.width, h == right.height,
              (64...1920).contains(w), (32...1920).contains(h), w * h <= 1920 * 1080
        else { throw Problem.invalid }
        let a = try grayscale(left), b = try grayscale(right)
        return try a.withUnsafeBytes { leftBytes in
            try b.withUnsafeBytes { rightBytes in
                try matchPixels(leftBytes, rightBytes, width: w, height: h)
            }
        }
    }

    private static func matchPixels(_ a: UnsafeRawBufferPointer, _ b: UnsafeRawBufferPointer,
                                    width w: Int, height h: Int) throws -> Coverage {
        precondition(a.count == w * h && b.count == w * h)
        // Radius 5 is fixed by the masked 11-byte row and the unrolled ±5
        // rows below. Both source and target stay at least 5 px from an edge.
        let radius = 5, rangeX = w / 25, rangeY = verticalSearchRadius
        let area = (radius * 2 + 1) * (radius * 2 + 1)

        typealias Row = SIMD8<UInt8>
        // The two 8-byte reads span exactly columns 0...7 and 3...10.
        // Clear their overlap in the second read so every pixel counts once.
        let mask = Row(0, 0, 0, 0, 0, 255, 255, 255)

        // Sum of absolute differences. Even a neighboring offset must be
        // distinguishable so repetitive lines and flat regions are rejected.
        func search(_ from: UnsafeRawBufferPointer, _ to: UnsafeRawBufferPointer, _ index: Int) -> Int? {
            let x = index % w, y = index / w
            var best = 16 * area, second = best, match: Int?
            for row in max(radius, y - rangeY)...min(h - radius - 1, y + rangeY) {
                for col in max(radius, x - rangeX)...min(w - radius - 1, x + rangeX) {
                    let target = row * w + col
                    func errors(_ dy: Int) -> SIMD8<UInt16> {
                        let line = dy * w - radius
                        let x0 = from.loadUnaligned(fromByteOffset: index + line, as: Row.self)
                        let y0 = to.loadUnaligned(fromByteOffset: target + line, as: Row.self)
                        let x1 = from.loadUnaligned(fromByteOffset: index + line + 3, as: Row.self) & mask
                        let y1 = to.loadUnaligned(fromByteOffset: target + line + 3, as: Row.self) & mask
                        let d0 = simd_max(x0, y0) &- simd_min(x0, y0)
                        let d1 = simd_max(x1, y1) &- simd_min(x1, y1)
                        return SIMD8<UInt16>(truncatingIfNeeded: d0) &+ SIMD8<UInt16>(truncatingIfNeeded: d1)
                    }

                    // All 121 differences together fit in UInt16 (30,855).
                    // Nonnegative partial sums bound the final cost from below.
                    var sums = errors(0) &+ errors(-1) &+ errors(1)
                    if Int(sums.wrappedSum()) >= second { continue }
                    sums &+= errors(-2) &+ errors(2) &+ errors(-3) &+ errors(3)
                    if Int(sums.wrappedSum()) >= second { continue }
                    sums &+= errors(-4) &+ errors(4) &+ errors(-5) &+ errors(5)
                    let cost = Int(sums.wrappedSum())
                    if cost < best {
                        second = best
                        best = cost
                        match = target
                    } else if cost < second {
                        second = cost
                    }
                    // The runner-up cost can only fall. No remaining match
                    // can ever clear the required gap if it is already this low.
                    if second < area { return nil }
                }
            }
            guard best <= 12 * area, second - best >= area, 5 * best <= 4 * second else { return nil }
            return match
        }

        func point(_ index: Int) -> CGPoint {
            CGPoint(x: Double(index % w) + 0.5, y: Double(index / w) + 0.5)
        }

        // Sobel gradients on a 3×3 grid. Harris response divided by the
        // trace penalizes slanted edges with ambiguous motion along the edge.
        func column(_ i: Int) -> SIMD3<Int> {
            var xx = 0, yy = 0, xy = 0
            for row in [-3, 0, 3] {
                let p = i + row * w
                let d1 = Int(a[p + w + 1]) - Int(a[p - w - 1])
                let d2 = Int(a[p + w - 1]) - Int(a[p - w + 1])
                let dx = (d1 - d2 + 2 * (Int(a[p + 1]) - Int(a[p - 1]))) / 4
                let dy = (d1 + d2 + 2 * (Int(a[p + w]) - Int(a[p - w]))) / 4
                xx += dx * dx
                yy += dy * dy
                xy += dx * dy
            }
            return SIMD3(xx, yy, xy)
        }

        func response(_ moment: SIMD3<Int>) -> Int {
            let xx = moment.x, yy = moment.y, xy = moment.z
            let trace = xx + yy
            return (xx * yy - xy * xy) / max(1, trace) - trace / 8
        }

        let minimumStrength = 1_500

        // Sobel samples extend four pixels beyond the candidate centers.
        // For local intensity span D, |dx| and |dy| are <= D, so trace <= 18D².
        // Since det <= trace²/4, the integer response is <= ceil(trace/8).
        func isFlat(left: Int, top: Int, right: Int, bottom: Int) -> Bool {
            guard right - left >= 8 else { return false } // Narrow partial tile.
            var low = SIMD16<UInt8>(repeating: .max), high = SIMD16<UInt8>.zero
            for y in top - 4..<bottom + 4 {
                // Overlap the final block to stay inside the four-pixel halo.
                for x in stride(from: left - 4, to: right + 4, by: 16) {
                    let offset = y * w + min(x, right + 4 - 16)
                    let bytes = a.loadUnaligned(fromByteOffset: offset, as: SIMD16<UInt8>.self)
                    low = simd_min(low, bytes)
                    high = simd_max(high, bytes)
                }
                let span = Int(simd_reduce_max(high) - simd_reduce_min(low))
                if (18 * span * span + 7) / 8 > minimumStrength { return false }
            }
            return true
        }

        // Fit source ≈ gain × target + offset, with nonnegative gain. This
        // minimizes squared error after exposure compensation. Use integer
        // moments until division. For 121 bytes even (121² × 255²)² fits in
        // 64 bits. A partial fit gives a lower bound on the full residual.
        func residual(_ source: UnsafeRawBufferPointer, _ i: Int,
                      _ target: UnsafeRawBufferPointer, _ j: Int, stop: Double) -> Double {
            var sx = 0, sy = 0, xx = 0, yy = 0, xy = 0, n = 0
            var cost = 0.0
            for row in -radius...radius {
                let line = row * w
                for x in -radius...radius {
                    let u = Int(source[i + line + x]), v = Int(target[j + line + x])
                    sx += u
                    sy += v
                    xx += u * u
                    yy += v * v
                    xy += u * v
                }
                n += 2 * radius + 1
                let vx = n * xx - sx * sx, vy = n * yy - sy * sy
                let cov = max(0, n * xy - sx * sy)
                cost = vy == 0 ? Double(vx) / Double(n) : Double(vx * vy - cov * cov) / Double(n * vy)
                if cost > stop { return cost }
            }
            return cost
        }

        // Preserve the original mutual match for the shift diagnostics. For
        // depth, either eye may contain another copy of the same detail.
        // Check all three rows eligible for a label in both directions.
        func ambiguous(_ i: Int, _ j: Int) -> Bool {
            guard i % w - j % w > 1, abs(i / w - j / w) <= 1 else { return false }
            func hasRival(_ source: UnsafeRawBufferPointer, _ u: Int,
                          _ target: UnsafeRawBufferPointer, _ v: Int) -> Bool {
                let best = residual(source, u, target, v, stop: .infinity)
                // Leave two squared gray levels per pixel for small noise
                // in both eyes. This is an empirical near-tie margin.
                let limit = best + 2 * Double(area)
                let x = u % w
                // Two high-contrast samples make the lower bound useful
                // early. Keep the corner as a distinct third observation.
                var low = u, high = u
                for row in -4...4 {
                    for column in -4...4 {
                        let p = u + row * w + column
                        if source[p] < source[low] { low = p }
                        if source[p] > source[high] { high = p }
                    }
                }
                let dark = low - u, light = high - u, corner = -radius * (w + 1)
                let ax = Int(source[low]) - Int(source[u + corner])
                let ay = Int(source[high]) - Int(source[u + corner])
                func rival(_ image: UnsafeRawBufferPointer, _ index: Int) -> Bool {
                    let y = u / w
                    for r in max(radius, y - 1)...min(h - radius - 1, y + 1) {
                        let row = r * w
                        for col in max(radius, x - rangeX)...min(w - radius - 1, x + rangeX)
                            where row + col != index {
                            // The minimum squared residual of three points alone
                            // bounds the full fit, even if either sign of gain is allowed.
                            // det² / variance is the least-squares line error.
                            let p = row + col
                            let bx = Int(image[p + dark]) - Int(image[p + corner])
                            let by = Int(image[p + light]) - Int(image[p + corner])
                            let det = ax * by - ay * bx
                            let variance = bx * bx + by * by + (bx - by) * (bx - by)
                            if variance > 0 && Double(det * det) / Double(variance) > limit { continue }
                            if residual(source, u, image, p, stop: limit) <= limit { return true }
                        }
                    }
                    return false
                }
                return rival(source, u) || rival(target, v)
            }
            return hasRival(a, i, b, j) || hasRival(b, j, a, i)
        }

        // Limit work and keep one highly textured patch from dominating.
        let tile = max(8, w / 44, h / 25)
        let mx = radius + rangeX, my = radius + rangeY
        var pairs: [Match] = []
        var unmatched: [CGPoint] = []
        for top in stride(from: my, to: h - my, by: tile) {
            try Task.checkCancellation()
            for start in stride(from: mx, to: w - mx, by: tile) {
                let right = min(w - mx, start + tile), bottom = min(h - my, top + tile)
                if isFlat(left: start, top: top, right: right, bottom: bottom) { continue }
                var feature = 0, strength = minimumStrength
                for y in stride(from: top, to: bottom, by: 3) {
                    // The next center reuses two of these three columns.
                    // Every moment magnitude is bounded by 9 * 255 * 255.
                    var previous = column(y * w + start - 3)
                    var current = column(y * w + start)
                    for x in stride(from: start, to: right, by: 3) {
                        let i = y * w + x
                        let next = column(i + 3)
                        let score = response(previous &+ current &+ next)
                        previous = current
                        current = next
                        if score > strength {
                            strength = score
                            feature = i
                        }
                    }
                }
                guard feature != 0 else { continue }
                guard let j = search(a, b, feature), search(b, a, j) == feature else {
                    unmatched.append(point(feature))
                    continue
                }
                pairs.append(Match(leftPoint: point(feature), rightPoint: point(j), ambiguous: ambiguous(feature, j)))
            }
        }
        try Task.checkCancellation()
        return Coverage(matches: pairs, unmatched: unmatched)
    }
}
