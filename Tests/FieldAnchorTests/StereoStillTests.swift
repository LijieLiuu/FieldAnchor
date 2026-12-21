import AVFoundation
import CoreGraphics
import Foundation
import ImageIO
import Testing
import VideoToolbox
@testable import FieldAnchor

@Suite("Movie still fidelity", .serialized)
struct StereoStillTests {
    private static let supported = VTIsStereoMVHEVCEncodeSupported() && VTIsStereoMVHEVCDecodeSupported()
        && SpatialPhoto.isSupported

    private func image(_ values: [[UInt8]], width: Int) throws -> CGImage {
        let size = values.count * 4
        let context = try #require(CGContext(data: nil, width: width, height: values.count / width,
                                             bitsPerComponent: 8, bytesPerRow: width * 4,
                                             space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                             bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        let data = try #require(context.data?.assumingMemoryBound(to: UInt8.self))
        for i in 0..<size { data[i] = values[i / 4][i % 4] }
        return try #require(context.makeImage())
    }

    @Test func codeDifferencePreservesOrientationSkipsPaddingAndClipsOnlyThePreview() async throws {
        let a = try image([[0, 1, 2, 0], [2, 3, 4, 1], [5, 6, 7, 2], [0, 0, 255, 3]], width: 2)
        let b = try image([[0, 1, 2, 255], [4, 1, 6, 254], [15, 5, 4, 253], [32, 0, 0, 252]], width: 2)
        let same = try await StereoPixelError.measure(a, a)
        #expect(same.rms == 0 && same.peak == 0 && same.psnr == nil)
        let delta = try await StereoPixelError.measure(a, b)
        let swapped = try await StereoPixelError.measure(b, a)
        let expected = sqrt(Double(12 + 110 + 1024 + 65025) / 12)
        #expect(abs(delta.rms - expected) < 1e-9 && delta.rms == swapped.rms)
        #expect(delta.peak == 255 && delta.peakX == 1 && delta.peakY == 1)
        #expect(delta.crop(side: 32) == CGRect(x: 0, y: 0, width: 2, height: 2))
        let db = try #require(delta.psnr)
        #expect(abs(db - 20 * log10(255 / expected)) < 1e-9)
        let raw = try #require(delta.map.dataProvider?.data as Data?)
        let rgb = raw.enumerated().compactMap { $0.offset % 4 == 3 ? nil : $0.element }
        #expect(rgb == [0, 0, 0, 32, 32, 32, 160, 16, 48, 255, 0, 255])
        let small = try image([[0, 0, 0, 0]], width: 1)
        await #expect(throws: StereoInspection.Problem.decode) { try await StereoPixelError.measure(a, small) }
    }

    @Test(arguments: [3, 4, 5, 13, 79, 320])
    func vectorAndTailMatchTheScalarOracle(_ width: Int) async throws {
        let height = 19
        let count = width * height
        var a = [[UInt8]](), b = [[UInt8]](), expected = [UInt8]()
        var sum = 0, peak = 0, first = 0
        for pixel in 0..<count {
            var one = [UInt8](), two = [UInt8]()
            for channel in 0...3 {
                let x = UInt8(truncatingIfNeeded: 37 * pixel + 17 * channel)
                let y = UInt8(truncatingIfNeeded: 173 * pixel - 93 * channel)
                one.append(x)
                two.append(y)
                if channel == 3 { continue }
                let d = abs(Int(x) - Int(y))
                expected.append(UInt8(clamping: d * StereoPixelError.gain))
                sum += d * d
                if d > peak { peak = d; first = pixel }
            }
            a.append(one)
            b.append(two)
        }
        let delta = try await StereoPixelError.measure(image(a, width: width), image(b, width: width))
        let raw = try #require(delta.map.dataProvider?.data as Data?)
        let got = raw.enumerated().compactMap { $0.offset % 4 == 3 ? nil : $0.element }
        #expect(got == expected)
        #expect(delta.peak == peak && delta.peakY * width + delta.peakX == first)
        #expect(delta.rms == sqrt(Double(sum) / Double(count * 3)))
        let point = CGPoint(x: delta.peakX, y: delta.peakY)
        for side in [-2, 1, 11, 80] {
            let crop = delta.crop(side: side)
            #expect(crop.contains(point))
            #expect(CGRect(x: 0, y: 0, width: width, height: height).contains(crop))
        }
    }

    @Test func reviewRequiresSameSignedAgreement() throws {
        let texture = try image([[25, 25, 25, 0]], width: 1)
        func review(_ rows: [(Int, Int)]) -> Bool {
            let matches = rows.map { dx, dy in
                StereoInspection.Match(leftPoint: CGPoint(x: 100 + dx, y: 100 + dy), rightPoint: CGPoint(x: 100, y: 100))
            }
            let pair = StereoInspection(left: texture, right: texture, coverage: .init(matches: matches, unmatched: []),
                                        focalPixels: 300, baselineMeters: 0.012, adjustment: 0.019)
            return StereoStill.needsReview(pair)
        }
        let up = Array(repeating: (4, 2), count: 5)
        #expect(!review(up + [(3, 2), (5, 2)])) // seven mutually consistent hits are still sparse.
        #expect(review(up + [(3, 0), (4, 0), (5, 0)]))
        #expect(!review(up + Array(repeating: (3, -2), count: 5)))
        #expect(review(Array(repeating: (-2, 0), count: 8)))
    }

    @available(macOS 26, *)
    @Test(.enabled(if: supported), arguments: [ExternalStereoMovieTests.Fixture.native, .rightFirst])
    func irregularIntervalsAndEyeOrderAreBoundToTheGrant(_ profile: ExternalStereoMovieTests.Fixture) async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".mov")
        defer { try? FileManager.default.removeItem(at: url) }
        try await ExternalStereoMovieTests.writeFixture(to: url, profile: profile)
        let file = ScopedFile(url)
        let movie = try await ExternalStereoMovie.open(file)
        let another = try await ExternalStereoMovie.open(ScopedFile(url))
        let base = try await ExternalStereoMovie.open(file, policy: .baseOnly)
        await #expect(throws: ExternalStereoMovie.Problem.decoder) { try await StereoStill(movie: base, index: 4) }
        let still = try await StereoStill(movie: movie, index: 4)
        #expect(!movie.hasLensCalibration && SpatialPhoto.Calibration.moviePair(still.pair) != nil)
        #expect(still.pts == CMTime(value: 5300, timescale: 30000))
        #expect(still.belongs(to: movie, at: 4))
        #expect(!still.belongs(to: another, at: 4) && !still.belongs(to: base, at: 4))
        #expect(!still.belongs(to: movie, at: 3) && !still.belongs(to: movie, at: Int.max))
        let neighbor = try await movie.decode(3)
        for quality in [StereoStill.Quality.standard, .maximum] {
            let photo = try await still.prepare(quality: quality)
            #expect(photo.quality == quality && photo.decoded.isExternal)
            #expect(photo.decoded.adjustment == movie.adjustment)
            #expect(abs(photo.decoded.baselineMeters - movie.baselineMeters) < 1e-6)
            #expect(abs(photo.decoded.focalPixels - still.pair.focalPixels) < 0.001)
            let stored = try #require(CGImageSourceCreateWithData(photo.data as CFData, nil))
            #expect(CGImageSourceGetPrimaryImageIndex(stored) == 0)
            for eye in [0, 1] {
                let properties = try #require(CGImageSourceCopyPropertiesAtIndex(stored, eye, nil) as? [CFString: Any])
                #expect(properties[kCGImagePropertyExifDictionary] == nil && properties[kCGImagePropertyGPSDictionary] == nil)
                let copy = eye == 0 ? photo.decoded.left : photo.decoded.right
                let same = try await StereoPixelError.measure(eye == 0 ? still.pair.left : still.pair.right, copy)
                let wrongEye = try await StereoPixelError.measure(eye == 0 ? still.pair.right : still.pair.left, copy)
                let wrongTime = try await StereoPixelError.measure(eye == 0 ? neighbor.left : neighbor.right, copy)
                #expect(same.rms < 4 && wrongEye.rms > 80 && wrongTime.rms > 10)
            }
        }
        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await still.prepare()
        }
        await #expect(throws: CancellationError.self) { try await cancelled.value }
        try Data(contentsOf: url).write(to: url, options: .atomic)
        await #expect(throws: ExternalStereoMovie.Problem.changed) { try await still.prepare() }
    }

    @available(macOS 26, *)
    @Test(.enabled(if: supported))
    func stillChecksTheMovieTransferBeforeSavingConvertedPixels() async throws {
        let source = try TrackingScenario.hiddenStop.makeTake()
        let take = try SpatialTake(source: .synthetic, kind: source.kind, center: source.center,
                                   extent: source.extent, parameters: source.parameters, frames: Array(source.frames.prefix(6)))
        let tmp = FileManager.default.temporaryDirectory
        let movie = tmp.appendingPathComponent(UUID().uuidString + ".mov")
        defer { try? FileManager.default.removeItem(at: movie) }
        try await TakeMovie(PreparedReplay(take), format: .spatial, width: 320).write(to: movie)
        let bytes = try Data(contentsOf: movie)
        let start = try #require(bytes.range(of: Data("colrnclc".utf8))).upperBound
        try #require(start + 6 <= bytes.count && bytes[start + 3] == 1)
        for transfer: UInt8 in [1, 13, 16, 18, 0] {
            let url = tmp.appendingPathComponent(UUID().uuidString + ".mov")
            defer { try? FileManager.default.removeItem(at: url) }
            var changed = bytes
            changed[start + 3] = transfer
            try changed.write(to: url)
            let frame = StereoMovieFrame(file: ScopedFile(url), take: take, time: 0)
            let still = try await StereoStill(frame: frame)
            if transfer == 1 || transfer == 13 {
                let photo = try await still.prepare()
                #expect(!photo.decoded.isExternal)
            } else {
                await #expect(throws: StereoStill.Problem.color) { try await still.prepare() }
            }
        }
    }
}
