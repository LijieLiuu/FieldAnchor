import Foundation
import Testing
@testable import FieldAnchor

@Suite("Desktop studio transitions")
@MainActor struct StudioTests {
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
