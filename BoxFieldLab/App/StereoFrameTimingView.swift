import SwiftUI

/// Compare two consecutive pictures of one view. The untagged base layer
/// cannot supply stereo correspondence, eye identity or depth.
struct StereoFrameTimingView: View {
    let interval: AuthoredInterval
    let close: () -> Void
    var motion: (example: FrameInputExample, phase: Binding<FrameInputExample.Phase>)? = nil
    private var phase: Binding<FrameInputExample.Phase>? { motion?.phase }
    #if os(visionOS) && targetEnvironment(simulator)
    @State private var showingRequests = CommandLine.arguments.contains("--demo-requests")
    #else
    @State private var showingRequests = false
    #endif
    @State private var cursor: Int64?
    @State private var images: (active: CGImage, following: CGImage?)?
    @State private var failure: Error?
    @State private var attempt = 0
    @State private var showChanges = false
    @State private var showInputs = false
    @State private var change: StereoPixelError?
    @State private var changeFailed = false

    private var position: Int64 { cursor ?? interval.paused }
    private var elapsed: Int64 { position - interval.first }
    private var remaining: Int64 { interval.boundary - position }

    var body: some View {
        Group {
            if showingRequests, let motion {
                PictureRequestsView(example: motion.example) { showingRequests = false }
            } else { inspection }
        }
        .font(StudioTheme.body)
        .buttonStyle(StudioButton())
        .padding(.horizontal, 24).padding(.vertical, 20)
        #if os(visionOS)
        .frame(width: 688, height: 650, alignment: .top)
        #else
        .frame(width: 688, height: 605, alignment: .top)
        #endif
        .foregroundStyle(.white).tint(StudioTheme.cyan)
        .background(StudioTheme.dark).preferredColorScheme(.dark)
        #if os(visionOS) && targetEnvironment(simulator)
        .onAppear {
            if CommandLine.arguments.contains("--frame-inputs") { showInputs = true }
        }
        #endif
    }

    private var inspection: some View {
        VStack(alignment: .leading, spacing: 15) {
            HStack(spacing: 14) {
                if let phase {
                    Text("Motion inputs").font(.title2.bold())
                    ForEach(FrameInputExample.Phase.allCases, id: \.self) { item in
                        Button(item.rawValue) { phase.wrappedValue = item }
                            .buttonStyle(StudioButton(selected: phase.wrappedValue == item, compact: true))
                            .accessibilityAddTraits(phase.wrappedValue == item ? .isSelected : [])
                            .accessibilityHint(item == .cruise ? "Inspect steady motion." : "Inspect the end of the slide.")
                    }
                } else {
                    Text("Frame timing").font(.title2.bold())
                    Text(interval.format == .spatial ? "MV-HEVC  ·  2D base view" : "H.264  ·  2D")
                        .font(StudioTheme.small).foregroundStyle(StudioTheme.muted)
                }
                Spacer()
                if phase != nil {
                    Button("Requests") { showingRequests = true }
                        .buttonStyle(StudioButton(compact: true))
                        .accessibilityHint("Compare default and zero tolerance thumbnail requests for both pictures.")
                        .help("Ask AVFoundation for the two picture starts and check the returned times.")
                }
                if images != nil, phase == nil {
                    Button("Inputs") { showInputs.toggle() }
                        .buttonStyle(StudioButton(selected: showInputs, compact: true))
                        .accessibilityAddTraits(showInputs ? .isSelected : [])
                        .accessibilityHint("Split center motion into continued prediction and the effect of later reports.")
                        .help("Compare prediction from frame start with the current reconstruction.")
                }
                if images?.following != nil {
                    Button {
                        showChanges.toggle()
                    } label: {
                        Label("Changes", systemImage: "square.on.square")
                    }
                    .buttonStyle(StudioButton(selected: showChanges, compact: true))
                    .accessibilityAddTraits(showChanges ? .isSelected : [])
                    .accessibilityHint("Compare pixel values between the active and next frames.")
                    .help(showChanges ? "Show the next picture." : "Show amplified absolute RGB differences between the pictures.")
                }
                Button("Done", action: close).keyboardShortcut(.cancelAction)
            }
            if let images {
                HStack(alignment: .top, spacing: 16) {
                    picture(images.active, current: true)
                    if let next = images.following {
                        if showChanges { changePanel(images.active, next) }
                        else { picture(next, current: false) }
                    } else { terminal }
                }
                controls
                if phase != nil || showInputs, let change = interval.centerChange(at: position) {
                    inputPanel(change)
                } else {
                    let movement = interval.motion(at: position)
                    metrics(movement)
                    explanation
                    VStack(alignment: .leading, spacing: 6) {
                        Text("\(interval.filterName)    The slider samples poses without seeking. The pictures stay fixed.")
                        if movement == nil {
                            Text("Motion needs a visible pose both at frame start and at the selected time.")
                        } else {
                            Text("Motion is estimated from frame start. Times use the take’s microsecond clock.")
                        }
                        if showChanges {
                            Text("RGB changes between frames \(interval.number) and \(interval.number + 1) include compression and any overlays.")
                        }
                    }
                    .fixedSize(horizontal: false, vertical: true)
                    .foregroundStyle(StudioTheme.muted).font(StudioTheme.small)
                }
            } else if let failure {
                StereoReadIssue(error: failure, retryLabel: "Retry original frame timing") {
                    self.failure = nil
                    attempt += 1
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ProgressView("Reading original pictures…").frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .task(id: attempt) { [attempt] in
            guard images == nil, failure == nil else { return }
            do {
                guard #available(macOS 26, visionOS 26, *) else { throw MovieProblem.unsupported }
                let result = try await interval.selection.timingImages(format: interval.format)
                guard !Task.isCancelled, self.attempt == attempt else { return }
                images = result
            } catch {
                guard !Task.isCancelled, self.attempt == attempt else { return }
                failure = error
            }
        }
    }

    private func picture(_ image: CGImage, current: Bool) -> some View {
        let number = interval.number + (current ? 0 : 1)
        let time = current ? interval.first : interval.boundary
        let label = current ? "Active" : "Next"
        return VStack(spacing: 8) {
            HStack {
                Text("\(label)  ·  \(number)").foregroundStyle(current ? StudioTheme.cyan : StudioTheme.amber)
                Spacer()
                Text(seconds(time)).font(StudioTheme.mono)
            }
            Image(image, scale: 1, label: Text("\(label) frame \(number)"))
                .resizable().scaledToFit()
                .frame(width: 312, height: 175.5)
                .clipShape(RoundedRectangle(cornerRadius: 12))
        }
        .frame(width: 312)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(label) frame \(number) of \(interval.selection.timing.count)")
        .accessibilityValue("Pose sampled at \(spokenSeconds(time))")
    }

    /// Use the same bounded RGB comparison as the photo inspector, lazily.
    /// The sources here differ in time, so PSNR is not a fidelity score.
    private func changePanel(_ a: CGImage, _ b: CGImage) -> some View {
        VStack(spacing: 8) {
            HStack {
                Text("RGB change ×\(StereoPixelError.gain)").foregroundStyle(StudioTheme.amber)
                Spacer()
                if let change {
                    Text("Peak \(change.peak) / 255").font(StudioTheme.mono)
                        .accessibilityLabel("Peak unamplified channel difference \(change.peak) out of 255")
                }
            }
            ZStack {
                StudioTheme.panel
                if let change {
                    Image(change.map, scale: 1, label: Text("Amplified RGB changes between frames \(interval.number) and \(interval.number + 1)"))
                        .resizable().scaledToFit()
                } else if changeFailed {
                    Text("Comparison unavailable").font(StudioTheme.small)
                } else { ProgressView("Comparing pictures…") }
            }.frame(width: 312, height: 175.5).clipShape(RoundedRectangle(cornerRadius: 12))
        }
        .frame(width: 312)
        .task {
            guard change == nil else { return }
            changeFailed = false
            do {
                let result = try await StereoPixelError.measure(a, b)
                if !Task.isCancelled { change = result }
            } catch {
                if !Task.isCancelled { changeFailed = true }
            }
        }
    }

    private var terminal: some View {
        VStack(spacing: 8) {
            HStack {
                Text("End of take").foregroundStyle(StudioTheme.muted)
                Spacer()
                Text(seconds(interval.boundary)).font(StudioTheme.mono)
            }
            VStack(spacing: 10) {
                Image(systemName: "forward.end.fill").font(.title2)
                Text("No later picture").bold()
                Text("The final pose can occur after the last picture was recorded.")
                    .multilineTextAlignment(.center).font(StudioTheme.small)
                    .foregroundStyle(StudioTheme.muted).frame(maxWidth: 235)
            }.frame(width: 312, height: 175.5).studioPanel()
        }.frame(width: 312)
    }

    private var controls: some View {
        VStack(spacing: 6) {
            HStack {
                Text(position != interval.paused ? "Preview pose" : (phase == nil ? "Paused pose" : "Report time"))
                Spacer()
                Text(seconds(position)).font(StudioTheme.mono)
            }
            HStack(spacing: 14) {
                Button("Frame start") { cursor = interval.first }
                    .disabled(position == interval.first)
                Slider(value: Binding(
                    get: { Double(elapsed) / Double(max(1, interval.last - interval.first)) },
                    set: { cursor = interval.cursor(at: $0) }
                ))
                .accessibilityLabel("Preview a pose within this frame")
                .accessibilityValue("\(spokenSeconds(position)), \(spokenValue(milliseconds(elapsed))) after frame start")
                .disabled(interval.last == interval.first)
                Button("Reset") { cursor = nil }
                    .accessibilityLabel(phase == nil ? "Return to paused pose at \(spokenSeconds(interval.paused))" :
                                         "Return to report at \(spokenSeconds(interval.paused))")
                    .disabled(position == interval.paused)
            }
            .buttonStyle(StudioButton(compact: true))
        }.padding(14).studioPanel()
    }

    private func inputPanel(_ change: PreparedReplay.CenterChange) -> some View {
        let note: String
        if change.removed {
            note = "The track was removed during this picture. Only visible endpoints can be compared."
        } else if change.prediction == nil {
            note = "A split needs visible endpoints and a visible forecast with no new reports."
        } else {
            note = "Prediction uses the inputs at frame start. Event effect includes all later reports through the cursor, even rejected ones. The vectors can oppose each other."
        }
        let edited = interval.replay.parameters != interval.replay.take.parameters
        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 0) {
                readout("Events since start", String(change.events))
                if phase != nil {
                    readout("Prediction Δx", signed(change.prediction), StudioTheme.cyan)
                    readout("Event effect Δx", signed(change.updates), StudioTheme.amber)
                    readout("Net center Δx", signed(change.total))
                } else {
                    readout("Prediction", change.predictionMM.map { String(format: "%.2f mm", $0) }, StudioTheme.cyan)
                    readout("Event effect", change.updatesMM.map { String(format: "%.2f mm", $0) }, StudioTheme.amber)
                    readout("Net center shift", change.totalMM.map { String(format: "%.2f mm", $0) })
                }
            }
            HStack {
                if phase != nil {
                    Text("Simulated 60 Hz  ·  H.264 at 30 fps")
                } else {
                    Text(edited ? "\(interval.filterName) (retuned)" : interval.filterName)
                }
                Spacer()
                Text("Pose age  \(age(change.start))  →  \(age(change.end))").monospacedDigit()
                    .accessibilityLabel("Age at frame start \(age(change.start)), age at cursor \(age(change.end))")
            }.font(StudioTheme.small)
            if let frame = interval.lastReportFrame {
                let report = Int64(frame.timeUs)
                HStack(spacing: 10) {
                    if phase != nil, let source = frame.sensorTimeUs {
                        Text("Source  \(seconds(Int64(source)))  →  Arrival  \(seconds(report))")
                            .font(StudioTheme.small).monospacedDigit()
                            .accessibilityLabel("Sampled at \(spokenSeconds(Int64(source))). Arrived at \(spokenSeconds(report)).")
                    } else {
                        Text("Last event in interval").font(StudioTheme.small)
                        Text(seconds(report)).font(StudioTheme.mono)
                    }
                    Spacer(minLength: 0)
                    Button("1 µs before") { cursor = report - 1 }
                        .buttonStyle(StudioButton(selected: position == report - 1, compact: true))
                        .accessibilityAddTraits(position == report - 1 ? .isSelected : [])
                        .accessibilityLabel("One microsecond before the event")
                    Button("At event") { cursor = report }
                        .buttonStyle(StudioButton(selected: position == report, compact: true))
                        .accessibilityAddTraits(position == report ? .isSelected : [])
                        .accessibilityLabel(phase == nil ? "At event" : "At report arrival")
                }
            } else {
                Text("No events after frame start in this picture.")
                    .fixedSize(horizontal: false, vertical: true)
            }
            if phase != nil, let p = change.prediction, let u = change.updates, let n = change.total {
                SlideDisplacement(prediction: p.x * 1_000, effect: u.x * 1_000,
                                  net: n.x * 1_000, showChanges: showChanges)
            } else {
                Text((edited ? "Pictures use the saved filter. " : "") + note +
                     (showChanges ? " RGB changes include compression and overlays." : ""))
                    .font(StudioTheme.small).foregroundStyle(StudioTheme.muted)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func signed(_ vector: SIMD3<Float>?) -> String? {
        guard let vector else { return nil }
        let mm = vector.x * 1_000
        return abs(mm) < 0.0005 ? "0.000 mm" : String(format: "%+.3f mm", mm)
    }

    private func age(_ frame: ReplayFrame) -> String {
        let loss = interval.replay.parameters.temporaryLossDuration
        guard frame.state.opacity(lossDuration: loss) > 0, let age = frame.age else { return "hidden" }
        return milliseconds(Int64((age * 1_000_000).rounded()))
    }

    private func metrics(_ movement: (centerMM: Float, degrees: Float)?) -> some View {
        return HStack(spacing: 0) {
            readout("Since start", milliseconds(elapsed), StudioTheme.cyan)
            readout(interval.hasNext ? "Until next" : "Until end", milliseconds(remaining), StudioTheme.amber)
            readout("Center shift", movement.map { String(format: "%.1f mm", $0.centerMM) })
            readout("Rotation", movement.map { String(format: "%.1f°", $0.degrees) })
        }
    }

    private func readout(_ name: String, _ value: String?, _ color: Color = .white) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(name).font(StudioTheme.small).foregroundStyle(StudioTheme.muted)
            Text(value ?? "—").font(.system(size: 18, weight: .semibold, design: .rounded))
                .monospacedDigit().foregroundStyle(color)
        }.frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(name.replacingOccurrences(of: "Δx", with: "change along X"))
            .accessibilityValue(spokenValue(value))
    }

    private func spokenValue(_ value: String?) -> String {
        guard let value else { return "Pose unavailable" }
        let signed = value.hasPrefix("-") ? "minus " + value.dropFirst() :
            value.hasPrefix("+") ? "plus " + value.dropFirst() : value
        return signed.replacingOccurrences(of: " ms", with: " milliseconds")
            .replacingOccurrences(of: " mm", with: " millimeters")
            .replacingOccurrences(of: "°", with: " degrees")
    }

    private var explanation: some View {
        Group {
            if !interval.hasNext {
                Text("Frame \(interval.number) remains selected through the end of the take.")
            } else if elapsed > remaining {
                Text("Frame \(interval.number + 1) is closer, but it hasn’t started. Frame \(interval.number) is still active.")
            } else {
                Text("Frame \(interval.number) stays active until the next picture starts.")
            }
        }.fixedSize(horizontal: false, vertical: true)
    }

    private func spokenSeconds(_ us: Int64) -> String { String(format: "%.6f seconds", Double(us) / 1_000_000) }
    private func seconds(_ us: Int64) -> String { String(format: "%.6f s", Double(us) / 1_000_000) }
    private func milliseconds(_ us: Int64) -> String { String(format: "%.3f ms", Double(us) / 1_000) }
}

/// Only the two verified cues translate exclusively along world X.
/// Use the same scale for both with the white dot at the net displacement.
/// A sliver shorter than an arrowhead is a line, never an inflated arrow.
private struct SlideDisplacement: View {
    let prediction: Float
    let effect: Float
    let net: Float
    let showChanges: Bool

    var explanation: String {
        if abs(effect) < 0.0005 { return "No new report yet. The dot follows the prediction." }
        if effect < 0 {
            return abs(net) < 0.1 ? "The report almost cancels the prediction." : "The report pushes back against the prediction."
        }
        return "The report adds to the predicted movement."
    }

    var body: some View {
        HStack(spacing: 16) {
            Canvas { context, size in
                // One millimeter of left margin and room for 10 mm of travel.
                func x(_ distance: Float) -> CGFloat { (CGFloat(distance) + 1) * size.width / 11.5 }
                func stroke(_ a: CGPoint, _ b: CGPoint, _ color: Color, _ width: CGFloat) {
                    var p = Path()
                    p.move(to: a)
                    p.addLine(to: b)
                    context.stroke(p, with: .color(color), style: StrokeStyle(lineWidth: width, lineCap: .round))
                }
                func arrow(_ a: CGFloat, _ b: CGFloat, y: CGFloat, color: Color) {
                    guard abs(b - a) >= 0.1 else { return }
                    let tip = CGPoint(x: b, y: y)
                    stroke(CGPoint(x: a, y: y), tip, color, 3)
                    if abs(b - a) > 7 {
                        for dy: CGFloat in [-4, 4] {
                            stroke(CGPoint(x: b - (b < a ? -5 : 5), y: y + dy), tip, color, 2.5)
                        }
                    }
                }
                let a = x(0), b = x(prediction), c = x(net)
                for mm in 0...10 {
                    let x = x(Float(mm))
                    stroke(.init(x: x, y: 1), .init(x: x, y: 35),
                           .white.opacity(mm == 0 ? 0.65 : 0.13), 1)
                }
                stroke(.init(x: b, y: 9), .init(x: b, y: 27), .white.opacity(0.5), 1)
                arrow(a, b, y: 9, color: StudioTheme.cyan)
                arrow(b, c, y: 27, color: StudioTheme.amber)
                context.fill(Path(ellipseIn: CGRect(x: c - 3.5, y: 23.5, width: 7, height: 7)), with: .color(.white))
            }
            .frame(width: 292, height: 36).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(explanation).fixedSize(horizontal: false, vertical: true)
                Text(showChanges ? "RGB differences include text and compression." : "1 mm per division  ·  White dot at net Δx")
                    .foregroundStyle(StudioTheme.muted).fixedSize(horizontal: false, vertical: true)
            }.font(StudioTheme.small)
        }
    }
}
