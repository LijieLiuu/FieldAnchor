import CoreGraphics
import Testing
import simd
@testable import FieldAnchor

@Suite("Rectified stereo diagnostic outlines")
struct StereoDashesTests {
    private func vertices(_ path: CGPath) -> [(CGPathElementType, CGPoint)] {
        var result: [(CGPathElementType, CGPoint)] = []
        path.applyWithBlock { element in
            result.append((element.pointee.type, element.pointee.points.pointee))
        }
        return result
    }

    @Test(arguments: [TrackingScenario.yawFlipStress, .hiddenStop, .phoneLift])
    func everyDashEndpointCorrespondsAcrossEyes(_ scenario: TrackingScenario) throws {
        let replay = PreparedReplay(try scenario.makeTake())
        let camera = StageCamera(movie: replay, fps: TakeMovie.fps)
        let size = CGSize(width: 1280, height: 720)
        let corners: [SIMD3<Float>] = [
            [-1,-1,-1], [1,-1,-1], [1,1,-1], [-1,1,-1],
            [-1,-1,1], [1,-1,1], [1,1,1], [-1,1,1]
        ]
        // Include edges that point partly towards the observer. Their two
        // projected lengths differ even when their corner heights match.
        for t in [0.0, 1.6, 2.433333, 3.5] {
            let pose = replay.sample(at: t).state.rawWorldTransform
            let world = corners.map { pose.transformPoint(replay.take.center + $0 * replay.take.extent * 0.5) }
            let center = world.map(camera.projection(in: size).point)
            func outline(_ eye: StageCamera.Eye) -> [(CGPathElementType, CGPoint)] {
                let projected = world.map(camera.projection(in: size, eye: eye).point)
                return vertices(StagePainter.stereoOutline(corners: projected, center: center, pattern: [6.4, 6.4]))
            }
            let left = outline(.left), right = outline(.right)
            try #require(left.count == right.count && left.count > 32)
            let window = size.width * CGFloat(camera.disparityAdjustment) / 10_000
            #expect(zip(left, right).allSatisfy { a, b in
                let dx = a.1.x - b.1.x
                return a.0 == b.0 && a.1.y == b.1.y && dx > 0 && dx <= window
            })
        }
    }

    @Test func dashPhaseContinuesThroughCornersAndCollapsedEdges() {
        // Two points project to the same center. The third edge must use the
        // last 2 px of the first dash before leaving a 3 px gap.
        let points: [CGPoint] = [
            .zero, .init(x: 4, y: 0), .init(x: 4, y: 10), .init(x: 0, y: 10),
            .init(x: 4, y: 12), .init(x: 4, y: 0), .init(x: 8, y: 10), .init(x: 0, y: 12)
        ]
        let path = StagePainter.stereoOutline(corners: points, center: points, pattern: [6, 3])
        let elements = vertices(path)
        #expect(elements.contains { $0.0 == .addLineToPoint && $0.1 == CGPoint(x: 4, y: 2) })
        #expect(elements.contains { $0.0 == .moveToPoint && $0.1 == CGPoint(x: 4, y: 5) })
        #expect(elements.allSatisfy { $0.1.x.isFinite && $0.1.y.isFinite })
    }
}
