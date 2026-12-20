import CoreGraphics
import Foundation
import Testing
@testable import FieldAnchor

@Suite("Stereo match coverage")
struct StereoCoverageTests {
    @Test func verticalMismatchCanImproveTheResidualByLosingHalfTheImage() throws {
        let width = 256, height = 128, disparity = 8
        var seed: UInt64 = 42
        let texture = (0..<(width * height)).map { _ in
            seed = seed &* 6_364_136_223_846_793_005 &+ 1
            return UInt8(seed >> 56)
        }
        func image(_ pixels: [UInt8]) throws -> CGImage {
            let provider = try #require(CGDataProvider(data: Data(pixels) as CFData))
            return try #require(CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 8,
                                        bytesPerRow: width, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: [],
                                        provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent))
        }
        let left = try image(texture)
        func inspect(lowerShift: Int) throws -> StereoInspection {
            var pixels = [UInt8](repeating: 128, count: texture.count)
            for y in 0..<height {
                let sourceY = y < height / 2 ? y : y + lowerShift
                guard sourceY < height else { continue }
                for x in 0..<(width - disparity) {
                    pixels[y * width + x] = texture[sourceY * width + x + disparity]
                }
            }
            let right = try image(pixels)
            let coverage = try StereoInspection.matchCoverage(left: left, right: right)
            return StereoInspection(left: left, right: right, coverage: coverage,
                                    focalPixels: 250, baselineMeters: 0.012, adjustment: 0)
        }

        // Only the lower band moves. Its features must remain in the
        // denominator even when every one falls outside the vertical search.
        let limit = StereoInspection.verticalSearchRadius
        let edge = try inspect(lowerShift: limit)
        let beyond = try inspect(lowerShift: limit + 1)
        #expect(edge.attemptedCount > 0)
        #expect(edge.matches.count * 4 > edge.attemptedCount * 3)
        #expect(edge.verticalP95 == Double(limit))
        #expect(beyond.attemptedCount == edge.attemptedCount)
        #expect(beyond.matches.count * 3 < beyond.attemptedCount * 2)
        #expect(beyond.verticalP95 == 0)
        #expect(beyond.matches.allSatisfy { $0.leftPoint.y < Double(height / 2) })

        // No right-eye matches and no left-eye candidates are different cases.
        let flat = try image([UInt8](repeating: 128, count: texture.count))
        let rejected = try StereoInspection.matchCoverage(left: left, right: flat)
        let untextured = try StereoInspection.matchCoverage(left: flat, right: left)
        #expect(rejected.matches.isEmpty && rejected.attemptedCount == edge.attemptedCount)
        #expect(untextured.matches.isEmpty && untextured.attemptedCount == 0)
        let candidates = beyond.matches.map(\.leftPoint) + beyond.coverage.unmatched
        #expect(Set(candidates) == Set(rejected.unmatched))
        #expect(Set(candidates).count == beyond.attemptedCount)
    }
}
