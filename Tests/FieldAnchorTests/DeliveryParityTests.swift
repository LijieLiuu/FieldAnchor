import Testing
@testable import FieldAnchor

@Suite("Live and replay timing")
struct DeliveryParityTests {
    @Test func unusableNewClockCannotRestartARecordingSegment() {
        var clock = SensorClock()
        #expect(clock.time(sensor: 1, received: 501) == 501)
        for i in 1...6 {
            let arrival = 501 + Double(i) * 0.1
            #expect(clock.time(sensor: arrival + 1, received: arrival) == nil)
            #expect(clock.mappedEpoch && !clock.didRealign)
        }
        #expect(clock.time(sensor: 501.7, received: 501.7) == nil)
        #expect(clock.time(sensor: 501.8, received: 501.8) == nil)
        #expect(clock.time(sensor: 501.9, received: 501.9) == 501.9)
        #expect(!clock.mappedEpoch && clock.didRealign)
    }

    @Test func reportedDeliveryDelayUsesAcceptedTranslations() throws {
        var live = LiveTracking(parameters: .defaults)
        var metrics = LiveDiagnostics()
        live.arm()
        let events: [(Double, RawTrackedObservation)] = [
            (0.01, observation(0)),
            (0.08, observation(0.05, yaw: .pi)),
            (0.20, observation(0.10, x: 0.08)),
            (0.30, observation(0.15, detected: false))
        ]
        for (arrival, input) in events {
            live.consume(.update(input), receivedAt: arrival)
            metrics.record(live.decision, at: input.timestamp, receivedAt: arrival)
        }
        let last = metrics.sample(live.sample(at: 0.31, relative: true))
        let snapshot = try #require(last)
        live.stopRecording(at: 0.31)
        let take = try #require(live.recording)
        let analysis = ReplayAnalysis(PreparedReplay(take))
        #expect(analysis.deliveryOffsetMS.count == 2)
        #expect(snapshot.deliveryP95MS == 30)
        #expect(analysis.deliveryOffsetMS.p95 == snapshot.deliveryP95MS)
        #expect(take.frames.compactMap(\.deliveryOffsetUs) == [10_000, 30_000, 100_000, 150_000])
    }
}
