import CoreGraphics
import Foundation
#if os(macOS)
import Metal
import RealityKit
#endif
import Testing
import simd
@testable import FieldAnchor

@Suite("Rigid reference bounds during reacquisition")
struct ReferenceBoundsTests {
    private func pose(_ time: Double, _ y: Float, id: UUID = boxID, detected: Bool = true,
                      turned: Bool = false, x: Float = 0, extent: SIMD3<Float>? = nil) -> RawTrackedObservation {
        let axis = simd_normalize(SIMD3<Float>(0.309, 0.951, 0))
        let rotation = simd_quatf(angle: turned ? .pi : 0, axis: axis)
        return .init(kind: .phone, observationID: id, timestamp: time,
                     rawWorldTransform: simd_float4x4(rotation).replacingTranslation([x, 1, -1]),
                     rawBoundingBoxCenter: [0, y, 0], rawBoundingBoxExtent: extent ?? [0.08, 2 * y, 0.012],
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

    @Test func aBadFirstReportDoesNotClaimTheAnchorOrPoisonRecording() throws {
        let good = pose(100, 0.081)
        for bad in [pose(100, 0.081, extent: [0.08, 0.162, 0.00005]),
                    pose(100, 0.081, extent: [0.08, 0.162, 0.0001]),
                    pose(100, 0.081, extent: [0.08, 3, 0.012]),
                    pose(100, 2, extent: good.rawBoundingBoxExtent)] {
            #expect(throws: SpatialTake.Problem.invalid) { try TakeRecorder(first: bad, parameters: .defaults) }
            var live = LiveTracking(parameters: .defaults)
            live.arm(at: 100)
            live.consume(.update(bad), receivedAt: 100)
            #expect(live.filter.activeID == nil && live.armed && live.previewOrigin == nil)
            live.consume(.update(good), receivedAt: 100)
            #expect(live.decision == .acquired && live.recorder != nil)
            live.stopRecording(at: 100.1)
            let take = try #require(live.recording)
            #expect(take.center == good.rawBoundingBoxCenter && take.extent == good.rawBoundingBoxExtent)
        }
    }

    @Test(arguments: [Float(0.0805), 0.09])
    func stationaryPinAndPickingAgreeAcrossLivePreviewAndReplay(changed: Float) throws {
        var live = LiveTracking(parameters: .defaults)
        live.consume(.update(pose(100, 0.081)))
        let first = live.sample(at: 100, relative: true)
        let pin = try #require(FieldProbe([0, 1.2, 0]))
        let world = pin.position(in: first.state)
        let camera = StageCamera(closeUp: first, orbit: StageCamera(focus: world, distance: 1))
        let view = camera.projection(in: CGSize(width: 640, height: 360))
        live.arm(at: 100.01)
        live.consume(.update(pose(100.06, changed)))
        let preview = live.sample(at: 100.06, relative: true)
        #expect(preview.state.rawBounds.center.y == changed)
        live.stopRecording(at: 100.2)
        let take = try #require(live.recording)
        let replay = PreparedReplay(try SpatialTake.decode(take.encode()))
        for frame in [preview, replay.sample(at: 0)] {
            #expect(pin.position(in: frame.state) == world)
            #expect(StageCamera(closeUp: frame, orbit: camera) == camera)
            let hit = try #require(FieldProbe(point: view.point(world), projection: view, state: frame.state))
            #expect(simd_distance(hit.local, pin.local) < 1e-5)
        }
        func pixels(_ frame: ReplayFrame) throws -> Data {
            let context = try #require(CGContext(data: nil, width: 320, height: 180, bitsPerComponent: 8,
                bytesPerRow: 1280, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            StagePainter(context, size: CGSize(width: 320, height: 180), camera: camera, frame: frame,
                         parameters: .defaults, options: .init(showParticles: false, showRaw: false,
                                                              showSection: true, probes: [pin])).draw()
            context.flush()
            return Data(bytes: try #require(context.data), count: context.bytesPerRow * context.height)
        }
        #expect(try pixels(first) == pixels(preview))
    }

    #if os(macOS)
    @MainActor @Test(.enabled(if: MTLCreateSystemDefaultDevice() != nil, "RealityKit requires a Metal device"))
    func immersiveSectionStaysFixedWhileRawOverlayTracksBounds() throws {
        let renderer = FieldRenderer()
        renderer.mount(UUID())
        defer { renderer.unmount() }
        let root = renderer.rootEntity
        let raw = try #require(root.findEntity(named: "Observation"))
        let pin = try #require(root.findEntity(named: "Probe A"))
        let probe = try #require(FieldProbe([0, 1.2, 0]))
        var filter = TrackingStabilizer()
        let first = pose(1, 0.081)
        let world = first.rawWorldTransform.transformPoint(first.rawBoundingBoxCenter + probe.local * 0.162)
        for input in [first, pose(1.06, 0.09)] {
            filter.ingest(input)
            renderer.update(state: filter.sample(at: input.timestamp), debugOptions: .init(),
                            options: .init(showSection: true, probes: [probe]), isSynthetic: false,
                            lossDuration: 0.75, analytic: true, now: input.timestamp)
            #expect(simd_distance(pin.position(relativeTo: root), world) < 1e-5)
            #expect(simd_distance(renderer.section.convert(position: world, from: root), probe.local) < 1e-5)
            #expect(raw.children.contains { $0.position == input.rawBoundingBoxCenter && $0.scale == input.rawBoundingBoxExtent })
        }
    }
    #endif
}
