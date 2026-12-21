import CoreGraphics
import Foundation

/// Known integer transfer on two synthetic, fronto-parallel planes. Both eyes
/// sample one texture in left-camera coordinates. The foreground masks a strip
/// of the far plane in the right view. No encoder or camera metadata is needed
/// to produce the correspondence truth.
enum StereoTruth {
    private enum Pattern: String, CaseIterable {
        case distinct, noisy, repeated, shading, vertical3, vertical4
        case woven, gain, unique, diagonal, sensor, exposure
        var staggered: Bool { self == .woven || self == .gain || self == .sensor }
        var usesAlternateSeeds: Bool { staggered || self == .unique || self == .diagonal }
        var dy: Int { self == .vertical3 ? 3 : self == .vertical4 ? 4 : 0 }
    }

    enum Study: String { case original, transfer }

    static func run(study: Study? = nil) throws {
        if study == nil {
            print("scene,width,seed,far_dx,near_dx,dy,attempted,occluded,accepted,exact,wrong_visible,false_occluded,depth_labels,labels_on_false_pairs,labels_on_occluded,wrong_depth_labels,initial_depth_labels,initial_wrong_depth_labels")
        }
        let extra = study == .transfer
        let widths = extra ? [320, 640, 960, 1280, 1600, 1920] : [320, 640, 1280, 1920]
        let seeds = extra ? [201239, 489111, 832001] : [7, 113, 239]
        let alternate = extra ? [900071, 900073, 900089] : [827, 1369, 2917]
        let exposureSeeds = extra ? 8130..<8142 : 7130..<7142
        for width in widths {
            for (seed, extraSeed) in zip(seeds, alternate) {
                var reference: Set<CGPoint>?
                for pattern in Pattern.allCases where pattern != .exposure {
                    let attempted = try evaluate(pattern, width: width, seed: pattern.usesAlternateSeeds ? extraSeed : seed, study: study)
                    if pattern == .distinct { reference = attempted }
                    if pattern == .noisy || pattern.dy != 0 { precondition(attempted == reference) }
                }
            }
            // Cross four exposure multipliers with three noise amplitudes
            // using new seeds and a nonrepeating foreground.
            for seed in exposureSeeds {
                _ = try evaluate(.exposure, width: width, seed: seed, study: study)
            }
        }
    }

    private static func evaluate(_ scene: Pattern, width w: Int, seed: Int, study: Study?) throws -> Set<CGPoint> {
        let h = w * 9 / 16
        let far = w / 320 * 3, near = 2 * far
        let stride = w + near
        let exposure = [0.91, 0.97, 1.03, 1.09][seed % 4]
        let noise = [1, 3, 5][seed % 3]
        let period = scene.staggered ? far * 2 / 3 : far
        let tile = max(3, far * 3 / 4)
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
                    let band = (x / period) % (scene.staggered ? 9 : 16)
                    // A one-row shear lets a wrong repetition fall just
                    // inside the vertical tolerance for displaying depth.
                    let textureRow = scene == .diagonal ? (y + h - x / far) % h : y
                    if scene.staggered {
                        x = (x + 3 * (y / 5) + y / 17) % period
                    }
                    // Far surface with uneven light. A separate foreground
                    // texture creates real, one-eye-only points near the edge.
                    let shading = 0.8 + 0.045 * Double((x / tile) % 10)
                    if scene == .exposure && !front { x = (x + y / 4) % tile }
                    if scene == .repeated { x %= 13 }
                    if scene == .shading || scene == .diagonal { x %= far }
                    let index = textureRow * stride + x
                    let value = front ? foreground[index] : background[index]
                    let level = 24 + Int(value) / 2
                    let jitter = (scene.staggered || scene == .unique) && (right || scene == .sensor)
                        ? Int(sample() % 5) - 2 : 0
                    switch scene {
                    case .shading, .diagonal:
                        pixels.append(value / 2 + UInt8(band * 4) + (right ? 4 : 0))
                    case .noisy where right:
                        pixels.append(UInt8(clamping: Int(value) + (Int(sample()) % 25) - 12))
                    case .woven:
                        pixels.append(UInt8(level + 7 * band + (right ? -7 : 0) + jitter))
                    case .exposure:
                        let factor = (front ? 1.0 : shading) * (right ? exposure : 1.0)
                        let delta = right ? Int(sample()) % (2 * noise + 1) - noise : 0
                        pixels.append(UInt8(Int((Double(level) * factor).rounded()) + delta))
                    case .gain, .sensor:
                        let gain = (70.0 + 5.0 * Double(band)) * (right ? 1.05 : 1.0)
                        pixels.append(UInt8(Int((Double(level) * gain / 100).rounded()) + jitter))
                    case .unique:
                        pixels.append(UInt8(level + (right ? 7 : 0) + jitter))
                    default:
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
        var labelsOnFalse = 0, labelsOnOccluded = 0, initialLabels = 0, initialWrong = 0
        let focal = 0.5 * Double(w) / tan(27.0 * .pi / 180.0)
        var incorrect = [Bool]()
        for match in result.matches {
            let truth = expected(match.leftPoint)
            let correct = truth == match.rightPoint
            if correct { exact += 1 }
            else if truth == nil { falseOccluded += 1 }
            else { wrongVisible += 1 }
            // Even a left-only point lies on a known plane. Its distance
            // is independent of the returned match and the inspector rig.
            let x = Int(match.leftPoint.x), y = Int(match.leftPoint.y)
            let distance = 0.012 * focal / Double(inFront(x, y) ? near : far)
            let original = StereoInspection.Match(leftPoint: match.leftPoint, rightPoint: match.rightPoint)
            if let depth = inspection.estimatedDepth(for: original) {
                initialLabels += 1
                if abs(depth - distance) > 1e-6 { initialWrong += 1 }
            }
            if let depth = inspection.estimatedDepth(for: match) {
                if study != nil { incorrect.append(abs(depth - distance) > 1e-6) }
                labels += 1
                if !correct { labelsOnFalse += 1 }
                if truth == nil { labelsOnOccluded += 1 }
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
        precondition(labels <= initialLabels && wrongLabels <= initialWrong)
        if scene.dy != 0 { precondition(labels == 0) }
        if scene == .vertical4 { precondition(exact == 0) }
        if scene == .distinct || scene == .unique || scene == .noisy {
            precondition(exact > attempted / 2 && labels > attempted / 2 && wrongLabels == 0)
        }
        if scene == .sensor { precondition(wrongLabels == 0) }
        if scene == .shading || scene == .diagonal {
            precondition(initialWrong > 0 && wrongLabels < initialWrong)
            precondition(labels - wrongLabels == initialLabels - initialWrong)
        }
        if let study {
            print(try StereoPhotometric.row(inspection, set: study.rawValue, scene: scene.rawValue,
                id: String(seed), incorrect: incorrect))
        } else {
            print("\(scene.rawValue),\(w),\(seed),\(far),\(near),\(scene.dy),\(attempted),\(occluded),"
                + "\(accepted),\(exact),\(wrongVisible),\(falseOccluded),\(labels),\(labelsOnFalse),\(labelsOnOccluded),\(wrongLabels),\(initialLabels),\(initialWrong)")
        }
        let candidates = Set(result.unmatched + result.matches.map(\.leftPoint))
        precondition(candidates.count == attempted)
        return candidates
    }
}
