#if os(macOS)
import Foundation
import RealityKit
import Testing
@testable import FieldAnchor

extension RealityKitTests {
    @Test func queuedProbeActionsStayWithTheirDisplayedObject() throws {
        let owner = UUID()
        let renderer = FieldRenderer()
        renderer.mount(owner)
        defer { renderer.unmount() }
        let studio = AppModel()
        studio.select(.steadyOrbit, autoplay: false)
        studio.toggleSection()
        let root = renderer.rootEntity
        func draw() {
            renderer.update(state: studio.frame.state, debugOptions: DebugOptions(), options: studio.options,
                            isSynthetic: true, lossDuration: 0.75, analytic: true, now: studio.frame.time)
        }
        func edit(_ input: FieldRenderer.ProbeInput, _ entity: Entity) -> FieldRenderer.ProbeEdit? {
            renderer.probeEdit(input, on: entity, owner: owner, options: studio.options)
        }

        let unused = renderer.section
        renderer.retireProbeTargets()
        #expect(renderer.section === unused)

        // Same scene, same pose and same model data. Only the reference changed.
        draw()
        let empty = renderer.section
        let examples = try #require(empty.components[AccessibilityComponent.self]?.customActions.first)
        #expect(edit(.custom(examples), empty) == .examples)
        renderer.reset(keepingReferenceGeometry: true)
        renderer.retireProbeTargets()
        draw()
        #expect(edit(.custom(examples), empty) == nil)
        #expect(edit(.custom(examples), renderer.section) == .examples)

        studio.placeExampleProbes()
        draw()
        let previous = renderer.section
        let clear = try #require(previous.components[AccessibilityComponent.self]?.customActions.first)
        let a = try #require(root.findEntity(named: "Probe A"))
        let b = try #require(root.findEntity(named: "Probe B"))
        #expect(edit(.custom(clear), previous) == .clear)
        #expect(edit(.increment, a) != nil)
        #expect(edit(.decrement, b) != nil)
        // A scene update can also run between acquisition and the next
        // display tick. Exercise retirement without a second reset.
        renderer.retireProbeTargets()
        let replacement = renderer.section
        renderer.retireProbeTargets()
        #expect(renderer.section === replacement)
        draw()
        #expect(edit(.custom(clear), previous) == nil)
        #expect(edit(.increment, a) == nil)
        #expect(edit(.decrement, b) == nil)
        for retired in [empty, previous, a, b] {
            #expect(retired.parent == nil)
            #expect(retired.components[AccessibilityComponent.self] == nil)
        }

        let current = renderer.section
        let newA = try #require(root.findEntity(named: "Probe A"))
        let newB = try #require(root.findEntity(named: "Probe B"))
        #expect(current.components[CollisionComponent.self] != nil)
        #expect(current.components[InputTargetComponent.self] != nil)
        #expect(!current.children.isEmpty)
        #expect(edit(.custom(clear), current) == .clear)
        #expect(edit(.increment, newA) != nil)
        #expect(edit(.decrement, newB) != nil)
        for pin in [newA, newB] {
            #expect(pin.components[BillboardComponent.self] != nil)
            #expect(pin.children.count == 1)
        }
        // Ordinary edits, redraws and timeline resets must preserve focus.
        studio.clearProbes()
        draw()
        renderer.reset()
        studio.placeExampleProbes()
        draw()
        #expect(renderer.section === current)
        #expect(root.findEntity(named: "Probe A") === newA)
        #expect(root.findEntity(named: "Probe B") === newB)
    }

    @Test func accessibleSectionAndProbeActionsUseThePresentedPairOnly() throws {
        let owner = UUID()
        let renderer = FieldRenderer()
        renderer.mount(owner)
        defer { renderer.unmount() }
        let studio = AppModel()
        studio.select(.steadyOrbit, autoplay: false)
        studio.toggleSection()
        func draw() {
            renderer.update(state: studio.frame.state, debugOptions: DebugOptions(), options: studio.options,
                            isSynthetic: true, lossDuration: 0.75, analytic: true, now: studio.frame.time)
        }
        draw()
        let section = renderer.section
        let action = try #require(section.components[AccessibilityComponent.self])
        #expect(action.isAccessibilityElement && action.label?.key == "Dipole field section")
        let examples = try #require(action.customActions.first)
        #expect(renderer.probeEdit(.custom(examples), on: section, owner: owner, options: studio.options) == .examples)
        #expect(renderer.probeEdit(.custom(examples), on: section, owner: UUID(), options: studio.options) == nil)
        studio.placeExampleProbes()
        draw()
        let clear = try #require(section.components[AccessibilityComponent.self]?.customActions.first)
        #expect(renderer.probeEdit(.custom(clear), on: section, owner: owner, options: studio.options) == .clear)
        #expect(renderer.probeEdit(.custom(examples), on: section, owner: owner, options: studio.options) == nil)
        let root = renderer.rootEntity
        let a = try #require(root.findEntity(named: "Probe A"))
        let b = try #require(root.findEntity(named: "Probe B"))
        let sample = try #require(a.components[AccessibilityComponent.self])
        #expect(sample.isAccessibilityElement && sample.label?.key == "Probe A")
        #expect(sample.systemActions == [.increment, .decrement])
        #expect(sample.customContent.first?.label.key == "Local coordinates")
        #expect(String(localized: try #require(sample.value)).contains("Modeled magnitude"))
        #expect(b.components[AccessibilityComponent.self]?.label?.key == "Probe B")
        #expect(renderer.probeEdit(.custom(clear), on: a, owner: owner, options: studio.options) == nil)
        for pin in [a, b] {
            #expect(pin.components[InputTargetComponent.self] == nil)
            #expect(pin.components[CollisionComponent.self] == nil)
        }
        for decoration in [a.children.first, b.children.first, root.findEntity(named: "Dipole contours"),
                           root.findEntity(named: "Dipole lines")].compactMap({ $0 }) {
            #expect(decoration.components[AccessibilityComponent.self] == nil)
            #expect(decoration.components[InputTargetComponent.self] == nil)
            #expect(renderer.probeEdit(.increment, on: decoration, owner: owner, options: studio.options) == nil)
        }
        let originalB = studio.options.probes[1]
        guard case let .set(index, next) = renderer.probeEdit(.increment, on: a, owner: owner, options: studio.options) else {
            Issue.record("Expected an adjustable probe")
            return
        }
        #expect(index == 0 && abs(next.local.x - 0.9) < 1e-6 && next.local.y == 0)
        #expect(next.magnitude < studio.options.probes[0].magnitude)
        studio.setProbe(next, at: index)
        #expect(renderer.probeEdit(.increment, on: a, owner: owner, options: studio.options) == nil)
        draw()
        #expect(studio.options.probes[1] == originalB)
        #expect(a.components[AccessibilityComponent.self]?.value != sample.value)
        studio.clearProbes()
        draw()
        #expect(a.components[AccessibilityComponent.self] == nil && b.components[AccessibilityComponent.self] == nil)
        #expect(renderer.probeEdit(.custom(clear), on: section, owner: owner, options: studio.options) == nil)
        let first = try #require(FieldProbe([0.6, 0.8, 0]))
        studio.setProbe(first, at: 0)
        draw()
        let turn = try #require(section.components[AccessibilityComponent.self]?.customActions.first)
        let second = try #require(FieldProbe([-0.8, 0.6, 0]))
        #expect(renderer.probeEdit(.custom(turn), on: section, owner: owner, options: studio.options) == .set(1, second))
        studio.setProbe(second, at: 1)
        draw()
        #expect(renderer.probeEdit(.custom(turn), on: section, owner: owner, options: studio.options) == nil)
    }

    @Test func accessibleRadialStepsStayWithinTheSectionAtAnyBearing() throws {
        let renderer = FieldRenderer()
        let owner = UUID()
        renderer.mount(owner)
        defer { renderer.unmount() }
        let state = PreparedReplay(try TrackingScenario.steadyOrbit.makeTake()).sample(at: 0).state
        let pin = try #require(renderer.rootEntity.findEntity(named: "Probe A"))
        for i in 0..<32 {
            let angle = Float(i) * .pi / 16
            let direction = SIMD3<Float>(cos(angle), sin(angle), 0)
            for outward in [true, false] {
                let initial = try #require(FieldProbe(direction * (outward ? 1.4 : 0.14)))
                var options = StageOptions(showSection: true, probes: [initial])
                func draw() {
                    renderer.update(state: state, debugOptions: DebugOptions(), options: options, isSynthetic: true,
                                    lossDuration: 0.75, analytic: true, now: 0)
                }
                draw()
                let step: FieldRenderer.ProbeInput = outward ? .increment : .decrement
                guard case let .set(0, adjusted) = renderer.probeEdit(step, on: pin, owner: owner, options: options) else {
                    Issue.record("Expected a step up to the radial limit at bearing \(angle)")
                    return
                }
                #expect(simd_distance(adjusted.local, direction * (outward ? 1.45 : 0.1)) < 1e-6)
                options.probes[0] = adjusted
                draw()
                #expect(renderer.probeEdit(step, on: pin, owner: owner, options: options) == nil)
                let actions = try #require(pin.components[AccessibilityComponent.self]?.systemActions)
                #expect(actions == (outward ? .decrement : .increment))
            }
        }
    }

    @Test func accessibilityTracksVisibilityAndLossWithoutRewritingStationaryReadings() throws {
        let renderer = FieldRenderer()
        let owner = UUID()
        renderer.mount(owner)
        let replay = PreparedReplay(try TrackingScenario.hiddenStop.makeTake())
        let pin = try #require(renderer.rootEntity.findEntity(named: "Probe A"))
        var options = StageOptions(showSection: true, probes: [try #require(FieldProbe([0.4, 0.6, 0]))])
        func draw(_ time: Double) {
            let frame = replay.sample(at: time)
            renderer.update(state: frame.state, debugOptions: DebugOptions(), options: options, isSynthetic: true,
                            lossDuration: 0.75, analytic: true, now: time, reference: frame.reference)
        }
        draw(1)
        // A marker on the real component detects any needless rewrite, even
        // if the replacement would have identical user-facing content.
        var marker = try #require(pin.components[AccessibilityComponent.self])
        marker.label = "Unchanged"
        pin.components.set(marker)
        for i in 1...30 { draw(1 + Double(i) / 90) }
        #expect(pin.components[AccessibilityComponent.self]?.label?.key == "Unchanged")
        options.showSection = false
        draw(1.5)
        #expect(pin.components[AccessibilityComponent.self]?.systemActions.isEmpty == true)
        #expect(renderer.section.components[AccessibilityComponent.self] == nil)
        options.showSection = true
        draw(2.5)
        let predicted = try #require(pin.components[AccessibilityComponent.self])
        #expect(predicted.systemActions.isEmpty && predicted.customContent.last?.value.key == "Predicted")
        #expect(renderer.probeEdit(.decrement, on: pin, owner: owner, options: options) == nil)
        draw(4.4)
        #expect(pin.components[AccessibilityComponent.self] == nil && renderer.rootEntity.isEnabled)
        draw(4.7)
        #expect(pin.components[AccessibilityComponent.self]?.systemActions.contains(.increment) == true)
        renderer.unmount()
        #expect(pin.components[AccessibilityComponent.self] == nil)
        #expect(renderer.section.components[AccessibilityComponent.self] == nil)
        renderer.mount(UUID())
        draw(4.7)
        #expect(renderer.probeEdit(.decrement, on: pin, owner: owner, options: options) == nil)
        renderer.unmount()
    }
}
#endif
