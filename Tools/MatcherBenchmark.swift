import CoreGraphics
import Foundation

/// Tools/matcher-benchmark.sh [even samples per method]. Encode once per scene.
/// matchCoverage includes grayscale conversion on shared decoded images.
/// analyze starts from the same HEIC bytes and includes validation and decode.
@main struct MatcherBenchmark {
    private enum Failure: String, Error {
        case mismatch = "The ordered matches or rejected points differ."
        case fixture = "Unexpected synthetic coverage. Check image decoding."
    }

    static func main() async {
        let args = CommandLine.arguments
        guard args.count <= 2, let samples = Int(args.count == 2 ? args[1] : "12"),
              (2...200).contains(samples), samples.isMultiple(of: 2) else {
            FileHandle.standardError.write(Data("Expected an even number of samples from 2 to 200.\n".utf8))
            exit(2)
        }
        var fixture = "setup"
        do {
            var rows = ["fixture,time_s,opacity,width_px,height_px,heic_bytes,operation,matches,attempted_patches,"
                        + "samples_per_method,a960b7f_median_ms,current_median_ms"]
            let scenes: [(TrackingScenario, Double)] = [
                (.hiddenStop, 1.625), (.phoneLift, 3.5), (.delayedSlide, 4.5),
                (.hiddenMotion, 2.5), (.steadyOrbit, 3), (.temporaryLoss, 4.15)
            ]
            for (scene, time) in scenes {
                fixture = scene.rawValue
                let replay = PreparedReplay(try scene.makeTake())
                let opacity = replay.sample(at: time).state.opacity(lossDuration: replay.parameters.temporaryLossDuration)
                let data = try await SpatialPhoto.encode(replay, at: time, width: 1920)
                let decoded = try await ScalarStereoInspection.analyze(data)
                guard scene != .hiddenStop || decoded.attemptedCount > 0 else { throw Failure.fixture }
                let label = "\(fixture),\(time),\(opacity),1920,1080,\(data.count)"
                for input in [nil, data] as [Data?] {
                    rows.append(try await measure(label, decoded.left, decoded.right, input, samples))
                }
            }
            for width in [640, 1920] {
                for ties in [false, true] {
                    fixture = ties ? "exhaustiveTies" : "shiftedTexture"
                    let (left, right, rejected) = try stress(width: width, ties: ties)
                    let label = "\(fixture),,,\(width),\(left.height),"
                    rows.append(try await measure(label, left, right, nil, samples, rejected: rejected))
                }
            }
            print(rows.joined(separator: "\n"))
        } catch {
            let detail = (error as? Failure)?.rawValue ?? error.localizedDescription
            FileHandle.standardError.write(Data("Matcher benchmark failed for \(fixture). \(detail)\n".utf8))
            exit(1)
        }
    }

    private static func measure(_ label: String, _ left: CGImage, _ right: CGImage, _ data: Data?,
                                _ samples: Int, rejected: [CGPoint]? = nil) async throws -> String {
        func scalar() async throws -> ScalarStereoInspection.Coverage {
            if let data { return try await ScalarStereoInspection.analyze(data).coverage }
            return try ScalarStereoInspection.matchCoverage(left: left, right: right)
        }
        func current() async throws -> StereoInspection.Coverage {
            if let data { return try await StereoInspection.analyze(data).coverage }
            return try StereoInspection.matchCoverage(left: left, right: right)
        }

        let expected = try await scalar()
        func check(_ result: StereoInspection.Coverage) throws {
            guard expected.unmatched == result.unmatched, expected.matches.count == result.matches.count,
                  zip(expected.matches, result.matches).allSatisfy({
                      $0.leftPoint == $1.leftPoint && $0.rightPoint == $1.rightPoint
                  }) else { throw Failure.mismatch }
        }
        try check(await current())
        if let rejected {
            let tiles = left.width == 640 ? 1050 : 1025
            guard expected.attemptedCount == tiles, expected.unmatched == rejected,
                  expected.matches.allSatisfy({ $0.disparity == 10 && $0.verticalOffset == 1 })
            else { throw Failure.fixture }
        }

        // Warm-up above. Every ABBA block adds two measured calls per method.
        // Compare every result outside the interval, including all rejected points.
        var oldTimes: [UInt64] = [], newTimes: [UInt64] = []
        for _ in 0..<(samples / 2) {
            for old in [true, false, false, true] {
                let start = DispatchTime.now().uptimeNanoseconds
                if old {
                    let result = try await scalar()
                    oldTimes.append(DispatchTime.now().uptimeNanoseconds - start)
                    guard expected.matches == result.matches, expected.unmatched == result.unmatched
                    else { throw Failure.mismatch }
                } else {
                    let result = try await current()
                    newTimes.append(DispatchTime.now().uptimeNanoseconds - start)
                    try check(result)
                }
            }
        }
        func medianMS(_ times: [UInt64]) -> String {
            let sorted = times.sorted(), middle = times.count / 2
            return String(Double(sorted[middle - 1] + sorted[middle]) / 2e6)
        }
        let operation = data == nil ? "matchCoverage" : "analyze"
        return [label, operation, String(expected.matches.count), String(expected.attemptedCount),
                String(samples), medianMS(oldTimes), medianMS(newTimes)].joined(separator: ",")
    }

    private static func stress(width w: Int, ties: Bool) throws -> (CGImage, CGImage, [CGPoint]) {
        let h = w * 9 / 16
        var a = [UInt8](repeating: 0, count: w * h), b = a
        var rejected: [CGPoint] = []
        if ties {
            // Two orthogonal Sobel impulses select a single center per tile.
            // A black target ties every offset above the 121-point margin.
            // The nonzero last pixel forces all 11 rows of every forward search.
            let tile = max(8, w / 44, h / 25), mx = 5 + w / 25, my = 8
            for y in stride(from: my, to: h - my, by: tile) {
                for x in stride(from: mx, to: w - mx, by: tile) {
                    let i = (y + 3) * w + x + 3
                    rejected.append(CGPoint(x: Double(x) + 3.5, y: Double(y) + 3.5))
                    a[i - 3 * w - 2] = 240
                    a[i + 4 * w + 3] = 240
                    a[i + 5 * w + 5] = 12
                }
            }
        } else {
            var seed: UInt64 = 19_384_782
            for i in a.indices {
                seed = seed &* 6_364_136_223_846_793_005 &+ 1
                a[i] = UInt8(truncatingIfNeeded: seed >> 32)
            }
            for i in b.indices { b[i] = a[((i / w + 1) % h) * w + (i % w + 10) % w] }
        }
        func image(_ pixels: [UInt8]) throws -> CGImage {
            guard let provider = CGDataProvider(data: Data(pixels) as CFData),
                  let image = CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 8, bytesPerRow: w,
                                      space: CGColorSpaceCreateDeviceGray(), bitmapInfo: [], provider: provider,
                                      decode: nil, shouldInterpolate: false, intent: .defaultIntent)
            else { throw Failure.fixture }
            return image
        }
        return try (image(a), image(b), rejected)
    }
}
