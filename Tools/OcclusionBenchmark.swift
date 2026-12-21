import Darwin
import Foundation
import Metal
import RealityKit
import simd

/// A native entity lifecycle probe. No AR session, render loop or display.
@main @MainActor
enum OcclusionBenchmark {
    private struct Metadata: Decodable {
        struct Geometry: Decodable {
            struct Box: Decodable { let min, max: SIMD3<Float> }
            let boundingBox: Box
        }
        let geometry: Geometry
    }

    private struct Snapshot {
        let footprint: UInt64
        let metal: Int

        @MainActor init(_ device: MTLDevice) async throws {
            try await Task.sleep(for: .milliseconds(500))
            var info = task_vm_info_data_t()
            var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
            let result = withUnsafeMutablePointer(to: &info) { pointer in
                pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                    task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
                }
            }
            precondition(result == KERN_SUCCESS)
            footprint = info.phys_footprint
            metal = device.currentAllocatedSize
        }
    }

    private static func now() -> UInt64 { DispatchTime.now().uptimeNanoseconds }
    private static func percentile(_ samples: [UInt64], _ rank: Int) -> UInt64 {
        samples.sorted()[(rank * samples.count - 1) / 100]
    }

    static func main() async throws {
        let args = CommandLine.arguments
        guard args.count == 4, let kind = TrackedObjectKind(rawValue: args[2]),
              ["discard", "reuse"].contains(args[3]) else { throw CocoaError(.fileReadInvalidFileName) }
        guard let device = MTLCreateSystemDefaultDevice() else { fatalError("RealityKit requires Metal") }
        let directory = URL(fileURLWithPath: args[1], isDirectory: true)
        let url = directory.appendingPathComponent("object.usdz")
        let data = try Data(contentsOf: directory.appendingPathComponent("objectMetadata.json"))
        let box = try JSONDecoder().decode(Metadata.self, from: data).geometry.boundingBox
        let reuse = args[3] == "reuse"
        let root = Entity()
        let owner = UUID()
        let mask = ReferenceOcclusion()
        mask.enabled = true
        // Exclude the bulk of engine initialization from memory differences.
        let warmup = ModelEntity(mesh: .generateBox(size: 0.25))
        precondition(warmup.visualBounds(relativeTo: nil).extents.x > 0)
        let warm = try await Snapshot(device)
        var lookups = 0, loads = 0
        var first: UInt64 = 0
        var ready: [UInt64] = [], submit: [UInt64] = [], unchanged: [UInt64] = []
        weak var witness: ModelEntity?
        let changes = 30
        for index in 0...changes {
            let id = UUID()
            let raw = simd_float4x4.worldUp(position: [Float(index) * 0.001, 1, -1], yaw: 0.2)
            let state = StabilizedTrackedState(kind: kind, timestamp: 1, rawWorldTransform: raw,
                displayWorldTransform: matrix_identity_float4x4, rawBoundingBoxCenter: (box.min + box.max) * 0.5,
                rawBoundingBoxExtent: box.max - box.min, trackingState: .tracked, rawTimestamp: 1, lastSeenTimestamp: 1)
            let frame = ReplayFrame(index: index, time: 1, state: state, decision: .corrected, reference: nil)
            func update(_ anchor: UUID?) {
                mask.update(owner: owner, anchorID: anchor, frame: frame, fieldVisible: true, under: root) { object in
                    precondition(object == kind)
                    lookups += 1
                    return url
                }
            }

            if index > 0 {
                // Model both live identity changes, including a few empty ticks.
                mask.clear(keepingGeometry: reuse)
                for _ in 0..<3 { update(nil) }
                mask.clear(keepingGeometry: reuse)
                precondition(mask.status == .idle && root.children.isEmpty)
                if reuse { precondition(witness?.isEnabled == false && witness?.parent == nil) }
            }
            let start = now()
            update(id)
            let submitted = now()
            let pending = mask.status == .loading
            if pending { loads += 1 }
            while mask.status == .loading {
                precondition(now() - start < 15_000_000_000, "Timed out loading reference")
                try await Task.sleep(for: .microseconds(100))
            }
            let elapsed = now() - start
            if index == 0 { first = elapsed }
            else {
                ready.append(elapsed)
                submit.append(submitted - start)
            }
            guard mask.status == .ready,
                  let current = root.findEntity(named: "Reference depth mask") as? ModelEntity else {
                fatalError("Reference geometry unavailable")
            }
            if pending { precondition(!current.isEnabled) }
            if reuse && index > 0 { precondition(current === witness && current.isEnabled && !pending) }
            witness = current
            update(id)
            precondition(current.isEnabledInHierarchy && current.parent?.position == raw.translation)
            for _ in 0..<25 {
                let before = now()
                update(id)
                unchanged.append(now() - before)
            }
        }
        precondition(lookups == changes + 1 && loads == (reuse ? 1 : changes + 1))
        let attached = try await Snapshot(device)
        mask.clear(keepingGeometry: reuse)
        let detached = try await Snapshot(device)
        precondition(root.children.isEmpty && (witness != nil) == reuse)
        mask.enabled = false
        let disabled = try await Snapshot(device)
        precondition(witness == nil)

        if kind == .box && !reuse {
            print("kind,policy,changes,lookups,loads,first_ns,submit_p50_ns,ready_p50_ns,ready_p95_ns,ready_peak_ns,"
                + "unchanged_p50_ns,footprint_warm_bytes,footprint_attached_bytes,footprint_detached_bytes,"
                + "footprint_disabled_bytes,metal_warm_bytes,metal_attached_bytes,metal_detached_bytes,metal_disabled_bytes")
        }
        var row = [kind.rawValue, args[3], String(changes), String(lookups), String(loads)]
        row += [first, percentile(submit, 50), percentile(ready, 50), percentile(ready, 95),
                ready.max()!, percentile(unchanged, 50)].map(String.init)
        let snapshots = [warm, attached, detached, disabled]
        row += snapshots.map { String($0.footprint) } + snapshots.map { String($0.metal) }
        print(row.joined(separator: ","))
    }
}
