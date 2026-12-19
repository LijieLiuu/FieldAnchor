import Foundation
import simd

struct ManualTrackingDriver {
    private let id = UUID()
    private let start: Double
    private var lastTick = -1
    private var lastVisible = false

    init(at time: Double) { start = time }

    mutating func event(at now: Double, visible: Bool) -> SensorEvent? {
        let tick = Int(max(0, now - start) * 30)
        guard tick > lastTick else { return nil }
        lastTick = tick
        guard visible || lastVisible else { return nil }
        lastVisible = visible
        let t = Double(tick) / 30
        let position = SIMD3<Float>(Float(sin(t * 0.55) * 0.03), Float(sin(t * 0.27) * 0.015),
                                    Float(cos(t * 0.33) * 0.02)) + SpatialTake.stageOrigin
        let pose = simd_float4x4.worldUp(position: position, yaw: Float(sin(t * 0.42) * 0.25))
        return .update(RawTrackedObservation(kind: .box, observationID: id, timestamp: start + t,
            rawWorldTransform: pose, rawBoundingBoxCenter: [0, 0.06, 0],
            rawBoundingBoxExtent: [0.18, 0.12, 0.18], isCurrentlyDetected: visible))
    }
}
