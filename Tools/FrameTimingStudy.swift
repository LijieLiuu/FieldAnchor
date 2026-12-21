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
        guard let rgb = CGColorSpace(name: CGColorSpace.sRGB) else { throw MovieProblem.pixels }
        let context = CIContext(options: [.cacheIntermediates: false])
        let bounds = CGRect(x: 0, y: 0, width: width, height: height)
        var pixels = Data(count: width * height * 4)
        var hashes = [SHA256.Digest]()
        try reader.start()
        defer { if reader.status == .reading { reader.cancelReading() } }
        while let sample = try await provider.next() {
            guard hashes.count < count,
                  sample.presentationTimeStamp == CMTime(value: Int64(hashes.count), timescale: 30),
                  case let .pixelBuffer(surface) = sample.content else { throw MovieProblem.duration }
            try autoreleasepool {
                try surface.withUnsafeBuffer { raw in
                    let image = CIImage(cvPixelBuffer: raw)
                    guard image.extent == bounds else { throw MovieProblem.pixels }
                    pixels.withUnsafeMutableBytes {
                        context.render(image, toBitmap: $0.baseAddress!, rowBytes: width * 4,
                                       bounds: bounds, format: .RGBA8, colorSpace: rgb)
                    }
                }
                hashes.append(SHA256.hash(data: pixels))
            }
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

    @available(macOS 26, *)
    @MainActor private static func run() async throws {
        guard CommandLine.arguments.count == 2 else { throw Failure("Use stereo-scan.sh movie.mov --frame-timing") }
        let file = ScopedFile(URL(fileURLWithPath: CommandLine.arguments[1]))
        guard let asset = file.movieAsset else { throw MovieProblem.unsupported }
        _ = try await file.originalMovieStamp()
        let (take, format) = try await TakeMovie.inspect(asset: asset)
        guard let track = try await asset.loadTracks(withMediaType: .video).first,
              let video = try await track.load(.formatDescriptions).first else { throw MovieProblem.unsupported }
        let width = Int(video.dimensions.width), height = Int(video.dimensions.height)
        let count = Int(try await asset.load(.duration).convertScale(30, method: .roundTowardPositiveInfinity).value)
        guard (1...1800).contains(count) else { throw MovieProblem.duration }
        let order = shuffled(count)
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
