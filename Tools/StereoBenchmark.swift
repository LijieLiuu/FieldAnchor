import CoreGraphics
import Foundation

/// Run with bash Tools/stereo-benchmark.sh > stereo.csv on a Mac with a HEIC encoder.
/// The fixed sample set is independent of the app's cue points. Fade samples
/// deliberately include pictures with too little texture for reliable matches.
@main struct StereoBenchmark {
    private static let columns = [
        "scenario", "sample", "time_s", "width_px", "tracking", "outcome",
        "bytes", "encode_ms", "inspect_ms", "luma_psnr_db", "matches",
        "median_dx_px", "center_dx_px", "median_minus_center_px", "center_reprojection_px",
        "p95_abs_dy_px", "max_abs_dy_px", "over_1px_dy", "nonpositive_dx", "over_window_dx",
        "min_dx_px", "max_dx_px", "bright_pixels", "bright_luma_psnr_db",
        "attempted_patches", "unmatched_patches", "vertical_search_radius_px",
        "ambiguous_matches", "depth_labels"
    ]

    static func main() async {
        var sampleName = "setup"
        do {
            let args = Array(CommandLine.arguments.dropFirst())
            if args == ["--truth"] { try StereoTruth.run(); return }
            if args == ["--photometric"] {
                print(StereoPhotometric.header)
                try StereoTruth.run(study: .original)
                try StereoTruth.run(study: .transfer)
                return
            }
            let study = args == ["--photometric-heic"]
            guard args.isEmpty || study else {
                FileHandle.standardError.write(Data("Usage: bash Tools/stereo-benchmark.sh [--truth | --photometric | --photometric-heic]\n".utf8))
                exit(64)
            }
            print(study ? StereoPhotometric.header : columns.joined(separator: ","))
            for scenario in TrackingScenario.allCases {
                let replay = PreparedReplay(try scenario.makeTake())
                let samples = [0.0, 0.39, 0.73, 1.0].map { $0 * replay.duration }
                var times = samples.map { ($0, "fixed") }
                for cue in scenario.cues where !samples.contains(cue.time) { times.append((cue.time, "cue")) }
                if let lost = replay.take.frames.first(where: { replay.sample(at: $0.seconds).state.trackingState == .lost }) {
                    times.append((lost.seconds - 0.05, "fade"))
                }
                // The final microsecond of a fade still has a positive
                // floating-point alpha, but would export an empty scene.
                if scenario == .hiddenStop { times.append((4.216666, "tail")) }
                for (time, sample) in times {
                    // Use the same microsecond grid as the take file.
                    let frame = replay.sample(at: (time * 1e6).rounded() / 1e6)
                    for width in [1920, 640, 320] {
                        var row = [scenario.rawValue, sample, String(frame.time), String(width),
                                   frame.state.trackingState.rawValue]
                        sampleName = row.joined(separator: " ")
                        if study {
                            let opacity = frame.state.opacity(lossDuration: replay.parameters.temporaryLossDuration)
                            guard SpatialPhoto.visibilityProblem(opacity: opacity) == nil else { continue }
                            let encoded = try await SpatialPhoto.encode(replay, at: frame.time, width: width)
                            let pair = try await StereoInspection.analyze(encoded)
                            print(try StereoPhotometric.row(pair, set: "heic", scene: scenario.rawValue, id: String(frame.time)))
                            continue
                        }
                        row += try await measure(replay, frame, width: width)
                        precondition(row.count == columns.count)
                        print(row.joined(separator: ","))
                    }
                }
            }
        } catch {
            let message = "Stereo benchmark failed for \(sampleName). \(error.localizedDescription)\n"
            FileHandle.standardError.write(Data(message.utf8))
            exit(1)
        }
    }

    private static func measure(_ replay: PreparedReplay, _ frame: ReplayFrame, width: Int) async throws -> [String] {
        let opacity = frame.state.opacity(lossDuration: replay.parameters.temporaryLossDuration)
        let refusal = SpatialPhoto.visibilityProblem(opacity: opacity)
        let start = DispatchTime.now().uptimeNanoseconds
        let data: Data
        do {
            data = try await SpatialPhoto.encode(replay, at: frame.time, width: width)
        } catch let problem as SpatialPhoto.Problem where problem == refusal {
            // Expected refusal. Leave every image metric blank, including the match count.
            return [problem == .pose ? "no_pose" : "too_faint"] + Array(repeating: "", count: columns.count - 6)
        }
        if let refusal { throw refusal }
        let encoded = DispatchTime.now().uptimeNanoseconds
        let pair = try await StereoInspection.analyze(data)
        let analyzed = DispatchTime.now().uptimeNanoseconds
        let camera = StageCamera(movie: replay, including: frame.time)
        let size = CGSize(width: width, height: width * 9 / 16)
        let left = camera.projection(in: size, eye: .left)
        let right = camera.projection(in: size, eye: .right)
        let center = frame.state.displayWorldTransform.transformPoint(frame.state.rawBoundingBoxCenter)
        let dx = pair.focalPixels * pair.baselineMeters / Double(left.depth(center))
        // Predict the right image point from the left one using the decoded
        // calibration. Apply disparity adjustment only during presentation.
        let a = left.point(center), b = right.point(center)
        let residual = hypot(a.x - dx - b.x, a.y - b.y)
        guard pair.left.width == width, abs(pair.focalPixels - Double(left.focal)) < 0.001,
              abs(pair.baselineMeters - Double(StageCamera.baselineMeters)) < 1e-6,
              pair.adjustment == Double(camera.disparityAdjustment) / 10_000,
              residual < 0.002 else { throw SpatialPhoto.Problem.calibration }

        let leftError = try squaredError(pair.left, eye: .left, camera: camera, frame: frame,
                                         parameters: replay.parameters)
        let rightError = try squaredError(pair.right, eye: .right, camera: camera, frame: frame,
                                          parameters: replay.parameters)
        func psnr(_ sum: Double, _ count: Int) -> String {
            count > 0 ? String(10 * log10(255 * 255 * Double(count) / sum)) : ""
        }
        let bright = leftError.count + rightError.count
        // The matcher searches signed shifts without calibration. Feature depths
        // vary, so the median minus center is only a consistency check.
        let median = pair.medianDisparity
        let shifts = pair.matches.map(\.disparity)
        let dy = pair.matches.map { Double(abs($0.leftPoint.y - $0.rightPoint.y)) }
        let nonpositive = shifts.filter { $0 <= 0 }.count
        // Allow one pixel for rounding at integer patch centers.
        let overWindow = shifts.filter { $0 > Double(width) * pair.adjustment + 1 }.count
        func value(_ metric: Double?) -> String { metric.map { String($0) } ?? "" }
        return [
            pair.matches.isEmpty ? "no_matches" : "matched", String(data.count),
            String(Double(encoded - start) / 1e6), String(Double(analyzed - encoded) / 1e6),
            psnr(leftError.all + rightError.all, 2 * width * pair.left.height),
            String(shifts.count), value(median), String(dx),
            value(median.map { $0 - dx }), String(residual),
            value(pair.verticalP95), value(dy.max()), String(dy.filter { $0 > 1 }.count),
            String(nonpositive), String(overWindow), value(shifts.min()), value(shifts.max()),
            String(bright), psnr(leftError.bright + rightError.bright, bright),
            String(pair.attemptedCount), String(pair.coverage.unmatched.count), String(StereoInspection.verticalSearchRadius),
            String(pair.matches.filter(\.ambiguous).count), String(pair.matches.compactMap(pair.estimatedDepth).count)
        ]
    }

    /// Compare decoded sRGB code values against fresh, uncompressed renderings
    /// for each eye. Also report source luma ≥ 128 separately so a large
    /// dark background cannot mask compression of the brightest strokes.
    private static func squaredError(_ image: CGImage, eye: StageCamera.Eye, camera: StageCamera,
                                     frame: ReplayFrame, parameters: StabilizerParameters)
        throws -> (all: Double, bright: Double, count: Int) {
        let w = image.width, h = image.height
        let size = CGSize(width: w, height: h)
        func surface() throws -> CGContext {
            guard let space = CGColorSpace(name: CGColorSpace.sRGB),
                  let context = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8,
                                          bytesPerRow: w * 4, space: space,
                                          bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
            else { throw SpatialPhoto.Problem.encoding }
            return context
        }
        let original = try surface(), decoded = try surface()
        original.translateBy(x: 0, y: size.height)
        original.scaleBy(x: 1, y: -1)
        StagePainter(original, size: size, camera: camera, eye: eye, frame: frame,
                     parameters: parameters, options: .init(showReference: false, showRaw: false)).draw()
        decoded.draw(image, in: CGRect(origin: .zero, size: size))
        return try withExtendedLifetime((original, decoded)) {
            guard let a = original.data?.assumingMemoryBound(to: UInt8.self),
                  let b = decoded.data?.assumingMemoryBound(to: UInt8.self) else { throw SpatialPhoto.Problem.encoding }
            var sum = 0.0, bright = 0.0, count = 0
            for i in stride(from: 0, to: w * h * 4, by: 4) {
                let source = 0.2126 * Double(a[i]) + 0.7152 * Double(a[i + 1]) + 0.0722 * Double(a[i + 2])
                let copy = 0.2126 * Double(b[i]) + 0.7152 * Double(b[i + 1]) + 0.0722 * Double(b[i + 2])
                let squared = (source - copy) * (source - copy)
                sum += squared
                if source >= 128 {
                    bright += squared
                    count += 1
                }
            }
            return (sum, bright, count)
        }
    }
}
