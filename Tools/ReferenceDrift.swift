import Foundation
import simd

/// A stationary pose isolates geometry drift from motion and clock error.
/// Each policy sees the same accepted pose, pixel, recorded bytes and replay.
@main enum ReferenceDrift {
    private static let pin = FieldProbe([0.3, 1.2, 0])!
    private static let id = UUID(uuidString: "11111111-1111-1111-1111-111111111111")!
    private static let center = SIMD3<Float>(-0.003, 0.081, 0.001)
    private static let extent = SIMD3<Float>(0.080, 0.162, 0.012)
    private static let toleranceMM: Float = 0.001

    private struct Score {
        var trials = 0, moved = 0, misses = 0
        var peakShift: Float = 0, peakReplay: Float = 0, peakHit: Float = 0

        mutating func measure(_ state: StabilizedTrackedState, start: SIMD3<Float>, replay: SIMD3<Float>,
                              view: StageCamera.Projection, expectedMM: Float) {
            let point = pin.position(in: state)
            let shift = simd_distance(point, start) * 1000
            precondition(abs(shift - expectedMM) <= toleranceMM, "Displacement differs from rigid geometry")
            trials += 1
            if shift > toleranceMM { moved += 1 }
            peakShift = max(peakShift, shift)
            peakReplay = max(peakReplay, simd_distance(point, replay) * 1000)
            if let hit = FieldProbe(point: view.point(start), projection: view, state: state) {
                peakHit = max(peakHit, simd_distance(pin.local, hit.local))
            } else { misses += 1 }
        }

        func row(_ name: String) -> String {
            let values = [peakShift, peakReplay, peakHit].map { String(format: "%.9f", $0) }
            return "\(name),\(trials),\(moved),\(misses)," + values.joined(separator: ",")
        }
    }

    private static func run(_ kind: TrackedObjectKind, axis: SIMD3<Float>, deltaMM: Float,
                            midstream: Bool) throws -> (Score, Score) {
        var reported = Score(), rigid = Score()
        let d = deltaMM / 1000
        // Height remains the longest side and changes by twice the signed center shift.
        let expectedMM = simd_length(axis + 2 * pin.local) * abs(deltaMM)
        for tilt: Float in [-0.5, 0, 0.5] {
            let rotation = simd_quatf(angle: tilt, axis: simd_normalize([0.4, 1, -0.5]))
            let transform = simd_float4x4(rotation).replacingTranslation([0.1, 1.2, -1.1])
            func pose(_ time: Double, _ drift: Float) -> RawTrackedObservation {
                .init(kind: kind, observationID: id, timestamp: time, rawWorldTransform: transform,
                      rawBoundingBoxCenter: center + axis * drift,
                      rawBoundingBoxExtent: extent * [1, 1 + drift / center.y, 1], isCurrentlyDetected: true)
            }

            for interval in [0.06, 0.3, 1] {
                for fullTilt in [false, true] {
                    var settings = StabilizerParameters.defaults
                    settings.fullOrientation = fullTilt
                    var live = LiveTracking(parameters: settings)
                    if !midstream { live.arm(at: 100) }
                    live.consume(.update(pose(100, 0)), receivedAt: 100)
                    let start = pin.position(in: live.sample(at: 100, relative: true).state)
                    if midstream { live.arm(at: 100.01) }
                    let time = 100 + interval
                    live.consume(.update(pose(time, d)), receivedAt: time)
                    let current = live.sample(at: time, relative: true).state
                    live.stopRecording(at: time + 0.1)
                    guard let recording = live.recording else { throw SpatialTake.Problem.invalid }
                    let take = try SpatialTake.decode(recording.encode())
                    precondition(take.center == center && take.extent == extent && current.trackingState == .tracked)
                    let replay = PreparedReplay(take).sample(at: midstream ? 0 : interval)
                    let saved = pin.position(in: replay.state)

                    var camera = StageCamera(focus: start, distance: 1)
                    camera.azimuth = 0
                    camera.elevation = 0
                    let view = camera.projection(in: CGSize(width: 640, height: 360))
                    // Reconstruct the old placement rule by giving the field only the
                    // latest measurement. No second estimator or different input stream.
                    let prior = StabilizedTrackedState(kind: kind, timestamp: current.timestamp,
                        rawWorldTransform: current.rawWorldTransform, displayWorldTransform: current.displayWorldTransform,
                        rawBoundingBoxCenter: current.rawBoundingBoxCenter, rawBoundingBoxExtent: current.rawBoundingBoxExtent,
                        trackingState: current.trackingState, rawTimestamp: current.rawTimestamp,
                        lastSeenTimestamp: current.lastSeenTimestamp)
                    reported.measure(prior, start: start, replay: saved, view: view, expectedMM: expectedMM)
                    rigid.measure(current, start: start, replay: saved, view: view, expectedMM: 0)
                }
            }
        }
        precondition(rigid.peakReplay <= toleranceMM && rigid.misses == 0 && rigid.peakHit < 1e-5)
        return (reported, rigid)
    }

    static func main() throws {
        print("kind,axis,delta_mm,recording,policy,trials,moved_over_1um,missed_picks,peak_shift_mm,peak_replay_mm,peak_hit_local")
        let axes: [(String, SIMD3<Float>)] = [("fixed", .zero), ("x", [1, 0, 0]), ("y", [0, 1, 0]), ("z", [0, 0, 1])]
        for kind in TrackedObjectKind.allCases {
            for (label, axis) in axes {
                for delta: Float in label == "fixed" ? [0] : [-9, -0.5, 0.5, 9] {
                    for mid in [false, true] {
                        let key = "\(kind.rawValue),\(label),\(delta),\(mid ? "midstream" : "start"),"
                        let (reported, rigid) = try run(kind, axis: axis, deltaMM: delta, midstream: mid)
                        print(key + reported.row("reported"))
                        print(key + rigid.row("acquired"))
                    }
                }
            }
        }
    }
}
