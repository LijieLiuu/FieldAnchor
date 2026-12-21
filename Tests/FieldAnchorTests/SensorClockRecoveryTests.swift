import Testing
@testable import FieldAnchor

@Suite("Discontinuous provider clocks")
struct SensorClockRecoveryTests {
    @Test func aRollbackRequiresAFreshStreamAndNeverRestampsTheConflictingPoses() throws {
        var clock = SensorClock()
        var live = LiveTracking(parameters: .defaults)
        live.arm(at: 500)
        let initialTime = clock.time(sensor: 500, received: 500)
        let first = try #require(initialTime)
        live.consume(.update(observation(first)), receivedAt: 500)
        for i in 1...3 {
            let t = Double(i) / 100
            #expect(clock.time(sensor: t, received: 500 + t) == nil)
            #expect(clock.needsRestart == (i == 3))
            #expect(!clock.didRealign && !clock.mappedEpoch)
        }
        // Simulate the provider replacement. A queued fourth report cannot
        // enter either take. Only a new subscription can establish an epoch.
        #expect(clock.time(sensor: 500.04, received: 500.04) == nil)
        live.clearSource(at: 500.03, parameters: .defaults)
        let recorded = try #require(live.recording)
        #expect(recorded.timing == .provider)
        #expect(recorded.frames.map(\.event) == [.pose, .end])
        #expect(recorded.frames.map(\.timeUs) == [0, 30_000])
        clock = SensorClock()
        let nextTime = clock.time(sensor: 0.05, received: 500.05)
        let mapped = try #require(nextTime)
        live.consume(.update(observation(mapped)), receivedAt: 500.05, mappedClock: clock.mappedEpoch)
        #expect(clock.mappedEpoch && !clock.needsRestart)
        #expect(live.decision == .acquired)
        #expect(!live.recordingActive && live.recording == recorded)
    }

    @Test func duplicatesBurstsAndTwoOldPacketsDoNotStopTheCurrentStream() {
        var clock = SensorClock()
        #expect(clock.time(sensor: 500, received: 500) == 500)
        for i in 1...60 {
            #expect(clock.time(sensor: 10, received: 500 + Double(i) / 100) == nil)
        }
        for i in 1...60 {
            #expect(clock.time(sensor: 10 + Double(i) / 90, received: 501 + Double(i) / 100_000) == nil)
        }
        #expect(!clock.needsRestart)
        #expect(clock.time(sensor: 11, received: 501.1) == nil)
        #expect(clock.time(sensor: 11.05, received: 501.15) == nil)
        #expect(clock.time(sensor: 501.2, received: 501.21) == 501.2)
        #expect(clock.time(sensor: 11.15, received: 501.25) == nil)
        #expect(!clock.needsRestart && !clock.didRealign)
    }

    @Test func sharedClockCanAlsoJumpForwardWithoutRetimingPackets() {
        var clock = SensorClock()
        #expect(clock.time(sensor: 15, received: 15) == 15)
        for i in 1...4 {
            let dt = Double(i) / 120
            #expect(clock.time(sensor: 1_000 + dt, received: 15 + dt) == nil)
            #expect(clock.needsRestart == (i == 4))
        }
    }

    @Test func monotonicQueueAndOrdinaryJitterStayOnTheirOriginalClock() {
        var clock = SensorClock()
        #expect(clock.time(sensor: 1, received: 1.1) == 1)
        for i in 1...10 {
            let t = Double(i) / 30
            #expect(clock.time(sensor: 1 + t, received: 61 + t) == 1 + t)
        }
        #expect(!clock.needsRestart && !clock.mappedEpoch)
        #expect(clock.time(sensor: 62.01, received: 62) == 62.01)
    }
}
