import SwiftUI
import VideoToolbox

struct StudioSheetView: View {
    @Bindable var studio: AppModel
    let section: StudioSheet
    var owner: StudioFiles?
    private var files: StudioFiles { owner ?? studio.files }
    @Environment(\.dismiss) private var dismiss
    #if os(visionOS)
    @Environment(\.supportsMultipleWindows) private var supportsMultipleWindows
    @Environment(\.openWindow) private var openWindow
    #endif
    @State private var draft = StabilizerParameters.defaults
    @State private var evaluatedScenario: TrackingScenario = .hiddenStop
    @State private var sharedOnly = true
    @State private var inputPhase = FrameInputExample.Phase.cruise

    @State private var photo: StereoSource?

    init(studio: AppModel, section: StudioSheet, owner: StudioFiles? = nil) {
        self.studio = studio
        self.section = section
        self.owner = owner
        // Seed this sheet exactly once. Reappearing after Back must not
        // re-open the photo when the selected demo is still the same.
        if case let .export(selection) = section, selection.inspectPhoto {
            _photo = State(initialValue: .photo(replay: selection.replay, time: selection.frame.time))
        }
    }

    #if os(visionOS)
    private let actionSpacing: CGFloat = 16
    #else
    private let actionSpacing: CGFloat = 8
    #endif

    private var edit: TuningSelection? {
        if case let .tuning(selection) = section { return selection }
        return nil
    }

    private func acceptPhoto(_ data: Data) -> Bool {
        guard files.savePhotoData(data) else { return false }
        dismiss()
        return true
    }

    var body: some View {
        Group {
            if case let .time(id, seconds) = section {
                TimeEditor(studio: studio, takeID: id, seconds: seconds)
            } else if case let .importedPhoto(snapshot) = section {
                StereoView(frame: .imported(snapshot), back: { dismiss() })
            } else if case let .externalVideo(movie, timing) = section {
                StereoView(frame: .external(movie), back: { dismiss() }, save: acceptPhoto, openAtPeak: timing)
                    .id(ObjectIdentifier(movie.file))
            } else if case let .poseTiming(timeline) = section {
                PoseTimingView(timeline: timeline, close: { dismiss() })
                    .id(timeline.id)
            } else if case let .motionInputs(example) = section {
                let held = example.interval(for: inputPhase)
                StereoFrameTimingView(interval: held, close: { dismiss() }, phase: $inputPhase)
                    .id(held.id)
            } else if case let .frameTiming(interval) = section {
                StereoFrameTimingView(interval: interval, close: { dismiss() })
                    .id(interval.id)
            } else if case let .movieFrame(selection) = section {
                StereoMovieInspector(original: selection, close: { dismiss() }, save: acceptPhoto)
                    .id(ObjectIdentifier(selection.file))
            } else if let photo {
                StereoView(frame: photo, back: { self.photo = nil }, save: acceptPhoto)
            } else { sheet }
        }
    }

    private var sheet: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack {
                Text(section.title).font(.title2.bold())
                Spacer()
                #if os(visionOS)
                if case .help = section, supportsMultipleWindows {
                    Button {
                        dismiss()
                        openWindow(id: "studio")
                    } label: {
                        Label("Open another window", systemImage: "plus.rectangle.on.rectangle")
                    }
                    .accessibilityHint("Show the same replay with an independent photo or video inspector.")
                }
                #endif
                Button(edit != nil ? "Cancel" : "Done") { dismiss() }
                    .buttonStyle(StudioButton()).keyboardShortcut(.cancelAction)
                if let edit {
                    Button("Apply") {
                        edit.apply(draft, to: studio)
                        dismiss()
                    }
                    .buttonStyle(StudioButton(prominent: true))
                    .disabled(!draft.isValid || !edit.isCurrent(in: studio))
                    .keyboardShortcut(.defaultAction)
                }
            }
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    switch section {
                    case .tuning: tuning
                    case .evaluation: evaluation
                    case .diagnostics: diagnostics
                    case let .export(selection): exports(selection)
                    case .help: help
                    case .movieFrame, .frameTiming, .motionInputs, .poseTiming, .time, .importedPhoto, .externalVideo: EmptyView()
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 4).padding(.bottom, 12)
            }
        }
        .onAppear {
            if let edit { draft = edit.parameters }
            evaluatedScenario = studio.scenario ?? .hiddenStop
            if case .evaluation = section, studio.results.isEmpty { studio.evaluate() }
        }
        .onChange(of: edit?.isCurrent(in: studio), initial: true) { _, current in
            if current == false { dismiss() }
        }
        .font(StudioTheme.body).buttonStyle(StudioButton())
        .padding(25).frame(width: 685, height: 584)
        .background(StudioTheme.dark)
        .tint(StudioTheme.cyan)
        .foregroundStyle(.white)
        .preferredColorScheme(.dark)
    }

    @ViewBuilder private var tuning: some View {
        Text("Tune gains at a nominal 30 Hz. The horizon and cap adjust display prediction. Other changes recompute the tracking history.")
            .foregroundStyle(StudioTheme.muted)
        HStack {
            ForEach(StabilizerPreset.allCases) { preset in
                Button(preset.label) { draft = preset.response(for: draft) }
                    .buttonStyle(StudioButton(selected: draft == preset.response(for: draft)))
            }
            Spacer()
            Button("Reset") { draft = .defaults }
        }
        SectionTitle("Translation")
        control("Rest smoothing", $draft.positionLerpFactor, 0.01...1)
        control("Deadband", $draft.positionDeadbandMeters, 0...0.02, scale: 1000, unit: "mm")
        control("Position gain α", $draft.predictionAlpha, 0.01...1)
        control("Velocity gain β", $draft.predictionBeta, 0...0.5)
        control("Prediction horizon", $draft.predictionLeadTime, 0...0.25, scale: 1000, unit: "ms")
        control("Anchor prediction cap", $draft.maxPredictionStepMeters, 0...StabilizerParameters.maximumCorrectionMeters, scale: 1000, unit: "mm")
        SectionTitle("Rotation and loss")
        Toggle("Full 3D orientation for boxes and keyboards", isOn: $draft.fullOrientation)
        Text("Phones always keep tilt. Upright mode rejects brief heading flips on symmetric objects. Response presets preserve your orientation and turn settings. Reset restores the defaults.")
            .font(StudioTheme.small).foregroundStyle(StudioTheme.muted)
        control("Rotation gain", $draft.yawLerpFactor, 0.01...1)
        if draft.keepsTilt(for: studio.targetKind), draft.turnModel == .adaptive {
            Text("Adaptive response changes between gains of about 0.095 and 0.284. Outside that range it stays at the nearest limit.")
                .font(StudioTheme.small).foregroundStyle(StudioTheme.muted)
                .fixedSize(horizontal: false, vertical: true)
        }
        control("Flip threshold", $draft.yawFlipThresholdRadians, 0.1...Float.pi, scale: 180 / .pi, unit: "°")
            .disabled(draft.keepsTilt(for: studio.targetKind))
        control("Loss timeout", $draft.temporaryLossDuration, 0.1...2, scale: 1000, unit: "ms")
    }

    private func control<T: BinaryFloatingPoint>(_ label: String, _ value: Binding<T>, _ bounds: ClosedRange<T>,
                                                  scale: Double = 1, unit: String = "") -> some View {
        let setting = Binding<Double>(get: { Double(value.wrappedValue) }, set: { value.wrappedValue = T($0) })
        return HStack(spacing: 14) {
            Text(label).frame(width: 155, alignment: .leading)
            Slider(value: setting, in: Double(bounds.lowerBound)...Double(bounds.upperBound))
                .accessibilityLabel(label)
                .accessibilityValue(String(format: unit.isEmpty ? "%.3f%@" : "%.1f %@", setting.wrappedValue * scale, unit))
            Text(String(format: unit.isEmpty ? "%.3f%@" : "%.1f %@", setting.wrappedValue * scale, unit))
                .font(StudioTheme.mono).frame(width: 94, alignment: .trailing)
        }
    }

    @ViewBuilder private var evaluation: some View {
        let results = studio.results
        let passing = results.filter { $0.issues.isEmpty }.count
        HStack {
            if studio.evaluating {
                ProgressView().controlSize(.small)
                Text("Testing \(ValidationResult.pairCount) combinations")
                Spacer()
                Button("Stop") { studio.cancelEvaluation() }
            } else {
                Text(results.isEmpty ? "No completed evaluation" : "\(passing) / \(results.count) checks passed").font(.headline).foregroundStyle(StudioTheme.cyan)
                Spacer()
                Button("Run again") { studio.evaluate() }
                Button("Save CSV") {
                    files.saveEvaluation(results)
                    dismiss()
                }.disabled(results.isEmpty)
            }
        }
        Text("\(TrackingScenario.allCases.count) synthetic takes, \(StabilizerPreset.allCases.count) standard presets, 30 Hz observations and a 90 Hz display clock. These checks use standard rotation. Select a row to inspect the replay.")
            .foregroundStyle(StudioTheme.muted).fixedSize(horizontal: false, vertical: true)
        if results.contains(where: { !$0.issues.isEmpty }) {
            SectionTitle("Needs review")
            ForEach(results.filter { !$0.issues.isEmpty }) { row in
                Button(row.scenario.label + " · " + row.preset.label) { evaluatedScenario = row.scenario }
            }
        }
        HStack(spacing: 16) {
            Picker("Scenario", selection: $evaluatedScenario) {
                ForEach(TrackingScenario.allCases) { item in Text(item.label).tag(item) }
            }
            Toggle("Shared samples", isOn: $sharedOnly)
                .toggleStyle(.switch).fixedSize()
                .accessibilityHint("Compare only instants when all presets share a visible tracking state.")
        }
        let rows = results.filter { $0.scenario == evaluatedScenario }
        Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 14) {
            GridRow {
                Text("Preset")
                Text("RMS mm")
                Text("P95 mm")
                Text("Gap RMS mm")
                Text("Lost")
                Text("Angle")
                Text("Checks")
            }.font(StudioTheme.small).foregroundStyle(StudioTheme.muted)
            ForEach(rows) { row in
                let scores = row.scores(sharedOnly: sharedOnly)
                GridRow {
                    Button(row.preset.label) {
                        studio.inspect(row.scenario, at: row.scenario.cues.first?.time ?? 0, preset: row.preset)
                        dismiss()
                    }.buttonStyle(StudioButton(compact: true))
                    Text(number(scores.tracked.rms))
                    Text(number(scores.tracked.p95))
                    Text(number(scores.gap.rms))
                    Text(String(format: "%.2f s", row.analysis.lostSeconds))
                    Text(number(scores.angle.rms) + "°")
                    Text(row.issues.isEmpty ? "Pass" : "Review")
                        .foregroundStyle(row.issues.isEmpty ? StudioTheme.cyan : StudioTheme.amber)
                }.font(StudioTheme.mono)
            }
        }
        if let balanced = rows.first(where: { $0.preset == .balanced }) {
            let scores = balanced.scores(sharedOnly: sharedOnly)
            if sharedOnly {
                Text("All presets show \(scores.tracked.count) shared tracked samples and \(scores.gap.count) shared gap samples. Lost time and checks use each full run.")
            } else {
                let counts = rows.map { String($0.analysis.gapError.count) }.joined(separator: " / ")
                Text("Each preset uses its own visible poses. Gap sample counts in table order are \(counts). Hiding early can lower the error.")
            }
            Text("Tracked position RMS is \(number(scores.held.rms)) mm for Hold and \(number(scores.tracked.rms)) mm for Balanced. Balanced peaks at \(number(scores.tracked.peak)) mm.")
                .fixedSize(horizontal: false, vertical: true)
        }
        ForEach(rows.filter { !$0.issues.isEmpty }) { row in
            Text("\(row.preset.label) · \(row.issues.joined(separator: ", "))").foregroundStyle(StudioTheme.amber)
        }
        Text("RMS and P95 show tracked position error in mm. Gap RMS covers temporary loss. Angle shows orientation RMS across visible poses. Lost poses count only toward time. Passing requires tracked P95 ≤ 15 mm, a final pose and scenario checks.")
            .font(StudioTheme.small).foregroundStyle(StudioTheme.muted).fixedSize(horizontal: false, vertical: true)
        if !results.isEmpty {
            Divider()
            SectionTitle("All scenarios · pooled by display sample")
            Text(ValidationResult.report(results, sharedOnly: sharedOnly)).textSelection(.enabled)
                .font(StudioTheme.mono).fixedSize(horizontal: false, vertical: true)
        }
        if studio.isReplay {
            Divider()
            SectionTitle("Current take · 90 Hz samples · \(studio.title)")
            Text("\(studio.analysis.gaps) gaps    \(studio.analysis.lostCount) losses    \(studio.analysis.outliers) jumps rejected    \(studio.analysis.yawRejects) flips rejected")
            Text("Sampled mean correction \(number(studio.analysis.correction.mean)) mm   ·   Peak \(number(studio.analysis.correction.peak)) mm   ·   Peak yaw \(number(studio.analysis.yawCorrection.peak))°")
        }
    }

    private func number(_ value: Float?) -> String {
        value.map { String(format: "%.2f", $0) } ?? "—"
    }

    @ViewBuilder private var diagnostics: some View {
        let state = studio.frame.state
        SectionTitle("Pose in meters")
        if state.hasPose {
            Text("Last raw    \(state.rawWorldTransform.translation.formattedVector)    \(number(state.rawWorldTransform.diagnosticYawRadians.map(radiansToDegrees)))°")
            Text("Display     \(state.displayWorldTransform.translation.formattedVector)    \(number(state.displayWorldTransform.diagnosticYawRadians.map(radiansToDegrees)))°")
            Text("Correction   \(number(state.correctionMM)) mm at origin   ·   \(number(state.centerCorrectionMM)) mm at bounds center")
            Text("Rotation   \(number(state.angleCorrectionDegrees))° total   ·   \(number(state.yawCorrectionDegrees))° yaw")
            if state.yawCorrectionDegrees == nil {
                Text("Yaw is unreliable when the object's forward axis is nearly vertical.")
                    .font(StudioTheme.small).foregroundStyle(StudioTheme.muted)
            }
        } else { Text("No usable display pose at this instant.") }
        if let error = studio.frame.centerErrorMM {
            Text("Center error    \(number(error)) mm from the synthetic reference")
        }
        Text("The window shows the replay stage or a relative preview of live object motion. Immersive live content uses the ARKit world pose.")
            .font(StudioTheme.small).foregroundStyle(StudioTheme.muted)
        if studio.isReplay {
            SectionTitle("Timing")
            if studio.replay.take.source == .arkit {
                Text("Replay starts a new estimate at the first recorded pose. The initial display can differ from the live view, especially if you started recording during motion.")
                    .font(StudioTheme.small).foregroundStyle(StudioTheme.muted)
            }
            if let clock = studio.replay.take.timing {
                let event = studio.replay.take.frames[studio.frame.index]
                if let source = event.sensorTimeUs {
                    Text(String(format: "Update  %+.6f s     Arrival  %.6f s", Double(source) / 1e6, event.seconds))
                        .font(StudioTheme.mono)
                }
                Text("P95 update to app   \(number(studio.analysis.deliveryOffsetMS.p95)) ms     P95 visible age   \(number(studio.analysis.poseAgeMS.p95)) ms")
                Group {
                    switch clock {
                    case .aligned: Text("The first event in this tracking segment aligned two clocks. Offsets are relative to that estimate.")
                    case .simulated: Text("This synthetic test delays delivery. The dashed Hold trace uses the latest observation available at each instant.")
                    case .provider: Text("Update to app includes scheduling until the ARKit handler ran. Display latency is unknown.")
                    }
                }.foregroundStyle(StudioTheme.muted).font(StudioTheme.small)
            } else {
                Text("This take uses update time only. P95 age across visible samples is \(number(studio.analysis.poseAgeMS.p95)) ms.")
                    .foregroundStyle(StudioTheme.muted)
            }
        }
        Toggle("Show field", isOn: $studio.options.showField)
        #if os(visionOS)
        SectionTitle("Immersive diagnostics")
        Toggle("Show raw observation", isOn: $studio.options.showRaw)
        Text("The raw trail samples reported poses, including rejected jumps. The display trail follows the estimate.")
            .font(StudioTheme.small).foregroundStyle(StudioTheme.muted)
        Grid(alignment: .leading, horizontalSpacing: 34, verticalSpacing: 8) {
            GridRow {
                Toggle("Raw axes", isOn: $studio.debug.showRawAnchorGizmo)
                    .disabled(!studio.options.showRaw)
                Toggle("Display axes", isOn: $studio.debug.showDisplayAnchorGizmo)
            }
            GridRow {
                Toggle("Raw ghost", isOn: $studio.debug.showRawPoseGhost)
                    .disabled(!studio.options.showRaw)
                Toggle("Display ghost", isOn: $studio.debug.showDisplayPoseGhost)
            }
            GridRow {
                Toggle("Raw trail", isOn: $studio.debug.showRawTrail)
                    .disabled(!studio.options.showRaw)
                Toggle("Display trail", isOn: $studio.debug.showDisplayTrail)
            }
            GridRow {
                Toggle("Mount", isOn: $studio.debug.showFieldMountMarker)
                Toggle("Offset", isOn: $studio.debug.showAttachmentOffsetMarker)
            }
            Toggle("Raw bounds", isOn: $studio.debug.showBoundingBox)
                .disabled(!studio.options.showRaw)
        }
        #endif
        Divider()
        if !studio.isReplay {
            let metrics = studio.metrics
            SectionTitle("Last 8 seconds · \(metrics.sampleCount) display samples")
            Text("Accepted \(number(metrics.sourceHz)) Hz     P95 age \(number(metrics.ageP95MS)) ms")
            if let delay = metrics.deliveryP95MS {
                Text("P95 update to app   \(number(delay)) ms")
                #if os(visionOS)
                Text(studio.provider.mappedClock
                     ? "The first event aligned the clocks. Signed offsets are relative to that estimate."
                     : "Includes scheduling until the ARKit callback ran. Display latency is unknown.")
                    .font(StudioTheme.small).foregroundStyle(StudioTheme.muted)
                #endif
            }
            if let offset = metrics.perceivedOffsetP95MM {
                Text("P95 ARKit perceived to metric offset   \(number(offset)) mm")
                Text("The system adjusts perceived positions for visual alignment. This compares the two ARKit positions before filtering. It cannot measure physical accuracy.")
                    .font(StudioTheme.small).foregroundStyle(StudioTheme.muted)
            }
            Text("Mean correction \(number(metrics.meanCorrectionMM)) mm    Peak \(number(metrics.peakCorrectionMM)) mm")
            Text("Peak orientation \(number(metrics.peakAngleDegrees))°    Peak yaw \(number(metrics.peakYawDegrees))°")
            Text("\(metrics.gapCount) gaps    \(metrics.lossCount) losses    \(metrics.jumpRejects) jumps    \(metrics.yawRejects) flips rejected")
            Text("Rate uses the last two seconds of uninterrupted input. Age starts at the accepted update. Times below are relative to the first delivery.")
                .font(StudioTheme.small).foregroundStyle(StudioTheme.muted)
            ForEach(metrics.transitions.reversed()) { event in
                Text(String(format: "+%.2f s    %@ → %@", max(0, event.time - (studio.live.firstDelivery ?? event.time)),
                            event.from.label, event.to.label))
            }
            Divider()
        }
        SectionTitle("Events")
        if studio.isReplay {
            LazyVStack(alignment: .leading, spacing: actionSpacing) {
            ForEach(studio.analysis.markers) { marker in
                Button {
                    studio.pause()
                    studio.seek(marker.time)
                    dismiss()
                } label: {
                    HStack {
                        Text("\(ReplayTime.text(marker.time)) s").monospacedDigit()
                        Text(marker.title)
                        Spacer()
                        Image(systemName: "play.circle")
                    }.frame(maxWidth: .infinity)
                }
            }
            }
        } else {
            ForEach(studio.live.log.reversed()) { entry in
                Text(String(format: "+%.3f s    %@", max(0, entry.time - (studio.live.firstDelivery ?? entry.time)), entry.decision.rawValue))
            }
        }
    }

    @ViewBuilder private func exports(_ selection: ExportSelection) -> some View {
        let replay = selection.replay
        let frame = selection.frame
        Text("\(selection.title)   ·   \(selection.source)   ·   \(replay.take.frames.count) events").font(.headline)
        Text("Export uses the take, filter and time from when this sheet opened. Movies use a fixed camera and include relative poses.")
            .foregroundStyle(StudioTheme.muted).fixedSize(horizontal: false, vertical: true)
        if let model = replay.parameters.turnModel {
            let version = model == .adaptive ? 4 : 3
            let active = replay.parameters.keepsTilt(for: replay.take.kind)
            let use = active ? "is active" : "is saved but inactive for upright poses"
            Text("\(model.rawValue.capitalized) rotation \(use). Reopening a take or movie requires a version \(version) reader.")
                .foregroundStyle(StudioTheme.amber).fixedSize(horizontal: false, vertical: true)
        }
        if replay.take.source == .arkit {
            Text("Motion and object dimensions may be sensitive. Export only takes you intend to share.")
                .foregroundStyle(StudioTheme.amber)
        }
        HStack {
            Button("Pose take · JSON") { files.saveTake(replay); dismiss() }
            Button("Event log · CSV") {
                files.saveEvents(replay)
                dismiss()
            }
        }
        #if os(macOS)
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Button { files.saveVolume(replay); dismiss() } label: {
                    Label("Godot volume · ZIP", systemImage: "cube")
                }
                if let probes = selection.fixedCells {
                    Button { files.saveVolume(replay, probes: probes); dismiss() } label: {
                        Label("ZIP with fixed probes", systemImage: "scope")
                    }.accessibilityHint("Include the selected grid cells, labels and a CSV of readings over time.")
                }
            }
            Text("The volume includes the take, geometry and 10 Hz dipole grid. Missing cells have no reading.")
            if let probes = selection.fixedCells {
                let names = probes.b == nil ? "A" : "A and B"
                Text("The pins follow the object. Fixed probes mark the cells under \(names) at \(ReplayTime.text(probes.time)) s and save their readings to Probes.csv.")
            } else if selection.probes.isEmpty {
                Text("Place pins in Probe to export fixed grid readings.")
            } else {
                Text("Choose a tracked instant to include fixed probes.").foregroundStyle(StudioTheme.amber)
            }
        }
        .font(StudioTheme.small).foregroundStyle(StudioTheme.muted)
        .fixedSize(horizontal: false, vertical: true)
        #endif
        SectionTitle("Spatial photo")
        let opacity = frame.state.opacity(lossDuration: replay.parameters.temporaryLossDuration)
        let photoProblem = SpatialPhoto.visibilityProblem(opacity: opacity)
        HStack {
            Button { files.savePhoto(replay, at: frame.time); dismiss() } label: {
                Label("Stereo HEIC", systemImage: "photo")
            }.disabled(!SpatialPhoto.isSupported || photoProblem != nil)
            Button("Inspect stereo") { photo = .photo(replay: replay, time: frame.time) }
                .disabled(!SpatialPhoto.isSupported || photoProblem != nil)
            if !SpatialPhoto.isSupported {
                Text("HEIC encoding is unavailable here.")
            } else if let photoProblem {
                Text("\(ReplayTime.text(frame.time)) s · \(photoProblem.localizedDescription)")
                    .foregroundStyle(StudioTheme.amber).fixedSize(horizontal: false, vertical: true)
            } else {
                let time = ReplayTime.text(frame.time)
                if opacity < 0.01 {
                    Text("\(time) s · Below 1% opacity. The photo may look empty.")
                        .foregroundStyle(StudioTheme.amber).fixedSize(horizontal: false, vertical: true)
                } else if frame.state.trackingState == .temporarilyLost {
                    Text("\(time) s · Fading at \(Int((opacity * 100).rounded()))% opacity. Choose a tracked pose for more detail.")
                        .fixedSize(horizontal: false, vertical: true)
                } else {
                    Text("\(time) s · No overlays or pose log.")
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        SectionTitle("QuickTime")
        if #available(macOS 26.0, visionOS 26.0, *) {
            Text("Render 1280 × 720 at 30 fps. Standard includes comparison overlays. Spatial shows just the field and object. Reopen either movie here to inspect the embedded poses.")
                .foregroundStyle(StudioTheme.muted).fixedSize(horizontal: false, vertical: true)
            HStack {
                Button("Standard · H.264") { files.movie(replay, format: .standard); dismiss() }
                Button("Spatial · MV-HEVC") { files.movie(replay, format: .spatial); dismiss() }
                    .buttonStyle(StudioButton(prominent: true))
                    .disabled(!VTIsStereoMVHEVCEncodeSupported())
            }.disabled(replay.duration < 0.1)
            if !VTIsStereoMVHEVCEncodeSupported() { Text("Stereo encoding is unavailable on this device.") }
            if replay.duration < 0.1 { Text(MovieProblem.minimum.localizedDescription) }
        } else { Text("Rendering movies requires macOS 26 or visionOS 26 and a supported encoder.") }
    }

    private var labDescription: String {
        var tips = [String]()
        if files.timingDemoURL != nil {
            tips.append("Compare the movie timestamps with a 30 fps lookup, then choose Read dials.")
        }
        if files.photoDemoURL != nil {
            tips.append("Pair 121 shows both eyes at 4.500 s, even with 2D movie playback.")
        }
        if files.inputDemoURL != nil {
            tips.append("In Motion inputs, compare Cruise with Stop. One report can undo most of a prediction.")
        }
        return tips.joined(separator: " ") + " Your replay stays open."
    }

    private func labButton(_ media: StudioFiles.LabMedia, title: String, icon: String, key: Character) -> some View {
        Button {
            files.requestLab(media, in: studio)
            dismiss()
        } label: {
            HStack {
                Label(title, systemImage: icon)
                Spacer()
                #if os(macOS)
                Text("⌘\(String(key))").font(StudioTheme.mono).foregroundStyle(StudioTheme.muted)
                #endif
            }
        }
        .disabled(studio.live.recordingActive || studio.issue != nil)
        #if os(macOS)
        .keyboardShortcut(KeyEquivalent(key))
        #endif
    }

    @ViewBuilder private var help: some View {
        SectionTitle("Open a paused example")
        Text("An example replaces the current take, filter and pins. Export any changes you want to keep first. Your last recording stays in memory.")
            .font(StudioTheme.small).foregroundStyle(StudioTheme.muted)
        LazyVGrid(columns: [GridItem(.flexible(), spacing: actionSpacing), GridItem(.flexible())], spacing: actionSpacing) {
            ForEach(Array(StudioDemo.allCases.enumerated()), id: \.offset) { index, example in
                Button {
                    studio.startDemo(example)
                    if example == .stereo {
                        photo = .photo(replay: studio.replay, time: studio.frame.time)
                    } else { dismiss() }
                } label: {
                    HStack {
                        Text(example.rawValue)
                        Spacer()
                        #if os(macOS)
                        Text("⌘\(index + 1)").font(StudioTheme.mono).foregroundStyle(StudioTheme.muted)
                        #endif
                    }
                }
                .disabled(studio.live.recordingActive)
                #if os(macOS)
                .keyboardShortcut(KeyEquivalent(Character(String(index + 1))), modifiers: [.command])
                #endif
            }
        }
        if files.timingDemoURL != nil || files.photoDemoURL != nil || files.inputDemoURL != nil {
            SectionTitle("Inspect a saved example")
            LazyVGrid(columns: [GridItem(.flexible(), spacing: actionSpacing), GridItem(.flexible())],
                      spacing: actionSpacing) {
                if files.timingDemoURL != nil {
                    labButton(.movie, title: "Solar & Lunar", icon: "film", key: "6")
                }
                if files.photoDemoURL != nil {
                    labButton(.photo, title: "Pair 121 photo", icon: "photo", key: "7")
                }
                if files.inputDemoURL != nil {
                    labButton(.inputs, title: "Motion inputs", icon: "arrow.left.and.right", key: "8")
                }
            }
            Text(labDescription)
                .font(StudioTheme.small).foregroundStyle(StudioTheme.muted).fixedSize(horizontal: false, vertical: true)
        }
        #if os(visionOS)
        if supportsMultipleWindows {
            SectionTitle("Compare side by side")
            Text("Windows share the take, playhead and probes. Each can inspect a different photo or spatial video. Opening a take replaces it in every window.")
                .font(StudioTheme.small).foregroundStyle(StudioTheme.muted).fixedSize(horizontal: false, vertical: true)
        }
        #endif
        SectionTitle("Try a controlled occlusion")
        Text("Choose Hidden stop and pause at Blind interval. The gold outline is the known reference. The cyan box is the estimate. Hold compares it with freezing the last observation, shown as a dashed white line.")
        Text("Switch to continued motion at the same instant. Both takes supplied exactly the same observations through 2.50 s. The estimator has to make the same prediction.")
        Text("Jump to Lost, then 120° return. The app hides a stale field and resets velocity and heading when tracking resumes.")
        SectionTitle("Compare delivery delays")
        Text("Choose Delivery delay. Use the 40 ms and 80 ms cues to compare position error with holding the latest report. The dashed line shows Hold. Choose Pose age from the timeline menu to see when the delay changed.")
        SectionTitle("Follow a phone")
        Text("Choose Phone lift, then Bad pose. The red outline shows a false rotation. The angle correction plot shows how much of that rotation was rejected. Choose Center error and enable Hold to see what that turn would do to the field.")
        Text("Position measures the anchor origin. Center measures the local box center where the analytic field is attached. Correction compares the display with the raw pose. Error compares it with the known synthetic pose.")
        Text("For full 3D rotation, Sustained follows consistent turns. Adaptive blends a steady pose with a motion forecast. Try each at the same instant. Angle RMS includes tracked estimates and short gaps. A lower average can still hide worse peaks. Choose a chart measure to jump to its largest plotted error.")
        SectionTitle("Inspect the scene")
        Text("Drag to orbit, pinch to zoom and use the viewfinder to reset. Select Probe, then choose two points on the violet plane. The pins stay in the local XY plane, in units of the object's longest side. Each contour joins points of equal modeled magnitude. From the outside in, the levels double from 1 to 8.")
        Text("The model is an ideal dipole along local +X. Example pair compares two points at the same radius. The axial magnitude is twice the equatorial magnitude. Particle speed is illustrative.")
        Text("On a replay, Close-up pauses and frames the current pose. Try a different filter with the camera fixed. Overview, playback or a time change restores the wider view.")
        Text("Choose Probe and Example pair during Bad pose. Pin error compares the same point on Hold and Display with the reference. When the true pose is unknown, Pin shift compares raw and displayed positions.")
        SectionTitle("Review")
        Text("Use Space to play or pause and the arrow keys to step between sensor events. Select the clock or press ⌘G to go to an exact time. Open Pose timing to step across a single update without moving the playhead.")
        Text("Choose Inspect spatial photo to compare matching details in both decoded eyes. To inspect a different moment, use Export and Inspect stereo. Select a ring to inspect its shift. Coverage shows where matching failed. Depth uses focal length, camera separation and pixel shift.")
        Text("In Probe, choose Set coordinates to place A and B on the object’s XY plane. One unit equals the longest side of the object. Its center is (0, 0).")
        Text("Open a saved HEIC to inspect its original pixels without replacing your replay. Compatible external cameras show only pixel shifts.")
        Text("Pose opacity describes how strongly the estimate is drawn. It fades as the last reliable observation ages.")
        Text("FieldAnchor movies use 30 images per second. The last image can be shorter. The clock can snap to a frame start. Since frame shows estimated center movement and rotation from that sample to the playhead, using the current filter at both times.")
        Text("Choose Frame timing (Timing beside Inspect stereo frame) to compare consecutive pictures. Changes shows absolute RGB differences at 16×. Slide between pose times without seeking. Inputs shows how far the predictor would have moved without new reports.")
        Text("With stereo decoding, Inspect stereo frame reads both views of one sample. Export renders a new frame with your current filter.")
        if #available(macOS 26, visionOS 26, *) {
            Text("Choose Freeze on a supported pair to compare the original with a reopened HEIC. Difference amplifies each channel 16×. The score uses the actual pixel change. Max detail can make the file larger.")
        Text("Open a calibrated SDR spatial MOV to compare its two views at their original presentation times. Play a muted preview, then pause to inspect the pair. Timing compares the left eye with a 30 fps lookup at the same instant. Peak jumps to the largest offset. This read-only inspector has no poses or depth model.")
            Text("For either movie, switch to Matches and choose Freeze to make a spatial photo from the selected pair. Difference magnifies the change after HEIC compression. Save HEIC writes the reviewed bytes for both eyes. Max detail may increase the file size.")
        }
    }
}
