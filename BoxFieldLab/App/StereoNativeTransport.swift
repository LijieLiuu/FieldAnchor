import CoreMedia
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
        guard times.count > 1, duration.seconds > 0, fraction.isFinite, fraction > 0 else { return 0 }
        var low = 0, high = times.count
        while low + 1 < high {
            let mid = (low + high) / 2
            if times[mid].seconds / duration.seconds <= fraction { low = mid }
            else { high = mid }
        }
        return low
    }

    private func step(_ offset: Int) {
        dragging = false
        index = min(movie.timestamps.count - 1, max(0, index + offset))
    }
}
