import AVFoundation
import SwiftUI

struct StageView: View {
    @Bindable var studio: AppModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var initial: StageCamera?
    @State private var magnification: Float?

    var body: some View {
        if studio.originalVideo, studio.isReplay, let movie = studio.movie {
            GeometryReader { proxy in
                let bounds = proxy.size
                let width = min(bounds.width, bounds.height * 16 / 9)
                ZStack {
                    Color.clear
                    Group {
                    #if os(visionOS)
                    if movie.format == .spatial {
                        MoviePortal(movie: movie) {
                            if studio.movie === movie { studio.pause() }
                        }.id(ObjectIdentifier(movie))
                    } else {
                        PlayerSurface(player: movie.player)
                    }
                    #else
                    PlayerSurface(player: movie.player)
                    #endif
                    }
                    .frame(width: width, height: width * 9 / 16)
                    #if os(visionOS)
                    .offset(z: 2)
                    #endif
                    .opacity(movie.target == nil ? 1 : 0)
                    .accessibilityLabel("Original movie")
                    if movie.target != nil { ProgressView() }
                }
                .frame(width: bounds.width, height: bounds.height)
            }
            .frame(minHeight: 290)
            .clipShape(RoundedRectangle(cornerRadius: 22))
            .overlay(RoundedRectangle(cornerRadius: 22).strokeBorder(StudioTheme.stroke))
        } else { preview }
    }

    private var preview: some View {
        let frame = studio.frame
        let camera = studio.camera
        let parameters = studio.parameters
        // Apply the accessibility preference to the viewport only. Saved
        // media stays reproducible regardless of the viewing device.
        var options = studio.options
        options.showParticles = !reduceMotion
        return GeometryReader { proxy in
            ZStack {
                ReconstructionCanvas(camera: camera, frame: frame, parameters: parameters, options: options)
                    .contentShape(.rect)
                    .gesture(orbit)
                    .simultaneousGesture(magnify)
                    .simultaneousGesture(SpatialTapGesture().onEnded { event in
                        guard options.showSection else { return }
                        let projection = camera.projection(in: proxy.size)
                        studio.pin(FieldProbe(point: event.location, projection: projection, state: frame.state))
                    })
                    .accessibilityLabel("Tracking preview")
                    .accessibilityValue("\(frame.state.trackingState.label), \(studio.targetLabel)")
                    .accessibilityHint("Drag to rotate. Pinch to zoom.")
                    .accessibilityAction(named: "Rotate left") { studio.camera.azimuth -= .pi / 12 }
                    .accessibilityAction(named: "Rotate right") { studio.camera.azimuth += .pi / 12 }
                    .accessibilityAction(named: "Tilt up") { studio.camera.elevation = min(1.35, camera.elevation + 0.2) }
                    .accessibilityAction(named: "Tilt down") { studio.camera.elevation = max(-1.2, camera.elevation - 0.2) }
                    .accessibilityAction(named: "Zoom in") { studio.camera.zoom = min(1.85, camera.zoom * 1.2) }
                    .accessibilityAction(named: "Zoom out") { studio.camera.zoom = max(0.5, camera.zoom / 1.2) }
                    .accessibilityAction(named: "Reset camera") { studio.resetView() }
                if frame.state.trackingState == .notSeen {
                    ContentUnavailableView(studio.isReplay ? "No pose yet" : studio.isHardware ? "Waiting for an object" : "Object hidden",
                                           systemImage: "viewfinder",
                                           description: Text(waitingInstructions))
                }
                VStack(spacing: 12) {
                    HStack(alignment: .top) {
                        VStack(alignment: .leading, spacing: 4) {
                            SectionTitle("\(studio.source)    /    \(studio.targetLabel)")
                            Text(studio.titleForStage)
                                .font(.system(size: 24, weight: .semibold, design: .rounded))
                                .lineLimit(1).truncationMode(.middle)
                        }
                        Spacer(minLength: 10)
                        StatusBadge(frame: frame)
                    }
                    if let movie = studio.movie, studio.showVideo && studio.isReplay {
                        HStack {
                            ZStack {
                                PlayerSurface(player: movie.player).allowsHitTesting(false)
                                    .opacity(movie.target == nil ? 1 : 0)
                                if movie.target != nil { ProgressView().controlSize(.small) }
                            }
                            .frame(width: proxy.size.width * 0.30, height: proxy.size.width * 0.30 * 9 / 16)
                            .background(.black.opacity(0.45))
                            .clipShape(RoundedRectangle(cornerRadius: 12))
                            .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(.white.opacity(0.25)))
                            .accessibilityLabel("Original movie")
                            Spacer()
                        }
                    }
                    Spacer(minLength: 0)
                    if options.showSection {
                        Text(studio.probeInstructions)
                            .font(StudioTheme.small).padding(8).background(.black.opacity(0.5), in: .capsule)
                    }
                    HStack(spacing: 8) {
                        legend("Field", color: StudioTheme.cyan, enabled: $studio.options.showField)
                        legend("Raw", color: StudioTheme.coral, enabled: $studio.options.showRaw)
                        if frame.reference != nil {
                            legend("Reference", color: StudioTheme.amber, enabled: $studio.options.showReference)
                        }
                        Spacer(minLength: 4)
                        if studio.movie != nil && studio.isReplay {
                            Button { studio.showVideo.toggle() } label: { Image(systemName: "film") }
                                .accessibilityLabel("Original movie inset")
                                .accessibilityValue(studio.showVideo ? "On" : "Off")
                                .buttonStyle(StudioButton(selected: studio.showVideo, compact: true))
                        }
                        Button { studio.toggleSection() } label: {
                            Label("Probe", systemImage: "scope")
                        }.buttonStyle(StudioButton(selected: options.showSection, compact: true))
                            .accessibilityValue(options.showSection ? "On" : "Off")
                        Button { studio.resetView() } label: { Image(systemName: "viewfinder") }
                            .accessibilityLabel("Reset camera").buttonStyle(StudioButton(compact: true))
                    }
                }.padding(19)
            }
        }
        .frame(minHeight: 290)
        .clipShape(RoundedRectangle(cornerRadius: 22))
        .overlay(RoundedRectangle(cornerRadius: 22).strokeBorder(StudioTheme.stroke))
    }

    private var waitingInstructions: String {
        if studio.isReplay { return "No usable pose has arrived at this time. Play or step through the take." }
        #if os(visionOS)
        if studio.isHardware {
            guard TrackingCoordinator.supported else { return "Object tracking is unavailable. Try Replay or Manual." }
            guard studio.space == .open else { return "Enter the space to start tracking." }
            if studio.provider.error != nil { return "Check the tracking status in the inspector." }
            return "Bring a matching reference object into view."
        }
        #endif
        return "Show the box to start tracking."
    }

    private var orbit: some Gesture {
        DragGesture(minimumDistance: 6)
            .onChanged { value in
                if initial == nil { initial = studio.camera }
                guard let initial else { return }
                studio.camera.azimuth = initial.azimuth - Float(value.translation.width) * 0.008
                studio.camera.elevation = max(-1.2, min(1.35, initial.elevation + Float(value.translation.height) * 0.006))
            }
            .onEnded { _ in initial = nil }
    }

    private var magnify: some Gesture {
        MagnifyGesture()
            .onChanged { value in
                if magnification == nil { magnification = studio.camera.zoom }
                studio.camera.zoom = min(1.85, max(0.5, (magnification ?? 1) * Float(value.magnification)))
            }
            .onEnded { _ in magnification = nil }
    }

    private func legend(_ title: String, color: Color, enabled: Binding<Bool>) -> some View {
        Button { enabled.wrappedValue.toggle() } label: {
            HStack(spacing: 6) {
                Circle().fill(color).frame(width: 8, height: 8)
                Text(title).font(StudioTheme.small).lineLimit(1)
                    .strikethrough(!enabled.wrappedValue)
            }.opacity(enabled.wrappedValue ? 1 : 0.5)
        }
        .buttonStyle(StudioButton(compact: true))
        .accessibilityValue(enabled.wrappedValue ? "Visible" : "Hidden")
    }
}

/// Scope the cached bitmap to the reconstruction. Switching to the original
/// video or the compact immersive controls releases its storage.
private struct ReconstructionCanvas: View {
    let camera: StageCamera
    let frame: ReplayFrame
    let parameters: StabilizerParameters
    let options: StageOptions
    @State private var backdrop = StagePainter.Backdrop()
    @Environment(\.displayScale) private var displayScale

    var body: some View {
        Canvas(opaque: true, rendersAsynchronously: false) { [backdrop, displayScale] graphics, size in
            graphics.withCGContext { cg in
                let interval = FieldTrace.begin("Draw reconstruction")
                defer { interval?.end() }
                StagePainter(cg, size: size, camera: camera, frame: frame, parameters: parameters,
                             options: options).draw(backdrop: backdrop, scale: displayScale)
            }
        }
    }
}

private extension AppModel {
    var titleForStage: String {
        switch mode {
        case .manualScripted: "Manual motion"
        case .objectTracking: "Object tracking"
        case .replayScenario: title
        }
    }
}

struct StatusBadge: View {
    let frame: ReplayFrame
    var body: some View {
        let state = frame.state.trackingState
        let rejected = frame.rejectedObservation
        let tint: Color = switch state {
        case .tracked: rejected ? StudioTheme.amber : StudioTheme.cyan
        case .temporarilyLost: StudioTheme.amber
        case .lost: StudioTheme.coral
        case .notSeen: StudioTheme.muted
        }
        HStack(spacing: 7) {
            Image(systemName: state == .tracked ? (rejected ? "exclamationmark.triangle" : "checkmark.circle.fill") :
                    state == .lost ? "eye.slash" : "clock")
            Text(frame.statusLabel).font(StudioTheme.body)
        }
        .foregroundStyle(tint)
        .padding(.horizontal, 12).padding(.vertical, 7)
        .background(tint.opacity(0.13), in: .capsule)
        .accessibilityElement(children: .combine)
    }
}

#if os(macOS)
private struct PlayerSurface: NSViewRepresentable {
    let player: AVPlayer
    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        view.wantsLayer = true
        let layer = AVPlayerLayer(player: player)
        layer.videoGravity = .resizeAspect
        view.layer = layer
        return view
    }
    func updateNSView(_ view: NSView, context: Context) {
        if let layer = view.layer as? AVPlayerLayer, layer.player !== player { layer.player = player }
    }
    static func dismantleNSView(_ view: NSView, coordinator: ()) { (view.layer as? AVPlayerLayer)?.player = nil }
}
#else
private final class PlaybackView: UIView {
    override class var layerClass: AnyClass { AVPlayerLayer.self }
}
private struct PlayerSurface: UIViewRepresentable {
    let player: AVPlayer
    func makeUIView(context: Context) -> PlaybackView {
        let view = PlaybackView()
        (view.layer as? AVPlayerLayer)?.player = player
        return view
    }
    func updateUIView(_ view: PlaybackView, context: Context) {
        if let layer = view.layer as? AVPlayerLayer, layer.player !== player { layer.player = player }
    }
    static func dismantleUIView(_ view: PlaybackView, coordinator: ()) { (view.layer as? AVPlayerLayer)?.player = nil }
}
#endif
