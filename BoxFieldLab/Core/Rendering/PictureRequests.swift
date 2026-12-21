import AVFoundation
import CoreImage

/// A thumbnail experiment on the verified motion example only. Playback
/// and the frame inspector continue to use their own exact sample paths.
struct PictureRequests: Sendable {
    enum Tolerance: String, CaseIterable, Sendable {
        case standard = "Default"
        case zero = "Zero tolerance"
    }

    enum Comparison: String, CaseIterable, Sendable {
        case starts = "Two starts"
        case tick = "One tick"

        func times(_ example: FrameInputExample) -> (CMTime, CMTime) {
            switch self {
            case .starts:
                return (example.cruise.selection.timing.pts, example.stop.selection.timing.pts)
            case .tick:
                // Slide-60 has sync starts at indices 29 and 58. Move a single
                // media tick beyond their midpoint, still inside index 43.
                // Neither request passes through the pose clock.
                return (CMTime(value: 87_000, timescale: 60_000), CMTime(value: 87_001, timescale: 60_000))
            }
        }
    }

    struct Picture: Sendable {
        let requested: CMTime
        let index: Int
        let image: CGImage
        // A request inside a picture can select the correct image and
        // still have a nonzero offset from its presentation start.
        var target: Int { Int(requested.convertScale(MovieFrameTime.fps, method: .roundTowardNegativeInfinity).value) }
        var shift: Int { index - target }
        var start: CMTime { CMTime(value: Int64(index), timescale: MovieFrameTime.fps) }
        var offsetMS: Double { (start - requested).seconds * 1_000 }
    }

    let first: Picture
    let second: Picture
    var sameStart: Bool { first.index == second.index }
    var bothMatched: Bool { first.shift == 0 && second.shift == 0 }
    var separationMS: Double { abs((second.start - first.start).seconds) * 1_000 }

    /// Keep a common one-second scale when switching tolerances. Expand
    /// symmetrically if this system selects a more distant picture.
    var chartRange: ClosedRange<Double> {
        let center = (first.requested.seconds + second.requested.seconds) / 2
        let radius = max(0.5, abs(first.start.seconds - center), abs(second.start.seconds - center))
        return (center - radius)...(center + radius)
    }

    /// A rounded time could falsely vindicate an off-grid reply. Compare
    /// exactly, including when the generator uses a different timescale.
    static func index(for time: CMTime, count: Int) -> Int? {
        guard time.isNumeric, time.epoch == 0, time >= .zero, count > 0,
              time < CMTime(value: Int64(count), timescale: MovieFrameTime.fps) else { return nil }
        let tick = time.convertScale(MovieFrameTime.fps, method: .roundTowardZero)
        return time == tick ? Int(tick.value) : nil
    }

    @available(macOS 26, visionOS 26, *)
    static func read(_ example: FrameInputExample, tolerance: Tolerance,
                     comparison: Comparison = .starts, pool: MovieReaderPool = .shared) async throws -> Self {
        try await pool.read {
            let file = example.cruise.selection.file
            guard file === example.stop.selection.file, let asset = file.movieAsset else {
                throw FrameInputExample.Problem.different
            }
            let stamp = try await file.originalMovieStamp()
            guard try ScopedFile.MovieStamp(file.url) == stamp else { throw StereoMovieFrame.Problem.changed }
            let generator = AVAssetImageGenerator(asset: asset)
            if tolerance == .zero {
                generator.requestedTimeToleranceBefore = .zero
                generator.requestedTimeToleranceAfter = .zero
            }

            // Each comparison owns one generator and one slot. The current
            // call may finish after cancellation. Drop it before a second
            // request or any UI publication.
            let count = example.cruise.selection.timing.count
            func ask(_ request: CMTime) async throws -> Picture {
                try Task.checkCancellation()
                let (image, time) = try await generator.image(at: request)
                try Task.checkCancellation()
                guard let index = index(for: time, count: count), (320...1920).contains(image.width),
                      image.width * 9 == image.height * 16 else {
                    throw StereoMovieFrame.Problem.picture
                }
                let display: CGImage
                do {
                    display = try autoreleasepool {
                        try StereoMovieFrame.displayImage(CIImage(cgImage: image), width: image.width, height: image.height)
                    }
                } catch StereoMovieFrame.Problem.frame {
                    throw StereoMovieFrame.Problem.picture
                }
                try Task.checkCancellation()
                return Picture(requested: request, index: index, image: display)
            }
            let times = comparison.times(example)
            let first = try await ask(times.0)
            let second = try await ask(times.1)
            guard try ScopedFile.MovieStamp(file.url) == stamp else { throw StereoMovieFrame.Problem.changed }
            return Self(first: first, second: second)
        }
    }
}
