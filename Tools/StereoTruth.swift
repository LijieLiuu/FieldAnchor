import CoreGraphics
import Foundation

/// Known integer transfer on two synthetic, fronto-parallel planes. Both eyes
/// sample one texture in left-camera coordinates. The foreground masks a strip
/// of the far plane in the right view. No encoder or camera metadata is needed
/// to produce the correspondence truth.
enum StereoTruth {
    private enum Pattern: String, CaseIterable {
        case distinct, noisy, repeated, shading, vertical3, vertical4
        var dy: Int { self == .vertical3 ? 3 : self == .vertical4 ? 4 : 0 }
    }

    static func run() throws {
        print("scene,width,seed,far_dx,near_dx,dy,attempted,occluded,accepted,exact,wrong_visible,false_occluded,depth_labels,labels_on_false_pairs,labels_on_occluded,wrong_depth_labels")
        for width in [320, 640, 1280, 1920] {
            for seed in [7, 113, 239] {
                var reference: Set<CGPoint>?
                for pattern in Pattern.allCases {
                    let attempted = try evaluate(pattern, width: width, seed: seed)
                    if pattern == .distinct { reference = attempted }
                    if pattern != .repeated && pattern != .shading { precondition(attempted == reference) }
                }
            }
        }
    }

    private static func evaluate(_ scene: Pattern, width w: Int, seed: Int) throws -> Set<CGPoint> {
        let h = w * 9 / 16
        let far = w / 320 * 3, near = 2 * far
        let stride = w + near
        var state = UInt64(seed)
        func sample() -> UInt8 {
            state = state &* 6_364_136_223_846_793_005 &+ 1
            return UInt8(state >> 56)
        }
        // Append border rows only after filling both planes. Varying dy changes
        // the right eye without moving the left-eye candidates or the RNG stream.
        var background = (0..<(stride * h)).map { _ in sample() }
        var foreground = background.map { _ in sample() }
        for _ in 0..<(stride * 4) { background.append(sample()); foreground.append(sample()) }
        func inFront(_ x: Int, _ y: Int) -> Bool {
            (w / 3..<2 * w / 3).contains(x) && (h / 4..<3 * h / 4).contains(y)
        }
        func eye(right: Bool) throws -> CGImage {
            var pixels = [UInt8]()
            pixels.reserveCapacity(w * h)
            for row in 0..<h {
                let y = right ? row + scene.dy : row
                for col in 0..<w {
                    let front = inFront(col + (right ? near : 0), y)
                    var x = col + (right ? (front ? near : far) : 0)
                    // An adversarial motif repeats every far-disparity pixels.
                    // The right eye is four gray levels brighter. A neighboring
                    // copy can beat the correct correspondence in both directions.
                    let band = (x / far) % 16
                    if scene == .repeated { x %= 13 }
                    if scene == .shading { x %= far }
                    let index = y * stride + x
                    let value = front ? foreground[index] : background[index]
                    if scene == .shading {
                        pixels.append(value / 2 + UInt8(band * 4) + (right ? 4 : 0))
                    } else if right && scene == .noisy {
                        pixels.append(UInt8(clamping: Int(value) + (Int(sample()) % 25) - 12))
                    } else {
                        pixels.append(value)
                    }
                }
            }
            guard let provider = CGDataProvider(data: Data(pixels) as CFData),
                  let result = CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 8,
                    bytesPerRow: w, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: [], provider: provider,
                    decode: nil, shouldInterpolate: false, intent: .defaultIntent)
            else { throw StereoInspection.Problem.decode }
            return result
        }
        let left = try eye(right: false), right = try eye(right: true)
        let result = try StereoInspection.matchCoverage(left: left, right: right)
        // Only the *label* check uses the application's camera envelope.
        let rig = StageCamera(focus: .zero, distance: 1)
        let inspection = StereoInspection(left: left, right: right, coverage: result,
            focalPixels: Double(rig.projection(in: CGSize(width: w, height: h)).focal),
            baselineMeters: Double(StageCamera.baselineMeters), adjustment: Double(rig.disparityAdjustment) / 10_000)

        // Push a left pixel center to the other image, independently of
        // the match. Test visibility at that location against the front plane.
        func expected(_ pixel: CGPoint) -> CGPoint? {
            let x = Int(pixel.x), y = Int(pixel.y)
            let front = inFront(x, y)
            let rx = x - (front ? near : far), ry = y - scene.dy
            guard rx >= 0, ry >= 0, front || !inFront(rx + near, y) else { return nil }
            return CGPoint(x: Double(rx) + 0.5, y: Double(ry) + 0.5)
        }
        var wrongVisible = 0, falseOccluded = 0, exact = 0, labels = 0, wrongLabels = 0
        var labelsOnFalse = 0, labelsOnOccluded = 0
        let focal = 0.5 * Double(w) / tan(27.0 * .pi / 180.0)
        for match in result.matches {
            let truth = expected(match.leftPoint)
            let correct = truth == match.rightPoint
            if correct { exact += 1 }
            else if truth == nil { falseOccluded += 1 }
            else { wrongVisible += 1 }
            if let depth = inspection.estimatedDepth(for: match) {
                labels += 1
                if !correct { labelsOnFalse += 1 }
                if truth == nil { labelsOnOccluded += 1 }
                // Even a left-only point lies on a known plane. Its distance
                // is independent of the returned match and the inspector rig.
                let x = Int(match.leftPoint.x), y = Int(match.leftPoint.y)
                let distance = 0.012 * focal / Double(inFront(x, y) ? near : far)
                if abs(depth - distance) > 1e-6 {
                    precondition(!correct)
                    wrongLabels += 1
                }
            }
        }
        let occluded = falseOccluded + result.unmatched.filter { expected($0) == nil }.count
        let attempted = result.attemptedCount
        let accepted = result.matches.count
        precondition(accepted == exact + wrongVisible + falseOccluded && exact <= attempted - occluded)
        if scene == .vertical4 { precondition(exact == 0) }
        if scene == .distinct { precondition(exact > attempted / 2 && labels > attempted / 2 && wrongLabels == 0) }
        print("\(scene.rawValue),\(w),\(seed),\(far),\(near),\(scene.dy),\(attempted),\(occluded),"
            + "\(accepted),\(exact),\(wrongVisible),\(falseOccluded),\(labels),\(labelsOnFalse),\(labelsOnOccluded),\(wrongLabels)")
        let candidates = Set(result.unmatched + result.matches.map(\.leftPoint))
        precondition(candidates.count == attempted)
        return candidates
    }
}
