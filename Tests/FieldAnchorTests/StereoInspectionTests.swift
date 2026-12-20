import CoreGraphics
import Foundation
import Testing
@testable import FieldAnchor

@Suite("Sparse stereo inspection", .serialized)
struct StereoInspectionTests {
    private let width = 256, height = 128

    private func image(_ bytes: [UInt8]) throws -> CGImage {
        let provider = try #require(CGDataProvider(data: Data(bytes) as CFData))
        return try #require(CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 8,
                                    bytesPerRow: width, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: [],
                                    provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent))
    }

    private func texture(seed: UInt64) -> [UInt8] {
        var state = seed
        return (0..<(width * height)).map { _ in
            state = state &* 6_364_136_223_846_793_005 &+ 1
            return UInt8(state >> 56)
        }
    }

    @Test func matchedCropsKeepTheirHorizontalOffsetAtImageEdges() throws {
        let left = try image(texture(seed: 0))
        let points = [
            (CGPoint(x: 8.5, y: 7.5), CGPoint(x: 2.5, y: 5.5)),
            (CGPoint(x: 247.5, y: 123.5), CGPoint(x: 253.5, y: 120.5)),
            (CGPoint(x: 170.5, y: 80.5), CGPoint(x: 103.5, y: 81.5))
        ]
        for (a, b) in points {
            let match = StereoInspection.Match(leftPoint: a, rightPoint: b)
            let rect = StereoCrops(match: match, image: left).rect
            #expect(rect.contains(a) && rect.contains(b))
            #expect(rect == rect.integral && rect.height == rect.width)
            #expect(CGRect(x: 0, y: 0, width: width, height: height).contains(rect))
            #expect(left.cropping(to: rect)?.width == Int(rect.width))
        }
    }

    @Test func recoversIndependentSignedOffsetsAndRejectsOcclusions() throws {
        // Two separately shifted bands. The top and bottom move in opposite
        // directions. Hide the center of the right image behind a gray bar.
        let a = texture(seed: 42)
        var b = [UInt8](repeating: 128, count: a.count)
        for y in 0..<height {
            let (dx, dy) = y < height / 2 ? (8, -2) : (-6, 3)
            for x in 0..<width where !(90..<166).contains(x) {
                if (0..<width).contains(x + dx), (0..<height).contains(y + dy) {
                    b[y * width + x] = a[(y + dy) * width + x + dx]
                }
            }
        }
        let matches = try StereoInspection.matchCoverage(left: image(a), right: image(b)).matches
        let top = matches.filter { $0.rightPoint.y < 64 }
        let bottom = matches.filter { $0.rightPoint.y >= 64 }
        #expect(top.count > 20 && bottom.count > 20)
        #expect(top.allSatisfy { $0.disparity == 8 && $0.leftPoint.y - $0.rightPoint.y == -2 })
        #expect(bottom.allSatisfy { $0.disparity == -6 && $0.leftPoint.y - $0.rightPoint.y == 3 })
        #expect(matches.allSatisfy { !(90..<166).contains(Int($0.rightPoint.x)) })
    }

    @Test func rejectsFlatPeriodicAndUnrelatedViews() throws {
        let a = texture(seed: 7)
        let periodic = try image(a.indices.map { a[($0 / width) * width + $0 % 8] })
        let flat = try image([UInt8](repeating: 42, count: a.count))
        let noise = try image(a)
        let unrelated = try image(texture(seed: 91))
        #expect(try StereoInspection.matchCoverage(left: periodic, right: periodic).matches.isEmpty)
        #expect(try StereoInspection.matchCoverage(left: flat, right: flat).attemptedCount == 0)
        let rejected = try StereoInspection.matchCoverage(left: noise, right: unrelated)
        #expect(rejected.matches.isEmpty)
        let same = try StereoInspection.matchCoverage(left: noise, right: noise)
        #expect(same.matches.count > 50 && same.unmatched.isEmpty)
        #expect(same.matches.allSatisfy { $0.leftPoint == $0.rightPoint })
        #expect(same.matches.map(\.leftPoint) == rejected.unmatched)
    }

    @Test func reverseSearchRejectsTwoFeaturesCompetingForOneTarget() throws {
        func markers(_ centers: [Int]) throws -> CGImage {
            var bytes = [UInt8](repeating: 20, count: width * height)
            for x in centers {
                for y in 62...64 {
                    for col in (x - 1)...(x + 1) { bytes[y * width + col] = 230 }
                }
            }
            return try image(bytes)
        }
        let right = try markers([132])
        let single = try StereoInspection.matchCoverage(left: markers([125]), right: right).matches
        #expect(!single.isEmpty)
        #expect(single.allSatisfy { $0.disparity == -7 })
        let duplicate = try StereoInspection.matchCoverage(left: markers([125, 139]), right: right)
        #expect(duplicate.matches.isEmpty)
        // A marker can straddle several tiles. Check both sites were tried.
        #expect(duplicate.unmatched.contains { $0.x < 132 })
        #expect(duplicate.unmatched.contains { $0.x > 132 })
    }

    @Test func summariesUseSignedMedianAndNearestRankAbsoluteResidual() throws {
        let frame = try image(texture(seed: 42))
        func summary(_ matches: [StereoInspection.Match]) -> StereoInspection {
            .init(left: frame, right: frame, coverage: .init(matches: matches, unmatched: []),
                  focalPixels: 250, baselineMeters: 0.012, adjustment: 0)
        }
        #expect(summary([]).medianDisparity == nil)
        #expect(summary([]).verticalP95 == nil)
        let matches = (0..<20).map { i in
            StereoInspection.Match(leftPoint: .init(x: 100, y: 60),
                                   rightPoint: .init(x: i < 10 ? 102 : 96, y: i == 19 ? 63 : 59))
        }
        #expect(summary(matches).medianDisparity == 1)
        #expect(summary(matches).verticalP95 == 1)
        let pair = summary(matches)
        #expect(pair.estimatedDepth(for: matches[10]) == 0.75)
        let sensitivity = try #require(pair.roundingSensitivity(for: matches[10]))
        #expect(sensitivity.lowerBound == 3 / 4.5 && sensitivity.upperBound == 3 / 3.5)
        #expect(pair.roundingSensitivity(for: matches[0]) == nil)
        #expect(pair.roundingSensitivity(for: matches[19]) == nil)
        #expect(pair.estimatedDepth(for: matches[0]) == nil)
        #expect(pair.estimatedDepth(for: matches[19]) == nil)
        #expect(pair.estimatedDepth(for: .init(leftPoint: .init(x: 1, y: 0), rightPoint: .zero)) == nil)
        // A bad vertical residual is still included in the diagnostic.
        let bad = summary([matches[19]])
        #expect(bad.verticalP95 == 3 && bad.medianDisparity == 4)
    }

    @Test func withholdsImplausibleDepthWithoutChangingMeasuredShifts() throws {
        let image = try #require(CGContext(data: nil, width: 1920, height: 16, bitsPerComponent: 8,
                                          bytesPerRow: 1920, space: CGColorSpaceCreateDeviceGray(),
                                          bitmapInfo: 0)?.makeImage())
        // Intersect a feature on the wrong field line. Bidirectional
        // matching can still return a small vertical residual.
        let matches = [6.0, 11, 20, 35, 36].map {
            StereoInspection.Match(leftPoint: .init(x: 100, y: 8), rightPoint: .init(x: 100 - $0, y: 7))
        }
        let pair = StereoInspection(left: image, right: image, coverage: .init(matches: matches, unmatched: []),
                                    focalPixels: 1884, baselineMeters: 0.012, adjustment: 0.0178)
        #expect(pair.matches.map { pair.estimatedDepth(for: $0) != nil } == [false, true, true, true, false])
        #expect(pair.matches.count == 5 && pair.medianDisparity == 20 && pair.verticalP95 == 1)
    }

    @Test(arguments: [-1, 0, 1])
    func affineRivalsSuppressDepthButKeepBothCoordinates(shear: Int) throws {
        // A 4 px shift is the correct correspondence. One extra repetition
        // cancels a right-eye exposure change and has zero SAD. Shear moves
        // this false match by one row in either direction.
        let pixels = texture(seed: 7)
        func eye(_ right: Bool) throws -> CGImage {
            var values = [UInt8]()
            for y in 0..<height {
                for column in 0..<width {
                    let x = column + (right ? 4 : 0), band = x / 4
                    let row = (y + height - shear * band) % height
                    let detail = pixels[row * width + x % 4] / 2
                    values.append(detail + UInt8(4 * (band % 16)) + (right ? 4 : 0))
                }
            }
            return try image(values)
        }
        let left = try eye(false), right = try eye(true)
        let coverage = try StereoInspection.matchCoverage(left: left, right: right)
        let pair = StereoInspection(left: left, right: right, coverage: coverage,
                                    focalPixels: 250, baselineMeters: 0.012, adjustment: 0)
        let aliases = pair.matches.filter { $0.disparity == 8 && $0.verticalOffset == Double(shear) }
        #expect(aliases.count > 100)
        #expect(aliases.allSatisfy { $0.ambiguous })
        #expect(aliases.allSatisfy { pair.estimatedDepth(for: $0) == nil && pair.roundingSensitivity(for: $0) == nil })
        #expect(pair.medianDisparity == 8)
        #expect(pair.verticalP95 == Double(abs(shear)))
    }

    @Test func uniqueTextureKeepsDepthAcrossAGainAndOffsetChange() throws {
        let a = texture(seed: 33).map { $0 / 2 + 32 }
        var b = [UInt8](repeating: 128, count: a.count)
        for y in 0..<height {
            for x in 0..<(width - 8) {
                let detail = a[y * width + x + 8]
                b[y * width + x] = detail + detail / 12 - 3
            }
        }
        let left = try image(a), right = try image(b)
        let coverage = try StereoInspection.matchCoverage(left: left, right: right)
        let pair = StereoInspection(left: left, right: right, coverage: coverage,
                                    focalPixels: 250, baselineMeters: 0.012, adjustment: 0)
        #expect(pair.matches.count > 200)
        #expect(pair.matches.allSatisfy { !$0.ambiguous && pair.estimatedDepth(for: $0) == 0.375 })
    }

    @Test func validatesInputAndHonorsCancellation() async {
        await #expect(throws: StereoInspection.Problem.invalid) {
            try await StereoInspection.analyze(Data())
        }
        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await StereoInspection.analyze(Data())
        }
        await #expect(throws: CancellationError.self) { try await cancelled.value }
    }

    @Test(.enabled(if: SpatialPhoto.isSupported, "Image I/O needs a HEIC encoder"))
    func verifiesEncodedCalibrationAndDisparity() async throws {
        let replay = PreparedReplay(try TrackingScenario.hiddenStop.makeTake())
        let t = 1.625
        let data = try await SpatialPhoto.encode(replay, at: t, width: 640)
        let result = try await StereoInspection.analyze(data)
        #expect(result.left.width == 640 && result.right.width == 640)
        #expect(result.left.height == 360 && result.right.height == 360)
        let rig = StageCamera(movie: replay, including: t)
        let view = rig.projection(in: CGSize(width: 640, height: 360))
        #expect(abs(result.focalPixels - Double(view.focal)) < 0.001)
        #expect(abs(result.baselineMeters - 0.012) < 1e-6)
        #expect(result.adjustment == Double(rig.disparityAdjustment) / 10_000)
        #expect(result.matches.count >= 10)
        let median = try #require(result.medianDisparity)
        let vertical = try #require(result.verticalP95)
        // Different surfaces span several depths. Compare only the aggregate.
        let state = replay.sample(at: t).state
        let center = state.displayWorldTransform.transformPoint(state.rawBoundingBoxCenter)
        let predicted = result.focalPixels * result.baselineMeters / Double(view.depth(center))
        #expect(abs(median - predicted) < 2)
        #expect(vertical <= 2)
    }
}
