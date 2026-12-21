import Foundation
import Testing
import simd
@testable import FieldAnchor

@Suite("Desktop studio transitions")
@MainActor struct StudioTests {
    @Test func lateOpeningResultCannotCloseAReplacementSpace() {
        let first = UUID(), second = UUID()
        var space = AppModel.Presentation.opening(first)
        #expect(space.isOpening)
        let cancelled = space.cancelOpening(first)
        #expect(cancelled)
        #expect(space == .closed)
        #expect(!space.isOpening)

        // Simulate a retry before the original window receives its result.
        space = .opening(second)
        let stale = space.cancelOpening(first)
        #expect(!stale)
        #expect(space == .opening(second))
        let current = space.cancelOpening(second)
        #expect(current)
        for state in [AppModel.Presentation.closed, .open, .closing] {
            space = state
            let late = space.cancelOpening(second)
            #expect(!late)
            #expect(space == state)
        }
    }

    @Test func aTuningSheetCannotChangeAReplacementTakeOrAnotherWindowsSettings() {
        let studio = AppModel()
        studio.startDemo(.rotation)
        let draft = StabilizerPreset.smooth.parameters
        let first = TuningSelection(studio)
        studio.startDemo(.rotation)
        #expect(first.parameters == studio.parameters)
        #expect(!first.isCurrent(in: studio))
        first.apply(draft, to: studio)
        #expect(studio.parameters == .defaults)

        let otherWindow = TuningSelection(studio)
        var updated = studio.parameters
        updated.turnModel = .sustained
        studio.apply(updated)
        #expect(!otherWindow.isCurrent(in: studio))
        otherWindow.apply(draft, to: studio)
        #expect(studio.parameters == updated && studio.replay.parameters == updated)
    }

    @Test func tuningSurvivesSeekingButStopsAtAnInputChange() {
        let studio = AppModel()
        studio.startDemo(.rotation)
        let edit = TuningSelection(studio)
        studio.seek(2.1)
        #expect(edit.isCurrent(in: studio))
        edit.apply(StabilizerPreset.smooth.parameters, to: studio)
        #expect(studio.parameters == StabilizerPreset.smooth.parameters)
        let another = TuningSelection(studio)
        studio.select(.manualScripted)
        #expect(!another.isCurrent(in: studio))
        another.apply(.defaults, to: studio)
        #expect(studio.parameters == StabilizerPreset.smooth.parameters)
        studio.disappear()
    }

    @Test func aRetainedBackgroundWindowCannotHideRecoveryOrResumePlayback() {
        let studio = AppModel()
        let a = UUID(), b = UUID()
        studio.connectWindow(a, autoplay: true, visible: false)
        #expect(!studio.hasVisibleWindow && !studio.playing)
        studio.window(a, visible: true)
        studio.startDemo(.blind)
        studio.window(a, visible: false)
        #expect(!studio.hasVisibleWindow)
        studio.play()
        #expect(!studio.playing)
        studio.window(a, visible: true)
        #expect(studio.hasVisibleWindow && !studio.playing)
        studio.window(a, visible: false)
        studio.connectWindow(b, autoplay: true)
        #expect(studio.hasVisibleWindow && !studio.playing && studio.frame.time == 2.5)
        #expect(!studio.disconnectWindow(b) && !studio.hasVisibleWindow)
        #expect(studio.disconnectWindow(a))
        studio.window(a, visible: true)
        #expect(!studio.hasVisibleWindow)
    }

    @Test func onlyLastWindowSuspendsAndAReplacementRestoresThePlayheadPaused() {
        let studio = AppModel()
        let a = UUID(), b = UUID()
        studio.connectWindow(a, autoplay: false)
        studio.connectWindow(b, autoplay: true)
        studio.startDemo(.blind)
        studio.window(a, visible: false)
        #expect(!studio.disconnectWindow(a) && studio.hasVisibleWindow)
        studio.step(1)
        let afterStep = studio.frame.time
        #expect(afterStep > 2.5)
        #expect(studio.disconnectWindow(b) && !studio.hasVisibleWindow)
        studio.step(1)
        #expect(studio.frame.time == afterStep)
        let c = UUID()
        studio.connectWindow(c, autoplay: true)
        #expect(studio.hasVisibleWindow && !studio.playing && studio.frame.time == afterStep)
        studio.step(-1)
        #expect(studio.frame.time == 2.5)
        #expect(studio.disconnectWindow(c))
    }

    @Test func examplesResetTuningStartPausedAndShareAComparisonAxis() throws {
        let model = AppModel()
        model.options = StageOptions(showField: false, showReference: false, showRaw: false)
        model.camera.zoom = 1.7
        model.setRate(0.5)
        var tuned = StabilizerParameters.defaults
        tuned.temporaryLossDuration = 0.1
        model.apply(tuned)
        for example in StudioDemo.allCases {
            model.startDemo(example)
            #expect(model.preset == .balanced && !model.playing && model.rate == 1)
            #expect(model.scenario == example.cue.scenario && model.frame.time == example.cue.time)
            #expect(model.options.showRaw && model.options.showReference && model.options.showField)
            #expect(model.camera.zoom == 1)
            switch example {
            case .blind:
                #expect(model.frame.state.trackingState == .temporarilyLost && model.showingHold)
                for measure in ReplayAnalysis.Metric.allCases {
                    model.plotMetric = measure
                    let limit = model.plotLimit
                    model.select(.hiddenMotion, preservingTime: true)
                    #expect(model.plotLimit == limit && model.plotMetric == measure)
                    #expect(model.compareHold && model.frame.time == 2.5)
                    model.select(.hiddenStop, preservingTime: true)
                    #expect(model.plotLimit == limit && model.compareHold)
                }
            case .delay:
                #expect(model.plotMetric == .error && model.showingHold)
                #expect(model.replay.take.frames[model.frame.index].deliveryOffsetUs == 80_000)
            case .rotation:
                #expect(model.plotMetric == .angleCorrection && model.frame.decision == .outlier)
            case .stereo:
                #expect(model.frame.time == 1.6 && model.frame.state.trackingState == .tracked)
                #expect(!model.options.showSection)
            case .probes:
                let probes = model.options.probes
                try #require(model.options.showSection && probes.count == 2)
                #expect(abs(probes[0].magnitude / probes[1].magnitude - 2) < 0.00001)
                model.placeExampleProbes()
                #expect(model.options.probes == probes)
            }
        }
        model.select(.steadyOrbit, autoplay: false)
        #expect(!model.playing && model.frame.time == 0)
        #expect(model.options.probes.isEmpty && !model.options.showSection)
    }

    @Test func pairKeepsTheSamePlayheadAndCausalPose() throws {
        let model = AppModel()
        model.seek(1.5)
        model.options.showSection = true
        model.pin(FieldProbe([0.5, 0.6, 0]))
        model.camera.azimuth = 0.67
        model.camera.zoom = 1.14
        let view = model.camera
        let pins = model.options.probes
        model.seek(2.5)
        let initial = model.frame
        model.select(.hiddenMotion, preservingTime: true)
        #expect(model.camera == view)
        #expect(model.options.probes == pins && model.options.showSection)
        #expect(model.frame.time == initial.time)
        #expect(model.frame.state.displayWorldTransform == initial.state.displayWorldTransform)
        #expect(!model.playing && (model.frame.positionErrorMM ?? 0) > 110)
        model.step(1)
        #expect(model.frame.index == 76)
        #expect(model.frame.state.trackingState == .tracked)
        model.step(-1)
        #expect(model.frame.index == 75)
        #expect(model.frame.state.trackingState == .temporarilyLost)
        model.seek(.infinity)
        #expect(model.frame.index == 75)
        model.seek(model.replay.duration)
        #expect(model.frame.index == 240 && !model.playing)
    }

    @Test func retuningDoesNotAccumulateCorrectionOrReviveStaleProbes() throws {
        let model = AppModel()
        model.seek(1.75)
        let state = model.frame.state
        model.pin(FieldProbe([0.5, 0.7, 0]))
        model.pin(FieldProbe([0.5, 0.8, 0]))
        #expect(model.options.probes.count == 2)
        model.apply(StabilizerPreset.smooth.parameters)
        model.apply(.defaults)
        #expect(model.frame.time == 1.75)
        #expect(model.frame.state.displayWorldTransform == state.displayWorldTransform)
        model.seek(4.4)
        let probes = model.options.probes
        model.pin(FieldProbe([0.5, 1, 0]))
        #expect(model.options.probes == probes && model.probeHint != nil)
        model.select(.manualScripted)
        #expect(model.options.probes.isEmpty)
        model.select(.replayScenario)
        #expect(!model.playing && model.frame.time == 4.4)
    }

    @Test func liveTuningDefersHiddenWorkAndReusesUnchangedReplay() {
        let studio = AppModel()
        studio.startDemo(.delay)
        let previous = studio.analysis.id
        studio.select(.manualScripted)
        studio.apply(StabilizerPreset.smooth.parameters)
        #expect(studio.analysis.id == previous && studio.live.filter.parameters == StabilizerPreset.smooth.parameters)
        studio.apply(.defaults)
        studio.select(.replayScenario)
        #expect(studio.analysis.id == previous && studio.frame.time == 4.5)
        studio.select(.manualScripted)
        studio.apply(StabilizerPreset.responsive.parameters)
        studio.select(.replayScenario)
        #expect(studio.analysis.id != previous && studio.replay.parameters == StabilizerPreset.responsive.parameters)
        #expect(studio.frame.time == 4.5 && !studio.playing)
        #expect(studio.frame.state.displayWorldTransform == studio.replay.sample(at: 4.5).state.displayWorldTransform)
    }

    @Test func firstLivePoseFitsTheReferenceOncePerAnchor() {
        let model = AppModel()
        model.select(.objectTracking)
        let center = SIMD3<Float>(0, 0.164, 0)
        let extent = SIMD3<Float>(0.2, 0.328, 0.074)
        let id = UUID()
        func deliver(_ t: Double, id: UUID, x: Float = 0) {
            model.receive(.update(.init(kind: .box, observationID: id, timestamp: t,
                rawWorldTransform: .worldUp(position: [x, 1.2, -0.8], yaw: 0),
                rawBoundingBoxCenter: center, rawBoundingBoxExtent: extent, isCurrentlyDetected: true)),
                receivedAt: t)
            model.tick(at: t, force: true)
        }
        deliver(1, id: id)
        let camera = model.camera
        let view = camera.projection(in: CGSize(width: 1280, height: 720))
        let top = SpatialTake.stageOrigin + center + SIMD3<Float>(0, extent.y * 1.45, 0)
        #expect(view.point(top).y > 0)
        model.camera.zoom = 1.35
        deliver(1.04, id: id, x: 0.01)
        #expect(model.camera.zoom == 1.35)
        model.receive(.removed(id, 1.05))
        deliver(1.1, id: UUID())
        #expect(model.camera == camera)
    }

    private func livePreview() -> AppModel {
        let studio = AppModel()
        studio.select(.objectTracking)
        studio.receive(.update(observation(1)), receivedAt: 1)
        studio.tick(at: 1, force: true)
        return studio
    }

    @Test(arguments: [false, true])
    func expiredAnchorReturningOutsideThePreviewRefitsOnlyTheCamera(behind: Bool) {
        let studio = livePreview()
        let view = studio.camera.projection(in: CGSize(width: 1280, height: 720))
        let original = observation(1).rawWorldTransform.translation
        let offset = behind ? view.toward * 1.5 : SIMD3<Float>(-1.2, 0, 0)
        let pose = simd_float4x4.worldUp(position: original + offset, yaw: 0)
        // No intermediate display tick. A second update can arrive before
        // the first display refresh after the loss.
        for time in [3.0, 3.02] {
            studio.receive(.update(observation(time, transform: pose)), receivedAt: time)
        }
        studio.tick(at: 3.02, force: true)
        let state = studio.frame.state
        let center = state.displayWorldTransform.transformPoint(state.rawBoundingBoxCenter)
        if behind { #expect(view.depth(center) < 0) }
        else { #expect(view.point(center).x < 0) }
        #expect(studio.camera.focus == center)
        #expect(studio.live.previewOrigin == original)
        #expect(studio.live.sample(at: 3.02, relative: false).state.displayWorldTransform == pose)
    }

    @Test(arguments: [(1.45, Float(-1.2)), (1.75, Float(-1.2)), (3.0, Float(0.12))])
    func briefGapsAndVisibleReturnsKeepLiveFraming(time: Double, x: Float) {
        let studio = livePreview()
        let camera = studio.camera
        studio.receive(.update(observation(time, x: x)), receivedAt: time)
        studio.tick(at: time, force: true)
        #expect(studio.frame.decision == .reacquired)
        #expect(studio.camera == camera)
    }

    @Test(arguments: [false, true])
    func fullyLostLiveAnchorKeepsManualOrbitOrZoom(zoom: Bool) {
        let studio = livePreview()
        if zoom { studio.camera.zoom = 1.2 }
        studio.receive(.update(observation(3, x: -1.2)), receivedAt: 3)
        // A gesture can also arrive between the sensor event and display.
        if !zoom { studio.camera.azimuth += 0.2 }
        let camera = studio.camera
        studio.tick(at: 3, force: true)
        #expect(studio.frame.decision == .reacquired)
        #expect(studio.camera == camera)
    }

    private func tiltedBox(_ angle: Float) throws -> PreparedReplay {
        var parameters = StabilizerParameters.defaults
        parameters.fullOrientation = true
        let pose = SpatialTake.Pose(position: .zero, rotation: simd_quatf(angle: angle, axis: [1, 0, 0]).vector)
        let take = try SpatialTake(source: .arkit, kind: .box, center: [0, 0.1636754, 0],
                                   extent: [0.20, 0.3273508, 0.074], parameters: parameters,
                                   frames: [0, 1_000_000].map {
            .init(timeUs: $0, event: .pose, observation: pose, reference: nil)
        })
        return PreparedReplay(take)
    }

    @Test func responsePresetsPreserveTheObjectOrientationSetting() throws {
        let studio = AppModel()
        studio.install(try tiltedBox(.pi / 6), name: "Tilted box")
        for preset in StabilizerPreset.allCases {
            studio.apply(preset.response(for: studio.parameters))
            #expect(studio.preset == preset && studio.parameters.fullOrientation)
            #expect(StabilizerPreset.matching(studio.parameters) == preset)
            var custom = studio.parameters
            custom.predictionLeadTime = 0.012345
            #expect(StabilizerPreset.matching(custom) == nil)
            #expect(studio.ignoredTiltDegrees == nil && studio.orientationLabel == "Full 3D")
            let correction = try #require(studio.frame.state.centerCorrectionMM)
            #expect(correction < 0.001)
        }
        studio.apply(.defaults)
        let tilt = try #require(studio.ignoredTiltDegrees)
        let center = try #require(studio.frame.state.centerCorrectionMM)
        #expect(abs(tilt - 30) < 0.01 && studio.orientationLabel == "Upright")
        #expect(studio.frame.state.correctionMM == 0)
        #expect(abs(center - 84.72) < 0.02)
        studio.startDemo(.rotation)
        #expect(!studio.parameters.fullOrientation && studio.orientationLabel == "Full 3D")
        #expect(studio.ignoredTiltDegrees == nil)
        studio.startDemo(.blind)
        #expect(studio.frame.state.trackingState == .temporarilyLost && studio.ignoredTiltDegrees == nil)
    }

    @Test(arguments: [false, true])
    func retuningRespectsAutomaticAndManualFraming(manual: Bool) throws {
        let studio = AppModel()
        studio.install(try tiltedBox(.pi / 4), name: "Tilted box")
        if manual { studio.camera.zoom = 1.12; studio.camera.azimuth += 0.17 }
        let initial = studio.camera
        studio.apply(.defaults)
        #expect(studio.camera == (manual ? initial : StageCamera(preview: studio.replay)))
        studio.toggleSection()
        #expect(studio.camera == (manual ? initial : StageCamera(preview: studio.replay, section: true)))
        studio.placeExampleProbes()
        studio.toggleSection()
        studio.apply(studio.replay.take.parameters)
        #expect(studio.camera == (manual ? initial : StageCamera(preview: studio.replay, section: true)))
        studio.clearProbes()
        #expect(studio.camera == initial)
    }

    @Test func displayOnlyRetuningFitsTheWholeSectionOnALateRisingTrack() throws {
        var settings = StabilizerParameters.defaults
        settings.predictionLeadTime = 0
        settings.maxPredictionStepMeters = 0
        var frames: [SpatialTake.Frame] = []
        for i in 0...10 {
            let p = SpatialTake.Pose(position: [0, Float(i) * 0.03, 0], rotation: [0, 0, 0, 1])
            frames.append(.init(timeUs: i * 100_000, event: .pose, observation: p,
                                reference: nil, sensorTimeUs: i * 100_000 - 80_000))
        }
        let take = try SpatialTake(source: .arkit, kind: .box, center: [0, 0.06, 0],
                                   extent: [0.18, 0.12, 0.18], parameters: settings,
                                   frames: frames, timing: .provider)
        let studio = AppModel()
        studio.install(PreparedReplay(take), name: "Rising box", time: take.duration)
        settings.predictionLeadTime = 0.25
        settings.maxPredictionStepMeters = 0.2
        studio.apply(settings)
        studio.toggleSection()
        let pose = studio.frame.state.displayWorldTransform
        let rim = pose.transformPoint(take.center + [0, 1.45 * take.extent.max(), 0])
        let projection = studio.camera.projection(in: CGSize(width: 1280, height: 720))
        #expect(projection.point(rim).y > 16)
        #expect(studio.camera == StageCamera(preview: studio.replay, section: true))
    }

    @Test func fittedCamerasFollowTheLatestReconstructionAndRespectManualZoom() {
        let studio = AppModel()
        for demo in [StudioDemo.blind, .rotation, .delay] {
            studio.startDemo(demo)
            #expect(studio.camera == StageCamera(preview: studio.replay))
            studio.toggleSection()
            #expect(studio.camera == StageCamera(preview: studio.replay, section: true))
            studio.camera.zoom = 1.4
            studio.toggleSection()
            #expect(studio.camera.zoom == 1.4)
            studio.apply(StabilizerPreset.smooth.parameters)
            studio.resetView()
            #expect(studio.camera == StageCamera(preview: studio.replay))
        }
    }

    @Test(arguments: [false, true])
    func disablingTheSectionKeepsOuterPinsInView(manualZoom: Bool) throws {
        let model = AppModel()
        model.select(.microJitter, autoplay: false)
        let original = model.camera
        model.toggleSection()
        let wide = model.camera
        let pin = try #require(FieldProbe([0, 1.42, 0]))
        model.pin(pin)
        model.toggleSection()
        #expect(!model.options.showSection && model.options.probes == [pin])
        #expect(model.camera == wide)
        model.resetView()
        let view = model.camera.projection(in: CGSize(width: 1280, height: 720))
        #expect(view.point(pin.position(in: model.frame.state)).y >= 17.6)
        if manualZoom { model.camera.zoom = 1.25 }
        let beforeClear = model.camera
        model.clearProbes()
        #expect(model.camera == (manualZoom ? beforeClear : original))
    }

    @Test func evaluationPublishesWithoutTakingOverPlayback() async throws {
        let model = AppModel()
        model.seek(4.7)
        model.evaluate()
        for _ in 0..<500 where model.evaluating { try await Task.sleep(for: .milliseconds(10)) }
        #expect(model.results.count == ValidationResult.pairCount)
        #expect(!model.playing && model.frame.time == 4.7)
    }

    @Test func installingShortTakeWhileSuspendedKeepsValidEventIndex() throws {
        let model = AppModel()
        model.seek(7.93)
        model.suspend()
        var capture = try TakeRecorder(first: observation(0), parameters: .defaults)
        try capture.append(observation(0.1))
        model.install(PreparedReplay(try capture.finish()), name: "Replacement")
        model.step(-1)
        #expect(model.frame.index == 0 && model.frame.time == 0)
        model.resume()
        model.step(1)
        #expect(model.frame.index == 1 && model.frame.time == 0.1)
        #expect(!model.playing)
    }

    @Test func badFileDoesNotDestroyCurrentTake() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".json")
        try Data("{}".utf8).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let model = AppModel()
        model.seek(2.5)
        let before = model.replay.take
        model.files.open(url, in: model)
        for _ in 0..<100 where model.files.activity != nil { try await Task.sleep(for: .milliseconds(10)) }
        #expect(model.files.problem != nil)
        #expect(model.replay.take == before)
        #expect(model.frame.time == 2.5)
    }
}
