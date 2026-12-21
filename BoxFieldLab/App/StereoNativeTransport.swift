import AVFoundation
import SwiftUI

/// A platform decoder can finish a pending read after the view has moved on.
/// Keep one active decode and one waiting request. The view also checks the
/// selection before publishing the result. No pixel cache grows with duration.
actor StereoDecodeGate {
    private(set) var busy = false
    private struct Pending {
        let id: UUID
        let reply: CheckedContinuation<Bool, Never>
    }
    private var waiting: Pending?
    var queued: Bool { waiting != nil }

    private func cancel(_ id: UUID) {
        guard let item = waiting, item.id == id else { return }
        waiting = nil
        item.reply.resume(returning: false)
    }

    func run<Value: Sendable>(_ work: @Sendable () async throws -> Value) async throws -> Value {
        try Task.checkCancellation()
        if busy {
            let id = UUID()
            let mine = await withTaskCancellationHandler {
                await withCheckedContinuation { continuation in
                    guard !Task.isCancelled else { continuation.resume(returning: false); return }
                    waiting?.reply.resume(returning: false)
                    waiting = Pending(id: id, reply: continuation)
                }
            } onCancel: {
                Task { await self.cancel(id) }
            }
            guard mine else { throw CancellationError() }
        }
        busy = true
        defer {
            if let next = waiting {
                waiting = nil
                next.reply.resume(returning: true)
            } else { busy = false }
        }
        try Task.checkCancellation()
        let value = try await work()
        try Task.checkCancellation()
        return value
    }
}

/// A discrete browser of native sample intervals. The ruler is proportional
/// to media time, including irregularly spaced pictures and a short last
/// frame. It only looks up existing timestamps. No new PTS is synthesized.
struct StereoNativeTransport: View {
    let movie: ExternalStereoMovie
    @Binding var index: Int
    @Binding var dragging: Bool
    @GestureState private var touching = false

    var body: some View {
        let count = movie.timestamps.count
        let pts = movie.timestamps[index]
        let next = index + 1 < count ? movie.timestamps[index + 1] : movie.duration
        HStack(spacing: 16) {
            Text("Pair \(index + 1) / \(count)").monospacedDigit()
                .frame(minWidth: count < 1_000 ? 108 : 137, alignment: .leading)
            Button { step(-1) } label: { Image(systemName: "backward.frame") }
                .accessibilityLabel("Previous video frame")
                .keyboardShortcut(.leftArrow, modifiers: .shift).disabled(index == 0)
            ruler(pts: pts, end: next)
            Button { step(1) } label: { Image(systemName: "forward.frame") }
                .accessibilityLabel("Next video frame")
                .keyboardShortcut(.rightArrow, modifiers: .shift).disabled(index == count - 1)
            VStack(alignment: .trailing, spacing: 2) {
                Text(String(format: "PTS  %.6f s", pts.seconds)).font(StudioTheme.mono)
                    .foregroundStyle(StudioTheme.cyan)
                Text(String(format: "Interval  %.3f ms", (next - pts).seconds * 1_000))
                    .font(StudioTheme.small.monospacedDigit()).foregroundStyle(StudioTheme.muted)
            }
            .frame(minWidth: 138, alignment: .trailing)
            .accessibilityElement(children: .combine)
            .help("Original presentation timestamp \(pts.value) / \(pts.timescale) s. Step with Shift and the arrow keys.")
        }
        .buttonStyle(StudioButton(compact: true))
    }

    private func ruler(pts: CMTime, end: CMTime) -> some View {
        GeometryReader { proxy in
            let width = max(1, proxy.size.width - 16)
            let left = width * (pts.seconds / movie.duration.seconds)
            let right = width * (end.seconds / movie.duration.seconds)
            let x = (left + right) * 0.5
            ZStack(alignment: .leading) {
                Capsule().fill(.white.opacity(0.16)).frame(width: width, height: 6).offset(x: 8)
                Capsule().fill(StudioTheme.cyan).frame(width: x, height: 6).offset(x: 8)
                Circle().fill(.white).frame(width: 16, height: 16).offset(x: x)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
            .contentShape(.rect)
            .gesture(DragGesture(minimumDistance: 0)
                .updating($touching) { _, active, _ in active = true }
                .onChanged { select(($0.location.x - 8) / width) }
                .onEnded { select(($0.location.x - 8) / width) })
            #if os(visionOS)
            .hoverEffect(.highlight)
            #endif
        }
        .frame(height: 44)
        .onChange(of: touching) { _, active in dragging = active }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Video frame")
        .accessibilityValue("Pair \(index + 1) of \(movie.timestamps.count) at \(ReplayTime.text(pts.seconds)) seconds")
        .accessibilityAdjustableAction { change in step(change == .increment ? 1 : -1) }
    }

    private func select(_ fraction: Double) {
        index = Self.sample(at: fraction, times: movie.timestamps, duration: movie.duration)
    }

    nonisolated static func sample(at fraction: Double, times: [CMTime], duration: CMTime) -> Int {
        guard duration.seconds > 0, fraction.isFinite, fraction > 0 else { return 0 }
        return containing(times) { $0.seconds / duration.seconds <= fraction }
    }

    /// Resolve the current player tick in rational time, including rates
    /// that cannot be represented on the app's authored 60 kHz grid.
    nonisolated static func sample(at tick: CMTime, times: [CMTime]) -> Int {
        guard tick.isNumeric, tick.epoch == 0 else { return 0 }
        return containing(times) { $0 <= tick }
    }

    nonisolated private static func containing(_ times: [CMTime], started: (CMTime) -> Bool) -> Int {
        var low = 0, high = times.count
        while low + 1 < high {
            let mid = (low + high) / 2
            if started(times[mid]) { low = mid }
            else { high = mid }
        }
        return low
    }

    private func step(_ offset: Int) {
        dragging = false
        index = min(movie.timestamps.count - 1, max(0, index + offset))
    }
}

/// A separate muted clock belongs to this inspector only. Never start or
/// retime the currently loaded take, even in another window. A preview is
/// disposable. Every pause goes back to an exact indexed, media read.
@MainActor @Observable
final class NativeClipPreview {
    struct Message {
        let title: String
        let text: String

        init(_ text: String, title: String = "Video preview unavailable") {
            self.title = title
            self.text = text
        }
    }

    let clip: ExternalStereoMovie
    private(set) var index: Int
    private(set) var movie: MoviePlayback?
    private(set) var stopped = false
    private(set) var message: Message?

    init(_ clip: ExternalStereoMovie, start: Int) {
        self.clip = clip
        self.index = start
    }

    func prepare() async throws {
        guard !stopped, movie == nil, clip.timestamps.indices.contains(index) else { return }
        let file = try await clip.validatedFile()
        try Task.checkCancellation()
        guard !stopped, movie == nil else { return }
        guard let player = MoviePlayback(file: file, duration: clip.duration.seconds,
                                        format: .spatial, nativeEnd: clip.duration)
        else { throw ExternalStereoMovie.Problem.profile }
        movie = player
        player.cue(clip.timestamps[index])
        player.play()
    }

    func observePosition() {
        guard !stopped, let movie else { return }
        let observed = movie.update(loops: false)
        if movie.failed {
            message = Message("Playback stopped. You can still inspect individual frames.")
            stop()
        } else if !movie.playing {
            stop()
        } else {
            updateIndex(movie, observed: observed)
        }
    }

    private func updateIndex(_ movie: MoviePlayback, observed: CMTime? = nil) {
        guard !movie.failed, let tick = movie.nativePosition(at: observed) else { return }
        let next = StereoNativeTransport.sample(at: tick, times: clip.timestamps)
        if next != index { index = next }
    }

    func stop() {
        guard !stopped else { return }
        stopped = true
        movie?.pause()
        if let movie {
            // Closing the preview removes the portal and its status overlay.
            // Return the pause reason together with the exact selected pair.
            if message == nil, let notice = movie.comfortNotice, notice == .paused {
                message = Message(notice.rawValue, title: "Playback paused")
            }
            updateIndex(movie)
            movie.close()
        }
        movie = nil
    }
}

struct NativeClipPlayer: View {
    let preview: NativeClipPreview
    let finished: (Int, NativeClipPreview.Message?) -> Void
    @Environment(\.scenePhase) private var phase

    var body: some View {
        let clip = preview.clip
        let index = preview.index
        let pts = clip.timestamps[index]
        VStack(spacing: 14) {
            HStack {
                Button { finish() } label: { Label("Pause and inspect", systemImage: "pause.fill") }
                    .buttonStyle(StudioButton(prominent: true))
                    .keyboardShortcut(.space, modifiers: [])
                Spacer()
                Text("Pair \(index + 1) / \(clip.timestamps.count)").monospacedDigit()
                Text(String(format: "PTS %.6f s", pts.seconds)).font(StudioTheme.mono)
                    .foregroundStyle(StudioTheme.cyan)
            }
            ZStack {
                Color.black
                if let movie = preview.movie {
                    Group {
                        #if os(visionOS)
                        if clip.stereoEnabled {
                            MoviePortal(movie: movie) { finish() }
                                .id(ObjectIdentifier(movie)).offset(z: 2)
                        } else {
                            PlayerSurface(player: movie.player).offset(z: 2)
                        }
                        #else
                        PlayerSurface(player: movie.player)
                        #endif
                    }
                    .opacity(movie.target == nil ? 1 : 0)
                    .accessibilityLabel("Muted preview of the selected spatial video")
                    if movie.target != nil { ProgressView("Seeking…") }
                } else { ProgressView("Preparing video…") }
            }
            .frame(width: 640, height: 360)
            .clipShape(RoundedRectangle(cornerRadius: 14))
            ProgressView(value: pts.seconds, total: clip.duration.seconds)
                .accessibilityLabel("Movie position")
            if preview.movie?.waitingForMedia == true {
                Text("Waiting for video. Pause to return to the inspector.").foregroundStyle(StudioTheme.amber)
            } else {
                #if os(macOS)
                Text(clip.stereoEnabled ? "Muted 2D preview  ·  Pause to inspect the frame at the player time."
                                        : "Muted 2D preview  ·  Pause to compare timestamps.")
                #else
                Text(clip.stereoEnabled ? "Muted playback  ·  Pause to inspect the frame at the player time."
                                        : "Muted 2D preview  ·  Pause to compare timestamps.")
                #endif
            }
        }
        .font(StudioTheme.body).foregroundStyle(StudioTheme.muted)
        .task {
            do {
                try await preview.prepare()
                while !Task.isCancelled && !preview.stopped {
                    preview.observePosition()
                    if preview.stopped { finished(preview.index, preview.message); return }
                    // Sampling affects the label only. AVPlayer advances the
                    // media and stop() reads the current tick synchronously.
                    try await Task.sleep(for: .milliseconds(33))
                }
            } catch {
                guard !Task.isCancelled, !preview.stopped else { return }
                preview.stop()
                finished(preview.index, .init(error.localizedDescription))
            }
        }
        .onChange(of: phase) { _, value in if value != .active { finish() } }
        .onDisappear { finish() }
    }

    private func finish() {
        guard !preview.stopped else { return }
        preview.stop()
        finished(preview.index, preview.message)
    }
}
