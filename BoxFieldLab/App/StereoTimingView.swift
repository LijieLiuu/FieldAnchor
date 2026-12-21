import CoreMedia
import SwiftUI

/// Both pictures use one camera. This exposes a timing error without
/// accidentally presenting two different instants as one stereo pair.
struct StereoTimingView: View {
    let clip: ExternalStereoMovie
    let original: CGImage
    let gate: StereoDecodeGate
    @Binding var index: Int
    enum DialMode { case chart, pins, rays }
    @Binding var dialMode: DialMode
    @State private var alternate: CGImage?
    @State private var loaded: Int?
    @State private var failure: Error?
    @State private var alternateAttempt = 0

    @State private var readings: [StereoDialClock.Reading?] = []

    // Only offer the opt-in lab on its authored camera and full time grid.
    // These values gate the UI. The detector receives only the image.
    private var offersDials: Bool {
        clip.width == StereoLab.width && clip.height == StereoLab.height &&
            clip.file.url.lastPathComponent == "Solar-Lunar.mov" &&
            clip.duration == StereoLab.end && clip.baselineMeters == StereoLab.separation &&
            clip.horizontalFOVDegrees == Double(StereoLab.fov) / 1_000 &&
            clip.adjustment == Double(StereoLab.adjustment) / 10_000 &&
            !clip.hasLensCalibration && clip.timestamps == StereoLab.times
    }

    private var inspecting: Bool { dialMode != .chart && offersDials }

    var body: some View {
        let cadence = StereoCadence(times: clip.timestamps)
        let selected = index
        let pts = clip.timestamps[selected]
        let assumed = StereoCadence.assumedIndex(at: pts, count: clip.timestamps.count)
        let read = assumed.map { StereoReadRequest(index: $0, needsPair: false, attempt: alternateAttempt) }
        let shift = cadence.offsetMilliseconds[index]
        let peak = cadence.offsetMilliseconds[cadence.peakIndex]
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 16) {
                column(title: "Original timing", sample: index, image: original, primary: true)
                column(title: "Assuming 30 fps", sample: assumed,
                       image: assumed == index ? original : loaded == assumed ? alternate : nil, primary: false)
            }
            if inspecting {
                dialPanel(assumed: assumed)
            } else {
                HStack {
                    Text("PTS − (pair − 1) / 30").font(StudioTheme.small)
                    Text(String(format: "%+.3f ms", shift)).font(StudioTheme.mono).foregroundStyle(StudioTheme.cyan)
                    Spacer()
                    if offersDials {
                        Button { dialMode = .pins } label: { Label("Read dials", systemImage: "circle.hexagongrid") }
                            .buttonStyle(StudioButton(compact: true))
                            .accessibilityHint("Identify these Solar and Lunar pictures using only their pixels.")
                        Spacer()
                    }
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
        }
        .task(id: inspecting && (assumed == index || loaded == assumed)) {
            guard !Task.isCancelled, selected == index else { return }
            readings = []
            guard inspecting, let assumed, assumed == index || loaded == assumed else { return }
            let second = assumed == index ? original : alternate
            guard let second else { return }
            // The parent recreates the view for every index. Reuse measurements
            // for both rules so the extra cue is the only thing that changes.
            do {
                let pair = try await gate.run { [original] in
                    let a = try StereoDialClock.read(original)
                    let b = original === second ? a : try StereoDialClock.read(second)
                    return [a, b]
                }
                try Task.checkCancellation()
                guard selected == index, inspecting else { return }
                readings = pair
            } catch {
                if !Task.isCancelled, selected == index, inspecting { readings = [nil, nil] }
            }
        }
        .task(id: read) {
            guard !Task.isCancelled, selected == index, let read, read.attempt == alternateAttempt,
                  read.index != selected else { return }
            alternate = nil
            loaded = nil
            failure = nil
            do {
                guard #available(macOS 26, visionOS 26, *) else { throw ExternalStereoMovie.Problem.decoder }
                let result = try await gate.run { try await clip.timingImage(read.index) }
                try Task.checkCancellation()
                guard selected == index, read.attempt == alternateAttempt else { return }
                alternate = result
                loaded = read.index
            } catch {
                guard !Task.isCancelled, selected == index, read.attempt == alternateAttempt else { return }
                failure = error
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
                    Image(image, scale: 1, label: Text(clip.stereoEnabled ? "Left eye" : "Base view"))
                        .resizable().scaledToFit()
                        .overlay {
                            if inspecting, readings.count == 2, let reading = readings[primary ? 0 : 1] {
                                markers(reading)
                            }
                        }
                } else if sample == nil { Text("Out of range") }
                else if let failure {
                    StereoReadIssue(error: failure, retryLabel: "Retry 30 frames per second comparison") {
                        alternateAttempt += 1
                    }
                    .padding(.horizontal, 10)
                } else { ProgressView() }
            }
            .frame(width: 312, height: 167)
            .clipShape(RoundedRectangle(cornerRadius: 12))
            if let sample {
                Text(String(format: "Pair %d   ·   %.6f s", sample + 1, clip.timestamps[sample].seconds))
                    .font(StudioTheme.mono)
            } else { Text("No such pair").font(StudioTheme.mono) }
        }
        .font(StudioTheme.small)
        .accessibilityElement(children: !primary && failure != nil ? .contain : .combine)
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

private extension StereoTimingView {
    @ViewBuilder func dialPanel(assumed: Int?) -> some View {
        HStack {
            Button { dialMode = .chart } label: { Label("Chart", systemImage: "chevron.backward") }
            Spacer()
            Text("Time from pixels").font(.headline)
            Spacer()
            Button { dialMode = dialMode == .pins ? .rays : .pins } label: {
                Label("Use rays", systemImage: dialMode == .rays ? "checkmark.circle.fill" : "circle")
            }
            .buttonStyle(StudioButton(selected: dialMode == .rays, compact: true))
            .accessibilityValue(dialMode == .rays ? "On" : "Off")
            .accessibilityHint("Include the compass direction for a second check.")
        }
        .buttonStyle(StudioButton(compact: true))
        if let assumed, readings.count == 2 {
            HStack(spacing: 16) {
                reading(readings[0], index: index, title: "Original timing")
                reading(readings[1], index: assumed, title: "Assuming 30 frames per second")
            }
            let values = readings.map { $0?.answer(withRays: dialMode == .rays) }
            if let delta = DialComparison.seconds(values[0], values[1], first: index, second: assumed,
                                                  requireLeft: clip.stereoEnabled) {
                Text(delta == 0 ? "Both lookups use the same picture." :
                    String(format: "The dials place the 30 fps picture %.3f ms %@.", abs(delta) * 1_000,
                           delta > 0 ? "later" : "earlier"))
                    .font(StudioTheme.body).foregroundStyle(delta == 0 ? Color.white : StudioTheme.amber)
            }
            let ambiguous = readings.contains { ($0?.candidates.count ?? 0) > 1 }
            Text(dialHint(ambiguous: ambiguous, answers: values))
                .font(StudioTheme.small).foregroundStyle(StudioTheme.muted)
                .fixedSize(horizontal: false, vertical: true)
        } else if failure != nil || assumed == nil {
            Text("Two decoded pictures are needed for this comparison.").foregroundStyle(StudioTheme.amber)
        } else { ProgressView("Locating both white pins…") }
    }

    func dialHint(ambiguous: Bool, answers: [StereoDialClock.Slot?]) -> String {
        if dialMode == .pins && ambiguous {
            return "The pin positions repeat. Select Use rays to compare the compass direction."
        }
        if answers.contains(nil) {
            return "The pattern is unclear. Try another picture or return to the chart."
        }
        if answers[0]?.right != answers[1]?.right {
            return "The pictures appear to use different cameras. No time comparison is available."
        }
        if dialMode == .pins { return "Select Use rays for a second check with the lunar compass." }
        return "The four rays repeat every 90°. This check applies only to Solar & Lunar."
    }

    func reading(_ result: StereoDialClock.Reading?, index: Int, title: String) -> some View {
        let pins = result?.candidates ?? []
        let answer = result?.answer(withRays: dialMode == .rays)
        let candidates = pins.map { String($0.index + 1) }.joined(separator: " or ")
        let conflict = answer.flatMap { slot -> String? in
            if slot.index != index { return "Different picture time" }
            if clip.stereoEnabled && slot.right { return "Unexpected camera" }
            return nil
        }
        let verdict = conflict ?? (dialMode == .pins ? "Pins fit this timestamp" : "Pins and rays fit this timestamp")
        let unresolved = pins.isEmpty ? "No matching pin positions" : "Weak or inconsistent rays"
        return VStack(alignment: .leading, spacing: 5) {
            if let answer {
                let correct = conflict == nil
                Label(String(format: "Pair %d  ·  %.6f s", answer.index + 1, answer.time.seconds),
                      systemImage: correct ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                    .foregroundStyle(correct ? StudioTheme.cyan : StudioTheme.coral)
                    .font(StudioTheme.mono)
                Text(verdict)
            } else if pins.count > 1 && dialMode == .pins {
                Label("Pair \(candidates)", systemImage: "questionmark.circle")
                    .foregroundStyle(StudioTheme.amber)
                Text("Two possible times")
            } else {
                Label("Unresolved", systemImage: "minus.circle").foregroundStyle(StudioTheme.amber)
                Text(unresolved)
            }
        }
        .font(StudioTheme.small)
        .frame(maxWidth: .infinity, minHeight: 43, alignment: .leading)
        .padding(.horizontal, 12).padding(.vertical, 9)
        .background(StudioTheme.panel, in: RoundedRectangle(cornerRadius: 11))
        .accessibilityRepresentation {
            VStack {
                Text(title)
                if let answer {
                    Text(String(format: "Pair %d at %.6f seconds", answer.index + 1, answer.time.seconds))
                    Text(verdict)
                } else if pins.count > 1 && dialMode == .pins { Text("Two possible pairs, \(candidates)") }
                else { Text("Unresolved. \(unresolved)") }
            }.accessibilityElement(children: .combine)
        }
    }

    func markers(_ result: StereoDialClock.Reading) -> some View {
        Canvas { context, size in
            let k = size.width / Double(StereoLab.width)
            var marks = Path()
            for p in [result.lunar, result.solar] {
                marks.addEllipse(in: CGRect(x: p.x * k - 7, y: p.y * k - 7, width: 14, height: 14))
            }
            if dialMode == .rays, let direction = result.direction, direction.usable {
                let p = result.lunar
                for i in 0..<4 {
                    let theta = direction.angle + Double(i) * .pi / 2
                    marks.move(to: .init(x: p.x * k + 12 * cos(theta), y: p.y * k + 12 * sin(theta)))
                    marks.addLine(to: .init(x: p.x * k + 23 * cos(theta), y: p.y * k + 23 * sin(theta)))
                }
            }
            context.stroke(marks, with: .color(.black.opacity(0.85)), lineWidth: 3)
            context.stroke(marks, with: .color(.white), lineWidth: 1.3)
        }.allowsHitTesting(false).accessibilityHidden(true)
    }
}

/// Withhold the optical time difference unless both estimates agree with
/// their own claimed slots and with each other about the camera. A base
/// layer has no authoritative eye tag. Never label it left or right in UI.
enum DialComparison {
    static func seconds(_ a: StereoDialClock.Slot?, _ b: StereoDialClock.Slot?,
                        first: Int, second: Int, requireLeft: Bool) -> Double? {
        guard let a, let b, a.index == first, b.index == second,
              a.right == b.right, !requireLeft || !a.right,
              StereoLab.times.indices.contains(first), StereoLab.times.indices.contains(second)
        else { return nil }
        return (b.time - a.time).seconds
    }
}
