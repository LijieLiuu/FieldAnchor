import AVFoundation
import CryptoKit
import Darwin
import Foundation
import VideoToolbox

/// Exercise independent readers as several windows can. A caller outside
/// the Swift process enforces the deadline if the worker pool is exhausted.
@main struct ReaderBurst {
    private struct Failure: LocalizedError {
        let errorDescription: String?
        init(_ message: String) { errorDescription = message }
    }

    @available(macOS 26, *)
    private enum Request: Sendable {
        case interval(StereoMovieFrame)
        case pair(StereoMovieFrame)
        case base(ExternalStereoMovie, Int)

        func pictures() async throws -> [CGImage] {
            switch self {
            case .interval(let frame):
                let images = try await frame.timingImages(format: .standard)
                guard let next = images.following else { throw Failure("Missing successor.") }
                return [images.active, next]
            case .pair(let frame):
                let images = try await frame.decode()
                return [images.left, images.right]
            case let .base(movie, index):
                return [try await movie.timingImage(index)]
            }
        }
    }

    private static func digest(_ image: CGImage) throws -> SHA256.Digest {
        let row = image.width * 4, stride = image.bytesPerRow
        guard image.bitsPerPixel == 32, image.colorSpace?.name == CGColorSpace.sRGB,
              let bytes = image.dataProvider?.data as Data?, row > 0, row <= stride,
              image.height > 0, image.height <= bytes.count / stride else { throw MovieProblem.pixels }
        if row == stride { return SHA256.hash(data: bytes.prefix(image.height * row)) }
        var hash = SHA256()
        for y in 0..<image.height { hash.update(data: bytes[y * stride..<(y * stride + row)]) }
        return hash.finalize()
    }

    @available(macOS 26, *)
    private static func prepare(_ paths: [String], width: Int) async throws -> [Request] {
        var jobs = [Request]()
        guard VTIsStereoMVHEVCDecodeSupported() else { throw StereoMovieFrame.Problem.decoder }
        for i in 0..<width {
            let k = i % 4
            let file = ScopedFile(URL(fileURLWithPath: paths[min(k, 2)]))
            if k >= 2 {
                let clip = try await ExternalStereoMovie.open(file, policy: .baseOnly)
                jobs.append(.base(clip, (11 + 47 * i) % clip.timestamps.count))
            } else {
                let take = try await file.take()
                let frame = StereoMovieFrame(file: file, take: take, time: 0)
                let last = frame.timing.count - 1
                guard last > 0, let selected = frame.selecting((19 + 37 * i) % last)
                else { throw Failure("Choose a take with at least two frames.") }
                jobs.append(k == 0 ? .interval(selected) : .pair(selected))
            }
        }
        return jobs
    }

    @available(macOS 26, *)
    private static func run() async throws {
        let args = Array(CommandLine.arguments.dropFirst())
        guard args.count == 5, let width = Int(args[3]), [4, 8, 16, 32].contains(width),
              let rounds = Int(args[4]), (1...100).contains(rounds) else {
            throw Failure("Pass standard, spatial and external movies, width (4/8/16/32) and rounds (1–100).")
        }
        let jobs = try await prepare(Array(args.prefix(3)), width: width)
        var serial = [[SHA256.Digest]]()
        for job in jobs { serial.append(try await job.pictures().map(digest)) }
        let expected = serial
        // Pin the ordered serial references across policies and processes.
        var reference = SHA256()
        for row in expected {
            for hash in row { reference.update(data: Data(hash)) }
        }
        let checksum = reference.finalize().map { String(format: "%02x", $0) }.joined()
        let clock = ContinuousClock()
        let start = clock.now
        var latencies = [Duration]()
        for _ in 0..<rounds {
            try await withThrowingTaskGroup(of: Duration.self) { group in
                for (i, job) in jobs.enumerated() {
                    // Count time waiting for a Swift worker as well as admission.
                    let requested = clock.now
                    group.addTask {
                        let images = try await job.pictures()
                        let elapsed = requested.duration(to: clock.now)
                        guard try images.map(digest) == expected[i] else {
                            throw Failure("Concurrent request \(i) disagreed with its serial decode.")
                        }
                        return elapsed
                    }
                }
                for try await elapsed in group { latencies.append(elapsed) }
            }
        }
        let wall = start.duration(to: clock.now)
        var usage = rusage()
        guard latencies.count == width * rounds, getrusage(RUSAGE_SELF, &usage) == 0 else {
            throw Failure("Incomplete burst measurements.")
        }
        latencies.sort()
        func ms(_ d: Duration) -> String { String(format: "%.3f", d / .milliseconds(1)) }
        let n = latencies.count
        let median = (latencies[(n - 1) / 2] + latencies[n / 2]) / 2
        let p95 = latencies[(n * 95 + 99) / 100 - 1]
        let pictures = expected.reduce(0) { $0 + $1.count } * rounds
        print("\(width),\(rounds),\(n),\(pictures),\(ms(wall)),\(ms(median)),\(ms(p95)),\(ms(latencies[n - 1])),\(usage.ru_maxrss),\(checksum)")
    }

    static func main() async {
        do {
            guard #available(macOS 26, *) else { throw Failure("Requires macOS 26 or later.") }
            try await run()
        } catch {
            FileHandle.standardError.write(Data("Reader burst failed. \(error.localizedDescription)\n".utf8))
            exit(1)
        }
    }
}
