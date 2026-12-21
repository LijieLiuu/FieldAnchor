import Foundation
import Observation
import QuartzCore
import SwiftUI

/// Reproducible starting points for inspection. Each opens paused with the
/// same estimator and visibility, even after a previous tuning session.
enum StudioDemo: String, CaseIterable, Identifiable {
    case blind = "Hidden stop"
    case delay = "Delivery delay"
    case rotation = "Rejected rotation"
    case probes = "Equal-radius probes"
    case stereo = "Inspect spatial photo"

    var id: Self { self }
    var cue: (scenario: TrackingScenario, time: Double) {
        switch self {
        case .blind: (.hiddenStop, 2.5)
        case .delay: (.delayedSlide, 4.5)
        case .rotation: (.phoneLift, 3.5)
        case .probes: (.steadyOrbit, 0)
        case .stereo: (.hiddenStop, 1.6)
        }
    }
}

/// Both fits scan the whole take. Compute them on the same worker as
/// analysis when opening a file or reviewing a recording.
struct ReplayFraming: Sendable {
    let placement: ReplayPlacement
    let camera: StageCamera

    init(_ replay: PreparedReplay) {
        placement = ReplayPlacement(replay.take)
        camera = StageCamera(preview: replay)
    }
}

@MainActor @Observable
final class AppModel {
    static let immersiveSpaceID = "FieldAnchor.Space"
    private(set) var mode: TrackingInputMode = .replayScenario
    private(set) var scenario: TrackingScenario? = .hiddenStop
    // Framing scans every event. Cache only the two fits for this exact
    // reconstruction and keep the user's interactive camera independent.
    @ObservationIgnored private var fittedCameras: [Bool: StageCamera] = [:]
    private(set) var replay: PreparedReplay {
        didSet { fittedCameras.removeAll(keepingCapacity: true) }
    }
    private(set) var replayPlacement: ReplayPlacement
    private(set) var analysis: ReplayAnalysis
    private var comparison: ReplayAnalysis?
    var plotMetric = ReplayAnalysis.Metric.error
    var compareHold = false
    var showingHold: Bool { compareHold && plotMetric.requiresReference }
    var plotLimit: Float {
        let current = plotMetric.limit(for: analysis, compareHold: showingHold)
        guard let comparison else { return current }
        return max(current, plotMetric.limit(for: comparison, compareHold: showingHold))
    }
    // Edits made in another window may outlive the take that opened them.
    private(set) var takeID = UUID()
    @ObservationIgnored private var timelineDrag: (id: UUID, resume: Bool)?
    private(set) var transport: Transport
    private(set) var frame: ReplayFrame
    private(set) var movie: MoviePlayback?
    private(set) var live: LiveTracking
    private(set) var metrics = LiveDiagnostics.Snapshot()
    @ObservationIgnored private var diagnostics = LiveDiagnostics()
    private(set) var parameters = StabilizerParameters.defaults
    // Controls can request another edit while the last complete replay stays
    // visible. Never pair a new filter with earlier checkpoints or scores.
    private var pendingParameters: StabilizerParameters?
    @ObservationIgnored private var retuneWorker: Task<Void, Never>?
    var requestedParameters: StabilizerParameters { pendingParameters ?? parameters }
    var retuning: Bool { pendingParameters != nil }
    private(set) var title = TrackingScenario.hiddenStop.label
    private(set) var results: [ValidationResult] = []
    private(set) var evaluating = false
    var camera: StageCamera
    // Invalidate interrupted gestures on a camera switch or reset. Keep the
    // close-up independent so retuning can refit the overview without moving it.
    @ObservationIgnored private(set) var previewOwner = UUID()
    private var closeUp: StageCamera? {
        didSet {
            if (oldValue == nil) != (closeUp == nil) { previewOwner = UUID() }
        }
    }
    var inspectingPose: Bool { closeUp != nil }
    var previewCamera: StageCamera {
        get { closeUp ?? camera }
        set {
            if inspectingPose { closeUp = newValue }
            else { camera = newValue }
        }
    }
    var options = StageOptions()
    var debug = DebugOptions()
    var showVideo = true
    var originalVideo = false {
        didSet { if originalVideo { closeUp = nil } }
    }
    var manualVisible = true {
        didSet {
            if manualVisible && mode == .manualScripted && !suspended { display?.paused = false }
        }
    }
    var issue: String?
    var probeHint: String?
    let files = StudioFiles()
    // Windows share the inspected take. Only the newest explicit choice can
    // install it. Each window still owns its Files sheet and export document.
    @ObservationIgnored let openings = TakeOpenings()
    @ObservationIgnored private var manual = ManualTrackingDriver(at: CACurrentMediaTime())
    @ObservationIgnored private var display: DisplayDriver?
    @ObservationIgnored private var evaluation: Task<Void, Never>?
    @ObservationIgnored private var suspended = false
    private var windows: [UUID: Bool] = [:]
    // Closing the last window can background it without a corresponding
    // onDisappear. A retained window cannot serve as immersive controls.
    var hasVisibleWindow: Bool { windows.values.contains(true) }
    @ObservationIgnored private var previousTime: Double?
    @ObservationIgnored private var nextPin = 0
    // One token per displayed reference. Removal and re-addition can reuse
    // an anchor UUID, even when both arrive between two display ticks.
    private(set) var probeOwner = UUID()
    @ObservationIgnored private var displayedAnchor: UUID?
    @ObservationIgnored private var needsLiveFit = false
    @ObservationIgnored private var fittedLiveCamera: StageCamera?

    enum Presentation: Equatable {
        case closed, opening(UUID), open, closing

        var isOpening: Bool {
            if case .opening = self { return true }
            return false
        }

        /// Installation and teardown may already have happened by the
        /// time openImmersiveSpace returns to the requesting window.
        mutating func cancelOpening(_ attempt: UUID) -> Bool {
            guard self == .opening(attempt) else { return false }
            self = .closed
            return true
        }
    }

    #if os(visionOS)
    var compact = true
    var space = Presentation.closed
    let renderer = FieldRenderer()
    let provider = TrackingCoordinator()
    private(set) var reference: TrackedObjectKind?
    private(set) var highRate = false

    func chooseReference(_ kind: TrackedObjectKind?) {
        guard kind != reference, isHardware, canChangeSource() else { return }
        reference = kind
        if kind == nil { highRate = false }
        restartInput()
    }

    func useHighRate(_ enabled: Bool) {
        guard enabled != highRate, isHardware, canChangeSource(), reference != nil,
              TrackingCoordinator.highRateAvailable else { return }
        highRate = enabled
        restartInput()
    }
    var analytic = true
    var assetStatus = "Load the immersive scene to inspect the asset."
    @ObservationIgnored private var sceneInstalled = false
    #endif

    init() {
        // A fixed, in-process fixture covered by all preset tests. File inputs
        // always go through a throwing decoder before they reach this type.
        let take = try! TrackingScenario.hiddenStop.makeTake()
        let initial = PreparedReplay(take)
        replay = initial
        replayPlacement = ReplayPlacement(take)
        analysis = ReplayAnalysis(initial)
        transport = Transport(duration: initial.duration)
        frame = initial.sample(at: 0)
        camera = StageCamera(preview: initial)
        live = LiveTracking(parameters: .defaults)
        fittedCameras[false] = camera
        updateComparison()
    }

    private func updateComparison() {
        // Both charts use the same range, computed off the display path.
        // Reference data affects the plot, never the estimated pose.
        guard let alternate = scenario?.pairedScenario,
              let take = try? alternate.makeTake(parameters: parameters) else {
            comparison = nil
            return
        }
        comparison = ReplayAnalysis(PreparedReplay(take))
    }

    var preset: StabilizerPreset? { .matching(parameters) }
    var playing: Bool { mode == .replayScenario && (movie?.playing ?? transport.playing) }
    var rate: Double { movie?.rate ?? transport.rate }
    var isReplay: Bool { mode == .replayScenario }
    var isHardware: Bool { mode == .objectTracking }
    var source: String {
        switch mode {
        case .manualScripted: "Scripted"
        case .objectTracking: "ARKit"
        case .replayScenario: replay.take.source == .synthetic ? "Synthetic" : "Recorded"
        }
    }

    /// Until an ARKit anchor arrives the filter's placeholder has no
    /// object identity. Describe the requested target in both windows.
    var targetKind: TrackedObjectKind? {
        #if os(visionOS)
        if isHardware && frame.state.trackingState == .notSeen { return reference }
        #endif
        return frame.state.kind
    }

    var targetLabel: String { targetKind?.label ?? "Any reference" }

    var orientationLabel: String {
        if parameters.keepsTilt(for: targetKind) { return "Full 3D" }
        return targetKind == nil ? "By object" : "Upright"
    }

    /// Angle between the observed object's up vector and world up. Never
    /// present a rejected jump, missing report or forecast as a fresh tilt.
    var ignoredTiltDegrees: Float? {
        guard !parameters.keepsTilt(for: targetKind), !frame.rejectedObservation,
              frame.state.trackingState == .tracked else { return nil }
        let y = frame.state.rawWorldTransform.columns.1.y
        return radiansToDegrees(acos(min(1, max(-1, y))))
    }

    func connectWindow(_ id: UUID, autoplay: Bool, visible: Bool = true) {
        windows[id] = visible
        if !hasVisibleWindow { suspend() }
        else if display == nil { appear(autoplay: autoplay) }
        else { resume() }
    }

    func window(_ id: UUID, visible: Bool) {
        guard windows[id] != nil else { return }
        connectWindow(id, autoplay: false, visible: visible)
    }

    func disconnectWindow(_ id: UUID) -> Bool {
        windows[id] = nil
        guard windows.isEmpty else {
            if !hasVisibleWindow { suspend() }
            return false
        }
        disappear()
        return true
    }

    func appear(autoplay: Bool) {
        guard display == nil else { return }
        let driver = DisplayDriver { [weak self] now in self?.tick(at: now) }
        display = driver
        driver.start()
        if suspended {
            // The immersive scene may still be mounted without a controls
            // window. Reconnect its inputs while keeping paused takes paused.
            resume()
        } else if autoplay && isReplay && !playing { play() }
        tick(at: CACurrentMediaTime(), force: true)
    }

    func disappear() {
        suspend()
        display?.stop()
        display = nil
        cancelEvaluation()
        openings.cancelAll()
        files.cancel()
        detachMovie()
    }

    func suspend() {
        guard !suspended else { return }
        openings.cancelReview()
        cancelRetune()
        pause()
        suspended = true
        display?.paused = true
        #if os(visionOS)
        provider.stop()
        renderer.reset()
        #endif
        clearLive()
    }

    func resume() {
        guard suspended else { return }
        suspended = false
        display?.paused = false
        restartInput(resetCamera: !isReplay)
    }

    func select(_ input: TrackingInputMode) {
        guard canChangeSource() else { return }
        openings.cancelAll()
        guard mode != input else { return }
        cancelRetune()
        pause()
        mode = input
        if isReplay { refreshReplayIfNeeded() }
        clearProbes()
        restartInput()
    }

    private func canChangeSource() -> Bool {
        guard !live.recordingActive else {
            issue = "Stop recording before switching takes."
            return false
        }
        return true
    }

    func select(_ scenario: TrackingScenario, preservingTime: Bool = false, autoplay: Bool = true) {
        guard canChangeSource() else { return }
        do {
            let take = try scenario.makeTake(parameters: parameters)
            if preservingTime { prepareForTimelineEdit() }
            let time = preservingTime && isReplay ? frame.time : 0
            let start = preservingTime ? playing : autoplay
            let priorMetric = plotMetric
            let priorHold = compareHold
            let priorCamera = camera
            let priorPins = options.probes
            let section = options.showSection
            let next = nextPin
            install(PreparedReplay(take), name: scenario.label, scenario: scenario, time: time, play: start)
            if preservingTime {
                // Keep projection and object-space landmarks fixed for A/B comparisons.
                camera = priorCamera
                plotMetric = priorMetric
                compareHold = priorHold
                options.probes = priorPins
                options.showSection = section
                nextPin = next
            }
        } catch { issue = error.localizedDescription }
    }

    func inspect(_ scenario: TrackingScenario, at time: Double, preset: StabilizerPreset) {
        guard canChangeSource() else { return }
        do {
            let take = try scenario.makeTake(parameters: preset.parameters)
            install(PreparedReplay(take), name: scenario.label, scenario: scenario, time: time)
        } catch { issue = error.localizedDescription }
    }

    func startDemo(_ example: StudioDemo) {
        guard canChangeSource() else { return }
        let cue = example.cue
        inspect(cue.scenario, at: cue.time, preset: .balanced)
        options = StageOptions()
        debug = DebugOptions()
        #if os(visionOS)
        analytic = true
        #endif
        setRate(1)
        transport.loops = true
        switch example {
        case .blind, .delay: compareHold = true
        case .rotation: plotMetric = .angleCorrection
        case .stereo: break
        case .probes:
            toggleSection()
            placeExampleProbes()
        }
    }

    func install(_ prepared: PreparedReplay, name: String, scenario: TrackingScenario? = nil,
                 time: Double = 0, play: Bool = false, file: ScopedFile? = nil,
                 format: TakeMovie.Format = .standard, analysis precomputed: ReplayAnalysis? = nil,
                 framing: ReplayFraming? = nil) {
        guard canChangeSource() else { return }
        openings.cancelAll()
        cancelRetune()
        pause()
        movie?.close()
        movie = nil
        let previousRate = transport.rate
        let loops = transport.loops
        mode = .replayScenario
        self.scenario = scenario
        title = name
        takeID = UUID()
        replay = prepared
        if let framing { fittedCameras[false] = framing.camera }
        replayPlacement = framing?.placement ?? ReplayPlacement(prepared.take)
        frame = prepared.sample(at: time)
        analysis = precomputed ?? ReplayAnalysis(prepared)
        parameters = prepared.parameters
        if scenario == .phoneLift || scenario == .yawFlipStress { plotMetric = .angleCorrection }
        else { plotMetric = prepared.take.source == .synthetic ? .error : .correction }
        compareHold = prepared.take.timing == .simulated
        updateComparison()
        clearProbes()
        options.showSection = false
        transport = Transport(duration: prepared.duration)
        transport.loops = loops
        if let file {
            movie = MoviePlayback(file: file, duration: prepared.duration, format: format, onFailure: { [weak self] in
                guard let self else { return }
                self.detachMovie()
                self.issue = MovieProblem.playback.localizedDescription
            })
            if movie == nil { issue = MovieProblem.unsupported.localizedDescription }
        }
        showVideo = true
        originalVideo = false
        restartInput()
        setRate(previousRate)
        if time != 0 { seek(time) }
        if play { self.play() }
    }

    func detachMovie() {
        guard let movie else { return }
        timelineDrag = nil
        let time = movie.time
        movie.close()
        self.movie = nil
        originalVideo = false
        transport.seek(to: time, at: CACurrentMediaTime())
        if isReplay { frame = replay.sample(at: time) }
    }

    /// Live input and the small built-in demos update inline. Imported and
    /// recorded takes can span a minute, even with very few sensor events.
    func requestRetune(_ updated: StabilizerParameters) {
        guard !suspended, updated.isValid, updated != requestedParameters else { return }
        guard isReplay, scenario == nil, updated != parameters else {
            apply(updated)
            return
        }
        pendingParameters = updated
        if let retuneWorker { retuneWorker.cancel() }
        else { startRetune() }
    }

    private func cancelRetune() {
        guard retuning else { return }
        pendingParameters = nil
        retuneWorker?.cancel()
    }

    /// Hold just one running job and one replacement setting, even across
    /// windows and take changes. The next job starts when its predecessor
    /// releases the worker slot, never concurrently with it.
    private func startRetune() {
        guard let requested = pendingParameters else { return }
        retuneWorker = Task { [weak self, replay, takeID] in
            defer {
                self?.retuneWorker = nil
                self?.startRetune()
            }
            guard let (next, analysis) = await Self.prepareRetune(replay, parameters: requested) else { return }
            var fits: [Bool: StageCamera] = [:]
            // A reset, orbit or pin may change the required fit during either
            // await. Compute each of the two possible fits at most once.
            while !Task.isCancelled, let section = self?.automaticSection, fits[section] == nil {
                fits[section] = await Self.fitRetune(next, section: section)
            }
            guard let self, !Task.isCancelled, self.isReplay, self.takeID == takeID,
                  self.pendingParameters == requested else { return }
            let interval = FieldTrace.begin("Install retune")
            self.parameters = requested
            self.publishRetune(next, analysis: analysis, fits: fits)
            self.resetRendering()
            self.tick(at: CACurrentMediaTime(), force: true)
            self.pendingParameters = nil
            interval?.end()
        }
    }

    #if compiler(>=6.2)
    @concurrent
    #endif
    nonisolated private static func prepareRetune(_ source: PreparedReplay, parameters: StabilizerParameters)
        async -> (PreparedReplay, ReplayAnalysis)? {
        guard !Task.isCancelled else { return nil }
        let interval = FieldTrace.begin("Prepare retune")
        defer { interval?.end() }
        let next = PreparedReplay(retuning: source, parameters: parameters)
        guard !Task.isCancelled else { return nil }
        return (next, ReplayAnalysis(next))
    }

    #if compiler(>=6.2)
    @concurrent
    #endif
    nonisolated private static func fitRetune(_ next: PreparedReplay, section: Bool) async -> StageCamera? {
        guard !Task.isCancelled else { return nil }
        return StageCamera(preview: next, section: section)
    }

    func waitForRetune() async {
        while let worker = retuneWorker { await worker.value }
    }

    /// Synchronous reference path for direct model operations.
    func apply(_ updated: StabilizerParameters) {
        guard updated.isValid else { return }
        cancelRetune()
        guard updated != parameters else { return }
        guard !live.recordingActive else { issue = "Stop recording before changing the filter."; return }
        parameters = updated
        if isReplay { refreshReplayIfNeeded() } else { clearLive() }
        resetRendering()
        tick(at: CACurrentMediaTime(), force: true)
    }

    private func refreshReplayIfNeeded() {
        // Tuning a live object never needs the hidden replay. Rebuild once
        // on return, only if the filter still differs from its checkpoints.
        guard replay.parameters != parameters else { return }
        let interval = FieldTrace.begin("Retune replay")
        defer { interval?.end() }
        let next = PreparedReplay(retuning: replay, parameters: parameters)
        publishRetune(next, analysis: ReplayAnalysis(next), fits: [:])
    }

    private var automaticSection: Bool? {
        let section = options.showSection || !options.probes.isEmpty
        return isReplay && camera == fittedCameras[section] ? section : nil
    }

    private func publishRetune(_ next: PreparedReplay, analysis: ReplayAnalysis, fits: [Bool: StageCamera]) {
        // Replacing the replay clears its camera fits. Capture ownership first
        // so an old automatic fit can't be mistaken for a deliberate orbit.
        let automatic = automaticSection != nil
        replay = next
        fittedCameras = fits
        if automatic { camera = fittedCamera() }
        self.analysis = analysis
        updateComparison()
    }

    func play() {
        guard isReplay, !suspended else { return }
        timelineDrag = nil
        closeUp = nil
        if let movie { movie.play() } else { transport.play(at: CACurrentMediaTime()) }
        display?.paused = false
    }

    func pause() {
        timelineDrag = nil
        pausePlayback()
    }

    private func pausePlayback() {
        let now = CACurrentMediaTime()
        movie?.pause()
        transport.pause(at: now)
        tick(at: now, force: true)
    }

    func seek(_ time: Double) {
        guard isReplay, time.isFinite else { return }
        timelineDrag = nil
        // Seeking to the right edge should hold the last pose, even when looping.
        if time >= replay.duration { pause() }
        movePlayhead(to: time)
    }

    // Only a successful release by the current drag can resume playback.
    // A later pause, seek or gesture in any window supersedes it.
    func beginScrub(in take: UUID) -> UUID? {
        guard isReplay, !suspended, takeID == take else { return nil }
        let id = UUID()
        prepareForTimelineEdit()
        timelineDrag = (id, playing)
        pausePlayback()
        return id
    }

    func scrub(to time: Double, owner: UUID) {
        guard timelineDrag?.id == owner, time.isFinite else { return }
        let target = min(replay.duration, max(0, time))
        if frame.time != target { movePlayhead(to: target) }
    }

    /// The release can land beyond the last drag update. A cancelled
    /// gesture supplies no position and must never restart the player.
    func finishScrub(_ owner: UUID, at release: Double?) {
        if let release { scrub(to: release, owner: owner) }
        // Seeking can detach a failed movie and invalidate the drag.
        guard let drag = timelineDrag, drag.id == owner else { return }
        timelineDrag = nil
        if release?.isFinite == true && drag.resume && frame.time < replay.duration { play() }
    }

    private func movePlayhead(to time: Double) {
        let now = CACurrentMediaTime()
        if let movie {
            display?.paused = false
            movie.seek(time, loops: transport.loops)
        } else {
            prepareForTimelineEdit(at: now)
            transport.seek(to: time, at: now)
        }
        resetRendering()
        tick(at: now, force: true)
    }

    func go(to time: Double, in id: UUID) {
        guard isReplay, !suspended, takeID == id, (0...replay.duration).contains(time) else { return }
        pause()
        seek(time)
    }

    func step(_ direction: Int) {
        guard isReplay, !suspended else { return }
        pause()
        var index = frame.index
        if direction > 0 { index += 1 }
        else if replay.take.frames[index].seconds == frame.time { index -= 1 }
        seek(replay.take.frames[min(replay.take.frames.count - 1, max(0, index))].seconds)
    }

    private enum TimelineEdit { case captureIntent, speed(Double), repeatMode }

    /// Settle an unreported stop before copying intent or changing the clock.
    /// Repeat neither initiates a new loop nor displaces an accepted seek.
    /// Publish the stopped pose in the same turn as the Play button change.
    private func prepareForTimelineEdit(_ edit: TimelineEdit = .captureIntent,
                                        at now: Double = CACurrentMediaTime()) {
        if let movie {
            let wasPlaying = movie.playing
            switch edit {
            case .speed(let rate): movie.setRate(rate, loops: transport.loops)
            case .repeatMode: movie.prepareForEdit(loops: false)
            case .captureIntent: movie.prepareForEdit(loops: transport.loops)
            }
            guard wasPlaying && !movie.playing else { return }
        } else {
            guard !transport.loops, transport.playing, transport.time(at: now) >= transport.duration else { return }
        }
        tick(at: now)
    }

    func setRate(_ value: Double) {
        let now = CACurrentMediaTime()
        prepareForTimelineEdit(.speed(value), at: now)
        transport.setRate(value, at: now)
    }

    func toggleLoop() {
        let now = CACurrentMediaTime()
        prepareForTimelineEdit(.repeatMode, at: now)
        transport.seek(to: transport.time(at: now), at: now)
        transport.loops.toggle()
    }

    private func fittedCamera() -> StageCamera {
        // Pins stay visible after the section is hidden. Fit their full reach.
        let section = options.showSection || !options.probes.isEmpty
        if let fit = fittedCameras[section] { return fit }
        let fit = StageCamera(preview: replay, section: section)
        fittedCameras[section] = fit
        return fit
    }

    private var liveCenter: SIMD3<Float> {
        frame.state.displayWorldTransform.transformPoint(frame.state.referenceBounds.center)
    }

    private var hasVisibleReplayPose: Bool {
        isReplay && !suspended && !originalVideo &&
            frame.state.opacity(lossDuration: parameters.temporaryLossDuration) > 0
    }

    var canInspectPose: Bool { hasVisibleReplayPose && movie?.target == nil }

    func toggleCloseUp() {
        if inspectingPose {
            closeUp = nil
            return
        }
        guard canInspectPose else { return }
        pause()
        // Pausing can cross a removal boundary. A seek to park the current
        // picture leaves this exact reconstruction available for inspection.
        guard hasVisibleReplayPose else { return }
        closeUp = StageCamera(closeUp: frame, orbit: camera)
    }

    func resetView() {
        if inspectingPose { closeUp = nil }
        else { previewOwner = UUID() }
        if isReplay {
            camera = fittedCamera()
        } else if isHardware && frame.state.hasPose {
            camera = StageCamera(focus: liveCenter, distance: max(1.04, frame.state.referenceBounds.extent.max() * 5.7))
            fittedLiveCamera = camera
        } else {
            camera = StageCamera(focus: SpatialTake.stageOrigin + SIMD3(0, 0.06, 0), distance: 1.04)
        }
    }

    private func fitLivePreviewIfNeeded() {
        guard needsLiveFit, frame.state.trackingState == .tracked else { return }
        needsLiveFit = false
        if let fittedLiveCamera {
            // Keep a manual orbit or zoom. A returning object only needs a
            // new fit outside the 16:9 region common to all preview sizes.
            guard camera == fittedLiveCamera else { return }
            let viewport = CGRect(x: 0, y: 0, width: 16, height: 9)
            let view = camera.projection(in: viewport.size)
            let center = liveCenter
            if view.depth(center) > 0 && viewport.contains(view.point(center)) { return }
        }
        resetView()
    }

    func toggleSection() {
        // Widen an untouched viewport for the outer ring. Keep a manually
        // chosen angle or zoom, which is often intentional for a precise tap.
        let automatic = isReplay && camera == fittedCamera()
        options.showSection.toggle()
        if automatic { camera = fittedCamera() }
    }

    var probeInstructions: String {
        guard frame.state.trackingState == .tracked else { return "Probes need a tracked pose" }
        if let probeHint { return probeHint }
        switch options.probes.count {
        case 0: return "Tap the violet section to place probe A"
        case 1: return "Choose another point for probe B"
        default: return nextPin == 0 ? "Tap to move A · Clear to start over" : "Tap to move B · Clear to start over"
        }
    }

    // Check the latest pose only at mutation time. Binding the inspector to
    // live would invalidate it at sensor rate. Newer same-anchor poses are fine.
    private func acceptsProbeInput(_ owner: UUID?) -> Bool {
        guard !suspended else { return false }
        if let owner, owner != probeOwner || !options.showSection { return false }
        guard !isReplay else { return true }
        guard let displayedAnchor, displayedAnchor == live.filter.activeID else { return false }
        return live.sample(at: CACurrentMediaTime(), relative: false).state.trackingState == .tracked
    }

    func pin(_ candidate: FieldProbe?, owner: UUID? = nil) {
        guard acceptsProbeInput(owner) else { return }
        guard frame.state.trackingState == .tracked, let candidate else {
            probeHint = "Choose a tracked point inside the section and away from the center."
            return
        }
        storeProbe(candidate, at: options.probes.count < 2 ? options.probes.count : nextPin)
    }

    /// A precise placement keeps the other pin unchanged. The next tap moves
    /// the opposite pin just as it would after two successive pointer taps.
    @discardableResult
    func setProbe(_ candidate: FieldProbe, at index: Int, owner: UUID? = nil) -> Bool {
        guard acceptsProbeInput(owner), frame.state.trackingState == .tracked,
              (0...1).contains(index), index <= options.probes.count else { return false }
        storeProbe(candidate, at: index)
        return true
    }

    private func storeProbe(_ candidate: FieldProbe, at index: Int) {
        probeHint = nil
        if index == options.probes.count { options.probes.append(candidate) }
        else { options.probes[index] = candidate }
        nextPin = 1 - index
    }

    func placeExampleProbes(owner: UUID? = nil) {
        guard options.showSection, options.probes.isEmpty, acceptsProbeInput(owner),
              frame.state.trackingState == .tracked, let a = FieldProbe([0.8, 0, 0]),
              let b = FieldProbe([0, 0.8, 0]) else { return }
        storeProbe(a, at: 0)
        storeProbe(b, at: 1)
    }

    func clearProbes(owner: UUID? = nil) {
        guard owner == nil || owner == probeOwner else { return }
        let refit = isReplay && !options.showSection && !options.probes.isEmpty && camera == fittedCameras[true]
        options.probes = []
        nextPin = 0
        probeHint = nil
        if refit { camera = fittedCamera() }
    }

    func dismissNotice() { live.dismissNotice() }

    func canReview(_ take: SpatialTake) -> Bool {
        !suspended && !live.recordingActive && live.recording == take
    }

    func stopRecording() {
        guard isHardware, live.recordingActive else { return }
        live.stopRecording(at: CACurrentMediaTime())
    }

    func startRecording(replacing previous: SpatialTake? = nil) {
        // A different window may have started or finished a take since
        // this confirmation appeared. Never stop or replace that capture.
        guard isHardware, !suspended, !live.recordingActive, previous == live.recording else { return }
        let now = CACurrentMediaTime()
        if live.sample(at: now, relative: false).state.trackingState == .tracked {
            openings.cancelAll()
            live.arm(at: now)
        } else {
            issue = "Wait for a tracked pose before starting a recording."
        }
    }

    var recordingLabel: String {
        guard let recorder = live.recorder else { return "Waiting for the next pose…" }
        let elapsed = max(0, frame.time - recorder.start)
        if elapsed < 1 { return "Recording · Hold still" }
        return String(format: "Recording   %.1f / 60 s", elapsed)
    }

    func evaluate() {
        guard !evaluating else { return }
        evaluating = true
        evaluation = Task { [weak self] in
            do {
                let rows = try await ValidationResult.runAll()
                try Task.checkCancellation()
                self?.results = rows
            } catch is CancellationError { return }
            catch { self?.issue = error.localizedDescription }
            self?.evaluating = false
        }
    }

    func cancelEvaluation() {
        evaluation?.cancel()
        evaluation = nil
        evaluating = false
    }

    func restartInput(resetCamera: Bool = true) {
        openings.cancelReview()
        clearLive()
        manual = ManualTrackingDriver(at: CACurrentMediaTime())
        resetRendering()
        if resetCamera { resetView() }
        #if os(visionOS)
        provider.stop()
        if isHardware && sceneInstalled && !suspended {
            provider.start(kind: reference, highRate: highRate, receive: { [weak self] event, delivery, offset in
                guard let self else { return }
                self.receive(event, receivedAt: delivery, mappedClock: self.provider.mappedClock,
                             perceivedOffsetMM: offset)
            }, onInterrupt: { [weak self] in
                self?.clearLive()
                self?.resetRendering()
            })
        }
        #endif
        display?.paused = suspended || isHardware
        tick(at: CACurrentMediaTime(), force: true)
    }

    func receive(_ event: SensorEvent, receivedAt: Double? = nil, mappedClock: Bool = false,
                 perceivedOffsetMM: Float? = nil) {
        let interval = FieldTrace.begin("Receive observation")
        defer { interval?.end() }
        let prior = live.count
        let previousFilter = live.filter
        live.consume(event, receivedAt: receivedAt, mappedClock: mappedClock)
        guard prior != live.count else { return }
        if isHardware && !suspended { display?.paused = false }
        let timestamp = switch event {
        case .update(let observation): observation.timestamp
        case .removed(_, let time): time
        }
        diagnostics.record(live.decision, at: timestamp, receivedAt: receivedAt,
                           perceivedOffsetMM: perceivedOffsetMM)
        if previousFilter.activeID != live.filter.activeID || live.decision == .acquired {
            displayedAnchor = nil
            needsLiveFit = isHardware && live.filter.activeID != nil
            fittedLiveCamera = nil
            clearProbes()
            // A new anchor can still refer to the same trained object.
            // Provider and scene resets always discard its geometry.
            resetRendering(keepingReferenceGeometry: isHardware)
        } else if isHardware, live.decision == .reacquired,
                  previousFilter.sample(at: timestamp).trackingState == .lost {
            // Sensor updates can span a full loss between two display ticks.
            needsLiveFit = true
        }
    }

    private func replaceProbeOwner() {
        #if os(visionOS)
        // Change RealityKit targets before SwiftUI binds the new tap gesture.
        renderer.retireProbeTargets()
        #endif
        probeOwner = UUID()
    }

    private func clearLive(interruption: String? = nil) {
        diagnostics = LiveDiagnostics()
        metrics = .init()
        live.clearSource(at: CACurrentMediaTime(), parameters: parameters, interruption: interruption)
        displayedAnchor = nil
        replaceProbeOwner()
        needsLiveFit = false
        fittedLiveCamera = nil
        if isHardware { display?.paused = true }
        if !isReplay {
            clearProbes()
            frame = live.sample(at: CACurrentMediaTime(), relative: isHardware)
        }
    }

    private func resetRendering(keepingReferenceGeometry: Bool = false) {
        previousTime = nil
        #if os(visionOS)
        renderer.reset(keepingReferenceGeometry: keepingReferenceGeometry)
        #endif
    }

    func tick(at now: Double, force: Bool = false) {
        guard !suspended else { return }
        if isReplay {
            let observed = movie?.update(loops: transport.loops)
            // Failure can detach the movie synchronously during update.
            let time = movie?.time(at: observed) ?? transport.time(at: now)
            if movie == nil && time >= replay.duration && !transport.loops && playing {
                transport.pause(at: now)
            }
            if force || frame.time != time || previousTime == nil {
                if inspectingPose && time != frame.time { closeUp = nil }
                if let previousTime, time < previousTime { resetRendering() }
                previousTime = time
                frame = replay.sample(at: time)
            }
            if !playing && movie?.target == nil { display?.paused = true }
        } else {
            if mode == .manualScripted, let event = manual.event(at: now, visible: manualVisible) {
                receive(event)
            }
            if live.needsStop(at: now) { live.endIfNeeded(at: now) }
            let idle = frame.state.trackingState == .lost || frame.state.trackingState == .notSeen
            // Keep age and the recording clock moving slowly when the scene is
            // static. Publish the first valid observation immediately.
            guard force || live.count != 0 || frame.state.trackingState != .notSeen else { return }
            if !force && idle && live.count == frame.index && now - frame.time < 0.1 { return }
            frame = live.sample(at: now, relative: isHardware)
            if displayedAnchor == nil, let id = live.filter.activeID {
                replaceProbeOwner()
                displayedAnchor = id
            }
            fitLivePreviewIfNeeded()
            if let published = diagnostics.sample(frame) { metrics = published }
            // Provider events and Show box can wake the display. Let the
            // eight-second diagnostics history expire before going idle.
            if (isHardware || !manualVisible) && !live.recordingActive && diagnostics.canSleep {
                display?.paused = true
            }
        }
    }

    #if os(visionOS)
    #if compiler(>=6.2)
    @available(visionOS 26.0, *)
    func recenter(_ phase: WorldRecenterPhase, owner: UUID) {
        guard sceneInstalled, renderer.presentation == owner, hasVisibleWindow,
              isHardware, !suspended, provider.error == nil else { return }
        switch phase {
        case .began:
            // The space is fading out, still in the old coordinate system.
            // Disconnect now so queued updates cannot cross the origin change.
            provider.stop()
            clearLive(interruption: "Recording stopped because the space recentered.")
            resetRendering()
        case .ended:
            // Reacquire instead of interpreting a frame change as object motion.
            // Backgrounding or closing during the fade uses the regular resume path.
            restartInput()
        @unknown default: break
        }
    }
    #endif

    func installed() {
        sceneInstalled = true
        compact = true
        space = .open
        if hasVisibleWindow { restartInput(resetCamera: !isReplay) }
    }

    func closeSpace(using dismiss: DismissImmersiveSpaceAction) async {
        guard hasVisibleWindow, space == .open, let owner = renderer.presentation else { return }
        space = .closing
        await dismiss()
        // The last controls window can disappear during dismissal. If the
        // system kept this scene open, leave its controls usable. Only the
        // scene's own disappearance is authoritative for teardown.
        if space == .closing && renderer.presentation == owner { space = .open }
    }

    func uninstalled() {
        sceneInstalled = false
        space = .closed
        provider.stop()
        clearLive()
        renderer.reset()
    }

    func updateScene() {
        guard sceneInstalled, hasVisibleWindow, !suspended else { return }
        let now = CACurrentMediaTime()
        let interval = FieldTrace.begin("Update RealityKit scene")
        defer { interval?.end() }
        let sample: ReplayFrame
        if isReplay {
            sample = replay.sample(at: movie?.time ?? transport.time(at: now))
        } else {
            sample = live.sample(at: now, relative: false)
        }
        renderer.update(state: sample.state, debugOptions: debug, options: options,
                        isSynthetic: !isHardware, lossDuration: parameters.temporaryLossDuration,
                        analytic: analytic || options.showSection, now: sample.time, reference: sample.reference,
                        placement: isReplay ? replayPlacement : .identity)
        if isHardware && renderer.occlusion.enabled {
            renderer.updateOcclusion(frame: sample, anchorID: live.filter.activeID,
                                     options: options, analytic: analytic, source: provider.modelURL)
        }
    }
    #endif
}
