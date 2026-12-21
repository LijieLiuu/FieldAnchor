// Standalone macOS 26 measurement for the two shipped H.264 movies.
import AVFoundation
import CoreImage
import CryptoKit
import Darwin
import Foundation
import ImageIO
import UniformTypeIdentifiers

private struct Problem: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

private let count = 240
private func time(_ ticks: Int) -> CMTime { CMTime(value: Int64(ticks), timescale: 60_000) }
private func hash(_ data: Data) -> String {
    SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
}

private func identify(_ url: URL) throws -> String {
    let fixtures = [
        3_798_235: "89d3c08ee9b6145890bedb0b233acee8d6b1bed024746dfa5125a815530ec9fc",
        3_814_721: "9a7409bf4fb9dfc2bec34ae6719f7598adb0ae3a6396bce5111b3a8bf4fc80c4"
    ]
    let info = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
    guard info.isRegularFile == true, let size = info.fileSize, let expected = fixtures[size]
    else { throw Problem("Choose the shipped Original.mov or Fresh.mov.") }
    let handle = try FileHandle(forReadingFrom: url)
    defer { try? handle.close() }
    guard let data = try handle.read(upToCount: size + 1), data.count == size, hash(data) == expected
    else { throw Problem("Movie digest does not match the shipped file.") }
    return expected
}

// Normalize both paths to the same full-size raster without row padding.
private final class Raster {
    private let context = CIContext(options: [.cacheIntermediates: false])
    private let bounds = CGRect(x: 0, y: 0, width: 1280, height: 720)
    private let space: CGColorSpace
    private var bytes = Data(count: 1280 * 720 * 4)

    init() throws {
        guard let rgb = CGColorSpace(name: CGColorSpace.sRGB) else { throw Problem("Missing sRGB.") }
        space = rgb
    }

    func digest(_ image: CIImage) throws -> String {
        guard image.extent == bounds else { throw Problem("Unexpected image extent \(image.extent).") }
        bytes.withUnsafeMutableBytes { pixels in
            context.render(image, toBitmap: pixels.baseAddress!, rowBytes: 1280 * 4,
                           bounds: bounds, format: .RGBA8, colorSpace: space)
        }
        return hash(bytes)
    }
}

private func reference(_ asset: AVURLAsset) async throws -> (rows: [String], sync: [Int]) {
    let tracks = try await asset.load(.tracks)
    guard tracks.count == 1, let track = tracks.first, track.mediaType == .video,
          try await asset.load(.duration) == time(480_000), try await track.load(.naturalTimeScale) == 60_000,
          let format = try await track.load(.formatDescriptions).first, format.mediaSubType == .h264,
          format.dimensions.width == 1280, format.dimensions.height == 720,
          let cursor = track.makeSampleCursor(presentationTimeStamp: .zero)
    else { throw Problem("Expected one eight-second 720p H.264 video track.") }

    let reader = try AVAssetReader(asset: asset)
    let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
        kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA
    ])
    let provider = reader.outputProvider(for: output)
    let raster = try Raster()
    var rows = ["index,ptsValue,ptsScale,fullSync,sha256"]
    var sync = [Int]()
    var hashes = Set<String>()
    try reader.start()
    defer { if reader.status == .reading { reader.cancelReading() } }
    while let sample = try await provider.next() {
        let i = rows.count - 1
        let pts = sample.presentationTimeStamp
        guard i < count, pts.timescale == 60_000, pts == time(i * 2000), cursor.presentationTimeStamp == pts,
              case let .pixelBuffer(surface) = sample.content else { throw Problem("Bad sample at index \(i).") }
        let full = cursor.currentSampleSyncInfo.sampleIsFullSync.boolValue
        if full { sync.append(i) }
        guard cursor.stepInPresentationOrder(byCount: 1) == (i == count - 1 ? 0 : 1)
        else { throw Problem("Unexpected sample count.") }
        let digest = try autoreleasepool {
            try surface.withUnsafeBuffer { try raster.digest(CIImage(cvPixelBuffer: $0)) }
        }
        guard hashes.insert(digest).inserted else { throw Problem("Repeated picture at index \(i).") }
        rows.append("\(i),\(pts.value),\(pts.timescale),\(full ? 1 : 0),\(digest)")
    }
    guard reader.status == .completed, hashes.count == count, sync.count == 9, sync.first == 0
    else { throw Problem("Incomplete reference or sync map.") }
    return (rows, sync)
}

// Reproduce FrameTimingStudy's deterministic Fisher–Yates order.
private let order: [Int] = {
    var result = Array(0..<count)
    var seed: UInt64 = 0x4669656c64416e63
    for i in (1..<count).reversed() {
        seed = seed &* 6364136223846793005 &+ 1442695040888963407
        result.swapAt(i, Int((seed >> 32) % UInt64(i + 1)))
    }
    return result
}()

private func generator(_ asset: AVURLAsset, _ before: Int, _ after: Int) -> AVAssetImageGenerator {
    let result = AVAssetImageGenerator(asset: asset)
    if before >= 0 {
        result.requestedTimeToleranceBefore = time(before)
        result.requestedTimeToleranceAfter = time(after)
    }
    return result
}

private func measure(_ asset: AVURLAsset, sync: [Int]) async throws -> [String] {
    let raster = try Raster()
    var rows = ["family,policy,history,sequence,before,after,request,actualValue,actualScale,sha256"]
    func series(_ family: String, _ policy: String, _ history: String,
                _ window: (Int, Int), _ ticks: [Int]) async throws {
        let (before, after) = window
        let shared = history == "fresh" ? nil : generator(asset, before, after)
        for (sequence, request) in ticks.enumerated() {
            let label = "\(family),\(policy),\(history),\(sequence),\(before),\(after),\(request)"
            let current = shared ?? generator(asset, before, after)
            let image: CGImage, actual: CMTime
            do { (image, actual) = try await current.image(at: time(request)) }
            catch { throw Problem("Request \(label) failed. \(error.localizedDescription)") }
            // Preserve off-grid times and any disagreement for the independent analysis.
            guard actual.isNumeric, actual.epoch == 0 else { throw Problem("Invalid time at \(label).") }
            let digest = try autoreleasepool { try raster.digest(CIImage(cgImage: image)) }
            rows.append("\(label),\(actual.value),\(actual.timescale),\(digest)")
        }
    }

    let controls = [("default", (-1, -1)), ("exact", (0, 0))]
    for (policy, window) in controls {
        try await series("grid", policy, "shuffled", window, order.map { $0 * 2000 })
    }
    let windows = [
        (-1, -1), (0, 0), (26000, 0), (26001, 0), (27999, 0), (28000, 0), (28001, 0),
        (0, 25999), (0, 26000), (0, 26001), (0, 29999), (0, 30000), (0, 30001),
        (28000, 26000), (28000, 30000)
    ]
    for (i, window) in windows.enumerated() {
        let policy = String(format: "w%02d", i)
        try await series("window", policy, "forward", window, [84000, 86000, 88000])
        try await series("window", policy, "reverse", window, [88000, 86000, 84000])
        try await series("window", policy, "fresh", window, [86000])
    }
    let midpoints = zip(sync, sync.dropFirst()).flatMap { left, right in
        let mid = (left + right) * 1000
        return [mid - 1, mid, mid + 1]
    }
    for (policy, window) in controls {
        try await series("midpoint", policy, "forward", window, midpoints)
        try await series("midpoint", policy, "reverse", window, midpoints.reversed())
        try await series("midpoint", policy, "fresh", window, midpoints)
    }
    guard rows.count == 1 + 480 + 105 + 144 else { throw Problem("Missing generator observations.") }
    return rows
}

// The viewer uses a separate exact pass. JPEG pixels never enter the measurements.
private func thumbnails(_ asset: AVURLAsset, in folder: URL) async throws {
    let exact = generator(asset, 0, 0)
    exact.maximumSize = CGSize(width: 320, height: 180)
    for i in order {
        let request = CMTime(value: Int64(i), timescale: 30)
        let (image, actual) = try await exact.image(at: request)
        guard actual == request, image.width == 320, image.height == 180
        else { throw Problem("Invalid thumbnail at index \(i).") }
        try autoreleasepool {
            let bytes = NSMutableData()
            guard let dest = CGImageDestinationCreateWithData(bytes, UTType.jpeg.identifier as CFString, 1, nil)
            else { throw Problem("Cannot create JPEG destination.") }
            CGImageDestinationAddImage(dest, image, [kCGImageDestinationLossyCompressionQuality: 0.57] as CFDictionary)
            guard CGImageDestinationFinalize(dest) else { throw Problem("Cannot encode thumbnail \(i).") }
            try (bytes as Data).write(to: folder.appendingPathComponent("\(i).jpg"), options: .withoutOverwriting)
        }
    }
}

@main enum Probe {
    static func main() async {
        do {
            let args = CommandLine.arguments
            guard args.count == 3 else { throw Problem("Usage: Probe MOV NEW-DIR") }
            let file = URL(fileURLWithPath: args[1])
            let folder = URL(fileURLWithPath: args[2], isDirectory: true)
            let identity = try identify(file)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
            let asset = AVURLAsset(url: file, options: [
                AVURLAssetPreferPreciseDurationAndTimingKey: true,
                AVURLAssetReferenceRestrictionsKey: NSNumber(value: AVAssetReferenceRestrictions.forbidAll.rawValue)
            ])
            let baseline = try await reference(asset)
            let observations = try await measure(asset, sync: baseline.sync)
            try await thumbnails(asset, in: folder)
            guard try identify(file) == identity else { throw Problem("Movie changed during the probe.") }
            for (name, rows) in [("reference.csv", baseline.rows), ("measurements.csv", observations)] {
                try Data((rows.joined(separator: "\n") + "\n").utf8)
                    .write(to: folder.appendingPathComponent(name), options: .withoutOverwriting)
            }
            print("Recorded \(count) reference pictures and \(observations.count - 1) requests for \(identity).")
        } catch {
            FileHandle.standardError.write(Data("Frame 43 probe failed: \(error.localizedDescription)\n".utf8))
            exit(1)
        }
    }
}
