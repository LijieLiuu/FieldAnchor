import CoreGraphics
import CryptoKit
import Foundation

/// Sparse disparity check on two Middlebury 2001 photographs.
/// D. Scharstein and R. Szeliski, "A Taxonomy and Evaluation of Dense
/// Two-Frame Stereo Correspondence Algorithms", IJCV 47, 2002.
/// https://vision.middlebury.edu/stereo/taxonomy-IJCV.pdf
/// https://vision.middlebury.edu/stereo/data/scenes2001/
/// Supply the eight files below, preserving the folders under
/// https://vision.middlebury.edu/stereo/data/scenes2001/data/
@main private enum Middlebury {
    private static let hashes = [
        "sawtooth/im2.ppm": "a6698d41e161df197910ead7debb4e0ff07899ab785e34805275e329994e74f8",
        "sawtooth/im6.ppm": "ab427b244b141b072470a67f3d5630cb8127337eb1f5b3625d5102deb7ae4950",
        "sawtooth/disp2.pgm": "1659b31fbdb75332499f6307bad0f7166014f197f41dab1caaeabc2cb9678129",
        "sawtooth/disp6.pgm": "695df8edd2d931dbeee535a0eee1840c8abf9b27a99d91d6fa415519c75279ca",
        "venus/im2.ppm": "fef870c1e2471fe5b3b2bac9ca71810e8503e1489e4203288a982b40355b9172",
        "venus/im6.ppm": "b2fca7b6f3aa7e1a34bc5eac2d99cbbc5dfc77ce531777b71153e2ed73290004",
        "venus/disp2.pgm": "7d7b78ba89b1a8b8973cfebd61f2ef35b5adec70b2fb50817c2bd66e06a10170",
        "venus/disp6.pgm": "2653baa45948fd57134b8c96512f2b150e02a0511ab2db6b468bae4ea6872a52"
    ]

    private enum Region: String, CaseIterable {
        case all, consistent, rightNearer = "right_nearer", uncertain, overSearch = "over_search"
    }

    static func main() {
        do {
            guard CommandLine.arguments.count == 2 else { throw CocoaError(.fileReadInvalidFileName) }
            let root = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
            let rows = try evaluate(root, "sawtooth", height: 380) + evaluate(root, "venus", height: 383)
            print("scene,region,stage,search_px,attempted,accepted,"
                + "bad_dx_gt1,mae_dx_px,p95_abs_dx_px,max_abs_dx_px,dy_gt1,mean_abs_dy_px,p95_abs_dy_px,max_abs_dy_px")
            print(rows.joined(separator: "\n"))
        } catch {
            FileHandle.standardError.write(Data("Middlebury check failed. \(error.localizedDescription)\n".utf8))
            exit(1)
        }
    }

    private static func evaluate(_ root: URL, _ scene: String, height h: Int) throws -> [String] {
        let w = 434, range = w / 25
        func pixels(_ file: String) throws -> Data {
            let path = "\(scene)/\(file)"
            let url = root.appendingPathComponent(path)
            let rgb = file.hasSuffix(".ppm")
            let header = Data("P\(rgb ? 6 : 5)\n\(w) \(h)\n255\n".utf8)
            let size = header.count + w * h * (rgb ? 3 : 1)
            let handle = try FileHandle(forReadingFrom: url)
            defer { try? handle.close() }
            let data = try handle.read(upToCount: size + 1) ?? Data()
            guard data.count == size,
                  SHA256.hash(data: data).map({ String(format: "%02x", $0) }).joined() == hashes[path],
                  data.starts(with: header) else {
                throw CocoaError(.fileReadCorruptFile, userInfo: [
                    NSLocalizedDescriptionKey: "Expected the unmodified Middlebury 2001 file \(path)."
                ])
            }
            return Data(data.dropFirst(header.count))
        }
        func image(_ file: String) throws -> CGImage {
            let data = try pixels(file)
            guard let provider = CGDataProvider(data: data as CFData),
                  let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
                  let image = CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 24,
                    bytesPerRow: 3 * w, space: colorSpace, bitmapInfo: [], provider: provider,
                    decode: nil, shouldInterpolate: false, intent: .defaultIntent)
            else { throw CocoaError(.fileReadCorruptFile) }
            return image
        }
        let left = try pixels("disp2.pgm"), right = try pixels("disp6.pgm")
        let result = try StereoInspection.matchCoverage(left: image("im2.ppm"), right: image("im6.ppm"))

        // Ground truth is in eighths of a pixel. Project using ground truth
        // alone. Both right samples bracketing a subpixel location must agree
        // within one pixel, or both be nearer by more than one pixel to mark
        // likely occlusion. Mixed boundaries remain uncertain.
        func disparity(_ p: CGPoint) -> Double { Double(left[Int(p.y) * w + Int(p.x)]) / 8 }
        func region(_ p: CGPoint) -> Region {
            let d = disparity(p)
            if d > Double(range) { return .overSearch }
            let x = Double(Int(p.x)) - d, row = Int(p.y) * w
            guard x >= 0, x <= Double(w - 1) else { return .uncertain }
            let a = Double(right[row + Int(floor(x))]) / 8 - d
            let b = Double(right[row + Int(ceil(x))]) / 8 - d
            if min(a, b) > 1 { return .rightNearer }
            return max(abs(a), abs(b)) <= 1 ? .consistent : .uncertain
        }

        let attempts = result.unmatched + result.matches.map(\.leftPoint)
        var rows: [String] = []
        for group in Region.allCases {
            func member(_ p: CGPoint) -> Bool { group == .all || region(p) == group }
            let count = attempts.filter(member).count
            let raw = result.matches.filter { member($0.leftPoint) }
            // Use only the camera-independent label checks. No metric depth.
            let eligible = raw.filter { $0.disparity > 1 && abs($0.verticalOffset) <= 1 }
            let retained = eligible.filter { !$0.ambiguous }
            for (stage, matches) in [("raw", raw), ("eligible", eligible), ("retained", retained)] {
                let dx = matches.map { abs($0.disparity - disparity($0.leftPoint)) }
                let dy = matches.map { abs($0.verticalOffset) }
                rows.append("\(scene),\(group.rawValue),\(stage),\(range),\(count),\(matches.count),"
                    + statistics(dx) + "," + statistics(dy))
            }
        }
        return rows
    }

    private static func statistics(_ values: [Double]) -> String {
        guard !values.isEmpty else { return "0,,," }
        let sorted = values.sorted()
        let mean = values.reduce(0, +) / Double(values.count)
        let p95 = sorted[(95 * sorted.count - 1) / 100]
        return String(format: "%d,%.4f,%.4f,%.4f", values.filter { $0 > 1 }.count, mean, p95, sorted.last!)
    }
}
