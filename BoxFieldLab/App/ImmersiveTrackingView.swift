import QuartzCore
import RealityKit
import SwiftUI

struct ImmersiveTrackingView: View {
    let studio: AppModel
    @State private var id = UUID()
    @State private var updates: EventSubscription?

    var body: some View {
        let renderer = studio.renderer
        let owner = id
        let needsAsset = studio.space == .open && studio.options.showField && !studio.analytic && !studio.options.showSection
        RealityView { [weak studio] content in
            guard let studio, !Task.isCancelled, studio.space == .opening || studio.space == .open else { return }
            updates?.cancel()
            renderer.mount(owner)
            content.add(renderer.rootEntity)
            updates = content.subscribe(to: SceneEvents.Update.self) { [weak studio] _ in
                guard let studio, studio.renderer.presentation == owner else { return }
                studio.updateScene()
            }
            studio.installed()
            if let error = renderer.geometryError { studio.issue = error }
            studio.updateScene()
        } placeholder: {
            ProgressView("Preparing immersive scene")
        }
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
                    guard studio.space == .open, renderer.presentation == owner,
                          studio.options.showSection, renderer.section.isEnabledInHierarchy else { return }
                    // Convert once to the section's unit space, including parent scale and rotation.
                    let p = value.convert(value.location3D, from: .local, to: renderer.section)
                    guard abs(p.z) <= 0.025 else { return }
                    let now = CACurrentMediaTime()
                    let state = studio.isReplay
                        ? studio.replay.sample(at: studio.movie?.time ?? studio.transport.time(at: now)).state
                        : studio.live.sample(at: now, relative: false).state
                    guard state.trackingState == .tracked else { return }
                    studio.pin(FieldProbe([p.x, p.y, 0]))
                }
        )
        .onDisappear {
            updates?.cancel()
            updates = nil
            guard renderer.presentation == owner else { return }
            renderer.unmount()
            studio.assetStatus = "Load the immersive scene to inspect the asset."
            studio.uninstalled()
        }
    }
}
