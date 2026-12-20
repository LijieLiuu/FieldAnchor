import SwiftUI

struct TransportView: View {
    @Bindable var studio: AppModel
    @State private var compareHold: Bool?
    @State private var choice: ReplayAnalysis.Metric?
    @State private var scrubbing = false
    @State private var resume = false

    private var metric: ReplayAnalysis.Metric {
        if let choice, !choice.requiresReference || studio.replay.take.source == .synthetic { return choice }
        if studio.scenario == .phoneLift || studio.scenario == .yawFlipStress { return .angleCorrection }
        return studio.replay.take.source == .synthetic ? .error : .correction
    }

    var body: some View {
        let paired = (compareHold ?? (studio.replay.take.timing == .simulated)) && metric.requiresReference
        let limit = metric.limit(for: studio.analysis, compareHold: paired)
        VStack(spacing: 12) {
            HStack(spacing: 12) {
                Menu {
                    ForEach(ReplayAnalysis.Metric.allCases, id: \.self) { item in
                        if !item.requiresReference || studio.replay.take.source == .synthetic {
                            Button { choice = item } label: {
                                if item == metric { Label(item.rawValue, systemImage: "checkmark") }
                                else { Text(item.rawValue) }
                            }
                        }
                    }
                } label: {
                    SectionTitle(metric.rawValue)
                }
                .fixedSize()
                .accessibilityLabel("Timeline measure")
                .accessibilityValue(metric.rawValue)
                Spacer()
                if metric.requiresReference {
                    Button { compareHold = !paired } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "minus")
                            Text("Hold")
                        }
                    }
                    .buttonStyle(StudioButton(selected: paired, compact: true))
                    .foregroundStyle(StudioTheme.muted)
                    .help("Compare with holding the latest raw observation.")
                    .accessibilityLabel("Compare with the last observation held still")
                    .accessibilityValue(paired ? "On" : "Off")
                }
                KeyDot(title: "Gap", color: StudioTheme.amber)
                KeyDot(title: "Lost", color: StudioTheme.coral)
                Text(String(format: "0 – %.1f %@", limit, metric.unit)).font(StudioTheme.mono)
                    .foregroundStyle(StudioTheme.muted).frame(minWidth: 100, alignment: .trailing)
            }
            GeometryReader { proxy in
                let x = max(0, min(1, studio.frame.time / studio.replay.duration)) * proxy.size.width
                ZStack(alignment: .leading) {
                    ProfilePlot(analysis: studio.analysis, limit: limit, duration: studio.replay.duration, metric: metric, compare: paired)
                        .equatable()
                    Rectangle().fill(.white).frame(width: 1.8).offset(x: x - 0.9)
                    Circle().fill(.white).frame(width: 8, height: 8)
                        .offset(x: x - 4, y: -proxy.size.height * 0.5)
                }
                .contentShape(.rect)
                .gesture(DragGesture(minimumDistance: 0).onChanged { touch in
                    if !scrubbing {
                        scrubbing = true
                        resume = studio.playing
                        studio.pause()
                    }
                    studio.seek(touch.location.x / max(1, proxy.size.width) * studio.replay.duration)
                }.onEnded { _ in
                    if resume && studio.frame.time < studio.replay.duration { studio.play() }
                    scrubbing = false
                })
                .accessibilityElement()
                .accessibilityLabel("Timeline, \(metric.rawValue)")
                .accessibilityValue(String(format: "%.2f seconds", studio.frame.time))
                .accessibilityAdjustableAction { change in studio.step(change == .increment ? 1 : -1) }
            }
            .frame(height: 54)
            HStack(spacing: 7) {
                Button { studio.seek(0) } label: { Image(systemName: "backward.end.fill") }
                    .accessibilityLabel("Restart")
                Button { studio.step(-1) } label: { Image(systemName: "backward.frame.fill") }
                    .keyboardShortcut(.leftArrow, modifiers: []).accessibilityLabel("Previous event")
                Button { studio.playing ? studio.pause() : studio.play() } label: {
                    Image(systemName: studio.playing ? "pause.fill" : "play.fill").frame(width: 20)
                }.buttonStyle(StudioButton(prominent: true))
                    .keyboardShortcut(.space, modifiers: [])
                    .accessibilityLabel(studio.playing ? "Pause" : "Play")
                Button { studio.step(1) } label: { Image(systemName: "forward.frame.fill") }
                    .keyboardShortcut(.rightArrow, modifiers: []).accessibilityLabel("Next event")
                Button { studio.toggleLoop() } label: { Image(systemName: "repeat") }
                    .buttonStyle(StudioButton(selected: studio.transport.loops, compact: true))
                    .accessibilityLabel("Repeat")
                    .accessibilityValue(studio.transport.loops ? "On" : "Off")
                Text(String(format: "%05.2f / %05.2f s", studio.frame.time, studio.replay.duration))
                    .font(StudioTheme.mono).foregroundStyle(StudioTheme.muted)
                    .padding(.leading, 4)
                Spacer(minLength: 3)
                Menu {
                    ForEach([0.25,0.5,1,1.5,2], id: \.self) { rate in
                        Button { studio.setRate(rate) } label: {
                            if studio.rate == rate { Label(rateLabel(rate), systemImage: "checkmark") }
                            else { Text(rateLabel(rate)) }
                        }
                    }
                } label: {
                    Text(rateLabel(studio.rate)).font(StudioTheme.body)
                }
                .frame(maxWidth: 86)
                .accessibilityLabel("Playback speed")
            }
            .buttonStyle(StudioButton(compact: true))
            .lineLimit(1)
        }
        .padding(18).studioPanel()
        .onChange(of: studio.scenario) { _, _ in
            choice = nil
            compareHold = nil
        }
    }

    private func rateLabel(_ rate: Double) -> String { String(format: "%.2g×", rate) }
}

private struct KeyDot: View {
    let title: String
    let color: Color
    var body: some View {
        HStack(spacing: 5) {
            RoundedRectangle(cornerRadius: 2).fill(color).frame(width: 10, height: 10)
            Text(title).font(StudioTheme.small).foregroundStyle(StudioTheme.muted)
        }
    }
}

/// The waveform is immutable between take or parameter changes. Playhead
/// movement is a separate layer and doesn't retessellate the entire chart.
private struct ProfilePlot: View, Equatable {
    let analysis: ReplayAnalysis
    let limit: Float
    let duration: Double
    let metric: ReplayAnalysis.Metric
    let compare: Bool
    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.analysis.id == rhs.analysis.id && lhs.duration == rhs.duration && lhs.limit == rhs.limit && lhs.metric == rhs.metric && lhs.compare == rhs.compare
    }

    var body: some View {
        Canvas { cg, size in
            let width = size.width
            let height = size.height
            for i in 0...4 {
                let y = CGFloat(i) * height * 0.25
                cg.fill(Path(CGRect(x: 0, y: y, width: width, height: 0.7)), with: .color(.white.opacity(0.12)))
            }
            var line = Path()
            var connected = false
            var held = Path()
            var heldConnected = false
            var start: CGFloat = 0
            var lastState: TrackingLifecycleState = .notSeen
            func band(until end: CGFloat) {
                if lastState == .temporarilyLost || lastState == .lost {
                    let fill = lastState == .lost ? StudioTheme.coral : StudioTheme.amber
                    cg.fill(Path(CGRect(x: start, y: 0, width: end - start, height: height)),
                            with: .color(fill.opacity(0.22)))
                }
            }
            for sample in analysis.points {
                let x = width * sample.time / duration
                if sample.state != lastState {
                    band(until: x)
                    lastState = sample.state
                    start = x
                }
                if compare, let raw = metric.held(sample) {
                    let p = CGPoint(x: x, y: height - 2 - (height - 4) * CGFloat(raw / limit))
                    if heldConnected { held.addLine(to: p) } else { held.move(to: p) }
                    heldConnected = true
                } else { heldConnected = false }
                guard let v = metric.value(sample) else { connected = false; continue }
                let point = CGPoint(x: x, y: height - 2 - (height - 4) * CGFloat(v / limit))
                if connected { line.addLine(to: point) }
                else { line.move(to: point) }
                connected = true
            }
            band(until: width)
            if compare {
                cg.stroke(held, with: .color(.white.opacity(0.8)), style: StrokeStyle(lineWidth: 1.3, dash: [4, 3]))
            }
            cg.stroke(line, with: .color(StudioTheme.cyan), style: StrokeStyle(lineWidth: 1.65, lineJoin: .round))
        }.accessibilityHidden(true)
    }
}

struct LiveStrip: View {
    let studio: AppModel
    var body: some View {
        HStack(spacing: 20) {
            VStack(alignment: .leading, spacing: 6) {
                SectionTitle("Source events")
                Text("\(studio.live.count)").monospacedDigit()
            }
            VStack(alignment: .leading, spacing: 6) {
                SectionTitle("Rejected")
                Text("\(studio.live.rejected)").monospacedDigit()
            }
            VStack(alignment: .leading, spacing: 6) {
                SectionTitle("Latest decision")
                Text(studio.frame.decision.rawValue).monospacedDigit()
            }
            Spacer(minLength: 4)
            if studio.isHardware {
                Button(studio.live.recordingActive ? "Stop recording" : "Record take") { studio.toggleRecord() }
                    .buttonStyle(StudioButton(prominent: true))
                    .disabled(!studio.live.recordingActive && studio.frame.state.trackingState != .tracked)
            } else {
                Button(studio.manualVisible ? "Hide box" : "Show box") { studio.manualVisible.toggle() }
                    .buttonStyle(StudioButton(prominent: true))
            }
        }.padding(20).studioPanel()
    }
}
