#if os(macOS)
import CryptoKit
import Foundation
import Testing
import simd
@testable import FieldAnchor

@Suite("Godot archive exchange")
struct FieldArchiveTests {
    private struct Timeline: Decodable {
        struct Sample: Decodable {
            let timeUs: Int
            let state: String
            let display: SpatialTake.Pose?
            let raw: SpatialTake.Pose?
            let reference: SpatialTake.Pose?
            let opacity: Float
        }
        let version: Int
        let takeSHA256: String
        let frames: [Sample]
    }

    private struct Manifest: Decodable {
        struct Model: Decodable {
            struct Part: Decodable { let path: String; let times: [Double] }
            struct Field: Decodable {
                struct Box: Decodable { let origin: SIMD3<Float>; let size: SIMD3<Float> }
                let path: String
                let times: [Double]
                let cells: [Int]
                let range: [Double]
                let box: Box
            }
            struct Label: Decodable { let text: String; let position: SIMD3<Double> }
            let parts: [Part]
            let fields: [Field]
            let labels: [Label]?
        }
        let models: [Model]
        let attachments: [String]
    }

    private struct Node: Decodable {
        let name: String
        let translation: SIMD3<Float>?
        let rotation: SIMD4<Float>?
    }

    private func nodes(in data: Data) throws -> [Node] {
        struct Scene: Decodable { let nodes: [Node] }
        func word(_ i: Int) -> Int {
            data.withUnsafeBytes { Int($0.loadUnaligned(fromByteOffset: i, as: UInt32.self)) }
        }
        try #require(data.count >= 28)
        #expect(word(0) == 0x46546C67 && word(4) == 2 && word(8) == data.count)
        let end = 20 + word(12)
        try #require(end + 8 < data.count)
        #expect(end.isMultiple(of: 4) && word(16) == 0x4E4F534A)
        #expect(word(end) + end + 8 == data.count && word(end + 4) == 0x004E4942)
        return try JSONDecoder().decode(Scene.self, from: data[20..<end]).nodes
    }

    /// Exercise a separate reader against output from our encoder only.
    private func inspect(_ data: Data, probes: Bool = false,
                         body: (Manifest, Timeline, SpatialTake, (String) throws -> Data) throws -> Void) throws {
        let fm = FileManager.default
        let folder = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: folder) }
        try data.write(to: folder.appendingPathComponent("test.zip"))
        let unzip = Process()
        unzip.executableURL = URL(fileURLWithPath: "/usr/bin/unzip")
        unzip.currentDirectoryURL = folder
        unzip.arguments = ["-qq", "test.zip"]
        unzip.environment = [:]
        try unzip.run()
        unzip.waitUntilExit()
        try #require(unzip.terminationStatus == 0)
        func read(_ path: String) throws -> Data { try Data(contentsOf: folder.appendingPathComponent(path)) }
        let manifest = try JSONDecoder().decode(Manifest.self, from: read("meta.json"))
        let timeline = try JSONDecoder().decode(Timeline.self, from: read("attachments/Display.json"))
        let source = try read("attachments/Take.json")
        let digest = SHA256.hash(data: source).map { String(format: "%02x", $0) }.joined()
        #expect(timeline.version == 1 && timeline.takeSHA256 == digest)
        var expected = ["attachments/Take.json", "attachments/Display.json"]
        if probes { expected.append("attachments/Probes.csv") }
        #expect(manifest.attachments == expected)
        try #require(manifest.models.count == 1)
        #expect((manifest.models[0].labels != nil) == probes)
        try #require(manifest.models[0].parts.count == 1 && manifest.models[0].fields.count == 1)
        let times = timeline.frames.map { Double($0.timeUs) / 1_000_000 }
        #expect(manifest.models[0].parts[0].times == times && manifest.models[0].fields[0].times == times)
        try body(manifest, timeline, SpatialTake.decode(source), read)
    }

    @Test func gapAndLossAreExplicitAndTheActivePresetTravelsWithTheTake() async throws {
        let take = try TrackingScenario.hiddenStop.makeTake()
        let replay = PreparedReplay(take, parameters: StabilizerPreset.responsive.parameters)
        let data = try await FieldArchive.encode(replay)
        try inspect(data) { manifest, timeline, source, read in
            #expect(source.frames == take.frames && source.parameters == replay.parameters)
            #expect(timeline.frames.map(\.timeUs) == Array(stride(from: 0, through: 8_000_000, by: 100_000)))
            let model = manifest.models[0]
            for (index, frame) in timeline.frames.enumerated() {
                let step = String(format: "%04d", index + 1)
                let scene = try nodes(in: read(model.parts[0].path + "/\(step).glb"))
                let brick = try read(model.fields[0].path + "/\(step).bin")
                let expected = replay.sample(at: Double(frame.timeUs) / 1_000_000)
                #expect(frame.state == expected.state.trackingState.rawValue)
                #expect(frame.reference != nil && scene.contains { $0.name == "Reference" })
                #expect(scene.contains { $0.name == "Bounds" })
                let tracked = expected.state.trackingState == .tracked
                #expect((frame.raw != nil) == tracked)
                #expect(scene.contains { $0.name == "Raw" } == tracked)
                #expect(brick.count == 32 * 32 * 32 && brick.contains { $0 != 0 } == tracked)
                let display = scene.first { $0.name == "Display" }
                #expect((display != nil) == expected.state.hasPose)
                #expect(display?.translation == frame.display?.position && display?.rotation == frame.display?.rotation)
                if let pose = frame.display {
                    #expect(simd_distance(pose.matrix.translation, expected.state.displayWorldTransform.translation) < 1e-6)
                }
            }
            #expect(timeline.frames[25].opacity > 0 && timeline.frames[25].opacity < 1)
            #expect(timeline.frames[45].opacity == 0 && timeline.frames[45].display == nil)
        }
    }

    @Test func tiltedPhoneBricksUseInversePoseCellCentersAndXFastestOffset() async throws {
        let replay = PreparedReplay(try TrackingScenario.phoneLift.makeTake())
        let data = try await FieldArchive.encode(replay)
        try inspect(data) { manifest, timeline, take, read in
            let field = manifest.models[0].fields[0]
            #expect(field.cells == [32, 32, 32] && field.range == [0, 12.7])
            let grid = try read(field.path + "/0030.bin")
            let pose = try #require(timeline.frames[29].display)
            let inverse = pose.matrix.inverse
            var largestError: Float = 0
            var missing = 0
            for i in grid.indices {
                let cell = SIMD3(Float(i % 32), Float(i / 32 % 32), Float(i / 1024))
                let world = field.box.origin + field.box.size * ((cell + 0.5) / 32) + SpatialTake.stageOrigin
                let p = (inverse.transformPoint(world) - take.center) / take.extent.max()
                guard let vector = Dipole.field(at: p) else {
                    #expect(grid[i] == 0)
                    missing += 1
                    continue
                }
                let value = (Float(grid[i]) - 1) / 20
                largestError = max(largestError, abs(value - min(12.7, simd_length(vector))))
            }
            #expect(largestError < 0.0251)
            #expect(missing > 0 && grid.contains(255))
        }
    }

    private func probeRows(_ data: Data) throws -> [[Substring]] {
        let lines = String(decoding: data, as: UTF8.self).split(separator: "\n")
        let header = "step,time_us,state,probe,selected_time_s,local_x,local_y,local_z," +
            "selected_x_m,selected_y_m,selected_z_m,cell_x,cell_y,cell_z," +
            "cell_center_x_m,cell_center_y_m,cell_center_z_m,same_cell,byte,magnitude_relative"
        #expect(lines.first.map(String.init) == header)
        let rows = lines.dropFirst().map { $0.split(separator: ",", omittingEmptySubsequences: false) }
        try #require(rows.allSatisfy { $0.count == 20 })
        return rows
    }

    @Test func fixedCellsAndEmbeddedFilterMatchFreshReconstructionAfterRetuning() async throws {
        let take = try TrackingScenario.delayedSlide.makeTake()
        var settings = take.parameters
        settings.predictionLeadTime = 0.18
        settings.maxPredictionStepMeters = 0.012
        let pins = FieldArchive.ProbeSelection(time: 4.512345, a: [0.8, 0, 0], b: [0, 0.8, 0])
        let shared = PreparedReplay(retuning: PreparedReplay(take), parameters: settings)
        let rebuilt = PreparedReplay(try take.withParameters(settings))
        let actual = try await FieldArchive.encode(shared, probes: pins)
        let expected = try await FieldArchive.encode(rebuilt, probes: pins)
        #expect(actual == expected)
    }

    @Test func probesFreezeAtTheExactPoseAndReadTheExportedBytes() async throws {
        let replay = PreparedReplay(try TrackingScenario.phoneLift.makeTake())
        let a = try #require(FieldProbe([0.8, 0, 0]))
        let b = try #require(FieldProbe([0, 0.8, 0]))
        let time = 2.163481
        let state = replay.sample(at: time).state
        let data = try await FieldArchive.encode(replay, probes: .init(time: time, a: a.local, b: b.local))
        try inspect(data, probes: true) { manifest, timeline, _, read in
            let model = manifest.models[0]
            let field = model.fields[0]
            let labels = try #require(model.labels)
            try #require(labels.map(\.text) == ["A · fixed grid cell", "B · fixed grid cell"])
            let rows = try probeRows(read("attachments/Probes.csv"))
            try #require(rows.count == 2 * timeline.frames.count)
            for (j, pin) in [a, b].enumerated() {
                let row = rows[j]
                let point = pin.position(in: state) - SpatialTake.stageOrigin
                let coordinates = row[8...10].compactMap { Float($0) }
                try #require(coordinates.count == 3)
                let position = SIMD3<Float>(coordinates)
                #expect(simd_distance(position, point) < 1e-6)
                #expect(row[3] == (j == 0 ? "A" : "B") && Double(row[4]) == time)
                #expect(row[5...7].compactMap { Float($0) } == [pin.local.x, pin.local.y, pin.local.z])
                let cell = (point - field.box.origin) / field.box.size * 32
                let x = Int(cell.x), y = Int(cell.y), z = Int(cell.z)
                #expect(row[11...13].compactMap { Int($0) } == [x, y, z])
                let center = SIMD3<Double>(field.box.origin) + SIMD3<Double>(field.box.size) *
                    ((SIMD3(Double(x), Double(y), Double(z)) + 0.5) / 32)
                #expect(simd_distance(center, labels[j].position) < 1e-12)
                #expect(row[14...16].compactMap { Double($0) } == [center.x, center.y, center.z])
                #expect(row[17] == "0")
                var seen = Set<UInt8>()
                for (i, frame) in timeline.frames.enumerated() {
                    let step = String(format: "%04d", i + 1)
                    let brick = try read(field.path + "/\(step).bin")
                    let value = brick[x + 32 * (y + 32 * z)]
                    let current = rows[2 * i + j]
                    #expect(Int(current[0]) == i + 1 && Int(current[1]) == frame.timeUs)
                    #expect(current[2] == frame.state && current[3...17] == row[3...17])
                    #expect(UInt8(current[18]) == value)
                    if value == 0 { #expect(current[19].isEmpty) }
                    else { #expect(Double(current[19]) == Double(value - 1) / 20) }
                    seen.insert(value)
                }
                #expect(seen.contains(0) && seen.count > 2)
            }
        }
    }

    @Test func probeCellsAreHalfOpenAndSharedLabelsDoNotHideRows() async throws {
        let pose = SpatialTake.Pose(position: .zero, rotation: [0, 0, 0, 1])
        let take = try SpatialTake(source: .arkit, kind: .box, center: .zero, extent: [1, 1, 1],
            parameters: .defaults, frames: [
                .init(timeUs: 0, event: .pose, observation: pose, reference: nil),
                .init(timeUs: 123_456, event: .removed, observation: nil, reference: nil)
            ])
        let replay = PreparedReplay(take)
        let pair = FieldArchive.ProbeSelection(time: 0, a: [-1.25, 0, 0], b: [-1.24, 0, 0])
        let data = try await FieldArchive.encode(replay, probes: pair)
        try inspect(data, probes: true) { manifest, _, _, read in
            #expect(manifest.models[0].labels?.map(\.text) == ["A + B · fixed grid cell"])
            let rows = try probeRows(read("attachments/Probes.csv"))
            try #require(rows.count == 6)
            #expect(rows.allSatisfy { $0[11] == "0" && $0[12] == "16" && $0[13] == "16" && $0[17] == "1" })
            #expect(rows[4][1] == "123456" && rows[4][18] == "0" && rows[4][19].isEmpty)
        }
        for x: Float in [-1.25001, 1.25] {
            await #expect(throws: FieldArchive.ProbeProblem.outside) {
                try await FieldArchive.encode(replay, probes: .init(time: 0, a: nil, b: [x, 0, 0]))
            }
        }
        for pin: SIMD3<Float>? in [nil, .zero, [.nan, 0, 0], [0, 1.46, 0]] {
            await #expect(throws: FieldArchive.ProbeProblem.invalid) {
                try await FieldArchive.encode(replay, probes: .init(time: 0, a: pin, b: nil))
            }
        }
        await #expect(throws: FieldArchive.ProbeProblem.untracked) {
            try await FieldArchive.encode(replay, probes: .init(time: take.duration, a: pair.a, b: nil))
        }
    }

    @Test func recordedEndpointIsExactWithoutSyntheticTruthOrHeldGeometry() async throws {
        let pose = SpatialTake.Pose(position: .zero, rotation: [0, 0, 0, 1])
        let take = try SpatialTake(source: .arkit, kind: .box, center: .zero, extent: [0.1, 0.1, 0.1],
            parameters: .defaults, frames: [
                .init(timeUs: 0, event: .pose, observation: pose, reference: nil),
                .init(timeUs: 230_001, event: .removed, observation: nil, reference: nil)
            ])
        let replay = PreparedReplay(take)
        let archive = try await FieldArchive.encode(replay)
        let copy = try await FieldArchive.encode(replay)
        #expect(copy == archive)
        try inspect(archive) { _, timeline, restored, read in
            #expect(take == restored)
            #expect(timeline.frames.map(\.timeUs) == [0, 100_000, 200_000, 230_001])
            #expect(timeline.frames.allSatisfy { $0.reference == nil })
            let last = try nodes(in: read("models/pose/0004.glb"))
            #expect(last.map(\.name) == ["Bounds"])
            let values = try read("fields/dipole/0004.bin")
            #expect(values.allSatisfy { $0 == 0 })
        }
    }

    @Test func expiredBeforeDeliveryMakesAnEmptyFiniteVolume() async throws {
        let pose = SpatialTake.Pose(position: [0.5, 0, 0], rotation: [0, 0, 0, 1])
        let take = try SpatialTake(source: .arkit, kind: .phone, center: [0, 0.1, 0], extent: [0.1, 0.1, 0.1],
            parameters: .defaults, frames: [
                .init(timeUs: 0, event: .pose, observation: pose, reference: nil, sensorTimeUs: -1_000_000),
                .init(timeUs: 500_000, event: .removed, observation: nil, reference: nil, sensorTimeUs: 500_000)
            ], timing: .provider)
        let data = try await FieldArchive.encode(PreparedReplay(take))
        try inspect(data) { manifest, timeline, _, read in
            let field = manifest.models[0].fields[0]
            #expect(simd_distance(field.box.origin + field.box.size * 0.5, pose.position + take.center) < 0.00001)
            #expect(field.box.size.min() > 0)
            #expect(timeline.frames.count == 6)
            for (i, frame) in timeline.frames.enumerated() {
                #expect(frame.state == "lost" && frame.display == nil && frame.raw == nil)
                let step = String(format: "%04d", i + 1)
                let mesh = try nodes(in: read("models/pose/\(step).glb"))
                #expect(mesh.map(\.name) == ["Bounds"])
                let brick = try read("fields/dipole/\(step).bin")
                #expect(brick.count == 32 * 32 * 32 && brick.allSatisfy { $0 == 0 })
            }
        }
    }

    @Test(arguments: [1_000_000, 1_000_001, 1_000_002])
    func closeSolverStepsKeepTheExactEndpoint(end: Int) async throws {
        let pose = SpatialTake.Pose(position: .zero, rotation: [0, 0, 0, 1])
        let take = try SpatialTake(source: .arkit, kind: .box, center: .zero, extent: [0.1, 0.1, 0.1],
            parameters: .defaults, frames: [
                .init(timeUs: 0, event: .pose, observation: pose, reference: nil),
                .init(timeUs: 999_999, event: .pose, observation: pose, reference: nil),
                .init(timeUs: end, event: .removed, observation: nil, reference: nil)
            ])
        let data = try await FieldArchive.encode(PreparedReplay(take))
        try inspect(data) { _, timeline, _, _ in
            let times = timeline.frames.map(\.timeUs)
            #expect(times.last == end)
            #expect(timeline.frames.last?.state == "lost")
            #expect(times.dropLast().last == (end == 1_000_002 ? 1_000_000 : 900_000))
            #expect(times.count == (end == 1_000_002 ? 12 : 11))
        }
    }

    @Test func fineGridPreservesSubmillimeterOffsetsAtLargeCoordinates() async throws {
        let rotation = simd_quatf(angle: .pi / 5, axis: simd_normalize([1, 2, 3]))
        let pose = SpatialTake.Pose(position: [2.5, 2.5, -2.5], rotation: rotation.vector)
        let take = try SpatialTake(source: .arkit, kind: .phone, center: [1, -1, 1],
            extent: SIMD3(repeating: 0.00011), parameters: .defaults, frames: [
                .init(timeUs: 0, event: .pose, observation: pose, reference: nil),
                .init(timeUs: 1_000, event: .removed, observation: nil, reference: nil)
            ])
        let data = try await FieldArchive.encode(PreparedReplay(take))
        try inspect(data) { manifest, timeline, _, read in
            let grid = manifest.models[0].fields[0].box
            let display = try #require(timeline.frames.first?.display)
            let q = simd_quatd(vector: SIMD4<Double>(display.rotation)).normalized
            let brick = try read("fields/dipole/0001.bin")
            var worst = 0.0
            var maskErrors = 0
            for i in brick.indices {
                let cell = SIMD3(Double(i % 32), Double(i / 32 % 32), Double(i / 1024))
                let world = SIMD3<Double>(grid.origin) + SIMD3<Double>(grid.size) * ((cell + 0.5) / 32)
                let delta = q.inverse.act(world - SIMD3<Double>(display.position)) - SIMD3<Double>(take.center)
                let p = delta / Double(take.extent.max())
                let r = simd_length(p)
                if (r < 0.1) != (brick[i] == 0) { maskErrors += 1 }
                guard r >= 0.1 else { continue }
                let exact = sqrt(1 + 3 * p.x * p.x / (r * r)) / (r * r * r)
                worst = max(worst, abs((Double(brick[i]) - 1) / 20 - min(12.7, exact)))
            }
            #expect(maskErrors == 0)
            #expect(worst < 0.0251)
        }
    }

    @Test func radialNormMatchesTheVectorAfterRotatingTheMoment() throws {
        let q = simd_quatf(angle: 1.83, axis: simd_normalize([1, -2, 0.5]))
        let direction = q.act(Dipole.axis)
        var largest: Float = 0
        for index in 0..<1000 {
            let t = Float(index)
            let n = simd_normalize(SIMD3<Float>(cos(t * 0.7), sin(t * 1.3), sin(t * 1.7)))
            let p = n * (0.11 + 0.002 * t)
            let vector = try #require(Dipole.field(at: p))
            let strength = try #require(Dipole.magnitude(at: q.act(p), along: direction))
            largest = max(largest, abs(strength / simd_length(vector) - 1))
        }
        #expect(largest < 0.000005)
        #expect(Dipole.magnitude(at: [0.099, 0, 0]) == nil)
        #expect(Dipole.magnitude(at: [0.1, 0, 0]) != nil)
        #expect(Dipole.magnitude(at: [.nan, 0, 0]) == nil)
    }

    @Test func cancellationDoesNotPublishAnArchive() async throws {
        let replay = PreparedReplay(try TrackingScenario.hiddenMotion.makeTake())
        let task = Task { try await FieldArchive.encode(replay) }
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
    }

    @Test func aCompressorLaunchErrorAndANonzeroExitBothFail() async throws {
        let missing = Process()
        missing.executableURL = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        await #expect(throws: (any Error).self) { try await FieldArchive.runCompressor(missing) }
        #expect(!missing.isRunning)

        let failed = Process()
        failed.executableURL = URL(fileURLWithPath: "/usr/bin/false")
        await #expect(throws: CocoaError.self) { try await FieldArchive.runCompressor(failed) }
        try #require(!failed.isRunning && failed.processIdentifier > 0)
        #expect(failed.terminationReason == .exit && failed.terminationStatus != 0)
    }

    @Test func cancellationBetweenPreflightAndLaunchTerminatesTheChild() async throws {
        // A bounded stand-in makes missed cancellation observable by exit reason,
        // without racing zip, polling a PID or imposing a wall-clock threshold.
        let child = Process()
        child.executableURL = URL(fileURLWithPath: "/bin/sleep")
        child.arguments = ["3"]
        let task = Task {
            try await FieldArchive.runCompressor(child) {
                withUnsafeCurrentTask { $0?.cancel() }
            }
        }
        await #expect(throws: CancellationError.self) { try await task.value }
        try #require(!child.isRunning && child.processIdentifier > 0)
        #expect(child.terminationReason == .uncaughtSignal)
        #expect(child.terminationStatus == SIGTERM)
    }
}
#endif
