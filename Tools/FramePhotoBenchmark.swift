import AVFoundation
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Offline, in-memory round trip. Source decode, pixel scoring and metadata
/// checks are outside the encode/reopen timing. Reopening includes matching.
@main enum FramePhotoBenchmark {
    private enum Failure: String, Error {
        case source = "Expected a supported stereo movie with a complete camera description."
        case picture = "A requested source pair was unavailable."
        case camera = "The HEIC camera or stereo group differs from the movie."
        case metadata = "Unexpected source metadata in the exported photo."
        case pixels = "Could not compare complete sRGB views."
    }

    private static let columns = [
        "platform", "source", "metric", "quality", "order", "index", "count", "pts_value", "pts_timescale",
        "width", "height", "movie_baseline_um", "movie_hfov_mdeg", "movie_shift_1e4",
        "photo_baseline_um", "photo_focal_px", "photo_shift_1e4", "max_intrinsic_error_px",
        "bytes", "encode_ms", "reopen_ms", "left_mse", "right_mse", "left_bias", "right_bias",
        "left_psnr_db", "right_psnr_db", "psnr_db", "left_swapped_db", "right_swapped_db", "swap_result",
        "neighbor_index", "neighbor_psnr_db", "neighbor_result",
        "movie_attempted", "movie_matched", "movie_median_abs_dy_px",
        "photo_attempted", "photo_matched", "photo_median_abs_dy_px", "identical_matches",
        "movie_review", "photo_review", "chroma"
    ]

    static func main() async {
        let args = CommandLine.arguments
        guard args.count == 4, ["sample", "all"].contains(args[1]),
              ["0.8", "0.95", "1", "sweep"].contains(args[2]) else {
            FileHandle.standardError.write(Data("Run bash Tools/frame-photo-benchmark.sh --help\n".utf8))
            exit(64)
        }
        let qualities: [Double] = Double(args[2]).map { [$0] } ?? [0.8, 0.95, 1]
        var progress = "setup"
        do {
            let file = ScopedFile(URL(fileURLWithPath: args[3]))
            let movie = try await Movie.open(file)
            let camera = try await Camera(file)
            let n = args[1] == "all" ? movie.count : min(9, movie.count)
            guard n > 0 else { throw Failure.source }
            let indices = (0..<n).map { ($0 * (movie.count - 1) + (n - 1) / 2) / max(1, n - 1) }
            let first = try await movie.read(0)
            for quality in qualities {
                let data = try await SpatialPhoto.encode(pair: first.pair, quality: quality)
                _ = try await StereoInspection.analyze(data, allowCalibrated: true)
            }
            print(columns.joined(separator: ","))
            var previous: (index: Int, luma: Luma)?
            for (step, i) in indices.enumerated() {
                progress = "pair \(i)"
                let frame = try await movie.read(i)
                let reference = try Luma(frame.pair)
                // Compare against i-1, or i+1 at the left boundary. Never substitute a more
                // distant sampled frame. A single-picture clip has no temporal control.
                let neighbor = i > 0 ? i - 1 : 1
                if neighbor < movie.count, previous?.index != neighbor {
                    previous = (neighbor, try await Luma(movie.read(neighbor).pair))
                }
                for order in qualities.indices {
                    let quality = qualities[(order + step) % qualities.count]
                    progress = "pair \(i), quality \(quality)"
                    let row = try await measure(frame.pair, reference: reference, neighbor: previous,
                                                camera: camera, quality: quality)
                    let id = [platform, frame.pair.isExternal ? "external" : "authored", "sRGB8_Y709",
                              String(quality), String(order), String(i), String(movie.count),
                              String(frame.pts.value), String(frame.pts.timescale)]
                    precondition(id.count + row.count == columns.count)
                    print((id + row).joined(separator: ","))
                }
                previous = (i, reference)
            }
        } catch {
            // Do not echo file paths, embedded metadata or underlying framework diagnostics.
            let reason = (error as? Failure)?.rawValue ?? "Movie or spatial photo processing failed."
            FileHandle.standardError.write(Data("Frame photo QA failed at \(progress). \(reason)\n".utf8))
            exit(1)
        }
    }

    private static var platform: String {
        let v = ProcessInfo.processInfo.operatingSystemVersion
        return "macOS-\(v.majorVersion).\(v.minorVersion).\(v.patchVersion)"
    }

    private enum Movie {
        case external(ExternalStereoMovie), authored(StereoMovieFrame)

        static func open(_ file: ScopedFile) async throws -> Self {
            if try await ExternalStereoMovie.recognizes(file) {
                return .external(try await ExternalStereoMovie.open(file, policy: .stereo))
            }
            guard let asset = file.movieAsset else { throw Failure.source }
            let source = try await TakeMovie.inspect(asset: asset)
            guard source.format == .spatial else { throw Failure.source }
            return .authored(StereoMovieFrame(file: file, take: source.take, time: 0))
        }

        var count: Int {
            switch self {
            case .external(let movie): movie.timestamps.count
            case .authored(let frame): frame.timing.count
            }
        }

        func read(_ index: Int) async throws -> (pts: CMTime, pair: StereoInspection) {
            switch self {
            case .external(let movie):
                return (movie.timestamps[index], try await movie.decode(index))
            case .authored(let frame):
                guard let target = frame.selecting(index), target.timing.index == index else { throw Failure.picture }
                return (target.timing.pts, try await target.decode())
            }
        }
    }

    /// Independently compare AVFoundation's track units to Image I/O's decoded HEIF
    /// matrices. Do not use the application's photo calibration parser as the oracle.
    private struct Camera {
        let width, height, baseline, fov, shift: Int

        init(_ file: ScopedFile) async throws {
            guard let asset = file.movieAsset,
                  let track = try await asset.loadTracks(withMediaType: .video).first,
                  let format = try await track.load(.formatDescriptions).first else { throw Failure.source }
            let config = AVSpatialVideoConfiguration(formatDescription: format)
            guard let b = config.cameraSystemBaseline, let h = config.horizontalFieldOfView,
                  let d = config.disparityAdjustment else { throw Failure.source }
            (width, height) = (Int(format.dimensions.width), Int(format.dimensions.height))
            (baseline, fov, shift) = (Int(b), Int(h), Int(d))
        }

        private typealias Properties = [CFString: Any]
        private func checkMetadata(_ item: Properties) throws {
            let excluded = [kCGImagePropertyGPSDictionary, kCGImagePropertyExifDictionary, kCGImagePropertyExifAuxDictionary,
                            kCGImagePropertyIPTCDictionary, kCGImagePropertyMakerAppleDictionary]
            let tiff = item[kCGImagePropertyTIFFDictionary] as? Properties ?? [:]
            guard excluded.allSatisfy({ item[$0] == nil }),
                  tiff[kCGImagePropertyTIFFDateTime] == nil, tiff[kCGImagePropertyTIFFArtist] == nil,
                  tiff[kCGImagePropertyTIFFImageDescription] == nil, tiff[kCGImagePropertyTIFFCopyright] == nil,
                  tiff[kCGImagePropertyTIFFMake] == nil, tiff[kCGImagePropertyTIFFModel] == nil
            else { throw Failure.metadata }
        }

        func verify(_ data: Data) throws -> [String] {
            guard let source = CGImageSourceCreateWithData(data as CFData, nil),
                  CGImageSourceGetType(source) as String? == UTType.heic.identifier,
                  CGImageSourceGetCount(source) == 2, CGImageSourceGetPrimaryImageIndex(source) == 0,
                  let root = CGImageSourceCopyProperties(source, nil) as? Properties,
                  let groups = root[kCGImagePropertyGroups] as? [Properties], groups.count == 1,
                  let group = groups.first,
                  group[kCGImagePropertyGroupType] as? String == kCGImagePropertyGroupTypeStereoPair as String,
                  group[kCGImagePropertyGroupIndex] as? Int == 0,
                  group[kCGImagePropertyGroupImageIndexLeft] as? Int == 0,
                  group[kCGImagePropertyGroupImageIndexRight] as? Int == 1,
                  let bias = group[kCGImagePropertyGroupImageDisparityAdjustment] as? Int, bias == shift
            else { throw Failure.camera }
            try checkMetadata(root)
            guard data.range(of: Data("com.fieldanchor.spatial-take".utf8)) == nil else { throw Failure.metadata }

            let f = Double(width) * 0.5 / tan(Double(fov) * .pi / 360000)
            let expected = [f, 0, Double(width) / 2, 0, f, Double(height) / 2, 0, 0, 1]
            let identity: [Double] = [1, 0, 0, 0, 1, 0, 0, 0, 1]
            var positions = [Double](), focal = 0.0, maxError = 0.0
            for eye in 0...1 {
                guard let item = CGImageSourceCopyPropertiesAtIndex(source, eye, nil) as? Properties,
                      item[kCGImagePropertyPixelWidth] as? Int == width,
                      item[kCGImagePropertyPixelHeight] as? Int == height,
                      item[kCGImagePropertyDepth] as? Int == 8, item[kCGImagePropertyHasAlpha] as? Bool != true,
                      (item[kCGImagePropertyOrientation] as? Int ?? 1) == 1,
                      let heif = item[kCGImagePropertyHEIFDictionary] as? Properties,
                      let model = heif[kIIOMetadata_CameraModelKey] as? Properties,
                      model[kIIOCameraModel_ModelType] as? String == kIIOCameraModelType_SimplifiedPinhole as String,
                      let k = model[kIIOCameraModel_Intrinsics] as? [Double], k.count == 9,
                      let pose = heif[kIIOMetadata_CameraExtrinsicsKey] as? Properties,
                      (pose[kIIOCameraExtrinsics_CoordinateSystemID] as? Int ?? 0) == 0,
                      let rotation = pose[kIIOCameraExtrinsics_Rotation] as? [Double], rotation.count == 9,
                      let xyz = pose[kIIOCameraExtrinsics_Position] as? [Double], xyz.count == 3,
                      zip(rotation, identity).allSatisfy({ abs($0 - $1) < 1e-6 }),
                      abs(xyz[0] * 1e6 - Double(eye * baseline)) < 1, abs(xyz[1]) < 1e-6, abs(xyz[2]) < 1e-6,
                      zip(k, expected).allSatisfy({ abs($0 - $1) < 0.001 }) else { throw Failure.camera }
                try checkMetadata(item)
                for (x, y) in zip(k, expected) { maxError = max(maxError, abs(x - y)) }
                positions.append(xyz[0])
                focal = k[0]
            }
            // Optional diagnostics only. These file-content hints are not
            // available on every system and must never gate the import.
            let info = root[kCGImagePropertyFileContentsDictionary] as? [String: Any]
            let images = info?[kCGImagePropertyImages as String] as? [[String: Any]]
            let modes = images?.compactMap { $0["ChromaSubsampling"] as? String } ?? []
            let chroma = modes.count == 2 && modes[0] == modes[1]
                && ["4:2:0", "4:2:2", "4:4:4"].contains(modes[0]) ? modes[0] : "unknown"
            return [String(width), String(height), String(baseline), String(fov), String(shift),
                    String(1e6 * (positions[1] - positions[0])), String(focal), String(bias), String(maxError), chroma]
        }
    }

    /// BT.709-weighted luma of nonlinear, color-managed 8-bit sRGB codes.
    /// Full frame, no range expansion, geometric alignment or crop after drawing.
    private struct Luma {
        let left, right: [Float]
        init(_ pair: StereoInspection) throws {
            left = try Self.samples(pair.left)
            right = try Self.samples(pair.right)
        }

        private static func samples(_ image: CGImage) throws -> [Float] {
            let w = image.width, h = image.height
            let info = CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.noneSkipLast.rawValue
            guard let space = CGColorSpace(name: CGColorSpace.sRGB),
                  let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                      space: space, bitmapInfo: info) else { throw Failure.pixels }
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
            return try withExtendedLifetime(ctx) {
                guard let p = ctx.data?.assumingMemoryBound(to: UInt8.self) else { throw Failure.pixels }
                return stride(from: 0, to: w * h * 4, by: 4).map { i in
                    0.2126 * Float(p[i]) + 0.7152 * Float(p[i+1]) + 0.0722 * Float(p[i+2])
                }
            }
        }

        func score(reference: Self, neighbor: (index: Int, luma: Self)?) throws -> [String] {
            func compare(_ x: [Float], _ y: [Float]) throws -> (mse: Double, bias: Double) {
                guard x.count == y.count, !x.isEmpty else { throw Failure.pixels }
                var sse = 0.0, sum = 0.0
                for i in x.indices {
                    let d = Double(x[i]) - Double(y[i])
                    sse += d * d
                    sum += d
                }
                return (sse / Double(x.count), sum / Double(x.count))
            }
            // A zero MSE has infinite PSNR. Keep the MSE and comparison, leave dB blank.
            func db(_ mse: Double) -> String { mse == 0 ? "" : String(10 * log10(255 * 255 / mse)) }
            let a = try compare(left, reference.left), b = try compare(right, reference.right)
            let mse = (a.mse + b.mse) / 2
            func result(_ control: Double) -> String {
                mse == control ? "tie" : (mse < control ? "selected" : "control")
            }
            let x = try compare(left, reference.right).mse, y = try compare(right, reference.left).mse
            var values = [String(a.mse), String(b.mse), String(a.bias), String(b.bias),
                          db(a.mse), db(b.mse), db(mse), db(x), db(y), result((x + y) / 2)]
            if let neighbor {
                let m = try compare(left, neighbor.luma.left).mse
                let n = try compare(right, neighbor.luma.right).mse
                values += [String(neighbor.index), db((m + n) / 2), result((m + n) / 2)]
            } else { values += ["", "", ""] }
            return values
        }
    }

    private static func measure(_ pair: StereoInspection, reference: Luma, neighbor: (index: Int, luma: Luma)?,
                                camera: Camera, quality: Double) async throws -> [String] {
        let start = DispatchTime.now().uptimeNanoseconds
        let data = try await SpatialPhoto.encode(pair: pair, quality: quality)
        let saved = DispatchTime.now().uptimeNanoseconds
        let photo = try await StereoInspection.analyze(data, allowCalibrated: true)
        let opened = DispatchTime.now().uptimeNanoseconds
        guard pair.isExternal == photo.isExternal,
              !photo.isExternal || photo.matches.allSatisfy({ photo.estimatedDepth(for: $0) == nil })
        else { throw Failure.camera }

        func summary(_ p: StereoInspection) -> [String] {
            let dy = p.matches.map { abs($0.verticalOffset) }.sorted()
            let median = dy.isEmpty ? "" : String((dy[(dy.count - 1) / 2] + dy[dy.count / 2]) / 2)
            return [String(p.attemptedCount), String(dy.count), median]
        }
        func points(_ p: StereoInspection) -> Set<[CGFloat]> {
            Set(p.matches.map { [$0.leftPoint.x, $0.leftPoint.y, $0.rightPoint.x, $0.rightPoint.y] })
        }
        var row = try camera.verify(data)
        let chroma = row.removeLast()
        row += [String(data.count), String(Double(saved - start) / 1e6), String(Double(opened - saved) / 1e6)]
        row += try Luma(photo).score(reference: reference, neighbor: neighbor)
        row += summary(pair) + summary(photo) + [String(points(pair).intersection(points(photo)).count)]
        row += [String(StereoStill.needsReview(pair)), String(StereoStill.needsReview(photo)), chroma]
        return row
    }
}
