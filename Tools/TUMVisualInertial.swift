import CryptoKit
import Foundation
import simd

/// Numeric TUM VI room extracts. See BoxFieldLab/Docs/FUSION_PROTOCOL.md
/// for the publication, pinned mirror revision and calibration assumptions.
struct TUMVisualInertial {
    struct Pose {
        let time: Int
        let position: SIMD3<Double>
        let rotation: simd_quatd

        func observation(_ id: UUID) -> RawTrackedObservation {
            let transform = simd_float4x4(simd_quatf(vector: SIMD4(rotation.vector)))
                .replacingTranslation(SIMD3(position))
            return .init(kind: .phone, observationID: id, timestamp: Double(time) * 1e-6,
                         rawWorldTransform: transform, rawBoundingBoxCenter: [0, 0.081, 0],
                         rawBoundingBoxExtent: [0.08, 0.162, 0.012], isCurrentlyDetected: true)
        }
    }
    let optical: [Pose]
    let gyro: [BodyRateHistory.Sample]

    private static let hashes = [
        ("6a5b3f5e526677a419d5f9d066c7f52ec1edd6efab0d69631e532bcb0b829f88",
         "959bd51462d7f3ef6b1bac712ece7e6d6ab46f73679b22d8801aa38e1ed51a36"),
        ("b56ed08007e58f39b2cf6b4338f7986841e57bf0310b5b37a67df6ad3cdcb074",
         "3d643bdb76a6cab7f9f7d948423f46f932e980b82f6479dc4a478a9bec7c5915"),
        ("638df54d69deccfdbe6e1b616976a1d73c9ebf39047f647f32f3a11d85d36293",
         "6a130c96939edb052c9f33245681dd9cdef8f9020fe028f22837f196728fd08d"),
        ("34bde98ab8ee1936a1fb1e3a97348e7d942890e9e13c8265ab064db62a96fb5b",
         "463f3cfec80af3711ffe20e44be9ecaad225991a0425b97483ee4f9b7064d21c"),
        ("97dcfb760cc1847c3d7422a11caae77c712df10402ba310eaaf2b13d24150930",
         "5fd36b1ce543b3c3e504161a4aabb199589cfb0649a3a49024eae672c3d3489a"),
        ("d8f4b6a0b8c7336233640c452f45c7adf0a2c70486848a777892b17c5b597ed9",
         "b85330670ef54bb17bb76a1885e4a64664997b7a59af56c3c2c77240e3dee34a")
    ]

    init(folder: URL, room: Int) throws {
        guard (1...6).contains(room) else { throw CocoaError(.fileReadInvalidFileName) }
        let hashes = Self.hashes[room - 1]
        func read(_ suffix: String, checksum: String, fields: Int, row: ([Double]) throws -> Void) throws {
            let file = folder.appendingPathComponent("dataset-room\(room)_512_16\(suffix).csv")
            let invalid = CocoaError(.fileReadCorruptFile, userInfo: [
                NSLocalizedDescriptionKey: "Expected the unmodified numeric extract \(file.lastPathComponent)."
            ])
            guard try file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else { throw invalid }
            let handle = try FileHandle(forReadingFrom: file)
            defer { try? handle.close() }
            guard let data = try handle.read(upToCount: 4_000_000),
                  SHA256.hash(data: data).map({ String(format: "%02x", $0) }).joined() == checksum,
                  let text = String(data: data, encoding: .utf8) else { throw invalid }
            for line in text.split(whereSeparator: \.isNewline).dropFirst() {
                let values = line.split(separator: ",", omittingEmptySubsequences: false).compactMap { Double($0) }
                guard values.count == fields, values.allSatisfy(\.isFinite) else { throw invalid }
                try row(values)
            }
        }

        var origin: (stamp: Double, position: SIMD3<Double>)?
        var poses: [Pose] = [], rates: [BodyRateHistory.Sample] = []
        try read("_gt", checksum: hashes.1, fields: 8) { v in
            let p = SIMD3(v[1], v[2], v[3])
            if origin == nil { origin = (v[0], p) }
            guard let origin else { throw CocoaError(.fileReadCorruptFile) }
            let t = Int(((v[0] - origin.stamp) * 1e6).rounded())
            // File order is x,y,z,w. These calibrated body-to-world
            // rotations already refer to the IMU, not the marker mount.
            let q = simd_quatd(ix: v[4], iy: v[5], iz: v[6], r: v[7])
            guard abs(q.length - 1) < 0.001, t > (poses.last?.time ?? -1)
            else { throw CocoaError(.fileReadCorruptFile) }
            poses.append(Pose(time: t, position: p - origin.position, rotation: q.normalized))
        }
        guard let origin, !poses.isEmpty else { throw CocoaError(.fileReadCorruptFile) }
        try read("", checksum: hashes.0, fields: 7) { v in
            let t = Int(((v[0] - origin.stamp) * 1e6).rounded())
            guard t > (rates.last?.time ?? Int.min) else { throw CocoaError(.fileReadCorruptFile) }
            rates.append(.init(time: t, radiansPerSecond: [v[1], v[2], v[3]], specificForce: [v[4], v[5], v[6]]))
        }
        guard !rates.isEmpty else { throw CocoaError(.fileReadCorruptFile) }
        optical = poses
        gyro = rates
    }

    func noisy(seed: UInt64) -> [Pose] {
        var noise = BenchmarkNoise(seed: seed)
        func draw() -> SIMD3<Double> { SIMD3(Double(noise.normal()), Double(noise.normal()), Double(noise.normal())) }
        return optical.map { pose in
            let p = pose.position + draw() * 0.002
            let turn = draw() * (Double.pi / 720)
            let a = simd_length(turn)
            let delta = a > 0 ? simd_quatd(angle: a, axis: turn / a) : simd_quatd(ix: 0, iy: 0, iz: 0, r: 1)
            return Pose(time: pose.time, position: p, rotation: (pose.rotation * delta).normalized)
        }
    }
}
