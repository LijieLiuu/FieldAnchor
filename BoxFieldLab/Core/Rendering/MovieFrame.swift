import AVFoundation
import CoreImage
import VideoToolbox

/// Retain the local file grant, not the AVPlayer. A different window can
/// close the movie or change the reconstruction while this frame is inspected.
struct StereoMovieFrame: Sendable {
    // CIContext is thread-safe and caches command queues and compiled kernels.
    private static let context = CIContext(options: [.cacheIntermediates: false])

    enum Problem: String, LocalizedError {
        case decoder = "This device cannot decode both eyes of an MV-HEVC movie."
        case changed = "The movie changed since it was opened. Reopen it to inspect this frame."
        case frame = "The decoder did not return a complete stereo pair at this time."
        var errorDescription: String? { rawValue }
    }

    let file: ScopedFile
    let take: SpatialTake
    let timing: MovieFrameTime

    init(file: ScopedFile, take: SpatialTake, time: Double) {
        self.file = file
        self.take = take
        timing = MovieFrameTime(at: time, duration: take.duration)
    }

    @available(macOS 26, visionOS 26, *)
    func decode() async throws -> StereoInspection {
        try Task.checkCancellation()
        guard VTIsStereoMVHEVCDecodeSupported() else { throw Problem.decoder }
        guard let asset = file.movieAsset else { throw MovieProblem.unsupported }
        let checked = try await TakeMovie.inspect(asset: asset)
        guard checked.format == .spatial, checked.take == take else { throw Problem.changed }
        guard let track = try await asset.loadTracks(withMediaType: .video).first,
              let description = try await track.load(.formatDescriptions).first,
              let info = CMFormatDescriptionGetExtensions(description) as? [String: Any],
              let baseline = info[kCMFormatDescriptionExtension_StereoCameraBaseline as String] as? UInt32,
              let fov = info[kCMFormatDescriptionExtension_HorizontalFieldOfView as String] as? UInt32,
              let shift = info[kCMFormatDescriptionExtension_HorizontalDisparityAdjustment as String] as? Int32
        else { throw MovieProblem.calibration }
        try Task.checkCancellation()

        let reader = try AVAssetReader(asset: asset)
        // Decode just the requested presentation interval. The decoder may
        // need earlier reference images from the same group of pictures.
        let pts = timing.pts
        let end = min(pts + CMTime(value: 1, timescale: MovieFrameTime.fps), MovieFrameTime.timestamp(take.duration))
        reader.timeRange = CMTimeRange(start: pts, end: end)
        let settings: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            AVVideoDecompressionPropertiesKey: [
                kVTDecompressionPropertyKey_RequestedMVHEVCVideoLayerIDs as String: [0, 1]
            ]
        ]
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: settings)
        let provider = reader.outputProvider(for: output)
        try reader.start()
        defer { if reader.status == .reading { reader.cancelReading() } }
        guard let sample = try await provider.next(), sample.presentationTimeStamp == pts,
              case let .taggedBuffers(buffers) = sample.content, buffers.count == 2
        else { throw Problem.frame }
        try Task.checkCancellation()

        let width = Int(description.dimensions.width), height = Int(description.dimensions.height)
        guard let rgb = CGColorSpace(name: CGColorSpace.sRGB) else { throw Problem.frame }
        func image(left: Bool) throws -> CGImage {
            try Task.checkCancellation()
            guard let tagged = buffers.first(where: {
                $0.tags.contains(.stereoView(left ? .leftEye : .rightEye)) &&
                $0.tags.contains(.videoLayerID(left ? 0 : 1))
            }), !tagged.tags.contains(.stereoView(left ? .rightEye : .leftEye)),
                  !tagged.tags.contains(.videoLayerID(left ? 1 : 0)),
                  case let .pixelBuffer(surface) = tagged.content else { throw Problem.frame }
            return try surface.withUnsafeBuffer { raw in
                let frame = CIImage(cvPixelBuffer: raw)
                guard frame.extent == CGRect(x: 0, y: 0, width: width, height: height),
                      let result = Self.context.createCGImage(frame, from: frame.extent, format: .RGBA8,
                                                         colorSpace: rgb, deferred: false)
                else { throw Problem.frame }
                return result
            }
        }
        let left = try image(left: true), right = try image(left: false)
        let coverage = try StereoInspection.matchCoverage(left: left, right: right)
        let focal = Double(width) / (2 * tan(Double(fov) * .pi / 360_000))
        return .init(left: left, right: right, coverage: coverage, focalPixels: focal,
                     baselineMeters: Double(baseline) / 1_000_000, adjustment: Double(shift) / 10_000)
    }
}
