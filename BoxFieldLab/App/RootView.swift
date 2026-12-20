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
    static let body = Font.system(size: 15, weight: .medium)
    static let small = Font.system(size: 13, weight: .medium)
    static let tag = Font.system(size: 11, weight: .bold)
    static let mono = Font.system(size: 13, weight: .medium, design: .monospaced)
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
            .frame(minHeight: compact ? 40 : 46)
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

enum StudioSheet: String, Identifiable {
    case tuning, evaluation, diagnostics, export, help
    var id: String { rawValue }
}

struct RootView: View {
    @Bindable var studio: AppModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase
    @State private var sheet: StudioSheet?
    @State private var hasStarted = false
    @State private var windowID = UUID()
    #if os(visionOS)
    @Environment(\.dismissImmersiveSpace) private var dismissImmersiveSpace
    // A second window may inspect the same scene but must not duplicate
    // another window's Files panel or consume its cancellation callback.
    @State private var windowFiles = StudioFiles()
    private var files: StudioFiles { windowFiles }
    #else
    private var files: StudioFiles { studio.files }
    #endif

    var body: some View {
        @Bindable var files = self.files
        ZStack(alignment: .top) {
            #if os(visionOS)
            if (studio.space == .open || studio.space == .closing) && studio.compact {
                SpaceControls(studio: studio)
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
        .disabled(files.activity != nil)
        .overlay {
            if let activity = files.activity {
                ZStack {
                    Color.black.opacity(0.58).ignoresSafeArea()
                    VStack(spacing: 16) {
                        Text(activity).font(.headline)
                        if let value = files.progress { ProgressView(value: value).frame(width: 280) }
                        else { ProgressView() }
                        Button("Cancel") { files.cancel() }.buttonStyle(StudioButton())
                    }.padding(32).studioPanel()
                }
            }
        }
        .onAppear {
            studio.connectWindow(windowID, autoplay: !hasStarted && !reduceMotion)
            hasStarted = true
        }
        .onDisappear {
            files.closeWindow()
            guard studio.disconnectWindow(windowID) else { return }
            #if os(visionOS)
            if studio.space == .open { Task { await dismissImmersiveSpace() } }
            #endif
        }
        .onChange(of: reduceMotion) { _, enabled in
            if enabled && studio.isReplay { studio.pause() }
        }
        .onChange(of: scenePhase) { _, state in
            if state == .background { studio.window(windowID, active: false) }
            if state == .active { studio.window(windowID, active: true) }
        }
        .sheet(item: $sheet, onDismiss: { files.sheetDismissed() }) { section in
            StudioSheetView(studio: studio, section: section, owner: files)
                .onAppear { files.presentingSheet = true }
        }
        .fileImporter(isPresented: $files.importing, allowedContentTypes: [.json, .quickTimeMovie]) { result in
            switch result {
            case .success(let url): files.open(url, in: studio)
            case .failure(let error): files.problem = error.localizedDescription
            }
        }
        .fileExporter(isPresented: $files.exporting, document: files.document, contentTypes: [files.type],
                      defaultFilename: files.name, onCompletion: { files.finish($0) },
                      onCancellation: { files.discardExport() })
        .confirmationDialog("Replace the last recording?", isPresented: $studio.replacingTake, titleVisibility: .visible) {
            Button("Record new take", role: .destructive) { studio.toggleRecord(replace: true) }
            Button("Keep last take", role: .cancel) {}
        } message: {
            Text("A new take replaces the recording in memory. Review and export the last take first if you want to keep it.")
        }
        .alert("FieldAnchor", isPresented: Binding(
            get: { !files.presentingSheet && (studio.issue != nil || files.problem != nil) },
            set: { if !$0 { studio.issue = nil; files.problem = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: { Text(studio.issue ?? files.problem ?? "") }
        .onOpenURL { url in if url.isFileURL { files.open(url, in: studio) } }
    }

    private var workstation: some View {
        VStack(spacing: 16) {
            StudioHeader(studio: studio, sheet: $sheet, files: files)
            HStack(alignment: .top, spacing: 16) {
                VStack(spacing: 14) {
                    StageView(studio: studio)
                    if studio.isReplay { TransportView(studio: studio) }
                    else { LiveStrip(studio: studio) }
                }
                InspectorView(studio: studio, sheet: $sheet)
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
            Button { studio.pause(); sheet = .export } label: {
                Label("Export", systemImage: "square.and.arrow.up")
            }.disabled(!studio.isReplay)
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
            if studio.space != .closed { return }
            if args.contains("--demo-space") || args.contains("--demo-asset") {
                studio.pause()
                studio.seek(1.5)
                studio.analytic = !args.contains("--demo-asset")
                if studio.space == .closed { await toggleSpace() }
            } else if args.contains("--demo-movie") {
                let file = ScopedFile(URL.documentsDirectory.appendingPathComponent("FieldAnchorDemo.mov"))
                do {
                    let clip = try await TakeMovie.inspect(file.url)
                    studio.install(PreparedReplay(clip.take), name: "Spatial replay", play: true, file: file, format: clip.format)
                    studio.originalVideo = true
                } catch { studio.issue = error.localizedDescription }
            } else if args.contains("--demo-stereo") || args.contains("--demo-matches") {
                studio.pause()
                studio.seek(1.5)
                sheet = .export
            } else if args.contains("--demo-evaluate") { sheet = .evaluation }
        }
        #endif
    }

    #if os(visionOS)
    private func toggleSpace() async {
        if studio.space == .open {
            studio.space = .closing
            await dismissImmersiveSpace()
        } else if studio.space == .closed {
            studio.space = .opening
            let result = await openImmersiveSpace(id: AppModel.immersiveSpaceID)
            switch result {
            case .opened:
                if !studio.hasWindow {
                    await dismissImmersiveSpace()
                    studio.space = .closed
                }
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
    @Environment(\.dismissImmersiveSpace) private var dismiss

    var body: some View {
        VStack(spacing: 10) {
            HStack(spacing: 12) {
                Image(systemName: "cube.transparent").font(.title2).foregroundStyle(StudioTheme.cyan)
                VStack(alignment: .leading, spacing: 1) {
                    Text("FieldAnchor").font(.headline)
                    Text(studio.source).font(StudioTheme.small).foregroundStyle(StudioTheme.muted)
                }
                StatusBadge(frame: studio.frame)
                if studio.isReplay {
                    Button { studio.playing ? studio.pause() : studio.play() } label: {
                        Image(systemName: studio.playing ? "pause.fill" : "play.fill")
                    }.buttonStyle(StudioButton(prominent: true))
                        .accessibilityLabel(studio.playing ? "Pause" : "Play")
                    Text(String(format: "%05.2f s", studio.frame.time)).monospacedDigit()
                    if studio.frame.rejectedObservation, let angle = studio.frame.state.angleCorrectionDegrees, angle > 15 {
                        Text(String(format: "Correction %.1f°", angle)).foregroundStyle(StudioTheme.amber).monospacedDigit()
                    } else if let error = studio.frame.positionErrorMM {
                        Text(String(format: "Error %.1f mm", error)).foregroundStyle(StudioTheme.amber).monospacedDigit()
                    }
                } else if studio.isHardware {
                    Button(studio.live.recordingActive ? "Stop recording" : "Record") { studio.toggleRecord() }
                        .disabled(!studio.live.recordingActive && studio.frame.state.trackingState != .tracked)
                } else {
                    Button(studio.manualVisible ? "Hide box" : "Show box") { studio.manualVisible.toggle() }
                }
                Button { studio.toggleSection() } label: { Label("Probe", systemImage: "scope") }
                    .buttonStyle(StudioButton(selected: studio.options.showSection))
                    .accessibilityValue(studio.options.showSection ? "On" : "Off")
                Button("Inspector") { studio.compact = false }
                Button("Exit space") {
                    Task {
                        studio.space = .closing
                        await dismiss()
                    }
                }
            }
            if studio.isReplay, let placement = studio.replayPlacement.label {
                Text(placement + " · Measurements use the original size").font(StudioTheme.small)
                    .foregroundStyle(StudioTheme.amber)
            }
            if studio.options.showSection {
                HStack {
                    Text(studio.probeInstructions)
                        .foregroundStyle(studio.probeHint == nil ? StudioTheme.muted : StudioTheme.amber)
                        .minimumScaleFactor(0.78)
                    ForEach(studio.options.probes.indices, id: \.self) { index in
                        Text(String(format: "%@   %.3f", index == 0 ? "A" : "B",
                                    studio.options.probes[index].magnitude)).monospacedDigit()
                    }
                    if studio.options.probes.count == 2 {
                        Text(String(format: "B − A   %+.3f",
                                    studio.options.probes[1].magnitude - studio.options.probes[0].magnitude))
                            .monospacedDigit()
                    }
                    if studio.options.probes.isEmpty {
                        Button("Example pair") { studio.placeExampleProbes() }
                            .disabled(studio.frame.state.trackingState != .tracked)
                    } else {
                        Button("Clear") { studio.clearProbes() }
                    }
                }
            } else if let scenario = studio.scenario, studio.isReplay {
                HStack {
                    Text(scenario.label).font(StudioTheme.body).foregroundStyle(StudioTheme.muted)
                    ForEach(scenario.cues, id: \.time) { cue in
                        Button(cue.title) { studio.pause(); studio.seek(cue.time) }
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
                        Text(error).foregroundStyle(StudioTheme.amber)
                    }
                    if let recorder = studio.live.recorder {
                        Text(String(format: "Recording   %.1f / 60 s", max(0, studio.frame.time - recorder.start)))
                            .monospacedDigit().foregroundStyle(StudioTheme.coral)
                    } else if studio.live.armed {
                        Text("Waiting for the next pose…")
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
