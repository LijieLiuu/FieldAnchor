import AVFoundation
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

    @available(macOS 26.0, *)
    static func build() async throws {
        let args = CommandLine.arguments
        guard (2...3).contains(args.count),
              let scenario = TrackingScenario(rawValue: args.count == 3 ? args[2] : "hiddenStop") else {
            throw Failure(reason: "Pass a new output folder and optionally one of \(TrackingScenario.allCases.map(\.rawValue).joined(separator: ", ")).")
        }
        let folder = URL(fileURLWithPath: args[1], isDirectory: true)
        let files = FileManager.default
        guard !files.fileExists(atPath: folder.path) else { throw Failure(reason: "Choose a new folder to keep existing files intact.") }
        try files.createDirectory(at: folder, withIntermediateDirectories: false)
        let take = try scenario.makeTake()
        let replay = PreparedReplay(take)
        func url(_ suffix: String) -> URL { folder.appendingPathComponent("FieldAnchor-\(scenario.rawValue)\(suffix)") }
        try take.encode().write(to: url(".json"), options: .atomic)
        try ReplayAnalysis.csv(replay).write(to: url(".csv"), atomically: true, encoding: .utf8)
        let results = try await ValidationResult.runAll()
        try ValidationResult.csv(results).write(to: folder.appendingPathComponent("Evaluation.csv"), atomically: true, encoding: .utf8)
        let formats: [TakeMovie.Format] = VTIsStereoMVHEVCEncodeSupported() ? [.standard, .spatial] : [.standard]
        for format in formats {
            let path = url("-\(format.rawValue).mov")
            let clock = ContinuousClock()
            let duration = try await clock.measure {
                try await TakeMovie(replay, format: format).write(to: path)
            }
            let asset = AVURLAsset(url: path)
            let tracks = try await asset.loadTracks(withMediaType: .video)
            guard let track = tracks.first, let description = try await track.load(.formatDescriptions).first else {
                throw MovieProblem.unsupported
            }
            let seconds = try await asset.load(.duration).seconds
            print("\(path.lastPathComponent)   \(description.dimensions.width)×\(description.dimensions.height)   \(seconds)s   export \(duration)")
            if format == .standard {
                let generator = AVAssetImageGenerator(asset: asset)
                generator.requestedTimeToleranceBefore = .zero
                generator.requestedTimeToleranceAfter = .zero
                for (i, cue) in scenario.cues.enumerated() {
                    let time = CMTime(seconds: cue.time, preferredTimescale: TakeMovie.fps)
                    let sample = try await generator.image(at: time)
                    let name = url("-\(i+1).png")
                    guard let destination = CGImageDestinationCreateWithURL(name as CFURL, UTType.png.identifier as CFString, 1, nil) else {
                        throw MovieProblem.pixels
                    }
                    CGImageDestinationAddImage(destination, sample.image, nil)
                    guard CGImageDestinationFinalize(destination) else { throw MovieProblem.pixels }
                }
            }
        }
        if formats.count == 1 { print("Stereo encoding unavailable. Generated a standard movie only.") }
        print(folder.path)
    }
}
