import AVFoundation
import CryptoKit
import Foundation
import VideoToolbox

/// Compare indexed inspection to uninterrupted decoding of the same source.
/// Retain only digests and times for the reference. Use the same sRGB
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
            var arguments = Array(CommandLine.arguments.dropFirst())
            let edits = arguments.first == "--apple-edits"
            let base = arguments.first == "--base"
            let timing = arguments.first == "--timing"
            if edits || base || timing { arguments.removeFirst() }
            guard arguments.count == 1, let path = arguments.first else {
                throw Failure("Pass one local spatial MOV file, optionally after --apple-edits, --timing or --base.")
            }
            let file = ScopedFile(URL(fileURLWithPath: path))
            if edits {
                // Keep this fixture-specific experiment out of general movie verification.
                let expected = "7c8763d13fad98ba3157c9ae761f265389e2d6c8960b27c356c84511fb816ecf"
                guard let bytes = try? file.snapshot(limit: 3_184_870),
                      SHA256.hash(data: bytes).map({ String(format: "%02x", $0) }).joined() == expected
                else { throw Failure("Use the original Apple MV-HEVC sample with SHA-256 " + expected + ".") }
            }
            if timing { try await compareTiming(ExternalStereoMovie.open(file, policy: .stereo)) }
            else { try await check(file, edits: edits, base: base) }
        } catch {
            FileHandle.standardError.write(Data("Stereo verification failed. \(error.localizedDescription)\n".utf8))
            exit(1)
        }
    }

    /// Two passes in opposite order, at most 240 unique positions per pass.
    /// The counterfactual lookup costs the same on both paths. Report it
    /// separately. No view layout, video playback, display or indexing here.
    @available(macOS 26, *)
    private static func compareTiming(_ movie: ExternalStereoMovie) async throws {
        let count = movie.timestamps.count
        let n = min(count, 240)
        _ = try await movie.decode(0)
        _ = try await movie.timingImage(0)
        print("pass,index,order,primary,alternate,primary_ms,alternate_ms,extra_raster_bytes,rgba_equal")
        for pass in 0..<2 {
            for step in 0..<n {
                let k = pass == 0 ? step : n - 1 - step
                let index = n == 1 ? 0 : k * (count - 1) / (n - 1)
                let other = StereoCadence.assumedIndex(at: movie.timestamps[index], count: count)
                let fullFirst = (k + pass).isMultiple(of: 2)
                var reference: SHA256.Digest?
                var rows = [String]()
                for (order, match) in [fullFirst, !fullFirst].enumerated() {
                    let start = DispatchTime.now().uptimeNanoseconds
                    let image: CGImage
                    let extra: Int
                    if match {
                        let pair = try await movie.decode(index)
                        image = pair.left
                        extra = pair.right.bytesPerRow * pair.right.height
                    } else {
                        image = try await movie.timingImage(index)
                        extra = 0
                    }
                    let primary = DispatchTime.now().uptimeNanoseconds - start
                    var alternate = 0.0
                    if let other, other != index {
                        let begin = DispatchTime.now().uptimeNanoseconds
                        _ = try await movie.timingImage(other)
                        alternate = Double(DispatchTime.now().uptimeNanoseconds - begin) / 1e6
                    }
                    let check = try digest(image)
                    if let reference, check != reference {
                        throw Failure("Left picture mismatch at index \(index).")
                    }
                    reference = check
                    let mode = match ? "matched" : "timing"
                    let row = "\(pass),\(index),\(order),\(mode),\(other.map(String.init) ?? ""),"
                    rows.append(row + String(format: "%.6f,%.6f,", Double(primary) / 1e6, alternate)
                                + "\(extra),1")
                }
                print(rows.joined(separator: "\n"))
            }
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
    private static func check(_ file: ScopedFile, edits: Bool, base: Bool) async throws {
        let movie = try await ExternalStereoMovie.open(file, policy: base ? .baseOnly : .stereo)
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

        func read(_ index: Int? = nil, from cut: ScopedFile? = nil) async throws -> [Pair] {
            let media: AVURLAsset, video: AVAssetTrack
            if let cut {
                guard let movie = cut.movieAsset, let first = try await movie.loadTracks(withMediaType: .video).first
                else { throw Failure("Missing edited video track.") }
                media = movie
                video = first
            } else {
                media = asset
                video = track
            }
            let reader = try AVAssetReader(asset: media)
            if let index {
                // Naïve one-picture requests provide the baseline. Some open
                // GOPs can return successful end-of-stream without a picture.
                let end = index + 1 < movie.timestamps.count ? movie.timestamps[index + 1] : movie.duration
                reader.timeRange = CMTimeRange(start: movie.timestamps[index], end: end)
            }
            let output = AVAssetReaderTrackOutput(track: video, outputSettings: settings)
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

        if base {
            // Compare to identified views only on stereo-capable hardware.
            let eyes = VTIsStereoMVHEVCDecodeSupported() ? try await read() : nil
            try await checkBase(movie, asset: asset, track: track, eyes: eyes)
            return
        }
        let reference = try await read()
        guard reference.map(\.pts) == movie.timestamps else { throw Failure("Presentation times disagree.") }
        if edits {
            try await checkEdits(reference, asset: asset, end: movie.duration) { try await read(from: $0) }
            return
        }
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

    /// Compare untagged reverse seeks to uninterrupted base video. Eye
    /// equality is descriptive for the selected file and decoder, never a
    /// source of eye labels for the application.
    @available(macOS 26, *)
    private static func checkBase(_ movie: ExternalStereoMovie, asset: AVURLAsset, track: AVAssetTrack,
                                  eyes: [Pair]?) async throws {
        if let eyes, eyes.map(\.pts) != movie.timestamps { throw Failure("Stereo timestamps disagree.") }
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA
        ])
        let provider = reader.outputProvider(for: output)
        try reader.start()
        defer { if reader.status == .reading { reader.cancelReading() } }
        var reference = [SHA256.Digest]()
        while let sample = try await provider.next() {
            let i = reference.count
            guard movie.timestamps.indices.contains(i), sample.presentationTimeStamp == movie.timestamps[i],
                  case let .pixelBuffer(surface) = sample.content else {
                throw Failure("Unexpected base picture or timestamp at index \(i).")
            }
            reference.append(try autoreleasepool {
                try digest(StereoMovieFrame.image(surface, width: movie.width, height: movie.height))
            })
        }
        guard reader.status == .completed, reference.count == movie.timestamps.count else {
            throw Failure("Incomplete sequential base decode.")
        }
        print("index,pts_value,pts_timescale,base_indexed,left_equal,right_equal")
        for i in reference.indices.reversed() {
            let hash = try digest(await movie.timingImage(i))
            guard hash == reference[i] else { throw Failure("Base picture \(i) differs from sequential decoding.") }
            let left = eyes.map { String($0[i].left == hash) } ?? ""
            let right = eyes.map { String($0[i].right == hash) } ?? ""
            let pts = movie.timestamps[i]
            print("\(i),\(pts.value),\(pts.timescale),equal,\(left),\(right)")
        }
    }

    /// One source, 135 overlapping edits. Compare the edited stream to
    /// actual source pixels first, then compare reverse seeks to both.
    /// A passthrough cut may omit references needed by its leading frames.
    @available(macOS 26, *)
    private static func checkEdits(_ source: [Pair], asset: AVURLAsset, end: CMTime,
                                   read: (ScopedFile) async throws -> [Pair]) async throws {
        func t(_ value: Int64) -> CMTime { CMTime(value: value, timescale: 30_000) }
        guard end == t(121_615), source.count == 122 else { throw Failure("Unexpected source timeline.") }

        // Cut on and either side of an open GOP and several frame edges.
        let leading: [Int64] = [0, 1, 1_000, 1_001, 1_002, 10_011, 22_022, 25_024, 25_025,
                                26_026, 27_027, 28_028, 29_029, 39_039, 83_083]
        var edits: [(Int64, Int64)] = leading.map { ($0, 8_870) }
        let offsets: [Int64] = [0, 1, 1_000, 999, 500, 733]
        let lengths: [Int64] = [1, 3, 317, 1_000, 1_001, 2_002, 8_044]
        for i in 0..<120 {
            let start = Int64(i) * 1_001 + offsets[i % offsets.count]
            edits.append((start, min(lengths[i % lengths.count], 121_615 - start)))
        }

        let folder = FileManager.default.temporaryDirectory
        print("start_30k,duration_30k,source_pairs,decoded_pairs,source_equal,first_pts_30k,reverse_equal,result")
        for (start, length) in edits {
            try Task.checkCancellation()
            let origin = t(start), duration = t(length)
            let url = folder.appendingPathComponent(UUID().uuidString + ".mov")
            defer { try? FileManager.default.removeItem(at: url) }
            guard let exporter = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetPassthrough)
            else { throw Failure("Cannot create a passthrough session.") }
            exporter.timeRange = CMTimeRange(start: origin, duration: duration)
            try await exporter.export(to: url, as: .mov)

            let expected = source.enumerated().compactMap { i, pair -> Pair? in
                let next = i + 1 < source.count ? source[i + 1].pts : end
                guard pair.pts < origin + duration, next > origin else { return nil }
                return Pair(pts: max(pair.pts - origin, .zero), left: pair.left, right: pair.right)
            }
            let cut = ScopedFile(url)
            let decoded = try await read(cut)
            let first = decoded.first.map { String($0.pts.convertScale(30_000, method: .default).value) } ?? ""
            var reverse = 0
            let result: String
            if decoded == expected {
                let movie = try await ExternalStereoMovie.open(cut)
                guard movie.timestamps == decoded.map(\.pts), movie.duration == duration else {
                    throw Failure("Timing mismatch in edit starting at \(start).")
                }
                for i in decoded.indices.reversed() {
                    let pair = try await movie.decode(i)
                    let actual = try Pair(pts: movie.timestamps[i], left: digest(pair.left), right: digest(pair.right))
                    guard actual == decoded[i] else {
                        throw Failure("Edited pair \(i) differs from the uncut source at edit start \(start).")
                    }
                    reverse += 1
                }
                result = "matched"
            } else {
                // A missing prefix is acceptable only if every subsequent
                // picture remains intact and the reader refuses the clip.
                guard decoded.count < expected.count, expected.suffix(decoded.count).elementsEqual(decoded) else {
                    throw Failure("Unexpected passthrough change at edit start \(start).")
                }
                do {
                    _ = try await ExternalStereoMovie.open(cut)
                    throw Failure("Accepted an undecodable first pair at edit start \(start).")
                } catch ExternalStereoMovie.Problem.lead { result = "rejected_missing_first" }
            }
            print("\(start),\(length),\(expected.count),\(decoded.count),\(decoded == expected),\(first),\(reverse),\(result)")
        }
    }
}
