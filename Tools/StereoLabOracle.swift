import AVFoundation
import Foundation
import ImageIO
import simd

/// Independent observations on decoded RGB pixels. The two white pins are
/// segmented using a fixed intensity threshold and the two image halves,
/// without predicted positions or color labels from the pose model.
enum StereoLabOracle {
    typealias Point = SIMD2<Double>

    private struct Pin {
        var sum = Point.zero
        var count = 0
        mutating func record(_ x: Int, _ y: Int) {
            sum += Point(Double(x) + 0.5, Double(y) + 0.5)
            count += 1
        }
        func centroid() throws -> Point {
            guard (100...750).contains(count) else { throw LabError("Unexpected pin area of \(count) pixels.") }
            return sum / Double(count)
        }
    }

    private static func pixels(_ image: CGImage) throws -> Data {
        guard image.bitsPerPixel == 32, image.bitsPerComponent == 8, image.bytesPerRow >= 4 * image.width,
              let data = image.dataProvider?.data as Data?, data.count >= image.height * image.bytesPerRow
        else { throw LabError("Expected sRGB RGBA8 output.") }
        return data
    }

    private static func centers(_ image: CGImage) throws -> [Point] {
        let data = try pixels(image)
        var near = Pin(), far = Pin()
        data.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
            for y in 0..<image.height {
                let row = y * image.bytesPerRow
                for x in 0..<image.width {
                    let i = row + 4 * x
                    if bytes[i] > 230 && bytes[i + 1] > 230 && bytes[i + 2] > 230 && bytes[i + 3] > 230 {
                        if x < image.width / 2 { near.record(x, y) } else { far.record(x, y) }
                    }
                }
            }
        }
        return try [near.centroid(), far.centroid()]
    }

    private static func project(_ dial: StereoLab.Dial, right: Bool) -> Point {
        let eye = (right ? 0.5 : -0.5) * StereoLab.separation
        let middle = Point(Double(StereoLab.width), Double(StereoLab.height)) * 0.5
        return middle + Point(dial.center.x - eye, dial.center.y) * (StereoLab.focal / dial.center.z)
    }

    private static func snapshot(_ image: CGImage, to url: URL) throws {
        guard let d = CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil) else {
            throw LabError("Could not create reference PNG.")
        }
        CGImageDestinationAddImage(d, image, nil)
        guard CGImageDestinationFinalize(d) else { throw LabError("Could not finish reference PNG.") }
    }

    private static func number(_ x: Double) -> String { String(format: "%.6f", x) }

    private struct Errors {
        var values: [Double] = []
        var rms: Double { sqrt(values.reduce(0) { $0 + $1 * $1 } / Double(values.count)) }
        var p95: Double { values.sorted()[(95 * values.count - 1) / 100] }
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
    private struct Estimate {
        let x: Double
        let y: Double
        let ambiguous: Bool
        static func combine(_ a: Estimate?, _ b: Estimate?) -> Estimate? {
            guard let a, let b else { return a ?? b }
            guard abs(a.x - b.x) <= 0.5, a.y == b.y else { return nil }
            return Estimate(x: (a.x + b.x) / 2, y: a.y, ambiguous: a.ambiguous || b.ambiguous)
        }
    }

    private struct Stats {
        var candidates = 0, good = 0, ambiguous = 0, empty = 0
        var x = Errors(), y = Errors()

        mutating func add(_ estimates: [Estimate], attempts: Int, truth: Double) {
            candidates += attempts
            empty += estimates.isEmpty ? 1 : 0
            for estimate in estimates {
                let dx = abs(estimate.x - truth), dy = abs(estimate.y)
                x.values.append(dx)
                y.values.append(dy)
                if dx <= 1 && dy <= 1 { good += 1 }
                if estimate.ambiguous { ambiguous += 1 }
            }
        }
        var row: String {
            "\(x.values.count),\(ambiguous),\(good),\(number(x.values.reduce(0,+))),\(number(y.values.reduce(0,+)))"
        }

        var csv: String {
            let errors = x.values.isEmpty ? ",," : [x.rms, x.p95, y.p95].map(number).joined(separator: ",")
            return "\(candidates),\(x.values.count),\(good),\(ambiguous),\(empty),\(errors)"
        }
    }

    static func measure(_ url: URL, folder: URL) async throws {
        let file = ScopedFile(url)
        let movie = try await ExternalStereoMovie.open(file)
        guard movie.timestamps == StereoLab.times, movie.duration == StereoLab.end,
              movie.width == StereoLab.width, movie.height == StereoLab.height,
              movie.baselineMeters == StereoLab.separation,
              movie.horizontalFOVDegrees == Double(StereoLab.fov) / 1_000,
              movie.adjustment == Double(StereoLab.adjustment) / 10_000,
              let track = try await file.movieAsset?.loadTracks(withMediaType: .video).first,
              let groups = try await track.load(.formatDescriptions).first?.tagCollections,
              ExternalStereoMovie.Layout(groups)?.layerIDs == [0, 1]
        else { throw LabError("Readback changed the camera, layer mapping or exact presentation timeline.") }

        var native = Errors(), uniform = Errors(), pinX = Errors(), pinY = Errors()
        let grids = ["integer", "half", "combined"]
        var bins = Array(repeating: Array(repeating: Stats(), count: 6), count: grids.count)
        var csv = "index,pts_60000,interval_60000,dial,z_m,disparity_px,pin_left_x,pin_left_y,pin_right_x,pin_right_y,"
        csv += "left_error_px,right_error_px,uniform30_left_error_px,uniform30_right_error_px,"
        csv += "pin_dx_error_px,pin_dy_px,attempts"
        for prefix in ["", "half_", "combined_"] {
            for name in ["mutual", "ambiguous", "within_1px", "dx_abs_sum_px", "dy_abs_sum_px"] {
                csv += ",\(prefix)\(name)"
            }
        }
        csv += "\n"
        for (i, pts) in movie.timestamps.enumerated() {
            let end = i + 1 == movie.timestamps.count ? movie.duration : movie.timestamps[i + 1]
            let pair = try await movie.decode(i)
            guard pair.isExternal, pair.matches.allSatisfy({ $0.disparity == $0.disparity.rounded() })
            else { throw LabError("The phase study needs the integer external-movie matcher.") }
            let left = try centers(pair.left), right = try centers(pair.right)
            let half = try autoreleasepool {
                try StereoInspection.matchCoverage(left: pair.left, right: shifted(pair.right))
            }
            let basePoints = pair.matches.map(\.leftPoint) + pair.coverage.unmatched
            let distinct = Set(basePoints)
            guard basePoints.count == distinct.count, half.attemptedCount == distinct.count,
                  distinct == Set(half.matches.map(\.leftPoint) + half.unmatched) else {
                throw LabError("The two search grids received different left candidates.")
            }
            let integer = Dictionary(uniqueKeysWithValues: pair.matches.map {
                ($0.leftPoint, Estimate(x: $0.disparity, y: $0.verticalOffset, ambiguous: $0.ambiguous))
            })
            let complement = Dictionary(uniqueKeysWithValues: half.matches.map {
                ($0.leftPoint, Estimate(x: $0.disparity - 0.5, y: $0.verticalOffset, ambiguous: $0.ambiguous))
            })
            if [0, 33, 120, 180].contains(i) {
                try snapshot(pair.left, to: folder.appendingPathComponent("left-\(i).png"))
                try snapshot(pair.right, to: folder.appendingPathComponent("right-\(i).png"))
            }
            let dials = [true, false].map { StereoLab.Dial(near: $0, seconds: pts.seconds) }
            // Both full discs must remain separated in both views.
            for eye in [true, false] {
                let radii = dials.map { $0.radius * StereoLab.focal / $0.center.z }
                guard project(dials[0], right: eye).x + radii[0] < project(dials[1], right: eye).x - radii[1]
                else { throw LabError("The dial silhouettes overlap at pair \(i).") }
            }
            for (j, dial) in dials.enumerated() {
                let nominal = StereoLab.Dial(near: j == 0, seconds: Double(i) / 30)
                let l = project(dial, right: false), r = project(dial, right: true)
                let disparity = StereoLab.focal * StereoLab.separation / dial.center.z
                let observed = left[j] - right[j]
                guard observed.x > 0 else { throw LabError("Eye order failed at pair \(i).") }
                let a = distance(left[j], l), b = distance(right[j], r)
                let c = distance(left[j], project(nominal, right: false))
                let d = distance(right[j], project(nominal, right: true))
                native.values += [a, b]
                uniform.values += [c, d]
                pinX.values.append(abs(observed.x - disparity))
                pinY.values.append(abs(observed.y))

                // A fixed erosion covers the full diagonal radius of an 11×11
                // patch. Select by left candidates alone so an erroneous right
                // endpoint cannot hide itself by falling outside the mask.
                let radius = 0.84 * dial.radius * StereoLab.focal / dial.center.z - 9
                func inside(_ p: CGPoint) -> Bool { distance(Point(p.x, p.y), l) <= radius }
                let points = basePoints.filter(inside)
                let estimates = [
                    points.compactMap { integer[$0] },
                    points.compactMap { complement[$0] },
                    points.compactMap { Estimate.combine(integer[$0], complement[$0]) }
                ]
                // Bins use distance from the closest whole pixel. The final
                // interval includes exactly 0.5. Index 5 pools all candidates.
                let bin = min(4, Int(abs(disparity - disparity.rounded()) * 10))
                var rows: [String] = []
                for k in grids.indices {
                    var local = Stats()
                    local.add(estimates[k], attempts: points.count, truth: disparity)
                    rows.append(local.row)
                    bins[k][bin].add(estimates[k], attempts: points.count, truth: disparity)
                    bins[k][5].add(estimates[k], attempts: points.count, truth: disparity)
                }
                let tick = pts.convertScale(StereoLab.scale, method: .default).value
                let step = (end - pts).convertScale(StereoLab.scale, method: .default).value
                let name = j == 0 ? "lunar" : "solar"
                csv += "\(i),\(tick),\(step),\(name),"
                let columns = [dial.center.z, disparity, left[j].x, left[j].y, right[j].x, right[j].y, a, b, c, d,
                               observed.x - disparity, observed.y]
                csv += columns.map(number).joined(separator: ",")
                csv += ",\(points.count),\(rows.joined(separator: ","))\n"
            }
        }

        var phase = "grid,fraction_low,fraction_high,candidates,accepted,within_1px,ambiguous,empty_dials,dx_rms_px,dx_p95_px,dy_p95_px\n"
        for (k, name) in grids.enumerated() {
            for b in 0...5 {
                let limits = b == 5 ? "0.0,0.5" : "0.\(b),0.\(b+1)"
                phase += "\(name),\(limits),\(bins[k][b].csv)\n"
            }
        }
        try phase.write(to: folder.appendingPathComponent("phases.csv"), atomically: true, encoding: .utf8)
        try csv.write(to: folder.appendingPathComponent("calibration.csv"), atomically: true, encoding: .utf8)
        print("\(movie.timestamps.count) pairs, \(native.values.count) center observations")
        print("Pin position RMS   native \(number(native.rms)) px   uniform 30 Hz \(number(uniform.rms)) px")
        print("Pin absolute residual P95   horizontal \(number(pinX.p95)) px   vertical \(number(pinY.p95)) px")
        for (k, name) in grids.enumerated() {
            let stats = bins[k][5]
            guard !stats.x.values.isEmpty else { throw LabError("No \(name) matches on the dial faces.") }
            print("\(name)   \(stats.x.values.count) / \(stats.candidates) accepted   \(stats.good) within 1 px per axis" +
                  "   \(stats.ambiguous) ambiguous   empty dial observations \(stats.empty)   P95 |Δx| \(number(stats.x.p95)) px")
        }
        guard native.values.allSatisfy({ $0 < 1 }), pinX.p95 < 1, pinY.p95 < 1 else {
            throw LabError("Check pin locations, encoded timestamps and camera tags.")
        }
    }
}
