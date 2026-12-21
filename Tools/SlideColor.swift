// Standalone macOS 26 experiment for the shipped Slide-60.mov. See slide-color.py.
// Compare two ways to draw the very same generated image against a sequential reader.
import AVFoundation
import CoreImage
import CryptoKit
import Darwin
import Foundation

private let width = 1280, height = 720
private let bounds = CGRect(x: 0, y: 0, width: width, height: height)
private let count = 180
private let context = CIContext(options: [.cacheIntermediates: false])
private let sRGB = CGColorSpace(name: CGColorSpace.sRGB)

private struct Problem: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

private func sha256(_ data: Data) -> String {
    SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
}

private func verify(_ file: URL) throws {
    let size = 2_734_021
    let info = try file.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
    guard info.isRegularFile == true, info.fileSize == size else { throw Problem("Choose the shipped Slide-60.mov.") }
    let stream = try FileHandle(forReadingFrom: file)
    defer { try? stream.close() }
    guard let data = try stream.read(upToCount: size + 1), data.count == size,
          sha256(data) == "b14a79039cb3510f07614c6a4dc2e7bb783e5eec31a30707c4703fa9394f6f0c"
    else { throw Problem("Unexpected Slide-60.mov digest.") }
}

private func asset(_ url: URL) -> AVURLAsset {
    AVURLAsset(url: url, options: [
        AVURLAssetPreferPreciseDurationAndTimingKey: true,
        AVURLAssetReferenceRestrictionsKey: NSNumber(value: AVAssetReferenceRestrictions.forbidAll.rawValue)
    ])
}

private func generator(_ asset: AVURLAsset, exact: Bool) -> AVAssetImageGenerator {
    let result = AVAssetImageGenerator(asset: asset)
    if exact {
        result.requestedTimeToleranceBefore = .zero
        result.requestedTimeToleranceAfter = .zero
    }
    return result
}

// Same full-resolution, nondeferred conversion as MovieFrame.swift.
private func normalized(_ image: CIImage) throws -> CGImage {
    guard let sRGB, image.extent == bounds,
          let result = context.createCGImage(image, from: bounds, format: .RGBA8, colorSpace: sRGB, deferred: false)
    else { throw Problem("Cannot normalize to 720p sRGB.") }
    return result
}

// Mirror StereoPixelError's destination. Compare RGB only. Force the skipped
// byte to opaque in a copy before checking SlideProof's RGBA8 hashes.
private struct Raster {
    private let bitmap: CGContext
    private let bytes: UnsafePointer<UInt8>

    init(_ image: CGImage) throws {
        guard image.width == width, image.height == height, let sRGB,
              let bitmap = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                     bytesPerRow: width * 4, space: sRGB,
                                     bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
        else { throw Problem("Cannot create RGBX raster.") }
        bitmap.draw(image, in: bounds)
        guard let data = bitmap.data else { throw Problem("Missing bitmap storage.") }
        self.bitmap = bitmap
        bytes = UnsafePointer(data.assumingMemoryBound(to: UInt8.self))
    }

    var witness: UInt8 { withExtendedLifetime(bitmap) { bytes[width * height * 4 - 4] } }

    func digest() -> String {
        var data = withExtendedLifetime(bitmap) { Data(bytes: bytes, count: width * height * 4) }
        data.withUnsafeMutableBytes { (pixels: UnsafeMutableRawBufferPointer) in
            for i in stride(from: 3, to: pixels.count, by: 4) { pixels[i] = 255 }
        }
        return sha256(data)
    }

    func differences(from reference: Self) -> String {
        withExtendedLifetime((bitmap, reference.bitmap)) {
            let source = reference.bytes
            var peak = 0, squared = 0, changed = 0
            var red = 0, green = 0, blue = 0, positive = 0, negative = 0
            for i in stride(from: 0, to: width * height * 4, by: 4) {
                let r = Int(bytes[i]) - Int(source[i])
                let g = Int(bytes[i + 1]) - Int(source[i + 1])
                let b = Int(bytes[i + 2]) - Int(source[i + 2])
                if r == 0 && g == 0 && b == 0 { continue }
                changed += 1
                red += r != 0 ? 1 : 0
                green += g != 0 ? 1 : 0
                blue += b != 0 ? 1 : 0
                positive += (r > 0 ? 1 : 0) + (g > 0 ? 1 : 0) + (b > 0 ? 1 : 0)
                negative += (r < 0 ? 1 : 0) + (g < 0 ? 1 : 0) + (b < 0 ? 1 : 0)
                squared += r * r + g * g + b * b
                peak = max(peak, abs(r), abs(g), abs(b))
            }
            return "\(peak),\(squared),\(changed),\(red),\(green),\(blue),\(positive),\(negative)"
        }
    }
}

// A measures the handoff floor. B normalizes before drawing. Keep construction
// and the consumer draw separate as the latter can absorb conversion work.
@inline(never) private func prepare(_ image: CGImage, convert: Bool) throws -> CGImage {
    if convert { return try normalized(CIImage(cgImage: image)) }
    return image
}

private struct Measurement {
    let raster: Raster
    let makeNS, drawNS: UInt64
    let witness: UInt8
}

@inline(never) private func measure(_ image: CGImage, convert: Bool) throws -> Measurement {
    let start = DispatchTime.now().uptimeNanoseconds
    let prepared = try prepare(image, convert: convert)
    let split = DispatchTime.now().uptimeNanoseconds
    let raster = try Raster(prepared)
    let witness = raster.witness
    let end = DispatchTime.now().uptimeNanoseconds
    return Measurement(raster: raster, makeNS: split - start, drawNS: end - split, witness: witness)
}

private struct Example {
    let image: CGImage
    let index, target: Int
    let prefix: String

    init(_ family: String, _ exact: Bool, _ request: CMTime, _ answer: (CGImage, CMTime)) throws {
        let time = answer.1
        let ticks = request.convertScale(60_000, method: .default)
        let start = time.convertScale(30, method: .default)
        guard request == ticks, time.isNumeric, time.epoch == 0, time == start,
              (0..<count).contains(Int(start.value))
        else { throw Problem("Off-grid \(family) reply \(time) to \(ticks.value) ticks.") }
        image = answer.0
        index = Int(start.value)
        target = Int(ticks.value / 2000)
        prefix = "\(family),\(exact ? "exact" : "default"),\(ticks.value),\(index)"
    }
}

private struct Study {
    var pixels = ["caseName,policy,request,actual,reference,comparison,path,peak,sse,pixels,r,g,b,positive,negative"]
    var timing = ["index,phase,order,makeA_ns,drawA_ns,makeB_ns,drawB_ns,witness"]
    var hashes = ["index,refRGBA,ARGBA,BRGBA"]
    private var digests = [String]()
    private var previous: Raster?
    private var retained = [Int: Raster]()

    private mutating func paired(_ image: CGImage, index: Int, phase: Int) throws -> (Raster, Raster) {
        let reversed = !(index + phase).isMultiple(of: 2)
        let first = try measure(image, convert: reversed)
        let second = try measure(image, convert: !reversed)
        let (a, b) = reversed ? (second, first) : (first, second)
        timing.append("\(index),\(phase),\(reversed ? "BA" : "AB"),\(a.makeNS),\(a.drawNS),"
                      + "\(b.makeNS),\(b.drawNS),\(a.witness)^\(b.witness)")
        return (a.raster, b.raster)
    }

    private mutating func compare(_ prefix: String, _ reference: Raster, _ pair: (Raster, Raster)) {
        pixels.append(prefix + ",A," + pair.0.differences(from: reference))
        pixels.append(prefix + ",B," + pair.1.differences(from: reference))
    }

    private func readerImage(_ surface: CVReadOnlyPixelBuffer, at index: Int) throws -> CGImage {
        try surface.withUnsafeBuffer { buffer in
            guard CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_32BGRA
            else { throw Problem("Expected BGRA at \(index).") }
            return try normalized(CIImage(cvPixelBuffer: buffer))
        }
    }

    mutating func grid(_ index: Int, _ surface: CVReadOnlyPixelBuffer, _ image: CGImage) throws {
        let source = try readerImage(surface, at: index)
        let reference = try Raster(source)
        if index == 0 {
            let converted = try prepare(image, convert: true)
            for (name, picture) in [("Reader", source), ("Generator", image), ("Normalized", converted)] {
                let profile = String(describing: picture.colorSpace?.name)
                print("\(name) profile at 0: \(profile), bitmap \(picture.bitmapInfo.rawValue)")
            }
            for phase in -16..<0 { _ = try paired(image, index: index, phase: phase) }
        }
        let first = try paired(image, index: index, phase: 0)
        let repeatPair = try paired(image, index: index, phase: 1)
        let prefix = "grid,exact,\(index * 2000),\(index)"
        compare(prefix + ",\(index),reported", reference, first)
        compare(prefix + ",\(index),reversed", reference, repeatPair)
        if let previous { compare(prefix + ",\(index - 1),previous", previous, first) }
        let digest = reference.digest()
        digests.append(digest)
        hashes.append("\(index),\(digest),\(first.0.digest()),\(first.1.digest())")
        previous = reference
        if [29, 43, 45, 58, 63].contains(index) { retained[index] = reference }
    }

    // The five cached references are an optimization. If a generator picks a
    // different picture, one more continuous pass recovers all missing indices.
    // Verify every digest before comparing any of the eight examples.
    mutating func examples(_ answers: [Example], file: URL) async throws {
        let missing = Set(answers.map(\.index)).subtracting(retained.keys)
        if !missing.isEmpty {
            print("Rechecking the full decode for new indices \(missing.sorted()).")
            try await scan(asset(file)) { index, surface in
                try autoreleasepool {
                    let reference = try Raster(readerImage(surface, at: index))
                    guard reference.digest() == digests[index] else {
                        throw Problem("Second decode changed at index \(index).")
                    }
                    if missing.contains(index) { retained[index] = reference }
                }
            }
        }
        for result in answers {
            guard let reference = retained[result.index], let intended = retained[result.target]
            else { throw Problem("Missing reference for \(result.prefix).") }
            try autoreleasepool {
                let a = try measure(result.image, convert: false)
                let b = try measure(result.image, convert: true)
                let pair = (a.raster, b.raster)
                compare(result.prefix + ",\(result.index),reported", reference, pair)
                compare(result.prefix + ",\(result.target),intended", intended, pair)
            }
        }
    }
}

private func scan(_ source: AVURLAsset, visit: (Int, CVReadOnlyPixelBuffer) async throws -> Void) async throws {
    let tracks = try await source.loadTracks(withMediaType: .video)
    guard tracks.count == 1 else { throw Problem("Expected one video track.") }
    let reader = try AVAssetReader(asset: source)
    let output = AVAssetReaderTrackOutput(track: tracks[0], outputSettings: [
        kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA
    ])
    let provider = reader.outputProvider(for: output)
    try reader.start()
    defer { if reader.status == .reading { reader.cancelReading() } }

    for i in 0..<count {
        let request = CMTime(value: Int64(i), timescale: 30)
        guard let sample = try await provider.next(), sample.presentationTimeStamp == request,
              case let .pixelBuffer(surface) = sample.content else { throw Problem("Reader mismatch at \(i).") }
        try await visit(i, surface)
    }
    guard try await provider.next() == nil, reader.status == .completed else { throw Problem("Incomplete decode.") }
}

private func run(_ file: URL, _ folder: URL) async throws {
    try verify(file)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
    let source = asset(file)
    let exact = generator(asset(file), exact: true)
    var study = Study()
    try await scan(source) { i, surface in
        let request = CMTime(value: Int64(i), timescale: 30)
        let (image, actual) = try await exact.image(at: request)
        guard actual == request else { throw Problem("Grid \(i) returned \(actual).") }
        try autoreleasepool { try study.grid(i, surface, image) }
    }
    var answers = [Example]()
    let pairs = [
        ("starts", CMTime(value: 45, timescale: 30), CMTime(value: 63, timescale: 30)),
        ("tick", CMTime(value: 87_000, timescale: 60_000), CMTime(value: 87_001, timescale: 60_000))
    ]
    for (name, first, last) in pairs {
        for zero in [false, true] {
            let images = generator(asset(file), exact: zero)
            let a = try await images.image(at: first)
            let b = try await images.image(at: last)
            answers.append(try Example(name, zero, first, a))
            answers.append(try Example(name, zero, last, b))
        }
    }
    try await study.examples(answers, file: file)
    try verify(file)
    for (name, rows) in [("pixels", study.pixels), ("timing", study.timing), ("hashes", study.hashes)] {
        try Data((rows.joined(separator: "\n") + "\n").utf8)
            .write(to: folder.appendingPathComponent(name + ".csv"), options: .withoutOverwriting)
    }
}

@main enum SlideColor {
    static func main() async {
        do {
            let args = CommandLine.arguments
            guard args.count == 3 else { throw Problem("Usage: SlideColor Slide-60.mov NEW_DIRECTORY") }
            try await run(URL(fileURLWithPath: args[1]), URL(fileURLWithPath: args[2], isDirectory: true))
        } catch {
            FileHandle.standardError.write(Data("Slide color probe failed: \(error.localizedDescription)\n".utf8))
            exit(1)
        }
    }
}
