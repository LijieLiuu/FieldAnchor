import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Sparse correspondence diagnostic for SpatialPhoto's rectified stereo pairs.
/// Coordinates are pixel centers, measured right and down from the top left.
/// These integer-pixel shifts describe the encoded pictures, not physical depth.
struct StereoInspection: Sendable {
    struct Match: Equatable, Sendable {
        let leftPoint: CGPoint
        let rightPoint: CGPoint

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

    /// The virtual cameras are rectified. Summarize all mutual matches,
    /// including poor ones. Avoid showing a precise depth when
    /// the rays miss or the integer-pixel shift is too small to resolve.
    func estimatedDepth(for match: Match) -> Double? {
        guard match.disparity > 1, abs(match.verticalOffset) <= 1 else { return nil }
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
        case invalid = "This is not a supported FieldAnchor stereo photo."
        case decode = "Image I/O could not decode both views of the photo."
        var errorDescription: String? { rawValue }
    }

    static func analyze(_ data: Data) async throws -> Self {
        try Task.checkCancellation()
        typealias Properties = [CFString: Any]
        guard data.count <= 16 * 1_024 * 1_024,
              let source = CGImageSourceCreateWithData(data as CFData, nil),
              CGImageSourceGetType(source) as String? == UTType.heic.identifier,
              CGImageSourceGetCount(source) == 2,
              let root = CGImageSourceCopyProperties(source, nil) as? Properties,
              let groups = root[kCGImagePropertyGroups] as? [Properties], groups.count == 1,
              let group = groups.first,
              group[kCGImagePropertyGroupType] as? String == kCGImagePropertyGroupTypeStereoPair as String,
              group[kCGImagePropertyGroupImageIndexLeft] as? Int == 0,
              group[kCGImagePropertyGroupImageIndexRight] as? Int == 1,
              let shift = group[kCGImagePropertyGroupImageDisparityAdjustment] as? Int,
              (-10_000...10_000).contains(shift) else { throw Problem.invalid }

        func eye(_ index: Int) throws -> (image: CGImage, focal: Double, x: Double) {
            try Task.checkCancellation()
            guard let item = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? Properties,
                  let width = item[kCGImagePropertyPixelWidth] as? Int,
                  let height = item[kCGImagePropertyPixelHeight] as? Int,
                  (320...1920).contains(width), width.isMultiple(of: 32), height == width * 9 / 16,
                  (item[kCGImagePropertyOrientation] as? Int ?? 1) == 1,
                  let heif = item[kCGImagePropertyHEIFDictionary] as? Properties,
                  let camera = heif[kIIOMetadata_CameraModelKey] as? Properties,
                  camera[kIIOCameraModel_ModelType] as? String == kIIOCameraModelType_SimplifiedPinhole as String,
                  let k = camera[kIIOCameraModel_Intrinsics] as? [Double], k.count == 9,
                  k[0].isFinite, k[0] > 0,
                  k == [k[0], 0, Double(width / 2), 0, k[0], Double(height / 2), 0, 0, 1],
                  let pose = heif[kIIOMetadata_CameraExtrinsicsKey] as? Properties,
                  pose[kIIOCameraExtrinsics_Rotation] as? [Double] == [1, 0, 0, 0, 1, 0, 0, 0, 1],
                  let t = pose[kIIOCameraExtrinsics_Position] as? [Double], t.count == 3,
                  t[0].isFinite, t[1] == 0, t[2] == 0 else { throw Problem.invalid }
            let options = [kCGImageSourceShouldCacheImmediately: true] as CFDictionary
            guard let image = CGImageSourceCreateImageAtIndex(source, index, options),
                  CGImageSourceGetStatusAtIndex(source, index) == .statusComplete,
                  image.width == width, image.height == height else { throw Problem.decode }
            return (image, k[0], t[0])
        }

        let l = try eye(0), r = try eye(1)
        guard l.focal == r.focal, l.x == 0, r.x > 0 else { throw Problem.invalid }
        let coverage = try matchCoverage(left: l.image, right: r.image)
        return Self(left: l.image, right: r.image, coverage: coverage, focalPixels: l.focal,
                    baselineMeters: r.x - l.x, adjustment: Double(shift) / 10_000)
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
              (64...1920).contains(w), (32...1080).contains(h) else { throw Problem.invalid }
        let a = try grayscale(left), b = try grayscale(right)
        let radius = 5, rangeX = w / 25, rangeY = verticalSearchRadius
        let area = (radius * 2 + 1) * (radius * 2 + 1)

        // Sum of absolute differences. Even a neighboring offset must be
        // distinguishable so repetitive lines and flat regions are rejected.
        func search(_ from: [UInt8], _ to: [UInt8], _ index: Int) -> Int? {
            let x = index % w, y = index / w
            var best = 16 * area, second = best, match: Int?
            for row in max(radius, y - rangeY)...min(h - radius - 1, y + rangeY) {
                for col in max(radius, x - rangeX)...min(w - radius - 1, x + rangeX) {
                    let target = row * w + col
                    var cost = 0
                    for dy in -radius...radius {
                        let line = dy * w
                        for dx in -radius...radius {
                            let offset = line + dx
                            cost += abs(Int(from[index + offset]) - Int(to[target + offset]))
                        }
                        if cost >= second { break }
                    }
                    if cost < best {
                        second = best
                        best = cost
                        match = target
                    } else if cost < second {
                        second = cost
                    }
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
        func corner(_ i: Int) -> Int {
            var xx = 0, yy = 0, xy = 0
            for row in [-3, 0, 3] {
                for col in [-3, 0, 3] {
                    let p = i + row * w + col
                    let d1 = Int(a[p + w + 1]) - Int(a[p - w - 1])
                    let d2 = Int(a[p + w - 1]) - Int(a[p - w + 1])
                    let dx = (d1 - d2 + 2 * (Int(a[p + 1]) - Int(a[p - 1]))) / 4
                    let dy = (d1 + d2 + 2 * (Int(a[p + w]) - Int(a[p - w]))) / 4
                    xx += dx * dx
                    yy += dy * dy
                    xy += dx * dy
                }
            }
            let trace = xx + yy
            return (xx * yy - xy * xy) / max(1, trace) - trace / 8
        }

        // Limit work and keep one highly textured patch from dominating.
        let tile = max(8, w / 44, h / 25)
        let mx = radius + rangeX, my = radius + rangeY
        var pairs: [Match] = []
        var unmatched: [CGPoint] = []
        for top in stride(from: my, to: h - my, by: tile) {
            try Task.checkCancellation()
            for start in stride(from: mx, to: w - mx, by: tile) {
                var feature = 0, strength = 1_500
                for y in stride(from: top, to: min(h - my, top + tile), by: 3) {
                    for x in stride(from: start, to: min(w - mx, start + tile), by: 3) {
                        let i = y * w + x
                        let score = corner(i)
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
                pairs.append(Match(leftPoint: point(feature), rightPoint: point(j)))
            }
        }
        try Task.checkCancellation()
        return Coverage(matches: pairs, unmatched: unmatched)
    }
}
