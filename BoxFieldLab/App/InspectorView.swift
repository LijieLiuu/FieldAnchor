import SwiftUI
import simd

struct InspectorView: View {
    @Bindable var studio: AppModel
    @Binding var sheet: StudioSheet?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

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
                Telemetry(studio: studio)
                if studio.options.showSection || !studio.options.probes.isEmpty {
                    Divider()
                    Probes(studio: studio)
                }
                Divider()
                filterControls
                Button { sheet = .diagnostics } label: {
                    Label("Pose & events", systemImage: "waveform.path.ecg")
                        .frame(maxWidth: .infinity)
                }.buttonStyle(StudioButton())
                #if os(visionOS)
                if studio.space == .open {
                    if studio.isReplay, let placement = studio.replayPlacement.label {
                        Text(placement + " · Measurements use the original size").font(StudioTheme.small)
                            .foregroundStyle(StudioTheme.amber)
                    }
                    Toggle("Analytic field", isOn: $studio.analytic).disabled(studio.options.showSection)
                    Text(studio.analytic || studio.options.showSection ? "Modeled dipole in object space" : studio.assetStatus)
                        .font(StudioTheme.small).foregroundStyle(StudioTheme.muted)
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
                    Button("Last recording") { studio.install(PreparedReplay(recorded), name: "Last recording") }
                }
            } label: {
                Text(studio.title).font(StudioTheme.body).lineLimit(1).truncationMode(.middle)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .tint(.white.opacity(0.13))
            .accessibilityLabel("Choose take")
            if let scenario = studio.scenario {
                Text(scenario.summary).font(StudioTheme.body).foregroundStyle(StudioTheme.muted)
                    .fixedSize(horizontal: false, vertical: true).lineSpacing(2)
                LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 7) {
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
                        Button("Original") { studio.originalVideo = true }
                            .buttonStyle(StudioButton(selected: studio.originalVideo, compact: true))
                            .accessibilityAddTraits(studio.originalVideo ? .isSelected : [])
                    }
                    Text(movie.format == .standard ? "H.264  ·  AVPlayer clock" : "Spatial MV-HEVC  ·  AVPlayer clock")
                        .foregroundStyle(StudioTheme.cyan).font(StudioTheme.small)
                    Text(studio.originalVideo ? "Original at 30 fps. Metrics use the current filter at the exact playhead time." :
                            "AVPlayer drives the timeline. The inset shows the original movie as you adjust the filter.")
                        .foregroundStyle(StudioTheme.muted).fixedSize(horizontal: false, vertical: true)
                } else {
                    Text("Local pose take. Use the timeline to examine any event.")
                        .foregroundStyle(StudioTheme.muted).fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    private var filterControls: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                SectionTitle(studio.preset == nil ? "Custom filter" : "Filter")
                Spacer()
                Button { sheet = .tuning } label: { Label("Tune", systemImage: "slider.horizontal.3") }
                    .buttonStyle(StudioButton(compact: true))
            }
            HStack(spacing: 4) {
                ForEach(StabilizerPreset.allCases) { preset in
                    Button(preset.label) { studio.apply(preset.parameters) }
                        .buttonStyle(StudioButton(selected: studio.preset == preset, compact: true))
                        .minimumScaleFactor(0.85)
                        .accessibilityAddTraits(studio.preset == preset ? .isSelected : [])
                }
            }
            Text(String(format: "%.0f ms horizon   ·   %.0f mm cap   ·   %.2f s loss",
                        studio.parameters.predictionLeadTime * 1000, studio.parameters.maxPredictionStepMeters * 1000,
                        studio.parameters.temporaryLossDuration))
                .font(StudioTheme.small).foregroundStyle(StudioTheme.muted).lineLimit(1).minimumScaleFactor(0.85)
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
            if let recorder = studio.live.recorder {
                Text(String(format: "Recording   %.1f / 60 s", max(0, studio.frame.time - recorder.start)))
                    .monospacedDigit().foregroundStyle(StudioTheme.coral)
            } else { Text("Waiting for the next pose…") }
        } else if let take = studio.live.recording {
            Button("Review last recording") { studio.install(PreparedReplay(take), name: "Last recording") }
                .buttonStyle(StudioButton())
        }
        if let notice = studio.live.notice { Text(notice).foregroundStyle(StudioTheme.amber) }
        Text("Hold still for the first second. Recording keeps relative poses in memory. Export to keep them. No camera frames are saved.")
            .font(StudioTheme.small).foregroundStyle(StudioTheme.muted)
    }
    #endif
}

private struct Telemetry: View {
    let studio: AppModel
    var body: some View {
        let frame = studio.frame
        let state = frame.state
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                SectionTitle("At playhead")
                Spacer()
                Text("Event \(frame.index + (studio.isReplay ? 1 : 0))")
                    .font(StudioTheme.mono).foregroundStyle(StudioTheme.muted)
            }
            HStack {
                if let reference = frame.reference {
                    if studio.plotMetric == .angleCorrection {
                        metric("Angle correction", state.angleCorrectionDegrees, "°", color: StudioTheme.cyan)
                        metric("Angle error", frame.angularErrorDegrees, "°")
                    } else if studio.showingHold {
                        let held = studio.replay.heldObservation(for: frame)
                        if studio.plotMetric == .angleError {
                            metric("Angle error", frame.angularErrorDegrees, "°", color: StudioTheme.cyan)
                            let angle = held.map { radiansToDegrees(angularDistance(simd_quatf($0), simd_quatf(reference))) }
                            metric("Hold error", angle, "°")
                        } else {
                            metric("Position error", frame.positionErrorMM, "mm", color: StudioTheme.cyan)
                            let error = held.map { simd_distance($0.translation, reference.translation) * 1000 }
                            metric("Hold error", error, "mm")
                        }
                    } else {
                        metric("Position error", frame.positionErrorMM, "mm", color: StudioTheme.cyan)
                        metric("Angle error", frame.angularErrorDegrees, "°")
                    }
                } else {
                    metric("Correction", state.correctionMM, "mm", color: StudioTheme.cyan)
                    metric("Angle correction", state.angleCorrectionDegrees, "°")
                }
            }
            HStack {
                metric("Pose age", frame.age.map { Float($0 * 1000) }, "ms",
                       color: state.trackingState == .tracked ? .white : StudioTheme.amber)
                if studio.isReplay, let timing = studio.replay.take.timing {
                    let offset = studio.replay.take.frames[frame.index].deliveryOffsetUs
                    metric(timing == .aligned ? "Aligned offset" : "Update to app", offset.map { Float($0) / 1000 }, "ms")
                } else {
                    metric("Visibility", state.opacity(lossDuration: studio.parameters.temporaryLossDuration) * 100, "%")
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
        .accessibilityElement(children: .combine)
    }
}

private struct Probes: View {
    let studio: AppModel
    var body: some View {
        let samples = studio.options.probes
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                SectionTitle("Dipole probes")
                Spacer()
                if samples.isEmpty {
                    Button("Example pair") { studio.placeExampleProbes() }
                        .disabled(studio.frame.state.trackingState != .tracked)
                        .buttonStyle(StudioButton(compact: true))
                        .accessibilityHint("Compare the field along and perpendicular to the axis at the same radius.")
                } else {
                    Button("Clear") { studio.clearProbes() }.buttonStyle(StudioButton(compact: true))
                }
            }
            Text("Modeled magnitude in relative units").font(StudioTheme.small).foregroundStyle(StudioTheme.muted)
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
        }
    }
}
