import Foundation
import Testing
@testable import FieldAnchor

@Suite("Pause and resume across independent provider sequences")
struct ProviderPauseTests {
    @Test(arguments: [0.02, 0.2, 0.4, 1.0, 31.0, 120.0])
    func bufferedAnchorCannotTakeIdentityOrJoinRecording(gap: Double) throws {
        let old = UUID(), next = UUID()
        var live = LiveTracking(parameters: .defaults)
        var clock = SensorClock()
        func deliver(_ sensor: Double, _ received: Double, _ id: UUID) {
            if let t = clock.time(sensor: sensor, received: received) {
                live.consume(.update(observation(t, x: id == old ? -0.1 : 0.4, id: id)),
                             receivedAt: received, mappedClock: clock.mappedEpoch)
            }
        }
        deliver(99.9, 99.91, old)
        live.arm(at: 99.92)
        deliver(99.95, 99.97, old)
        #expect(live.recorder != nil)
        let firstPause = clock.pause()
        #expect(firstPause)
        live.clearSource(at: 100, parameters: .defaults)
        let prior = try #require(live.recording)
        #expect(prior.frames.map(\.event) == [.pose, .end])
        let duplicatePause = clock.pause()
        #expect(!duplicatePause)
        let resumed = 100 + gap
        // The provider state can change ahead of the state event on the other sequence.
        deliver(resumed, resumed, old)
        #expect(live.count == 0)
        clock.resume(at: resumed)
        deliver(99.99, resumed + 0.001, old)
        deliver(resumed.nextDown, resumed + 0.002, old)
        #expect(live.filter.activeID == nil && live.count == 0)
        // A duplicate running notification must not advance the boundary.
        clock.resume(at: resumed + 0.003)
        deliver(resumed, resumed + 0.005, next)
        #expect(live.decision == .acquired && live.filter.activeID == next)
        #expect(live.count == 1 && live.recording == prior && !live.recordingActive)
        #expect(!clock.mappedEpoch && !clock.didRealign && !clock.needsRestart)
        #expect(clock.time(sensor: 99.99, received: resumed + 0.010) == nil)
    }

    @Test func startupAndRepeatedPausesDoNotRetimestampOldReports() {
        var clock = SensorClock()
        clock.resume(at: 100) // No preceding pause. A valid report in flight is usable.
        #expect(clock.time(sensor: 99.99, received: 100.001) == 99.99)
        for t in [101.0, 102, 160] {
            let firstPause = clock.pause()
            #expect(firstPause)
            clock.resume(at: .nan)
            #expect(clock.time(sensor: t + 1, received: t + 1) == nil)
            clock.resume(at: t)
            #expect(clock.time(sensor: t - 0.001, received: t) == nil)
            #expect(clock.time(sensor: t, received: t) == t)
        }
    }

    @Test func inferredEpochResumesOnlyOnFreshSubscription() {
        var clock = SensorClock()
        #expect(clock.time(sensor: 1, received: 100) == 100)
        let firstPause = clock.pause()
        #expect(clock.mappedEpoch && firstPause)
        #expect(clock.time(sensor: 1.03, received: 100.03) == nil)
        clock.resume(at: 100.2)
        #expect(clock.needsRestart)
        #expect(clock.time(sensor: 1.21, received: 100.21) == nil)
        var nextProvider = SensorClock()
        #expect(nextProvider.time(sensor: 1.22, received: 100.22) == 100.22)
    }

    @Test func pauseBeforeFirstUpdateDoesNotAdoptTheEpochOfABacklog() {
        var clock = SensorClock()
        let firstPause = clock.pause()
        #expect(firstPause)
        clock.resume(at: 200)
        #expect(clock.time(sensor: 100, received: 200) == nil)
        #expect(clock.time(sensor: 199.9, received: 200) == nil)
        #expect(clock.offset == nil && !clock.needsRestart)
        #expect(clock.time(sensor: 200, received: 200) == 200)
        #expect(!clock.mappedEpoch)
    }

    @Test(arguments: [true, false])
    func sustainedClockConflictStillRequestsFreshStream(hasData: Bool) {
        var clock = SensorClock()
        if hasData {
            #expect(clock.time(sensor: 100, received: 100) == 100)
            #expect(clock.time(sensor: 1.0, received: 100.01) == nil)
            #expect(clock.time(sensor: 1.01, received: 100.02) == nil)
        }
        let firstPause = clock.pause()
        #expect(firstPause)
        clock.resume(at: 100.03)
        for i in 0..<3 {
            let dt = Double(i) / 60.0
            #expect(clock.time(sensor: 1.02 + dt, received: 100.03 + dt) == nil)
            #expect(clock.needsRestart == (i == 2))
        }
    }
}
