import Foundation
import QuartzCore
import Testing
import simd
@testable import FieldAnchor

@Suite("Replay tuning ownership", .serialized)
@MainActor struct RetuneTests {
    private let smooth = StabilizerPreset.smooth.parameters
    private let responsive = StabilizerPreset.responsive.parameters

    /// Use the same path as an imported take, with no built-in scenario ID.
    private func loaded() throws -> AppModel {
        let studio = AppModel()
        let take = try TrackingScenario.phoneLift.makeTake(hz: 120)
        studio.install(PreparedReplay(take), name: "Phone", time: 1.234567)
        return studio
    }

    private func check(_ studio: AppModel, _ expected: StabilizerParameters) {
        let fresh = PreparedReplay(studio.replay.take, parameters: expected)
        let frame = fresh.sample(at: studio.frame.time)
        let analysis = ReplayAnalysis(fresh)
        #expect(!studio.retuning && studio.requestedParameters == expected)
        #expect(studio.parameters == expected && studio.replay.parameters == expected)
        #expect(studio.frame.index == frame.index && studio.frame.decision == frame.decision)
        #expect(studio.frame.state.displayWorldTransform == frame.state.displayWorldTransform)
        #expect(studio.analysis.markers == analysis.markers)
        #expect(studio.analysis.observedError.rms == analysis.observedError.rms)
        #expect(studio.analysis.angularError.p95 == analysis.angularError.p95)
        #expect(studio.analysis.correction.peak == analysis.correction.peak)
    }

    @Test func aBurstPublishesOnlyTheNewestSettingsAndPreservesSnapshots() async throws {
        let studio = try loaded()
        let initialID = studio.analysis.id
        guard case let .export(frozen) = StudioSheet.exporting(studio) else {
            Issue.record("Expected an export selection")
            return
        }
        let edit = TuningSelection(studio)
        let other = TuningSelection(studio)
        edit.apply(smooth, to: studio)
        #expect(studio.retuning && studio.parameters == .defaults)
        #expect(studio.analysis.id == initialID && studio.replay.parameters == .defaults)
        #expect(!other.isCurrent(in: studio))
        other.apply(responsive, to: studio)
        #expect(studio.requestedParameters == smooth)
        studio.play()
        #expect(StudioSheet.exporting(studio) == nil && studio.playing)
        studio.pause()

        for i in 0..<200 {
            studio.requestRetune(i.isMultiple(of: 2) ? responsive : smooth)
        }
        var turn = studio.requestedParameters
        turn.turnModel = .sustained
        studio.requestRetune(turn)
        let last = StabilizerPreset.responsive.response(for: studio.requestedParameters)
        studio.requestRetune(last)
        var invalid = smooth
        invalid.predictionLeadTime = .nan
        studio.requestRetune(invalid)
        #expect(studio.requestedParameters == last && last.turnModel == .sustained)
        #expect(studio.analysis.id == initialID)
        studio.seek(3.5)
        await studio.waitForRetune()
        check(studio, last)
        #expect(studio.frame.time == 3.5 && studio.frame.rejectedObservation)
        #expect(frozen.replay.parameters == .defaults && frozen.frame.time == 1.234567)
        guard case let .export(after) = StudioSheet.exporting(studio) else {
            Issue.record("Export should be enabled after applying the filter")
            return
        }
        #expect(after.replay.parameters == last && after.frame.time == 3.5)
    }

    @Test func restoreAndDirectEditsSupersedeWorkWithoutAnUnwantedInstall() async throws {
        let studio = try loaded()
        let id = studio.analysis.id
        studio.requestRetune(smooth)
        studio.requestRetune(studio.parameters)
        #expect(!studio.retuning)
        await studio.waitForRetune()
        #expect(studio.analysis.id == id)
        studio.requestRetune(responsive)
        studio.apply(smooth)
        let installed = studio.analysis.id
        await studio.waitForRetune()
        #expect(studio.analysis.id == installed)
        check(studio, smooth)

        // Interleave submissions with work already running on another executor.
        for i in 0..<20 {
            studio.requestRetune(i.isMultiple(of: 2) ? responsive : smooth)
            await Task.yield()
        }
        studio.requestRetune(.defaults)
        await studio.waitForRetune()
        check(studio, .defaults)
    }

    @Test func replacementAndLiveInputInvalidateEarlierJobs() async throws {
        let studio = try loaded()
        let previous = studio.takeID
        studio.requestRetune(responsive)
        let next = PreparedReplay(try TrackingScenario.delayedSlide.makeTake())
        studio.install(next, name: "Slide", time: 4.5)
        #expect(!studio.retuning && studio.takeID != previous)
        // Identical settings on a different source cannot reuse the old job.
        studio.requestRetune(responsive)
        await studio.waitForRetune()
        check(studio, responsive)
        #expect(studio.replay.take == next.take && studio.frame.time == 4.5)

        studio.requestRetune(.defaults)
        studio.select(.manualScripted)
        studio.requestRetune(smooth)
        #expect(!studio.retuning && studio.live.filter.parameters == smooth)
        await studio.waitForRetune()
        #expect(!studio.isReplay && studio.parameters == smooth)
        studio.select(.replayScenario)
        check(studio, smooth)
        studio.requestRetune(responsive)
        studio.startDemo(.blind)
        let limit = studio.plotLimit
        studio.requestRetune(smooth)
        #expect(!studio.retuning && studio.preset == .smooth)
        studio.requestRetune(.defaults)
        await studio.waitForRetune()
        #expect(studio.scenario == .hiddenStop && studio.plotLimit == limit)
    }

    @Test func anOngoingScrubAndManualCameraSurvivePublication() async throws {
        let studio = try loaded()
        studio.play()
        let drag = try #require(studio.beginScrub(in: studio.takeID))
        studio.requestRetune(smooth)
        studio.scrub(to: 2.701234, owner: drag)
        studio.toggleSection()
        studio.placeExampleProbes()
        studio.toggleSection()
        let pins = studio.options.probes
        #expect(pins.count == 2)
        await studio.waitForRetune()
        check(studio, smooth)
        #expect(studio.options.probes == pins && !studio.playing)
        #expect(studio.camera == StageCamera(preview: studio.replay, section: true))
        #expect(studio.frame.time == 2.701234)
        studio.finishScrub(drag, at: 2.8)
        #expect(studio.playing && studio.frame.time == 2.8)

        studio.pause()
        studio.seek(1.95)
        studio.requestRetune(responsive)
        studio.camera.azimuth += 0.15
        studio.camera.zoom = 1.3
        let overview = studio.camera
        studio.toggleCloseUp()
        studio.previewCamera.zoom = 1.5
        let close = studio.previewCamera
        let owner = studio.previewOwner
        await studio.waitForRetune()
        check(studio, responsive)
        #expect(studio.inspectingPose && studio.previewCamera == close)
        #expect(studio.previewOwner == owner && studio.camera == overview)
        studio.requestRetune(.defaults)
        studio.clearProbes()
        studio.resetView()
        await studio.waitForRetune()
        check(studio, .defaults)
        #expect(!studio.inspectingPose && studio.camera == StageCamera(preview: studio.replay))
    }

    @Test func onlyTheLastVisibleWindowCancelsPendingWork() async throws {
        let studio = try loaded()
        let a = UUID(), b = UUID()
        studio.connectWindow(a, autoplay: false)
        studio.connectWindow(b, autoplay: false)
        studio.requestRetune(smooth)
        studio.window(a, visible: false)
        #expect(!studio.disconnectWindow(a))
        await studio.waitForRetune()
        check(studio, smooth)
        let installed = studio.analysis.id
        studio.requestRetune(responsive)
        studio.window(b, visible: false)
        #expect(!studio.retuning)
        studio.requestRetune(responsive)
        studio.window(b, visible: true)
        await studio.waitForRetune()
        #expect(studio.analysis.id == installed && studio.parameters == smooth)
        studio.requestRetune(.defaults)
        #expect(studio.disconnectWindow(b))
        await studio.waitForRetune()
        #expect(!studio.retuning && studio.analysis.id == installed)
    }

    @available(macOS 26.0, *)
    @Test func theMovieKeepsItsPlayerAndExactSeekAcrossTuningAndRestore() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".mov")
        defer { try? FileManager.default.removeItem(at: url) }
        let full = try TrackingScenario.delayedSlide.makeTake()
        let take = try SpatialTake(source: full.source, kind: full.kind, center: full.center,
                                   extent: full.extent, parameters: full.parameters,
                                   frames: Array(full.frames.prefix(9)), timing: full.timing)
        let replay = PreparedReplay(take)
        try await TakeMovie(replay, format: .standard, width: 320).write(to: url)
        let studio = AppModel()
        defer { studio.disappear() }
        studio.install(replay, name: "Movie", file: ScopedFile(url))
        let movie = try #require(studio.movie)
        studio.setRate(0.25)
        studio.play()
        studio.requestRetune(responsive)
        studio.go(to: 0.143456, in: studio.takeID)
        await studio.waitForRetune()
        let deadline = ContinuousClock.now + .seconds(5)
        while movie.target != nil {
            try #require(ContinuousClock.now < deadline, "Seek did not complete")
            try await Task.sleep(for: .milliseconds(5))
        }
        studio.tick(at: CACurrentMediaTime())
        check(studio, responsive)
        #expect(studio.frame.time == 0.143456 && studio.movie === movie && !movie.playing)
        let seeks = movie.issuedSeeks
        studio.requestRetune(studio.replay.take.parameters)
        await studio.waitForRetune()
        check(studio, take.parameters)
        #expect(movie.issuedSeeks == seeks && movie.time == 0.143456 && studio.rate == 0.25)
    }
}
