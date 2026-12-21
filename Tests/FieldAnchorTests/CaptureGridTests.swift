import Foundation
import simd
import Testing
@testable import FieldAnchor

@Suite("Recording and decision time grids")
struct CaptureGridTests {
    // Shift each endpoint in 50 ns steps. Concentrating cases near a
    // decision boundary exercises ties without estimating field incidence.
    private func disagreements(starts: [Double], lags: [Double],
                               rejected: TrackingDecision, accepted: TrackingDecision,
                               trace: (Double, Double, Double) -> [RawTrackedObservation]) throws -> Int {
        let wide = ProcessInfo.processInfo.environment["FIELDANCHOR_SWEEP_TICKS"] == "1"
        let phases = wide ? Array(-10...10) : [-9, 0, 1, 8]
        let offsets = wide ? Array(-30...30) : [-18, -11, -9, 0, 9, 11, 18]
        var mismatches = 0, rejections = 0, acceptances = 0
        for start in starts {
            for lag in lags {
                for phase in phases {
                    for offset in offsets {
                        let points = trace(start, Double(phase) * 0.05e-6, Double(offset) * 0.05e-6)
                        var live = LiveTracking(parameters: .defaults)
                        live.arm(at: start)
                        for point in points {
                            live.consume(.update(point), receivedAt: point.timestamp + lag)
                        }
                        let delivery = try #require(points.last).timestamp + lag
                        let frame = live.sample(at: delivery, relative: true)
                        live.stopRecording(at: delivery + 0.1)
                        let take = try #require(live.recording)
                        try #require(take.frames.count == points.count + 1 && take.frames.last?.event == .end)

                        // Compare the last actual delivery, before the synthetic stop.
                        let replay = try PreparedReplay(SpatialTake.decode(take.encode()))
                        let index = points.count - 1
                        let state = replay.state(atDelivery: index)
                        let a = frame.state.displayWorldTransform
                        let b = state.displayWorldTransform
                        let agrees = frame.decision == replay.checkpoints[index].decision &&
                            frame.state.trackingState == state.trackingState &&
                            simd_distance(a.translation, b.translation) <= 1e-5 &&
                            angularDistance(simd_quatf(a), simd_quatf(b)) <= 0.002
                        if !agrees { mismatches += 1 }
                        if frame.decision == rejected { rejections += 1 }
                        if frame.decision == accepted { acceptances += 1 }
                    }
                }
            }
        }
        // A gate that always returns the same answer would also agree with itself.
        #expect(rejections > 0 && acceptances > 0)
        #expect(rejections + acceptances == starts.count * lags.count * phases.count * offsets.count)
        return mismatches
    }

    @Test func twoRoundedEndpointsCannotChangeTheReturnGate() throws {
        var mismatches = 0
        for limit in [0.25, 0.75] {
            mismatches += try disagreements(starts: [0, 70_000], lags: [0, 0.04],
                                           rejected: .outlier, accepted: .reacquired) { start, phase, offset in
                let first = start + 0.1 + phase
                let next = first + limit + offset
                return [observation(start, kind: .phone), observation(first, kind: .phone),
                        observation(start + 0.12, kind: .phone, detected: false),
                        observation(next, x: limit == 0.25 ? 0.1 : 2.6, kind: .phone)]
            }
        }
        #expect(mismatches == 0)
    }

    @Test func uprightTurnDwellSurvivesCapture() throws {
        let mismatches = try disagreements(starts: [0.00000042, 70_000.00000031], lags: [0.00000023, 0.04000051],
                                          rejected: .yawRejected, accepted: .turnConfirmed) { start, phase, offset in
            let first = start + 0.08 + phase
            // Keep the candidate heading consistent while straddling its 480 ms dwell.
            return [observation(start)] + (0...12).map {
                observation(first + Double($0) * (0.48 + offset) / 12, yaw: .pi)
            }
        }
        #expect(mismatches == 0)
    }

    @Test func learnedCadenceSurvivesCapture() throws {
        let mismatches = try disagreements(starts: [0.00000042, 70_000.00000031], lags: [0.00000023, 0.04000051],
                                          rejected: .outlier, accepted: .reacquired) { start, phase, offset in
            // Two intervals near 120 ms establish a learned deadline near
            // 300 ms. Sweep the 3.5 µs allowance as well as the cadence.
            let first = start + 0.12 + phase
            let second = first + 0.12 + phase
            return [observation(start), observation(first), observation(second),
                    observation(second + 0.300003 + offset, x: 0.1)]
        }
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
