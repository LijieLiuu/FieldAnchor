#if os(macOS)
import CryptoKit
import Foundation
import Synchronization
import simd

/// Offline exchange. The viewer can inspect the baked GLBs and scalar bricks
/// without running Swift. The JSON attachments retain the exact inputs and poses.
enum FieldArchive {
    /// On export, freeze object-local pin positions at this exact replay time.
    /// The selected instant need not coincide with a volume sample.
    struct ProbeSelection: Sendable {
        let time: Double
        let a: SIMD3<Float>?
        let b: SIMD3<Float>?
    }

    enum ProbeProblem: String, LocalizedError {
        case invalid = "Choose at least one valid probe and a time in the take."
        case untracked = "Choose a tracked pose to place fixed grid probes."
        case outside = "A probe falls outside the volume. Move it closer to the object or export without probes."
        var errorDescription: String? { rawValue }
    }

    private struct Frame: Encodable {
        let timeUs: Int
        let state: String
        let display: SpatialTake.Pose?
        let raw: SpatialTake.Pose?
        let reference: SpatialTake.Pose?
        let opacity: Float

        init(timeUs: Int, replay: PreparedReplay) {
            self.timeUs = timeUs
            let sample = replay.sample(at: Double(timeUs) / 1_000_000)
            func relative(_ transform: simd_float4x4) -> SpatialTake.Pose {
                .init(transform: transform, origin: SpatialTake.stageOrigin)
            }
            state = sample.state.trackingState.rawValue
            display = sample.state.hasPose ? relative(sample.state.displayWorldTransform) : nil
            raw = sample.state.trackingState == .tracked ? relative(sample.state.rawWorldTransform) : nil
            reference = sample.reference.map(relative)
            opacity = sample.state.opacity(lossDuration: replay.parameters.temporaryLossDuration)
        }
    }

    private struct Timeline: Encodable {
        let version = 1
        let takeSHA256: String
        let frames: [Frame]
    }

    private static let geometryPath = "models/pose"
    private static let fieldPath = "fields/dipole"
    private static let takePath = "attachments/Take.json"
    private static let displayPath = "attachments/Display.json"
    private static let probePath = "attachments/Probes.csv"

    static func encode(_ replay: PreparedReplay, probes: ProbeSelection? = nil) async throws -> Data {
        try Task.checkCancellation()
        let take = try replay.take.withParameters(replay.parameters)
        let source = try take.encode()
        let digest = SHA256.hash(data: source).map { String(format: "%02x", $0) }.joined()
        guard let end = take.frames.last?.timeUs else { throw SpatialTake.Problem.duration }
        // Integer scheduling keeps a non-grid endpoint exactly once. The validated
        // 60 second take limit bounds this at 601 meshes and 601 x 32 KiB bricks.
        var ticks = Array(stride(from: 0, to: end, by: 100_000))
        // A viewer can merge solver times within 1 ppm, selecting the later
        // geometry at the earlier time. Keep only the exact endpoint in a tie.
        if let previous = ticks.last, end - previous <= end / 1_000_000 { ticks.removeLast() }
        ticks.append(end)
        let frames = ticks.map { Frame(timeUs: $0, replay: replay) }
        let timeline = Timeline(takeSHA256: digest, frames: frames)
        let grid = Grid(take: take, frames: frames)
        var report = try probes.map { try ProbeReport($0, replay: replay, grid: grid) }

        let files = FileManager.default
        let folder = files.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try files.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? files.removeItem(at: folder) }
        for path in [geometryPath, fieldPath, "attachments"] {
            try files.createDirectory(at: folder.appendingPathComponent(path), withIntermediateDirectories: true)
        }
        var paths: [String] = []
        func write(_ data: Data, to path: String) throws {
            let file = folder.appendingPathComponent(path)
            try data.write(to: file)
            // Keep the ZIP deterministic and omit local dates and ownership.
            try files.setAttributes([.modificationDate: Date(timeIntervalSince1970: 946_684_800)], ofItemAtPath: file.path)
            paths.append(path)
        }

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let manifest = try grid.manifest(take: take, times: ticks.map { Double($0) / 1_000_000 }, report: report)
        try write(manifest, to: "meta.json")
        let legend = report == nil ? notes : notes + "\n" + ProbeReport.notes
        try write(Data(legend.utf8), to: "notes.txt")
        try write(source, to: takePath)
        try write(try encoder.encode(timeline), to: displayPath)
        for (index, frame) in frames.enumerated() {
            try Task.checkCancellation()
            let step = String(format: "%04d", index + 1)
            try write(try mesh(frame, grid: grid, take: take), to: "\(geometryPath)/\(step).glb")
            let brick = grid.brick(frame, take: take)
            report?.append(step: index + 1, frame: frame, brick: brick)
            try write(brick, to: "\(fieldPath)/\(step).bin")
        }
        if let report { try write(Data(report.csv.utf8), to: probePath) }
        try await compress(paths, in: folder)
        try Task.checkCancellation()
        return try Data(contentsOf: folder.appendingPathComponent("FieldAnchor.zip"))
    }

    private static let notes = """
    FieldAnchor uses right-handed, Y-up meters relative to the replay stage.
    Cyan marks the display pose, coral the raw pose and gold the synthetic reference when available.
    Gray dots bound a fixed grid. During a gap the predicted pose fades and the scalar grid is unavailable.
    Each cell contains ideal dipole magnitude in relative units, clipped to 12.7. No field is measured.
    The dipole points along object +X. Its origin is the bounding box center and one length is its longest side.
    Byte 0 means unavailable. Bytes 1 to 255 span 0 to 12.7 in steps of 0.05, x fastest.
    Steps are sampled at 10 Hz and the exact end time. The endpoint replaces a tick within one part per million.
    Hold the last step between samples.
    Display.json gives relative poses with XYZW rotations and microsecond times. Its digest identifies Take.json.
    """

    /// Use the system ZIP encoder in a private directory and pass only generated
    /// names as arguments. No shell, input filenames, or inherited ZIP options.
    private static func compress(_ paths: [String], in folder: URL) async throws {
        let zip = Process()
        zip.executableURL = URL(fileURLWithPath: "/usr/bin/zip")
        zip.currentDirectoryURL = folder
        zip.environment = ["TZ": "UTC", "PATH": "/usr/bin:/bin"]
        zip.arguments = ["-q", "-X", "-T", "FieldAnchor.zip"] + paths
        try await runCompressor(zip)
    }

    static func runCompressor(_ zip: Process, beforeLaunch: () -> Void = {}) async throws {
        // Successful launch and task cancellation each arrive at most once.
        // Whichever arrives second can safely signal the child, even if it has
        // already exited. Only the exit handler can finish a successful launch.
        let firstEvent = Atomic(false)
        @Sendable func launchedOrCancelled() {
            if firstEvent.exchange(true, ordering: .acquiringAndReleasing) { zip.terminate() }
        }
        try await withTaskCancellationHandler {
            try Task.checkCancellation()
            let status: Int32 = try await withCheckedThrowingContinuation { completion in
                zip.terminationHandler = { completed in completion.resume(returning: completed.terminationStatus) }
                beforeLaunch()
                do {
                    try zip.run()
                    launchedOrCancelled()
                } catch { completion.resume(throwing: error) }
            }
            try Task.checkCancellation()
            guard status == 0 else { throw CocoaError(.fileWriteUnknown) }
        } onCancel: {
            launchedOrCancelled()
        }
    }

    private struct ProbeReport {
        static let notes = """
        Probes.csv tracks fixed cells in the replay grid. Labels mark their centers as the object moves.
        Selected positions and cell centers use stage-relative meters. Local offsets use object lengths from its center.
        Steps start at 1. Cell indices start at 0. A shared cell has one label and a row for each pin.
        Byte 0 has no magnitude, including the excluded core. Byte 1 represents zero. Byte 255 is the top bin.
        """

        private struct Cell {
            let name: String
            let index: SIMD3<Int>
            let center: SIMD3<Double>
            let csvFields: String
        }

        private let cells: [Cell]
        private var sameCell: Bool { cells.count == 2 && cells[0].index == cells[1].index }
        private(set) var csv = "step,time_us,state,probe,selected_time_s,local_x,local_y,local_z," +
            "selected_x_m,selected_y_m,selected_z_m,cell_x,cell_y,cell_z," +
            "cell_center_x_m,cell_center_y_m,cell_center_z_m,same_cell,byte,magnitude_relative\n"

        init(_ selection: ProbeSelection, replay: PreparedReplay, grid: Grid) throws {
            guard (0...replay.duration).contains(selection.time) else { throw ProbeProblem.invalid }
            let state = replay.sample(at: selection.time).state
            guard state.trackingState == .tracked else { throw ProbeProblem.untracked }
            let pose = SpatialTake.Pose(transform: state.displayWorldTransform, origin: SpatialTake.stageOrigin)
            let q = simd_quatd(vector: SIMD4<Double>(pose.rotation)).normalized
            let origin = SIMD3<Double>(grid.origin)
            let pitch = SIMD3<Double>(grid.size) / Double(Grid.count)
            var selected: [Cell] = []
            for (name, pin) in [("A", selection.a), ("B", selection.b)] {
                guard let pin else { continue }
                guard FieldProbe(pin) != nil else { throw ProbeProblem.invalid }
                let offset = SIMD3<Double>(replay.take.center) + SIMD3<Double>(pin) * Double(replay.take.extent.max())
                let point = SIMD3<Double>(pose.position) + q.act(offset)
                // Half-open cells. Reject out-of-grid pins before truncating
                // small negative coordinates to zero. Never snap to an edge.
                let c = (point - origin) / pitch
                guard c.min() >= 0 && c.max() < Double(Grid.count) else { throw ProbeProblem.outside }
                let i = SIMD3(Int(c.x), Int(c.y), Int(c.z))
                let center = origin + (SIMD3<Double>(i) + 0.5) * pitch
                let fields = "\(name),\(selection.time),\(pin.x),\(pin.y),\(pin.z)," +
                    "\(point.x),\(point.y),\(point.z),\(i.x),\(i.y),\(i.z),\(center.x),\(center.y),\(center.z)"
                selected.append(Cell(name: name, index: i, center: center, csvFields: fields))
            }
            guard !selected.isEmpty else { throw ProbeProblem.invalid }
            cells = selected
        }

        var labels: [[String: Any]] {
            cells.prefix(sameCell ? 1 : cells.count).map { cell in
                let name = sameCell ? "A + B" : cell.name
                let p = cell.center
                return ["text": "\(name) · fixed grid cell", "position": [p.x, p.y, p.z]]
            }
        }

        mutating func append(step: Int, frame: Frame, brick: Data) {
            // Read exactly the bytes a consumer will open, including missing
            // data and saturation. A moving analytic pin has a different value.
            for cell in cells {
                let i = cell.index
                let byte = brick[i.x + Grid.count * (i.y + Grid.count * i.z)]
                let value = byte == 0 ? "" : String(Double(byte - 1) / 20)
                csv += "\(step),\(frame.timeUs),\(frame.state),\(cell.csvFields),\(sameCell ? 1 : 0),\(byte),\(value)\n"
            }
        }
    }

    private struct Grid {
        static let count = 32
        let origin: SIMD3<Float>
        let size: SIMD3<Float>

        init(take: SpatialTake, frames: [Frame]) {
            var low = SIMD3<Float>(repeating: .infinity)
            var high = SIMD3<Float>(repeating: -.infinity)
            for frame in frames {
                for pose in [frame.display, frame.raw, frame.reference].compactMap({ $0 }) {
                    let center = pose.position + simd_quatf(vector: pose.rotation).act(take.center)
                    low = simd_min(low, center)
                    high = simd_max(high, center)
                }
            }
            // Delayed reports can all expire before presentation. Center the
            // empty grid on the first report without showing it or filling any cells.
            if low.x > high.x {
                low = take.frames.first?.observation.map {
                    $0.position + simd_quatf(vector: $0.rotation).normalized.act(take.center)
                } ?? .zero
                high = low
            }
            let pad = SIMD3(repeating: take.extent.max() * 1.25)
            origin = low - pad
            size = high - low + 2 * pad
        }

        func manifest(take: SpatialTake, times: [Double], report: ProbeReport?) throws -> Data {
            let label = take.source == .synthetic ? "Synthetic" : "Recorded"
            var model: [String: Any] = [
                "name": "\(label) \(take.kind.label)",
                "parts": [["name": "Poses", "path": geometryPath, "times": times]],
                "fields": [[
                    "name": "Dipole", "quantity": "Modeled magnitude", "unit": "relative",
                    "range": [0, 12.7], "cells": [Self.count, Self.count, Self.count],
                    "box": ["origin": xyz(origin), "size": xyz(size)], "path": fieldPath, "times": times
                ]],
                "field": "Dipole"
            ]
            var paths = [takePath, displayPath]
            if let report {
                model["labels"] = report.labels
                paths.append(probePath)
            }
            return try json(["title": "FieldAnchor", "models": [model], "notes": "notes.txt",
                             "attachments": paths])
        }

        func brick(_ frame: Frame, take: SpatialTake) -> Data {
            let n = Self.count
            var data = Data(count: n * n * n)
            // Never turn a predicted pose into a scalar reading or fade values
            // toward a false numeric zero. The singular center is also absent.
            guard frame.state == TrackingLifecycleState.tracked.rawValue, let pose = frame.display else { return data }
            // Subtract meter-scale anchors and rotated mesh offsets before
            // sampling a fine grid to avoid cancellation for tiny objects.
            let q = simd_quatd(vector: SIMD4<Double>(pose.rotation)).normalized
            let originOffset = SIMD3<Double>(origin) - SIMD3<Double>(pose.position) - q.act(SIMD3<Double>(take.center))
            let direction = SIMD3<Float>(q.act(SIMD3<Double>(Dipole.axis)))
            let pitch = SIMD3<Double>(size) / Double(n)
            let scale = take.extent.max()
            data.withUnsafeMutableBytes { (bytes: UnsafeMutableRawBufferPointer) in
                for z in 0..<n {
                    for y in 0..<n {
                        for x in 0..<n {
                            let cell = SIMD3(Double(x), Double(y), Double(z)) + 0.5
                            let delta = SIMD3<Float>(originOffset + cell * pitch)
                            if let strength = Dipole.magnitude(at: delta / scale, along: direction) {
                                bytes[x + n * (y + n * z)] = 1 + UInt8(min(254, (strength * 20).rounded()))
                            }
                        }
                    }
                }
            }
            return data
        }
    }

    private static func xyz(_ v: SIMD3<Float>) -> [Float] { [v.x, v.y, v.z] }

    private static func json(_ value: [String: Any]) throws -> Data {
        // Foundation raises an Objective-C exception for non-finite numbers,
        // which a Swift catch cannot intercept. Fail as a normal export error.
        guard JSONSerialization.isValidJSONObject(value) else { throw SpatialTake.Problem.invalid }
        return try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys, .withoutEscapingSlashes])
    }

    /// A complete glTF scene per step. Each outline is one indexed triangle
    /// primitive so an estimate and both comparisons cost at most four draws
    /// including the permanent corner markers. Mesh positions are object-local.
    private struct Geometry {
        var positions: [Float] = []
        var indices: [UInt16] = []
        var minimum = SIMD3<Float>(repeating: .infinity)
        var maximum = SIMD3<Float>(repeating: -.infinity)

        mutating func block(center: SIMD3<Float>, size: SIMD3<Float>) {
            let base = UInt16(positions.count / 3)
            let lo = center - 0.5 * size
            minimum = simd_min(minimum, lo)
            maximum = simd_max(maximum, lo + size)
            for i in 0..<8 {
                let corner = SIMD3(Float(i & 1), Float((i >> 1) & 1), Float(i >> 2))
                positions += xyz(lo + size * corner)
            }
            let triangles: [UInt16] = [
                0,4,2, 2,4,6, 1,3,5, 3,7,5, 0,1,4, 1,5,4, 2,6,3, 3,6,7,
                0,2,1, 1,2,3, 4,5,6, 5,7,6
            ]
            indices += triangles.map { $0 + base }
        }

        static func outline(_ take: SpatialTake, thickness: Float) -> Self {
            var shape = Geometry()
            let width = take.extent.max() * thickness
            for axis in 0..<3 {
                var size = SIMD3(repeating: width)
                size[axis] += take.extent[axis]
                for i in 0..<4 {
                    var offset = SIMD3<Float>.zero
                    offset[(axis + 1) % 3] = (i & 1) == 0 ? -0.5 : 0.5
                    offset[(axis + 2) % 3] = (i & 2) == 0 ? -0.5 : 0.5
                    shape.block(center: take.center + offset * take.extent, size: size)
                }
            }
            return shape
        }
    }

    private static func mesh(_ frame: Frame, grid: Grid, take: SpatialTake) throws -> Data {
        var nodes: [[String: Any]] = []
        var materials: [[String: Any]] = []
        var meshes: [[String: Any]] = []
        var views: [[String: Any]] = []
        var accessors: [[String: Any]] = []
        var binary = Data()
        func add(_ name: String, _ shape: Geometry, pose: SpatialTake.Pose? = nil,
                 color: [Float], alpha: Float = 1) {
            let index = nodes.count
            var node: [String: Any] = ["name": name, "mesh": index]
            if let pose {
                let q = pose.rotation
                node["translation"] = xyz(pose.position)
                node["rotation"] = [q.x, q.y, q.z, q.w]
            }
            nodes.append(node)
            let pbr: [String: Any] = ["baseColorFactor": color + [alpha], "metallicFactor": 0]
            materials.append(["name": name, "pbrMetallicRoughness": pbr, "alphaMode": alpha < 1 ? "BLEND" : "OPAQUE",
                              "extensions": ["KHR_materials_unlit": [:] as [String: Any]]])
            let primitive: [String: Any] = ["attributes": ["POSITION": accessors.count],
                                            "indices": accessors.count + 1, "material": index]
            meshes.append(["primitives": [primitive]])
            accessors.append(["bufferView": views.count, "componentType": 5126, "type": "VEC3",
                              "count": shape.positions.count / 3, "min": xyz(shape.minimum), "max": xyz(shape.maximum)])
            views.append(["buffer": 0, "byteOffset": binary.count, "byteLength": shape.positions.count * 4,
                          "target": 34962])
            shape.positions.withUnsafeBytes { binary.append(contentsOf: $0) }
            accessors.append(["bufferView": views.count, "componentType": 5123, "type": "SCALAR",
                              "count": shape.indices.count])
            views.append(["buffer": 0, "byteOffset": binary.count, "byteLength": shape.indices.count * 2,
                          "target": 34963])
            shape.indices.withUnsafeBytes { binary.append(contentsOf: $0) }
        }

        var markers = Geometry()
        let marker = SIMD3(repeating: grid.size.min() * 0.012)
        for i in 0..<8 {
            let corner = SIMD3(Float(i & 1), Float((i >> 1) & 1), Float(i >> 2))
            let center = grid.origin + marker * 0.5 + corner * (grid.size - marker)
            markers.block(center: center, size: marker)
        }
        add("Bounds", markers, color: [0.22, 0.28, 0.32])
        if let raw = frame.raw {
            add("Raw", .outline(take, thickness: 0.010), pose: raw, color: [1, 0.22, 0.18])
        }
        if let reference = frame.reference {
            add("Reference", .outline(take, thickness: 0.014), pose: reference, color: [1, 0.61, 0.19])
        }
        if let display = frame.display {
            add("Display", .outline(take, thickness: 0.020), pose: display, color: [0.10, 0.89, 0.75], alpha: frame.opacity)
        }

        var document = try json([
            "asset": ["version": "2.0"], "extensionsUsed": ["KHR_materials_unlit"],
            "scene": 0, "scenes": [["nodes": Array(nodes.indices)]], "nodes": nodes, "meshes": meshes,
            "materials": materials, "accessors": accessors, "bufferViews": views, "buffers": [["byteLength": binary.count]]
        ])
        while document.count % 4 != 0 { document.append(0x20) }
        // glTF 2.0 GLB layout. The binary block is always four-byte aligned
        // because each cuboid has 24 packed floats and 36 UInt16 indices.
        let header: [UInt32] = [0x46546C67, 2, UInt32(28 + document.count + binary.count), UInt32(document.count), 0x4E4F534A]
        let chunk: [UInt32] = [UInt32(binary.count), 0x004E4942]
        var glb = header.withUnsafeBytes { Data($0) }
        glb.append(document)
        chunk.withUnsafeBytes { glb.append(contentsOf: $0) }
        glb.append(binary)
        return glb
    }
}
#endif
