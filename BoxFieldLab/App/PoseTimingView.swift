import SwiftUI

/// A local cursor can cross a report without seeking an AVPlayer or moving
/// another window's playhead. All evaluation uses the paused filter settings.
struct PoseTimingView: View {
    let timeline: PoseTimeline
    let close: () -> Void
    @State private var selection: PoseTimeline.Cursor?

    @State private var comparing = false
    @State private var sideView = true

    private var cursor: PoseTimeline.Cursor { selection ?? timeline.opening }
    private var dualClock: Bool { timeline.replay.take.timing != nil }
    private var focus: Int { cursor.focus }
    private var first: Bool { focus == 0 }

    var body: some View {
        let now = timeline.read(cursor)
        VStack(alignment: .leading, spacing: 11) {
            HStack(spacing: 14) {
                Text("Pose timing").font(.title2.bold()).fixedSize()
                Text(timeline.title).lineLimit(1).truncationMode(.middle)
                    .foregroundStyle(StudioTheme.muted)
                Spacer()
                Button { comparing.toggle() } label: {
                    if comparing { Label("Show clocks", systemImage: "clock") }
                    else { Label("Compare poses", systemImage: "rectangle.split.2x1") }
                }
                .buttonStyle(StudioButton(selected: comparing, compact: true))
                .fixedSize().disabled(first && !comparing)
                .accessibilityHint("Compare reconstructed poses one microsecond apart with a fixed camera.")
                Button("Done", action: close).keyboardShortcut(.cancelAction)
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 11) {
                    if comparing, !first { posePair }
                    else { clocks(now) }
                    boundary
                    shortcuts
                    Text(clockNote)
                        .foregroundStyle(StudioTheme.muted).font(StudioTheme.small)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }.scrollBounceBehavior(.basedOnSize)
        }
        .font(StudioTheme.body).buttonStyle(StudioButton())
        .padding(.horizontal, 24).padding(.vertical, 18)
        #if os(visionOS)
        .frame(width: 734, height: 678, alignment: .top)
        #else
        .frame(width: 682, height: 604, alignment: .top)
        #endif
        .foregroundStyle(.white).tint(StudioTheme.cyan)
        .background(StudioTheme.dark).preferredColorScheme(.dark)
        #if os(visionOS) && targetEnvironment(simulator)
        .onAppear {
            if !first, CommandLine.arguments.contains("--compare-poses") { comparing = true }
        }
        #endif
    }

    private func clocks(_ now: PoseTimeline.Reading) -> some View {
        let accepted = now.accepted
        let status = now.frame.state.trackingState
        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    SectionTitle("Pose age")
                    Text(now.age.map(milliseconds) ?? "No visible pose")
                        .font(.system(size: 30, weight: .semibold, design: .rounded)).monospacedDigit()
                }.accessibilityElement(children: .combine)
                Spacer()
                VStack(alignment: .trailing, spacing: 4) {
                    Text(status.label).foregroundStyle(status == .tracked ? StudioTheme.cyan : StudioTheme.amber)
                    if let accepted {
                        Text("Last accepted position  ·  #\(accepted.index + 1)")
                    } else { Text("No position accepted") }
                }.font(StudioTheme.small).accessibilityElement(children: .combine)
            }
            HStack(spacing: 8) {
                stamp(dualClock ? "Source" : "Update", accepted?.source, color: StudioTheme.cyan)
                if dualClock {
                    stamp("Arrival", accepted?.event.timeUs, color: StudioTheme.amber)
                }
                stamp("Cursor", now.tick, color: .white)
            }
            if let offset = accepted?.event.deliveryOffsetUs, let elapsed = now.sinceArrival {
                elapsedBar(offset, elapsed, visible: now.visible)
            }
            if now.visible, let signed = now.signedAge, signed < 0 {
                Text("The update is \(milliseconds(-signed)) ahead of the cursor. Prediction uses zero age.")
                    .foregroundStyle(StudioTheme.amber).font(StudioTheme.small)
            }
            if let latest = now.latest {
                Divider()
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text("Latest #\(latest.index + 1)").foregroundStyle(StudioTheme.muted)
                    Text(reason(latest))
                    Spacer(minLength: 0)
                    Text(seconds(latest.event.timeUs)).font(StudioTheme.mono).foregroundStyle(StudioTheme.muted)
                }.font(StudioTheme.small).accessibilityElement(children: .combine)
                if now.atEndMarker {
                    Text("The stop marker adds no new measurement.")
                        .font(StudioTheme.small).foregroundStyle(StudioTheme.muted)
                }
            }
        }
        .padding(16).studioPanel()
    }

    private var posePair: some View {
        let left = timeline.read(timeline.cursor(event: focus, before: true))
        let right = timeline.read(timeline.cursor(event: focus))
        let available = left.visible && right.visible
        let side = available && sideView
        let camera = StageCamera(comparing: left.frame, with: right.frame, in: timeline.replay.take, sideView: side)
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 14) {
                preview("1 µs before", left, camera)
                preview(dualClock && !right.atEndMarker ? "At arrival" : "At event", right, camera)
            }
            HStack {
                if available {
                    Button { sideView.toggle() } label: { Text("Side view") }
                        .buttonStyle(StudioButton(selected: side, compact: true))
                        .accessibilityAddTraits(side ? .isSelected : [])
                        .accessibilityHint("View this pair perpendicular to the change in estimated center.")
                }
                Text(side ? "One camera perpendicular to the center shift in this pair."
                     : "Both estimates use the same camera for this pair.")
                    .font(StudioTheme.small).foregroundStyle(StudioTheme.muted)
            }
        }
    }

    private func preview(_ title: String, _ reading: PoseTimeline.Reading, _ camera: StageCamera) -> some View {
        let selected = cursor.tick == reading.tick
        let parameters = timeline.replay.parameters
        let age = reading.age.map(milliseconds) ?? "No visible pose"
        return VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(title).font(StudioTheme.body)
                Spacer()
                Text(seconds(reading.tick)).font(StudioTheme.mono).foregroundStyle(StudioTheme.muted)
            }
            ZStack {
                if reading.visible {
                    ReconstructionCanvas(camera: camera, frame: reading.frame, parameters: parameters,
                                         options: StageOptions(showParticles: false, showRaw: false))
                        .accessibilityHidden(true)
                } else {
                    StudioTheme.panel
                    Text("No visible pose").foregroundStyle(StudioTheme.muted)
                }
            }
            .frame(height: 152)
            .clipShape(RoundedRectangle(cornerRadius: 14))
            .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(
                selected ? StudioTheme.cyan : StudioTheme.stroke, lineWidth: selected ? 2 : 1))
            HStack(spacing: 6) {
                if reading.visible { Text("Age \(age)") }
                else { Text(reading.frame.state.trackingState.label) }
                Spacer(minLength: 1)
                if reading.visible, let error = reading.frame.centerErrorMM {
                    Text(String(format: "%.2f mm center error", error)).foregroundStyle(StudioTheme.amber)
                        .help("Distance from the estimated center to the reference center.")
                }
            }.font(StudioTheme.small).monospacedDigit()
        }
        .frame(maxWidth: .infinity)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func stamp(_ title: String, _ tick: Int?, color: Color) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).foregroundStyle(StudioTheme.muted).font(StudioTheme.small)
            Text(tick.map(seconds) ?? "—").font(.system(.title3, design: .monospaced).weight(.medium))
                .lineLimit(1).minimumScaleFactor(0.75).foregroundStyle(color)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }

    /// A negative offset is a signed clock comparison. It has no physical
    /// length on this bar. Keep the number and explain it in text instead.
    private func elapsedBar(_ offset: Int, _ since: Int, visible: Bool) -> some View {
        let aligned = timeline.replay.take.timing == .aligned
        let label = aligned ? "aligned offset" : "to arrival"
        return VStack(spacing: 7) {
            if offset >= 0, offset + since > 0, visible {
                GeometryReader { bounds in
                    let fraction = CGFloat(offset) / CGFloat(offset + since)
                    HStack(spacing: 0) {
                        StudioTheme.cyan.frame(width: bounds.size.width * fraction)
                        StudioTheme.amber
                    }.clipShape(Capsule())
                }.frame(height: 6).accessibilityHidden(true)
            }
            HStack {
                Text("\(milliseconds(offset)) \(offset < 0 ? "clock offset" : label)")
                    .foregroundStyle(StudioTheme.cyan)
                Spacer()
                Text("\(milliseconds(since)) since arrival").foregroundStyle(StudioTheme.amber)
            }.font(StudioTheme.small).monospacedDigit()
        }.accessibilityElement(children: .combine)
    }

    private var boundary: some View {
        let target = timeline.report(focus)
        let before = timeline.cursor(event: focus, before: true)
        let at = timeline.cursor(event: focus)
        let prior = timeline.read(before)
        let after = timeline.read(at)
        let delta = timeline.replay.motion(from: prior.frame.time, to: after.frame)
        let step = timeline.step(at: focus)
        let future = cursor.tick < at.tick
        let arrival = dualClock && target.event.event != .end
        return VStack(alignment: .leading, spacing: 11) {
            HStack {
                Text("\(future ? "Next event" : "Event") \(focus + 1) of \(timeline.count)").font(.headline)
                Text(reason(target)).font(StudioTheme.small).foregroundStyle(StudioTheme.muted)
                Spacer()
                Text(seconds(at.tick)).font(StudioTheme.mono)
            }.accessibilityElement(children: .combine)
            HStack(spacing: 10) {
                Button {
                    selection = timeline.cursor(event: focus - 1)
                    if selection?.focus == 0 { comparing = false }
                } label: {
                    Image(systemName: "chevron.left")
                }
                .disabled(first).accessibilityLabel("Previous event")
                .accessibilityHint("Select the boundary before this event.")
                .keyboardShortcut(.leftArrow, modifiers: [])
                choice("1 µs before", at: before, enabled: !first)
                choice(arrival ? "At arrival" : "At event", at: at, enabled: true)
                Button { selection = timeline.cursor(event: focus + 1) } label: {
                    Image(systemName: "chevron.right")
                }
                .disabled(focus + 1 >= timeline.count).accessibilityLabel("Next event")
                .accessibilityHint("Select the boundary following this event.")
                .keyboardShortcut(.rightArrow, modifiers: [])
            }
            if first {
                Text("The first event opens the take. Step forward to compare positions.")
                    .foregroundStyle(StudioTheme.muted)
            } else {
                HStack(alignment: .top, spacing: 10) {
                    measurement(dualClock ? "Source interval" : "Update interval", step.map { milliseconds($0.source) })
                    if dualClock { measurement("Arrival interval", step.map { milliseconds($0.event) }) }
                    measurement("Center change", delta.map { String(format: "%.2f mm", $0.centerMM) })
                    measurement("Turn change", delta.map { String(format: "%.2f°", $0.degrees) })
                }
                Text(stepNote(hasStep: step != nil, hasDelta: delta != nil))
                    .font(StudioTheme.small).foregroundStyle(StudioTheme.muted)
            }
        }
        .padding(16).studioPanel()
    }

    private func choice(_ text: String, at event: PoseTimeline.Cursor, enabled: Bool) -> some View {
        let selected = enabled && cursor == event
        return Button { selection = event } label: { Text(text).frame(maxWidth: .infinity) }
            .buttonStyle(StudioButton(selected: selected)).disabled(!enabled)
            .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func measurement(_ title: String, _ number: String?) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(StudioTheme.small).foregroundStyle(StudioTheme.muted)
            Text(number ?? "—").font(StudioTheme.mono)
        }.frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityElement(children: .combine)
    }

    private func stepNote(hasStep: Bool, hasDelta: Bool) -> String {
        if !hasDelta {
            return hasStep ? "Intervals span accepted positions. Changes require two visible poses."
                           : "Center and turn require a visible pose on both sides of the event."
        }
        if !hasStep { return "This event accepts no new position. Changes compare the two display estimates." }
        return "Intervals span accepted positions. Changes compare the display estimates 1 µs apart."
    }

    private var shortcuts: some View {
        HStack(spacing: 10) {
            Button {
                selection = nil
                if timeline.opening.focus == 0 { comparing = false }
            } label: {
                Label("Opening time", systemImage: "arrow.counterclockwise")
            }.disabled(cursor == timeline.opening)
            Spacer(minLength: 0)
            if let index = timeline.firstRejection {
                Button("First rejection") { selection = timeline.cursor(event: index) }
            }
            if let index = timeline.largestInterval {
                Button("Longest pose gap") {
                    selection = timeline.cursor(event: index)
                }.accessibilityHint("Jump to the event ending the longest interval between accepted positions.")
            }
        }
        .buttonStyle(StudioButton(compact: true))
    }

    private var clockNote: String {
        let note = switch timeline.replay.take.timing {
        case .simulated: "Simulated delivery. Age starts at the accepted source time."
        case .provider: "Update to arrival includes handler scheduling. Display latency is unknown."
        case .aligned: "Offsets use aligned clocks. They are relative to the first clock estimate."
        case nil: "Only update times were recorded. Arrival delay is unknown."
        }
        return note + " The playhead stays in place."
    }

    private func reason(_ report: PoseTimeline.Report) -> String {
        switch report.event.event {
        case .end: return "Stop marker"
        case .unavailable: return "Tracking unavailable"
        case .removed: return "Track removed"
        case .pose:
            return switch report.decision {
            case .outlier: "Jump rejected"
            case .yawRejected: "Position accepted, heading held"
            case .turnConfirmed: "Turn confirmed"
            case .acquired: "Acquired"
            case .corrected: "Position updated"
            case .reacquired: "Reacquired"
            case .ignored, .missed, .removed: "No position update"
            }
        }
    }

    private func seconds(_ tick: Int) -> String { String(format: "%.6f s", Double(tick) / 1_000_000) }
    private func milliseconds(_ tick: Int) -> String { String(format: "%.3f ms", Double(tick) / 1000) }
}
