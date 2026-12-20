import Foundation
import Testing
@testable import FieldAnchor

@Suite("Desktop studio transitions")
@MainActor struct StudioTests {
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
