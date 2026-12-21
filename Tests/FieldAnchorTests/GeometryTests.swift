import Foundation
import simd
import Testing
@testable import FieldAnchor

@Suite("Stereo calibration and object-space probes")
struct GeometryTests {
    let size = CGSize(width: 1280, height: 720)

    @Test func pairedSideViewPreservesCenterShiftAndFitsBothEstimates() throws {
        let extent = SIMD3<Float>(0.08, 0.162, 0.012)
        let identity = SIMD4<Float>(0, 0, 0, 1)
        let start = SpatialTake.Pose(position: .zero, rotation: identity)
        let turn = simd_quatf(angle: 0.7, axis: [0, 0, 1]).vector
        for shift: SIMD3<Float> in [.zero, [0, 0.12, 0], [-0.03, -0.077, 0.098],
                                    [0.055, -0.055, -0.112], [0.5, 1.2, -1.45], [0.0001, -0.8, 0]] {
            let finish = SpatialTake.Pose(position: shift, rotation: shift.z == 0 ? identity : turn)
            let take = try SpatialTake(source: .synthetic, kind: .phone, center: [0, 0.081, 0],
                                       extent: extent, parameters: .defaults, frames: [
                .init(timeUs: 0, event: .pose, observation: start, reference: finish),
                .init(timeUs: 1_000_000, event: .pose, observation: finish, reference: start)
            ])
            let replay = PreparedReplay(take)
            let a = replay.sample(at: 0)
            let b = replay.sample(at: 1)
            let centers = [a, b].map { $0.state.displayWorldTransform.transformPoint(take.center) }
            for side in [true, false] {
                let rig = StageCamera(comparing: a, with: b, in: take, sideView: side)
                for bounds in [CGSize(width: 310, height: 152), CGSize(width: 335, height: 152)] {
                    let view = rig.projection(in: bounds)
                    if side {
                        let depth = view.depth(centers[0])
                        #expect(abs(depth - view.depth(centers[1])) < 1e-5)
                        let lhs = view.point(centers[0])
                        let rhs = view.point(centers[1])
                        let pixels = hypot(lhs.x - rhs.x, lhs.y - rhs.y)
                        let predicted = view.focal * simd_distance(centers[0], centers[1]) / depth
                        #expect(abs(pixels - CGFloat(predicted)) < 0.001)
                    }
                    var margin = CGFloat.infinity
                    for sample in [a, b] {
                        let reference = try #require(sample.reference)
                        for pose in [sample.state.displayWorldTransform, reference] {
                            for path in Dipole.paths {
                                for local in path.points {
                                    let p = view.point(pose.transformPoint(take.center + local * extent.max()))
                                    margin = min(margin, p.x, bounds.width - p.x, p.y, bounds.height - p.y)
                                }
                            }
                        }
                    }
                    #expect(margin > 0)
                }
            }
        }
    }

    @Test func epipolarAlignmentAndCenteredOpticalAxes() {
        let rig = StageCamera(focus: .zero, distance: 1)
        let left = rig.projection(in: size, eye: .left)
        let right = rig.projection(in: size, eye: .right)
        #expect(abs(simd_distance(left.eye, right.eye) - StageCamera.baselineMeters) < 1e-6)
        for eye in [left, right] {
            let ray = eye.ray(through: CGPoint(x: size.width * 0.5, y: size.height * 0.5))
            #expect(simd_distance(ray, -eye.toward) < 1e-6)
        }
        #expect(rig.disparityAdjustment == 197)
        for step in -5...5 {
            let p = left.right * 0.15 + left.up * 0.05 + left.toward * Float(step) * 0.02
            let a = left.point(p)
            let b = right.point(p)
            #expect(abs(a.y - b.y) < 0.0001)
            let expected = CGFloat(left.focal * StageCamera.baselineMeters / left.depth(p))
            #expect(abs(a.x - b.x - expected) < 0.0002)
            #expect(a.x > b.x)
            #expect(simd_distance(left.ray(through: a), simd_normalize(p - left.eye)) < 1e-6)
        }
    }

    @Test(arguments: [true, false])
    func tiltedFieldStaysInsideBothViewsAndClearOfCaptions(captions: Bool) throws {
        for (kind, offset, extent) in [
            (TrackedObjectKind.phone, SIMD3<Float>(0, 1.5, 0), SIMD3<Float>(0.08, 0.162, 0.012)),
            (.keyboard, [0, 0, 1], [0.45, 0.025, 0.16]),
            (.box, [-1.5, -1.4, 0.35], [0.18, 0.12, 0.18])
        ] {
            let frames = [SIMD3<Float>.zero, offset].enumerated().map { i, p in
                let pose = SpatialTake.Pose(position: p, rotation: [0, 0, 0, 1])
                return SpatialTake.Frame(timeUs: i * 1_000_000, event: .pose, observation: pose, reference: nil)
            }
            let take = try SpatialTake(source: .arkit, kind: kind, center: [0, 0.08, 0], extent: extent,
                                       parameters: .defaults, frames: frames)
            let replay = PreparedReplay(take)
            let camera = StageCamera(movie: replay, captions: captions, including: 1)
            for eye in [StageCamera.Eye.left, .right] {
                let view = camera.projection(in: size, eye: eye)
                var minimumX = CGFloat.infinity
                var minimumY = CGFloat.infinity
                var nearest = Float.infinity
                for frame in frames {
                    let center = try #require(frame.observation).matrix.transformPoint(take.center)
                    for point in Dipole.paths.flatMap(\.points) {
                        let world = center + point * extent.max()
                        let p = view.point(world)
                        minimumX = min(minimumX, p.x, size.width - p.x)
                        minimumY = min(minimumY, p.y, size.height - p.y)
                        nearest = min(nearest, view.depth(world))
                    }
                }
                #expect(minimumX >= size.width * 0.039)
                #expect(minimumY >= size.height * (captions ? 0.159 : 0.039))
                #expect(nearest >= camera.distance * 0.599)
            }
        }
    }

    @Test func rejectedObservationCannotMoveTheCleanStereoCamera() throws {
        func replay(spike: Float) throws -> PreparedReplay {
            let frames = (0...30).map { i in
                let us = Int((Double(i) * 1_000_000 / 30).rounded())
                let pose = SpatialTake.Pose(position: [0, i == 15 ? spike : 0, 0], rotation: [0, 0, 0, 1])
                return SpatialTake.Frame(timeUs: us, event: .pose, observation: pose, reference: nil)
            }
            return PreparedReplay(try SpatialTake(source: .arkit, kind: .box, center: [0, 0.06, 0],
                extent: [0.18, 0.12, 0.18], parameters: .defaults, frames: frames))
        }
        let control = try replay(spike: 0)
        let noisy = try replay(spike: 0.5)
        #expect(noisy.sample(at: 0.5).decision == .outlier)
        for t: Double? in [nil, 0.5] {
            #expect(StageCamera(movie: noisy, including: t) == StageCamera(movie: control, including: t))
        }
        // The annotated movie and editor still have to show the outlier.
        #expect(StageCamera(movie: noisy, captions: true).distance >
                StageCamera(movie: control, captions: true).distance)
        #expect(StageCamera(preview: noisy).distance > StageCamera(preview: control).distance)
    }

    @Test func fieldLinesFollowLocalDipole() throws {
        let x = try #require(Dipole.field(at: [1,0,0]))
        let y = try #require(Dipole.field(at: [0,1,0]))
        #expect(x == [2,0,0] && y == [-1,0,0])
        #expect(Dipole.field(at: .zero) == nil)
        for curve in Dipole.paths {
            for i in 1..<(curve.points.count - 1) {
                let tangent = simd_normalize(curve.points[i+1] - curve.points[i-1])
                let field = try #require(Dipole.field(at: curve.points[i]))
                #expect(simd_dot(tangent, simd_normalize(field)) > 0.9999)
            }
        }
    }

    @Test func sectionContoursMatchProbeReadingsIncludingTheSeam() throws {
        #expect(Dipole.contours.map(\.level) == [1, 2, 4, 8])
        for contour in Dipole.contours {
            let points = contour.points
            #expect(points.count == 64)
            for i in points.indices {
                let p = points[i]
                let q = points[(i + 1) % points.count]
                #expect(p.z == 0 && p != q)
                let probe = try #require(FieldProbe(p))
                #expect(abs(probe.magnitude / contour.level - 1) < 0.00001)
                // Sample the rendered chord against the independent vector
                // field, including the final segment back to the first point.
                for fraction: Float in [0.25, 0.5, 0.75] {
                    let vector = try #require(Dipole.field(at: p + (q - p) * fraction))
                    #expect(abs(simd_length(vector) / contour.level - 1) < 0.005)
                }
            }
        }
    }

    @Test func probeRoundTripSurvivesMotionAndRejectsAmbiguity() throws {
        let replay = PreparedReplay(try TrackingScenario.hiddenStop.makeTake())
        let camera = StageCamera(take: replay.take)
        let projection = camera.projection(in: size)
        let probe = try #require(FieldProbe([0.32, 0.8, 0]))
        for time in [0.0, 1.5, 2.5, 4.45, 4.7, 6.2] {
            let state = replay.sample(at: time).state
            let pixel = projection.point(probe.position(in: state))
            let reconstructed = FieldProbe(point: pixel, projection: projection, state: state)
            if state.trackingState == .tracked {
                let point = try #require(reconstructed)
                #expect(simd_distance(point.local, probe.local) < 0.0001)
                #expect(abs(point.magnitude - probe.magnitude) < 0.001)
            } else {
                #expect(reconstructed == nil)
            }
        }
    }
}
