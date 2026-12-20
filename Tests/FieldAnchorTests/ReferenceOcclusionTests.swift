#if os(macOS)
import Foundation
import Metal
import RealityKit
import Testing
@testable import FieldAnchor

/// These fixtures exercise the meshes shipped in this repository. The app
/// itself uses ARKit's referenceObject.usdzFile and never unpacks the archive.
@Suite("Live reference occlusion", .serialized,
       .enabled(if: MTLCreateSystemDefaultDevice() != nil, "RealityKit requires Metal"))
@MainActor struct ReferenceOcclusionTests {
    private struct Metadata: Decodable {
        struct Geometry: Decodable {
            struct Box: Decodable {
                let min, max: SIMD3<Float>
            }
            let boundingBox: Box
        }
        let geometry: Geometry
    }

    private func unpack(_ kind: TrackedObjectKind, in folder: URL) throws -> Metadata.Geometry.Box {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let file = root.appendingPathComponent("BoxFieldLab/Resources/ReferenceObjects/\(kind.label).referenceObject")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let unzip = Process()
        unzip.executableURL = URL(fileURLWithPath: "/usr/bin/unzip")
        unzip.currentDirectoryURL = folder
        unzip.arguments = ["-qq", file.path, "object.usdz", "objectMetadata.json"]
        unzip.environment = [:]
        try unzip.run()
        unzip.waitUntilExit()
        try #require(unzip.terminationStatus == 0)
        let data = try Data(contentsOf: folder.appendingPathComponent("objectMetadata.json"))
        return try JSONDecoder().decode(Metadata.self, from: data).geometry.boundingBox
    }

    @Test(arguments: TrackedObjectKind.allCases)
    func trainedGeometryFollowsOnlyAnAcceptedPose(_ kind: TrackedObjectKind) async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let box = try unpack(kind, in: folder)
        let center = (box.min + box.max) * 0.5
        let extent = box.max - box.min
        let renderer = FieldRenderer()
        let owner = UUID()
        renderer.mount(owner)
        let id = UUID()
        var requests = 0
        let display = simd_float4x4.worldUp(position: [0.22, 1.10, -0.65], yaw: 0.78)
        let transform = display * simd_float4x4(simd_quatf(angle: .pi / 6, axis: [1, 0, 0]))
        @MainActor func refresh(_ options: StageOptions = .init(), tracked: Bool = true,
                                decision: TrackingDecision = .corrected, analytic: Bool = true,
                                raw: simd_float4x4? = nil, offset: Float = 0) {
            let state = StabilizedTrackedState(kind: kind, timestamp: 1, rawWorldTransform: raw ?? transform,
                displayWorldTransform: display, rawBoundingBoxCenter: center + [offset, 0, 0],
                rawBoundingBoxExtent: extent,
                trackingState: tracked ? .tracked : .temporarilyLost, rawTimestamp: 0.98, lastSeenTimestamp: 0.98)
            let frame = ReplayFrame(index: 0, time: 1, state: state, decision: decision, reference: nil)
            renderer.update(state: state, debugOptions: .init(), options: options, isSynthetic: false,
                            lossDuration: 0.75, analytic: analytic, now: 1)
            renderer.updateOcclusion(frame: frame, anchorID: id, options: options, analytic: analytic) { _ in
                requests += 1
                return folder.appendingPathComponent("object.usdz")
            }
        }
        refresh()
        #expect(requests == 0)
        renderer.occlusion.enabled = true
        refresh(tracked: false)
        refresh(.init(showSection: true))
        #expect(requests == 0)
        refresh()
        let deadline = ContinuousClock.now + .seconds(12)
        while renderer.occlusion.status == .loading {
            try #require(ContinuousClock.now < deadline)
            try await Task.sleep(for: .milliseconds(10))
        }
        let mask = try #require(renderer.rootEntity.findEntity(named: "Reference depth mask") as? ModelEntity)
        let parent = try #require(mask.parent)
        #expect(!mask.isEnabled && parent.name == "Reference pose" && parent.parent === renderer.rootEntity)
        let component = try #require(mask.model)
        #expect(component.materials.count == component.mesh.expectedMaterialCount)
        #expect(component.materials.allSatisfy { material in
            guard let occluder = material as? OcclusionMaterial else { return false }
            return occluder.faceCulling == .none
        })
        #expect(mask.components[InputTargetComponent.self] == nil && mask.components[CollisionComponent.self] == nil)
        let bounds = mask.visualBounds(relativeTo: parent)
        #expect(simd_distance(bounds.center, center) < 0.000001)
        #expect(simd_distance(bounds.extents, extent) < 0.000001)
        refresh(.init(showRaw: false))
        #expect(mask.isEnabledInHierarchy)
        #expect(renderer.rootEntity.findEntity(named: "Observation")?.isEnabled == false)
        let point = parent.convert(position: bounds.center, to: renderer.rootEntity)
        #expect(simd_distance(point, transform.transformPoint(center)) < 0.000001)
        let newRaw = transform.replacingTranslation([0.28, 1.1, -0.65])
        refresh(.init(showRaw: false), raw: newRaw)
        let moved = parent.convert(position: bounds.center, to: renderer.rootEntity)
        #expect(simd_distance(moved, newRaw.transformPoint(center)) < 0.000001)
        refresh(offset: 0.05)
        #expect(!mask.isEnabled && renderer.occlusion.status == .unavailable)
        refresh()
        #expect(mask.isEnabled && renderer.occlusion.status == .ready && requests == 1)
        refresh(decision: .yawRejected)
        #expect(!mask.isEnabled)
        refresh(decision: .outlier)
        #expect(!mask.isEnabled)
        refresh(tracked: false)
        #expect(!mask.isEnabled)
        refresh(.init(showField: false))
        #expect(!mask.isEnabled)
        let pin = try #require(FieldProbe([0.8, 0, 0]))
        refresh(.init(probes: [pin]))
        #expect(!mask.isEnabled)
        refresh(.init(probes: [pin]), analytic: false)
        #expect(!mask.isEnabled)
        await renderer.loadPreferredFieldVisualIfNeeded(for: owner, locate: { _ in nil })
        refresh(.init(probes: [pin]), analytic: false)
        #expect(mask.isEnabled)
        refresh(.init(showSection: true))
        #expect(!mask.isEnabled)
        refresh()
        #expect(mask.isEnabled && requests == 1)
        renderer.occlusion.enabled = false
        #expect(mask.parent == nil && parent.parent == nil && renderer.occlusion.status == .idle)
        renderer.unmount()
    }

    @Test func unsupportedGeometryAndStaleLoadsNeverMaskTheScene() async throws {
        let renderer = FieldRenderer()
        renderer.mount(UUID())
        let frame = PreparedReplay(try TrackingScenario.hiddenStop.makeTake()).sample(at: 0)
        let other = ModelEntity(mesh: .generateBox(size: 0.25))
        #expect(ReferenceOcclusion.makeMask(from: other, matching: frame.state) == nil)
        let id = UUID()
        renderer.occlusion.enabled = true
        renderer.updateOcclusion(frame: frame, anchorID: id, options: .init(), analytic: true) { _ in nil }
        #expect(renderer.occlusion.status == .unavailable)
        renderer.updateOcclusion(frame: frame, anchorID: nil, options: .init(), analytic: true) { _ in nil }
        #expect(renderer.occlusion.status == .idle)

        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".usdz")
        renderer.updateOcclusion(frame: frame, anchorID: id, options: .init(), analytic: true) { _ in url }
        #expect(renderer.occlusion.status == .loading)
        renderer.unmount()
        renderer.mount(UUID())
        await Task.yield()
        #expect(renderer.occlusion.status == .idle)
        #expect(renderer.rootEntity.findEntity(named: "Reference depth mask") == nil)
    }
}
#endif
