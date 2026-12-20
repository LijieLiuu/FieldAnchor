import Foundation
import Testing
@testable import FieldAnchor

@Suite("Numeric probe placement")
struct ProbeInputTests {
    @Test func typedPositionsMatchTheSectionAndRoundTripPointerValues() throws {
        let axial = try #require(FieldProbe(x: " −0,80 ", y: "0"))
        let equatorial = try #require(FieldProbe(x: "0", y: "+.8"))
        #expect(axial.local == [-0.8, 0, 0])
        #expect(equatorial == FieldProbe([0, 0.8, 0]))
        #expect(abs(axial.magnitude / equatorial.magnitude - 2) < 1e-6)
        for p: SIMD3<Float> in [[0.1, 0, 0], [0, -1.45, 0], [1e-8, 0.82, 0], [-0.1234567, 0.65121, 0]] {
            let pin = try #require(FieldProbe(p))
            #expect(FieldProbe(x: String(p.x), y: String(p.y)) == pin)
        }
    }

    @Test func malformedNonfiniteAndOutOfRangePointsCannotBecomePins() {
        for value in ["", "   ", "+", "x", "1,2.3", "1..0", "NaN", "-inf", "1e80", "0x1", String(repeating: "0", count: 33)] {
            #expect(FieldProbe(x: value, y: "0.3") == nil)
            #expect(FieldProbe(x: "0.3", y: value) == nil)
        }
        #expect(FieldProbe(x: "0.05", y: "-0.05") == nil)
        #expect(FieldProbe(x: "1.1", y: "1.1") == nil)
    }

    @MainActor @Test func namedPlacementAndTapUseTheSameTwoSlots() throws {
        let model = AppModel()
        model.startDemo(.probes)
        model.clearProbes()
        let a = try #require(FieldProbe(x: "0.4", y: "-0.2"))
        let b = try #require(FieldProbe(x: "-0.5", y: "0.6"))
        let moved = try #require(FieldProbe(x: "0.125", y: "0"))
        for index in [-1, 1, 2] { model.setProbe(a, at: index) }
        #expect(model.options.probes.isEmpty)
        model.setProbe(a, at: 0)
        model.setProbe(b, at: 1)
        model.setProbe(moved, at: 0)
        #expect(model.options.probes == [moved, b])
        model.pin(a)
        #expect(model.options.probes == [moved, a])
        model.setProbe(b, at: 1)
        model.pin(a)
        #expect(model.options.probes == [a, b])
        model.startDemo(.blind)
        model.setProbe(moved, at: 0)
        #expect(model.options.probes.isEmpty)
    }
}
