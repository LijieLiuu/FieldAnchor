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
    private var heldTime: Double?
    private(set) var playing = false
    private(set) var rate: Double = 1
    private(set) var failed = false
    @ObservationIgnored private var closed = false
    @ObservationIgnored private var failureObserver: AnyCancellable?
    private let onFailure: @MainActor () -> Void
    @ObservationIgnored private var chase: Task<Void, Never>?
    @ObservationIgnored private(set) var issuedSeeks = 0

    init?(file: ScopedFile, duration: Double, format: TakeMovie.Format = .standard,
          onFailure: @escaping @MainActor () -> Void = {}) {
        guard let asset = file.movieAsset else { return nil }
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
        failed = true
        pause()
        onFailure()
    }

    var time: Double {
        if let target { return target }
        if let heldTime { return heldTime }
        let seconds = (player.currentTime().seconds * 1_000_000).rounded() / 1_000_000
        return seconds.isFinite ? min(duration, max(0, seconds)) : 0
    }

    /// A paused sensor event may be a single microsecond before removal.
    /// Use the exact event while parked and the encoded endpoint during playback.
    private var reachedEnd: Bool {
        if let event = target ?? heldTime { return event >= duration }
        let current = player.currentTime()
        return current.isNumeric && current >= MovieFrameTime.timestamp(duration)
    }

    func play() {
        guard !closed, !failed else { return }
        let atEnd = reachedEnd
        heldTime = nil
        playing = true
        if atEnd { seek(0) }
        else if target == nil { player.playImmediately(atRate: Float(rate)) }
    }

    func pause() {
        if playing { heldTime = time }
        playing = false
        player.pause()
    }

    func setRate(_ value: Double) {
        guard (0.1...4).contains(value) else { return }
        rate = value
        if playing && target == nil { player.playImmediately(atRate: Float(value)) }
    }

    func seek(_ time: Double) {
        guard time.isFinite, !closed, !failed else { return }
        target = min(duration, max(0, time))
        guard chase == nil else { return }
        player.pause()
        chase = Task { [weak self] in
            while let self, let desired = self.target, !Task.isCancelled {
                self.issuedSeeks += 1
                let value = MovieFrameTime.seekTime(for: desired, duration: self.duration)
                let interval = FieldTrace.begin("Seek movie")
                let finished = await self.player.seek(to: value, toleranceBefore: .zero, toleranceAfter: .zero)
                interval?.end()
                guard !self.closed, !Task.isCancelled else { return }
                if self.target != desired { continue }
                self.chase = nil
                self.target = nil
                if !finished {
                    self.fail()
                } else if self.playing {
                    self.heldTime = nil
                    self.player.playImmediately(atRate: Float(self.rate))
                } else {
                    // A media tick is coarser than a sensor timestamp. A paused
                    // seek must retain the exact event, including the last event.
                    self.heldTime = desired
                }
                return
            }
        }
    }

    func update(loops: Bool) {
        guard !closed else { return }
        if player.status == .failed || player.currentItem?.status == .failed {
            fail()
            return
        }
        guard playing, target == nil else { return }
        if reachedEnd {
            if loops { seek(0) }
            else {
                pause()
                heldTime = duration
            }
        } else if player.currentItem?.status == .readyToPlay,
                  player.timeControlStatus == .paused, player.rate == 0 {
            // AVFoundation can pause an item without reporting failure. Keep
            // waiting during a stall or seek, but stop the display clock on a
            // real interruption and leave resumption to the person watching.
            pause()
        }
    }

    func close() {
        guard !closed else { return }
        closed = true
        portalOwner = nil
        failureObserver = nil
        pause()
        chase?.cancel()
        chase = nil
        player.currentItem?.cancelPendingSeeks()
        player.replaceCurrentItem(with: nil)
        heldTime = nil
        target = nil
    }
}
