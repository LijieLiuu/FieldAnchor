import AVFoundation
import CoreGraphics
import Darwin
import Foundation

/// Each timed process reads the same locally generated moving Hidden Stop frame.
@main enum FrameReviewCost {
    private enum Failure: Error { case arguments, fixture, raster, mismatch, memory }
    private static let time = 1.6
    private static let warmups = 3
    private static let samples = 9

    static func main() async {
        do {
            let args = CommandLine.arguments
            guard args.count >= 3, let width = Int(args[2]), [1280, 1920].contains(width) else {
                throw Failure.arguments
            }
            let movie = URL(fileURLWithPath: "\(width).mov")
            let photo = URL(fileURLWithPath: "\(width).heic")
            if args[1] == "prepare" {
                let take = try TrackingScenario.hiddenStop.makeTake()
                try await TakeMovie(PreparedReplay(take), format: .spatial, width: width).write(to: movie)
                let frame = StereoMovieFrame(file: ScopedFile(movie), take: take, time: time)
                let still = try await StereoStill(frame: frame)
                let saved = try await still.prepare(quality: .standard)
                try saved.data.write(to: photo, options: .withoutOverwriting)
                return
            }
            guard args.count == 5, ["ordinary-scalar", "ordinary-simd", "resolved-scalar", "resolved-simd"].contains(args[1])
            else { throw Failure.arguments }
            let take = try await TakeMovie.inspect(movie).take
            let frame = StereoMovieFrame(file: ScopedFile(movie), take: take, time: time)
            let pair = try await frame.decode()
            guard frame.timing.index == 48, pair.left.width == width, pair.left.height == width * 9 / 16
            else { throw Failure.fixture }
            let input = try Data(contentsOf: photo)
            let fields = try await run(pair, input, resolved: args[1].hasPrefix("resolved"),
                                       vector: args[1].hasSuffix("simd"))
            print(([args[2], args[3], args[4], args[1], String(input.count)] + fields).joined(separator: ","))
        } catch {
            FileHandle.standardError.write(Data("Frame review benchmark failed (\(error)).\n".utf8))
            exit(1)
        }
    }

    // Independent 8-bit sRGB reference. The skip byte stays untouched. Track
    // the first largest channel delta before the fixed 16× display gain.
    private static func scalar(_ source: CGImage, _ photo: CGImage) throws -> StereoPixelError {
        let w = source.width, h = source.height
        guard w == photo.width, h == photo.height, let space = CGColorSpace(name: CGColorSpace.sRGB)
        else { throw Failure.raster }
        func draw(_ image: CGImage) throws -> CGContext {
            guard let context = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8,
                                          bytesPerRow: 4 * w, space: space,
                                          bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
            else { throw Failure.raster }
            context.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
            return context
        }
        let a = try draw(source), b = try draw(photo)
        guard let left = a.data?.assumingMemoryBound(to: UInt8.self),
              let right = b.data?.assumingMemoryBound(to: UInt8.self) else { throw Failure.raster }
        defer { withExtendedLifetime((a, b)) {} }
        var sum = 0, peak = 0, px = 0, py = 0
        for y in 0..<h {
            if y.isMultiple(of: 32) { try Task.checkCancellation() }
            for x in 0..<w {
                let start = 4 * (y * w + x)
                for i in start..<(start + 3) {
                    let delta = abs(Int(left[i]) - Int(right[i]))
                    sum += delta * delta
                    if delta > peak {
                        peak = delta
                        px = x
                        py = y
                    }
                    left[i] = UInt8(clamping: 16 * delta)
                }
            }
        }
        guard let map = a.makeImage() else { throw Failure.raster }
        return StereoPixelError(map: map, rms: sqrt(Double(sum) / Double(3 * w * h)),
                                peak: peak, peakX: px, peakY: py)
    }

    private static func verify(_ actual: StereoPixelError, _ expected: StereoPixelError) throws {
        guard actual.rms.bitPattern == expected.rms.bitPattern, actual.peak == expected.peak,
              actual.peakX == expected.peakX, actual.peakY == expected.peakY,
              actual.map.width == expected.map.width, actual.map.height == expected.map.height,
              actual.map.bitmapInfo == expected.map.bitmapInfo,
              actual.map.bytesPerRow == expected.map.bytesPerRow,
              let a = actual.map.dataProvider?.data, let b = expected.map.dataProvider?.data,
              CFDataGetLength(a) == actual.map.bytesPerRow * actual.map.height, CFEqual(a, b)
        else { throw Failure.mismatch }
    }

    private static func peakRSS() throws -> Int {
        var usage = rusage()
        guard getrusage(RUSAGE_SELF, &usage) == 0 else { throw Failure.memory }
        return usage.ru_maxrss
    }

    private static func run(_ pair: StereoInspection, _ data: Data,
                            resolved: Bool, vector: Bool) async throws -> [String] {
        func compare(_ source: CGImage, _ photo: CGImage) async throws -> StereoPixelError {
            if vector { return try await StereoPixelError.measure(source, photo) }
            return try scalar(source, photo)
        }
        func metrics(_ result: StereoPixelError) -> [String] {
            [String(result.rms), String(result.peak), String(result.peakX), String(result.peakY)]
        }
        var durations = [[UInt64]]()
        var signature: [String]?
        let before = try peakRSS()
        for i in 0..<(warmups + samples) {
            try await Task.sleep(for: .milliseconds(25))
            let start = DispatchTime.now().uptimeNanoseconds
            let decoded = try await StereoInspection.analyze(data, forComparison: resolved)
            let opened = DispatchTime.now().uptimeNanoseconds
            let left = try await compare(pair.left, decoded.left)
            let first = DispatchTime.now().uptimeNanoseconds
            let right = try await compare(pair.right, decoded.right)
            let end = DispatchTime.now().uptimeNanoseconds
            withExtendedLifetime((decoded, left, right)) {}
            let current = [String(decoded.matches.count)] + metrics(left) + metrics(right)
            if let signature, signature != current { throw Failure.mismatch }
            signature = current
            guard i >= warmups else { continue }
            durations.append([opened - start, first - opened, end - first, first - start, end - start])
            guard durations.count == samples else { continue }
            // Check both maps after the memory and timing samples.
            let highWater = try peakRSS()
            let reference = try await StereoInspection.analyze(data, forComparison: false)
            guard reference.matches == decoded.matches, reference.coverage.unmatched == decoded.coverage.unmatched
            else { throw Failure.mismatch }
            try verify(left, scalar(pair.left, reference.left))
            try verify(right, scalar(pair.right, reference.right))
            let medians = durations[0].indices.map { column in
                String(Double(durations.map { $0[column] }.sorted()[samples / 2]) / 1e6)
            }
            return [String(samples), String(before), String(highWater)] + medians + current
        }
        throw Failure.arguments
    }
}
