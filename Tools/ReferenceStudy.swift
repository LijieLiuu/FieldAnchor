// From the repository root on macOS with Metal:
// xcrun swift -swift-version 6 -O Tools/ReferenceStudy.swift
// Compares projected coverage and depth of the trained mesh and its bounding
// box. This measures geometry in isolation, without a headset or a live pose.
import Foundation
import Metal
import RealityKit
import simd

typealias Point = SIMD3<Float>
enum StudyError: Error { case needsMetal, extraction, unsupportedMesh, mismatchedBounds, noCoverage }

struct Metadata: Decodable {
    struct Geometry: Decodable { let boundingBox: Bounds }
    let geometry: Geometry
}

struct Bounds: Decodable {
    let min, max: Point
    var center: Point { (min + max) * 0.5 }
    var extent: Point { max - min }

    func triangles(scale: Float) -> [Point] {
        let half = extent * 0.5 * scale
        let face: [SIMD2<Float>] = [[-1,-1], [1,-1], [1,1], [-1,-1], [1,1], [-1,1]]
        var points: [Point] = []
        for axis in 0..<3 {
            for side: Float in [-1, 1] {
                for corner in face {
                    var p = Point.zero
                    p[axis] = side
                    p[(axis + 1) % 3] = corner.x
                    p[(axis + 2) % 3] = corner.y
                    points.append(center + half * p)
                }
            }
        }
        return points
    }
}

@MainActor func load(_ name: String) async throws -> (Bounds, [Point]) {
    let files = FileManager.default
    let folder = files.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    try files.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    defer { try? files.removeItem(at: folder) }
    let file = URL(fileURLWithPath: "BoxFieldLab/Resources/ReferenceObjects/\(name).referenceObject")
    let unzip = Process()
    unzip.executableURL = URL(fileURLWithPath: "/usr/bin/unzip")
    unzip.currentDirectoryURL = folder
    unzip.arguments = ["-nqq", file.path, "object.usdz", "objectMetadata.json"]
    unzip.environment = [:]
    try unzip.run()
    unzip.waitUntilExit()
    guard unzip.terminationStatus == 0 else { throw StudyError.extraction }
    let data = try Data(contentsOf: folder.appendingPathComponent("objectMetadata.json"))
    let bounds = try JSONDecoder().decode(Metadata.self, from: data).geometry.boundingBox
    let entity = try await ModelEntity(contentsOf: folder.appendingPathComponent("object.usdz"))
    guard entity.children.isEmpty, let mesh = entity.model?.mesh.contents else { throw StudyError.unsupportedMesh }

    // The flattened model still contains instances. Keep all transforms in
    // trained anchor space and check the actual vertices against the metadata.
    var triangles: [Point] = []
    for instance in mesh.instances {
        guard let model = mesh.models.first(where: { $0.id == instance.model }) else { throw StudyError.unsupportedMesh }
        let transform = entity.transform.matrix * instance.transform
        for part in model.parts {
            guard let indices = part.triangleIndices?.elements, indices.count.isMultiple(of: 3) else {
                throw StudyError.unsupportedMesh
            }
            let vertices = part.positions.elements.map { p in
                let v = transform * SIMD4(p, 1)
                return Point(v.x, v.y, v.z)
            }
            for i in indices { triangles.append(vertices[Int(i)]) }
        }
    }
    let low = triangles.reduce(Point(repeating: .infinity), simd_min)
    let high = triangles.reduce(Point(repeating: -.infinity), simd_max)
    guard simd_distance(low, bounds.min) < 0.001, simd_distance(high, bounds.max) < 0.001 else {
        throw StudyError.mismatchedBounds
    }
    return (bounds, triangles)
}

struct Camera {
    static let side = 1024
    static let views = 50
    let right, up, toward, focus: Point
    let distance: Float
    init(_ bounds: Bounds, view: Int) {
        // Fibonacci sphere, half a band from each pole.
        let phi = Float(view) * 2.39996323
        let y = 2 * (Float(view) + 0.5) / Float(Self.views) - 1
        let r = sqrt(1 - y*y)
        toward = simd_normalize(Point(cos(phi) * r, y, sin(phi) * r))
        right = simd_normalize(simd_cross([0, 1, 0], toward))
        up = simd_cross(toward, right)
        focus = bounds.center
        distance = bounds.extent.max() * 3
    }

    func project(_ p: Point) -> Point {
        let v = p - focus
        let depth = distance - simd_dot(toward, v)
        let center = Float(Self.side - 1) * 0.5
        let focal = Float(Self.side) * 2.2
        return [center + focal * simd_dot(right, v) / depth, center + focal * simd_dot(up, v) / depth, 1 / depth]
    }

    // Two-sided triangles, one sample per pixel at its center. Interpolate
    // inverse depth in screen space and keep the nearest covered surface.
    func rasterize(_ points: [Point]) -> [Float] {
        let n = Self.side
        var buffer = [Float](repeating: 0, count: n * n)
        for i in stride(from: 0, to: points.count, by: 3) {
            let a = project(points[i]), b = project(points[i+1]), c = project(points[i+2])
            let u = b - a, v = c - a
            let det = u.x * v.y - u.y * v.x
            if abs(det) < 1e-7 { continue }
            let low = simd_min(a, simd_min(b, c)), high = simd_max(a, simd_max(b, c))
            let left = max(0, Int(ceil(low.x))), right = min(n - 1, Int(floor(high.x)))
            let bottom = max(0, Int(ceil(low.y))), top = min(n - 1, Int(floor(high.y)))
            guard left <= right, bottom <= top else { continue }
            for y in bottom...top {
                for x in left...right {
                    let dx = Float(x) - a.x, dy = Float(y) - a.y
                    let s = (dx * v.y - dy * v.x) / det
                    let t = (dy * u.x - dx * u.y) / det
                    guard s >= -1e-6, t >= -1e-6, s + t <= 1.000001 else { continue }
                    let pixel = y * n + x
                    buffer[pixel] = max(buffer[pixel], a.z + s * u.z + t * v.z)
                }
            }
        }
        return buffer
    }
}

struct Totals {
    var mesh = 0, box = 0, shared = 0
    var absolute = 0.0, signed = 0.0
    mutating func add(_ surface: [Float], _ proxy: [Float]) {
        for i in surface.indices {
            if surface[i] > 0 { mesh += 1 }
            if proxy[i] > 0 { box += 1 }
            guard surface[i] > 0, proxy[i] > 0 else { continue }
            shared += 1
            let delta = (1 / Double(surface[i]) - 1 / Double(proxy[i])) * 1000
            absolute += abs(delta)
            signed += delta
        }
    }
}

do {
    guard MTLCreateSystemDefaultDevice() != nil else { throw StudyError.needsMetal }
    let scales: [Float] = [1, 0.97]
    var rows: [String] = []
    for name in ["Box", "Keyboard", "Phone"] {
        let (bounds, vertices) = try await load(name)
        let boxes = scales.map { bounds.triangles(scale: $0) }
        var totals = scales.map { _ in Totals() }
        for view in 0..<Camera.views {
            let camera = Camera(bounds, view: view)
            let surface = camera.rasterize(vertices)
            for i in scales.indices { totals[i].add(surface, camera.rasterize(boxes[i])) }
        }
        for (scale, t) in zip(scales, totals) {
            guard t.shared > 0 else { throw StudyError.noCoverage }
            let metrics = [100 * Double(t.box - t.shared) / Double(t.box),
                           100 * Double(t.mesh - t.shared) / Double(t.mesh),
                           t.absolute / Double(t.shared), t.signed / Double(t.shared)]
            let values = metrics.map { String(format: "%.5f", locale: Locale(identifier: "en_US_POSIX"), $0) }
            let setup = "\(name),\(vertices.count / 3),\(Camera.views),\(Camera.side),\(scale)"
            rows.append("\(setup),\(t.mesh),\(t.box),\(t.shared)," + values.joined(separator: ","))
        }
    }
    print("reference,mesh_triangles,views,side_px,box_scale,mesh_pixels,box_pixels,shared_pixels," +
          "box_only_pct_of_box,mesh_only_pct_of_mesh,shared_depth_mae_mm,shared_mean_mesh_minus_box_mm")
    for row in rows { print(row) }
} catch {
    FileHandle.standardError.write(Data("Reference study failed: \(error)\n".utf8))
    exit(1)
}
