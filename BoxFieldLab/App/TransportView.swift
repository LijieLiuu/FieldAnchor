import SwiftUI

/// Keep the visible precision while giving VoiceOver unambiguous units.
func spokenMeasurement(_ value: Float?, unit: String) -> String {
    guard let value else { return "Unavailable" }
    switch unit {
    case "mm": return String(format: "%.1f millimeters", value)
    case "°": return String(format: "%.1f degrees", value)
    case "ms": return String(format: "%.0f milliseconds", value)
    case "%": return String(format: "%.0f percent", value)
    default: return "\(value) \(unit)"
    }
}

extension ReplayAnalysis.Metric {
    func timelineValue(_ frame: ReplayFrame, comparingWith replay: PreparedReplay?) -> String {
        let point = ReplayAnalysis.Point(frame, comparingWith: replay)
        let time = String(format: "%.3f seconds", point.time)
        let measurement = spokenMeasurement(value(point), unit: unit)
        var description = "\(time), \(frame.statusLabel), \(measurement)"
        if requiresReference && replay != nil {
            description += ", Hold error \(spokenMeasurement(held(point), unit: unit))"
        }
        return description
    }
}

struct TransportView: View {
    @Bindable var studio: AppModel
    @Environment(\.accessibilityDifferentiateWithoutColor) private var hatchLoss
    @Environment(\.scenePhase) private var phase
    @Environment(\.isEnabled) private var enabled
    @Binding var sheet: StudioSheet?
    @GestureState private var dragging = false
    @State private var scrubID: UUID?
    #if os(visionOS)
    private let transportSpacing: CGFloat = 16
    #else
    private let transportSpacing: CGFloat = 7
    #endif

    var body: some View {
        let metric = studio.plotMetric
        let paired = studio.showingHold
        let limit = studio.plotLimit
        let takeID = studio.takeID
        let analysisID = studio.analysis.id
        let canScrub = enabled && phase == .active && sheet == nil
        VStack(spacing: 12) {
            HStack(spacing: 12) {
                Menu {
                    ForEach(ReplayAnalysis.Metric.allCases, id: \.self) { item in
                        if !item.requiresReference || studio.replay.take.source == .synthetic {
                            Button { studio.plotMetric = item } label: {
                                if item == metric { Label(item.rawValue, systemImage: "checkmark") }
                                else { Text(item.rawValue) }
                            }
                        }
                    }
                    if let peak = studio.analysis.peak(metric) {
                        Section("Jump to chart peak") {
                            peakAction("Display", metric: metric, peak: peak, analysisID: analysisID)
                            if paired, let held = studio.analysis.peak(metric, held: true) {
                                peakAction("Hold", metric: metric, peak: held, analysisID: analysisID)
                            }
                        }
                    }
                } label: {
                    SectionTitle(metric.rawValue)
                }
                .fixedSize()
                #if os(visionOS)
                .tint(.white.opacity(0.13))
                #endif
                .accessibilityLabel("Timeline measure")
                .accessibilityValue(metric.rawValue)
                Spacer()
                if metric.requiresReference {
                    Button { studio.compareHold.toggle() } label: {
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
                KeyDot(title: "Lost", color: StudioTheme.coral, striped: hatchLoss)
                Text(String(format: "0 – %.1f %@", limit, metric.unit)).font(StudioTheme.mono)
                    .foregroundStyle(StudioTheme.muted).frame(minWidth: 100, alignment: .trailing)
            }
            GeometryReader { proxy in
                let x = max(0, min(1, studio.frame.time / studio.replay.duration)) * proxy.size.width
                ZStack(alignment: .leading) {
                    ProfilePlot(analysis: studio.analysis, limit: limit, duration: studio.replay.duration,
                                metric: metric, compare: paired, hatchLoss: hatchLoss)
                        .equatable()
                    Rectangle().fill(.white).frame(width: 1.8).offset(x: x - 0.9)
                    Circle().fill(.white).frame(width: 8, height: 8)
                        .offset(x: x - 4, y: -proxy.size.height * 0.5)
                }
                .contentShape(.rect)
                .gesture(DragGesture(minimumDistance: 0)
                    .updating($dragging) { _, active, _ in active = true }
                    .onChanged { touch in
                        guard canScrub else { return }
                        if scrubID == nil { scrubID = studio.beginScrub(in: takeID) }
                        guard let scrubID else { return }
                        studio.scrub(to: time(at: touch, width: proxy.size.width), owner: scrubID)
                    }
                    .onEnded { touch in
                        finishScrub(at: canScrub ? time(at: touch, width: proxy.size.width) : nil)
                    })
                .onChange(of: dragging) { _, active in
                    // GestureState also resets when the system cancels a drag.
                    // Let a synchronous onEnded consume a successful release first.
                    guard !active, let id = scrubID else { return }
                    Task { @MainActor in
                        if scrubID == id && !dragging { finishScrub(at: nil) }
                    }
                }
                .onChange(of: canScrub) { _, allowed in
                    // Invalidate the owner, but keep its ID until release.
                    // Reactivating the window cannot revive the same drag.
                    if !allowed, let id = scrubID { studio.finishScrub(id, at: nil) }
                }
                .onDisappear { finishScrub(at: nil) }
                .accessibilityElement()
                .accessibilityLabel("Timeline, \(metric.rawValue)")
                .accessibilityValue(metric.timelineValue(studio.frame, comparingWith: paired ? studio.replay : nil))
                .accessibilityAdjustableAction { change in studio.step(change == .increment ? 1 : -1) }
            }
            .frame(height: 54)
            HStack(spacing: transportSpacing) {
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
                Button { sheet = .editingTime(studio) } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "clock").foregroundStyle(StudioTheme.cyan)
                        ViewThatFits(in: .horizontal) {
                            if !studio.playing {
                                Text("\(ReplayTime.text(studio.frame.time)) / \(ReplayTime.text(studio.replay.duration)) s")
                                Text("\(ReplayTime.text(studio.frame.time)) s")
                            }
                            Text(String(format: "%05.2f / %05.2f s", studio.frame.time, studio.replay.duration))
                            Text(String(format: "%05.2f s", studio.frame.time))
                        }.font(StudioTheme.mono)
                    }
                }
                .keyboardShortcut("g", modifiers: .command)
                .help("Go to time…")
                .accessibilityLabel("Go to time")
                .accessibilityValue(studio.playing ?
                    String(format: "%.3f of %.3f seconds", studio.frame.time, studio.replay.duration) :
                    "\(ReplayTime.text(studio.frame.time)) of \(ReplayTime.text(studio.replay.duration)) seconds")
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
                #if os(visionOS)
                .tint(.white.opacity(0.13))
                #endif
                .accessibilityLabel("Playback speed")
                .accessibilityValue(rateLabel(studio.rate))
            }
            .buttonStyle(StudioButton(compact: true))
            .lineLimit(1)
        }
        .padding(18).studioPanel()
    }

    private func peakAction(_ label: String, metric: ReplayAnalysis.Metric,
                            peak: ReplayAnalysis.Peak, analysisID: UUID) -> some View {
        let amount = String(format: "%.2f %@", peak.value, metric.unit)
        let unit = metric.unit == "ms" ? "milliseconds" : metric.unit == "°" ? "degrees" : "millimeters"
        let spoken = String(format: "%.2f %@ at %@ seconds", peak.value, unit, ReplayTime.text(peak.time))
        return Button("\(label) · \(amount) at \(ReplayTime.text(peak.time)) s") {
            guard studio.isReplay, !studio.retuning, studio.analysis.id == analysisID, studio.plotMetric == metric else { return }
            studio.pause()
            studio.seek(peak.time)
        }
        .accessibilityLabel("Jump to \(label) chart peak, \(spoken)")
        .disabled(studio.retuning)
    }

    private func rateLabel(_ rate: Double) -> String { String(format: "%.2g×", rate) }

    private func time(at touch: DragGesture.Value, width: CGFloat) -> Double {
        touch.location.x / max(1, width) * studio.replay.duration
    }

    private func finishScrub(at release: Double?) {
        guard let id = scrubID else { return }
        scrubID = nil
        studio.finishScrub(id, at: release)
    }
}

/// The timeline can land between two frames. Preview the image containing the
/// proposed time before committing a single seek to the shared player.
struct TimeEditor: View {
    let studio: AppModel
    let takeID: UUID
    @Environment(\.dismiss) private var dismiss
    @FocusState private var editing: Bool
    @State private var selection: TextSelection?
    @State private var text: String

    init(studio: AppModel, takeID: UUID, seconds: Double) {
        self.studio = studio
        self.takeID = takeID
        _text = State(initialValue: ReplayTime.text(seconds))
    }

    private var hint: String {
        let end = ReplayTime.text(studio.replay.duration)
        return target == nil ? "Enter 0 to \(end) s with up to 6 decimals." :
            "0 to \(end) s · Up to 6 decimal places"
    }

    private var target: Double? { ReplayTime.parse(text, duration: studio.replay.duration) }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Go to time").font(.headline)
            HStack {
                TextField("Seconds", text: $text, selection: $selection)
                    .font(.body.monospacedDigit()).textFieldStyle(.roundedBorder)
                    .focused($editing).onSubmit { commit() }
                    .accessibilityHint(hint)
                Text("seconds").foregroundStyle(.secondary)
            }
            Text(hint)
                .font(StudioTheme.small).foregroundStyle(target == nil ? StudioTheme.amber : StudioTheme.muted)
                .fixedSize(horizontal: false, vertical: true)
            if let movie = studio.movie {
                let image = target.map { MovieFrameTime(at: $0, duration: movie.duration) }
                HStack {
                    Text(image.map { "Frame \($0.index + 1)" } ?? "Frame —")
                    Spacer()
                    Text(image.map { String(format: "Pose +%.3f ms", $0.offsetMS) } ?? "Pose —")
                }.font(StudioTheme.mono).accessibilityElement(children: .combine)
                Button {
                    if let image { text = ReplayTime.text(image.poseSampleTime) }
                } label: {
                    Text(image.map { "Use frame start · \(ReplayTime.text($0.poseSampleTime)) s" } ?? "Use frame start")
                        .frame(maxWidth: .infinity)
                }.buttonStyle(StudioButton(compact: true))
                    .disabled(image == nil || target == image?.poseSampleTime)
            }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Go") { commit() }.keyboardShortcut(.defaultAction)
                    .buttonStyle(StudioButton(prominent: true))
                    .disabled(target == nil)
            }
        }
        .buttonStyle(StudioButton()).padding(24).frame(width: 392)
        .background(StudioTheme.dark)
        .foregroundStyle(.white).tint(StudioTheme.cyan).preferredColorScheme(.dark)
        .defaultFocus($editing, true)
        .onChange(of: editing) { _, focused in
            if focused { selection = TextSelection(range: text.startIndex..<text.endIndex) }
        }
        .onChange(of: studio.takeID, initial: true) { _, id in if id != takeID { dismiss() } }
        .onChange(of: studio.isReplay, initial: true) { _, active in if !active { dismiss() } }
    }

    private func commit() {
        guard let target else { return }
        studio.go(to: target, in: takeID)
        dismiss()
    }
}

private struct KeyDot: View {
    let title: String
    let color: Color
    var striped = false
    var body: some View {
        HStack(spacing: 5) {
            RoundedRectangle(cornerRadius: 2).fill(color).frame(width: 10, height: 10)
                .overlay {
                    if striped { LossHatch(step: 4).stroke(StudioTheme.dark, lineWidth: 1.5) }
                }
            Text(title).font(StudioTheme.small).foregroundStyle(StudioTheme.muted)
        }
    }
}

/// Use the same diagonal motif in the key and on lost spans.
/// Each segment ends at the bounds of its span.
private struct LossHatch: Shape {
    let step: CGFloat

    func path(in rect: CGRect) -> Path {
        var path = Path()
        for x in stride(from: rect.minX + step / 2, to: rect.maxX + rect.height, by: step) {
            let left = max(rect.minX, x - rect.height)
            let right = min(rect.maxX, x)
            path.move(to: CGPoint(x: left, y: rect.minY + (x - left)))
            path.addLine(to: CGPoint(x: right, y: rect.minY + (x - right)))
        }
        return path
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
    let hatchLoss: Bool
    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.analysis.id == rhs.analysis.id && lhs.duration == rhs.duration && lhs.limit == rhs.limit &&
            lhs.metric == rhs.metric && lhs.compare == rhs.compare && lhs.hatchLoss == rhs.hatchLoss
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
                    let bounds = CGRect(x: start, y: 0, width: end - start, height: height)
                    cg.fill(Path(bounds), with: .color(fill.opacity(0.22)))
                    if hatchLoss, lastState == .lost, !bounds.isEmpty {
                        cg.stroke(LossHatch(step: 9).path(in: bounds),
                                  with: .color(fill.opacity(0.76)), lineWidth: 1.5)
                    }
                }
            }
            for sample in analysis.waveform {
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

/// Each window owns its own prompt and the specific take under review.
struct CaptureButton: View {
    let studio: AppModel
    let label: String
    @State private var confirming = false
    @State private var candidate: SpatialTake?

    var body: some View {
        let active = studio.live.recordingActive
        Button(active ? "Stop recording" : label) {
            if active { studio.stopRecording() }
            else if let take = studio.live.recording {
                candidate = take
                confirming = true
            } else { studio.startRecording() }
        }
        .disabled(!active && studio.frame.state.trackingState != .tracked)
        .onChange(of: active) { _, _ in
            confirming = false
            candidate = nil
        }
        .confirmationDialog("Replace the last recording?", isPresented: $confirming,
                            titleVisibility: .visible, presenting: candidate) { take in
            Button("Record new take", role: .destructive) { studio.startRecording(replacing: take) }
            Button("Keep last take", role: .cancel) {}
        } message: { _ in
            Text("A new take replaces the recording in memory. Review and export the last take first if you want to keep it.")
        }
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
                CaptureButton(studio: studio, label: "Record take")
                    .buttonStyle(StudioButton(prominent: true))
            } else {
                Button(studio.manualVisible ? "Hide box" : "Show box") { studio.manualVisible.toggle() }
                    .buttonStyle(StudioButton(prominent: true))
            }
        }.padding(20).studioPanel()
    }
}
