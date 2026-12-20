import simd
import Testing
@testable import FieldAnchor

@Suite("Stereo box occlusion")
struct OcclusionTests {
    private typealias V = SIMD3<Float>

    @Test func cutsTheMiddleOfASegmentWithTwoVisibleEndpoints() throws {
        let box = BoxOcclusion(eye: [0, 0, 3], half: [1, 1, 1])
        let a = V(-2, 0, 0), b = V(2, 0, 0)
        #expect(!box.hides(a) && !box.hides(b))
        #expect(box.interval(from: a, to: b) == 0.125...0.875)
        #expect(box.interval(from: [0, 0, 2], to: [0, 0, 0]) == 0.5...1)
        #expect(box.interval(from: [0, 0, 0], to: [0, 0, 2]) == 0...0.5)
        #expect(box.interval(from: [0, 0, 0], to: [0, 0, -2]) == 0...1)
        #expect(box.interval(from: [1, 0, 2], to: [-1, 0, 2]) == nil)
    }

    @Test func oppositeEyesCanDisagreeAtASilhouette() {
        let a = BoxOcclusion(eye: [-0.05, 0, 3], half: [1, 1, 1])
        let b = BoxOcclusion(eye: [0.05, 0, 3], half: [1, 1, 1])
        #expect(a.hides([1.5, 0, 0]) && !b.hides([1.5, 0, 0]))
        #expect(!a.hides([-1.5, 0, 0]) && b.hides([-1.5, 0, 0]))
    }

    @Test func dipoleSegmentsAgreeWithIndependentRayBoxIntersections() {
        let half = V(0.5, 0.33, 0.26)
        for eye in [V(0, 0, 4), V(-3, 4, 2), V(0.1, 3, -2), V(2, -1, -4)] {
            let box = BoxOcclusion(eye: eye, half: half)
            var differences = 0
            for path in Dipole.paths {
                for (a, b) in zip(path.points, path.points.dropFirst()) {
                    let hidden = box.interval(from: a, to: b)
                    for t: Float in [0, 0.3, 0.7, 1] {
                        let point = a + (b - a) * t
                        let expected = rayHitsBox(eye: eye, target: point, half: half)
                        if box.hides(point) != expected || (hidden?.contains(t) == true) != expected {
                            differences += 1
                        }
                    }
                }
            }
            #expect(differences == 0, "Unexpected occlusion from \(eye)")
        }
    }

    private func rayHitsBox(eye: V, target: V, half: V) -> Bool {
        var start: Double = 0, end: Double = 1
        for i in 0..<3 {
            let x = Double(eye[i]), h = Double(half[i])
            let d = Double(target[i]) - x
            if d == 0 {
                if abs(x) > h { return false }
                continue
            }
            let a = (-h - x) / d, b = (h - x) / d
            start = max(start, min(a, b))
            end = min(end, max(a, b))
        }
        return start <= end
    }
}
