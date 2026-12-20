import Foundation
import Testing
@testable import FieldAnchor

@Suite("Recording boundaries and sensor ties")
struct RecordingBoundaryTests {
    @Test(arguments: [0.0, 10.01, 127.3, 70_000.07])
    func removalExactlyAtDeadlineSurvivesReplay(start: Double) throws {
        var live = LiveTracking(parameters: .defaults)
        live.arm(at: start)
        live.consume(.update(observation(start)))
        live.consume(.update(observation(start + 59.9667)))
        live.consume(.removed(boxID, start + 60))
        let take = try #require(live.recording)
        #expect(!live.recordingActive)
        #expect(take.frames.last?.event == .removed)
        #expect(take.frames.last?.timeUs == SpatialTake.maximumDurationUs)
        let replay = PreparedReplay(take)
        #expect(replay.sample(at: 59.999999).state.trackingState == .tracked)
        #expect(replay.sample(at: 60).state.trackingState == .lost)
    }

    @Test func includeLastMeasurementButExcludeEvenFractionallyLateReports() throws {
        for delay in [0.0, 0.0000001] {
            var live = LiveTracking(parameters: .defaults)
            live.arm()
            live.consume(.update(observation(10)))
            live.consume(.update(observation(70 + delay, x: 0.1)))
            let take = try #require(live.recording)
            #expect(!live.recordingActive)
            #expect(take.frames.last?.timeUs == SpatialTake.maximumDurationUs)
            #expect(take.frames.last?.event == (delay == 0 ? .pose : .end))
            #expect(take.frames.last?.observation?.position.x == (delay == 0 ? 0.1 : nil))
        }
    }

    @Test func recordingStopsOnLastAvailableSlot() throws {
        var live = LiveTracking(parameters: .defaults)
        live.arm()
        for index in 0..<SpatialTake.maximumFrameCount {
            live.consume(.update(observation(Double(index) * 0.005)))
        }
        let take = try #require(live.recording)
        #expect(!live.recordingActive)
        #expect(take.frames.count == SpatialTake.maximumFrameCount)
        #expect(take.frames.last?.timeUs == (SpatialTake.maximumFrameCount - 1) * 5_000)
        #expect(take.frames.last?.event == .pose)
    }

    @Test func tiedMissRetainsAcceptedPoseAndPrediction() throws {
        var live = LiveTracking(parameters: .defaults)
        live.arm()
        live.consume(.update(observation(0)))
        live.consume(.update(observation(0.03, x: 0.03)))
        live.consume(.update(observation(0.03, detected: false)))
        live.stopRecording(at: 0.05)
        let captured = try #require(live.recording)
        let take = try SpatialTake.decode(captured.encode())
        #expect(take.frames.map(\.timeUs) == [0, 30_000, 30_001, 50_000])
        #expect(take.frames.map(\.event) == [.pose, .pose, .unavailable, .end])
        let saved = PreparedReplay(take).sample(at: 0.05)
        let actual = live.sample(at: 0.05, relative: true)
        #expect(saved.state.trackingState == .temporarilyLost)
        #expect(saved.state.displayWorldTransform == actual.state.displayWorldTransform)
        #expect(saved.age == actual.age)
    }

    @Test func firstPoseCanImmediatelyLoseTracking() throws {
        for removed in [false, true] {
            var live = LiveTracking(parameters: .defaults)
            live.arm(at: 1)
            live.consume(.update(observation(1)))
            if removed { live.consume(.removed(boxID, 1)) }
            else {
                live.consume(.update(observation(1, detected: false)))
                live.stopRecording(at: 1.05)
            }
            let take = try #require(live.recording)
            #expect(take.frames.map(\.timeUs) == (removed ? [0, 1] : [0, 1, 50_000]))
            #expect(take.frames.first?.event == .pose)
            let last = PreparedReplay(take).sample(at: take.duration)
            #expect(last.state.trackingState == (removed ? .lost : .temporarilyLost))
        }
    }

    @Test func distinctSubmicrosecondReportsDoNotOverwriteOrReorderEachOther() throws {
        var recorder = try TakeRecorder(first: observation(1), parameters: .defaults)
        try recorder.append(observation(1.0000001, x: 0.001))
        try recorder.append(observation(1.0000001, x: 0.002)) // duplicate
        try recorder.append(observation(1.0000002, x: 0.003))
        try recorder.append(observation(1.00000015, x: 0.004)) // stale
        try recorder.mark(.unavailable, at: 1.0000002)
        let take = try recorder.finish(at: 1.1)
        #expect(take.frames.map(\.timeUs) == [0, 1, 2, 3, 100_000])
        #expect(take.frames.compactMap { $0.observation?.position.x } == [0, 0.001, 0.003])
    }

    @Test func simultaneousAnchorSwapHasDistinctLogEntries() {
        var live = LiveTracking(parameters: .defaults)
        live.consume(.update(observation(0)))
        live.consume(.removed(boxID, 0))
        live.consume(.update(observation(0, id: UUID())))
        #expect(live.log.map(\.decision) == [.acquired, .removed, .acquired])
        #expect(Set(live.log.map(\.id)).count == live.log.count)
    }
}
