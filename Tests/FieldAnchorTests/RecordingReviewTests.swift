import Foundation
import QuartzCore
import Testing
@testable import FieldAnchor

@Suite("Reviewing an in-memory recording", .serialized)
@MainActor struct RecordingReviewTests {
    /// Exercise the app's capture path with generated provider times. The
    /// short run has two real poses. The long run fills the recording buffer.
    private func capture(_ studio: AppModel, count: Int = 32, amplitude: Float = 0.05) throws -> SpatialTake {
        studio.select(.objectTracking)
        let now = CACurrentMediaTime()
        studio.receive(.update(observation(now)), receivedAt: now)
        studio.startRecording(replacing: studio.live.recording)
        try #require(studio.live.armed)
        let start = CACurrentMediaTime() + 0.1
        for i in 0..<count {
            let t = Double(i) / 140
            studio.receive(.update(observation(start + t, x: amplitude * sin(Float(t)))),
                           receivedAt: start + t + 0.006)
        }
        studio.stopRecording()
        let take = try #require(studio.live.recording)
        try #require(take.frames.count == count && take.timing == .provider)
        return take
    }

    @Test(arguments: [2, 32, SpatialTake.maximumFrameCount])
    func recordingOpensAtZeroWithItsOriginalFilterAndAnalysis(count: Int) async throws {
        let studio = AppModel(), files = StudioFiles()
        defer { studio.disappear() }
        let take = try capture(studio, count: count)
        let replay = PreparedReplay(take)
        let reference = ReplayAnalysis(replay)
        studio.select(.hiddenMotion)
        studio.apply(StabilizerPreset.smooth.parameters)
        let prior = studio.takeID
        files.reviewRecording(take, in: studio)
        #expect(files.busy && files.activity == "Preparing recording")
        #expect(studio.takeID == prior && studio.playing)
        await files.waitForCurrentPreparation()
        #expect(files.canOpen && studio.issue == nil)
        #expect(studio.takeID != prior && studio.isReplay && !studio.playing)
        #expect(studio.title == "Last recording" && studio.source == "Recorded")
        #expect(studio.movie == nil && studio.scenario == nil)
        #expect(studio.replay.take == take && studio.live.recording == take)
        #expect(studio.parameters == take.parameters && studio.frame.time == 0)
        #expect(studio.analysis.correction.rms == reference.correction.rms)
        #expect(studio.analysis.deliveryOffsetMS.p95 == reference.deliveryOffsetMS.p95)
        #expect(studio.analysis.peak(.correction) == reference.peak(.correction))
        #expect(studio.camera == StageCamera(preview: replay))
        studio.seek(take.duration)
        #expect(studio.frame.state.displayWorldTransform == replay.sample(at: take.duration).state.displayWorldTransform)
    }

    @Test func preparedFramingReplacesOldPinsAndRemainsAutomaticForRetuning() async throws {
        let studio = AppModel(), files = StudioFiles()
        defer { studio.disappear() }
        let take = try capture(studio, count: 320, amplitude: 2)
        let expected = ReplayPlacement(take)
        try #require(expected != .identity)
        studio.startDemo(.probes)
        studio.camera.zoom = 1.25
        try #require(!studio.options.probes.isEmpty)
        files.reviewRecording(take, in: studio)
        await files.waitForCurrentPreparation()
        #expect(studio.options.probes.isEmpty && !studio.options.showSection)
        #expect(studio.replayPlacement == expected && studio.camera == StageCamera(preview: studio.replay))
        studio.requestRetune(StabilizerPreset.smooth.parameters)
        await studio.waitForRetune()
        #expect(studio.replayPlacement == expected && studio.camera == StageCamera(preview: studio.replay))
    }

    @Test func anObsoleteMenuCannotReplaceANewerRecordingOrInterruptCapture() async throws {
        let studio = AppModel(), files = StudioFiles()
        defer { studio.disappear() }
        let old = try capture(studio)
        studio.restartInput()
        let now = CACurrentMediaTime()
        studio.receive(.update(observation(now)), receivedAt: now)
        files.reviewRecording(old, in: studio)
        #expect(files.busy)
        studio.startRecording(replacing: old)
        #expect(!files.busy && studio.live.armed)
        files.reviewRecording(old, in: studio)
        #expect(!files.busy && studio.live.armed)
        let start = CACurrentMediaTime() + 0.05
        studio.receive(.update(observation(start)), receivedAt: start)
        studio.receive(.update(observation(start + 0.03, x: 0.01)), receivedAt: start + 0.03)
        studio.stopRecording()
        let fresh = try #require(studio.live.recording)
        try #require(fresh != old)
        let other = StudioFiles()
        other.reviewRecording(fresh, in: studio)
        files.reviewRecording(old, in: studio)
        #expect(other.busy && !files.busy)
        await other.waitForCurrentPreparation()
        #expect(studio.replay.take == fresh && studio.live.recording == fresh)
    }

    @Test func cancelledAndDeferredReviewsCannotOutliveTheirSession() async throws {
        let studio = AppModel(), owner = StudioFiles(), pending = StudioFiles()
        defer { studio.disappear() }
        let take = try capture(studio)
        let id = studio.takeID
        for action in 0...3 {
            owner.reviewRecording(take, in: studio)
            studio.openings.begin(in: pending, identifyingMovie: true)
            await owner.waitForCurrentPreparation()
            try #require(owner.busy && studio.takeID == id)
            switch action {
            case 0: owner.cancel()
            case 1: owner.closeWindow()
            case 2: studio.restartInput()
            default:
                studio.suspend()
                owner.reviewRecording(take, in: studio)
                #expect(!owner.busy)
                studio.resume()
            }
            studio.openings.finish(in: pending)
            #expect(owner.canOpen && studio.isHardware && studio.takeID == id)
        }
        owner.reviewRecording(take, in: studio)
        studio.openings.begin(in: pending, identifyingMovie: true)
        await owner.waitForCurrentPreparation()
        studio.openings.finish(in: pending)
        #expect(owner.canOpen && studio.isReplay && studio.replay.take == take)
    }

    @Test func newSelectionsWinAndOtherWindowsKeepTheirExportSnapshots() async throws {
        let studio = AppModel(), a = StudioFiles(), b = StudioFiles()
        defer { studio.disappear() }
        let recording = try capture(studio)
        studio.startDemo(.blind)
        guard case let .export(export) = StudioSheet.exporting(studio) else {
            Issue.record("The active replay should be exportable")
            return
        }
        let json = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".json")
        defer { try? FileManager.default.removeItem(at: json) }
        try export.replay.take.encode().write(to: json)
        a.open(json, in: studio)
        b.reviewRecording(recording, in: studio)
        #expect(!a.busy && b.busy)
        a.open(json, in: studio)
        #expect(a.busy && !b.busy)
        await a.waitForCurrentPreparation()
        #expect(studio.replay.take == export.replay.take && a.canOpen && b.canOpen)
        a.reviewRecording(recording, in: studio)
        studio.select(.manualScripted)
        #expect(!a.busy && studio.mode == .manualScripted)
        b.saveTake(export.replay)
        b.reviewRecording(recording, in: studio)
        a.reviewRecording(recording, in: studio)
        await a.waitForCurrentPreparation()
        await b.waitForCurrentPreparation()
        let bytes = try #require(b.document?.data)
        #expect(try SpatialTake.decode(bytes) == export.replay.take)
        #expect(studio.replay.take == recording && a.canOpen)
        b.closeWindow()
    }
}
