import Foundation
import simd
import Testing
@testable import FieldAnchor

@Suite("Pose preview within an authored picture")
struct AuthoredIntervalTests {
    private func file() -> ScopedFile {
        .init(FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".mov"))
    }

    @Test func previewStaysOnTheActivePictureEvenWhenTheNextIsCloser() throws {
        let replay = PreparedReplay(try TrackingScenario.hiddenStop.makeTake())
        let held = AuthoredInterval(file: file(), format: .spatial, replay: replay, time: 1.623456)
        #expect(held.number == 49 && held.hasNext && held.paused == 1_623_456)
        #expect(held.paused - held.first == 23_456 && held.boundary - held.paused == 9_877)
        #expect(held.cursor(at: 0) == 1_600_000 && held.cursor(at: 1) == 1_633_332)
        #expect(held.motion(at: held.first)?.centerMM == 0)
        let motion = try #require(held.motion(at: held.paused))
        #expect(abs(motion.centerMM - 7.0) < 0.05 && motion.degrees < 0.05)
        #expect(held.motion(at: held.boundary) == nil)
        for fraction in [-1, 0, 0.3, 0.5, 0.99, 1, 2, .nan, .infinity] {
            let us = held.cursor(at: fraction)
            let timing = MovieFrameTime(at: Double(us) / 1_000_000, duration: replay.duration)
            #expect(timing.index == held.number - 1)
            if !fraction.isFinite { #expect(us == held.paused) }
        }
    }

    @Test func aFrozenPictureCanShowPredictionWithoutNewReports() throws {
        let replay = PreparedReplay(try TrackingScenario.hiddenStop.makeTake())
        let held = AuthoredInterval(file: file(), format: .spatial, replay: replay, time: 1.623456)
        let change = try #require(held.centerChange(at: held.paused))
        #expect(held.number == 49 && held.lastReport == nil)
        #expect(change.events == 0 && change.updatesMM == 0)
        #expect(change.prediction == change.total)
        let shift = try #require(change.predictionMM)
        #expect(abs(shift - 7.0367) < 0.001)
        #expect(held.centerChange(at: held.first - 1) == nil)
        #expect(held.centerChange(at: held.boundary) == nil)
        #expect(replay.centerChange(from: 1, to: 0) == nil)
        #expect(replay.centerChange(from: .nan, to: 1) == nil)
        #expect(replay.centerChange(from: 0, to: .infinity) == nil)
    }

    @Test(arguments: [StabilizerPreset.smooth.parameters, .defaults])
    func threeReportsInOnePictureMatchATruncatedPrefixEvenAfterRetuning(_ preset: StabilizerParameters) throws {
        let take = try TrackingScenario.delayedSlide.makeTake(hz: 100)
        let saved = PreparedReplay(take)
        var settings = preset
        settings.predictionLeadTime = 0.064
        let edited = PreparedReplay(retuning: saved, parameters: settings)
        let image = AuthoredInterval(file: file(), format: .standard, replay: edited, time: 4.523456)
        let latest = try #require(image.lastReport)
        #expect(image.first == 4_500_000 && latest == 4_530_000)
        #expect(image.centerChange(at: latest - 1)?.events == 2)
        #expect(image.centerChange(at: latest)?.events == 3)
        let initial = edited.index(at: 4.5)
        var prefix = Array(take.frames[...initial])
        prefix.append(.init(timeUs: 4_550_000, event: .end, observation: nil,
                            reference: take.frames[initial + 5].reference))
        let truncated = try SpatialTake(source: take.source, kind: take.kind, center: take.center,
                                        extent: take.extent, parameters: settings, frames: prefix, timing: take.timing)
        let frozen = PreparedReplay(truncated)
        for tick in [image.first, image.paused, latest - 1, latest, image.last] {
            let change = try #require(image.centerChange(at: tick))
            let expected = frozen.sample(at: Double(tick) / 1e6)
            #expect(change.forecast.displayWorldTransform == expected.state.displayWorldTransform)
            #expect(change.forecast.lastSeenTimestamp == expected.state.lastSeenTimestamp)
            #expect(change.start.index == initial)
            #expect(change.end.index == initial + change.events)
            let x = try #require(change.prediction), y = try #require(change.updates), z = try #require(change.total)
            #expect(simd_distance(x + y, z) * 1_000 < 0.002)
            let movement = try #require(image.motion(at: tick))
            #expect(movement.centerMM == change.totalMM)
        }
    }

    @Test func reportsCountRejectionsButNeverTheStopMarker() throws {
        var recorder = try TakeRecorder(first: observation(0), parameters: .defaults, receivedAt: 0)
        try recorder.append(observation(0.006, x: 0.006), receivedAt: 0.009)
        try recorder.append(observation(0.012, x: 0.5), receivedAt: 0.015)
        let replay = PreparedReplay(try recorder.finish(at: 0.21))
        let first = AuthoredInterval(file: file(), format: .standard, replay: replay, time: 0.02)
        let result = try #require(first.centerChange(at: first.paused))
        #expect(first.lastReport == 15_000)
        #expect(result.events == 2 && result.end.decision == .outlier)
        #expect(result.end.state.lastSeenTimestamp == 0.006)
        let total = try #require(result.updatesMM)
        #expect(total > 0 && total < 10)
        let last = AuthoredInterval(file: file(), format: .standard, replay: replay, time: replay.duration)
        #expect(!last.hasNext && last.lastReport == nil)
        #expect(last.centerChange(at: last.last)?.events == 0)
    }

    @Test func neverAttributeACorrectionAcrossAnExpiredForecastOrRemoval() throws {
        let a = SpatialTake.Pose(position: .zero, rotation: [0, 0, 0, 1])
        let b = SpatialTake.Pose(position: [0.02, 0, 0], rotation: a.rotation)
        let legacy = try SpatialTake(source: .arkit, kind: .box, center: .zero, extent: .init(repeating: 0.1),
                                    parameters: .defaults, frames: [
            .init(timeUs: 0, event: .pose, observation: a, reference: nil),
            .init(timeUs: 10_000, event: .removed, observation: nil, reference: nil),
            .init(timeUs: 20_000, event: .pose, observation: b, reference: nil),
            .init(timeUs: 100_000, event: .end, observation: nil, reference: nil)
        ])
        let image = AuthoredInterval(file: file(), format: .standard, replay: PreparedReplay(legacy), time: 0.025)
        let removed = try #require(image.centerChange(at: 10_000))
        #expect(removed.events == 1 && removed.removed && removed.total == nil)
        let recovered = try #require(image.centerChange(at: image.paused))
        #expect(recovered.events == 2 && recovered.removed && recovered.totalMM == 20)
        #expect(recovered.prediction == nil && recovered.updates == nil)

        let take = try SpatialTake(source: .arkit, kind: .box, center: .zero, extent: .init(repeating: 0.1),
                                   parameters: .defaults, frames: [
            .init(timeUs: 0, event: .pose, observation: a, reference: nil, sensorTimeUs: -735_000),
            .init(timeUs: 20_000, event: .pose, observation: b, reference: nil, sensorTimeUs: 10_000),
            .init(timeUs: 100_000, event: .end, observation: nil, reference: nil)
        ], timing: .provider)
        let change = try #require(PreparedReplay(take).centerChange(from: 0, to: 0.025))
        #expect(change.forecast.trackingState == .lost && change.totalMM == 20)
        #expect(!change.removed && change.predictionMM == nil && change.updatesMM == nil)
    }

    @Test func opposingInputEffectsReduceTheNetShift() throws {
        let take = try TrackingScenario.delayedSlide.makeTake(hz: 100)
        let replay = PreparedReplay(take)
        var found = false
        for i in 0..<180 {
            let start = MovieFrameTime.poseTime(for: i)
            let end = Double(ReplayTime.elapsedMicroseconds(MovieFrameTime.poseTime(for: i + 1)) - 1) / 1e6
            let change = try #require(replay.centerChange(from: start, to: end))
            let prediction = try #require(change.prediction)
            let correction = try #require(change.updates)
            let total = try #require(change.total)
            #expect(simd_distance(prediction + correction, total) < 0.000002)
            if simd_dot(prediction, correction) < 0,
               simd_length(total) + 0.001 < simd_length(prediction) { found = true }
        }
        #expect(found)
    }

    @Test func onlyActiveRotationPoliciesAreNamed() throws {
        var params = StabilizerParameters.defaults
        params.turnModel = .adaptive
        let box = try TrackingScenario.hiddenStop.makeTake()
        let phone = try TrackingScenario.phoneLift.makeTake()
        func name(_ source: SpatialTake, _ parameters: StabilizerParameters) -> String {
            AuthoredInterval(file: file(), format: .spatial,
                             replay: PreparedReplay(source, parameters: parameters), time: 0).filterName
        }
        #expect(name(box, params) == "Balanced · Upright")
        #expect(name(phone, .defaults) == "Balanced · Standard")
        #expect(name(phone, params) == "Balanced · Adaptive")
        params.fullOrientation = true
        params.turnModel = .sustained
        #expect(name(box, params) == "Balanced · Sustained")
    }

    @Test func endpointAndEveryRoundedEdgeStayInRange() throws {
        let replay = PreparedReplay(try TrackingScenario.phoneLift.makeTake())
        let file = file()
        let count = MovieFrameTime(at: 0, duration: replay.duration).count
        for index in 0...count {
            let t = index == count ? replay.duration : MovieFrameTime.poseTime(for: index)
            for requested in [t.nextDown, t, t.nextUp] {
                let item = AuthoredInterval(file: file, format: .standard, replay: replay, time: requested)
                #expect(item.first <= item.paused && item.paused <= item.last)
                #expect(item.hasNext == (item.number < count))
                if item.hasNext {
                    #expect(item.last == item.boundary - 1)
                } else {
                    #expect(item.last == ReplayTime.elapsedMicroseconds(replay.duration))
                }
            }
        }
    }

    @Test func lastPictureSpansTheFinalPoseButCannotInventMotionAfterRemoval() throws {
        let source = try TrackingScenario.hiddenStop.makeTake()
        for (end, expected) in [(100_008, 3), (100_009, 4)] {
            let frames: [SpatialTake.Frame] = [source.frames[0],
                .init(timeUs: end, event: .removed, observation: nil, reference: source.frames[0].reference)]
            let take = try SpatialTake(source: source.source, kind: source.kind, center: source.center,
                                       extent: source.extent, parameters: source.parameters, frames: frames)
            let selection = AuthoredInterval(file: file(), format: .standard,
                                             replay: PreparedReplay(take), time: take.duration)
            #expect(selection.number == expected && !selection.hasNext)
            #expect(selection.cursor(at: 1) == Int64(end) && selection.paused == selection.last)
            #expect(selection.motion(at: selection.paused) == nil)
            #expect(selection.motion(at: selection.first)?.centerMM == 0)
        }
    }

    @Test @MainActor func pendingRetuneCannotFreezeThePreviousFilter() throws {
        let studio = AppModel()
        defer { studio.disappear() }
        let saved = PreparedReplay(try TrackingScenario.delayedSlide.makeTake())
        studio.install(saved, name: "Original", file: file(), format: .standard)
        let requested = StabilizerPreset.smooth.parameters
        studio.requestRetune(requested)
        #expect(studio.retuning && studio.requestedParameters == requested)
        #expect(StudioSheet.inspectingTiming(studio) == nil)
        studio.requestRetune(saved.parameters)
        #expect(!studio.retuning)
        #expect(StudioSheet.inspectingTiming(studio) != nil)
    }

    @Test @MainActor func openingFreezesTheCurrentFilterAndNeverTakesOwnershipOfTheSharedClock() throws {
        let studio = AppModel()
        defer { studio.disappear() }
        #expect(StudioSheet.inspectingTiming(studio) == nil)
        let source = try TrackingScenario.delayedSlide.makeTake()
        let file = file()
        let filtered = PreparedReplay(source, parameters: StabilizerPreset.smooth.parameters)
        studio.install(filtered, name: "Edited", file: file, format: .standard)
        studio.go(to: 4.523456, in: studio.takeID)
        guard case let .frameTiming(held) = StudioSheet.inspectingTiming(studio) else {
            Issue.record("No timing sheet for a standard movie")
            return
        }
        #expect(held.selection.file === file && held.format == .standard && !studio.playing)
        #expect(held.replay.parameters == filtered.parameters && held.selection.take == source)
        let moved = try #require(held.motion(at: held.paused))
        #expect(abs(moved.centerMM - 1.2) < 0.05)
        #expect(held.motion(at: held.cursor(at: 0))?.centerMM == 0)
        #expect(studio.frame.time == 4.523456)
        studio.startDemo(.rotation)
        #expect(studio.movie == nil && studio.frame.time == 3.5)
        #expect(held.paused == 4_523_456 && held.motion(at: held.paused)?.centerMM == moved.centerMM)
    }

    @Test @MainActor func retryDoesNotReclassifyReplacementOrCodecErrors() {
        #expect(!StereoReadIssue.canRetry(StereoMovieFrame.Problem.changed))
        #expect(!StereoReadIssue.canRetry(StereoMovieFrame.Problem.decoder))
        #expect(StereoReadIssue.canRetry(StereoMovieFrame.Problem.picture))
        #expect(StereoReadIssue.canRetry(CocoaError(.fileNoSuchFile)))
    }
}
