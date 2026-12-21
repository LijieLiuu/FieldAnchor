import AVFoundation

/// A thumbnail experiment on the verified motion example only. Playback
/// and the frame inspector continue to use their own exact sample paths.
struct PictureRequests: Sendable {
    enum Tolerance: String, CaseIterable, Sendable {
        case standard = "Default"
        case zero = "Zero tolerance"
    }

    struct Picture: Sendable {
        let requested: MovieFrameTime
        let index: Int
        let image: CGImage
        var shift: Int { index - requested.index }
        var offsetMS: Double { Double(shift) * 1_000 / Double(MovieFrameTime.fps) }
        var seconds: Double { Double(index) / Double(MovieFrameTime.fps) }
    }

    let cruise: Picture
    let stop: Picture
    var sameStart: Bool { cruise.index == stop.index }
    var bothMatched: Bool { cruise.shift == 0 && stop.shift == 0 }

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
                     pool: MovieReaderPool = .shared) async throws -> Self {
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
            func ask(_ timing: MovieFrameTime) async throws -> Picture {
                try Task.checkCancellation()
                let (image, time) = try await generator.image(at: timing.pts)
                try Task.checkCancellation()
                guard let index = index(for: time, count: timing.count) else {
                    throw StereoMovieFrame.Problem.picture
                }
                return Picture(requested: timing, index: index, image: image)
            }
            let cruise = try await ask(example.cruise.selection.timing)
            let stop = try await ask(example.stop.selection.timing)
            guard try ScopedFile.MovieStamp(file.url) == stamp else { throw StereoMovieFrame.Problem.changed }
            return Self(cruise: cruise, stop: stop)
        }
    }
}
