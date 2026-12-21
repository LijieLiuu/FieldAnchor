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
    private struct ReportedBounds {
        let center: SIMD3<Float>
        let extent: SIMD3<Float>
        init(_ state: StabilizedTrackedState) {
            center = state.rawBoundingBoxCenter
            extent = state.rawBoundingBoxExtent
        }
        func matches(_ bounds: BoundingBox) -> Bool {
            simd_distance(bounds.center, center) < 0.001 && simd_distance(bounds.extents, extent) < 0.001
        }
    }
    // ARKit can assign a new anchor to the same reference. Keep at most
    // one structurally valid mesh, scoped to this presentation and provider.
    private struct Geometry {
        let owner: UUID
        let kind: TrackedObjectKind
        let url: URL
        let entity: ModelEntity
        let bounds: BoundingBox
    }
    @ObservationIgnored private var target: Target?
    @ObservationIgnored private var loading: Task<Void, Never>?
    @ObservationIgnored private var loadingBounds: ReportedBounds?
    @ObservationIgnored private var geometry: Geometry?
    private let pose = Entity()
    @ObservationIgnored private var lastPose: simd_float4x4?

    private let loadModel: @MainActor (URL) async throws -> ModelEntity

    init(loadModel: @escaping @MainActor (URL) async throws -> ModelEntity = { try await ModelEntity(contentsOf: $0) }) {
        self.loadModel = loadModel
        pose.name = "Reference pose"
    }

    /// Join this specific request even after clear() or a provider restart.
    /// The caller cannot cancel the job or accidentally wait on its successor.
    var loadCompletion: (@Sendable () async -> Void)? {
        guard let loading else { return nil }
        return { await loading.value }
    }

    /// Only anchor replacement within a running provider may keep geometry.
    /// Never retain the old pose, an in-flight request or an enabled mask.
    func clear(keepingGeometry: Bool = false) {
        loading?.cancel()
        loading = nil
        loadingBounds = nil
        target = nil
        geometry?.entity.isEnabled = false
        geometry?.entity.removeFromParent()
        if !keepingGeometry { geometry = nil }
        pose.removeFromParent()
        if lastPose != nil { pose.transform = Transform() }
        lastPose = nil
        if status != .idle { status = .idle }
    }

    /// Look up the optional USDZ only once per live target. Never let the
    /// occluder follow a forecast through a gap or cover an inspection pin.
    func update(owner: UUID?, anchorID: UUID?, frame: ReplayFrame, fieldVisible: Bool,
                under parent: Entity, source: (TrackedObjectKind) -> URL?) {
        guard enabled, let owner else {
            if target != nil || geometry != nil { clear() }
            return
        }
        guard let anchorID else {
            if target != nil || (geometry != nil && geometry?.owner != owner) {
                clear(keepingGeometry: geometry?.owner == owner)
            }
            return
        }
        let state = frame.state
        let next = Target(owner: owner, anchor: anchorID, kind: state.kind)
        let eligible = state.trackingState == .tracked && !frame.rejectedObservation && fieldVisible
        if target == next {
            if loading != nil {
                loadingBounds = ReportedBounds(state)
                return
            }
            refresh(state, eligible: eligible, under: parent)
            return
        }
        if target != nil { clear(keepingGeometry: true) }
        if let geometry, geometry.owner != owner || geometry.kind != next.kind { self.geometry = nil }
        guard eligible else { return }
        target = next
        guard let url = source(next.kind) else {
            geometry = nil
            status = .unavailable
            return
        }
        if geometry?.url == url {
            refresh(state, eligible: true, under: parent)
            return
        }
        geometry = nil
        loadingBounds = ReportedBounds(state)
        status = .loading
        loading = Task { [weak self, weak parent, loadModel] in
            guard !Task.isCancelled else { return }
            let interval = FieldTrace.begin("Load reference mask")
            defer { interval?.end() }
            let loaded = try? await loadModel(url)
            // A decoder can finish after cancellation. Even the same target
            // may denote a newer request after a provider restart.
            guard let self, !Task.isCancelled, self.target == next else { return }
            self.loading = nil
            let reported = self.loadingBounds
            self.loadingBounds = nil
            guard let parent, let loaded, let mask = Self.makeMask(from: loaded) else {
                self.status = .unavailable
                return
            }
            // A transient disagreement can clear on the same anchor.
            // Keep the mask detached until the latest raw bounds agree.
            // Only a subsequent eligible update may apply a pose and show it.
            mask.entity.isEnabled = false
            self.geometry = Geometry(owner: owner, kind: next.kind, url: url, entity: mask.entity, bounds: mask.bounds)
            guard reported?.matches(mask.bounds) == true else {
                self.status = .unavailable
                return
            }
            self.pose.addChild(mask.entity)
            parent.addChild(self.pose)
            self.status = .ready
        }
    }

    private func refresh(_ state: StabilizedTrackedState, eligible: Bool, under parent: Entity) {
        guard let geometry else { return }
        let mask = geometry.entity
        let aligned = ReportedBounds(state).matches(geometry.bounds)
        let current: Status = aligned ? .ready : .unavailable
        if status != current { status = current }
        let show = eligible && aligned
        // An ID change can coincide with an outlier or a different box.
        // Revalidate bounds and apply the accepted raw pose before reattaching.
        if show, lastPose != state.rawWorldTransform {
            // Only the first accepted pose can follow a detach. Avoid a
            // hierarchy lookup on every scene tick for the same anchor.
            let detached = lastPose == nil && mask.parent == nil
            pose.transform = Transform(matrix: state.rawWorldTransform)
            lastPose = state.rawWorldTransform
            if detached {
                pose.addChild(mask)
                parent.addChild(pose)
            }
        }
        if mask.isEnabled != show { mask.isEnabled = show }
    }

    static func makeMask(from asset: ModelEntity)
        -> (entity: ModelEntity, bounds: BoundingBox)? {
        // ModelEntity loads the USDZ as one mesh. Keep its authored transform.
        // Structural checks do not depend on any one tracking observation.
        guard let mesh = asset.model?.mesh, asset.children.isEmpty, mesh.expectedMaterialCount > 0 else {
            return nil
        }
        let bounds = asset.visualBounds(relativeTo: nil)
        let center = bounds.center, extent = bounds.extents
        for axis in 0..<3 {
            guard center[axis].isFinite, extent[axis].isFinite, extent[axis] > 0 else { return nil }
        }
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
