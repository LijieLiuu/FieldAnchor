import AVFoundation
import CoreImage
import CryptoKit
import Darwin
import Foundation

/// One process per authored movie. Measure before loading the reference or hashing any pixels.
@main enum FrameTimingStudy {
    private struct Failure: LocalizedError {
        let errorDescription: String?
        init(_ message: String) { errorDescription = message }
    }

    static func main() async {
        do {
            guard #available(macOS 26, *) else { throw Failure("Requires macOS 26 or later.") }
            try await run()
        } catch {
            FileHandle.standardError.write(Data("Frame timing failed. \(error.localizedDescription)\n".utf8))
            exit(1)
        }
    }

    // Fixed Fisher–Yates permutation, independent of Swift's random sampling implementation.
    private static func shuffled(_ count: Int) -> [Int] {
        var result = Array(0..<count)
        var seed: UInt64 = 0x4669656c64416e63
        for i in (1..<count).reversed() {
            seed = seed &* 6364136223846793005 &+ 1442695040888963407
            result.swapAt(i, Int((seed >> 32) % UInt64(i + 1)))
        }
        return result
    }

    // The generator can return a Core Media 709 image. Compare visible
    // RGBA bytes in sRGB, including alpha, using the same color conversion
    // as the uninterrupted reader. Keep one scratch raster per pass.
    private struct Raster {
        private let context = CIContext(options: [.cacheIntermediates: false])
        private let rgb: CGColorSpace
        private let bounds: CGRect
        private let stride: Int
        private var pixels: Data

        init(width: Int, height: Int) throws {
            guard let rgb = CGColorSpace(name: CGColorSpace.sRGB) else { throw MovieProblem.pixels }
            self.rgb = rgb
            bounds = CGRect(x: 0, y: 0, width: width, height: height)
            stride = width * 4
            pixels = Data(count: stride * height)
        }

        mutating func digest(_ image: CIImage) throws -> SHA256.Digest {
            guard image.extent == bounds else { throw MovieProblem.pixels }
            pixels.withUnsafeMutableBytes {
                context.render(image, toBitmap: $0.baseAddress!, rowBytes: stride, bounds: bounds,
                               format: .RGBA8, colorSpace: rgb)
            }
            return SHA256.hash(data: pixels)
        }
    }

    // Read one untagged view from start to finish with no ranges or app timing helpers.
    // Both paths use AVFoundation and Core Image. No eye identity is implied.
    @available(macOS 26, *)
    private static func reference(_ asset: AVURLAsset, count: Int,
                                  width: Int, height: Int) async throws -> [SHA256.Digest] {
        guard let track = try await asset.loadTracks(withMediaType: .video).first else { throw MovieProblem.unsupported }
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA
        ])
        let provider = reader.outputProvider(for: output)
        var raster = try Raster(width: width, height: height)
        var hashes = [SHA256.Digest]()
        try reader.start()
        defer { if reader.status == .reading { reader.cancelReading() } }
        while let sample = try await provider.next() {
            guard hashes.count < count,
                  sample.presentationTimeStamp == CMTime(value: Int64(hashes.count), timescale: 30),
                  case let .pixelBuffer(surface) = sample.content else { throw MovieProblem.duration }
            let digest = try autoreleasepool {
                try surface.withUnsafeBuffer { try raster.digest(CIImage(cvPixelBuffer: $0)) }
            }
            hashes.append(digest)
        }
        guard reader.status == .completed, hashes.count == count else { throw MovieProblem.duration }
        return hashes
    }

    private static func digest(_ image: CGImage, width: Int, height: Int) throws -> SHA256.Digest {
        let stride = image.bytesPerRow
        guard image.width == width, image.height == height, image.bitsPerComponent == 8,
              image.bitsPerPixel == 32, image.colorSpace?.name == CGColorSpace.sRGB,
              let data = image.dataProvider?.data as Data?, stride >= 4 * width, stride <= data.count / height
        else { throw MovieProblem.pixels }
        if stride == 4 * width { return SHA256.hash(data: data.prefix(stride * height)) }
        var hash = SHA256()
        for y in 0..<height { hash.update(data: data[y * stride..<(y * stride + 4 * width)]) }
        return hash.finalize()
    }

    /// A separate control. Default tolerances may be appropriate for thumbnails.
    /// Even exact tolerance cannot recover a rational timestamp lost to rounding.
    private static func compareRequests(_ asset: AVURLAsset, order: [Int], width: Int, height: Int,
                                        expected: [SHA256.Digest]) async throws -> [String] {
        var output = ["policy,index,requestValue,requestScale,actualValue,actualScale,actualIndex,"
                      + "matchesIntendedPixels,matchesReportedPixels"]
        var raster = try Raster(width: width, height: height)
        for policy in ["default", "rounded", "rational"] {
            let generator = AVAssetImageGenerator(asset: asset)
            if policy != "default" {
                generator.requestedTimeToleranceBefore = .zero
                generator.requestedTimeToleranceAfter = .zero
            }
            for index in order {
                let start = CMTime(value: Int64(index), timescale: 30)
                let request = policy == "rounded"
                    ? start.convertScale(1_000_000, method: .roundHalfAwayFromZero) : start
                let image: CGImage, actual: CMTime
                do {
                    (image, actual) = try await generator.image(at: request)
                } catch {
                    throw Failure("\(policy) image at index \(index) failed. \(error.localizedDescription)")
                }
                let slot = actual.convertScale(30, method: .roundHalfAwayFromZero)
                guard actual.isNumeric, actual.epoch == 0, slot == actual, expected.indices.contains(Int(slot.value))
                else { throw Failure("\(policy) returned an off-grid time at index \(index).") }
                let digest = try autoreleasepool { try raster.digest(CIImage(cgImage: image)) }
                output.append("\(policy),\(index),\(request.value),\(request.timescale),"
                    + "\(actual.value),\(actual.timescale),\(slot.value),"
                    + "\(digest == expected[index] ? 1 : 0),\(digest == expected[Int(slot.value)] ? 1 : 0)")
            }
        }
        return output
    }

    /// Diagnostic only. On an authored identity timeline each step must land on i/30.
    /// Read the encoder's sample flags without asking an image generator for any pictures.
    private static func syncMap(_ track: AVAssetTrack, count: Int, take: SpatialTake) throws -> [String] {
        guard let cursor = track.makeSampleCursor(presentationTimeStamp: .zero) else { throw MovieProblem.duration }
        let hash = SHA256.hash(data: try take.encode()).map { String(format: "%02x", $0) }.joined()
        var rows = ["index,ptsValue,ptsScale,fullSync,takeSHA256"]
        for index in 0..<count {
            let time = cursor.presentationTimeStamp
            guard time == CMTime(value: Int64(index), timescale: 30) else { throw MovieProblem.duration }
            let sync = cursor.currentSampleSyncInfo.sampleIsFullSync.boolValue
            rows.append("\(index),\(time.value),\(time.timescale),\(sync ? 1 : 0),\(hash)")
            guard cursor.stepInPresentationOrder(byCount: 1) == (index + 1 == count ? 0 : 1)
            else { throw MovieProblem.duration }
        }
        return rows
    }

    @available(macOS 26, *)
    @MainActor private static func run() async throws {
        let args = CommandLine.arguments
        guard args.count == 3, ["--frame-requests", "--frame-timing", "--frame-sync"].contains(args[2]) else {
            throw Failure("Use stereo-scan.sh movie.mov --frame-timing, --frame-requests or --frame-sync")
        }
        let file = ScopedFile(URL(fileURLWithPath: args[1]))
        guard let asset = file.movieAsset else { throw MovieProblem.unsupported }
        let stamp = try await file.originalMovieStamp()
        let (take, format) = try await TakeMovie.inspect(asset: asset)
        guard let track = try await asset.loadTracks(withMediaType: .video).first,
              let video = try await track.load(.formatDescriptions).first else { throw MovieProblem.unsupported }
        let width = Int(video.dimensions.width), height = Int(video.dimensions.height)
        let count = Int(try await asset.load(.duration).convertScale(30, method: .roundTowardPositiveInfinity).value)
        guard (1...1800).contains(count) else { throw MovieProblem.duration }
        if args[2] == "--frame-sync" {
            let rows = try syncMap(track, count: count, take: take)
            guard try ScopedFile.MovieStamp(file.url) == stamp else { throw StereoMovieFrame.Problem.changed }
            print(rows.joined(separator: "\n"))
            return
        }
        let order = shuffled(count)
        if args[2] == "--frame-requests" {
            let expected = try await reference(asset, count: count, width: width, height: height)
            let rows = try await compareRequests(asset, order: order, width: width, height: height, expected: expected)
            guard try ScopedFile.MovieStamp(file.url) == stamp else { throw StereoMovieFrame.Problem.changed }
            print(rows.joined(separator: "\n"))
            return
        }
        func request(_ index: Int, interior: Bool) throws -> StereoMovieFrame {
            let start = (index * 1_000_000 + 15) / 30
            let time = interior && index == count - 1 ? take.duration : Double(start + (interior ? 7001 : 0)) / 1e6
            let frame = StereoMovieFrame(file: file, take: take, time: time)
            guard frame.timing.index == index, frame.timing.count == count else { throw MovieProblem.duration }
            return frame
        }

        var times = [Double]()
        for index in order {
            let frame = try request(index, interior: true)
            let start = DispatchTime.now().uptimeNanoseconds
            let images = try await frame.timingImages(format: format)
            times.append(Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6)
            guard (images.following != nil) == (index + 1 < count) else { throw MovieProblem.duration }
        }
        var usage = rusage() // Darwin process high-water mark through the timed pass, including preflight.
        guard getrusage(RUSAGE_SELF, &usage) == 0 else { throw Failure("Cannot measure peak RSS.") }
        let expected = try await reference(asset, count: count, width: width, height: height)
        var active = 0, following = 0, terminal = 0
        for (pass, indices) in [Array((0..<count).reversed()), order].enumerated() {
            for index in indices {
                let images = try await request(index, interior: pass == 1).timingImages(format: format)
                try autoreleasepool {
                    guard try digest(images.active, width: width, height: height) == expected[index]
                    else { throw Failure("Active image differs at index \(index).") }
                    active += 1
                    if let next = images.following {
                        guard index + 1 < count, try digest(next, width: width, height: height) == expected[index + 1]
                        else { throw Failure("Successor differs at index \(index).") }
                        following += 1
                    } else {
                        guard index == count - 1 else { throw Failure("Missing successor at index \(index).") }
                        terminal += 1
                    }
                }
            }
        }
        let sorted = times.sorted()
        let median = (sorted[(count - 1) / 2] + sorted[count / 2]) / 2
        let codec = format == .spatial ? "MV-HEVC" : "H.264"
        let values = [times[0], median, sorted[(95 * count - 1) / 100], sorted[count - 1]]
        let ms = values.map { String(format: "%.3f", $0) }.joined(separator: ",")
        print("codec,width_px,height_px,frames,distinct_frames,measured_requests,first_index,active_comparisons,"
              + "successor_comparisons,terminal_checks,first_ms,median_ms,p95_ms,max_ms,read_peak_rss_bytes")
        print("\(codec),\(width),\(height),\(count),\(Set(expected).count),\(times.count),\(order[0]),"
              + "\(active),\(following),\(terminal),\(ms),\(usage.ru_maxrss)")
    }
}
