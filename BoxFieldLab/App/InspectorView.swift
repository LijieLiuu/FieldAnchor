import SwiftUI
import VideoToolbox

struct InspectorView: View {
    @Bindable var studio: AppModel
    let files: StudioFiles
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    #if os(visionOS)
    private let cueSpacing: CGFloat = 16
    #else
    private let cueSpacing: CGFloat = 7
    #endif

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                if studio.isReplay { replayControls }
                else if studio.mode == .manualScripted {
                    SectionTitle("Manual motion")
                    Text("Hide the moving box and watch its pose age. Bring it back to test reacquisition.")
                        .foregroundStyle(StudioTheme.muted)
                } else {
                    #if os(visionOS)
                    hardwareControls
                    #endif
                }
                Divider()
                Telemetry(studio: studio, files: files)
                if studio.options.showSection || !studio.options.probes.isEmpty {
                    Divider()
                    Probes(studio: studio)
                }
                Divider()
                filterControls
                Button { files.sheet = .diagnostics } label: {
                    Label("Pose & events", systemImage: "waveform.path.ecg")
                        .frame(maxWidth: .infinity)
                }.buttonStyle(StudioButton())
                #if os(visionOS)
                if studio.space == .open {
                    if studio.isReplay, let placement = studio.replayPlacement.label {
                        Text(placement + " · Measurements use the original size").font(StudioTheme.small)
                            .foregroundStyle(StudioTheme.amber)
                    }
                    Toggle("Analytic field", isOn: $studio.analytic)
                        .disabled(studio.options.showSection || !studio.options.showField)
                    Group {
                        if !studio.options.showField {
                            Text("Field hidden. Turn on Field in the preview or Pose & events.")
                        } else if studio.options.showSection {
                            Text("Probe uses the analytic field until you close the section.")
                        } else if studio.analytic {
                            Text("Modeled dipole in object space")
                        } else {
                            Text("\(studio.assetStatus)\nThe preview and exports use the analytic field.")
                        }
                    }.font(StudioTheme.small).foregroundStyle(StudioTheme.muted)
                }
                #endif
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(19)
        }
        .font(StudioTheme.body)
        .scrollIndicators(.automatic)
        .studioPanel()
    }

    private var replayControls: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                SectionTitle("Take")
                Spacer()
                Text("\(studio.replay.take.frames.count) events")
                    .font(StudioTheme.small).foregroundStyle(StudioTheme.muted)
            }
            Menu {
                ForEach(TrackingScenario.allCases) { item in
                    Button { studio.select(item, autoplay: !reduceMotion) } label: {
                        if item == studio.scenario { Label(item.label, systemImage: "checkmark") }
                        else { Text(item.label) }
                    }
                }
                if let recorded = studio.live.recording {
                    Divider()
                    Button("Last recording") { files.reviewRecording(recorded, in: studio) }
                }
            } label: {
                Text(studio.title).font(StudioTheme.body).lineLimit(1).truncationMode(.middle)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .tint(.white.opacity(0.13))
            .accessibilityLabel("Choose take")
            .accessibilityValue(studio.title)
            if let scenario = studio.scenario {
                Text(scenario.summary).font(StudioTheme.body).foregroundStyle(StudioTheme.muted)
                    .fixedSize(horizontal: false, vertical: true).lineSpacing(2)
                LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: cueSpacing) {
                    ForEach(scenario.cues, id: \.time) { cue in
                        let selected = abs(studio.frame.time - cue.time) < 0.018
                        Button {
                            studio.pause()
                            studio.seek(cue.time)
                        } label: {
                            Text(cue.title).frame(maxWidth: .infinity)
                        }.buttonStyle(StudioButton(selected: selected, compact: true))
                            .accessibilityAddTraits(selected ? .isSelected : [])
                            .accessibilityHint(String(format: "Pause at %.2f seconds", cue.time))
                    }
                }
                if let alternate = scenario.pairedScenario {
                    let stop = scenario == .hiddenStop
                    Button {
                        studio.select(alternate, preservingTime: true)
                    } label: {
                        Label(stop ? "Compare continued motion" : "Compare hidden stop", systemImage: "arrow.left.arrow.right")
                            .frame(maxWidth: .infinity)
                    }.buttonStyle(StudioButton(selected: true, compact: true))
                        .accessibilityHint("Switches the hidden motion at the same time.")
                }
            } else {
                if studio.replay.take.source == .arkit {
                    Text("Re-estimated from the first recorded pose. Initial motion may differ from the live view.")
                        .font(StudioTheme.small).foregroundStyle(StudioTheme.muted)
                }
                if let movie = studio.movie {
                    HStack {
                        Button("Reconstruction") { studio.originalVideo = false }
                            .buttonStyle(StudioButton(selected: !studio.originalVideo, compact: true))
                            .accessibilityAddTraits(studio.originalVideo ? [] : .isSelected)
                        #if os(macOS)
                        let source = movie.format == .spatial ? "Original (2D)" : "Original"
                        #else
                        let source = "Original"
                        #endif
                        Button(source) { studio.originalVideo = true }
                            .buttonStyle(StudioButton(selected: studio.originalVideo, compact: true))
                            .accessibilityAddTraits(studio.originalVideo ? .isSelected : [])
                    }
                    movieTiming(movie)
                } else {
                    Text("Local pose take. Use the timeline to examine any event.")
                        .foregroundStyle(StudioTheme.muted).fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    @available(macOS 26, visionOS 26, *)
    private static let canInspectStereo = VTIsStereoMVHEVCDecodeSupported()

    @ViewBuilder private func movieTiming(_ movie: MoviePlayback) -> some View {
        let t = MovieFrameTime(at: studio.frame.time, duration: movie.duration)
        let saved = studio.replay.take.parameters
        let original = (StabilizerPreset.matching(saved)?.label ?? "Custom")
            + (saved.turnModel.map { " · " + $0.rawValue.capitalized } ?? "")
        let codec = movie.format == .spatial ? "MV-HEVC" : "H.264"
        if movie.waitingForMedia {
            Label("Waiting for the movie. You can close it and keep the pose timeline.", systemImage: "hourglass")
                .font(StudioTheme.small).foregroundStyle(StudioTheme.amber)
                .fixedSize(horizontal: false, vertical: true)
            Button {
                guard studio.movie === movie, movie.waitingForMedia else { return }
                studio.detachMovie()
            } label: {
                Text("Continue with poses").frame(maxWidth: .infinity)
            }
            .buttonStyle(StudioButton(compact: true))
            .accessibilityHint("Close the movie and pause the reconstruction at the requested time.")
        }
        VStack(alignment: .leading, spacing: 5) {
            Text("\(codec)  ·  30 fps  ·  \(original)")
                .font(StudioTheme.small).foregroundStyle(StudioTheme.cyan)
                .accessibilityLabel("Original \(codec) at 30 frames per second, \(original) filter")
            HStack {
                Text("Frame \(t.index + 1)/\(t.count)")
                Spacer()
                Text(String(format: "%.6f s", t.poseSampleTime))
            }.accessibilityElement(children: .combine)
            HStack {
                Text(String(format: "Pose +%.3f ms", t.offsetMS))
                Spacer()
                Text(String(format: "%.6f s", t.playheadSeconds))
            }.accessibilityElement(children: .combine)
            let motion = studio.replay.motion(from: t.poseSampleTime, to: studio.frame)
            HStack {
                Text("Since frame")
                Spacer()
                Text(motion.map { String(format: "%.1f mm · %.1f°", $0.centerMM, $0.degrees) } ?? "—")
            }
            .foregroundStyle(StudioTheme.muted)
            .lineLimit(1).minimumScaleFactor(0.82)
            .help("Estimated center movement and rotation from the frame time to the playhead, using your current filter.")
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Estimated center movement and rotation since frame using current filter")
            .accessibilityValue(motion.map {
                "\(spokenMeasurement($0.centerMM, unit: "mm")), \(spokenMeasurement($0.degrees, unit: "°"))"
            } ?? "Unavailable")
            if studio.parameters != saved || studio.requestedParameters != saved {
                Text("Changing the filter affects only the reconstruction and metrics.")
                    .font(StudioTheme.small).foregroundStyle(StudioTheme.muted)
                    .fixedSize(horizontal: false, vertical: true)
                Button { studio.requestRetune(saved) } label: {
                    Text("Restore original filter").frame(maxWidth: .infinity)
                }.buttonStyle(StudioButton(compact: true))
                    .disabled(studio.requestedParameters == saved)
            }
        }.font(StudioTheme.mono)
        if #available(macOS 26, visionOS 26, *) {
            let stereo = movie.format == .spatial && Self.canInspectStereo
            HStack(spacing: 8) {
                if stereo {
                    Button {
                        guard studio.movie === movie else { return }
                        files.sheet = .inspectingMovie(studio)
                    } label: {
                        Label("Inspect stereo frame", systemImage: "viewfinder")
                            .minimumScaleFactor(0.86).frame(maxWidth: .infinity)
                    }
                    .accessibilityHint("Pauses the movie and compares the original left and right images.")
                }
                Button {
                    guard studio.movie === movie else { return }
                    files.sheet = .inspectingTiming(studio)
                } label: {
                    if stereo { Text("Timing").fixedSize() }
                    else { Label("Frame timing", systemImage: "clock").frame(maxWidth: .infinity) }
                }
                .disabled(studio.retuning)
                .help("Compare consecutive pictures with the paused pose.")
                .accessibilityLabel("Frame timing")
                .accessibilityHint("Pauses the movie and compares consecutive pictures in one view.")
            }.buttonStyle(StudioButton(compact: true))
        }
    }

    private var filterControls: some View {
        let requested = studio.requestedParameters
        let selected = StabilizerPreset.matching(requested)
        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                SectionTitle(studio.retuning ? "Updating filter…" :
                    (selected == nil ? "Custom" : "Filter") + " · " + studio.orientationLabel)
                Spacer()
                Button { files.sheet = .tuning(TuningSelection(studio)) } label: { Label("Tune", systemImage: "slider.horizontal.3") }
                    .buttonStyle(StudioButton(compact: true))
                    .disabled(studio.retuning)
            }
            HStack(spacing: 4) {
                ForEach(StabilizerPreset.allCases) { preset in
                    Button(preset.label) { studio.requestRetune(preset.response(for: studio.requestedParameters)) }
                        .buttonStyle(StudioButton(selected: selected == preset, compact: true))
                        .minimumScaleFactor(0.85)
                        .accessibilityAddTraits(selected == preset ? .isSelected : [])
                }
            }
            Text(String(format: "%.0f ms horizon   ·   %.0f mm cap   ·   %.2f s loss",
                        requested.predictionLeadTime * 1000, requested.maxPredictionStepMeters * 1000,
                        requested.temporaryLossDuration))
                .font(StudioTheme.small).foregroundStyle(StudioTheme.muted).lineLimit(1).minimumScaleFactor(0.85)
            let full3D = requested.keepsTilt(for: studio.targetKind)
            if full3D || studio.targetKind == nil || requested.turnModel != nil {
                SectionTitle("3D rotation")
                Picker("3D rotation", selection: Binding(
                    get: { studio.requestedParameters.turnModel },
                    set: { choice in
                        var settings = studio.requestedParameters
                        settings.turnModel = choice
                        studio.requestRetune(settings)
                    }
                )) {
                    Text("Standard").tag(TurnModel?.none)
                    Text("Sustained").tag(TurnModel?.some(.sustained))
                    Text("Adaptive").tag(TurnModel?.some(.adaptive))
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .help("Sustained follows consistent turns. Adaptive compares a quiet estimate with angular motion. Upright poses are unaffected.")
                .accessibilityHint("Choose how to follow turns in full 3D. Upright poses are unaffected.")
                if full3D, studio.isReplay, studio.replay.take.source == .synthetic,
                   let angle = studio.analysis.angularError.rms {
                    Text(studio.retuning ? "Recomputing angle error…" :
                         String(format: "Angle RMS  %.2f°  ·  Tracked + gaps", angle))
                        .font(StudioTheme.small).monospacedDigit().foregroundStyle(StudioTheme.muted)
                        .accessibilityLabel(studio.retuning ? "Recomputing angle error" :
                            String(format: "Root mean square angle error while tracked or predicting through gaps, %.2f degrees", angle))
                        .help("Sampled across the replay at 90 Hz, including predictions during short gaps. Lost poses are excluded.")
                        .accessibilityHint("Sampled across the replay at 90 hertz. Includes short gaps and excludes lost poses.")
                } else {
                    Text(full3D ? "Only affects full 3D turns." : "Applies when tracking a full 3D pose.")
                        .font(StudioTheme.small).foregroundStyle(StudioTheme.muted)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            if !studio.isReplay {
                Text("Changing the filter restarts tracking history and clears live probes and diagnostics.")
                    .font(StudioTheme.small).foregroundStyle(StudioTheme.muted)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let tilt = studio.ignoredTiltDegrees, tilt >= 10 {
                Text(String(format: "Upright ignores %.0f° of tilt. Open Tune to keep full 3D orientation.", tilt))
                    .foregroundStyle(StudioTheme.amber).font(StudioTheme.small)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }.disabled(studio.live.recordingActive)
    }

    #if os(visionOS)
    @ViewBuilder private var hardwareControls: some View {
        SectionTitle("Vision Pro")
        if !TrackingCoordinator.supported {
            Text("Object tracking requires a physical Vision Pro. Use Replay or Manual here.")
                .foregroundStyle(StudioTheme.amber)
        } else {
            Picker("Reference", selection: Binding(get: { studio.reference }, set: studio.chooseReference)) {
                Text("Any loaded reference").tag(TrackedObjectKind?.none)
                ForEach(TrackedObjectKind.allCases) { kind in Text(kind.label).tag(Optional(kind)) }
            }
            .disabled(studio.live.recordingActive)
            if TrackingCoordinator.highRateAvailable && studio.reference != nil {
                Toggle("Moving object", isOn: Binding(get: { studio.highRate }, set: studio.useHighRate))
                    .disabled(studio.live.recordingActive)
                Text("Higher update rates use more power and may remove a lost anchor immediately.")
                    .font(StudioTheme.small).foregroundStyle(StudioTheme.muted)
            }
            @Bindable var occlusion = studio.renderer.occlusion
            Toggle("Reference occlusion", isOn: $occlusion.enabled)
                .accessibilityHint("Use the reference mesh to hide content behind the physical object.")
            if occlusion.enabled {
                Group {
                    switch occlusion.status {
                    case .idle: Text("Waiting for a tracked object with the field visible.")
                    case .loading: Text("Loading reference geometry…")
                    case .unavailable: Text("No matching reference mesh. Occlusion is off.")
                        .foregroundStyle(StudioTheme.amber)
                    case .ready: Text("Uses the accepted ARKit pose. Pauses on loss, rejected poses and visible probes.")
                    }
                }.font(StudioTheme.small).foregroundStyle(StudioTheme.muted)
            }
            Text(studio.space == .open ? studio.provider.phase : "Enter the space to start tracking.")
            Text("World sensing · \(studio.provider.authorization)").foregroundStyle(StudioTheme.muted)
            if !studio.provider.assets.isEmpty { Text(studio.provider.assets) }
            if let warning = studio.provider.warning {
                Text(warning).font(StudioTheme.small).foregroundStyle(StudioTheme.amber)
            }
            if studio.provider.mappedClock { Text("Sensor clock aligned at first event").foregroundStyle(StudioTheme.amber) }
            if let problem = studio.provider.error {
                Text(problem).foregroundStyle(StudioTheme.amber)
                Button("Restart tracking") { studio.restartInput() }
            }
        }
        if studio.live.recordingActive {
            Text(studio.recordingLabel).monospacedDigit().foregroundStyle(StudioTheme.coral)
        } else if let take = studio.live.recording {
            Button("Review last recording") { files.reviewRecording(take, in: studio) }
                .buttonStyle(StudioButton())
        }
        if let notice = studio.live.notice { Text(notice).foregroundStyle(StudioTheme.amber) }
        Text("Hold still for the first second. Recording keeps relative poses in memory. Export to keep them. No camera frames are saved.")
            .font(StudioTheme.small).foregroundStyle(StudioTheme.muted)
    }
    #endif
}

extension ReplayAnalysis.Metric {
    /// Keep the selected measurement first, with a related value beside
    /// it. Pose age moves out of the lower row when it becomes the focus.
    func companions(hasReference: Bool) -> (second: Self, third: Self) {
        switch self {
        case .error: (.angleError, .age)
        case .centerError: (.error, .angleError)
        case .centerCorrection: (.correction, .angleCorrection)
        case .angleError: (.error, .age)
        case .correction: (hasReference ? .error : .angleCorrection, .age)
        case .angleCorrection: (hasReference ? .angleError : .correction, .centerCorrection)
        case .age: hasReference ? (.error, .angleError) : (.correction, .angleCorrection)
        }
    }
}

private struct Telemetry: View {
    let studio: AppModel
    let files: StudioFiles
    var body: some View {
        let frame = studio.frame
        let state = frame.state
        let selected: ReplayAnalysis.Metric = studio.isReplay ? studio.plotMetric : .correction
        let compare = studio.isReplay && studio.showingHold
        let point = ReplayAnalysis.Point(frame, comparingWith: compare ? studio.replay : nil)
        let other = selected.companions(hasReference: frame.reference != nil)
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                if studio.isReplay {
                    Button { files.inspectPoseTiming(in: studio) } label: {
                        Label("Pose timing", systemImage: "clock.arrow.2.circlepath")
                    }
                    .buttonStyle(StudioButton(compact: true))
                    .disabled(studio.retuning)
                    .accessibilityHint("Pause and trace the last accepted position back to its source time.")
                    #if os(macOS)
                    .help("Inspect the accepted pose and its age at this time (⌘I).")
                    #else
                    .keyboardShortcut("i", modifiers: .command)
                    #endif
                } else { SectionTitle("At playhead") }
                Spacer(minLength: 2)
                Text("Event \(frame.index + (studio.isReplay ? 1 : 0))")
                    .font(StudioTheme.mono).foregroundStyle(StudioTheme.muted).lineLimit(1).minimumScaleFactor(0.8)
            }
            HStack {
                metric(selected.rawValue, selected.value(point), selected.unit, color: StudioTheme.cyan)
                if compare {
                    metric("Hold error", selected.held(point), selected.unit)
                } else {
                    metric(other.second.rawValue, other.second.value(point), other.second.unit)
                }
            }
            HStack {
                metric(other.third.rawValue, other.third.value(point), other.third.unit,
                       color: other.third == .age && state.trackingState != .tracked ? StudioTheme.amber : .white)
                if studio.isReplay, let timing = studio.replay.take.timing {
                    let offset = studio.replay.take.frames[frame.index].deliveryOffsetUs
                    metric(timing == .aligned ? "Aligned offset" : "Event offset", offset.map { Float($0) / 1000 }, "ms")
                        .accessibilityHint("Latest event, including rejected reports. Open Pose timing for the accepted position.")
                        .help("Arrival minus source time for this event. Pose age follows the accepted update.")
                } else {
                    metric("Pose opacity", state.opacity(lossDuration: studio.parameters.temporaryLossDuration) * 100, "%")
                }
            }
        }
    }

    private func metric(_ title: String, _ value: Float?, _ unit: String, color: Color = .white) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(StudioTheme.small).foregroundStyle(StudioTheme.muted)
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                Text(value.map { String(format: (unit == "ms" || unit == "%") ? "%.0f" : "%.1f", $0) } ?? "—")
                    .font(.system(size: 24, weight: .semibold, design: .rounded)).monospacedDigit().foregroundStyle(color)
                if value != nil { Text(unit).font(StudioTheme.small).foregroundStyle(StudioTheme.muted) }
            }
        }
        .lineLimit(1).minimumScaleFactor(0.7)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(title)
        .accessibilityValue(spokenMeasurement(value, unit: unit))
    }
}

private struct Probes: View {
    let studio: AppModel
    var body: some View {
        let samples = studio.options.probes
        let owner = studio.probeOwner
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                SectionTitle("Dipole probes")
                Spacer()
                if samples.isEmpty {
                    Button("Example pair") { studio.placeExampleProbes(owner: owner) }
                        .disabled(studio.frame.state.trackingState != .tracked)
                        .buttonStyle(StudioButton(compact: true))
                        .accessibilityHint("Compare the field along and perpendicular to the axis at the same radius.")
                } else {
                    Button("Clear") { studio.clearProbes(owner: owner) }.buttonStyle(StudioButton(compact: true))
                }
            }
            Text("Modeled magnitude in relative units").font(StudioTheme.small).foregroundStyle(StudioTheme.muted)
            if studio.options.showSection && studio.frame.state.trackingState == .tracked {
                Text("Outer to inner   1  ·  2  ·  4  ·  8")
                    .font(StudioTheme.small).foregroundStyle(StudioTheme.muted)
                    .accessibilityLabel("Contour levels from outside in, 1, 2, 4, and 8")
            }
            ForEach(samples.indices, id: \.self) { index in
                let probe = samples[index]
                Text(String(format: "%@   %.3f    (%.2f, %.2f)", index == 0 ? "A" : "B",
                            probe.magnitude, probe.local.x, probe.local.y))
                    .font(StudioTheme.mono).foregroundStyle(index == 0 ? StudioTheme.amber : Color(red: 0.79, green: 0.67, blue: 1))
            }
            if samples.count == 2 {
                Text(String(format: "B − A  %+.3f    A/B  %.2f", samples[1].magnitude - samples[0].magnitude,
                            samples[0].magnitude / samples[1].magnitude))
                    .font(StudioTheme.mono)
            }
            if studio.options.showSection {
                ProbeEditor(studio: studio, owner: owner).id(owner)
            }
            if !samples.isEmpty { registration(samples) }
        }
    }

    /// The field value is local and constant. The position can still drift.
    /// Keep the comparison at the exact playhead, including between chart ticks.
    private func registration(_ samples: [FieldProbe]) -> some View {
        let frame = studio.frame
        let reference = studio.isReplay && frame.reference != nil
        let held = reference ? studio.replay.heldObservation(for: frame) : nil
        return Grid(alignment: .leading, horizontalSpacing: 13, verticalSpacing: 4) {
            GridRow {
                Text(reference ? "Pin error (mm)" : "Pin shift (mm)")
                if reference { Text("Hold") }
                Text(reference ? "Display" : "Raw to display")
            }.font(StudioTheme.small).foregroundStyle(StudioTheme.muted)
            ForEach(samples.indices, id: \.self) { index in
                let name = index == 0 ? "A" : "B"
                let probe = samples[index]
                let baseline = held.flatMap { probe.errorMM(in: frame, for: $0) }
                let value = reference ? probe.errorMM(in: frame, for: frame.state.displayWorldTransform)
                                      : probe.correctionMM(in: frame.state)
                GridRow {
                    Text(name)
                    if reference { Text(reading(baseline)) }
                    Text(reading(value)).foregroundStyle(StudioTheme.cyan)
                }
                .font(StudioTheme.mono)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(reference ? "Probe \(name) position error" : "Probe \(name) shift from raw to display")
                .accessibilityValue(reference
                    ? "Hold \(spokenMeasurement(baseline, unit: "mm")), display \(spokenMeasurement(value, unit: "mm"))"
                    : spokenMeasurement(value, unit: "mm"))
            }
        }
        .lineLimit(1).minimumScaleFactor(0.8)
        .help(reference ? "Distance from the same point on the reference pose." :
                "Distance between the reported and displayed pin positions. The true position is unknown.")
    }

    private func reading(_ value: Float?) -> String {
        value.map { String(format: "%.1f", $0) } ?? "—"
    }
}

/// Numeric placement complements ray casting when a section is edge-on,
/// and lets a keyboard or VoiceOver user reproduce the same measurement.
private struct ProbeEditor: View {
    let studio: AppModel
    let owner: UUID
    @State private var expanded = false
    @State private var slot = 0
    @State private var x = ""
    @State private var y = ""

    private var pins: [FieldProbe] { studio.options.probes }
    private var candidate: FieldProbe? { FieldProbe(x: x, y: y) }

    var body: some View {
        DisclosureGroup("Set coordinates", isExpanded: $expanded) {
            VStack(alignment: .leading, spacing: 10) {
                Text("XY from center in object lengths. Radius 0.1 to 1.45.")
                    .font(StudioTheme.small).foregroundStyle(StudioTheme.muted)
                    .fixedSize(horizontal: false, vertical: true)
                if !pins.isEmpty {
                    HStack {
                        ForEach(0...1, id: \.self) { index in
                            Button { slot = index } label: {
                                Text(index == 0 ? "Probe A" : "Probe B").frame(maxWidth: .infinity)
                            }
                            .buttonStyle(StudioButton(selected: slot == index, compact: true))
                            .accessibilityAddTraits(slot == index ? .isSelected : [])
                        }
                    }
                }
                HStack {
                    coordinate("X", value: $x)
                    coordinate("Y", value: $y)
                }
                let tracked = studio.frame.state.trackingState == .tracked
                Group {
                    if !tracked {
                        Text("Waiting for a tracked pose")
                    } else if let candidate {
                        Text(String(format: "Magnitude   %.3f", candidate.magnitude))
                    } else {
                        Text("Enter a point inside the allowed radius.")
                    }
                }.font(StudioTheme.small).foregroundStyle(tracked && candidate != nil ? StudioTheme.muted : StudioTheme.amber)
                Button {
                    guard let candidate, studio.setProbe(candidate, at: slot, owner: owner) else { return }
                    expanded = false
                } label: {
                    Text(slot == 0 ? "Set probe A" : "Set probe B").frame(maxWidth: .infinity)
                }.buttonStyle(StudioButton(prominent: true, compact: true))
                    .disabled(!tracked || candidate == nil || slot > pins.count)
            }.padding(.top, 8)
        }
        .font(StudioTheme.body)
        .onChange(of: expanded) { _, open in
            if open { load(slot: pins.count == 1 ? 1 : 0) }
        }
        .onChange(of: slot) { _, value in load(slot: value) }
        .onChange(of: pins) { _, _ in expanded = false }
    }

    private func coordinate(_ label: String, value: Binding<String>) -> some View {
        HStack(spacing: 4) {
            Text(label).accessibilityHidden(true)
            TextField(label, text: value)
                .textFieldStyle(.roundedBorder).font(StudioTheme.mono)
                .accessibilityLabel("Probe \(slot == 0 ? "A" : "B") \(label) coordinate")
        }
    }

    private func load(slot index: Int) {
        slot = index
        let point: SIMD3<Float> = pins.indices.contains(index) ? pins[index].local :
            (index == 0 ? [0.8, 0, 0] : [0, 0.8, 0])
        x = String(point.x)
        y = String(point.y)
    }
}
