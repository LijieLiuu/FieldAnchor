import CryptoKit
import Foundation
import VideoToolbox

/// The study driver substitutes this value for the single maximum interval
/// in a temporary copy of TakeMovie.swift. The app never reads these arguments.
@main enum SyncFixture {
    static let interval = CommandLine.arguments.last.flatMap(Int32.init)

    static func clip() throws -> SpatialTake {
        let full = try TrackingScenario.steadyOrbit.makeTake()
        return try SpatialTake(source: full.source, kind: full.kind, center: full.center,
                               extent: full.extent, parameters: full.parameters,
                               frames: Array(full.frames.prefix(97)), timing: full.timing)
    }

    static func main() async {
        do {
            guard #available(macOS 26, *) else {
                FileHandle.standardError.write(Data("Requires macOS 26 or later.\n".utf8))
                exit(1)
            }
            let args = CommandLine.arguments
            if args.count == 2 && args[1] == "--formats" {
                let stereo = VTIsStereoMVHEVCEncodeSupported() && VTIsStereoMVHEVCDecodeSupported()
                print(stereo ? "standard spatial" : "standard")
                return
            }
            if args.count == 3 && args[1] == "--fidelity" {
                let url = URL(fileURLWithPath: args[2])
                let (take, format) = try await TakeMovie.inspect(url)
                guard take == (try clip()) else { throw MovieProblem.unsupported }
                try await TakeMovie(PreparedReplay(take), format: format).compare(to: url)
                return
            }
            guard args.count == 4, let format = TakeMovie.Format(rawValue: args[2]),
                  let interval, [1, 6, 15, 30].contains(interval) else {
                FileHandle.standardError.write(Data("Use path.mov standard|spatial 1|6|15|30\n".utf8))
                exit(64)
            }
            let url = URL(fileURLWithPath: args[1])
            guard url.pathExtension == "mov", !FileManager.default.fileExists(atPath: url.path)
            else { throw CocoaError(.fileWriteFileExists) }
            let replay = PreparedReplay(try clip())
            try await TakeMovie(replay, format: format).write(to: url)
        } catch {
            FileHandle.standardError.write(Data("Sync fixture failed. \(error.localizedDescription)\n".utf8))
            exit(1)
        }
    }
}

/// Compiled in the writer's file to call the same private renderer. This is a new
/// render after encoding. It does not claim to have captured the original buffers.
@available(macOS 26, *)
private extension TakeMovie {
    func compare(to url: URL) async throws {
        let camera = StageCamera(movie: replay, captions: format == .standard)
        let primary = StagePainter.Backdrop(), right = StagePainter.Backdrop()
        var attributes = CVPixelBufferCreationAttributes(pixelFormatType: .init(rawValue: kCVPixelFormatType_32BGRA),
                                                         size: .init(width: width, height: height))
        attributes.backing = .ioSurface
        let pool = try CVMutablePixelBuffer.Pool(pixelBufferAttributes: attributes)
        let movie = StereoMovieFrame(file: ScopedFile(url), take: replay.take, time: 0)
        guard movie.timing.count == 96 else { throw MovieProblem.duration }
        var cursor = 0
        print("index,view,referenceSHA256,squaredRGB,peak,swappedSquaredRGB")
        for index in 0..<movie.timing.count {
            guard let selected = movie.selecting(index), selected.timing.index == index else { throw MovieProblem.duration }
            let frame = replay.sample(at: MovieFrameTime.poseTime(for: index), cursor: &cursor)
            func measure(_ view: StageCamera.Eye, _ decoded: CGImage, other: CGImage? = nil) async throws {
                let source = try autoreleasepool {
                    let pixels = try render(frame, camera: camera, eye: view,
                                            backdrop: view == .right ? right : primary, pool: pool)
                    return try StereoMovieFrame.image(pixels, width: width, height: height)
                }
                let stride = source.bytesPerRow
                guard stride >= 4 * width, source.bitsPerPixel == 32,
                      let bytes = source.dataProvider?.data as Data?,
                      stride <= bytes.count / height else { throw MovieProblem.pixels }
                var digest = SHA256()
                for y in 0..<height { digest.update(data: bytes[y * stride..<(y * stride + 4 * width)]) }
                let hash = digest.finalize().map { String(format: "%02x", $0) }.joined()
                func squared(_ error: StereoPixelError) -> Int64 {
                    // The largest possible 720p sum is < 2^38. Recover the integer
                    // sum after the existing Float64 normalization and square root.
                    Int64((error.rms * error.rms * Double(3 * width * height)).rounded())
                }
                let score = try await StereoPixelError.measure(source, decoded)
                var swapped = ""
                if let other { swapped = String(squared(try await StereoPixelError.measure(source, other))) }
                print("\(index),\(view),\(hash),\(squared(score)),\(score.peak),\(swapped)")
            }
            switch format {
            case .standard:
                try await measure(.center, selected.timingImages(format: .standard).active)
            case .spatial:
                let pair = try await selected.decode()
                try await measure(.left, pair.left, other: pair.right)
                try await measure(.right, pair.right, other: pair.left)
            }
        }
    }
}
