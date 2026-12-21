import Foundation
import Testing
import simd
@testable import FieldAnchor

@Suite("Rigid reference bounds during reacquisition")
struct ReferenceBoundsTests {
    private func pose(_ time: Double, _ y: Float, id: UUID = boxID, detected: Bool = true,
                      turned: Bool = false, x: Float = 0) -> RawTrackedObservation {
        let axis = simd_normalize(SIMD3<Float>(0.309, 0.951, 0))
        let rotation = simd_quatf(angle: turned ? .pi : 0, axis: axis)
        return .init(kind: .phone, observationID: id, timestamp: time,
                     rawWorldTransform: simd_float4x4(rotation).replacingTranslation([x, 1, -1]),
                     rawBoundingBoxCenter: [0, y, 0], rawBoundingBoxExtent: [0.08, 2 * y, 0.012],
                     isCurrentlyDetected: detected)
    }

    @Test(arguments: [false, true], [false, true])
    func sameAnchorKeepsTheAcquisitionArm(midstream: Bool, smaller: Bool) throws {
        // A half turn moves a +Y pin by twice its radius perpendicular to
        // the axis. These two valid centers straddle the 50 mm gate.
        let initial: Float = smaller ? 0.081 : 0.0805
        let changed: Float = smaller ? 0.0805 : 0.081
        let expected: TrackingDecision = smaller ? .outlier : .reacquired
        let clock = 70_000.0
        let variants: [(TurnModel?, Double?)] = [(nil, nil), (nil, 0.04), (.sustained, nil), (.adaptive, 0.04)]
        for (model, delay) in variants {
            var parameters = StabilizerParameters.defaults
            parameters.turnModel = model
            var live = LiveTracking(parameters: parameters)
            func send(_ input: RawTrackedObservation) {
                live.consume(.update(input), receivedAt: delay.map { input.timestamp + $0 })
            }
            if !midstream { live.arm() }
            send(pose(clock, initial))
            if midstream { live.arm(at: clock + 0.05) }
            send(pose(clock + 0.08, changed, x: 0.01))
            send(pose(clock + 0.12, changed, detected: false))
            send(pose(clock + 0.38, changed, turned: true, x: 0.01))
            #expect(live.decision == expected)
            live.stopRecording(at: clock + 0.5)

            let captured = try #require(live.recording)
            let take = try SpatialTake.decode(captured.encode())
            #expect(take.center.y == initial && take.extent.y == 2 * initial)
            let index = midstream ? 2 : 3
            #expect(take.frames[index].timeUs == (midstream ? 300_000 : 380_000))
            #expect(take.frames[index].observation?.position.x == (midstream ? 0 : 0.01))
            #expect(PreparedReplay(take).checkpoints[index].decision == expected)
        }
    }

    @Test func rawBoundsStillExposeMeshMismatchAndNewReferencesStartFresh() {
        var filter = TrackingStabilizer()
        #expect(filter.ingest(pose(0, .nan)) == .ignored)
        #expect(filter.ingest(pose(0, 0.081)) == .acquired)
        #expect(filter.ingest(pose(0.03, 0.09)) == .corrected)
        let frame = filter.sample(at: 0.03)
        #expect(frame.rawBoundingBoxCenter.y == 0.09 && frame.rawBoundingBoxExtent.y == 0.18)
        #expect(filter.ingest(pose(1, 0.09)) == .reacquired)
        #expect(filter.recordingSeed?.rawBoundingBoxCenter.y == 0.081)
        #expect(filter.remove(id: boxID, at: 1.1) == .removed)
        #expect(filter.recordingSeed == nil)
        #expect(filter.ingest(pose(1.2, 0.07)) == .acquired)
        #expect(filter.recordingSeed?.rawBoundingBoxCenter.y == 0.07)
        #expect(filter.ingest(pose(2.2, 0.06, id: UUID())) == .acquired)
        #expect(filter.recordingSeed?.rawBoundingBoxCenter.y == 0.06)
    }
}
