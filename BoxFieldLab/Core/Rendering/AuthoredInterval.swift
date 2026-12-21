import Foundation

/// A comparison belongs to the paused take and filter, even if another
/// window later takes over playback. Moving the local cursor never seeks.
struct AuthoredInterval: Identifiable, Sendable {
    let id = UUID()
    let selection: StereoMovieFrame
    let format: TakeMovie.Format
    let replay: PreparedReplay
    let first: Int64
    let boundary: Int64
    let paused: Int64
    var filterName: String {
        let params = replay.parameters
        let preset = StabilizerPreset.matching(params)?.label ?? "Custom"
        let orientation = params.keepsTilt(for: replay.take.kind)
            ? (params.turnModel?.rawValue.capitalized ?? "Standard") : "Upright"
        return preset + " · " + orientation
    }

    var number: Int { selection.timing.index + 1 }
    var hasNext: Bool { number < selection.timing.count }
    var last: Int64 { hasNext ? boundary - 1 : boundary }

    init(file: ScopedFile, format: TakeMovie.Format, replay: PreparedReplay, time: Double) {
        self.format = format
        self.replay = replay
        let frame = StereoMovieFrame(file: file, take: replay.take, time: time)
        selection = frame
        let t = frame.timing
        first = ReplayTime.elapsedMicroseconds(t.poseSampleTime)
        let next = t.index + 1
        boundary = ReplayTime.elapsedMicroseconds(next < t.count ? MovieFrameTime.poseTime(for: next) : replay.duration)
        paused = ReplayTime.elapsedMicroseconds(t.time)
    }

    func cursor(at fraction: Double) -> Int64 {
        guard fraction.isFinite else { return paused }
        return first + Int64((min(1, max(0, fraction)) * Double(last - first)).rounded())
    }

    /// Only reports strictly after frame start can change its prediction.
    /// An event at the next picture belongs to the next inspector.
    var lastReportFrame: SpatialTake.Frame? {
        let frames = replay.take.frames
        var i = replay.index(at: Double(last) / 1_000_000)
        if frames[i].event == .end { i -= 1 }
        guard i >= 0, frames[i].timeUs > first else { return nil }
        return frames[i]
    }

    var lastReport: Int64? { lastReportFrame.map { Int64($0.timeUs) } }

    func centerChange(at position: Int64) -> PreparedReplay.CenterChange? {
        guard (first...last).contains(position) else { return nil }
        return replay.centerChange(from: selection.timing.poseSampleTime,
                                   to: Double(position) / 1_000_000)
    }

    func motion(at position: Int64) -> (centerMM: Float, degrees: Float)? {
        guard (first...last).contains(position) else { return nil }
        return replay.motion(from: selection.timing.poseSampleTime,
                             to: replay.sample(at: Double(position) / 1_000_000))
    }
}

/// A window-local, read-only demonstration. Keep both selections stable
/// across redraws and give each decode its own identity when switching.
struct FrameInputExample: Sendable {
    enum Phase: String, CaseIterable {
        case cruise = "Cruise"
        case stop = "Stop"
    }

    enum Problem: LocalizedError {
        case different
        var errorDescription: String? {
            "The motion example needs the standard 60 Hz Delivery delay movie included with FieldAnchor."
        }
    }

    let cruise: AuthoredInterval
    let stop: AuthoredInterval

    func interval(for phase: Phase) -> AuthoredInterval {
        phase == .cruise ? cruise : stop
    }

    #if compiler(>=6.2)
    @concurrent
    #endif
    nonisolated static func open(_ file: ScopedFile) async throws -> Self {
        guard let asset = file.movieAsset else { throw Problem.different }
        _ = try await file.originalMovieStamp()
        let source = try await TakeMovie.inspect(asset: asset)
        try Task.checkCancellation()
        // Never put a rehearsed label on an arbitrary take of the same length.
        guard source.format == .standard,
              source.take == (try TrackingScenario.delayedSlide.makeTake(hz: 60)) else {
            throw Problem.different
        }
        let replay = PreparedReplay(source.take)
        // Each cue is the only report strictly between successive 30 Hz starts.
        func held(at index: Int) -> AuthoredInterval {
            AuthoredInterval(file: file, format: .standard, replay: replay,
                             time: source.take.frames[index].seconds)
        }
        return Self(cruise: held(at: 91), stop: held(at: 127))
    }
}
