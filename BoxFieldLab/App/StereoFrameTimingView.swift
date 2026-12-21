import SwiftUI

/// A comparison belongs to the paused take and filter, even if another
/// window later takes over playback. Moving the local cursor never seeks.
struct AuthoredInterval: Identifiable, Sendable {
    let id = UUID()
    let selection: StereoMovieFrame
    let format: TakeMovie.Format
    let replay: PreparedReplay
    let first: Int64
    let boundary: Int64
    let paused: Int64
    var filterName: String {
        let params = replay.parameters
        let preset = StabilizerPreset.matching(params)?.label ?? "Custom"
        let orientation = params.keepsTilt(for: replay.take.kind)
            ? (params.turnModel?.rawValue.capitalized ?? "Standard") : "Upright"
        return preset + " · " + orientation
    }

    var number: Int { selection.timing.index + 1 }
    var hasNext: Bool { number < selection.timing.count }
    var last: Int64 { hasNext ? boundary - 1 : boundary }

    init(file: ScopedFile, format: TakeMovie.Format, replay: PreparedReplay, time: Double) {
        self.format = format
        self.replay = replay
        let frame = StereoMovieFrame(file: file, take: replay.take, time: time)
        selection = frame
        let t = frame.timing
        first = ReplayTime.elapsedMicroseconds(t.poseSampleTime)
        let next = t.index + 1
        boundary = ReplayTime.elapsedMicroseconds(next < t.count ? MovieFrameTime.poseTime(for: next) : replay.duration)
        paused = ReplayTime.elapsedMicroseconds(t.time)
    }

    func cursor(at fraction: Double) -> Int64 {
        guard fraction.isFinite else { return paused }
        return first + Int64((min(1, max(0, fraction)) * Double(last - first)).rounded())
    }

    /// Only reports strictly after frame start can change its prediction.
    /// An event at the next picture belongs to the next inspector.
    var lastReport: Int64? {
        let frames = replay.take.frames
        var i = replay.index(at: Double(last) / 1_000_000)
        if frames[i].event == .end { i -= 1 }
        guard i >= 0, frames[i].timeUs > first else { return nil }
        return Int64(frames[i].timeUs)
    }

    func centerChange(at position: Int64) -> PreparedReplay.CenterChange? {
        guard (first...last).contains(position) else { return nil }
        return replay.centerChange(from: selection.timing.poseSampleTime,
                                   to: Double(position) / 1_000_000)
    }

    func motion(at position: Int64) -> (centerMM: Float, degrees: Float)? {
        guard (first...last).contains(position) else { return nil }
        return replay.motion(from: selection.timing.poseSampleTime,
                             to: replay.sample(at: Double(position) / 1_000_000))
    }
}

/// Compare two consecutive pictures of one view. The untagged base layer
/// cannot supply stereo correspondence, eye identity or depth.
struct StereoFrameTimingView: View {
    let interval: AuthoredInterval
    let close: () -> Void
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
        VStack(alignment: .leading, spacing: 15) {
            HStack(spacing: 14) {
                Text("Frame timing").font(.title2.bold())
                Text(interval.format == .spatial ? "MV-HEVC  ·  2D base view" : "H.264  ·  2D")
                    .font(StudioTheme.small).foregroundStyle(StudioTheme.muted)
                Spacer()
                if images != nil {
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
                if showInputs, let change = interval.centerChange(at: position) {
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
                Text(position == interval.paused ? "Paused pose" : "Preview pose")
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
                    .accessibilityLabel("Return to paused pose at \(spokenSeconds(interval.paused))")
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
                readout("Prediction", change.predictionMM.map { String(format: "%.2f mm", $0) }, StudioTheme.cyan)
                readout("Event effect", change.updatesMM.map { String(format: "%.2f mm", $0) }, StudioTheme.amber)
                readout("Net center shift", change.totalMM.map { String(format: "%.2f mm", $0) })
            }
            HStack {
                Text(edited ? "\(interval.filterName) (retuned)" : interval.filterName)
                Spacer()
                Text("Pose age  \(age(change.start))  →  \(age(change.end))").monospacedDigit()
                    .accessibilityLabel("Age at frame start \(age(change.start)), age at cursor \(age(change.end))")
            }.font(StudioTheme.small)
            if let report = interval.lastReport {
                HStack(spacing: 10) {
                    Text("Last event in interval").font(StudioTheme.small)
                    Text(seconds(report)).font(StudioTheme.mono)
                    Spacer(minLength: 0)
                    Button("1 µs before") { cursor = report - 1 }
                        .buttonStyle(StudioButton(selected: position == report - 1, compact: true))
                        .accessibilityAddTraits(position == report - 1 ? .isSelected : [])
                    Button("At event") { cursor = report }
                        .buttonStyle(StudioButton(selected: position == report, compact: true))
                        .accessibilityAddTraits(position == report ? .isSelected : [])
                }
            } else {
                Text("No events after frame start in this picture.")
                    .fixedSize(horizontal: false, vertical: true)
            }
            Text((edited ? "Pictures use the saved filter. " : "") + note +
                 (showChanges ? " RGB changes include compression and overlays." : ""))
                .font(StudioTheme.small).foregroundStyle(StudioTheme.muted)
                .fixedSize(horizontal: false, vertical: true)
        }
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
            .accessibilityLabel(name)
            .accessibilityValue(spokenValue(value))
    }

    private func spokenValue(_ value: String?) -> String {
        guard let value else { return "Pose unavailable" }
        return value.replacingOccurrences(of: " ms", with: " milliseconds")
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
