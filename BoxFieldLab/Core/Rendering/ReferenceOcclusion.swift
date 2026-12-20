import Foundation
import Observation
import RealityKit
import simd

/// A depth-only mesh in the training coordinate system. A late file load
/// must never attach to a different presentation or a replacement object.
@MainActor @Observable
final class ReferenceOcclusion {
    enum Status { case idle, loading, ready, unavailable }
    var enabled = false { didSet { if !enabled { clear() } } }
    private(set) var status = Status.idle

    private struct Target: Equatable {
        let owner: UUID
        let anchor: UUID
        let kind: TrackedObjectKind
    }
    @ObservationIgnored private var target: Target?
    @ObservationIgnored private var loading: Task<Void, Never>?
    @ObservationIgnored private var loadedMask: (entity: ModelEntity, bounds: BoundingBox)?
    private let pose = Entity()
    @ObservationIgnored private var lastPose: simd_float4x4?

    init() { pose.name = "Reference pose" }

    func clear() {
        loading?.cancel()
        loading = nil
        target = nil
        loadedMask?.entity.removeFromParent()
        loadedMask = nil
        pose.removeFromParent()
        lastPose = nil
        if status != .idle { status = .idle }
    }

    /// Look up the optional USDZ only once per live target. Never let the
    /// occluder follow a forecast through a gap or cover an inspection pin.
    func update(owner: UUID?, anchorID: UUID?, frame: ReplayFrame, fieldVisible: Bool,
                under parent: Entity, source: (TrackedObjectKind) -> URL?) {
        guard enabled, let owner, let anchorID else {
            if target != nil { clear() }
            return
        }
        let state = frame.state
        let next = Target(owner: owner, anchor: anchorID, kind: state.kind)
        let eligible = state.trackingState == .tracked && !frame.rejectedObservation && fieldVisible
        if target == next {
            guard let (mask, bounds) = loadedMask else { return }
            let aligned = Self.matches(bounds, state)
            let current: Status = aligned ? .ready : .unavailable
            if status != current { status = current }
            let show = eligible && aligned
            // The display pose may remove pitch and roll, or predict ahead.
            // The depth mesh stays at the accepted ARKit pose, independent
            // of both the display filter and the diagnostic raw layer.
            if show, lastPose != state.rawWorldTransform {
                pose.transform = Transform(matrix: state.rawWorldTransform)
                lastPose = state.rawWorldTransform
            }
            if mask.isEnabled != show { mask.isEnabled = show }
            return
        }
        if target != nil { clear() }
        guard eligible else { return }
        target = next
        guard let url = source(next.kind) else { status = .unavailable; return }
        status = .loading
        loading = Task { [weak self, weak parent] in
            guard !Task.isCancelled else { return }
            let interval = FieldTrace.begin("Load reference mask")
            defer { interval?.end() }
            let loaded = try? await ModelEntity(contentsOf: url)
            guard let self, !Task.isCancelled, self.target == next else { return }
            self.loading = nil
            guard let parent, let loaded,
                  let mask = Self.makeMask(from: loaded, matching: state) else {
                self.status = .unavailable
                return
            }
            // The live pose may have disappeared during the await. Only a
            // subsequent scene tick with a tracked pose can enable the mesh.
            mask.entity.isEnabled = false
            self.pose.addChild(mask.entity)
            parent.addChild(self.pose)
            self.loadedMask = mask
            self.status = .ready
        }
    }

    private static func matches(_ bounds: BoundingBox, _ state: StabilizedTrackedState) -> Bool {
        simd_distance(bounds.center, state.rawBoundingBoxCenter) < 0.001 &&
        simd_distance(bounds.extents, state.rawBoundingBoxExtent) < 0.001
    }

    static func makeMask(from asset: ModelEntity, matching state: StabilizedTrackedState)
        -> (entity: ModelEntity, bounds: BoundingBox)? {
        // ModelEntity loads the USDZ as one mesh. Keep its authored transform.
        // Reject mismatched geometry instead of guessing an alignment.
        guard let mesh = asset.model?.mesh, asset.children.isEmpty, mesh.expectedMaterialCount > 0 else {
            return nil
        }
        let bounds = asset.visualBounds(relativeTo: nil)
        guard matches(bounds, state) else { return nil }
        // Scans can contain open surfaces. Match the two-sided depth study.
        var material = OcclusionMaterial()
        material.faceCulling = .none
        let mask = ModelEntity(mesh: mesh, materials: Array(repeating: material,
                                                            count: mesh.expectedMaterialCount))
        mask.name = "Reference depth mask"
        mask.transform = asset.transform
        return (mask, bounds)
    }
}
