import Foundation
import simd
import Testing
@testable import FieldAnchor

@Suite("Stereo calibration and object-space probes")
struct GeometryTests {
    let size = CGSize(width: 1280, height: 720)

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
