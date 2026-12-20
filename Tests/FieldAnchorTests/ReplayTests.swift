import Foundation
import Testing
import simd
@testable import FieldAnchor

@Suite("Recorded event stream")
struct ReplayTests {
    @Test(arguments: [1, 5, 30, 119, 120])
    func syntheticTakesStopAtTheirDurationWithoutAddingAPose(hz: Int) throws {
        for scenario in TrackingScenario.allCases {
            let take = try scenario.makeTake(hz: hz)
            #expect(take.duration == scenario.duration)
            let end = try #require(take.frames.last)
            let partial = (scenario.duration * Double(hz)).truncatingRemainder(dividingBy: 1) > 0
            #expect(end.event == (partial ? .end : .pose))
            #expect((end.observation == nil) == partial)
            #expect(end.reference != nil)
        }
    }

    @Test(arguments: TrackingScenario.allCases)
    func orderedScanMatchesSeeksAtEveryDeliveryIncludingReusedAndInvalidCursors(scenario: TrackingScenario) throws {
        let replay = PreparedReplay(try scenario.makeTake())
        var cursor = Int.max
        var times = replay.take.frames.flatMap { [$0.seconds.nextDown, $0.seconds, $0.seconds.nextUp] }
        times += [0.52, 0.51, 0, .nan, .infinity, -1, replay.duration + 1]
        for time in times {
            let indexed = replay.sample(at: time)
            let scan = replay.sample(at: time, cursor: &cursor)
            #expect(scan.index == indexed.index && cursor == indexed.index)
            #expect(scan.time == indexed.time && scan.decision == indexed.decision)
            #expect(scan.reference == indexed.reference)
            #expect(scan.state.displayWorldTransform == indexed.state.displayWorldTransform)
        }
    }

    @Test(arguments: [TrackingScenario.hiddenStop, .phoneLift, .delayedSlide])
    func retuningMatchesFreshReconstruction(scenario: TrackingScenario) throws {
        let take = try scenario.makeTake()
        let original = PreparedReplay(take)
        let baseline = ReplayAnalysis.csv(original)
        var longLead = original.parameters
        longLead.predictionLeadTime = 0.25
        var capped = longLead
        capped.maxPredictionStepMeters = 0.001
        var shorterLoss = capped
        shorterLoss.temporaryLossDuration = 0.25
        var current = original
        for settings in [longLead, capped, shorterLoss, .defaults] {
            current = PreparedReplay(retuning: current, parameters: settings)
            let rebuilt = PreparedReplay(take, parameters: settings)
            #expect(current.parameters == settings)
            #expect(StageCamera(preview: current) == StageCamera(preview: rebuilt))
            for (index, event) in take.frames.enumerated() {
                #expect(current.state(atDelivery: index).displayWorldTransform ==
                        rebuilt.sample(at: event.seconds).state.displayWorldTransform)
                for time in [event.seconds, event.seconds + 0.007] {
                    let actual = current.sample(at: time)
                    let expected = rebuilt.sample(at: time)
                    #expect(actual.decision == expected.decision)
                    #expect(actual.state.trackingState == expected.state.trackingState)
                    #expect(actual.state.displayWorldTransform == expected.state.displayWorldTransform)
                    #expect(current.heldObservation(for: actual) == rebuilt.heldObservation(for: expected))
                }
            }
        }
        #expect(ReplayAnalysis.csv(original) == baseline)
    }

    @Test func twoPossibleWorldsCannotChangeThePrediction() throws {
        let stop = PreparedReplay(try TrackingScenario.hiddenStop.makeTake())
        let move = PreparedReplay(try TrackingScenario.hiddenMotion.makeTake())
        for i in 0...2500 {
            let t = Double(i) / 1000
            let a = stop.sample(at: t)
            let b = move.sample(at: t)
            #expect(a.state.displayWorldTransform == b.state.displayWorldTransform)
        }
        #expect(stop.sample(at: 2.5).state.trackingState == .temporarilyLost)
        #expect(stop.sample(at: 2.5).positionErrorMM! < 26)
        #expect(move.sample(at: 2.5).positionErrorMM! > 120)
        #expect(stop.sample(at: 4.4).state.trackingState == .lost)
        #expect(stop.sample(at: 4.4).positionErrorMM == nil)
        #expect(stop.sample(at: 4.7).angularErrorDegrees! < 0.1)
        #expect(move.sample(at: 4.7).angularErrorDegrees! < 0.1)
    }

    @Test(arguments: TrackingScenario.allCases)
    func roundTripAndScrub(scenario: TrackingScenario) throws {
        let source = try scenario.makeTake()
        let encoded = try source.encode()
        let copy = try SpatialTake.decode(encoded)
        #expect(source == copy)
        #expect(try copy.encode() == encoded)
        let timeline = PreparedReplay(source)
        let duplicate = PreparedReplay(copy)
        for (i, frame) in source.frames.enumerated().reversed() {
            #expect(timeline.index(at: frame.seconds) == i)
            let a = timeline.sample(at: frame.seconds + 0.007)
            let b = duplicate.sample(at: frame.seconds + 0.007)
            #expect(a.state.displayWorldTransform == b.state.displayWorldTransform)
            #expect(a.state.trackingState == b.state.trackingState)
            #expect(a.state.displayWorldTransform.translation.x.isFinite)
        }
        #expect(timeline.sample(at: -1).index == 0)
        #expect(timeline.sample(at: .nan).index == 0)
        #expect(timeline.sample(at: .greatestFiniteMagnitude).index == copy.frames.count - 1)
    }

    @Test(arguments: TrackingScenario.allCases, StabilizerPreset.allCases)
    func jumpTargetsExplainTheDisplayedState(scenario: TrackingScenario, preset: StabilizerPreset) throws {
        let replay = PreparedReplay(try scenario.makeTake(parameters: preset.parameters))
        for cue in scenario.cues {
            let frame = replay.sample(at: cue.time)
            let state = frame.state.trackingState
            #expect(cue.time >= 0 && cue.time < replay.duration)
            switch cue.title {
            case "Blind interval", "Gap": #expect(state == .temporarilyLost)
            case "Lost": #expect(state == .lost)
            case "120° return":
                #expect(frame.decision == .reacquired)
                #expect((frame.angularErrorDegrees ?? .infinity) < 0.1)
            case "Flip": #expect(frame.decision == .yawRejected)
            case "Bad pose":
                #expect(frame.decision == .outlier)
                #expect((frame.state.angleCorrectionDegrees ?? 0) > 110)
                #expect((frame.angularErrorDegrees ?? .infinity) < 3)
            case "Offset":
                #expect(state == .tracked)
                #expect((frame.positionErrorMM ?? .infinity) < 5)
            default: #expect(state == .tracked)
            }
        }
    }

    @Test func phoneFollowsFullOrientationAndKeepsLocalProbe() throws {
        let replay = PreparedReplay(try TrackingScenario.phoneLift.makeTake())
        let resting = replay.sample(at: 0).state
        let lifted = replay.sample(at: 2.9).state
        #expect(resting.kind == .phone && lifted.kind == .phone)
        #expect(resting.displayWorldTransform.columns.2.y > 0.99)
        #expect(lifted.displayWorldTransform.columns.2.z > 0.6)
        let probe = try #require(FieldProbe([0.4, 0.4, 0]))
        let point = probe.position(in: lifted)
        #expect(simd_distance(point, probe.position(in: resting)) > 0.1)
        let camera = StageCamera(take: replay.take).projection(in: CGSize(width: 816, height: 516))
        let recovered = try #require(FieldProbe(point: camera.point(point), projection: camera, state: lifted))
        #expect(simd_distance(recovered.local, probe.local) < 0.0001)
    }

    @Test func transportUsesMediaTimeAcrossPausesAndRateChanges() throws {
        let replay = PreparedReplay(try TrackingScenario.temporaryLoss.makeTake())
        var transport = Transport(duration: replay.duration)
        transport.play(at: 100)
        transport.setRate(0.5, at: 102)
        transport.pause(at: 106)
        #expect(transport.time(at: 1106) == 4)
        #expect(replay.sample(at: transport.time(at: 1234)).state.trackingState == .temporarilyLost)
        transport.play(at: 1106)
        transport.seek(to: 5.5, at: 1107)
        #expect(transport.time(at: 1109) == 0.5)
        transport.loops = false
        transport.seek(to: 2, at: 1109)
        #expect(transport.time(at: 1409) == 6)
        transport.pause(at: 1409)
        transport.play(at: 1500)
        #expect(transport.time(at: 1500) == 0)
    }

    @Test func recordingKeepsSourceGapsButDropsWorldOriginAndID() throws {
        var capture = try TakeRecorder(first: observation(123456, x: 30), parameters: .defaults)
        try capture.append(observation(123456.1, x: 30.1))
        try capture.mark(.unavailable, at: 123456.2)
        try capture.append(observation(123456.7, x: 29.8))
        try capture.mark(.removed, at: 123456.8)
        let take = try capture.finish()
        let data = try take.encode()
        let json = String(decoding: data, as: UTF8.self)
        #expect(!json.contains(boxID.uuidString))
        #expect(!json.contains("123456"))
        #expect(!json.contains("reference"))
        #expect(take.frames.first?.observation?.position == .zero)
        #expect(take.frames.map(\.timeUs) == [0, 100_000, 200_000, 700_000, 800_000])
        let replay = PreparedReplay(try SpatialTake.decode(data))
        #expect(replay.sample(at: 0.21).state.trackingState == .temporarilyLost)
        #expect(replay.sample(at: 0.7).positionErrorMM == nil)
        #expect(replay.sample(at: 0.8).state.trackingState == .lost)
    }

    @Test func duplicateRemovalAndIdentityChange() throws {
        var capture = try TakeRecorder(first: observation(0), parameters: .defaults)
        try capture.append(observation(0))
        try capture.append(observation(0.1))
        try capture.mark(.removed, at: 0.1)
        try capture.append(observation(0.1))
        #expect(capture.frames.map(\.event) == [.pose, .removed])
        #expect(throws: SpatialTake.Problem.identity) { try capture.append(observation(0.2, id: UUID())) }
        #expect(throws: SpatialTake.Problem.duration) { try capture.append(observation(61)) }
        #expect(throws: SpatialTake.Problem.invalid) { try capture.append(observation(0.2, x: .nan)) }
    }

    @Test func rejectCorruptionBeforeConstructingCheckpoints() throws {
        var capture = try TakeRecorder(first: observation(0), parameters: .defaults)
        try capture.append(observation(0.1))
        let source = String(decoding: try capture.finish().encode(), as: UTF8.self)
        for (needle, replacement) in [
            (#""version":1"#, #""version":99"#),
            (#""timeUs":100000"#, #""timeUs":0"#),
            (#""event":"pose""#, #""event":"removed""#),
            (#""rotation":[0,0,0,1]"#, #""rotation":[1,0,0,1]"#),
            (#""predictionBeta":0.045"#, #""predictionBeta":9999"#),
            (#""source":"arkit""#, #""source":"synthetic""#)
        ] {
            let corrupt = Data(source.replacingOccurrences(of: needle, with: replacement).utf8)
            #expect(source.contains(needle))
            #expect(throws: (any Error).self) { try SpatialTake.decode(corrupt) }
        }
        #expect(throws: SpatialTake.Problem.size) {
            try SpatialTake.decode(Data(repeating: 0, count: SpatialTake.maximumFileBytes+1))
        }
    }
}
