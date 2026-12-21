#if os(macOS)
import Foundation
import Metal
import RealityKit
import Testing
@testable import FieldAnchor

/// Exercise actual RealityKit resources without pretending to have an ARKit device.
/// Creating a MeshResource requires Metal even when no view is presenting the scene.
@Suite("RealityKit field assembly", .serialized,
       .enabled(if: MTLCreateSystemDefaultDevice() != nil, "RealityKit requires a Metal device"))
@MainActor struct RealityKitTests {
    @Test func dipoleMeshIsBatchedAndReusedAcrossPresentations() throws {
        let renderer = FieldRenderer()
        renderer.mount(UUID())
        #expect(renderer.geometryError == nil)
        let root = renderer.rootEntity
        let lines = try #require(root.findEntity(named: "Dipole lines") as? ModelEntity)
        let mesh = try #require(lines.model?.mesh)
        #expect(mesh.expectedMaterialCount == 2)
        let parts = mesh.contents.models.flatMap(\.parts)
        #expect(parts.count == 2)
        let vertices = parts.reduce(0) { $0 + $1.positions.elements.count }
        let indices = parts.reduce(0) { $0 + ($1.triangleIndices?.elements.count ?? 0) }
        #expect(vertices == 24 * 49 * 6)
        #expect(indices == 24 * 48 * 6 * 2 * 3)
        let count = root.children.count
        renderer.unmount()
        #expect(renderer.presentation == nil && !root.isEnabled)
        let second = UUID()
        renderer.mount(second)
        #expect(renderer.presentation == second)
        #expect(root.children.count == count)
        #expect(root.findEntity(named: "Dipole lines") === lines)
        #expect(lines.model?.mesh === mesh)
    }

    @Test func sectionContoursAreBatchedAndOnlyVisibleWhileInspecting() throws {
        let renderer = FieldRenderer()
        renderer.mount(UUID())
        let root = renderer.rootEntity
        let contours = try #require(root.findEntity(named: "Dipole contours") as? ModelEntity)
        let mesh = try #require(contours.model?.mesh)
        #expect(contours.parent === renderer.section)
        #expect(contours.components[InputTargetComponent.self] == nil)
        #expect(contours.components[CollisionComponent.self] == nil)
        #expect(mesh.expectedMaterialCount == 2)
        let parts = mesh.contents.models.flatMap(\.parts)
        #expect(Set(parts.map(\.materialIndex)) == [0, 1])
        let indices = parts.reduce(0) { $0 + ($1.triangleIndices?.elements.count ?? 0) }
        #expect(indices == 4 * 64 * 3 * 2 * 3)
        let flux = try #require(root.findEntity(named: "Dipole lines")?.parent)
        let replay = PreparedReplay(try TrackingScenario.hiddenStop.makeTake())
        for (time, section) in [(1.0, false), (1.5, true), (2.5, true), (4.4, true),
                                (4.7, true), (4.7, false)] {
            let state = replay.sample(at: time).state
            renderer.update(state: state, debugOptions: DebugOptions(),
                            options: StageOptions(showSection: section), isSynthetic: true,
                            lossDuration: 0.75, analytic: true, now: time)
            #expect(contours.isEnabledInHierarchy == (section && state.trackingState == .tracked))
            #expect((flux.components[OpacityComponent.self] != nil) == section)
            #expect(contours.model?.mesh === mesh)
        }
        renderer.unmount()
        renderer.mount(UUID())
        #expect(root.findEntity(named: "Dipole contours") === contours)
        #expect(contours.model?.mesh === mesh)
    }

    @Test func particleTraceLoadsOnceAndFallbackRejectsStaleOwners() async throws {
        let renderer = FieldRenderer()
        let root = URL(fileURLWithPath: #filePath).resolvingSymlinksInPath()
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let assets = root.appendingPathComponent("BoxFieldLab/Resources/EffectAssets/demo_static_trim")
        let owner = UUID()
        renderer.mount(owner)
        await renderer.loadPreferredFieldVisualIfNeeded(for: owner) { ext in
            assets.appendingPathComponent("ParticleField.\(ext)")
        }
        #expect(renderer.fieldVisualSourceName == "Particle trace (USDZ)")
        let asset = try #require(renderer.rootEntity.findEntity(named: "Particle trace"))
        #expect(asset.children.count == 1)
        let size = asset.visualBounds(recursive: true, relativeTo: asset).extents.max()
        #expect(abs(size - 1) < 0.001)
        await renderer.loadPreferredFieldVisualIfNeeded(for: owner) { _ in nil }
        #expect(asset.children.count == 1)
        let replay = PreparedReplay(try TrackingScenario.steadyOrbit.makeTake())
        let field = try #require(renderer.rootEntity.findEntity(named: "Dipole lines"))
        let pin = try #require(renderer.rootEntity.findEntity(named: "Probe A"))
        let probe = try #require(FieldProbe([0.4, 0.6, 0]))
        let options = StageOptions(probes: [probe])
        for analytic in [false, true, false] {
            renderer.update(state: replay.sample(at: 1).state, debugOptions: DebugOptions(), options: options,
                            isSynthetic: true, lossDuration: 0.75, analytic: analytic, now: 1)
            #expect(asset.isEnabledInHierarchy != analytic)
            #expect(field.isEnabledInHierarchy == analytic)
            #expect(pin.isEnabledInHierarchy == analytic)
        }
        renderer.unmount()
        #expect(asset.children.isEmpty)
        renderer.update(state: replay.sample(at: 1).state, debugOptions: DebugOptions(), options: StageOptions(),
                        isSynthetic: true, lossDuration: 0.75, analytic: false, now: 1)
        #expect(!renderer.rootEntity.isEnabled)

        let fallback = FieldRenderer()
        let next = UUID()
        fallback.mount(next)
        let alternate = try #require(fallback.rootEntity.findEntity(named: "Particle trace"))
        await fallback.loadPreferredFieldVisualIfNeeded(for: owner) { _ in nil }
        #expect(alternate.children.isEmpty)
        var requested: [String] = []
        await fallback.loadPreferredFieldVisualIfNeeded(for: next) { ext in requested.append(ext); return nil }
        #expect(requested == ["usdz", "usda"])
        #expect(alternate.children.count == 1)
        #expect(fallback.fieldVisualSourceName.hasPrefix("Procedural fallback"))
    }

    @Test func reduceMotionFreezesDecorationWithoutFreezingTheObject() async throws {
        let renderer = FieldRenderer(), owner = UUID()
        renderer.mount(owner)
        await renderer.loadPreferredFieldVisualIfNeeded(for: owner) { _ in nil }
        let trace = try #require(renderer.rootEntity.findEntity(named: "Particle trace"))
        let replay = PreparedReplay(try TrackingScenario.steadyOrbit.makeTake())
        func draw(_ time: Double, reduce: Bool) {
            renderer.reduceMotion = reduce
            renderer.update(state: replay.sample(at: time).state, debugOptions: .init(), options: .init(),
                            isSynthetic: true, lossDuration: 0.75, analytic: false, now: time)
        }
        draw(1, reduce: true)
        let orientation = trace.orientation
        let position = trace.position(relativeTo: nil)
        draw(2, reduce: true)
        #expect(trace.isEnabledInHierarchy)
        #expect(simd_distance(trace.position(relativeTo: nil), position) > 0.001)
        #expect(angularDistance(orientation, trace.orientation) < 0.001)
        draw(2, reduce: false)
        let moving = trace.orientation
        #expect(abs(angularDistance(orientation, moving) - 0.7) < 0.001)
        draw(2, reduce: true)
        draw(3, reduce: true)
        #expect(angularDistance(moving, trace.orientation) < 0.001)
        draw(3, reduce: false)
        #expect(abs(angularDistance(moving, trace.orientation) - 0.35) < 0.001)
    }

    @Test func probeCoordinatesAndTrackingLoss() throws {
        let renderer = FieldRenderer()
        renderer.mount(UUID())
        let root = renderer.rootEntity
        let replay = PreparedReplay(try TrackingScenario.hiddenStop.makeTake())
        let probe = try #require(FieldProbe([0.4, 0.6, 0]))
        let options = StageOptions(showSection: true, probes: [probe])
        let pin = try #require(root.findEntity(named: "Probe A"))
        #expect(pin.components[BillboardComponent.self] != nil)
        #expect(pin.children.count == 1)
        let raw = try #require(root.findEntity(named: "Observation"))
        let display = try #require(root.findEntity(named: "Display"))
        let reference = try #require(root.findEntity(named: "Synthetic reference"))
        let collision = try #require(renderer.section.components[CollisionComponent.self])
        #expect(collision.filter.group.isEmpty && collision.filter.mask.isEmpty)
        #expect(renderer.section.components[InputTargetComponent.self] != nil)

        for time in [0.0, 1.5, 2.5, 4.4, 4.7, 6.0] {
            let frame = replay.sample(at: time)
            renderer.update(state: frame.state, debugOptions: DebugOptions(), options: options, isSynthetic: true,
                            lossDuration: 0.75, analytic: true, now: time, reference: frame.reference)
            let tracked = frame.state.trackingState == .tracked
            #expect(renderer.section.isEnabledInHierarchy == tracked)
            #expect(raw.isEnabledInHierarchy == tracked)
            #expect(pin.isEnabledInHierarchy == frame.state.hasPose)
            #expect(display.isEnabledInHierarchy == frame.state.hasPose)
            if frame.state.hasPose {
                let world = pin.position(relativeTo: root)
                #expect(simd_distance(world, probe.position(in: frame.state)) < 1e-5)
                let local = renderer.section.convert(position: world, from: root)
                #expect(simd_distance(local, probe.local) < 1e-5)
            } else {
                #expect(reference.isEnabledInHierarchy)
            }
            if time == 2.5 {
                let fade = try #require(display.components[OpacityComponent.self])
                #expect(abs(fade.opacity - 1.0 / 9.0) < 1e-5)
            }
        }
        renderer.update(state: replay.sample(at: 4.4).state, debugOptions: DebugOptions(), options: options,
                        isSynthetic: false, lossDuration: 0.75, analytic: true, now: 4.4)
        #expect(!root.isEnabled)
    }

    @Test func teardownReleasesRenderer() {
        weak var released: FieldRenderer?
        autoreleasepool {
            let renderer = FieldRenderer()
            renderer.mount(UUID())
            renderer.unmount()
            released = renderer
        }
        #expect(released == nil)
    }

    @Test func rawTrailTimesRejectedJumpsByObservation() throws {
        let renderer = FieldRenderer()
        renderer.mount(UUID())
        let trail = try #require(renderer.rootEntity.findEntity(named: "Raw trail"))
        var debug = DebugOptions()
        debug.showRawTrail = true
        var filter = TrackingStabilizer()
        func draw(_ time: Double) -> [Float] {
            renderer.update(state: filter.sample(at: time), debugOptions: debug, options: StageOptions(),
                            isSynthetic: false, lossDuration: 0.75, analytic: true, now: time)
            return trail.children.filter(\.isEnabled).map { $0.position.x }
        }

        filter.ingest(observation(0))
        #expect(draw(0) == [0])
        #expect(filter.ingest(observation(1.0 / 30, x: 0.5), receivedAt: 0.09) == .outlier)
        #expect(draw(0.09.nextDown) == [0])
        #expect(draw(0.09) == [0.5, 0])
        #expect(draw(0.093) == [0.5, 0])
        // A second delivery only 5 ms later still represents a full sensor tick.
        filter.ingest(observation(2.0 / 30, x: 0.01), receivedAt: 0.095)
        #expect(draw(0.095) == [0.01, 0.5, 0])
        filter.miss(at: 0.1)
        _ = draw(0.1)
        #expect(!trail.isEnabled)
    }

    @Test func phoneRetainsTiltAndTrailsRespectPausesAndReset() throws {
        let renderer = FieldRenderer()
        renderer.mount(UUID())
        let root = renderer.rootEntity
        let trail = try #require(root.findEntity(named: "Display trail"))
        let display = try #require(root.findEntity(named: "Display"))
        let probe = try #require(FieldProbe([0.6, 0.25, 0]))
        let pin = try #require(root.findEntity(named: "Probe A"))
        let contours = try #require(root.findEntity(named: "Dipole contours"))
        let options = StageOptions(showSection: true, probes: [probe])
        let rotation = simd_quatf(angle: .pi * 0.4, axis: [1, 0, 0])
        let pose = simd_float4x4(rotation).replacingTranslation([0.2, 1.1, -1])
        let state = StabilizedTrackedState(kind: .phone, timestamp: 1, rawWorldTransform: pose,
            displayWorldTransform: pose, rawBoundingBoxCenter: [0, 0.05, 0.002],
            rawBoundingBoxExtent: [0.08, 0.16, 0.008], trackingState: .tracked,
            rawTimestamp: 1, lastSeenTimestamp: 1)
        var debug = DebugOptions()
        #expect(trail.children.isEmpty)
        debug.showDisplayTrail = true
        for t in [1.0, 1.0, 1.0, 1.05] {
            renderer.update(state: state, debugOptions: debug, options: options, isSynthetic: false,
                            lossDuration: 0.75, analytic: true, now: t)
        }
        #expect(trail.children.filter(\.isEnabled).count == 2)
        #expect(abs(simd_dot(display.orientation.vector, rotation.vector)) > 0.99999)
        #expect(simd_distance(pin.position(relativeTo: root), probe.position(in: state)) < 1e-5)
        let point = Dipole.contours[1].points[16]
        let expected = try #require(FieldProbe(point)).position(in: state)
        #expect(simd_distance(contours.convert(position: point, to: root), expected) < 1e-5)
        renderer.reset()
        renderer.update(state: state, debugOptions: debug, options: options, isSynthetic: false,
                        lossDuration: 0.75, analytic: true, now: 1)
        #expect(trail.children.filter(\.isEnabled).count == 1)
    }
}
#endif
