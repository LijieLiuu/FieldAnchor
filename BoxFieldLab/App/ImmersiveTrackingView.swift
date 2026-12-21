import QuartzCore
import RealityKit
import SwiftUI

struct ImmersiveTrackingView: View {
    let studio: AppModel
    @State private var id = UUID()
    @State private var subscriptions: [EventSubscription] = []
    @Environment(\.openWindow) private var openWindow
    #if targetEnvironment(simulator)
    @Environment(\.dismissWindow) private var dismissWindow
    #endif

    var body: some View {
        #if compiler(>=6.2)
        if #available(visionOS 26.0, *) {
            scene.onWorldRecenter { phase in
                studio.recenter(phase, owner: id)
            }
        } else { scene }
        #else
        scene
        #endif
    }

    @ViewBuilder private var scene: some View {
        let renderer = studio.renderer
        let owner = id
        let needsAsset = studio.space == .open && studio.hasVisibleWindow &&
            studio.options.showField && !studio.analytic && !studio.options.showSection
        RealityView { [weak studio] content, attachments in
            guard let studio, !Task.isCancelled, studio.space == .opening || studio.space == .open else { return }
            subscriptions.forEach { $0.cancel() }
            renderer.mount(owner)
            content.add(renderer.rootEntity)
            // Keep this outside the field hierarchy. It must remain available
            // when the last window closes and tracking is suspended.
            if let recovery = attachments.entity(for: "controls") {
                recovery.position = [0, 1.38, -1.1]
                recovery.isEnabled = !studio.hasVisibleWindow
                content.add(recovery)
            }
            let handleProbe: @MainActor (FieldRenderer.ProbeInput, Entity) -> Void = { [weak studio] input, entity in
                guard let studio, Self.canEditSection(studio, owner: owner),
                      let edit = studio.renderer.probeEdit(input, on: entity, owner: owner,
                                                           options: studio.options) else { return }
                switch edit {
                case .examples: studio.placeExampleProbes()
                case .clear: studio.clearProbes()
                case let .set(index, probe): studio.setProbe(probe, at: index)
                }
                // Publish the adjusted reading before the next VoiceOver step.
                studio.updateScene()
            }
            subscriptions = [
                content.subscribe(to: SceneEvents.Update.self) { [weak studio] _ in
                    guard let studio, studio.renderer.presentation == owner else { return }
                    studio.updateScene()
                },
                content.subscribe(to: AccessibilityEvents.CustomAction.self) { handleProbe(.custom($0.key), $0.entity) },
                content.subscribe(to: AccessibilityEvents.Increment.self) { handleProbe(.increment, $0.entity) },
                content.subscribe(to: AccessibilityEvents.Decrement.self) { handleProbe(.decrement, $0.entity) }
            ]
            studio.installed()
            if let error = renderer.geometryError { studio.issue = error }
            studio.updateScene()
            #if targetEnvironment(simulator)
            if CommandLine.arguments.contains("--demo-recovery") {
                dismissWindow(id: "studio")
            }
            #endif
        } update: { _, attachments in
            attachments.entity(for: "controls")?.isEnabled = !studio.hasVisibleWindow
        } placeholder: {
            ProgressView("Preparing immersive scene")
        } attachments: {
            Attachment(id: "controls") {
                VStack(spacing: 12) {
                    Text("FieldAnchor is paused").font(.headline)
                    Button(action: reopenControls) {
                        Label("Open controls", systemImage: "macwindow")
                    }
                }
                .padding(24)
                .glassBackgroundEffect()
            }
        }
        #if targetEnvironment(simulator)
        .task(id: studio.hasVisibleWindow) {
            // Exercise the recovery action in automated simulator rehearsals.
            guard !studio.hasVisibleWindow, CommandLine.arguments.contains("--restore-controls") else { return }
            do { try await Task.sleep(for: .seconds(2)) } catch { return }
            reopenControls()
        }
        #endif
        .task(id: needsAsset) {
            guard needsAsset, renderer.presentation == owner else { return }
            studio.assetStatus = "Loading particle trace…"
            await renderer.loadPreferredFieldVisualIfNeeded(for: owner)
            guard !Task.isCancelled, renderer.presentation == owner else { return }
            studio.assetStatus = renderer.fieldVisualSourceName
        }
        .simultaneousGesture(
            SpatialTapGesture()
                .targetedToEntity(renderer.section)
                .onEnded { value in
                    guard Self.canEditSection(studio, owner: owner) else { return }
                    // Convert once to the section's unit space, including parent scale and rotation.
                    let p = value.convert(value.location3D, from: .local, to: renderer.section)
                    guard abs(p.z) <= 0.025 else { return }
                    studio.pin(FieldProbe([p.x, p.y, 0]))
                }
        )
        .onDisappear {
            subscriptions.forEach { $0.cancel() }
            subscriptions.removeAll()
            guard renderer.presentation == owner else {
                if renderer.presentation == nil && studio.space == .opening { studio.uninstalled() }
                return
            }
            renderer.unmount()
            studio.assetStatus = "Load the immersive scene to inspect the asset."
            studio.uninstalled()
        }
    }

    private static func canEditSection(_ studio: AppModel, owner: UUID) -> Bool {
        guard studio.space == .open, studio.hasVisibleWindow, studio.renderer.presentation == owner,
              studio.options.showSection, studio.renderer.section.isEnabledInHierarchy,
              studio.frame.state.trackingState == .tracked else { return false }
        let now = CACurrentMediaTime()
        let state = studio.isReplay
            ? studio.replay.sample(at: studio.movie?.time ?? studio.transport.time(at: now)).state
            : studio.live.sample(at: now, relative: false).state
        return state.trackingState == .tracked
    }

    private func reopenControls() {
        guard !studio.hasVisibleWindow, studio.space == .open || studio.space == .closing else { return }
        openWindow(id: "studio")
    }
}
