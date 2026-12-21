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

    @Test(arguments: [100.04, 100.09, 100.15])
    func leadingTimestampCannotReclaimThePreviousObject(stamp: Double) throws {
        // A stamp slightly ahead of the host can still be in the future when
        // the session resumes. The provider can repeat it on either side.
        let old = UUID(), next = UUID()
        var live = LiveTracking(parameters: .defaults)
        var clock = SensorClock()
        func deliver(_ sensor: Double, _ received: Double, _ id: UUID) {
            guard let time = clock.time(sensor: sensor, received: received) else { return }
            live.consume(.update(observation(time, id: id)), receivedAt: received)
        }
        deliver(stamp, 100, old)
        try #require(live.filter.activeID == old)
        let paused = clock.pause()
        try #require(paused)
        live.clearSource(at: 100.01, parameters: .defaults)
        clock.resume(at: 100.04)
        deliver(stamp, 100.041, old)
        #expect(live.filter.activeID == nil && live.count == 0)
        deliver(stamp.nextUp, 100.042, next)
        #expect(live.filter.activeID == next && live.decision == .acquired)
        deliver(stamp, 100.043, old)
        deliver(100.20, 100.20, next)
        #expect(live.filter.activeID == next && live.count == 2)
        #expect(!clock.needsRestart && !clock.didRealign && !clock.mappedEpoch)
    }

    @Test func resumeKeepsThePriorMaximumButAllowsSimultaneousNewEvents() {
        var clock = SensorClock()
        let stamp = 100.09
        #expect(clock.time(sensor: stamp, received: 100) == stamp)
        // Neither a later delivery of an older report nor a rejected spike
        // should change the last usable sensor maximum.
        #expect(clock.time(sensor: 100.03, received: 100.001) == 100.03)
        #expect(clock.time(sensor: 102, received: 100.002) == nil)
        for host in [100.04, 100.05] {
            _ = clock.pause()
            clock.resume(at: host)
            #expect(clock.time(sensor: host, received: host) == nil)
            #expect(clock.time(sensor: stamp.nextDown, received: host) == nil)
            #expect(clock.time(sensor: stamp, received: host) == nil)
        }
        let next = stamp.nextUp
        // Two different anchors may share a new provider tick.
        #expect(clock.time(sensor: next, received: 100.06) == next)
        #expect(clock.time(sensor: next, received: 100.061) == next)
        #expect(clock.time(sensor: stamp, received: 100.062) == nil)
        _ = clock.pause()
        clock.resume(at: 100.3)
        #expect(clock.time(sensor: 100.3.nextDown, received: 100.3) == nil)
        #expect(clock.time(sensor: 100.3, received: 100.3) == 100.3)
        #expect(!clock.needsRestart && !clock.didRealign)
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
