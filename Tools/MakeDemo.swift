import AVFoundation
import CoreImage
import Foundation
import ImageIO
import UniformTypeIdentifiers
import VideoToolbox

/// Build presentation copies with exactly the same code used by the app.
@main
struct MakeDemo {
    struct Failure: LocalizedError {
        let reason: String
        var errorDescription: String? { reason }
    }

    static func main() async {
        do {
            guard #available(macOS 26.0, *) else {
                throw Failure(reason: "Movie export requires macOS 26 or later.")
            }
            try await build()
        } catch {
            FileHandle.standardError.write(Data("\(error.localizedDescription)\n".utf8))
            exit(1)
        }
    }

    // Exercise both format limits in one take. This is also a convenient
    // reproducible workload for Instruments, AVAssetReader and memory checks.
    static func stressTake() throws -> SpatialTake {
        let count = SpatialTake.maximumFrameCount
        let frames: [SpatialTake.Frame] = (0..<count).map { index in
            let us = Int((Double(index) * Double(SpatialTake.maximumDurationUs) / Double(count - 1)).rounded())
            let t = Float(us) / 1_000_000
            let p = SIMD3<Float>(sin(t * 2) * 0.05, cos(t * 3) * 0.012, 0.04 * sin(t))
            let q = simd_quatf(angle: 0.4 * sin(t), axis: [0, 1, 0])
            let pose = SpatialTake.Pose(position: p, rotation: q.vector)
            return .init(timeUs: us, event: .pose, observation: pose, reference: pose)
        }
        return try .init(source: .synthetic, kind: .box, center: [0, 0.06, 0],
                         extent: [0.18, 0.12, 0.18], parameters: .defaults, frames: frames)
    }

    // Several short renders can fill the encoder queue more readily than
    // one long 720p export. Verify four independent writers can drain it.
    @available(macOS 26.0, *)
    static func stressWriters(in folder: URL) async throws {
        let replay = PreparedReplay(try TrackingScenario.phoneLift.makeTake())
        let elapsed = try await ContinuousClock().measure {
            try await withThrowingTaskGroup(of: Void.self) { group in
                for _ in 0..<4 {
                    group.addTask {
                        let url = folder.appendingPathComponent(UUID().uuidString + ".mov")
                        defer { try? FileManager.default.removeItem(at: url) }
                        // write() checks the sample table and reimports the original take.
                        try await TakeMovie(replay, format: .standard, width: 320).write(to: url)
                    }
                }
                try await group.waitForAll()
            }
        }
        print("4 concurrent H.264 exports   320×180   \(elapsed)")
    }

    @available(macOS 26.0, *)
    static func build() async throws {
        var args = CommandLine.arguments
        let includeProbes = args.count > 2 && args.last == "--probes"
        if includeProbes { args.removeLast() }
        let selection = args.count == 3 ? args[2] : "hiddenStop"
        let turns = selection == "--turns"
        let adaptive = selection == "--adaptive"
        let inputs = selection == "--inputs"
        let scenario = inputs ? TrackingScenario.delayedSlide :
            (turns || adaptive ? .phoneLift : TrackingScenario(rawValue: selection))
        guard (2...3).contains(args.count), scenario != nil || selection == "--stress" else {
            throw Failure(reason: "Pass a new output folder and optionally --stress, --inputs (60 Hz reports), --turns or --adaptive (phone motion) or one of \(TrackingScenario.allCases.map(\.rawValue).joined(separator: ", ")). Append --probes for fixed grid readings.")
        }
        let folder = URL(fileURLWithPath: args[1], isDirectory: true)
        let files = FileManager.default
        guard !files.fileExists(atPath: folder.path) else { throw Failure(reason: "Choose a new folder to keep existing files intact.") }
        try files.createDirectory(at: folder, withIntermediateDirectories: false)
        if selection == "--stress" { try await stressWriters(in: folder) }
        var settings = StabilizerParameters.defaults
        if turns { settings.turnModel = .sustained }
        if adaptive { settings.turnModel = .adaptive }
        let take = try scenario?.makeTake(hz: inputs ? 60 : 30, parameters: settings) ?? stressTake()
        let replay = PreparedReplay(take)
        let name = inputs ? "delayedSlide-60Hz" :
            (adaptive ? "phoneLift-adaptive" : turns ? "phoneLift-turns" : (scenario?.rawValue ?? "stress"))
        func url(_ suffix: String) -> URL { folder.appendingPathComponent("FieldAnchor-\(name)\(suffix)") }
        try take.encode().write(to: url(".json"), options: .atomic)
        try ReplayAnalysis.csv(replay).write(to: url(".csv"), atomically: true, encoding: .utf8)
        let results = try await ValidationResult.runAll()
        try ValidationResult.csv(results).write(to: folder.appendingPathComponent("Evaluation.csv"), atomically: true, encoding: .utf8)
        let failed = results.filter { !$0.issues.isEmpty }.map(\.id)
        guard results.count == ValidationResult.pairCount, failed.isEmpty else {
            throw Failure(reason: "Evaluation incomplete or failed. See Evaluation.csv. \(failed.joined(separator: ", "))")
        }
        print("Synthetic evaluation (standard presets, standard rotation)   \(results.count)/\(ValidationResult.pairCount) passed")
        // Use the same high-contrast stereo pose as the fifth guided example.
        let instant = scenario == .phoneLift ? 2.9 : 1.6
        if SpatialPhoto.isSupported {
            let image = try await SpatialPhoto.encode(replay, at: instant)
            try image.write(to: url(".heic"), options: .atomic)
            let pair = try await StereoInspection.analyze(image)
            print("Spatial HEIC   \(instant) s   \(image.count) bytes   \(pair.matches.count) matched features")
            if let shift = pair.medianDisparity, let vertical = pair.verticalP95 {
                print("Decoded stereo   median Δx \(shift) px   P95 |Δy| \(vertical) px")
            }
        } else {
            print("HEIC encoding unavailable. Skipping the photo.")
        }
        // Use the same equal-radius pair as the studio. Only the ZIP records
        // the cells beneath those pins at the first instant.
        let probes: FieldArchive.ProbeSelection? = includeProbes ?
            .init(time: 0, a: [0.8, 0, 0], b: [0, 0.8, 0]) : nil
        let volume = try await FieldArchive.encode(replay, probes: probes)
        try volume.write(to: url(".zip"), options: .atomic)
        print("Godot volume   \(volume.count) bytes")
        let formats: [TakeMovie.Format] = VTIsStereoMVHEVCEncodeSupported() ? [.standard, .spatial] : [.standard]
        for format in formats {
            let path = url("-\(format.rawValue).mov")
            let writer = TakeMovie(replay, format: format)
            let clock = ContinuousClock()
            let duration = try await clock.measure {
                try await writer.write(to: path)
            }
            let asset = AVURLAsset(url: path)
            let tracks = try await asset.loadTracks(withMediaType: .video)
            guard let track = tracks.first, let description = try await track.load(.formatDescriptions).first,
                  Int(description.dimensions.width) == writer.width,
                  Int(description.dimensions.height) == writer.height else {
                throw MovieProblem.unsupported
            }
            let seconds = try await asset.load(.duration).seconds
            print("\(path.lastPathComponent)   \(description.dimensions.width)×\(description.dimensions.height)   \(seconds)s   export \(duration)")
            if format == .standard {
                let generator = AVAssetImageGenerator(asset: asset)
                generator.requestedTimeToleranceBefore = .zero
                generator.requestedTimeToleranceAfter = .zero
                let times = inputs ? [1.5, 2.1] : (scenario?.cues.map(\.time) ?? [0.0, 30.0, 59.95])
                let previews = times.enumerated().map { i, cue in
                    (url("-\(i+1).png"), MovieFrameTime(at: cue, duration: take.duration).pts)
                }
                for (name, time) in previews {
                    let sample = try await generator.image(at: time)
                    guard sample.actualTime == time else {
                        throw Failure(reason: "\(name.lastPathComponent) requested \(time.seconds) s, got \(sample.actualTime.seconds) s.")
                    }
                    guard let destination = CGImageDestinationCreateWithURL(name as CFURL, UTType.png.identifier as CFString, 1, nil) else {
                        throw MovieProblem.pixels
                    }
                    CGImageDestinationAddImage(destination, sample.image, nil)
                    guard CGImageDestinationFinalize(destination) else { throw MovieProblem.pixels }
                }
                try await verifyPreviews(previews, asset: asset, track: track, size: description.dimensions)
            }
        }
        if formats.count == 1 { print("Stereo encoding unavailable. Generated a standard movie only.") }
        print(folder.path)
    }

    // Read the saved PNGs back against this export. Another H.264 encode of
    // the same take can differ. Compare the visible pixels in sRGB.
    @available(macOS 26, *)
    private static func verifyPreviews(_ previews: [(URL, CMTime)], asset: AVURLAsset,
                                       track: AVAssetTrack, size: CMVideoDimensions) async throws {
        let context = CIContext(options: [.cacheIntermediates: false])
        guard let rgb = CGColorSpace(name: CGColorSpace.sRGB) else { throw MovieProblem.pixels }
        let stride = 4 * Int(size.width)
        let bounds = CGRect(x: 0, y: 0, width: Int(size.width), height: Int(size.height))
        func pixels(_ image: CIImage) throws -> Data {
            guard image.extent == bounds else { throw MovieProblem.pixels }
            var bytes = Data(count: stride * Int(size.height))
            bytes.withUnsafeMutableBytes {
                context.render(image, toBitmap: $0.baseAddress!, rowBytes: stride, bounds: bounds,
                               format: .RGBA8, colorSpace: rgb)
            }
            // Both images are opaque. Two unwritten buffers must never pass.
            guard bytes[3] == 255 else { throw MovieProblem.pixels }
            return bytes
        }
        for (url, time) in previews {
            let reader = try AVAssetReader(asset: asset)
            reader.timeRange = CMTimeRange(start: time, duration: CMTime(value: 1, timescale: MovieFrameTime.fps))
            let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA
            ])
            let provider = reader.outputProvider(for: output)
            try reader.start()
            defer { if reader.status == .reading { reader.cancelReading() } }
            guard let sample = try await provider.next(), sample.presentationTimeStamp == time,
                  case let .pixelBuffer(surface) = sample.content,
                  let png = CIImage(contentsOf: url),
                  try surface.withUnsafeBuffer({ try pixels(CIImage(cvPixelBuffer: $0)) == pixels(png) }),
                  try await provider.next() == nil, reader.status == .completed else {
                throw Failure(reason: "\(url.lastPathComponent) did not match the movie at \(time.seconds) s.")
            }
        }
        print("Verified \(previews.count) preview PNGs against their exact H.264 samples in sRGB.")
    }
}
