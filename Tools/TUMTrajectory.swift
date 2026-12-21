import CryptoKit
import Foundation
import simd

/// TUM RGB-D SLAM benchmark, Sturm et al., IROS 2012, CC BY 4.0.
/// https://cvg.cit.tum.de/data/datasets/rgbd-dataset
/// https://creativecommons.org/licenses/by/4.0/
/// Save each unmodified pose file as fr1_<name>.txt from
/// https://webshare.cvg.cit.tum.de/g/rgbd/dataset/freiburg1/rgbd_dataset_freiburg1_<name>-groundtruth.txt
/// Rebase time and pose to the first optical sample and change camera axes.
struct TUMTrajectory: Sendable {
    struct Sample: Sendable {
        let timeUs: Int
        let pose: SpatialTake.Pose
    }

    static let names = ["xyz", "rpy", "desk", "desk2", "360", "plant"]
    private static let files: [String: (bytes: Int, sha256: String)] = [
        "xyz": (201100, "aac0319a6ef4e1cdf61e779d2152b95aa7e9f7b1749d6d18717b43ddabffede2"),
        "rpy": (183674, "013296acadde7744afa2432d73d47b12e4462fc2a6f3342a5345e85a176fe989"),
        "desk": (158143, "48c4fa61f5d78310ea579f404d31d296738c4210c19c2bdac4a5cdf6bff50831"),
        "desk2": (164359, "de1c4f91685f7ce0ec5bdc644f5aec007affc4d51b3476ddc946cbf21e48b166"),
        "360": (195301, "5195714e7eb3dca88fc9223e15b5edc3ea5ecf4fd740f904071768be4a888898"),
        "plant": (281995, "db4b4bbea6e3a64fdcd2c161746cf39fce6076bc678cd379364ca361a457e6f7")
    ]

    let samples: [Sample]

    init(root: URL, name: String) throws {
        guard root.isFileURL, let file = Self.files[name] else { throw CocoaError(.fileReadInvalidFileName) }
        let url = root.appendingPathComponent("fr1_\(name).txt")
        let rows = try Self.read(url, expected: file, ties: .reject)
        guard let last = rows.last, (2...SpatialTake.maximumFrameCount).contains(rows.count),
              last.timeUs <= SpatialTake.maximumDurationUs else { throw CocoaError(.fileReadCorruptFile) }
        samples = rows
    }

    enum Ties: String { case reject, first, last }

    /// The return study streams longer recordings directly. Pose-file verification,
    /// coordinate convention and parsing are shared with the bounded replay exporter.
    static func read(_ url: URL, expected file: (bytes: Int, sha256: String), ties: Ties) throws -> [Sample] {
        let invalid = CocoaError(.fileReadCorruptFile, userInfo: [
            NSLocalizedDescriptionKey: "Expected the unmodified TUM RGB-D file \(url.lastPathComponent)."
        ])
        let info = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
        guard info.isRegularFile == true, (1...5_000_000).contains(file.bytes),
              info.fileSize == file.bytes else { throw invalid }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        guard let data = try handle.read(upToCount: file.bytes + 1), data.count == file.bytes,
              SHA256.hash(data: data).map({ String(format: "%02x", $0) }).joined() == file.sha256,
              let text = String(data: data, encoding: .utf8) else { throw invalid }

        let axes = SIMD3<Double>(1, -1, -1)
        var origin: (time: Int, position: SIMD3<Double>, inverse: simd_quatd)?
        var rows: [Sample] = []
        for line in text.split(whereSeparator: \.isNewline) where !line.hasPrefix("#") {
            let fields = line.split(whereSeparator: \.isWhitespace)
            guard fields.count == 8 else { throw invalid }
            // The pinned files use exactly four decimal places in Unix seconds.
            let stamp = fields[0].split(separator: ".")
            let v = fields.dropFirst().compactMap { Double($0) }
            guard stamp.count == 2, stamp[0].count == 10, stamp[1].count == 4,
                  let seconds = Int(stamp[0]), let fraction = Int(stamp[1]),
                  v.count == 7, v.allSatisfy(\.isFinite) else { throw invalid }
            let time = seconds * 1_000_000 + fraction * 100
            let p = SIMD3(v[0], v[1], v[2])
            let q = simd_quatd(vector: SIMD4(v[3], v[4], v[5], v[6]))
            guard abs(q.length - 1) < 0.001 else { throw invalid }
            if origin == nil { origin = (time, p, q.normalized.inverse) }
            guard let origin else { throw invalid }
            let elapsed = time - origin.time
            let position = axes * origin.inverse.act(p - origin.position)
            let relative = origin.inverse * q.normalized
            // C = diag(1, -1, -1) is a proper rotation. C R Cᵀ rotates the
            // quaternion's vector part by C and leaves the scalar unchanged.
            let rotation = SIMD4(axes * relative.imag, relative.real)
            let pose = SpatialTake.Pose(position: SIMD3(position), rotation: SIMD4(rotation))
            guard elapsed >= (rows.last?.timeUs ?? 0), pose.valid else { throw invalid }
            if rows.last?.timeUs == elapsed {
                switch ties {
                case .reject: throw invalid
                case .first: continue
                case .last: rows.removeLast()
                }
            }
            rows.append(Sample(timeUs: elapsed, pose: pose))
        }
        return rows
    }
}
