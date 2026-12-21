import CoreGraphics
import Foundation

struct LabError: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

/// The same two sparse searches drive the analytical movie study and the
/// independent image-pair benchmark. No capture metadata or depth enters here.
struct StereoPhase {
    let points: [CGPoint]
    let integer: [CGPoint: Estimate]
    let complement: [CGPoint: Estimate]

    static func pixels(_ image: CGImage) throws -> Data {
        guard image.bitsPerPixel == 32, image.bitsPerComponent == 8, image.bytesPerRow >= 4 * image.width,
              let data = image.dataProvider?.data as Data?, data.count >= image.height * image.bytesPerRow
        else { throw LabError("Expected sRGB RGBA8 output.") }
        return data
    }

    /// Offline experiment. A half-step resampling of the right raster lets
    /// the unchanged integer matcher propose a second, complementary grid.
    /// S(x)=R(x+0.5), so its reported disparity must be reduced by 0.5 px.
    /// Average sRGB bytes with ties rounded up. Replicate the last column.
    private static func shifted(_ image: CGImage) throws -> CGImage {
        let raw = try pixels(image)
        var output = raw
        raw.withUnsafeBytes { (src: UnsafeRawBufferPointer) in
            output.withUnsafeMutableBytes { (dst: UnsafeMutableRawBufferPointer) in
                for y in 0..<image.height {
                    let start = y * image.bytesPerRow
                    for i in start..<(start + (image.width - 1) * 4) {
                        dst[i] = UInt8((Int(src[i]) + Int(src[i + 4]) + 1) / 2)
                    }
                }
            }
        }
        guard let provider = CGDataProvider(data: output as CFData), let space = image.colorSpace,
              let copy = CGImage(width: image.width, height: image.height, bitsPerComponent: 8,
                bitsPerPixel: 32, bytesPerRow: image.bytesPerRow, space: space, bitmapInfo: image.bitmapInfo,
                provider: provider, decode: nil, shouldInterpolate: false, intent: image.renderingIntent)
        else { throw LabError("Could not construct the half-pixel comparison.") }
        return copy
    }

    /// Keep a single proposal when the other search abstains. When both
    /// agree on vertical position and adjacent horizontal bins, use their
    /// mean. Conflicts abstain. No pose or calibration enters this decision.
    struct Estimate {
        let x: Double
        let y: Double
        let ambiguous: Bool
        static func combine(_ a: Estimate?, _ b: Estimate?) -> Estimate? {
            guard let a, let b else { return a ?? b }
            guard abs(a.x - b.x) <= 0.5, a.y == b.y else { return nil }
            return Estimate(x: (a.x + b.x) / 2, y: a.y, ambiguous: a.ambiguous || b.ambiguous)
        }
    }

    init(left: CGImage, right: CGImage, original: StereoInspection.Coverage) throws {
        let half = try autoreleasepool {
            try StereoInspection.matchCoverage(left: left, right: Self.shifted(right))
        }
        points = original.matches.map(\.leftPoint) + original.unmatched
        let distinct = Set(points)
        guard points.count == distinct.count, half.attemptedCount == distinct.count,
              distinct == Set(half.matches.map(\.leftPoint) + half.unmatched) else {
            throw LabError("The two search grids received different left candidates.")
        }
        integer = Dictionary(uniqueKeysWithValues: original.matches.map {
            ($0.leftPoint, Estimate(x: $0.disparity, y: $0.verticalOffset, ambiguous: $0.ambiguous))
        })
        complement = Dictionary(uniqueKeysWithValues: half.matches.map {
            ($0.leftPoint, Estimate(x: $0.disparity - 0.5, y: $0.verticalOffset, ambiguous: $0.ambiguous))
        })
    }

    func combined(at p: CGPoint) -> Estimate? { Estimate.combine(integer[p], complement[p]) }
}
