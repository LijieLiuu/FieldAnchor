// xcrun swiftc -swift-version 6 -O -parse-as-library Tools/InspectMovie.swift -o /tmp/fieldanchor-inspect
// /tmp/fieldanchor-inspect movie.mov [expected-take.json]
//
// Independent verifier for FieldAnchor's generated movies. No app/renderer code
// is linked. Every frame is decoded. Disparity is only a sampled diagnostic.
import AVFoundation
import Foundation
import VideoToolbox

private struct Failure: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

private struct Timeline: Decodable {
    struct Parameters: Decodable {
        enum TurnModel: String, Decodable { case sustained, adaptive }
        let turnModel: TurnModel?
    }
    struct Event: Decodable {
        let timeUs: Int
        let sensorTimeUs: Int?
        let event: String
    }
    let timing: String?
    let parameters: Parameters
    let source: String
    let version: Int
    let frames: [Event]
    var endUs: Int { frames.last?.timeUs ?? 0 }
}

@main
struct InspectMovie {
    static func main() async {
        do {
            guard #available(macOS 26, *) else { throw Failure("Requires macOS 26 or later.") }
            let paths = CommandLine.arguments.dropFirst().map { URL(fileURLWithPath: $0) }
            guard (1...2).contains(paths.count) else {
                throw Failure("Usage: fieldanchor-inspect movie.mov [expected-take.json]")
            }
            try await inspect(paths[0], expected: paths.count == 2 ? paths[1] : nil)
        } catch {
            FileHandle.standardError.write(Data("Inspection failed. \(error.localizedDescription)\n".utf8))
            exit(1)
        }
    }

    private static func timeline(_ asset: AVAsset, expected: URL?) async throws -> Timeline {
        let items = try await asset.loadMetadata(for: .quickTimeMetadata).filter {
            ($0.key as? String)?.hasPrefix("com.fieldanchor.spatial-take.v") == true
        }
        guard items.count == 1, let value = try await items[0].load(.stringValue),
              value.utf8.count <= 4 * 1024 * 1024 else { throw Failure("Missing or ambiguous take metadata.") }
        let data = Data(value.utf8)
        if let expected {
            let info = try expected.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
            guard info.isRegularFile == true, info.fileSize == data.count, try Data(contentsOf: expected) == data else {
                throw Failure("Embedded take differs from the supplied JSON.")
            }
        }
        let take = try JSONDecoder().decode(Timeline.self, from: data)
        let version = switch take.parameters.turnModel {
        case .none: take.timing == nil ? 1 : 2
        case .sustained: 3
        case .adaptive: 4
        }
        guard take.version == version,
              items[0].key as? String == "com.fieldanchor.spatial-take.v\(take.version)",
              ["synthetic", "arkit"].contains(take.source), (2...8192).contains(take.frames.count),
              take.frames[0].timeUs == 0, take.frames[0].event == "pose", (100_000...60_000_000).contains(take.endUs),
              zip(take.frames, take.frames.dropFirst()).allSatisfy({ $0.timeUs < $1.timeUs })
        else { throw Failure("Invalid pose timeline.") }
        if let timing = take.timing {
            let supported = take.source == "synthetic" ? timing == "simulated" :
                take.source == "arkit" && ["provider", "aligned"].contains(timing)
            guard supported else { throw Failure("Unknown take clock.") }
        }
        var prior: Timeline.Event?
        for frame in take.frames {
            guard ["pose", "removed", "unavailable", "end"].contains(frame.event),
                  frame.event != "end" || frame.timeUs == take.endUs else { throw Failure("Invalid pose event.") }
            if take.timing != nil && frame.event != "end" {
                guard let source = frame.sensorTimeUs,
                      (frame.timeUs - 2_000_000...frame.timeUs + 150_000).contains(source)
                else { throw Failure("Invalid update clock.") }
                if let prior, let previous = prior.sensorTimeUs {
                    let loss = frame.event == "removed" || (frame.event == "unavailable" && prior.event == "pose")
                    guard prior.event != "removed", source > previous || (source == previous && loss)
                    else { throw Failure("Out-of-order update.") }
                }
                prior = frame
            } else if frame.sensorTimeUs != nil { throw Failure("Unexpected update timestamp.") }
        }
        return take
    }

    @available(macOS 26, *)
    private static func inspect(_ url: URL, expected: URL?) async throws {
        let file = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
        guard file.isRegularFile == true, let size = file.fileSize, size <= 180 * 1024 * 1024 else {
            throw Failure("Choose a local movie no larger than 180 MiB.")
        }
        let asset = AVURLAsset(url: url, options: [
            AVURLAssetPreferPreciseDurationAndTimingKey: true,
            AVURLAssetReferenceRestrictionsKey: NSNumber(value: AVAssetReferenceRestrictions.forbidAll.rawValue)
        ])
        let take = try await timeline(asset, expected: expected)
        let tracks = try await asset.loadTracks(withMediaType: .video)
        guard tracks.count == 1, let track = tracks.first else { throw Failure("Expected one video track.") }
        let duration = try await asset.load(.duration)
        let range = try await track.load(.timeRange)
        let end = CMTime(value: Int64(take.endUs), timescale: 1_000_000)
            .convertScale(60_000, method: .roundHalfAwayFromZero)
        guard range.start == .zero, range.duration == end, duration == end else {
            throw Failure("Track duration \(range.duration.seconds) or movie duration \(duration.seconds) disagrees with \(end.seconds).")
        }
        // A swap or repeat can keep all 30 Hz output times and the same
        // duration. Each edit must map the endpoints back to those same
        // media instants with no intervening gap.
        let edits = try await track.load(.segments)
        var cursor = CMTime.zero
        for edit in edits {
            let from = edit.timeMapping.source, to = edit.timeMapping.target
            guard !edit.isEmpty, from.start == cursor, to.start == cursor,
                  from.end == to.end, to.end.isNumeric, to.end > cursor, to.end <= end
            else { throw Failure("Video edit changes the relationship between pictures and poses.") }
            cursor = to.end
        }
        guard cursor == end else { throw Failure("Incomplete video edits.") }
        let formats = try await track.load(.formatDescriptions)
        guard formats.count == 1, let format = formats.first else { throw Failure("Ambiguous stream format.") }
        // Check the output declaration independently of the decoded pixels.
        // A correct declaration alone cannot establish source color fidelity.
        guard let info = CMFormatDescriptionGetExtensions(format) as? [String: Any],
              info[kCMFormatDescriptionExtension_ColorPrimaries as String] as? String == AVVideoColorPrimaries_ITU_R_709_2,
              info[kCMFormatDescriptionExtension_TransferFunction as String] as? String == AVVideoTransferFunction_ITU_R_709_2,
              info[kCMFormatDescriptionExtension_YCbCrMatrix as String] as? String == AVVideoYCbCrMatrix_ITU_R_709_2
        else { throw Failure("Expected BT.709 primaries, transfer function and YCbCr matrix.") }
        guard try await track.load(.preferredTransform).isIdentity else { throw Failure("Unexpected track transform.") }
        let options = await AVAssetPlaybackAssistant(asset: asset).playbackConfigurationOptions
        let stereo = format.mediaSubType == .hevc
        guard stereo || format.mediaSubType == .h264,
              options.contains(.stereoMultiviewVideo) == stereo, options.contains(.spatialVideo) == stereo,
              stereo || !options.contains(.stereoVideo),
              !options.contains(.nonRectilinearProjection) else {
            throw Failure("Expected spatial MV-HEVC or standard H.264.")
        }
        let width = Int(format.dimensions.width), height = Int(format.dimensions.height)
        guard (320...1920).contains(width), height * 16 == width * 9 else { throw Failure("Unexpected dimensions.") }
        let raster = CGSize(width: width, height: height)
        guard format.cleanAperture(originIsAtTopLeft: true) == CGRect(origin: .zero, size: raster),
              format.presentationDimensions(usePixelAspectRatio: true, useCleanAperture: false) == raster,
              try await track.load(.naturalSize) == raster else {
            throw Failure("Expected an uncropped frame, square pixels and an unscaled video track.")
        }
        print("\(url.lastPathComponent)   \(width)×\(height)   \(duration.seconds) s   \(take.frames.count) pose events")
        print(expected == nil ? "Embedded timeline checked" : "Embedded JSON matches sidecar byte for byte")
        print("Color tags   BT.709 primaries, transfer function and YCbCr matrix")
        var settings: [String: Any] = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
        if stereo {
            let config = AVSpatialVideoConfiguration(formatDescription: format)
            // FieldAnchor v1 uses a fixed 12 mm, 54° rig. At its closest
            // working distance (0.86 m), the adjustment rounds up to 2.29%.
            guard let baseline = config.cameraSystemBaseline, baseline == 12_000,
                  let fov = config.horizontalFieldOfView, fov == 54_000,
                  let shift = config.disparityAdjustment, (1...229).contains(shift) else {
                throw Failure("Expected the FieldAnchor v1 stereo rig and an adjustment from 0.01% through 2.29%.")
            }
            print("Spatial MV-HEVC   \(Double(baseline) / 1000) mm baseline   \(Double(fov) / 1000)° HFOV   \(Double(shift) / 100)% adjustment")
            guard VTIsStereoMVHEVCDecodeSupported() else { throw Failure("No stereo decoder available.") }
            settings[AVVideoDecompressionPropertiesKey] = [
                kVTDecompressionPropertyKey_RequestedMVHEVCVideoLayerIDs as String: [0, 1]
            ]
        } else { print("Standard H.264") }

        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: settings)
        let provider = reader.outputProvider(for: output)
        try reader.start()
        var count = 0
        let expectedCount = Int(end.convertScale(30, method: .roundTowardPositiveInfinity).value)
        var offsets = [SIMD2<Int>]()
        while let sample = try await provider.next() {
            guard count < expectedCount, sample.presentationTimeStamp == CMTime(value: Int64(count), timescale: 30) else {
                throw Failure("Discontinuous presentation time at frame \(count).")
            }
            switch sample.content {
            case .pixelBuffer where !stereo: break
            case let .taggedBuffers(buffers) where stereo:
                guard buffers.count == 2,
                      let l = buffers.first(where: { $0.tags.contains(.stereoView(.leftEye)) && $0.tags.contains(.videoLayerID(0)) }),
                      let r = buffers.first(where: { $0.tags.contains(.stereoView(.rightEye)) && $0.tags.contains(.videoLayerID(1)) }),
                      !l.tags.contains(.stereoView(.rightEye)), !r.tags.contains(.stereoView(.leftEye)),
                      !l.tags.contains(.videoLayerID(1)), !r.tags.contains(.videoLayerID(0)),
                      case let .pixelBuffer(left) = l.content, case let .pixelBuffer(right) = r.content
                else { throw Failure("Incorrect eye or layer tags at frame \(count).") }
                if count.isMultiple(of: 15) {
                    offsets += try disparity(left: left, right: right, width: width, height: height)
                }
            default: throw Failure("Unexpected decoded content at frame \(count).")
            }
            count += 1
        }
        guard reader.status == .completed, count == expectedCount else {
            throw Failure("Expected \(expectedCount) frames, decoded \(count).")
        }
        print("Decoded \(count) \(stereo ? "tagged eye pairs" : "frames") at exactly 30 Hz")
        if stereo {
            guard !offsets.isEmpty else { throw Failure("No matching stereo features. Inspect the views manually.") }
            let x = offsets.map(\.x).sorted()
            let y = offsets.map(\.y).sorted()
            let p = [5, 50, 95].map { x[($0 * (x.count - 1)) / 100] }
            let q = [5, 50, 95].map { y[($0 * (y.count - 1)) / 100] }
            print("Sampled xL − xR before display adjustment   p05 / p50 / p95 \(p) px   \(offsets.count) matches")
            print("Sampled yL − yR   p05 / p50 / p95 \(q) px")
            if q[1] != 0 { throw Failure("Vertical bias detected. Check stereo rectification.") }
            if p[1] <= 0 { throw Failure("Nonpositive median disparity. Check optical axes and eye order.") }
            if p[0] < -1 { print("Negative offsets detected. Check for baked-in horizontal shifts.") }
        }
    }

    // Compare central 9×9 green-channel patches using summed absolute error.
    // Search horizontally in both directions and vertically within ±2 pixels.
    // Skip flat or ambiguous matches. This cannot establish viewing comfort.
    @available(macOS 26, *)
    private static func disparity(left: CVReadOnlyPixelBuffer, right: CVReadOnlyPixelBuffer,
                                  width: Int, height: Int) throws -> [SIMD2<Int>] {
        func green(_ buffer: CVReadOnlyPixelBuffer) throws -> [UInt8] {
            try buffer.accessUnsafeRawPlaneBytes { planes in
                guard let plane = planes.first, plane.properties.size.width == width,
                      plane.properties.size.height == height, plane.properties.bytesPerRow >= width * 4,
                      plane.bytes.count >= plane.properties.bytesPerRow * height else {
                    throw Failure("Unexpected decoded image layout.")
                }
                var data = [UInt8](repeating: 0, count: width * height)
                for y in 0..<height {
                    let base = y * plane.properties.bytesPerRow + 1
                    for x in 0..<width { data[y * width + x] = plane.bytes[base + 4 * x] }
                }
                return data
            }
        }
        let l = try green(left), r = try green(right)
        var values: [SIMD2<Int>] = []
        let radius = width / 14
        let strideSize = max(4, width / 150)
        for y in stride(from: height / 5, to: 4 * height / 5, by: strideSize) {
            for x in stride(from: width / 6, to: 5 * width / 6, by: strideSize) {
                let center = y * width + x
                guard abs(Int(l[center + 2]) - Int(l[center - 2])) > 32,
                      abs(Int(l[center + 2 * width]) - Int(l[center - 2 * width])) > 24 else { continue }
                var best = Int.max, second = Int.max, offset = SIMD2<Int>.zero
                for dy in -2...2 {
                    for dx in -radius...radius {
                        let delta = dy * width + dx
                        var cost = 0
                        for row in -4...4 {
                            for col in -4...4 {
                                let i = center + row * width + col
                                cost += abs(Int(l[i]) - Int(r[i - delta]))
                            }
                        }
                        if cost < best {
                            second = best
                            best = cost
                            offset = [dx, dy]
                        } else if cost < second { second = cost }
                    }
                }
                // Mean error under 12 levels, with a 3-level uniqueness margin.
                if best < 81 * 12, second - best > 81 * 3 { values.append(offset) }
            }
        }
        return values
    }
}
