import CoreGraphics
import CryptoKit
import Foundation
import ImageIO

/// Sparse photographic counterexample search. See PHASE_VALIDATION.md for source,
/// preprocessing and scoring. All input variants use the movie lab's exact estimator.
@main private enum PhaseChallenge {
    struct Scene {
        let name: String
        let year: Int
        let width: Int
        let height: Int
        var scale: Int { year == 2014 ? 3 : 1 }
        var w: Int { width / scale }
        var h: Int { height / scale }
        init(_ name: String, _ year: Int, _ width: Int, _ height: Int) {
            self.name = name
            self.year = year
            self.width = width
            self.height = height
        }
    }

    /// Only these exact files are supported. Validate size and hash before decoding.
    struct Inputs {
        let scene: Scene
        let root: URL
        let checksums: Set<String>

        func read(_ file: String) throws -> Data {
            let path = "\(scene.name)/\(file)"
            let handle = try FileHandle(forReadingFrom: root.appendingPathComponent(path))
            defer { try? handle.close() }
            let bytes = try handle.read(upToCount: 25_000_001) ?? Data()
            let digest = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
            guard bytes.count <= 25_000_000, checksums.contains("\(digest)  \(path)") else {
                throw LabError("Expected the unmodified Middlebury file \(path).")
            }
            return bytes
        }

        func pixels(_ file: String, channels: Int) throws -> Data {
            let bytes = try read(file)
            let w = scene.width, h = scene.height
            if file.hasSuffix(".png") {
                let alpha = channels == 4 ? CGImageAlphaInfo.noneSkipLast : .none
                guard let src = CGImageSourceCreateWithData(bytes as CFData, nil),
                      let img = CGImageSourceCreateImageAtIndex(src, 0, nil),
                      img.width == w, img.height == h, img.bitsPerComponent == 8,
                      img.bitmapInfo.rawValue == alpha.rawValue, img.bitsPerPixel == 8 * channels,
                      img.bytesPerRow == w * channels, let raw = img.dataProvider?.data as Data?,
                      raw.count == w * h * channels else { throw LabError("Unexpected PNG layout in \(file).") }
                return raw
            }
            let format = file.hasSuffix(".pfm") ? ("Pf", "-0.003922") : (channels == 1 ? "P5" : "P6", "255")
            let header = Data("\(format.0)\n\(w) \(h)\n\(format.1)\n".utf8)
            guard bytes.starts(with: header), bytes.count == header.count + w * h * channels
            else { throw LabError("Unexpected image layout in \(file).") }
            return Data(bytes.dropFirst(header.count))
        }

        /// Integer 3x3 RGB box reduction on 2014 scenes. Positive tx moves
        /// the right raster right, with black fill and no wrap.
        func image(_ file: String, tx: Int = 0) throws -> CGImage {
            let stride = scene.year == 2001 ? 3 : 4
            let bytes = try pixels(file, channels: stride)
            let w = scene.w, h = scene.h, k = scene.scale
            var output = Data(count: w * h * 4)
            bytes.withUnsafeBytes { (src: UnsafeRawBufferPointer) in
                output.withUnsafeMutableBytes { (dst: UnsafeMutableRawBufferPointer) in
                    for y in 0..<h {
                        for x in 0..<w {
                            let to = (y * w + x) * 4
                            dst[to + 3] = 255
                            guard x >= tx else { continue }
                            let base = (y * scene.width + x - tx) * k * stride
                            for c in 0..<3 {
                                var sum = 0
                                for v in 0..<k {
                                    for u in 0..<k {
                                        sum += Int(src[base + (v * scene.width + u) * stride + c])
                                    }
                                }
                                dst[to + c] = UInt8((sum + k * k / 2) / (k * k))
                            }
                        }
                    }
                }
            }
            guard let provider = CGDataProvider(data: output as CFData),
                  let space = CGColorSpace(name: CGColorSpace.sRGB),
                  let img = CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32,
                    bytesPerRow: w * 4, space: space, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                    provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
            else { throw LabError("Could not construct \(file).") }
            return img
        }

        func truth(_ file: String) throws -> [Double] {
            if scene.year != 2014 {
                let unit = scene.year == 2001 ? 8.0 : 4.0
                return try pixels(file, channels: 1).map { $0 == 0 ? .nan : Double($0) / unit }
            }
            // Little-endian PFM, rows bottom-up. Magnitude of scale field
            // is ignored per Middlebury. Sample the center of each 3x3 cell.
            return try pixels(file, channels: 4).withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
                (0..<(scene.w * scene.h)).map { i in
                    let x = (i % scene.w) * 3 + 1, y = (i / scene.w) * 3 + 1
                    let index = (scene.height - 1 - y) * scene.width + x
                    let bits = raw.loadUnaligned(fromByteOffset: index * 4, as: UInt32.self)
                    let value = Float(bitPattern: UInt32(littleEndian: bits))
                    return value.isFinite ? Double(value) / 3 : .nan
                }
            }
        }

        func run(photometric: Bool) throws -> [String] {
            let modern = scene.year == 2014
            let ext = scene.year == 2001 ? "ppm" : "png"
            let map = scene.year == 2001 ? "pgm" : modern ? "pfm" : "png"
            let a = modern ? 0 : 2, b = modern ? 1 : 6
            let left = try image("im\(a).\(ext)")
            let dl = try truth("disp\(a).\(map)"), dr = try truth("disp\(b).\(map)")
            var trials = [("plain", 0, "im\(b).\(ext)")]
            if scene.year == 2003 { trials.append(("center", 32, "im6.png")) }
            if modern {
                let calib = String(decoding: try read("calib.txt"), as: UTF8.self).split(separator: "\n")
                guard let line = calib.first(where: { $0.hasPrefix("ndisp=") }),
                      let ndisp = Int(line.dropFirst(6)) else { throw LabError("Missing ndisp.") }
                let tx = Int((Double(ndisp) / 6).rounded())
                trials.append(("center", tx, "im1.png"))
                if ["Adirondack", "Motorcycle"].contains(scene.name) {
                    trials += [("exposure", tx, "im1E.png"), ("light", tx, "im1L.png")]
                }
            }
            var rows: [String] = []
            for (trial, tx, file) in trials {
                try autoreleasepool {
                    let right = try image(file, tx: tx)
                    let base = try StereoInspection.matchCoverage(left: left, right: right)
                    let phase = try StereoPhase(left: left, right: right, original: base)
                    var eligible = Set<CGPoint>(), withheld = Set<CGPoint>()
                    if photometric {
                        let matches = base.matches.filter {
                            $0.disparity > 1 && abs($0.verticalOffset) <= 1 && !$0.ambiguous
                        }
                        let flags = try StereoPhotometric.conflicts(matches, left: left, right: right)
                        for (point, flag) in zip(matches.map(\.leftPoint), flags) {
                            eligible.insert(point)
                            if flag { withheld.insert(point) }
                        }
                    }
                    let labels = photometric ? ["eligible", "photometric"] :
                        ["integer", "unambiguous_integer", "half", "combined", "agreement", "half_only"]
                    var results = Array(repeating: Score(), count: labels.count)
                    let w = scene.w
                    for p in phase.points {
                        let i = phase.integer[p], j = phase.complement[p], c = phase.combined(at: p)
                        let estimates: [StereoPhase.Estimate?]
                        if photometric {
                            let before = eligible.contains(p) ? i : nil
                            estimates = [before, withheld.contains(p) ? nil : before]
                        } else {
                            estimates = [i, i?.ambiguous == false ? i : nil, j, c,
                                         i != nil && j != nil ? c : nil, i == nil ? j : nil]
                        }
                        for n in estimates.indices where estimates[n] != nil { results[n].accepted += 1 }
                        let x = Int(p.x), y = Int(p.y), row = y * w
                        guard x >= 5, y >= 5, x < w - 5, y < scene.h - 5 else {
                            throw LabError("The scoring patch crosses the image boundary.")
                        }
                        let d = dl[row + x], rx = Double(x) - d
                        guard d.isFinite, rx >= 0, rx <= Double(w - 1) else { continue }
                        let near = dr[row + Int(floor(rx))] - d > 1 && dr[row + Int(ceil(rx))] - d > 1
                        let edge = (-5...5).contains { dy in
                            (-5...5).contains { dx in abs(dl[row + dy * w + x + dx] - d) > 1 }
                        }
                        for n in estimates.indices {
                            results[n].known += 1
                            guard let estimate = estimates[n] else { continue }
                            results[n].add(estimate, truth: d - Double(tx), nearer: near, edge: edge, range: w / 25)
                        }
                    }
                    let prefix = "\(scene.year),\(scene.name),\(trial),\(tx),\(w / 25),\(phase.points.count)"
                    for n in labels.indices { rows.append("\(prefix),\(labels[n]),\(results[n].csv)") }
                }
            }
            return rows
        }
    }

    struct Score {
        var accepted = 0, known = 0, bad = 0, badX = 0, badY = 0, rightNearer = 0
        var outside = 0, edges = 0, edgeBad = 0
        var errors: [Double] = []
        mutating func add(_ estimate: StereoPhase.Estimate, truth: Double, nearer: Bool, edge: Bool, range: Int) {
            let e = abs(estimate.x - truth), y = abs(estimate.y)
            errors.append(e)
            if abs(truth) > Double(range) { outside += 1 }
            if edge { edges += 1 }
            if nearer { rightNearer += 1 }
            if e > 1 { badX += 1 }
            if y > 1 { badY += 1 }
            if e > 1 || y > 1 || nearer {
                bad += 1
                if edge { edgeBad += 1 }
            }
        }
        var csv: String {
            let counts = [known, accepted, errors.count, bad, badX, badY, rightNearer, outside, edges, edgeBad]
                .map(String.init).joined(separator: ",")
            guard let peak = errors.max() else { return counts + ",,,," }
            let p95 = errors.sorted()[(95 * errors.count - 1) / 100], n = Double(errors.count)
            let rms = sqrt(errors.reduce(0) { $0 + $1 * $1 } / n)
            return counts + String(format: ",%.6f,%.6f,%.6f,%.6f", errors.reduce(0, +) / n, p95, rms, peak)
        }
    }

    static func main() {
        do {
            guard CommandLine.arguments.count == 3, ["--quick", "--full", "--photometric"].contains(CommandLine.arguments[2])
            else { throw LabError("Expected the data folder and --quick, --full or --photometric.") }
            let root = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
            let manifest = try String(contentsOfFile: "Tools/phase-checksums.txt", encoding: .utf8)
            let checksums = Set(manifest.split(separator: "\n").map(String.init))
            var scenes = [Scene("sawtooth", 2001, 434, 380), Scene("venus", 2001, 434, 383),
                          Scene("cones", 2003, 450, 375), Scene("teddy", 2003, 450, 375)]
            let photometric = CommandLine.arguments[2] == "--photometric"
            if CommandLine.arguments[2] != "--quick" {
                scenes += [Scene("Adirondack", 2014, 2880, 1988), Scene("Motorcycle", 2014, 2964, 2000),
                           Scene("Jadeplant", 2014, 2632, 1988), Scene("Piano", 2014, 2820, 1920)]
            }
            if photometric {
                scenes += [Scene("Playroom", 2014, 2800, 1908), Scene("Pipes", 2014, 2960, 1924),
                           Scene("Recycle", 2014, 2864, 1924), Scene("Shelves", 2014, 2952, 2000)]
            }
            var rows: [String] = []
            for scene in scenes {
                rows += try autoreleasepool {
                    try Inputs(scene: scene, root: root, checksums: checksums).run(photometric: photometric)
                }
            }
            print("year,scene,trial,right_shift_px,integer_radius_px,attempted,method,known,accepted,scored,"
                + "flagged,bad_dx,bad_dy,right_nearer,over_integer_range,on_edge,flagged_edge,"
                + "mae_dx_px,p95_abs_dx_px,rms_dx_px,max_abs_dx_px")
            print(rows.joined(separator: "\n"))
        } catch {
            FileHandle.standardError.write(Data("Phase challenge failed. \(error.localizedDescription)\n".utf8))
            exit(1)
        }
    }
}
