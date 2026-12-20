import QuartzCore
#if os(macOS)
import AppKit
#endif

/// Window refresh never advances the estimator. Immersive rendering also samples
/// the shared clock independently on RealityKit scene updates.
@MainActor
final class DisplayDriver: NSObject {
    private let draw: (Double) -> Void
    private var link: CADisplayLink?
    var paused: Bool {
        get { link?.isPaused ?? true }
        set { link?.isPaused = newValue }
    }

    init(draw: @escaping (Double) -> Void) {
        self.draw = draw
    }

    func start() {
        guard link == nil else { return }
        #if os(macOS)
        guard let link = NSScreen.main?.displayLink(target: self, selector: #selector(frame)) else { return }
        #else
        let link = CADisplayLink(target: self, selector: #selector(frame))
        #endif
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 24, maximum: 60, preferred: 60)
        link.add(to: .main, forMode: .common)
        self.link = link
    }

    func stop() {
        link?.invalidate()
        link = nil
    }

    @objc private func frame() {
        let now = CACurrentMediaTime()
        let interval = FieldTrace.begin("Display callback")
        defer { interval?.end() }
        draw(now)
    }
}
