import AVFoundation
import CryptoKit
import Foundation
import VideoToolbox

/// Compare indexed inspection to uninterrupted decoding of the same source.
/// Store only digests, never images or source metadata. Use the same sRGB
/// conversion on both paths so the experiment isolates seeking and eye order.
@main struct CheckExternalMovie {
    struct Failure: LocalizedError {
        let errorDescription: String?
        init(_ message: String) { errorDescription = message }
    }

    private struct Pair: Equatable {
        let pts: CMTime
        let left: SHA256.Digest
        let right: SHA256.Digest
    }

    static func main() async {
        do {
            guard #available(macOS 26, *) else { throw Failure("Requires macOS 26 or later.") }
            guard CommandLine.arguments.count == 2 else { throw Failure("Pass one local spatial MOV file.") }
            try await check(ScopedFile(URL(fileURLWithPath: CommandLine.arguments[1])))
        } catch {
            FileHandle.standardError.write(Data("Stereo verification failed. \(error.localizedDescription)\n".utf8))
            exit(1)
        }
    }

    /// Ignore any padding outside the encoded width.
    private static func digest(_ image: CGImage) throws -> SHA256.Digest {
        let rowSize = image.width * 4
        guard image.bitsPerPixel == 32, image.bytesPerRow >= rowSize,
              let data = image.dataProvider?.data as Data?, data.count >= image.height * image.bytesPerRow
        else { throw Failure("Could not read complete RGBA rows.") }
        var hash = SHA256()
        data.withUnsafeBytes { bytes in
            for y in 0..<image.height {
                let start = y * image.bytesPerRow
                hash.update(bufferPointer: UnsafeRawBufferPointer(rebasing: bytes[start..<(start + rowSize)]))
            }
        }
        return hash.finalize()
    }

    @available(macOS 26, *)
    private static func check(_ file: ScopedFile) async throws {
        let movie = try await ExternalStereoMovie.open(file)
        guard let asset = file.movieAsset, let track = try await asset.loadTracks(withMediaType: .video).first,
              let tags = try await track.load(.formatDescriptions).first?.tagCollections
        else { throw Failure("Missing stereo track.") }
        let ids = tags.flatMap { $0 }.compactMap { $0.value(onlyIfMatching: .videoLayerID) }
        let settings: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            AVVideoDecompressionPropertiesKey: [
                kVTDecompressionPropertyKey_RequestedMVHEVCVideoLayerIDs as String: ids
            ]
        ]

        func read(_ index: Int? = nil) async throws -> [Pair] {
            let reader = try AVAssetReader(asset: asset)
            if let index {
                // Naïve one-picture requests provide the baseline. Some open
                // GOPs can return successful end-of-stream without a picture.
                let end = index + 1 < movie.timestamps.count ? movie.timestamps[index + 1] : movie.duration
                reader.timeRange = CMTimeRange(start: movie.timestamps[index], end: end)
            }
            let output = AVAssetReaderTrackOutput(track: track, outputSettings: settings)
            let provider = reader.outputProvider(for: output)
            try reader.start()
            defer { if reader.status == .reading { reader.cancelReading() } }
            var pairs: [Pair] = []
            while let sample = try await provider.next() {
                guard pairs.count < (index == nil ? movie.timestamps.count : 1),
                      case let .taggedBuffers(buffers) = sample.content, buffers.count == 2,
                      let left = buffers.first(where: { $0.tags.contains(.stereoView(.leftEye)) }),
                      let right = buffers.first(where: { $0.tags.contains(.stereoView(.rightEye)) })
                else { throw Failure("Unexpected number of samples or eyes.") }
                let pair = try autoreleasepool {
                    try Pair(pts: sample.presentationTimeStamp,
                        left: digest(StereoMovieFrame.image(left, width: movie.width, height: movie.height)),
                        right: digest(StereoMovieFrame.image(right, width: movie.width, height: movie.height)))
                }
                pairs.append(pair)
            }
            guard reader.status == .completed else { throw Failure("Incomplete sequential decode.") }
            return pairs
        }

        let reference = try await read()
        guard reference.map(\.pts) == movie.timestamps else { throw Failure("Presentation times disagree.") }
        print("index,pts_value,pts_timescale,direct,indexed,attempted,matched")
        for i in reference.indices.reversed() {
            let direct = try await read(i).first
            let status = direct == nil ? "empty" : direct == reference[i] ? "equal" : "different"
            let pair: StereoInspection
            do { pair = try await movie.decode(i) }
            catch { throw Failure("Indexed frame \(i) could not be inspected. \(error.localizedDescription)") }
            let pts = movie.timestamps[i]
            let actual = try Pair(pts: pts, left: digest(pair.left), right: digest(pair.right))
            guard actual == reference[i] else { throw Failure("Indexed frame \(i) differs from the sequential decode.") }
            print("\(i),\(pts.value),\(pts.timescale),\(status),equal,\(pair.attemptedCount),\(pair.matches.count)")
        }
    }
}
