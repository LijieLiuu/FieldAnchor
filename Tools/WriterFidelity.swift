// Appended to a private copy of TakeMovie.swift for the Phone lift study.
// The driver checks both digests against independent input and decode logs.
import CryptoKit

private extension TakeMovie {
    func fidelity(_ file: URL) async throws {
        let camera = StageCamera(movie: replay, captions: true)
        let backdrop = StagePainter.Backdrop()
        var attrs = CVPixelBufferCreationAttributes(pixelFormatType: .init(rawValue: kCVPixelFormatType_32BGRA),
                                                    size: .init(width: width, height: height))
        attrs.backing = .ioSurface
        let pool = try CVMutablePixelBuffer.Pool(pixelBufferAttributes: attrs)
        let movie = Self.asset(file)
        let tracks = try await movie.loadTracks(withMediaType: .video)
        guard tracks.count == 1, let track = tracks.first else { throw MovieProblem.unsupported }
        let reader = try AVAssetReader(asset: movie)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA
        ])
        let provider = reader.outputProvider(for: output)
        var cursor = 0, index = 0
        var lines = ["index,sourceSHA256,pixelSHA256,squaredBGR,peak,alphaDifferences"]
        try reader.start()
        defer { if reader.status == .reading { reader.cancelReading() } }
        while let sample = try await provider.next() {
            guard index < 225, sample.presentationTimeStamp == CMTime(value: Int64(index), timescale: 30),
                  case let .pixelBuffer(surface) = sample.content else { throw MovieProblem.duration }
            let line = try autoreleasepool {
                let frame = replay.sample(at: MovieFrameTime.poseTime(for: index), cursor: &cursor)
                let source = try render(frame, camera: camera, eye: .center, backdrop: backdrop, pool: pool)
                let a = try Self.packed(source), b = try Self.packed(surface)
                var squared = 0, peak = 0, alpha = 0
                for i in stride(from: 0, to: a.count, by: 4) {
                    for channel in i..<(i + 3) {
                        let error = abs(Int(a[channel]) - Int(b[channel]))
                        squared += error * error
                        peak = max(peak, error)
                    }
                    if a[i + 3] != b[i + 3] { alpha += 1 }
                }
                let hashes = [a, b].map { SHA256.hash(data: $0).map { String(format: "%02x", $0) }.joined() }
                return "\(index),\(hashes[0]),\(hashes[1]),\(squared),\(peak),\(alpha)"
            }
            lines.append(line)
            index += 1
        }
        guard index == 225, reader.status == .completed else { throw MovieProblem.duration }
        print(lines.joined(separator: "\n"))
    }

    static func packed(_ surface: CVReadOnlyPixelBuffer) throws -> [UInt8] {
        try surface.accessUnsafeRawPlaneBytes { planes in
            guard surface.pixelFormatType.rawValue == kCVPixelFormatType_32BGRA, planes.count == 1,
                  let (layout, bytes) = planes.first, layout.size.width == 1280, layout.size.height == 720,
                  layout.bytesPerRow >= 5120, layout.bytesPerRow <= bytes.count / 720 else { throw MovieProblem.pixels }
            var active = [UInt8]()
            active.reserveCapacity(720 * 5120)
            for y in 0..<720 {
                let start = y * layout.bytesPerRow
                active.append(contentsOf: bytes[start..<(start + 5120)])
            }
            return active
        }
    }
}

@main enum WriterFidelity {
    static func main() async throws {
        guard CommandLine.arguments.count == 2 else { throw MovieProblem.unsupported }
        let take = try TrackingScenario.phoneLift.makeTake(hz: 30)
        let writer = TakeMovie(PreparedReplay(take), format: .standard)
        try await writer.fidelity(URL(fileURLWithPath: CommandLine.arguments[1]))
    }
}
