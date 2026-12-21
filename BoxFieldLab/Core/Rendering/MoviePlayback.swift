import AVFoundation
import Combine
import Foundation
import Observation

/// Holds the Files permission for the lifetime of the player, including seeks
/// after the file picker has been dismissed. Bundled and temporary files need none.
final class ScopedFile: Sendable {
    let url: URL
    // One loaded asset per file grant. Reopening the path for a frame
    // could silently select a replacement export of the very same take.
    let movieAsset: AVURLAsset?
    private let scoped: Bool

    init(_ url: URL) {
        self.url = url
        let local = url.isLocalStudioFile
        scoped = local && url.startAccessingSecurityScopedResource()
        movieAsset = local && url.pathExtension.lowercased() == "mov" ? TakeMovie.asset(url) : nil
    }

    deinit {
        if scoped { url.stopAccessingSecurityScopedResource() }
    }

    /// Keep the original scoped asset alive and also reject detectable file
    /// edits between indexing and a later scrub. This is not authentication.
    struct MovieStamp: Equatable, Sendable {
        let bytes: Int
        let modified: Date?
        let number: UInt64?

        init(_ url: URL) throws {
            guard url.isLocalStudioFile, url.pathExtension.lowercased() == "mov" else { throw MovieProblem.unsupported }
            let info = try FileManager.default.attributesOfItem(atPath: url.path)
            guard info[.type] as? FileAttributeType == .typeRegular, let size = info[.size] as? Int,
                  (1...TakeMovie.maximumFileBytes).contains(size) else { throw MovieProblem.unsupported }
            bytes = size
            modified = info[.modificationDate] as? Date
            number = (info[.systemFileNumber] as? NSNumber)?.uint64Value
        }
    }

    // Pin the path identity at the first import on this grant, before
    // AVFoundation loads sample data. File providers can block the caller,
    // so obtain the stamp off the UI thread. Read-only playback keeps the
    // original asset. Freeze compares the current path with this earlier ID.
    private actor OpenedMovie {
        private var original: MovieStamp?

        func identity(_ url: URL) throws -> MovieStamp {
            if let original { return original }
            let stamp = try MovieStamp(url)
            original = stamp
            return stamp
        }
    }

    private let opened = OpenedMovie()

    func originalMovieStamp() async throws -> MovieStamp {
        try Task.checkCancellation()
        return try await opened.identity(url)
    }

    func take() async throws -> SpatialTake {
        try Task.checkCancellation()
        if let movieAsset {
            _ = try await originalMovieStamp()
            return try await TakeMovie.inspect(asset: movieAsset).take
        }
        guard url.isLocalStudioFile, url.pathExtension.lowercased() == "json" else { throw MovieProblem.unsupported }
        return try SpatialTake.decode(try snapshot(limit: SpatialTake.maximumFileBytes))
    }

    /// Bound the actual read as well as the file properties. A provider may
    /// replace the item after the check. The caller owns the returned bytes.
    func snapshot(limit: Int) throws -> Data {
        try Task.checkCancellation()
        guard url.isLocalStudioFile, try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
            throw CocoaError(.fileReadUnsupportedScheme)
        }
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        let data = try file.read(upToCount: limit + 1) ?? Data()
        try Task.checkCancellation()
        guard data.count <= limit else { throw CocoaError(.fileReadTooLarge) }
        return data
    }
}

/// AVPlayer is the only advancing clock for a movie. While seeking the playhead
/// previews the requested instant and the video is masked until the final seek lands.
@MainActor @Observable
final class MoviePlayback {
    let player: AVPlayer
    let format: TakeMovie.Format
    let duration: Double
    let file: ScopedFile
    // A WindowGroup may present this shared player in several inspectors.
    // RealityKit allows one VideoPlayerComponent per AVPlayer at a time.
    private(set) var portalOwner: UUID?
    enum ComfortNotice: String {
        case paused = "visionOS paused playback for motion comfort."
        case reducedImmersion = "visionOS reduced immersion for motion comfort."
    }
    private(set) var comfortNotice: ComfortNotice?
    private struct Seek: Equatable {
        let position: Double
        let tick: CMTime
    }
    private var pending: Seek?
    private let nativeEnd: CMTime?
    var target: Double? { pending?.position }
    // A seek can round forward or backward on the 60 kHz media clock.
    // Preserve the selected sensor instant until that clock actually moves.
    private var heldTime: Double?
    @ObservationIgnored private var landedAt: CMTime?
    @ObservationIgnored private var heldNativeTick: CMTime?
    private(set) var playing = false
    private(set) var rate: Double = 1
    private(set) var failed = false
    private(set) var waitingForMedia = false
    @ObservationIgnored private var progress: (position: CMTime?, since: ContinuousClock.Instant)?
    @ObservationIgnored private var closed = false
    @ObservationIgnored private var failureObserver: AnyCancellable?
    private let onFailure: @MainActor () -> Void
    private let issueSeek: @MainActor (AVPlayer, CMTime) async -> Bool
    @ObservationIgnored private var chase: Task<Void, Never>?
    @ObservationIgnored private(set) var issuedSeeks = 0

    init?(file: ScopedFile, duration: Double, format: TakeMovie.Format = .standard,
          nativeEnd: CMTime? = nil,
          issueSeek: @escaping @MainActor (AVPlayer, CMTime) async -> Bool = { player, tick in
              await player.seek(to: tick, toleranceBefore: .zero, toleranceAfter: .zero)
          },
          onFailure: @escaping @MainActor () -> Void = {}) {
        guard let asset = file.movieAsset, duration.isFinite, duration > 0,
              duration <= Double(SpatialTake.maximumDurationUs) / 1_000_000 else { return nil }
        if let nativeEnd {
            guard nativeEnd.isNumeric, nativeEnd.epoch == 0, nativeEnd.seconds == duration,
                  format == .spatial else { return nil }
        } else if duration < 0.1 { return nil }
        self.nativeEnd = nativeEnd
        self.issueSeek = issueSeek
        self.onFailure = onFailure
        self.format = format
        self.file = file
        self.duration = duration
        let item = AVPlayerItem(asset: asset)
        // A calibrated clip can have trailing audio. Never advance past
        // the indexed video interval or play other tracks audibly.
        if let nativeEnd { item.forwardPlaybackEndTime = nativeEnd }
        player = AVPlayer(playerItem: item)
        player.actionAtItemEnd = .pause
        player.isMuted = true
        #if os(macOS)
        player.allowsExternalPlayback = false
        #endif
        // A failure to play through may leave both statuses ready. Listen to
        // this exact item even when the display clock is sleeping after pause.
        // AVPlayerItem can post off the main thread. Keep every synchronous
        // Combine callback independent of the main actor until the Task hop.
        failureObserver = NotificationCenter.default
            .publisher(for: AVPlayerItem.failedToPlayToEndTimeNotification, object: item)
            .map { @Sendable _ in () }
            .merge(with: item.publisher(for: \.status)
                .filter { @Sendable status in status == .failed }
                .map { @Sendable _ in () })
            .merge(with: player.publisher(for: \.status)
                .filter { @Sendable status in status == .failed }
                .map { @Sendable _ in () })
            .sink { @Sendable [weak self] in
                Task { @MainActor [weak self] in self?.fail() }
            }
    }

    func claimPortal(_ owner: UUID) {
        guard !closed, !failed, format == .spatial, portalOwner == nil else { return }
        portalOwner = owner
    }

    func releasePortal(_ owner: UUID) {
        guard portalOwner == owner else { return }
        portalOwner = nil
        if comfortNotice == .reducedImmersion { comfortNotice = nil }
    }

    /// RealityKit has already applied the mitigation. Preserve a pause across
    /// window handoff until the viewer chooses Play. A system play notification
    /// only clears a prior immersion notice and never starts our transport.
    func reportComfort(_ notice: ComfortNotice?, from owner: UUID, onPause: () -> Void) {
        guard !closed, !failed, portalOwner == owner else { return }
        if notice == .paused {
            comfortNotice = .paused
            onPause()
        } else if comfortNotice != .paused {
            comfortNotice = notice
        }
    }

    private func fail() {
        guard !closed, !failed else { return }
        // The owner falls back to the embedded poses. Keep the most recent
        // requested event, even if the underlying seek never completed.
        let selected = time
        failed = true
        stopClock()
        cancelSeek()
        heldTime = selected
        onFailure()
    }

    /// A transient missing tick cannot move a playing movie back to its
    /// original cue. A new seek clears progress before changing timebases.
    private func position(_ tick: CMTime) -> CMTime? {
        tick.isNumeric && tick.epoch == 0 ? tick : progress?.position
    }

    var time: Double { time(at: nil) }

    /// Only share an observation within its display update. Explicit edits
    /// and pauses still read the player at the moment of the action.
    func time(at observed: CMTime?) -> Double {
        if let target { return target }
        if !playing, let heldTime { return heldTime }
        guard let current = position(observed ?? player.currentTime()) else { return heldTime ?? 0 }
        if let heldTime, let landedAt, current == landedAt { return heldTime }
        let seconds = nativeEnd == nil
            ? MovieFrameTime.replayTime(at: current, duration: duration)
            : current.seconds
        return min(duration, max(heldTime ?? 0, seconds))
    }

    /// A paused sensor event may be a single microsecond before removal.
    /// Use the exact event while parked and the encoded endpoint during playback.
    private func reachedEnd(_ current: CMTime) -> Bool {
        current.isNumeric && current >= (nativeEnd ?? MovieFrameTime.timestamp(duration))
    }

    func play() {
        guard !closed, !failed else { return }
        if comfortNotice == .paused { comfortNotice = nil }
        let parked = target ?? (playing ? nil : heldTime)
        let atEnd = parked.map { $0 >= duration } ?? reachedEnd(player.currentTime())
        // Forward playback cannot return to the original cue if its first
        // resumed tick is missing or a little earlier than the saved pause.
        if let heldNativeTick { landedAt = heldNativeTick }
        heldNativeTick = nil
        playing = true
        if atEnd { request(Seek(position: 0, tick: .zero)) }
        else if target == nil { player.playImmediately(atRate: Float(rate)) }
    }

    func pause() {
        // pause() can return before the media clock has stopped. Pin a moving
        // authored movie to the selected pose through the same seek queue as
        // a drag. A new edit can supersede it before the decoder even starts.
        if playing, nativeEnd == nil, pending == nil, comfortNotice != .paused, player.rate != 0 {
            let selected = time
            if selected < duration {
                playing = false
                seek(selected)
                return
            }
        }
        stopClock()
    }

    /// Teardown, natural end and system interruptions must never re-seek.
    private func stopClock(at observed: CMTime? = nil) {
        if playing {
            // The disposable preview selects its pair after pause. Keep this
            // exact tick before the player can advance or lose its timebase.
            if nativeEnd != nil, pending == nil {
                let tick = observed ?? player.currentTime()
                heldNativeTick = nativePosition(at: tick)
                heldTime = time(at: heldNativeTick ?? tick)
            } else { heldTime = time(at: observed) }
        }
        playing = false
        player.pause()
        if target == nil { clearProgress() }
    }

    /// An edit may precede the first display tick after an interruption or
    /// natural end. Reconcile intent first. A seek of our own temporarily
    /// pauses AVPlayer without cancelling the user's Play request. Return
    /// true only if a speed change should take effect on the player now.
    @discardableResult
    func prepareForEdit(loops: Bool) -> Bool {
        guard playing, pending == nil, let item = player.currentItem else { return false }
        return movingTick(Self.observe(player, item), loops: loops, source: .edit) != nil
    }

    func setRate(_ value: Double, loops: Bool = true) {
        guard !closed, !failed, (0.1...4).contains(value) else { return }
        rate = value
        if prepareForEdit(loops: loops) { player.playImmediately(atRate: Float(value)) }
    }

    func seek(_ time: Double, loops: Bool = true) {
        guard nativeEnd == nil, time.isFinite else { return }
        prepareForEdit(loops: loops)
        let position = min(duration, max(0, time))
        request(Seek(position: position, tick: MovieFrameTime.seekTime(for: position, duration: duration)))
    }

    /// Start a preview at an indexed picture. Never quantize an imported
    /// timestamp to the authored pose clock or to nominal frames per second.
    func cue(_ pts: CMTime) {
        guard let nativeEnd, pts.isNumeric, pts.epoch == 0, pts >= .zero, pts < nativeEnd else { return }
        request(Seek(position: pts.seconds, tick: pts))
    }

    /// Use the player's timeline to select the pair for inspection. This
    /// timestamp does not assert what a physical display has presented.
    var nativePosition: CMTime? { nativePosition(at: nil) }

    func nativePosition(at observed: CMTime?) -> CMTime? {
        guard nativeEnd != nil, !closed else { return nil }
        if let pending { return pending.tick }
        if let heldNativeTick { return heldNativeTick }
        let tick = position(observed ?? player.currentTime()) ?? .invalid
        return Self.forwardTick(current: tick, landedAt: landedAt)
    }

    /// On transition to rate 1, AVFoundation can restate a rational cue
    /// in nanoseconds, just *before* its first visible picture. Until a new
    /// seek we play only forward. Preserve the exact lower bound without
    /// making a tick just before any other boundary count as the next one.
    static func forwardTick(current: CMTime, landedAt: CMTime?) -> CMTime? {
        guard current.isNumeric, current.epoch == 0 else { return landedAt }
        if let landedAt, current < landedAt { return landedAt }
        return current
    }

    private func request(_ value: Seek) {
        guard !closed, !failed else { return }
        heldNativeTick = nil
        pending = value
        guard chase == nil else { return }
        player.pause()
        clearProgress()
        // A stalled AVFoundation call must not retain this transport or its
        // file grant after another window detaches or replaces the movie.
        chase = Task { [weak self, player, issueSeek] in
            while let desired = self?.pending, !Task.isCancelled {
                self?.issuedSeeks += 1
                let value = desired.tick
                let interval = FieldTrace.begin("Seek movie")
                let finished = await issueSeek(player, value)
                interval?.end()
                guard let self, !self.closed, !self.failed, !Task.isCancelled,
                      let latest = self.pending else { return }
                // Successful replies during a long drag are progress even
                // when the next image is already waiting to be decoded.
                if finished { self.clearProgress() }
                // Two distinct sensor events can share one movie tick. Keep
                // the latest exact event without asking for the same seek.
                if latest != desired {
                    guard finished, latest.tick == value else { continue }
                }
                self.chase = nil
                guard finished else { self.fail(); return }
                self.heldTime = latest.position
                self.landedAt = value
                self.pending = nil
                if self.playing { player.playImmediately(atRate: Float(self.rate)) }
                return
            }
        }
    }

    private func cancelSeek() {
        chase?.cancel()
        chase = nil
        player.currentItem?.cancelPendingSeeks()
        pending = nil
        landedAt = nil
        heldNativeTick = nil
        clearProgress()
    }

    private func clearProgress() {
        progress = nil
        if waitingForMedia { waitingForMedia = false }
    }

    /// Use the existing display ticks. A slow decoder can recover, so leave
    /// detachment to the user and let AVPlayer keep the only advancing clock.
    private func watch(_ position: CMTime?, at now: ContinuousClock.Instant) {
        if let progress, progress.position == position {
            if !waitingForMedia, now - progress.since >= .milliseconds(1_500) { waitingForMedia = true }
        } else {
            progress = (position, now)
            if waitingForMedia { waitingForMedia = false }
        }
    }

    /// Read pause status first. If the player reaches the end during this
    /// observation, checking an older tick against a newer pause could lose a loop.
    private static func observe(_ player: AVPlayer, _ item: AVPlayerItem) -> (paused: Bool, tick: CMTime) {
        let paused = item.status == .readyToPlay && player.timeControlStatus == .paused && player.rate == 0
        return (paused, player.currentTime())
    }

    private enum Source { case display, edit }

    /// End wins over the player's automatic pause. Only a display update
    /// initiates a loop. An edit can provide its own destination instead.
    private func movingTick(_ observed: (paused: Bool, tick: CMTime), loops: Bool, source: Source) -> CMTime? {
        let current = position(observed.tick) ?? .invalid
        if reachedEnd(current) {
            if !loops {
                stopClock(at: current)
                heldTime = duration
            } else if source == .display {
                request(Seek(position: 0, tick: .zero))
            }
        } else if observed.paused {
            stopClock(at: current)
        } else {
            return current
        }
        return nil
    }

    /// Return the same moving tick for the pose or indexed picture. A seek,
    /// stop, loop or failure takes precedence over any sampled position.
    @discardableResult
    func update(loops: Bool, at now: ContinuousClock.Instant = .now,
                observe: @MainActor (AVPlayer, AVPlayerItem) -> (paused: Bool, tick: CMTime) = MoviePlayback.observe)
        -> CMTime? {
        guard !closed, !failed else { return nil }
        guard let item = player.currentItem, player.status != .failed, item.status != .failed else {
            fail()
            return nil
        }
        if target != nil { watch(nil, at: now); return nil }
        guard playing else { return nil }
        guard let current = movingTick(observe(player, item), loops: loops, source: .display) else { return nil }
        watch(current.isNumeric ? current : nil, at: now)
        return current
    }

    func close() {
        guard !closed else { return }
        closed = true
        portalOwner = nil
        comfortNotice = nil
        failureObserver = nil
        stopClock()
        cancelSeek()
        player.replaceCurrentItem(with: nil)
        heldTime = nil
    }
}
