// Local FieldAnchor writer fixtures only. The two readers join on presentation
// time, since compressed H.264 can arrive in decode order.
import AVFoundation
import CryptoKit
import Darwin
import Foundation

@main enum EncodedSamples {
    private struct Failure: LocalizedError {
        let errorDescription: String?
        init(_ text: String) { errorDescription = text }
    }

    private static func hex(_ digest: SHA256.Digest) -> String {
        digest.map { String(format: "%02x", $0) }.joined()
    }

    private static func pixels(_ surface: CVReadOnlyPixelBuffer) throws -> String {
        try surface.accessUnsafeRawPlaneBytes { planes in
            let width = 1280 * 4, height = 720
            guard surface.pixelFormatType.rawValue == kCVPixelFormatType_32BGRA,
                  planes.count == 1, let (layout, bytes) = planes.first,
                  layout.size.width == 1280, layout.size.height == height,
                  layout.bytesPerRow >= width, layout.bytesPerRow <= bytes.count / height
            else { throw Failure("Unexpected BGRA layout.") }
            var hash = SHA256()
            for row in 0..<height {
                let offset = row * layout.bytesPerRow
                hash.update(bufferPointer: UnsafeRawBufferPointer(rebasing: bytes[offset..<(offset + width)]))
            }
            return hex(hash.finalize())
        }
    }

    private static func read(_ asset: AVURLAsset, track: AVAssetTrack, count: Int,
                             compressed: Bool) async throws -> [String] {
        let reader = try AVAssetReader(asset: asset)
        let settings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: compressed ? nil : settings)
        let provider = reader.outputProvider(for: output)
        var rows = [String](repeating: "", count: count)
        var seen = 0
        try reader.start()
        defer { if reader.status == .reading { reader.cancelReading() } }
        while let sample = try await provider.next() {
            // Passthrough can include control markers before and after the
            // pictures. They carry no samples and may have an invalid PTS.
            if compressed, sample.sampleCount == 0, sample.totalSampleSize == 0,
               case .markerOnly = sample.content { continue }
            let pts = sample.presentationTimeStamp
            let slot = pts.convertScale(30, method: .roundTowardZero)
            guard sample.sampleCount == 1, pts.isNumeric, pts.epoch == 0, pts == slot,
                  slot.value >= 0, slot.value < Int64(count)
            else { throw Failure("Expected one on-grid picture at sample \(seen).") }
            let i = Int(slot.value)
            guard rows[i].isEmpty else { throw Failure("Duplicate PTS at index \(i).") }
            if compressed {
                guard case let .dataBuffer(data) = sample.content, !data.isEmpty,
                      data.count == sample.totalSampleSize, let properties = sample.sampleProperties.first
                else { throw Failure("Missing or inconsistent compressed sample \(i).") }
                let flags = properties.attachments
                let sync = !flags.isNotSync && !flags.isPartialSync
                // The DataProtocol regions of a slice can extend beyond
                // this sample. Copy exactly its bytes, even across blocks.
                var payload = Data(count: data.count)
                try data.withUnsafeBlockBuffer { block in
                    try payload.withUnsafeMutableBytes { try block.copyDataBytes(to: $0) }
                }
                rows[i] = "\(sync ? 1 : 0),\(data.count),\(hex(SHA256.hash(data: payload)))"
            } else {
                guard i == seen, case let .pixelBuffer(surface) = sample.content else {
                    throw Failure("Expected decoded picture \(seen) in presentation order.")
                }
                rows[i] = try pixels(surface)
            }
            seen += 1
        }
        guard reader.status == .completed, seen == count else {
            throw Failure("Expected \(count) pictures, received \(seen).")
        }
        return rows
    }

    private static func inspect(_ file: URL, count: Int) async throws {
        let info = try file.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
        guard info.isRegularFile == true, let bytes = info.fileSize, (1...180 * 1024 * 1024).contains(bytes)
        else { throw Failure("Expected a local file of at most 180 MiB.") }
        // The experiment driver checks file digests around each invocation.
        let asset = AVURLAsset(url: file, options: [
            AVURLAssetPreferPreciseDurationAndTimingKey: true,
            AVURLAssetReferenceRestrictionsKey: NSNumber(value: AVAssetReferenceRestrictions.forbidAll.rawValue)
        ])
        let tracks = try await asset.load(.tracks)
        let end = CMTime(value: Int64(count), timescale: 30)
        let items = try await asset.loadMetadata(for: .quickTimeMetadata).filter {
            ($0.key as? String)?.hasPrefix("com.fieldanchor.spatial-take.v") == true
        }
        guard items.count == 1, tracks.count == 1, let track = tracks.first, track.mediaType == .video,
              try await track.load(.naturalTimeScale) == 60_000, try await asset.load(.duration) == end,
              try await track.load(.timeRange) == CMTimeRange(start: .zero, duration: end)
        else { throw Failure("Expected one FieldAnchor video track of \(count) pictures at 30 Hz.") }
        let formats = try await track.load(.formatDescriptions)
        guard formats.count == 1, let format = formats.first, format.mediaSubType == .h264,
              format.dimensions.width == 1280, format.dimensions.height == 720
        else { throw Failure("Expected 1280 × 720 H.264.") }
        let samples = try await read(asset, track: track, count: count, compressed: true)
        let decoded = try await read(asset, track: track, count: count, compressed: false)
        print("index,ptsValue,ptsScale,sync,bytes,sampleSHA256,pixelSHA256")
        for i in 0..<count { print("\(i),\(i * 2_000),60000,\(samples[i]),\(decoded[i])") }
    }

    static func main() async {
        do {
            let args = CommandLine.arguments
            guard args.count == 3, let count = Int(args[2]), [180, 225, 240].contains(count) else {
                throw Failure("Usage: encoded-samples FILE.mov COUNT (180, 225 or 240)")
            }
            try await inspect(URL(fileURLWithPath: args[1]), count: count)
        } catch {
            FileHandle.standardError.write(Data("encoded-samples: \(error.localizedDescription)\n".utf8))
            exit(1)
        }
    }
}
