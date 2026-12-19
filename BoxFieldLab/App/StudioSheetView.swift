import SwiftUI
import VideoToolbox

struct StudioSheetView: View {
    @Bindable var studio: AppModel
    let section: StudioSheet
    var owner: StudioFiles?
    private var files: StudioFiles { owner ?? studio.files }
    @Environment(\.dismiss) private var dismiss
    @State private var draft = StabilizerParameters.defaults
    @State private var evaluatedScenario: TrackingScenario = .hiddenStop

    private var title: String {
        switch section {
        case .tuning: "Tune the estimator"
        case .evaluation: "Evaluation"
        case .diagnostics: "Pose & events"
        case .export: "Export replay"
        case .help: "A guide to FieldAnchor"
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack {
                Text(title).font(.title2.bold())
                Spacer()
                Button(section == .tuning ? "Cancel" : "Done") { dismiss() }
                    .buttonStyle(StudioButton()).keyboardShortcut(.cancelAction)
                if section == .tuning {
                    Button("Apply") { studio.apply(draft); dismiss() }
                        .buttonStyle(StudioButton(prominent: true)).disabled(!draft.isValid)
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
                    case .export: exports
                    case .help: help
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 4).padding(.bottom, 12)
            }
        }
        .onAppear {
            draft = studio.parameters
            evaluatedScenario = studio.scenario ?? .hiddenStop
            if section == .evaluation && studio.results.isEmpty { studio.evaluate() }
        }
        .font(StudioTheme.body).buttonStyle(StudioButton())
        .padding(25).frame(width: 685, height: 584)
        .background(StudioTheme.dark)
        .tint(StudioTheme.cyan)
        .foregroundStyle(.white)
        .preferredColorScheme(.dark)
    }

    @ViewBuilder private var tuning: some View {
        Text("Tune gains at a nominal 30 Hz. Applying changes rebuilds the replay from its original sensor events.")
            .foregroundStyle(StudioTheme.muted)
        HStack {
            ForEach(StabilizerPreset.allCases) { preset in
                Button(preset.label) { draft = preset.parameters }
                    .buttonStyle(StudioButton(selected: draft == preset.parameters))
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
        control("Correction cap", $draft.maxPredictionStepMeters, 0...0.2, scale: 1000, unit: "mm")
        SectionTitle("Rotation and loss")
        Toggle("Full 3D orientation for all objects", isOn: $draft.fullOrientation)
        Text("Phones always retain tilt. Upright mode rejects brief heading flips on symmetric objects.")
            .font(StudioTheme.small).foregroundStyle(StudioTheme.muted)
        control("Rotation gain", $draft.yawLerpFactor, 0.01...1)
        control("Flip threshold", $draft.yawFlipThresholdRadians, 0.1...Float.pi, scale: 180 / .pi, unit: "°")
            .disabled(draft.fullOrientation)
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
        Text("\(TrackingScenario.allCases.count) synthetic takes, \(StabilizerPreset.allCases.count) presets, 30 Hz observations and a 90 Hz display clock. Select a row to inspect the replay.")
            .foregroundStyle(StudioTheme.muted).fixedSize(horizontal: false, vertical: true)
        Picker("Scenario", selection: $evaluatedScenario) {
            ForEach(TrackingScenario.allCases) { item in Text(item.label).tag(item) }
        }
        let rows = results.filter { $0.scenario == evaluatedScenario }
        Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 14) {
            GridRow {
                Text("Preset")
                Text("RMS")
                Text("P95")
                Text("Gap RMS")
                Text("Lost")
                Text("Flips")
                Text("Checks")
            }.font(StudioTheme.small).foregroundStyle(StudioTheme.muted)
            ForEach(rows) { row in
                let a = row.analysis
                GridRow {
                    Button(row.preset.label) {
                        studio.select(row.scenario)
                        studio.apply(row.preset.parameters)
                        studio.pause()
                        studio.seek(row.scenario.cues.first?.time ?? 0)
                        dismiss()
                    }.buttonStyle(StudioButton(compact: true))
                    Text(number(a.observedError.rms))
                    Text(number(a.observedError.p95))
                    Text(number(a.gapError.rms))
                    Text(String(format: "%.2f s", a.lostSeconds))
                    Text("\(a.yawRejects)")
                    Text(row.issues.isEmpty ? "Pass" : "Review")
                        .foregroundStyle(row.issues.isEmpty ? StudioTheme.cyan : StudioTheme.amber)
                }.font(StudioTheme.mono)
            }
        }
        if let lowest = rows.min(by: { ($0.analysis.observedError.rms ?? .infinity) < ($1.analysis.observedError.rms ?? .infinity) }) {
            Text("\(lowest.preset.label) has the lowest tracked RMS on this take. Compare gap error and time without a pose before choosing a preset.")
        }
        ForEach(rows.filter { !$0.issues.isEmpty }) { row in
            Text("\(row.preset.label) · \(row.issues.joined(separator: ", "))").foregroundStyle(StudioTheme.amber)
        }
        Text("RMS and P95 are tracked position error in millimeters. Gap RMS covers temporary loss. Lost poses are excluded from error and counted in seconds. A pass checks tracked P95 ≤ 15 mm, final tracking and scenario-specific recovery behavior.")
            .font(StudioTheme.small).foregroundStyle(StudioTheme.muted).fixedSize(horizontal: false, vertical: true)
        if studio.isReplay {
            Divider()
            SectionTitle("Current take · \(studio.title)")
            Text("\(studio.analysis.gaps) gaps    \(studio.analysis.lostCount) losses    \(studio.analysis.outliers) jumps rejected    \(studio.analysis.yawRejects) flips rejected")
            Text("Mean correction \(number(studio.analysis.correction.mean)) mm   ·   Peak \(number(studio.analysis.correction.peak)) mm   ·   Peak yaw \(number(studio.analysis.yawCorrection.peak))°")
        }
    }

    private func number(_ value: Float?) -> String {
        value.map { String(format: "%.2f", $0) } ?? "—"
    }

    @ViewBuilder private var diagnostics: some View {
        let state = studio.frame.state
        SectionTitle("Pose in meters")
        if state.hasPose {
            Text("Last raw    \(state.rawWorldTransform.translation.formattedVector)    \(number(radiansToDegrees(state.rawWorldTransform.yawRadians)))°")
            Text("Display     \(state.displayWorldTransform.translation.formattedVector)    \(number(radiansToDegrees(state.displayWorldTransform.yawRadians)))°")
            Text("Correction   \(number(state.correctionMM)) mm   ·   \(number(state.yawCorrectionDegrees))° yaw")
        } else { Text("No usable display pose at this instant.") }
        Text("The window shows the replay stage or a relative preview of live object motion. Immersive live content uses the ARKit world pose.")
            .font(StudioTheme.small).foregroundStyle(StudioTheme.muted)
        Toggle("Show field", isOn: $studio.options.showField)
        #if os(visionOS)
        SectionTitle("Immersive diagnostics")
        Grid(alignment: .leading, horizontalSpacing: 34, verticalSpacing: 8) {
            GridRow {
                Toggle("Raw axes", isOn: $studio.debug.showRawAnchorGizmo)
                Toggle("Display axes", isOn: $studio.debug.showDisplayAnchorGizmo)
            }
            GridRow {
                Toggle("Raw ghost", isOn: $studio.debug.showRawPoseGhost)
                Toggle("Display ghost", isOn: $studio.debug.showDisplayPoseGhost)
            }
            GridRow {
                Toggle("Raw trail", isOn: $studio.debug.showRawTrail)
                Toggle("Display trail", isOn: $studio.debug.showDisplayTrail)
            }
            GridRow {
                Toggle("Mount", isOn: $studio.debug.showFieldMountMarker)
                Toggle("Offset", isOn: $studio.debug.showAttachmentOffsetMarker)
            }
            Toggle("Bounding box", isOn: $studio.debug.showBoundingBox)
        }
        #endif
        Divider()
        if !studio.isReplay {
            let metrics = studio.metrics
            SectionTitle("Last 8 seconds · \(metrics.sampleCount) display samples")
            Text("Accepted \(number(metrics.sourceHz)) Hz     P95 age \(number(metrics.ageP95MS)) ms")
            Text("Mean correction \(number(metrics.meanCorrectionMM)) mm    Peak \(number(metrics.peakCorrectionMM)) mm")
            Text("Peak orientation \(number(metrics.peakAngleDegrees))°    Peak yaw \(number(metrics.peakYawDegrees))°")
            Text("\(metrics.gapCount) gaps    \(metrics.lossCount) losses    \(metrics.jumpRejects) jumps    \(metrics.yawRejects) flips rejected")
            Text("Rate uses the last two seconds of uninterrupted input. Age measures time since an accepted pose at each display sample.")
                .font(StudioTheme.small).foregroundStyle(StudioTheme.muted)
            ForEach(metrics.transitions.reversed()) { event in
                Text(String(format: "%.2f s ago    %@ → %@", max(0, studio.frame.time - event.time),
                            event.from.label, event.to.label))
            }
            Divider()
        }
        SectionTitle("Events")
        if studio.isReplay {
            LazyVStack(alignment: .leading, spacing: 8) {
            ForEach(studio.analysis.markers) { marker in
                Button {
                    studio.pause()
                    studio.seek(marker.time)
                    dismiss()
                } label: {
                    HStack {
                        Text(String(format: "%.3f s", marker.time)).monospacedDigit()
                        Text(marker.title)
                        Spacer()
                        Image(systemName: "play.circle")
                    }.frame(maxWidth: .infinity)
                }
            }
            }
        } else {
            ForEach(studio.live.log.reversed()) { entry in
                Text(String(format: "%.3f s ago    %@", max(0, studio.frame.time - entry.time), entry.decision.rawValue))
            }
        }
    }

    @ViewBuilder private var exports: some View {
        let replay = studio.replay
        Text("\(studio.title)   ·   \(studio.source)   ·   \(replay.take.frames.count) events").font(.headline)
        Text("JSON and movies include the relative object motion and current filter settings. Movies use the default camera and modeled field. The inspector and probe pins remain private to this session.")
            .foregroundStyle(StudioTheme.muted).fixedSize(horizontal: false, vertical: true)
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
        SectionTitle("QuickTime")
        if #available(macOS 26.0, visionOS 26.0, *) {
            Text("Render 1280 × 720 at 30 fps. Open the exported .mov here to replay the embedded take against the encoded frames.")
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

    @ViewBuilder private var help: some View {
        SectionTitle("Try a controlled occlusion")
        Text("Choose Hidden stop and pause at Blind interval. The gold outline is the known reference. The cyan box estimates where the object should be.")
        Text("Switch to continued motion at the same instant. Both takes supplied exactly the same observations through 2.50 s. The estimator has to make the same prediction.")
        Text("Jump to Lost, then 120° return. The app hides a stale field and resets velocity and heading when tracking resumes.")
        SectionTitle("Inspect the scene")
        Text("Drag to orbit, pinch to zoom and use the viewfinder to reset. Select Probe, then choose two points on the violet plane. The pins stay in the local XY plane, in units of the object's longest side.")
        Text("The curves follow an ideal dipole along local +X. Particle speed is illustrative. Probe readings use the analytic model, independent of the bundled particle asset.")
        SectionTitle("Review")
        Text("Use Space to play or pause and the arrow keys to step between sensor events. Open a FieldAnchor movie to compare its original frames with a different filter.")
        Button("Start at the blind interval") {
            studio.select(.hiddenStop)
            studio.pause()
            studio.seek(2.5)
            dismiss()
        }.buttonStyle(StudioButton(prominent: true))
            .disabled(studio.live.recordingActive)
    }
}
