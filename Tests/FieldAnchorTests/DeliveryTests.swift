import Foundation
import Testing
import simd
@testable import FieldAnchor

@Suite("Update time and delivery time")
struct DeliveryTests {
    @Test func firstReceiptIsTheOriginAndLaterEventsDoNotLeak() throws {
        var recorder = try TakeRecorder(first: observation(8999.96), parameters: .defaults, receivedAt: 9000)
        try recorder.append(observation(9000.01, x: 0.01), receivedAt: 9000.09)
        try recorder.append(observation(9000.06, x: 0.02), receivedAt: 9000.11)
        let take = try recorder.finish(at: 9000.25)
        #expect(take.version == 2 && take.timing == .provider)
        #expect(take.frames.map(\.sensorTimeUs) == [-40_000, 10_000, 60_000, nil])
        #expect(take.frames.map(\.timeUs) == [0, 90_000, 110_000, 250_000])
        let replay = PreparedReplay(take)
        #expect(replay.sample(at: 0.11).state.rawWorldTransform.translation.x == 0.02)
        #expect(replay.sample(at: 0.09).state.rawWorldTransform.translation.x == 0.01)
        let before = replay.sample(at: 0.089999)
        #expect(before.index == 0 && before.state.rawWorldTransform.translation.x == 0)
        #expect(before.state.lastSeenTimestamp == -0.04)
        #expect(replay.sample(at: 0.090001).index == 1)
        let last = replay.sample(at: 0.25)
        #expect(last.state.lastSeenTimestamp == 0.06)
        #expect(last.state.trackingState == .temporarilyLost)
        let restored = try SpatialTake.decode(take.withParameters(.defaults).encode())
        #expect(restored == take)
        let rows = ReplayAnalysis.csv(replay).split(separator: "\n")
        #expect(rows[0].hasSuffix(",sensor_us,delivery_offset_us,clock,center_correction_mm,reference_center_error_mm"))
        let first = rows[1].split(separator: ",", omittingEmptySubsequences: false)
        #expect(first.count == 22 && first[17...19].elementsEqual(["-40000", "40000", "provider"]))
        #expect(first[20] == "0.0" && first[21].isEmpty)
        #expect(rows[4].hasSuffix(",,,provider,,"))
    }

    @Test func matchesLiveOnIrregularDeliveryIncludingSignedAgeAndLoss() throws {
        var live = LiveTracking(parameters: .defaults)
        live.arm(at: 8.5)
        var samples: [ReplayFrame] = []
        // The second provider timestamp is slightly ahead of the app clock.
        let events: [(Double, SensorEvent)] = [
            (9, .update(observation(8.98))),
            (9.055, .update(observation(9.06, x: 0.012))),
            (9.17, .update(observation(9.10, x: 0.022))),
            (9.175, .update(observation(9.10, detected: false))),
            (9.65, .update(observation(9.60, x: 0.029))),
            (9.73, .removed(boxID, 9.68))
        ]
        for (arrival, event) in events {
            live.consume(event, receivedAt: arrival, mappedClock: true)
            samples.append(live.sample(at: arrival, relative: true))
        }
        let take = try #require(live.recording)
        #expect(take.timing == .aligned)
        #expect(take.frames[1].deliveryOffsetUs == -5_000)
        #expect(take.frames.count == events.count)
        let replay = PreparedReplay(take)
        for index in samples.indices.reversed() {
            let expected = samples[index]
            let actual = replay.sample(at: take.frames[index].seconds)
            #expect(expected.decision == actual.decision)
            #expect(expected.state.trackingState == actual.state.trackingState)
            #expect(abs((expected.age ?? 0) - (actual.age ?? 0)) < 0.000002)
            #expect(simd_distance(expected.state.displayWorldTransform.translation,
                                  actual.state.displayWorldTransform.translation) < 0.00001)
        }
        #expect(replay.sample(at: 0.174999).state.trackingState == .tracked)
        #expect(replay.sample(at: 0.175).state.trackingState == .temporarilyLost)
        #expect(replay.sample(at: 0.73).state.trackingState == .lost)
    }

    @Test func deliveryGatesArmExpiryAndExactDeadline() throws {
        var live = LiveTracking(parameters: .defaults)
        live.arm(at: 1)
        live.consume(.update(observation(2.9)), receivedAt: 3.001)
        #expect(!live.recordingActive && live.recording == nil)
        live.arm(at: 3.1)
        live.consume(.update(observation(3.09)), receivedAt: 3.12)
        #expect(live.armed)
        live.consume(.update(observation(3.15)), receivedAt: 3.25)
        #expect(live.recorder?.start == 3.25)
        live.consume(.removed(boxID, 63.19), receivedAt: 63.25)
        let last = try #require(live.recording?.frames.last)
        #expect(last.timeUs == 60_000_000 && last.sensorTimeUs == 59_940_000)
        #expect(last.event == .removed)
        var late = try TakeRecorder(first: observation(3.15), parameters: .defaults, receivedAt: 3.25)
        #expect(throws: SpatialTake.Problem.duration) {
            try late.append(observation(63.24), receivedAt: 63.2500001)
        }
        #expect(try late.finish(at: 64).frames.last?.event == .end)
    }

    @Test func earlyTimestampDoesNotHideADeliveredOutlierOrArmBeforeTap() throws {
        var live = LiveTracking(parameters: .defaults)
        live.arm(at: 0.08)
        live.consume(.update(observation(0.11)), receivedAt: 0.06)
        #expect(live.armed)

        var recorder = try TakeRecorder(first: observation(0), parameters: .defaults, receivedAt: 0)
        try recorder.append(observation(0.08, x: 0.102), receivedAt: 0.04)
        let replay = PreparedReplay(try recorder.finish(at: 0.15))
        #expect(replay.sample(at: 0.039999).state.rawWorldTransform.translation.x == 0)
        let sample = replay.sample(at: 0.04)
        #expect(sample.decision == .outlier && sample.state.lastSeenTimestamp == 0)
        #expect(sample.state.rawTimestamp == 0.08)
        #expect(abs((sample.state.correctionMM ?? 0) - 102) < 0.001)
        #expect(sample.state.displayWorldTransform.translation.x == 0)
    }

    @Test func rawSourceTimeFollowsTheDeliveredPoseWithoutRefreshingAge() {
        var live = LiveTracking(parameters: .defaults)
        #expect(live.sample(at: 0, relative: true).state.rawTimestamp == nil)
        live.consume(.update(observation(1, x: 0.25)), receivedAt: 1.01)
        live.consume(.update(observation(1.04, x: 0.75)), receivedAt: 1.06)
        #expect(live.decision == .outlier)
        let before = live.sample(at: 1.06.nextDown, relative: true)
        #expect(before.state.rawTimestamp == 1 && before.state.rawWorldTransform.translation.x == 0)
        for relative in [false, true] {
            let jump = live.sample(at: 1.06, relative: relative).state
            #expect(jump.rawTimestamp == 1.04 && jump.lastSeenTimestamp == 1)
            #expect(jump.rawWorldTransform.translation.x == (relative ? 0.5 : 0.75))
            #expect(jump.displayWorldTransform.translation.x == (relative ? 0 : 0.25))
        }
        live.consume(.update(observation(1.07, detected: false)), receivedAt: 1.08)
        let missed = live.sample(at: 1.08, relative: true).state
        #expect(missed.rawTimestamp == 1 && missed.rawWorldTransform.translation.x == 0)
        #expect(missed.trackingState == .temporarilyLost)
    }

    @Test(arguments: [0.0, 1.0, 128.3, 70_000.0])
    func staleBoundaryIsInclusiveAcrossEpochs(start: Double) {
        var filter = TrackingStabilizer()
        filter.ingest(observation(start), receivedAt: start)
        #expect(filter.sample(at: start + 0.1).trackingState == .tracked)
        #expect(filter.sample(at: start + 0.100001).trackingState == .temporarilyLost)
    }

    @Test(arguments: [5, 6, 8, 15, 30, 90])
    func sparseArrivalsLearnOneIntervalAndStillExposeRealOutages(hz: Int) throws {
        var filter = TrackingStabilizer()
        let step = 1 / Double(hz)
        let delay = 0.070
        for i in 0...hz * 3 {
            let t = Double(i) / Double(hz)
            filter.ingest(observation(t), receivedAt: t + delay)
            // Before the second accepted event we have no cadence estimate.
            if i > 0 {
                let beforeNext = filter.sample(at: t + delay + step - 0.000001)
                #expect(beforeNext.trackingState == .tracked)
            }
        }
        #expect(filter.sample(at: 3.351).trackingState == .temporarilyLost)
        #expect(filter.sample(at: 3.751).trackingState == .lost)
        filter.ingest(observation(4), receivedAt: 4 + delay)
        #expect(filter.sample(at: 4.171).trackingState == .temporarilyLost)
        filter.ingest(observation(4 + step), receivedAt: 4 + step + delay)
        filter.miss(at: 4 + step + 0.001)
        #expect(filter.sample(at: 4 + step + delay + 0.001).trackingState == .temporarilyLost)
    }

    @Test func twoLongerIntervalsConfirmASlowdownButOneDropDoesNot() {
        var filter = TrackingStabilizer()
        for i in 0...30 {
            let t = Double(i) / 30
            filter.ingest(observation(t), receivedAt: t + 0.07)
        }
        filter.ingest(observation(1.2), receivedAt: 1.27)
        #expect(filter.sample(at: 1.46).trackingState == .temporarilyLost)
        filter.ingest(observation(1.4), receivedAt: 1.47)
        #expect(filter.sample(at: 1.66).trackingState == .tracked)
        #expect(filter.sample(at: 1.73).trackingState == .temporarilyLost)
        #expect(filter.sample(at: 2.16).trackingState == .lost)
    }

    @Test func aSteadySparseBacklogCannotHideTheAgeCap() {
        var filter = TrackingStabilizer()
        for i in 0...10 {
            let t = Double(i) / 5
            filter.ingest(observation(t), receivedAt: t + 0.22)
        }
        #expect(filter.sample(at: 2.349999).trackingState == .tracked)
        #expect(filter.sample(at: 2.350001).trackingState == .temporarilyLost)
        #expect(filter.sample(at: 2.751).trackingState == .lost)
    }

    @Test func tiedNoticeDoesNotRewriteAnEarlierDelivery() throws {
        var recorder = try TakeRecorder(first: observation(10), parameters: .defaults, receivedAt: 10)
        try recorder.append(observation(10.1), receivedAt: 10.12)
        try recorder.mark(.unavailable, at: 10.1, receivedAt: 10.12)
        try recorder.mark(.removed, at: 10.1, receivedAt: 10.13)
        let take = try recorder.finish()
        #expect(take.frames.map(\.timeUs) == [0, 120_000, 120_001, 130_000])
        #expect(take.frames.map(\.sensorTimeUs) == [0, 100_000, 100_000, 100_000])
        let replay = PreparedReplay(take)
        #expect(replay.sample(at: 0.12).state.hasPose)
        #expect(replay.sample(at: 0.120001).state.trackingState == .temporarilyLost)
        #expect(replay.sample(at: 0.13).state.trackingState == .lost)
    }

    @Test func heldBaselineSurvivesMissAndEndsAtRemoval() throws {
        let first = SpatialTake.Pose(position: .zero, rotation: [0, 0, 0, 1])
        let next = SpatialTake.Pose(position: [0.03, 0, 0], rotation: first.rotation)
        let take = try SpatialTake(source: .synthetic, kind: .box, center: .zero, extent: .init(repeating: 0.1),
                                   parameters: .defaults, frames: [
            .init(timeUs: 0, event: .pose, observation: first, reference: first, sensorTimeUs: -40_000),
            .init(timeUs: 100_000, event: .unavailable, observation: nil, reference: next, sensorTimeUs: 60_000),
            .init(timeUs: 200_000, event: .removed, observation: nil, reference: next, sensorTimeUs: 160_000)
        ], timing: .simulated)
        let replay = PreparedReplay(take)
        #expect(replay.heldObservation(for: replay.sample(at: 0.2)) == nil)
        let miss = replay.sample(at: 0.1)
        let held = try #require(replay.heldObservation(for: miss))
        let reference = try #require(miss.reference)
        let baseline = simd_distance(held.translation, reference.translation) * 1000
        #expect(abs(baseline - 30) < 0.001)
        #expect(ReplayAnalysis(replay).points[9].heldError == baseline)
    }

    @Test func rejectsAmbiguousVersionsAndUnboundedSourceValues() throws {
        let take = try TrackingScenario.delayedSlide.makeTake()
        let base = String(decoding: try take.encode(), as: UTF8.self)
        let mutations: [(String, String)] = [
            (#""version":2"#, #""version":1"#),
            (#""timeUs":33333}"#, #""timeUs":9223372036854775807}"#),
            (#""timing":"simulated""#, #""timing":"aligned""#),
            (#""sensorTimeUs":-40000"#, #""sensorTimeUs":150001"#),
            (#""sensorTimeUs":-40000"#, #""sensorTimeUs":-9223372036854775808"#),
            (#""sensorTimeUs":-40000"#, #""sensorTimeUs":-2000001"#),
            (#""sensorTimeUs":-6667"#, #""sensorTimeUs":-40000"#),
            (#""sensorTimeUs":-6667"#, #""sensorTimeUs":-41000"#),
            (#""sensorTimeUs":-6667"#, #""sensorTimeUs":null"#)
        ]
        for (find, replacement) in mutations {
            let changed = base.replacingOccurrences(of: find, with: replacement)
            try #require(changed != base)
            #expect(throws: SpatialTake.Problem.self) { try SpatialTake.decode(Data(changed.utf8)) }
        }
        let legacy = try TrackingScenario.hiddenStop.makeTake()
        let json = String(decoding: try legacy.encode(), as: UTF8.self)
        #expect(!json.contains("sensorTimeUs") && !json.contains("timing"))
        let mixed = json.replacingOccurrences(of: #""timeUs":0"#, with: #""timeUs":0,"sensorTimeUs":0"#)
        #expect(throws: SpatialTake.Problem.timing) { try SpatialTake.decode(Data(mixed.utf8)) }
    }

    @Test @MainActor func backwardStepCannotSkipAShortEvent() throws {
        var recorder = try TakeRecorder(first: observation(0), parameters: .defaults, receivedAt: 0)
        try recorder.append(observation(0.1), receivedAt: 0.1)
        try recorder.mark(.unavailable, at: 0.1, receivedAt: 0.1)
        let studio = AppModel()
        studio.install(PreparedReplay(try recorder.finish(at: 0.15)), name: "Ties")
        studio.seek(0.100060)
        studio.step(-1)
        #expect(studio.frame.time == 0.100001 && studio.frame.decision == .missed)
        studio.step(-1)
        #expect(studio.frame.time == 0.1 && studio.frame.state.trackingState == .tracked)
    }

    @Test func steadyDelayNeverMakesOneGapPerPacketAndStaleDataExpires() throws {
        let replay = PreparedReplay(try TrackingScenario.delayedSlide.makeTake())
        let analysis = ReplayAnalysis(replay)
        #expect(analysis.gaps == 0 && analysis.lostCount == 0)
        #expect(analysis.deliveryOffsetMS.p95 == 80)
        let a = replay.sample(at: 1.5)
        let b = replay.sample(at: 4.5)
        #expect(abs((a.positionErrorMM ?? -1) - 0.385) < 0.1)
        #expect(abs((b.positionErrorMM ?? -1) - 5.74) < 0.1)
        var filter = TrackingStabilizer()
        filter.ingest(observation(0), receivedAt: 0.23)
        #expect(filter.sample(at: 0.249).trackingState == .tracked)
        #expect(filter.sample(at: 0.251).trackingState == .temporarilyLost)
        #expect(filter.sample(at: 0.751).trackingState == .lost)
    }

    @available(macOS 26, *)
    @Test func deliveryTimingSurvivesMovieRoundTrip() async throws {
        var capture = try TakeRecorder(first: observation(10), parameters: .defaults, receivedAt: 10.05)
        try capture.append(observation(10.12, x: 0.02), receivedAt: 10.2)
        let take = try capture.finish(at: 10.3)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".mov")
        defer { try? FileManager.default.removeItem(at: url) }
        try await TakeMovie(PreparedReplay(take), format: .standard, width: 320).write(to: url)
        #expect(try await TakeMovie.read(url) == take)
    }
}
