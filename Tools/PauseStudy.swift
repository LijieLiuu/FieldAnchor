import AVFoundation
import Foundation

/// Boundary challenge, not a model of how often a person pauses at these times.
/// All measurements refer to the player clock. There is no display layer.
@main @MainActor
enum PauseStudy {
    enum Problem: Error { case unsupported, didNotAdvance, didNotPark, changedSelection }

    static func main() async {
        do {
            guard #available(macOS 26, *), CommandLine.arguments.count > 1 else { throw Problem.unsupported }
            print("input,format,rate,frameBoundary,leadUs,heldUs,selectedIndex,playerValue,playerScale,playerIndex,extraSeeks,readyUs")
            for (id, path) in CommandLine.arguments.dropFirst().enumerated() {
                try await measure(URL(fileURLWithPath: path), id: id)
            }
        } catch {
            FileHandle.standardError.write(Data("Pause trial failed (\(error)).\n".utf8))
            exit(1)
        }
    }

    @available(macOS 26, *)
    private static func measure(_ url: URL, id: Int) async throws {
        let source = try await TakeMovie.inspect(url)
        guard source.take.duration >= 1,
              let movie = MoviePlayback(file: ScopedFile(url), duration: source.take.duration,
                                        format: source.format) else { throw Problem.unsupported }
        defer { movie.close() }
        let end = MovieFrameTime.timestamp(movie.duration)
        let lastIndex = Int64(MovieFrameTime.frameCount(until: end) - 1)
        // Cross all three 30 Hz residues near the start and end of the first second.
        // Rotate through 0–690 µs of requested wall-clock lead. The actual pause
        // can run late. Keep every trial including those overshoots.
        let rates = [0.25, 1.0, 4.0]
        for step in 0..<70 {
            let lead = (step * 31) % 70 * 10
            for r in 0..<3 {
                let rate = rates[(r + step) % 3]
                let boundary = (step.isMultiple(of: 2) ? 3 : 27) + (r + 2 * step) % 3
                let t = Double(boundary) / 30
                movie.setRate(rate)
                movie.seek(t - 0.006 * rate)
                try await waitForParking(movie)
                let deadline = ContinuousClock.now + .seconds(2)
                let trigger = t - rate * Double(lead) / 1_000_000
                movie.play()
                while true {
                    let tick = movie.player.currentTime()
                    guard tick.isNumeric, !movie.failed, ContinuousClock.now < deadline else {
                        throw Problem.didNotAdvance
                    }
                    if tick.seconds >= trigger { break }
                    // Yield until the last millisecond, then poll only for this experiment.
                    if tick.seconds < trigger - rate * 0.001 {
                        try await Task.sleep(for: .microseconds(500))
                    }
                }
                let prior = movie.issuedSeeks
                let start = ContinuousClock.now
                movie.pause()
                let held = movie.time
                let selected = MovieFrameTime(at: held, duration: movie.duration).index
                try await waitForParking(movie)
                let ready = start.duration(to: .now).components
                let elapsed = ready.seconds * 1_000_000 + ready.attoseconds / 1_000_000_000_000
                try await Task.sleep(for: .milliseconds(21))
                let tick = movie.player.currentTime()
                guard held == movie.time, tick.isNumeric, !movie.failed, !movie.playing,
                      movie.player.rate == 0 else { throw Problem.changedSelection }
                // On an overshoot to the exact end, the final picture stays visible.
                let parked = min(lastIndex, tick.convertScale(30, method: .roundTowardNegativeInfinity).value)
                let heldUs = Int64((held * 1_000_000).rounded())
                print("\(id),\(source.format.rawValue),\(rate),\(boundary),\(lead),\(heldUs),\(selected)," +
                      "\(tick.value),\(tick.timescale),\(parked),\(movie.issuedSeeks - prior),\(elapsed)")
            }
        }
    }

    private static func waitForParking(_ movie: MoviePlayback) async throws {
        let deadline = ContinuousClock.now + .seconds(3)
        while movie.target != nil {
            guard ContinuousClock.now < deadline else { throw Problem.didNotPark }
            try await Task.sleep(for: .microseconds(100))
        }
        guard !movie.failed else { throw Problem.didNotPark }
    }
}
