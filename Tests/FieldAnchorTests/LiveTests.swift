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
