import Foundation
import Testing
@testable import FieldAnchor

@Suite("Plausible returns during a tracking gap")
struct RecoveryGateTests {
    @Test(arguments: [false, true], [TrackedObjectKind.box, .phone])
    func anIsolatedReturnCannotMoveTheAttachment(explicit: Bool, kind: TrackedObjectKind) throws {
        var live = LiveTracking(parameters: .defaults)
        live.arm()
        let origin = 70_000.0
        let delay = 0.04
        func send(_ t: Double, x: Float = 0, seen: Bool = true) {
            let pose = observation(origin + t, x: x, kind: kind, detected: seen)
            live.consume(.update(pose), receivedAt: origin + t + delay)
        }
        send(0)
        if explicit { send(0.01, seen: false) }
        send(0.3, x: 2)
        let rejected = live.sample(at: origin + 0.31 + delay, relative: true)
        #expect(rejected.decision == .outlier)
        #expect(rejected.state.rawWorldTransform.translation.x == 2)
        #expect(rejected.state.displayWorldTransform.translation.x == 0)
        #expect(rejected.state.trackingState == .temporarilyLost)
        #expect(rejected.state.lastSeenTimestamp == origin)
        send(0.333)
        #expect(live.decision == .reacquired)
        live.stopRecording(at: origin + 0.4)

        let take = try #require(live.recording)
        let replay = PreparedReplay(try SpatialTake.decode(take.encode()))
        var cursor = 0
        for time in [0.31, 0.333, 0.4, 0.299999, 0.3, 0.32] {
            let seek = replay.sample(at: time)
            let ordered = replay.sample(at: time, cursor: &cursor)
            #expect(ordered.decision == seek.decision)
            #expect(ordered.state.displayWorldTransform == seek.state.displayWorldTransform)
            #expect(ordered.state.displayWorldTransform.translation.x == 0)
            #expect(ordered.rejectedObservation == (0.3..<0.333).contains(time))
        }
    }

    @Test func corroborateTheNewPoseOrReturnToTheOldTrack() {
        var filter = TrackingStabilizer()
        filter.ingest(observation(0))
        filter.miss(at: 0.01)
        #expect(filter.ingest(observation(0.3, x: 2)) == .outlier)
        #expect(filter.ingest(observation(0.3, x: 2)) == .ignored)
        #expect(filter.ingest(observation(0.32, x: -2)) == .outlier)
        #expect(filter.ingest(observation(0.33, x: -2, detected: false)) == .missed)
        #expect(filter.ingest(observation(0.34, x: -2)) == .outlier)
        #expect(filter.ingest(observation(0.36, x: -2.01)) == .reacquired)
        #expect(filter.sample(at: 0.42).displayWorldTransform.translation.x == -2.01)
    }

    @Test func aTranslationOutlierCannotConfirmAnUnrelatedHalfTurn() {
        var filter = TrackingStabilizer()
        filter.ingest(observation(0))
        filter.miss(at: 0.01)
        #expect(filter.ingest(observation(0.29, x: 2)) == .outlier)
        #expect(filter.ingest(observation(0.32, yaw: .pi)) == .outlier)
        #expect(filter.ingest(observation(0.35, yaw: -.pi + 0.01)) == .reacquired)
    }

    @Test func allowPlausibleFastTravelAndFreshAcquisition() {
        var filter = TrackingStabilizer()
        filter.ingest(observation(0))
        filter.miss(at: 0.01)
        var beyond = filter
        #expect(filter.ingest(observation(0.3, x: 0.95)) == .reacquired)
        #expect(beyond.ingest(observation(0.3, x: 0.9501)) == .outlier)
        #expect(beyond.ingest(observation(0.8, x: -3)) == .reacquired)
        #expect(beyond.sample(at: 0.83).displayWorldTransform.translation.x == -3)
        #expect(beyond.remove(id: boxID, at: 0.84) == .removed)
        #expect(beyond.ingest(observation(0.85, x: 4, id: UUID())) == .acquired)
    }
}
