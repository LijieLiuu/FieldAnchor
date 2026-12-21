#if os(visionOS)
import Accessibility
import RealityKit
import SwiftUI

/// Present spatial movies with the system's stereo treatment, in the same
/// window as the pose inspector. The original AVPlayer remains the only clock.
struct MoviePortal: View {
    let movie: MoviePlayback
    let onSystemPause: @MainActor () -> Void
    @Environment(\.scenePhase) private var phase
    @State private var owner = UUID()
    @State private var visible = false
    @State private var surface = Entity()
    @State private var observers: [EventSubscription] = []
    @State private var status = "Loading video"
    @State private var screen = SIMD2<Float>(16.0 / 9.0, 1)

    var body: some View {
        ZStack {
            if movie.portalOwner == owner {
                portal
            } else if movie.portalOwner != nil {
                ContentUnavailableView("Original open in another window", systemImage: "macwindow.on.rectangle",
                    description: Text("The controls are shared. Close the other window to show the spatial video here."))
            } else { ProgressView() }
        }
        .onAppear { visible = true; updateOwnership() }
        .onChange(of: movie.portalOwner) { _, value in
            if value == nil { updateOwnership() }
        }
        .onChange(of: phase) { _, _ in updateOwnership() }
        .onDisappear { visible = false; updateOwnership() }
    }

    private func updateOwnership() {
        if visible && phase != .background {
            movie.claimPortal(owner)
        } else {
            // Detach before allowing a second inspector to claim this player.
            // A backgrounded window may never receive onDisappear.
            for token in observers { token.cancel() }
            observers.removeAll()
            surface.components.remove(VideoPlayerComponent.self)
            surface.removeFromParent()
            movie.releasePortal(owner)
            // A queued callback from this presentation must also be stale
            // if this same window becomes the next owner.
            owner = UUID()
        }
    }

    private var portal: some View {
        GeometryReader3D { proxy in
            RealityView { content in
                guard !Task.isCancelled, movie.portalOwner == owner else { return }
                var video = VideoPlayerComponent(avPlayer: movie.player)
                video.desiredImmersiveViewingMode = .portal
                video.desiredViewingMode = .stereo
                if #available(visionOS 26.0, *) { video.desiredSpatialVideoMode = .spatial }
                observers.append(content.subscribe(to: VideoPlayerEvents.VideoSizeDidChange.self, on: surface) { event in
                    let dimensions = event.screenMeshSize
                    if dimensions.x > 0 && dimensions.y > 0 && dimensions.x.isFinite && dimensions.y.isFinite {
                        screen = dimensions
                    }
                })
                observers.append(content.subscribe(to: VideoPlayerEvents.ViewingModeDidChange.self, on: surface) { _ in
                    refresh()
                })
                if #available(visionOS 26.0, *) {
                    observers.append(content.subscribe(to: VideoPlayerEvents.VideoComfortMitigationDidOccur.self,
                                                       on: surface) { [owner] event in
                        guard surface.scene != nil else { return }
                        let notice: MoviePlayback.ComfortNotice?
                        switch event.comfortMitigation {
                        case .pause: notice = .paused
                        case .reduceImmersion: notice = .reducedImmersion
                        case .play: notice = nil
                        @unknown default: return
                        }
                        movie.reportComfort(notice, from: owner, onPause: onSystemPause)
                    })
                    observers.append(content.subscribe(to: VideoPlayerEvents.RenderingStatusDidChange.self, on: surface) { _ in
                        refresh()
                    })
                    observers.append(content.subscribe(to: VideoPlayerEvents.SpatialVideoModeDidChange.self, on: surface) { _ in
                        refresh()
                    })
                }
                surface.components.set(video)
                let initial = content.convert(proxy.frame(in: .local), from: .local, to: .scene)
                fit(in: initial)
                content.add(surface)
                refresh()
            } update: { content in
                let box = content.convert(proxy.frame(in: .local), from: .local, to: .scene)
                fit(in: box)
            }
        }
        .overlay(alignment: .topLeading) {
            Text(status).font(StudioTheme.small).padding(.horizontal, 12).padding(.vertical, 7)
                .background(.black.opacity(0.65), in: .capsule).padding(14)
                .accessibilityLabel("System playback mode")
                .accessibilityValue(status)
                .offset(z: 10)
        }
        .overlay(alignment: .bottom) {
            if let notice = movie.comfortNotice {
                Text(notice.rawValue).font(StudioTheme.body)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 16).padding(.vertical, 10)
                    .background(.black.opacity(0.85), in: .rect(cornerRadius: 14))
                    .padding(14).offset(z: 10)
            }
        }
        .onChange(of: movie.comfortNotice) { _, notice in
            if let notice, movie.portalOwner == owner {
                AccessibilityNotification.Announcement(notice.rawValue).post()
            }
        }
    }

    private func fit(in box: BoundingBox) {
        let extent = box.extents
        let scale = min(extent.x / screen.x, extent.y / screen.y)
        if scale.isFinite && scale > 0 {
            surface.scale = SIMD3(repeating: scale)
            // RealityView centers its own local origin. Applying the window's
            // scene-space offset again would crop the top and left of the video.
            surface.position = [0, 0, 0.001]
        }
    }

    private func refresh() {
        guard let video = surface.components[VideoPlayerComponent.self] else { return }
        let size = video.playerScreenSize
        if size.x > 0 && size.y > 0 && size.x.isFinite && size.y.isFinite { screen = size }
        if #available(visionOS 26.0, *), video.currentRenderingStatus == .loading {
            status = "Loading video"
        } else if video.viewingMode == .stereo {
            if #available(visionOS 26.0, *), video.spatialVideoMode == .spatial { status = "Spatial video" }
            else { status = "Stereo video" }
        } else if video.viewingMode == .mono { status = "Mono preview" }
        else { status = "Preparing video" }
    }
}
#endif
