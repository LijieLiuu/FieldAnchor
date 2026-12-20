import CoreGraphics
import Foundation
import Testing
@testable import FieldAnchor

@Suite("Stereo patch arithmetic")
struct StereoKernelTests {
    private func image(_ pixels: [UInt8], _ width: Int) throws -> CGImage {
        let bytes = try #require(CGDataProvider(data: Data(pixels) as CFData))
        return try #require(CGImage(width: width, height: pixels.count / width, bitsPerComponent: 8,
                                    bitsPerPixel: 8, bytesPerRow: width, space: CGColorSpaceCreateDeviceGray(),
                                    bitmapInfo: [], provider: bytes, decode: nil, shouldInterpolate: false,
                                    intent: .defaultIntent))
    }

    @Test func strictStrengthThreshold() throws {
        // Eight independent 3x3 ramps in the first candidate's Sobel stencil.
        // A score of exactly 1,500 must not displace the initial threshold.
        let w = 64, h = 32, x = 7, y = 8
        for (score, xs, ys) in [
            (1499, [32, 32, 35, 45], [36, 45, 45, 45]),
            (1500, [32, 32, 34, 45], [41, 45, 45, 45]),
            (1501, [32, 32, 35, 44], [43, 45, 45, 45])
        ] {
            var pixels = [UInt8](repeating: 80, count: w * h)
            for i in 0..<8 {
                let cx = x + (i % 3 - 1) * 3, cy = y + (i / 3 - 1) * 3
                for dx in -1...1 {
                    for dy in -1...1 {
                        let value = i < 4 ? (dx + 1) * xs[i] / 2 : (dy + 1) * ys[i - 4] / 2
                        pixels[(cy + dy) * w + cx + dx] += UInt8(value)
                    }
                }
            }
            let input = try image(pixels, w)
            let result = try StereoInspection.matchCoverage(left: input, right: input)
            let point = CGPoint(x: 7.5, y: 8.5)
            let tested = result.matches.contains { $0.leftPoint == point } || result.unmatched.contains(point)
            #expect(tested == (score > 1500))
        }
    }

    @Test(arguments: [65, 75, 109, 191, 641, 1919])
    func shiftedTextureReachesPartialTiles(width w: Int) throws {
        let h = 53, shift = w / 25
        var state: UInt64 = 87
        let pixels = (0..<(w * h)).map { _ in
            state = state &* 6_364_136_223_846_793_005 &+ 1
            return UInt8(state >> 56)
        }
        // Both x and y reach the extreme search offset. The first patch
        // touches row zero, exercising unaligned loads at its left edge.
        var right = [UInt8](repeating: 0, count: pixels.count)
        for y in 0..<(h - 3) {
            for x in 0..<(w - shift) { right[y * w + x] = pixels[(y + 3) * w + x + shift] }
        }
        let result = try StereoInspection.matchCoverage(left: image(pixels, w), right: image(right, w))
        #expect(!result.matches.isEmpty)
        #expect(result.unmatched.isEmpty)
        #expect(result.matches.allSatisfy { $0.disparity == Double(shift) && $0.verticalOffset == 3 })
        let tile = max(8, w / 44, h / 25)
        let columns = (w - 2 * (5 + shift) + tile - 1) / tile
        let rows = (h - 16 + tile - 1) / tile
        #expect(result.matches.count == columns * rows)
    }
}
