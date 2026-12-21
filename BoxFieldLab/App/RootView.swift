import SwiftUI
import VideoToolbox

enum StudioTheme {
    static let cyan = Color(red: 0.39, green: 0.9, blue: 0.82)
    static let amber = Color(red: 1, green: 0.80, blue: 0.52)
    static let coral = Color(red: 1, green: 0.54, blue: 0.49)
    static let muted = Color(red: 0.65, green: 0.73, blue: 0.80)
    static let dark = Color(red: 0.034, green: 0.059, blue: 0.10)
    static let panel = Color(red: 0.07, green: 0.109, blue: 0.16)
    static let stroke = Color.white.opacity(0.105)
    #if os(visionOS)
    static let body = Font.system(size: 17, weight: .medium)
    static let small = Font.system(size: 14, weight: .medium)
    static let tag = Font.system(size: 12, weight: .bold)
    static let mono = Font.system(size: 14, weight: .medium, design: .monospaced)
    #else
    static let body = Font.system(size: 15, weight: .medium)
    static let small = Font.system(size: 13, weight: .medium)
    static let tag = Font.system(size: 11, weight: .bold)
    static let mono = Font.system(size: 13, weight: .medium, design: .monospaced)
    #endif
}

struct StudioButton: ButtonStyle {
    var selected = false
    var prominent = false
    var compact = false
    @Environment(\.isEnabled) private var enabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(compact ? StudioTheme.small : StudioTheme.body)
            .lineLimit(1)
            .foregroundStyle(prominent ? StudioTheme.dark : selected ? StudioTheme.cyan : Color.white)
            .padding(.horizontal, compact ? 10 : 14)
            #if os(visionOS)
            .frame(minWidth: 44, minHeight: compact ? 44 : 46)
            #else
            .frame(minHeight: compact ? 31 : 36)
            #endif
            .contentShape(.capsule)
            .background(prominent ? StudioTheme.cyan : selected ? StudioTheme.cyan.opacity(0.16) :
                         Color.white.opacity(0.075), in: .capsule)
            .opacity(enabled ? (configuration.isPressed ? 0.65 : 1) : 0.38)
            #if os(visionOS)
            .hoverEffect()
            #endif
    }
}

extension View {
    func studioPanel() -> some View {
        self.background(StudioTheme.panel, in: RoundedRectangle(cornerRadius: 21))
            .overlay(RoundedRectangle(cornerRadius: 21).strokeBorder(StudioTheme.stroke))
    }
}

struct SectionTitle: View {
    let value: String
    init(_ value: String) { self.value = value }
    var body: some View {
        Text(value.uppercased()).font(StudioTheme.tag).tracking(1.25).foregroundStyle(StudioTheme.muted)
    }
}

/// Windows share the estimator. A draft belongs to the take, input and settings
/// that the person was editing when they opened Tune, even during presentation.
struct TuningSelection: Equatable {
    private let takeID: UUID
    private let mode: TrackingInputMode
    let parameters: StabilizerParameters
    #if os(visionOS)
    private let reference: TrackedObjectKind?
    #endif

    @MainActor init(_ studio: AppModel) {
        takeID = studio.takeID
        mode = studio.mode
        parameters = studio.parameters
        #if os(visionOS)
        reference = studio.reference
        #endif
    }

    @MainActor func isCurrent(in studio: AppModel) -> Bool {
        !studio.live.recordingActive && !studio.retuning && self == Self(studio)
    }

    @MainActor func apply(_ draft: StabilizerParameters, to studio: AppModel) {
        guard isCurrent(in: studio) else { return }
        studio.requestRetune(draft)
    }
}

enum StudioSheet: Identifiable {
    case tuning(TuningSelection), evaluation, diagnostics, export(ExportSelection), movieFrame(StereoMovieFrame), help
    case frameTiming(AuthoredInterval)
    case motionInputs(FrameInputExample)
    case poseTiming(PoseTimeline)
    case importedPhoto(ImportedPhoto)
    case externalVideo(ExternalStereoMovie, startAtPeak: Bool = false)
    case time(takeID: UUID, seconds: Double)

    var id: String { title }
    var title: String {
        switch self {
        case .time: "Go to time"
        case .tuning: "Tune the estimator"
        case .evaluation: "Evaluation"
        case .diagnostics: "Pose & events"
        case .export: "Export replay"
        case .importedPhoto: "Saved stereo photo"
        case .externalVideo: "Spatial video"
        case .movieFrame: "Original stereo frame"
        case .frameTiming: "Frame timing"
        case .motionInputs: "Motion inputs"
        case .poseTiming: "Pose timing"
        case .help: "A guide to FieldAnchor"
        }
    }

    @MainActor static func editingTime(_ studio: AppModel) -> Self? {
        guard studio.isReplay else { return nil }
        studio.pause()
        return .time(takeID: studio.takeID, seconds: studio.frame.time)
    }

    @MainActor static func inspectingMovie(_ studio: AppModel) -> Self? {
        guard studio.isReplay, let movie = studio.movie, movie.format == .spatial else { return nil }
        studio.pause()
        return .movieFrame(StereoMovieFrame(file: movie.file, take: studio.replay.take, time: studio.frame.time))
    }

    @MainActor static func inspectingTiming(_ studio: AppModel) -> Self? {
        guard studio.isReplay, !studio.retuning, let movie = studio.movie else { return nil }
        studio.pause()
        guard studio.movie === movie else { return nil }
        return .frameTiming(AuthoredInterval(file: movie.file, format: movie.format,
                                             replay: studio.replay, time: studio.frame.time))
    }

    /// Capture the value at the button press, before the sheet is presented.
    /// Another window may then load a take, change tuning, or switch to ARKit.
    @MainActor static func exporting(_ studio: AppModel, inspectPhoto: Bool = false) -> Self? {
        guard studio.isReplay, !studio.retuning else { return nil }
        studio.pause()
        // Freeze one instant that can be typed back into Go to time. Rounding up
        // could include an undelivered pose or a different fixed probe cell.
        let frame = studio.replay.sample(at: ReplayTime.elapsedSeconds(studio.frame.time))
        return .export(ExportSelection(title: studio.title, source: studio.source,
                                       replay: studio.replay, frame: frame, inspectPhoto: inspectPhoto,
                                       probes: studio.options.probes))
    }
}

struct RootView: View {
    @Bindable var studio: AppModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase
    @State private var hasStarted = false
    @State private var windowID = UUID()
    @FocusState private var noticeFocused: Bool
    @AccessibilityFocusState private var messageFocused: Bool
    #if os(visionOS)
    // A second window may inspect the same scene but must not duplicate
    // another window's Files panel or consume its cancellation callback.
    @State private var windowFiles = StudioFiles()
    private var files: StudioFiles { windowFiles }
    #else
    private var files: StudioFiles { studio.files }
    #endif

    var body: some View {
        @Bindable var files = self.files
        let notice = files.notice(in: studio)
        let importAttempt = files.importAttempt
        let saveAttempt = files.saveAttempt
        let savePanel = Binding(
            get: { files.exporting && files.saveAttempt == saveAttempt },
            set: { if let saveAttempt, files.saveAttempt == saveAttempt { files.exporting = $0 } }
        )
        ZStack(alignment: .top) {
            #if os(visionOS)
            if (studio.space == .open || studio.space == .closing) && studio.compact {
                SpaceControls(studio: studio, files: files)
                    .disabled(studio.space == .closing)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            } else {
                workstation.clipShape(RoundedRectangle(cornerRadius: 32))
            }
            #else
            workstation
            #endif
        }
        .frame(minWidth: 970, minHeight: 680)
        .foregroundStyle(.white)
        .tint(StudioTheme.cyan)
        .preferredColorScheme(.dark)
        .disabled(files.busy || notice != nil)
        .accessibilityHidden(files.busy || notice != nil)
        .overlay { fileOverlay(notice: notice) }
        .onAppear {
            studio.connectWindow(windowID, autoplay: !hasStarted && !reduceMotion, visible: scenePhase != .background)
            hasStarted = true
        }
        .onDisappear {
            files.closeWindow()
            // visionOS can ignore a dismissal of the app's last scene.
            // The immersive view keeps a local control for reopening this window.
            _ = studio.disconnectWindow(windowID)
        }
        .onChange(of: reduceMotion) { _, enabled in
            if enabled && studio.isReplay { studio.pause() }
        }
        .onChange(of: scenePhase) { _, state in
            studio.window(windowID, visible: state != .background)
        }
        .sheet(item: $files.sheet, onDismiss: { files.sheetDismissed() }) { section in
            StudioSheetView(studio: studio, section: section, owner: files)
                .onAppear { files.presentingSheet = true }
        }
        .fileImporter(isPresented: files.importPanel(for: importAttempt),
                      allowedContentTypes: [.json, .quickTimeMovie, .heic], allowsMultipleSelection: false,
                      onCompletion: { files.finishImport($0, attempt: importAttempt, in: studio) },
                      onCancellation: { files.finishImport(.failure(CancellationError()), attempt: importAttempt, in: studio) })
        .fileExporter(isPresented: savePanel, document: files.document, contentTypes: [files.type],
                      defaultFilename: files.name, onCompletion: { files.finish($0, attempt: saveAttempt) },
                      onCancellation: { files.finish(.failure(CancellationError()), attempt: saveAttempt) })
        .onOpenURL { url in if url.isFileURL { files.open(url, in: studio) } }
    }

    @ViewBuilder private func fileOverlay(notice: StudioFiles.Notice?) -> some View {
        if files.activity != nil || files.saveFailure != nil || notice != nil {
            ZStack {
                Color.black.opacity(0.58).ignoresSafeArea()
                VStack(spacing: 16) {
                    if let notice {
                        // An additional error can arrive while this one is on
                        // screen. Keep the message and its action in sync.
                        let acknowledge = { files.dismiss(notice, in: studio) }
                        Text("FieldAnchor").font(.headline).accessibilityAddTraits(.isHeader)
                        Text(notice.message)
                            .accessibilityFocused($messageFocused)
                            .accessibilityAction(.escape, acknowledge)
                        Button("OK", action: acknowledge)
                            .buttonStyle(StudioButton(prominent: true))
                            .keyboardShortcut(.defaultAction)
                            .focused($noticeFocused)
                            .onKeyPress(.escape, phases: .down) { _ in acknowledge(); return .handled }
                            .accessibilityAction(.escape, acknowledge)
                            .onAppear { noticeFocused = true; messageFocused = true }
                    } else if let failure = files.saveFailure {
                        Text("Couldn’t save \(files.name)").font(.headline)
                        Text(failure)
                        Text("The export is still in memory. Choose another location or discard it.")
                        HStack {
                            Button("Discard Export", role: .destructive) { files.discardExport() }
                            Button("Save Again…") { files.retryExport() }
                                .buttonStyle(StudioButton(prominent: true)).keyboardShortcut(.defaultAction)
                        }
                    } else if let activity = files.activity {
                        Text(activity).font(.headline)
                        if let value = files.progress { ProgressView(value: value).frame(width: 280) }
                        else { ProgressView() }
                        Button("Cancel") { files.cancel() }.keyboardShortcut(.cancelAction)
                    }
                }
                .buttonStyle(StudioButton()).multilineTextAlignment(.center)
                .frame(maxWidth: 420).padding(32).studioPanel()
                .accessibilityElement(children: .contain)
                .accessibilityAddTraits(.isModal)
            }
        }
    }

    private var workstation: some View {
        @Bindable var files = self.files
        return VStack(spacing: 16) {
            StudioHeader(studio: studio, sheet: $files.sheet, files: files)
            HStack(alignment: .top, spacing: 16) {
                VStack(spacing: 14) {
                    StageView(studio: studio)
                    if studio.isReplay { TransportView(studio: studio, sheet: $files.sheet).id(studio.takeID) }
                    else { LiveStrip(studio: studio) }
                }
                InspectorView(studio: studio, files: files)
                    .frame(width: 318)
            }
        }
        .padding(20)
        .frame(minWidth: 970, minHeight: 680)
        .background(StudioTheme.dark)
    }
}

private struct StudioHeader: View {
    @Bindable var studio: AppModel
    @Binding var sheet: StudioSheet?
    let files: StudioFiles
    #if os(visionOS)
    @Environment(\.openImmersiveSpace) private var openImmersiveSpace
    #if targetEnvironment(simulator)
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.openWindow) private var openWindow
    private static var handledLaunchDemo = false
    #endif
    @Environment(\.dismissImmersiveSpace) private var dismissImmersiveSpace
    #endif

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "cube.transparent")
                .font(.system(size: 27, weight: .medium)).foregroundStyle(StudioTheme.cyan)
            Text("FieldAnchor").font(.system(size: 23, weight: .bold, design: .rounded))
                .padding(.trailing, 12)
            HStack(spacing: 3) {
                ForEach(TrackingInputMode.allCases) { mode in
                    #if os(macOS)
                    if mode != .objectTracking { modeButton(mode) }
                    #else
                    modeButton(mode)
                    #endif
                }
            }
            Spacer(minLength: 4)
            Button { files.requestOpen() } label: { Label("Open", systemImage: "folder") }
                .disabled(studio.live.recordingActive || !files.canOpen)
                .help("Open a FieldAnchor take, movie or compatible stereo HEIC")
            Button { sheet = .exporting(studio) } label: {
                Label("Export", systemImage: "square.and.arrow.up")
            }.disabled(!studio.isReplay || studio.retuning)
            Button { sheet = .evaluation } label: {
                Label("Evaluate", systemImage: "chart.xyaxis.line")
            }.disabled(studio.live.recordingActive)
            #if os(visionOS)
            if studio.space == .open {
                Button { studio.compact = true } label: { Image(systemName: "rectangle.compress.vertical") }
                    .accessibilityLabel("Compact immersive controls")
            }
            Button {
                Task { await toggleSpace() }
            } label: {
                Label(studio.space == .open ? "Exit space" : "Enter space", systemImage: "visionpro")
            }
            .disabled(studio.space == .opening || studio.space == .closing)
            .buttonStyle(StudioButton(prominent: true))
            #endif
            Button { sheet = .help } label: { Image(systemName: "questionmark") }
                .accessibilityLabel("Demo guide")
        }
        .buttonStyle(StudioButton())
        .labelStyle(.titleAndIcon)
        .lineLimit(1)
        .minimumScaleFactor(0.85)
        #if os(visionOS) && targetEnvironment(simulator)
        .task {
            // Opt-in rehearsal hooks for simctl. Never start a hardware provider.
            let args = CommandLine.arguments
            // All control windows share the replay. Consume launch arguments
            // once, before opening a second window or awaiting a presentation.
            guard !Self.handledLaunchDemo, studio.space == .closed,
                  args.contains(where: { $0.hasPrefix("--demo-") }) else { return }
            Self.handledLaunchDemo = true
            if args.contains("--demo-windows") || args.contains("--demo-lab") {
                guard StudioFiles.labURL != nil else {
                    studio.issue = "The bundled timing demo needs visionOS 26 or later and Solar-Lunar.mov in the app."
                    return
                }
            }
            if args.contains("--demo-windows") {
                studio.startDemo(.probes)
                openWindow(id: "studio")
                files.requestLab(.movie, in: studio)
            } else if args.contains("--demo-guide") {
                studio.pause()
                sheet = .help
            } else if args.contains("--demo-inputs") {
                guard files.inputDemoURL != nil else {
                    studio.issue = "The motion example needs Slide-60.mov in the app."
                    return
                }
                studio.startDemo(.probes)
                files.requestLab(.inputs, in: studio)
            } else if args.contains("--demo-lab-photo") {
                guard files.photoDemoURL != nil else {
                    studio.issue = "The saved example needs Solar-Lunar-121.heic in the app."
                    return
                }
                studio.startDemo(.rotation)
                files.requestLab(.photo, in: studio)
            } else if args.contains("--demo-lab") {
                studio.startDemo(.rotation)
                files.requestLab(.movie, in: studio)
            } else if args.contains("--demo-native") || args.contains("--demo-timing") {
                // Keep the Documents route for rehearsing external imports.
                let local = URL.documentsDirectory.appendingPathComponent("Solar-Lunar.mov")
                if args.contains("--demo-timing"), !FileManager.default.fileExists(atPath: local.path),
                   StudioFiles.labURL != nil {
                    files.requestLab(.movie, in: studio)
                } else {
                    files.open(local, in: studio)
                }
            } else if args.contains("--demo-pose-timing") {
                files.openDemo(.delay, in: studio)
                studio.go(to: 4.523456, in: studio.takeID)
                files.inspectPoseTiming(in: studio)
            } else if args.contains("--demo-adaptive") {
                studio.startDemo(.rotation)
                var parameters = studio.parameters
                parameters.turnModel = .adaptive
                studio.apply(parameters)
                studio.plotMetric = .centerError
                studio.compareHold = true
                studio.toggleSection()
                studio.placeExampleProbes()
                studio.toggleCloseUp()
            } else if args.contains("--demo-probes") {
                studio.startDemo(.probes)
                if args.contains("--play-replay"), !reduceMotion { studio.play() }
                await toggleSpace()
            } else if args.contains("--demo-space") || args.contains("--demo-asset") || args.contains("--demo-recovery") {
                studio.pause()
                studio.seek(1.5)
                studio.analytic = !args.contains("--demo-asset")
                if args.contains("--play-replay"), !reduceMotion { studio.play() }
                if studio.space == .closed { await toggleSpace() }
            } else if args.contains("--demo-movie") || args.contains("--demo-frame") {
                let initialTake = studio.takeID
                let plant = args.contains("--plant-return")
                let filename = plant ? "Plant-Adaptive-spatial.mov" : "FieldAnchorDemo.mov"
                let file = ScopedFile(URL.documentsDirectory.appendingPathComponent(filename))
                do {
                    guard let asset = file.movieAsset else { throw MovieProblem.unsupported }
                    _ = try await file.originalMovieStamp()
                    let clip = try await TakeMovie.inspect(asset: asset)
                    guard !Task.isCancelled, initialTake == studio.takeID, studio.isReplay else { return }
                    let inspectFrame = args.contains("--demo-frame")
                    studio.install(PreparedReplay(clip.take), name: clip.format == .spatial ? "Spatial replay" : "Standard replay",
                                   play: !reduceMotion && !inspectFrame,
                                   file: file, format: clip.format)
                    studio.originalVideo = true
                    if inspectFrame {
                        let cue = plant ? 11.462500 : 1.623456
                        studio.seek(min(cue, clip.take.duration))
                        if #available(visionOS 26, *), clip.format == .spatial,
                           VTIsStereoMVHEVCDecodeSupported(), !args.contains("--timing-only"),
                           !args.contains("--frame-inputs") {
                            sheet = .inspectingMovie(studio)
                        } else if #available(visionOS 26, *) {
                            sheet = .inspectingTiming(studio)
                        } else {
                            studio.issue = "Frame inspection needs visionOS 26 or later. The movie is paused for review."
                        }
                    }
                } catch {
                    guard !Task.isCancelled, initialTake == studio.takeID, studio.isReplay else { return }
                    studio.issue = error.localizedDescription
                }
            } else if args.contains("--demo-open-photo") {
                files.open(URL.documentsDirectory.appendingPathComponent("FieldAnchorDemo.heic"), in: studio)
            } else if args.contains("--demo-stereo") || args.contains("--demo-matches") || args.contains("--demo-coverage") {
                files.openDemo(.stereo, in: studio)
            } else if args.contains("--demo-evaluate") { sheet = .evaluation }
        }
        #endif
    }

    #if os(visionOS)
    private func toggleSpace() async {
        if studio.space == .open {
            await studio.closeSpace(using: dismissImmersiveSpace)
        } else if studio.space == .closed {
            studio.space = .opening
            let result = await openImmersiveSpace(id: AppModel.immersiveSpaceID)
            switch result {
            case .opened: break // RealityView owns installation and teardown.
            case .userCancelled: studio.space = .closed
            case .error:
                studio.space = .closed
                studio.issue = "The immersive space could not open. Close any other immersive app and retry."
            @unknown default: studio.space = .closed
            }
        }
    }
    #endif

    private func modeButton(_ mode: TrackingInputMode) -> some View {
        Button(mode.rawValue) { studio.select(mode) }
            .buttonStyle(StudioButton(selected: studio.mode == mode, compact: true))
            .disabled(studio.live.recordingActive)
            .accessibilityAddTraits(studio.mode == mode ? .isSelected : [])
    }
}
#if os(visionOS)
/// A compact, world-independent transport leaves the center of the space clear
/// for the actual object and avoids a second dashboard occluding the field.
private struct SpaceControls: View {
    @Bindable var studio: AppModel
    let files: StudioFiles
    @Environment(\.dismissImmersiveSpace) private var dismiss

    var body: some View {
        VStack(spacing: 16) {
            HStack(spacing: 16) {
                Image(systemName: "cube.transparent").font(.title2).foregroundStyle(StudioTheme.cyan)
                VStack(alignment: .leading, spacing: 1) {
                    Text("FieldAnchor").font(.headline)
                    Text(studio.isHardware ? studio.targetLabel : studio.source)
                        .font(StudioTheme.small).foregroundStyle(StudioTheme.muted)
                }.frame(width: studio.isHardware ? 124 : nil, alignment: .leading)
                // Keep gaze targets stationary as the status and values change.
                StatusBadge(frame: studio.frame).frame(width: 164)
                if studio.isReplay {
                    Button { studio.step(-1) } label: { Image(systemName: "backward.frame.fill") }
                        .keyboardShortcut(.leftArrow, modifiers: []).accessibilityLabel("Previous event")
                    Button { studio.playing ? studio.pause() : studio.play() } label: {
                        Image(systemName: studio.playing ? "pause.fill" : "play.fill")
                    }.buttonStyle(StudioButton(prominent: true))
                        .keyboardShortcut(.space, modifiers: [])
                        .accessibilityLabel(studio.playing ? "Pause" : "Play")
                    Button { studio.step(1) } label: { Image(systemName: "forward.frame.fill") }
                        .keyboardShortcut(.rightArrow, modifiers: []).accessibilityLabel("Next event")
                    VStack(alignment: .leading, spacing: 2) {
                        Text(String(format: "%05.2f s", studio.frame.time))
                        Group {
                            if studio.frame.rejectedObservation,
                               let angle = studio.frame.state.angleCorrectionDegrees, angle > 15 {
                                Text(String(format: "Correction %.1f°", angle))
                            } else if let error = studio.frame.positionErrorMM {
                                Text(String(format: "Error %.1f mm", error))
                            } else if let correction = studio.frame.state.correctionMM {
                                Text(String(format: "Correction %.1f mm", correction))
                            } else { Text("No estimate") }
                        }.font(StudioTheme.small).foregroundStyle(StudioTheme.amber)
                    }
                    .monospacedDigit().minimumScaleFactor(0.86)
                    .frame(width: 136, alignment: .leading)
                } else if studio.isHardware {
                    CaptureButton(studio: studio, label: "Record")
                } else {
                    Button(studio.manualVisible ? "Hide box" : "Show box") { studio.manualVisible.toggle() }
                }
                Button { studio.toggleSection() } label: { Label("Probe", systemImage: "scope") }
                    .buttonStyle(StudioButton(selected: studio.options.showSection))
                    .accessibilityValue(studio.options.showSection ? "On" : "Off")
                Button("Inspector") { studio.compact = false }
                Button("Exit space") {
                    Task { await studio.closeSpace(using: dismiss) }
                }
            }
            if studio.isReplay, let placement = studio.replayPlacement.label {
                Text(placement + " · Measurements use the original size").font(StudioTheme.small)
                    .foregroundStyle(StudioTheme.amber)
            }
            // ForEach may evaluate after the live owner changes. Snapshot
            // the values and indices together for this presentation.
            let probes = studio.options.probes
            if studio.options.showSection || (studio.analytic && !probes.isEmpty) {
                let owner = studio.probeOwner
                HStack(spacing: 16) {
                    if studio.options.showSection {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(studio.probeInstructions)
                                .foregroundStyle(studio.probeHint == nil ? StudioTheme.muted : StudioTheme.amber)
                                .minimumScaleFactor(0.78)
                            if studio.frame.state.trackingState == .tracked {
                                Text("Outer to inner   1  ·  2  ·  4  ·  8")
                                    .font(StudioTheme.small).foregroundStyle(StudioTheme.muted)
                                    .accessibilityLabel("Contour levels from outside in, 1, 2, 4, and 8")
                            }
                        }
                    } else {
                        Text("Pinned values · relative units").foregroundStyle(StudioTheme.muted)
                    }
                    ForEach(probes.indices, id: \.self) { index in
                        Text(String(format: "%@   %.3f", index == 0 ? "A" : "B",
                                    probes[index].magnitude)).monospacedDigit()
                            .foregroundStyle(index == 0 ? StudioTheme.amber : Color(red: 0.79, green: 0.67, blue: 1))
                    }
                    if probes.count == 2 {
                        Text(String(format: "B − A   %+.3f",
                                    probes[1].magnitude - probes[0].magnitude))
                            .monospacedDigit()
                    }
                    if probes.isEmpty {
                        Button("Example pair") { studio.placeExampleProbes(owner: owner) }
                            .disabled(studio.frame.state.trackingState != .tracked)
                    } else {
                        Button("Clear") { studio.clearProbes(owner: owner) }
                    }
                }
            }
            if let scenario = studio.scenario, studio.isReplay {
                HStack(spacing: 16) {
                    Text(scenario.label).font(StudioTheme.body).foregroundStyle(StudioTheme.muted)
                    ForEach(scenario.cues, id: \.time) { cue in
                        let selected = abs(studio.frame.time - cue.time) < 0.018
                        Button(cue.title) { studio.pause(); studio.seek(cue.time) }
                            .buttonStyle(StudioButton(selected: selected, compact: true))
                            .accessibilityAddTraits(selected ? .isSelected : [])
                            .accessibilityHint(String(format: "Pause at %.2f seconds", cue.time))
                    }
                    if let alternate = scenario.pairedScenario {
                        Button("Compare") {
                            studio.select(alternate, preservingTime: true)
                        }
                    }
                }.buttonStyle(StudioButton(compact: true))
            }
            if studio.isHardware {
                HStack(spacing: 12) {
                    if let error = studio.provider.error {
                        Text(error).foregroundStyle(StudioTheme.amber).lineLimit(2)
                        if TrackingCoordinator.supported {
                            Button("Restart tracking") { studio.restartInput() }
                        }
                    }
                    if studio.live.recordingActive {
                        Text(studio.recordingLabel).monospacedDigit().foregroundStyle(StudioTheme.coral)
                    } else if let take = studio.live.recording {
                        Button("Review last recording") { files.reviewRecording(take, in: studio) }
                    }
                    if studio.provider.error == nil {
                        Text(studio.provider.phase).foregroundStyle(StudioTheme.muted)
                        if let hz = studio.metrics.sourceHz {
                            Text(String(format: "%.1f Hz", hz)).monospacedDigit()
                        }
                        if let age = studio.metrics.ageP95MS {
                            Text(String(format: "P95 age   %.0f ms", age)).monospacedDigit()
                        }
                    }
                }
                if let notice = studio.live.notice {
                    HStack {
                        Text(notice).foregroundStyle(StudioTheme.amber).lineLimit(2)
                        Button("Dismiss") { studio.dismissNotice() }
                    }
                }
            }
        }
        .buttonStyle(StudioButton())
        .font(StudioTheme.body)
        .lineLimit(1)
        .padding(16)
        .background(StudioTheme.dark.opacity(0.88), in: RoundedRectangle(cornerRadius: 32))
        .glassBackgroundEffect(in: RoundedRectangle(cornerRadius: 32))
    }
}
#endif
