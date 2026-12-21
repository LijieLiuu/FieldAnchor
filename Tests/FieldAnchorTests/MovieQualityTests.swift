import AVFoundation
import CoreGraphics
import Foundation
import Testing
import VideoToolbox
import simd
@testable import FieldAnchor

@Suite("Decoded movie quality", .serialized)
struct MovieQualityTests {
    @available(macOS 26.0, *)
    @Test func standard() async throws {
        try await check(.standard)
    }

    @available(macOS 26.0, *)
    @Test(.enabled(if: VTIsStereoMVHEVCEncodeSupported() && VTIsStereoMVHEVCDecodeSupported(),
                   "Requires stereo MV-HEVC encoding and playback"))
    func spatial() async throws {
        try await check(.spatial)
    }

    @available(macOS 26.0, *)
    private func check(_ format: TakeMovie.Format) async throws {
        let source = try TrackingScenario.hiddenStop.makeTake()
        // Half a tick at the 60 kHz movie timescale is 8⅓ µs. Rounding
        // the end before counting frames avoids an empty or missing sample.
        for (endUs, ticks, count) in [(100_008, 6_000, 3), (100_009, 6_001, 4)] {
            let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".mov")
            defer { try? FileManager.default.removeItem(at: url) }
            var frames = Array(source.frames.prefix(3))
            frames.append(.init(timeUs: endUs, event: .end, observation: nil, reference: frames[0].reference))
            let take = try SpatialTake(source: .synthetic, kind: source.kind, center: source.center,
                                       extent: source.extent, parameters: .defaults, frames: frames)
            let replay = PreparedReplay(take)
            let movie = TakeMovie(replay, format: format)
            try await movie.write(to: url)

            let asset = AVURLAsset(url: url)
            let duration = try await asset.load(.duration)
            #expect(duration == CMTime(value: Int64(ticks), timescale: 60_000))
            try await MovieReaderPool.shared.read {
                let tracks = try await asset.loadTracks(withMediaType: .video)
                let track = try #require(tracks.first)
                let reader = try AVAssetReader(asset: asset)
                // Check decoded presentation order. A compressed stream can also
                // contain decode-only samples with duplicate timestamps.
                let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
                    kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA
                ])
                let provider = reader.outputProvider(for: output)
                try reader.start()
                defer { if reader.status == .reading { reader.cancelReading() } }
                var times: [CMTime] = []
                while let sample = try await provider.movieSample() { times.append(sample.presentationTimeStamp) }
                #expect(reader.status == .completed)
                #expect(times == (0..<count).map { CMTime(value: Int64($0), timescale: 30) })
            }

            if count == 4 {
                let generator = AVAssetImageGenerator(asset: asset)
                generator.requestedTimeToleranceBefore = .zero
                generator.requestedTimeToleranceAfter = .zero
                let image = try await generator.image(at: .zero).image
                try checkColor(image, replay: replay, format: format)
            }
        }
    }

    /// Compare the decoded primary view and the original painting in one
    /// color space. Codec loss can change individual edge pixels. A wrong
    /// transfer curve shifts even the flat regions across the frame.
    private func checkColor(_ image: CGImage, replay: PreparedReplay, format: TakeMovie.Format) throws {
        let width = image.width
        let height = image.height
        let size = CGSize(width: width, height: height)
        let rgb = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        let lab = try #require(CGColorSpace(name: CGColorSpace.genericLab))
        func surface() throws -> CGContext {
            try #require(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                bytesPerRow: width * 4, space: rgb,
                bitmapInfo: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue))
        }
        let actual = try surface()
        actual.draw(image, in: CGRect(origin: .zero, size: size))
        let expected = try surface()
        expected.translateBy(x: 0, y: CGFloat(height))
        expected.scaleBy(x: 1, y: -1)
        let camera = StageCamera(movie: replay, captions: format == .standard)
        let painter = StagePainter(expected, size: size, camera: camera,
                                   eye: format == .standard ? .center : .left,
                                   frame: replay.sample(at: 0), parameters: replay.parameters,
                                   options: .init(showReference: format == .standard, showRaw: format == .standard))
        painter.draw()
        if format == .standard { painter.drawCaptions(take: replay.take) }

        func samples(_ cg: CGContext) throws -> [SIMD3<Double>] {
            cg.flush()
            let data = try #require(cg.data).assumingMemoryBound(to: UInt8.self)
            var values: [SIMD3<Double>] = []
            // Sample an offset grid that crosses block boundaries.
            for y in stride(from: 8, to: height, by: 17) {
                for x in stride(from: 8, to: width, by: 17) {
                    let i = y * cg.bytesPerRow + x * 4
                    let color = CGColor(srgbRed: CGFloat(data[i + 2]) / 255, green: CGFloat(data[i + 1]) / 255,
                                        blue: CGFloat(data[i]) / 255, alpha: 1)
                    let converted = color.converted(to: lab, intent: .relativeColorimetric, options: nil)
                    guard let c = converted?.components else { throw CocoaError(.coderInvalidValue) }
                    values.append([Double(c[0]), Double(c[1]), Double(c[2])])
                }
            }
            return withExtendedLifetime(cg) { values }
        }
        let pairs = try zip(samples(expected), samples(actual))
        let differences = pairs.map { simd_distance($0, $1) }
        let meanDeltaE76 = differences.reduce(0, +) / Double(differences.count)
        // Allow codec variation. On the reference Mac the tagged signal
        // averaged 1.2–1.7, versus 3.7–4.1 with untagged DeviceRGB input.
        #expect(meanDeltaE76 < 3.0, "Check the source transfer function and BT.709 output conversion")
    }
}
