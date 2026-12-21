import QuartzCore
import RealityKit
import SwiftUI

struct ImmersiveTrackingView: View {
    let studio: AppModel
    @State private var id = UUID()
    @State private var opening: AppModel.Presentation = .closed
    @State private var subscriptions: [EventSubscription] = []
    @Environment(\.openWindow) private var openWindow
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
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
        let probeOwner = studio.probeOwner
        let needsAsset = studio.space == .open && studio.hasVisibleWindow &&
            studio.options.showField && !studio.analytic && !studio.options.showSection
        RealityView { [weak studio] content, attachments in
            guard let studio, !Task.isCancelled, studio.space.isOpening || studio.space == .open else { return }
            subscriptions.forEach { $0.cancel() }
            renderer.mount(owner)
            renderer.reduceMotion = reduceMotion
            content.add(renderer.rootEntity)
            Self.placeRecovery(in: &content, controls: attachments.entity(for: "controls"),
                               needed: !studio.hasVisibleWindow)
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
        } update: { content, attachments in
            guard renderer.presentation == owner else { return }
            renderer.reduceMotion = reduceMotion
            Self.placeRecovery(in: &content, controls: attachments.entity(for: "controls"),
                               needed: !studio.hasVisibleWindow)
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
                    guard probeOwner == studio.probeOwner, value.entity === renderer.section,
                          Self.canEditSection(studio, owner: owner) else { return }
                    // Convert once to the section's unit space, including parent scale and rotation.
                    let p = value.convert(value.location3D, from: .local, to: renderer.section)
                    guard abs(p.z) <= 0.025 else { return }
                    studio.pin(FieldProbe([p.x, p.y, 0]), owner: probeOwner)
                }
        )
        .onAppear { opening = studio.space }
        .onDisappear {
            subscriptions.forEach { $0.cancel() }
            subscriptions.removeAll()
            guard renderer.presentation == owner else {
                if renderer.presentation == nil && opening.isOpening && studio.space == opening {
                    studio.uninstalled()
                }
                return
            }
            renderer.unmount()
            studio.assetStatus = "Load the immersive scene to inspect the asset."
            studio.uninstalled()
        }
    }

    /// Place once in the direction the person faces when the last window closes.
    /// Never attach recovery to the tracked field, which is suspended here.
    /// Remove the anchor on return so a later loss gets a new placement.
    private static func placeRecovery(in content: inout RealityViewContent, controls: Entity?, needed: Bool) {
        guard let controls else { return }
        if let anchor = controls.parent as? AnchorEntity {
            if !needed {
                controls.removeFromParent()
                content.remove(anchor)
            }
        } else if needed {
            let anchor = AnchorEntity(.head, trackingMode: .once)
            controls.position = [0, -0.08, -1.1]
            anchor.addChild(controls)
            content.add(anchor)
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
