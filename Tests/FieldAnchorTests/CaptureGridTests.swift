import Foundation
import simd
import Testing
@testable import FieldAnchor

@Suite("Recording and decision time grids")
struct CaptureGridTests {
    @Test func twoRoundedEndpointsCannotChangeTheReturnGate() throws {
        // Shift each endpoint independently in 50 ns steps on either side
        // of a motion reset or a hard loss. This is a concentrated boundary
        // test, not a model of how often anchors reach those thresholds.
        let wide = ProcessInfo.processInfo.environment["FIELDANCHOR_SWEEP_TICKS"] == "1"
        let phases = wide ? Array(-10...10) : [-9, 0, 1, 8]
        let offsets = wide ? Array(-30...30) : [-18, -11, -9, 0, 9, 11, 18]
        var mismatches = 0, outliers = 0, accepted = 0
        for start in [0.0, 70_000.0] {
            for lag in [0.0, 0.04] {
                for limit in [0.25, 0.75] {
                    for phase in phases {
                        let first = start + 0.1 + Double(phase) * 0.05e-6
                        for offset in offsets {
                            let next = first + limit + Double(offset) * 0.05e-6
                            var live = LiveTracking(parameters: .defaults)
                            live.arm(at: start)
                            for point in [observation(start, kind: .phone), observation(first, kind: .phone),
                                          observation(start + 0.12, kind: .phone, detected: false),
                                          observation(next, x: limit == 0.25 ? 0.1 : 2.6, kind: .phone)] {
                                live.consume(.update(point), receivedAt: point.timestamp + lag)
                            }
                            let frame = live.sample(at: next + lag, relative: true)
                            live.stopRecording(at: next + lag + 0.1)
                            guard let take = live.recording, take.frames.count == 5 else {
                                Issue.record("Dropped an event near a reset boundary")
                                return
                            }
                            let replay = try PreparedReplay(SpatialTake.decode(take.encode()))
                            let moved = simd_distance(frame.state.displayWorldTransform.translation,
                                                      replay.state(atDelivery: 3).displayWorldTransform.translation)
                            if frame.decision != replay.checkpoints[3].decision ||
                                frame.state.trackingState != replay.state(atDelivery: 3).trackingState ||
                                moved > 1e-5 { mismatches += 1 }
                            if frame.decision == .outlier { outliers += 1 }
                            if frame.decision == .reacquired { accepted += 1 }
                        }
                    }
                }
            }
        }
        #expect(outliers > 0 && accepted > 0)
        #expect(outliers + accepted == 8 * phases.count * offsets.count)
        #expect(mismatches == 0)
    }

    @Test func rawRangeChecksOwnBothOffsetLimitsAndTheLastTick() throws {
        for (start, lag, expected) in [(10.000000499999999, 0.15, 150_000), (10.0000115, -2, -2_000_000)] {
            let recorder = try TakeRecorder(first: observation(start + lag), parameters: .defaults, receivedAt: start)
            #expect(recorder.frames.first?.sensorTimeUs == expected)
            let outside = lag > 0 ? (start + lag).nextUp : (start + lag).nextDown
            #expect(throws: SpatialTake.Problem.timing) {
                try TakeRecorder(first: observation(outside), parameters: .defaults, receivedAt: start)
            }
        }
        let start = 10.0000255
        var recorder = try TakeRecorder(first: observation(start), parameters: .defaults)
        try recorder.append(observation(start + 60))
        #expect(recorder.frames.last?.timeUs == SpatialTake.maximumDurationUs)
        #expect(throws: SpatialTake.Problem.duration) { try recorder.append(observation((start + 60).nextUp)) }
        var tied = try TakeRecorder(first: observation(start), parameters: .defaults, receivedAt: start)
        try tied.append(observation(start + 60), receivedAt: start + 60)
        #expect(tied.frames.last?.deliveryOffsetUs == 0)
        // An otherwise finite artificial clock must not trap in an Int conversion.
        let huge = try TakeRecorder(first: observation(.greatestFiniteMagnitude), parameters: .defaults)
        #expect(huge.frames.first?.timeUs == 0)
    }

    @Test func anEarlyPoseCannotConsumeTheRemovalAtTheDeadline() throws {
        let start = 70_000.00000049
        let last = start + 60
        var live = LiveTracking(parameters: .defaults)
        live.arm(at: start)
        for t in [start, last - 0.8e-6] {
            live.consume(.update(observation(t)), receivedAt: t)
        }
        #expect(live.recordingActive)
        live.consume(.removed(boxID, last), receivedAt: last)
        let take = try #require(live.recording)
        #expect(take.frames.map(\.timeUs) == [0, 59_999_999, 60_000_000])
        #expect(take.frames.last?.event == .removed)
        #expect(PreparedReplay(take).sample(at: 60).state.trackingState == .lost)
    }

    @Test func tiedLossAtTheOffsetLimitRemainsRepresentable() throws {
        var recorder = try TakeRecorder(first: observation(4), parameters: .defaults, receivedAt: 4)
        try recorder.append(observation(5), receivedAt: 7)
        try recorder.mark(.removed, at: 5, receivedAt: 7)
        let take = try recorder.finish()
        #expect(take.frames.map(\.timeUs) == [0, 3_000_000, 3_000_001])
        #expect(take.frames.map(\.sensorTimeUs) == [0, 1_000_000, 1_000_001])
        #expect(PreparedReplay(take).state(atDelivery: 2).trackingState == .lost)
    }

    @Test func subTickEventsStayInSourceOrder() throws {
        var recorder = try TakeRecorder(first: observation(1), parameters: .defaults, receivedAt: 1)
        try recorder.append(observation(1 + 0.1e-6), receivedAt: 1 + 0.2e-6)
        try recorder.append(observation(1 + 0.05e-6), receivedAt: 1 + 0.3e-6)
        #expect(recorder.frames.map(\.timeUs) == [0, 1])
        #expect(recorder.frames.map(\.sensorTimeUs) == [0, 1])
        var filter = TrackingStabilizer()
        #expect(filter.ingest(observation(1)) == .acquired)
        #expect(filter.ingest(observation(1 + 0.1e-6)) == .corrected)
        #expect(filter.ingest(observation(1 + 0.05e-6)) == .ignored)
        #expect(filter.lastSourceTime == 1 + 0.1e-6)
    }
}
