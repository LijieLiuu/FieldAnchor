import Foundation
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
