import ARKit
import Foundation
import Observation
import QuartzCore
import simd
#if compiler(>=6.4)
import Spatial
#endif

/// One session for each presentation and target selection. The session identity
/// guards every resumption, including authorization dialogs that outlive a space.
@MainActor @Observable
final class TrackingCoordinator {
    static var supported: Bool { ObjectTrackingProvider.isSupported }
    static var highRateAvailable: Bool {
        #if compiler(>=6.4)
        if #available(visionOS 27.0, *) { return true }
        #endif
        return false
    }
    private(set) var phase = "Idle"
    private(set) var assets = ""
    private(set) var warning: String?
    private(set) var authorization = "Not requested"
    private(set) var error: String?
    private(set) var mappedClock = false
    @ObservationIgnored private var references: [TrackedObjectKind: ReferenceObject] = [:]
    @ObservationIgnored private var clock = SensorClock()
    @ObservationIgnored private var session: ARKitSession?
    @ObservationIgnored private var startup: Task<Void, Never>?
    @ObservationIgnored private var events: Task<Void, Never>?
    @ObservationIgnored private var updates: Task<Void, Never>?
    typealias Receiver = (SensorEvent, Double, Float?) -> Void
    @ObservationIgnored private var route: Receiver?
    @ObservationIgnored private var interrupted: (() -> Void)?

    func modelURL(for kind: TrackedObjectKind) -> URL? { references[kind]?.usdzFile }

    func start(kind: TrackedObjectKind?, highRate: Bool, canRecoverClock: Bool = true,
               receive: @escaping Receiver, onInterrupt: @escaping () -> Void) {
        stop()
        guard Self.supported else {
            phase = "Unsupported"
            error = "Object tracking requires Apple Vision Pro. Replay works without a device."
            return
        }
        let current = ARKitSession()
        session = current
        route = receive
        interrupted = onInterrupt
        phase = "Loading references"
        startup = Task { [weak self] in
            do {
                let catalog = try await ReferenceObjectCatalog.load(kind: kind, highRate: highRate && kind != nil)
                guard let self, self.session === current, !Task.isCancelled else { return }
                let loaded = catalog.objects
                self.warning = catalog.skipped.isEmpty ? nil : catalog.skipped.joined(separator: " ")
                self.assets = loaded.keys.map(\.label).sorted().joined(separator: ", ")
                let required = ObjectTrackingProvider.requiredAuthorizations
                self.phase = "Requesting world sensing"
                let statuses = await current.requestAuthorization(for: required)
                guard self.session === current, !Task.isCancelled else { return }
                guard required.allSatisfy({ statuses[$0] == .allowed }) else {
                    self.authorization = "Denied"
                    self.fail("Enable World Sensing in Settings and try again.")
                    return
                }
                self.authorization = "Allowed"
                self.phase = "Starting"
                self.references = loaded
                let provider = ObjectTrackingProvider(referenceObjects: Array(loaded.values))
                self.listen(to: current, provider: provider, kinds: Dictionary(
                    uniqueKeysWithValues: loaded.map { ($0.value.id, $0.key) }),
                    recover: canRecoverClock ? { [weak self] in
                        // Only a fresh provider can disambiguate a clock
                        // restart from delayed delivery on the old stream.
                        guard let self, self.session === current else { return }
                        onInterrupt()
                        guard self.session === current else { return }
                        self.start(kind: kind, highRate: highRate, canRecoverClock: false,
                                   receive: receive, onInterrupt: onInterrupt)
                    } : nil)
                try await current.run([provider])
                guard self.session === current, !Task.isCancelled else {
                    current.stop()
                    return
                }
                self.phase = provider.state.description.capitalized
            } catch {
                guard let self, self.session === current, !Task.isCancelled else { return }
                self.fail(error.localizedDescription)
            }
        }
    }

    /// A display correction and our estimator's correction describe different
    /// things. Compare the two ARKit translations on the *same* update. Keep
    /// only a scalar distance out of band, never a second pose in the take.
    private static func perceivedOffsetMM(_ anchor: ObjectAnchor) -> Float? {
        #if compiler(>=6.4)
        if #available(visionOS 27.0, *), anchor.isTracked {
            let rendered = anchor.coordinateSpace(correction: .rendered).ancestorFromSpaceTransformFloat().matrix
            let metric = anchor.coordinateSpace(correction: .none).ancestorFromSpaceTransformFloat().matrix
            let distance = simd_distance(rendered.translation, metric.translation) * 1_000
            return distance.isFinite ? distance : nil
        }
        #endif
        return nil
    }

    private func pauseStream() {
        guard clock.pause() else { return }
        mappedClock = false
        interrupted?()
    }

    private func restartClock(_ recover: (() -> Void)?) {
        if let recover { recover() }
        else { fail("The tracking clock changed again. Restart tracking.") }
    }

    private func listen(to current: ARKitSession, provider: ObjectTrackingProvider,
                        kinds: [ReferenceObject.ID: TrackedObjectKind], recover: (() -> Void)?) {
        updates = Task { [weak self] in
            for await change in provider.anchorUpdates {
                guard let self, self.session === current, !Task.isCancelled else { return }
                let delivery = CACurrentMediaTime()
                let state = provider.state
                if state == .paused { self.pauseStream() }
                guard state == .running, let kind = kinds[change.anchor.referenceObject.id] else { continue }
                guard let time = self.clock.time(sensor: change.timestamp, received: delivery) else {
                    guard self.clock.needsRestart else { continue }
                    self.restartClock(recover)
                    return
                }
                // Never mix timestamps from different epochs in one filter
                // or one recording. The new pose starts a fresh acquisition.
                if self.clock.didRealign {
                    self.interrupted?()
                    // A synchronous interrupt callback can start another
                    // session and install a new receiver before returning.
                    guard self.session === current, !Task.isCancelled else { return }
                }
                if self.mappedClock != self.clock.mappedEpoch { self.mappedClock = self.clock.mappedEpoch }
                let anchor = change.anchor
                if change.event == .removed {
                    self.route?(.removed(anchor.id, time), delivery, nil)
                } else {
                    self.route?(.update(.init(kind: kind, observationID: anchor.id, timestamp: time,
                        rawWorldTransform: anchor.originFromAnchorTransform,
                        rawBoundingBoxCenter: anchor.boundingBox.center,
                        rawBoundingBoxExtent: anchor.boundingBox.extent,
                        isCurrentlyDetected: anchor.isTracked)), delivery, Self.perceivedOffsetMM(anchor))
                }
            }
            guard let self, self.session === current, !Task.isCancelled else { return }
            self.fail("The object update stream ended. Restart tracking.")
        }
        events = Task { [weak self] in
            for await event in current.events {
                guard let self, self.session === current, !Task.isCancelled else { return }
                switch event {
                case let .authorizationChanged(type, status):
                    guard ObjectTrackingProvider.requiredAuthorizations.contains(type) else { continue }
                    self.authorization = status.description.capitalized
                    if status != .allowed { self.fail("World sensing permission changed. Check Settings.") }
                case let .dataProviderStateChanged(_, state, error):
                    self.phase = state.description.capitalized
                    if let error { self.fail(error.localizedDescription) }
                    else if state == .stopped { self.fail("ARKit stopped. Restart tracking.") }
                    else if state == .paused { self.pauseStream() }
                    else if state == .running {
                        self.clock.resume(at: CACurrentMediaTime())
                        if self.clock.needsRestart {
                            self.restartClock(recover)
                            return
                        }
                    }
                @unknown default: break
                }
            }
            // Without session events we cannot observe a permission change
            // or a matching resume. Cancellation and replaced sessions own
            // their own teardown, just as for the anchor stream above.
            guard let self, self.session === current, !Task.isCancelled else { return }
            self.fail("The ARKit session event stream ended. Restart tracking.")
        }
    }

    private func fail(_ explanation: String) {
        let callback = interrupted
        let access = authorization
        stop()
        error = explanation
        authorization = access
        phase = "Stopped"
        callback?()
    }

    func stop() {
        let current = session
        session = nil
        startup?.cancel()
        startup = nil
        updates?.cancel()
        updates = nil
        events?.cancel()
        events = nil
        route = nil
        interrupted = nil
        references.removeAll()
        current?.stop()
        phase = "Idle"
        assets = ""
        warning = nil
        authorization = "Not requested"
        error = nil
        mappedClock = false
        clock = SensorClock()
    }
}
