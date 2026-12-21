// Standalone macOS 26 probe. Compile and run outside the application target.
import AVFoundation
import CoreImage
import CryptoKit
import Darwin
import Foundation

private struct Problem: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

private func hash(_ bytes: Data) -> String {
    SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
}

private let shippedHash = "b14a79039cb3510f07614c6a4dc2e7bb783e5eec31a30707c4703fa9394f6f0c"
private let frameCount = 180

// This probe accepts one exact artifact. Check size before reading and keep
// the read bounded even if a file is replaced while opening it.
private func matchesFixture(_ url: URL) throws -> Bool {
    let byteCount = 2_734_021
    let info = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
    guard info.isRegularFile == true, info.fileSize == byteCount else { return false }
    let file = try FileHandle(forReadingFrom: url)
    defer { try? file.close() }
    guard let bytes = try file.read(upToCount: byteCount + 1), bytes.count == byteCount else { return false }
    return hash(bytes) == shippedHash
}

private func asset(_ url: URL) -> AVURLAsset {
    AVURLAsset(url: url, options: [
        AVURLAssetPreferPreciseDurationAndTimingKey: true,
        AVURLAssetReferenceRestrictionsKey: NSNumber(value: AVAssetReferenceRestrictions.forbidAll.rawValue)
    ])
}

// Use separate instances for continuous decode and generated thumbnails.
// Hash RGBA values, never compressed bytes, row padding, or PNG metadata.
private final class Raster {
    let space: CGColorSpace
    let context = CIContext(options: [.cacheIntermediates: false])
    let bounds = CGRect(x: 0, y: 0, width: 1280, height: 720)

    init() throws {
        guard let space = CGColorSpace(name: CGColorSpace.sRGB) else { throw Problem("No sRGB profile") }
        self.space = space
    }

    func digest(_ image: CIImage) throws -> String {
        guard image.extent == bounds else { throw Problem("Unexpected extent \(image.extent)") }
        var data = Data(count: 1280 * 720 * 4)
        data.withUnsafeMutableBytes { pixels in
            context.render(image, toBitmap: pixels.baseAddress!, rowBytes: 1280 * 4,
                           bounds: bounds, format: .RGBA8, colorSpace: space)
        }
        return hash(data)
    }

    func save(_ image: CIImage, to url: URL, expected: String) throws {
        try context.writePNGRepresentation(of: image, to: url, format: .RGBA8, colorSpace: space)
        guard let read = CIImage(contentsOf: url), try digest(read) == expected else {
            throw Problem("PNG round trip changed \(url.lastPathComponent)")
        }
    }
}

private struct Picture {
    let pts: CMTime
    let digest: String
}

private func reference(_ file: URL, in output: URL) async throws -> [Picture] {
    let movie = asset(file)
    let tracks = try await movie.loadTracks(withMediaType: .video)
    guard tracks.count == 1, let track = tracks.first,
          let description = try await track.load(.formatDescriptions).first,
          description.mediaSubType == .h264 else { throw Problem("Expected one H.264 track") }
    let reader = try AVAssetReader(asset: movie)
    let source = AVAssetReaderTrackOutput(track: track, outputSettings: [
        kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA
    ])
    let provider = reader.outputProvider(for: source)
    let raster = try Raster()
    var pictures = [Picture]()
    try reader.start()
    defer { if reader.status == .reading { reader.cancelReading() } }
    while let sample = try await provider.next() {
        let i = pictures.count
        let pts = sample.presentationTimeStamp
        guard i < frameCount, pts.isNumeric, pts.epoch == 0,
              pts == CMTime(value: Int64(i), timescale: 30),
              case let .pixelBuffer(surface) = sample.content else {
            throw Problem("Unexpected sample or PTS at index \(i)")
        }
        let digest = try autoreleasepool {
            try surface.withUnsafeBuffer { buffer in
                let image = CIImage(cvPixelBuffer: buffer)
                let digest = try raster.digest(image)
                if [45, 58, 63].contains(i) {
                    try raster.save(image, to: output.appendingPathComponent("picture-\(i + 1).png"), expected: digest)
                }
                return digest
            }
        }
        pictures.append(Picture(pts: pts, digest: digest))
    }
    guard reader.status == .completed, pictures.count == frameCount,
          Set(pictures.map(\.digest)).count == frameCount else {
        throw Problem("Incomplete reference or repeated content")
    }
    return pictures
}

private enum Policy: String {
    case `default`, rounded, rational, exact

    func request(_ index: Int) -> CMTime {
        let t = CMTime(value: Int64(index), timescale: 30)
        return self == .rounded ? t.convertScale(1_000_000, method: .roundHalfAwayFromZero) : t
    }

    func newGenerator(_ movie: AVURLAsset) -> AVAssetImageGenerator {
        let generator = AVAssetImageGenerator(asset: movie)
        if self != .default {
            generator.requestedTimeToleranceBefore = .zero
            generator.requestedTimeToleranceAfter = .zero
        }
        return generator
    }
}

// Issue both awaits before rendering or hashing. No other image request
// occurs within a pair. A new AVURLAsset isolates each pair at the API level.
private func adjacent(_ file: URL, _ policy: Policy, _ shared: Bool, _ requests: [(Int, CMTime)]) async throws
    -> [(index: Int, request: CMTime, image: CGImage, actual: CMTime)] {
    let movie = asset(file)
    let reused = shared ? policy.newGenerator(movie) : nil
    var results = [(Int, CMTime, CGImage, CMTime)]()
    for (i, requested) in requests {
        let generator = reused ?? policy.newGenerator(movie)
        let (image, actual) = try await generator.image(at: requested)
        results.append((i, requested, image, actual))
    }
    return results
}

private func observations(_ file: URL, _ expected: [Picture], tickPair: Bool) async throws -> [String] {
    let raster = try Raster()
    var rows = ["pair,trial,policy,lifetime,direction,step,index,requestValue,requestScale,actualValue,actualScale,actualIndex,pixelIndex,pixelSHA256,matchesIntendedPixels,matchesReportedPixels,movieSHA256"]
    var pair = 0
    let policies: [Policy] = tickPair ? [.default, .exact] : [.default, .rounded, .rational]
    for trial in 1...3 {
        for offset in policies.indices {
            let policy = policies[(offset + trial - 1) % policies.count]
            for shared in (trial == 2 ? [true, false] : [false, true]) {
                for forward in (shared ? [false, true] : [true, false]) {
                    pair += 1
                    // Both sides of the one-tick step are inside picture 44.
                    // Keep its zero-based index separate from the request time.
                    var requests = tickPair
                        ? [87_000, 87_001].map { ($0 / 2000, CMTime(value: Int64($0), timescale: 60_000)) }
                        : [45, 63].map { ($0, policy.request($0)) }
                    if !forward { requests.reverse() }
                    let labels = "\(pair),\(trial),\(policy.rawValue),\(shared ? "shared" : "fresh"),\(forward ? "forward" : "reverse")"
                    let results = try await adjacent(file, policy, shared, requests)
                    for (k, result) in results.enumerated() {
                        let actual = result.actual
                        guard actual.isNumeric, actual.epoch == 0,
                              let reported = expected.firstIndex(where: { $0.pts == actual }) else {
                            throw Problem("Invalid returned time in pair \(pair)")
                        }
                        let digest = try autoreleasepool { try raster.digest(CIImage(cgImage: result.image)) }
                        let pixel = expected.firstIndex(where: { $0.digest == digest }) ?? -1
                        let request = result.request
                        let i = result.index
                        rows.append("\(labels),\(k + 1),\(i),\(request.value),\(request.timescale),\(actual.value),\(actual.timescale),\(reported),\(pixel),\(digest),\(pixel == i ? 1 : 0),\(pixel == reported ? 1 : 0),\(shippedHash)")
                    }
                }
            }
        }
    }
    guard pair == (tickPair ? 24 : 36), rows.count == 1 + 2 * pair else { throw Problem("Missing pairs") }
    return rows
}

private func run(_ file: URL, _ output: URL) async throws {
    guard try matchesFixture(file) else { throw Problem("Wrong movie SHA-256") }
    let expected = try await reference(file, in: output)
    var references = ["index,ptsValue,ptsScale,pixelSHA256,movieSHA256"]
    for (i, picture) in expected.enumerated() {
        references.append("\(i),\(picture.pts.value),\(picture.pts.timescale),\(picture.digest),\(shippedHash)")
    }
    let rows = try await observations(file, expected, tickPair: false)
    let ticks = try await observations(file, expected, tickPair: true)
    guard try matchesFixture(file) else {
        throw Problem("Incomplete coverage or movie changed")
    }
    for (name, data) in [("reference.csv", references), ("requests.csv", rows), ("ticks.csv", ticks)] {
        try Data((data.joined(separator: "\n") + "\n").utf8)
            .write(to: output.appendingPathComponent(name), options: .withoutOverwriting)
    }
    print("Recorded \((rows.count - 1) / 2) adjacent pairs, \((ticks.count - 1) / 2) one-tick pairs "
          + "and \(expected.count) distinct reference frames.")
}

@main enum SlideProof {
    static func main() async {
        do {
            let args = CommandLine.arguments
            guard args.count == 3 else { throw Problem("Usage: SlideProof Slide-60.mov output-directory") }
            let folder = URL(fileURLWithPath: args[2], isDirectory: true)
            let names = ["reference.csv", "requests.csv", "ticks.csv", "picture-46.png", "picture-59.png", "picture-64.png"]
            guard !names.contains(where: { FileManager.default.fileExists(atPath: folder.appendingPathComponent($0).path) })
                else { throw Problem("Choose an output directory without prior results") }
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try await run(URL(fileURLWithPath: args[1]), folder)
        } catch {
            FileHandle.standardError.write(Data("SlideProof failed: \(error.localizedDescription)\n".utf8))
            exit(1)
        }
    }
}
