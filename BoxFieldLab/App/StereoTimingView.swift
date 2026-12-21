import CoreMedia
import SwiftUI

/// A counterfactual diagnostic, never a source of timestamps for playback.
/// Compare frame number i with i/30, then ask which frame a constant-rate
/// lookup would request at the real PTS. These are different questions.
struct StereoCadence: Sendable {
    let offsetMilliseconds: [Double]
    let peakIndex: Int

    init(times: [CMTime]) {
        // ExternalStereoMovie validates increasing nonnegative timestamps,
        // a 60 s duration and no more than 3600 pairs. Subtract as integers
        // before converting to Double so an exact grid reports zero drift.
        var offsets = [Double]()
        var peak = 0
        offsets.reserveCapacity(times.count)
        for (i, t) in times.enumerated() {
            let delta = 30 * t.value - Int64(i) * Int64(t.timescale)
            offsets.append(Double(delta) / (30 * Double(t.timescale)) * 1_000)
            if abs(offsets[i]) > abs(offsets[peak]) { peak = i }
        }
        offsetMilliseconds = offsets
        peakIndex = peak
    }

    /// Selection uses floor at the query, including an exact frame start.
    /// Do not clamp a request past the end to an unrelated last picture.
    static func assumedIndex(at pts: CMTime, count: Int) -> Int? {
        guard pts.isNumeric, pts.epoch == 0, pts >= .zero,
              pts <= CMTime(value: 60, timescale: 1) else { return nil }
        let candidate = Int(pts.convertScale(30, method: .roundTowardZero).value)
        return (0..<count).contains(candidate) ? candidate : nil
    }
}

/// Both pictures use one camera. This exposes a timing error without
/// accidentally presenting two different instants as one stereo pair.
struct StereoTimingView: View {
    let clip: ExternalStereoMovie
    let original: CGImage
    let gate: StereoDecodeGate
    @Binding var index: Int
    @State private var alternate: CGImage?
    @State private var loaded: Int?
    @State private var failed = false

    var body: some View {
        let cadence = StereoCadence(times: clip.timestamps)
        let pts = clip.timestamps[index]
        let assumed = StereoCadence.assumedIndex(at: pts, count: clip.timestamps.count)
        let shift = cadence.offsetMilliseconds[index]
        let peak = cadence.offsetMilliseconds[cadence.peakIndex]
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 16) {
                column(title: "Original timing", sample: index, image: original, primary: true)
                column(title: "Assuming 30 fps", sample: assumed,
                       image: assumed == index ? original : loaded == assumed ? alternate : nil, primary: false)
            }
            HStack {
                Text("PTS − (pair − 1) / 30").font(StudioTheme.small)
                Text(String(format: "%+.3f ms", shift)).font(StudioTheme.mono).foregroundStyle(StudioTheme.cyan)
                Spacer()
                Button {
                    index = cadence.peakIndex
                } label: {
                    Label(String(format: "Peak  %+.3f ms", peak), systemImage: "scope")
                }
                .buttonStyle(StudioButton(selected: index == cadence.peakIndex, compact: true))
                .disabled(peak == 0)
                .accessibilityHint("Inspect the largest absolute timing offset from 30 frames per second.")
            }
            chart(cadence)
            Text(explanation(assumed, at: pts))
                .fixedSize(horizontal: false, vertical: true)
                .font(StudioTheme.body)
            Text(clip.stereoEnabled
                 ? "Both pictures use the left eye. The chart shows the offset from a 30 fps grid by pair number."
                 : "Both pictures use the base view. The chart shows the offset from a 30 fps grid by pair number.")
                .font(StudioTheme.small).foregroundStyle(StudioTheme.muted)
                .fixedSize(horizontal: false, vertical: true)
        }
        .task(id: assumed) {
            alternate = nil
            loaded = nil
            failed = false
            guard let assumed, assumed != index else { return }
            do {
                guard #available(macOS 26, visionOS 26, *) else { throw ExternalStereoMovie.Problem.decoder }
                let result = try await gate.run { try await clip.timingImage(assumed) }
                try Task.checkCancellation()
                alternate = result
                loaded = assumed
            } catch {
                guard !Task.isCancelled else { return }
                failed = true
            }
        }
    }

    private func explanation(_ assumed: Int?, at pts: CMTime) -> String {
        guard let assumed else { return "At this time a 30 fps lookup would already be past the last pair." }
        if assumed == index { return "Both lookups select the same pair at this timestamp." }
        let ms = (clip.timestamps[assumed].seconds - pts.seconds) * 1_000
        return String(format: "A 30 fps lookup selects a picture %.3f ms %@ at this instant.",
                      abs(ms), ms > 0 ? "later" : "earlier")
    }

    private func column(title: String, sample: Int?, image: CGImage?, primary: Bool) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(title).foregroundStyle(primary ? StudioTheme.cyan : StudioTheme.amber)
            ZStack {
                Color.black
                if let image {
                    Image(image, scale: 1, label: Text(clip.stereoEnabled ? "Left eye" : "Base view")).resizable().scaledToFit()
                } else if sample == nil { Text("Out of range") }
                else if failed { Text("Picture unavailable") }
                else { ProgressView() }
            }
            .frame(width: 312, height: 167)
            .clipShape(RoundedRectangle(cornerRadius: 12))
            if let sample {
                Text(String(format: "Pair %d   ·   %.6f s", sample + 1, clip.timestamps[sample].seconds))
                    .font(StudioTheme.mono)
            } else { Text("No such pair").font(StudioTheme.mono) }
        }
        .font(StudioTheme.small)
        .accessibilityElement(children: .combine)
    }

    private func chart(_ cadence: StereoCadence) -> some View {
        let values = cadence.offsetMilliseconds
        let limit = max(0.001, abs(values[cadence.peakIndex]))
        return GeometryReader { proxy in
            Canvas { context, size in
                let span = max(1, size.width - 12)
                let mid = size.height / 2
                func location(_ i: Int) -> CGPoint {
                    let x = 6 + span * Double(i) / Double(max(1, values.count - 1))
                    let y = mid - (mid - 6) * (values[i] / limit)
                    return CGPoint(x: x, y: y)
                }
                var axis = Path()
                axis.move(to: CGPoint(x: 6, y: mid))
                axis.addLine(to: CGPoint(x: size.width - 6, y: mid))
                context.stroke(axis, with: .color(StudioTheme.muted), style: .init(lineWidth: 1, dash: [4, 4]))
                var curve = Path()
                for i in values.indices {
                    if i == 0 { curve.move(to: location(i)) } else { curve.addLine(to: location(i)) }
                }
                context.stroke(curve, with: .color(StudioTheme.cyan), lineWidth: 2)
                let point = location(index)
                var cursor = Path()
                cursor.move(to: .init(x: point.x, y: 0))
                cursor.addLine(to: .init(x: point.x, y: size.height))
                context.stroke(cursor, with: .color(.white.opacity(0.5)), lineWidth: 1)
                let dot = Path(ellipseIn: CGRect(x: point.x - 4, y: point.y - 4, width: 8, height: 8))
                context.fill(dot, with: .color(.white))
            }
            .background(StudioTheme.panel, in: RoundedRectangle(cornerRadius: 9))
            .contentShape(.rect)
            .gesture(SpatialTapGesture().onEnded { tap in
                let f = min(1, max(0, (tap.location.x - 6) / max(1, proxy.size.width - 12)))
                index = Int((Double(values.count - 1) * f).rounded())
            })
        }
        .frame(height: 68)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Timing offset by pair number")
        .accessibilityValue(String(format: "Pair %d, %+.3f milliseconds", index + 1, values[index]))
        .accessibilityAdjustableAction { action in
            index = min(values.count - 1, max(0, index + (action == .increment ? 1 : -1)))
        }
    }
}
