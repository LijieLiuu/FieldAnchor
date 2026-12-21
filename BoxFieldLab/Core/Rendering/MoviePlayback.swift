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

    func take() async throws -> SpatialTake {
        try Task.checkCancellation()
        if let movieAsset { return try await TakeMovie.inspect(asset: movieAsset).take }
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
    private(set) var target: Double?
    // A seek can round forward or backward on the 60 kHz media clock.
    // Preserve the selected sensor instant until that clock actually moves.
    private var heldTime: Double?
    @ObservationIgnored private var landedAt: CMTime?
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
          issueSeek: @escaping @MainActor (AVPlayer, CMTime) async -> Bool = { player, tick in
              await player.seek(to: tick, toleranceBefore: .zero, toleranceAfter: .zero)
          },
          onFailure: @escaping @MainActor () -> Void = {}) {
        guard let asset = file.movieAsset,
              (0.1...Double(SpatialTake.maximumDurationUs) / 1_000_000).contains(duration) else { return nil }
        self.issueSeek = issueSeek
        self.onFailure = onFailure
        self.format = format
        self.file = file
        self.duration = duration
        let item = AVPlayerItem(asset: asset)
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
        if portalOwner == owner { portalOwner = nil }
    }

    private func fail() {
        guard !closed, !failed else { return }
        // The owner falls back to the embedded poses. Keep the most recent
        // requested event, even if the underlying seek never completed.
        let selected = time
        failed = true
        pause()
        cancelSeek()
        heldTime = selected
        onFailure()
    }

    var time: Double {
        if let target { return target }
        if !playing, let heldTime { return heldTime }
        let current = player.currentTime()
        if let heldTime, let landedAt, current == landedAt { return heldTime }
        let position = current.isNumeric ? current : progress?.position
        let seconds = ((position?.seconds ?? 0) * 1_000_000).rounded() / 1_000_000
        return min(duration, max(heldTime ?? 0, seconds))
    }

    /// A paused sensor event may be a single microsecond before removal.
    /// Use the exact event while parked and the encoded endpoint during playback.
    private func reachedEnd(_ current: CMTime) -> Bool {
        current.isNumeric && current >= MovieFrameTime.timestamp(duration)
    }

    func play() {
        guard !closed, !failed else { return }
        let parked = target ?? (playing ? nil : heldTime)
        let atEnd = parked.map { $0 >= duration } ?? reachedEnd(player.currentTime())
        playing = true
        if atEnd { seek(0) }
        else if target == nil { player.playImmediately(atRate: Float(rate)) }
    }

    func pause() {
        if playing { heldTime = time }
        playing = false
        player.pause()
        if target == nil { clearProgress() }
    }

    func setRate(_ value: Double) {
        guard !closed, !failed, (0.1...4).contains(value) else { return }
        rate = value
        if playing && target == nil { player.playImmediately(atRate: Float(value)) }
    }

    func seek(_ time: Double) {
        guard time.isFinite, !closed, !failed else { return }
        target = min(duration, max(0, time))
        guard chase == nil else { return }
        player.pause()
        clearProgress()
        // A stalled AVFoundation call must not retain this transport or its
        // file grant after another window detaches or replaces the movie.
        chase = Task { [weak self, player, duration, issueSeek] in
            while let desired = self?.target, !Task.isCancelled {
                self?.issuedSeeks += 1
                let value = MovieFrameTime.seekTime(for: desired, duration: duration)
                let interval = FieldTrace.begin("Seek movie")
                let finished = await issueSeek(player, value)
                interval?.end()
                guard let self, !self.closed, !self.failed, !Task.isCancelled,
                      let latest = self.target else { return }
                // Successful replies during a long drag are progress even
                // when the next image is already waiting to be decoded.
                if finished { self.clearProgress() }
                // Two distinct sensor events can share one movie tick. Keep
                // the latest exact event without asking for the same seek.
                if latest != desired {
                    guard finished, MovieFrameTime.seekTime(for: latest, duration: duration) == value else { continue }
                }
                self.chase = nil
                guard finished else { self.fail(); return }
                self.heldTime = latest
                self.landedAt = value
                self.target = nil
                if self.playing { player.playImmediately(atRate: Float(self.rate)) }
                return
            }
        }
    }

    private func cancelSeek() {
        chase?.cancel()
        chase = nil
        player.currentItem?.cancelPendingSeeks()
        target = nil
        landedAt = nil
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

    func update(loops: Bool, at now: ContinuousClock.Instant = .now) {
        guard !closed, !failed else { return }
        guard let item = player.currentItem, player.status != .failed, item.status != .failed else {
            fail()
            return
        }
        if target != nil { watch(nil, at: now); return }
        guard playing else { return }
        let current = player.currentTime()
        if reachedEnd(current) {
            if loops { seek(0) }
            else {
                pause()
                heldTime = duration
            }
        } else if item.status == .readyToPlay,
                  player.timeControlStatus == .paused, player.rate == 0 {
            // AVFoundation can pause an item without reporting failure. Keep
            // waiting during a stall or seek, but stop the display clock on a
            // real interruption and leave resumption to the person watching.
            pause()
        } else {
            watch(current.isNumeric ? current : nil, at: now)
        }
    }

    func close() {
        guard !closed else { return }
        closed = true
        portalOwner = nil
        failureObserver = nil
        pause()
        cancelSeek()
        player.replaceCurrentItem(with: nil)
        heldTime = nil
    }
}
