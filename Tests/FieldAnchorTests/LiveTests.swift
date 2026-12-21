import Foundation
import Testing
@testable import FieldAnchor

@Suite("Sensor ownership and capture")
struct LiveTests {
    @Test func silenceSurvivesStoppingAndDismissal() throws {
        var live = LiveTracking(parameters: .defaults)
        live.arm()
        live.consume(.update(observation(1, x: 0.4)))
        live.consume(.update(observation(1.1, x: 0.43)))
        let world = live.sample(at: 1.1, relative: false)
        let shifted = live.sample(at: 1.1, relative: true)
        #expect(world.state.rawWorldTransform.translation.x == 0.43)
        #expect(abs(shifted.state.rawWorldTransform.translation.x - 0.03) < 1e-6)
        live.clearSource(at: 4, parameters: .defaults)
        let take = try #require(live.recording)
        #expect(take.duration == 3 && take.frames.last?.event == .end)
        let replay = PreparedReplay(take)
        #expect(replay.sample(at: 3).state.trackingState == .lost)
        #expect(!live.recordingActive)
        #expect(live.sample(at: 4, relative: false).state.trackingState == .notSeen)
    }

    @Test func unrelatedUpdatesAndLateRemovalsDoNotEndCapture() throws {
        var live = LiveTracking(parameters: .defaults)
        let other = UUID()
        live.arm()
        live.consume(.update(observation(0)))
        live.consume(.update(observation(0.04, x: 1, id: other)))
        live.consume(.removed(other, 0.05))
        live.consume(.update(observation(0.06)))
        live.consume(.removed(boxID, 0.02))
        #expect(live.recordingActive)
        live.consume(.removed(boxID, 0.08))
        let take = try #require(live.recording)
        #expect(take.frames.map(\.timeUs) == [0,60_000,80_000])
        #expect(take.frames.last?.event == .removed)
        #expect(!live.recordingActive)
    }

    @Test func recordingCannotCrossAnIdentityOrDurationBoundary() throws {
        var live = LiveTracking(parameters: .defaults)
        live.arm()
        live.consume(.update(observation(0)))
        let replacement = UUID()
        live.consume(.update(observation(1, id: replacement)))
        #expect(!live.recordingActive && live.notice != nil)
        #expect(live.recording?.frames.last?.event == .end)
        live.arm(at: 1.1)
        live.consume(.update(observation(2, id: replacement)))
        live.endIfNeeded(at: 68)
        #expect(live.recording?.duration == 60)
        #expect(!live.recordingActive)
    }

    @Test func recordStartsWithTheSameAnchorAfterTheActualButtonPress() throws {
        var live = LiveTracking(parameters: .defaults)
        live.consume(.update(observation(1)))
        live.arm(at: 1.025)
        live.consume(.update(observation(1.02)))
        live.consume(.update(observation(1.03, yaw: .pi)))
        live.consume(.update(observation(1.04, x: 0.4)))
        #expect(live.armed && live.recorder == nil)
        live.consume(.update(observation(1.06)))
        #expect(live.recorder?.start == 1.06)
        live.stopRecording(at: 1.1)
        let previous = try #require(live.recording)
        #expect(PreparedReplay(previous).sample(at: 0).state.displayWorldTransform.yawRadians == 0)

        live.arm(at: 1.12)
        live.consume(.update(observation(1.14, detected: false)))
        live.consume(.update(observation(2.0, id: UUID(), kind: .phone)))
        #expect(!live.recordingActive)
        #expect(live.notice == SpatialTake.Problem.identity.localizedDescription)
        #expect(live.recording == previous)
    }

    @Test(arguments: [TrackedObjectKind.phone, .box])
    func armedCaptureFollowsTheSameReferenceAcrossLoss(kind: TrackedObjectKind) throws {
        var live = LiveTracking(parameters: .defaults)
        live.consume(.update(observation(100)), receivedAt: 100)
        live.arm(at: 100.01)
        live.consume(.update(observation(101, x: 0.5, kind: kind)), receivedAt: 101)
        let x = live.sample(at: 101, relative: true).state.displayWorldTransform.translation.x
        if kind == .phone {
            #expect(live.decision == .acquired && !live.recordingActive)
            #expect(live.notice == SpatialTake.Problem.identity.localizedDescription && live.recording == nil)
            #expect(live.previewOrigin?.x == 0.5 && x == 0)
        } else {
            #expect(live.decision == .reacquired && live.recordingActive)
            #expect(live.previewOrigin?.x == 0 && x == 0.5)
            live.stopRecording(at: 101.2)
            #expect(live.recording?.kind == .box)
        }
    }

    @Test func pendingCaptureIsBoundedDuringSilenceAndRemoval() {
        var live = LiveTracking(parameters: .defaults)
        live.consume(.update(observation(1)))
        live.arm(at: 1.1)
        live.endIfNeeded(at: 3.09)
        #expect(live.recordingActive)
        live.endIfNeeded(at: 3.11)
        #expect(!live.recordingActive && live.notice != nil)
        live.consume(.update(observation(4)))
        live.arm(at: 4.1)
        live.consume(.removed(boxID, 4.2))
        #expect(!live.recordingActive && live.recording == nil && live.notice != nil)
    }

    @Test func aDeliveredPoseSlightlyAheadOfTheClockIsVisibleWithoutForecast() throws {
        var clock = SensorClock()
        var live = LiveTracking(parameters: .defaults)
        for i in 0...90 {
            let time = 1 + Double(i) / 90
            let received = clock.time(sensor: time + 0.009, received: time)
            let timestamp = try #require(received)
            live.consume(.update(observation(timestamp, x: 0.3 * Float(time))))
            let presented = live.sample(at: time + 0.005, relative: false)
            #expect(presented.state.trackingState == .tracked)
            #expect(presented.age == 0)
            #expect(presented.state.displayWorldTransform == live.filter.sample(at: timestamp).displayWorldTransform)
            #expect(live.filter.sample(at: time + 0.005).trackingState == .notSeen)
        }
    }

    @Test func aLateFirstDeliveryCanRecoverWithoutSplicingClockSegments() throws {
        var clock = SensorClock()
        var live = LiveTracking(parameters: .defaults)
        live.arm()
        var resets = 0, dropped = 0
        for i in 0...150 {
            let sensor = Double(i) * 0.25
            let arrival = 500 + sensor + (i == 0 ? 0.24 : 0.02)
            guard let mapped = clock.time(sensor: sensor, received: arrival) else {
                dropped += 1
                continue
            }
            if clock.didRealign {
                live.clearSource(at: arrival, parameters: .defaults)
                resets += 1
            }
            live.consume(.update(observation(mapped)), receivedAt: arrival, mappedClock: clock.mappedEpoch)
        }
        #expect(clock.mappedEpoch && resets == 1 && dropped == 2)
        #expect(live.count == 148 && !live.recordingActive)
        let previous = try #require(live.recording)
        #expect(previous.frames.map(\.event) == [.pose, .end] && previous.timing == .aligned)
        #expect(live.firstDelivery == 500.77)
        #expect(live.sample(at: 537.53, relative: false).state.trackingState == .tracked)
    }

    @Test func duplicatesAndIsolatedSpikesCannotForceClockRealignment() {
        var clock = SensorClock()
        #expect(clock.time(sensor: 1, received: 501) == 501)
        for _ in 0..<6 { #expect(clock.time(sensor: 2, received: 501.05) == nil) }
        #expect(clock.time(sensor: 2.01, received: 501.08) == nil)
        #expect(clock.time(sensor: 1.1, received: 501.11) == 501.1)
        #expect(clock.time(sensor: 2.02, received: 501.13) == nil)
        #expect(clock.offset == 500 && !clock.didRealign)
        // An isolated far future report cannot prevent later recovery.
        #expect(clock.time(sensor: 1_000, received: 501.14) == nil)
        #expect(clock.time(sensor: 2.1, received: 501.2) == nil)
        #expect(clock.time(sensor: 2.2, received: 501.3) == nil)
        #expect(clock.time(sensor: 2.3, received: 501.4) == 501.4)
        #expect(clock.didRealign)
        var common = SensorClock()
        #expect(common.time(sensor: 1, received: 1.1) == 1)
        for i in 2...10 { #expect(common.time(sensor: Double(i), received: Double(i) - 0.25) == nil) }
        #expect(!common.mappedEpoch && !common.didRealign)
    }

    @Test func clockIsAlignedOnceAndNeverRetimesDuplicates() throws {
        var clock = SensorClock()
        #expect(clock.time(sensor: .nan, received: 4) == nil)
        #expect(clock.time(sensor: 9, received: 9.05) == 9)
        #expect(clock.time(sensor: 9, received: 9.47) == 9)
        #expect(clock.time(sensor: 10, received: 9.47) == nil)
        #expect(!clock.mappedEpoch)
        var shifted = SensorClock()
        #expect(shifted.time(sensor: 20, received: 500) == 500)
        #expect(shifted.time(sensor: 20.125, received: 502) == 500.125)
        #expect(shifted.mappedEpoch)
    }
}
