import AVFoundation
import Foundation
import VideoToolbox

enum MovieProblem: String, LocalizedError {
    case unavailable = "This device has no stereo encoder. Choose a standard movie."
    case writer = "The movie encoder could not finish the requested format."
    case pixels = "The video frame could not be drawn."
    case unsupported = "Choose a local FieldAnchor QuickTime movie with its embedded pose take."
    case duration = "The video timeline and embedded pose take do not match."
    case minimum = "Record at least 0.1 seconds to export a movie."
    case playback = "AVPlayer could not play the movie. Its pose take can still be replayed."
    var errorDescription: String? { rawValue }
}

struct TakeMovie: Sendable {
    enum Format: String, Sendable {
        case standard, spatial
        var name: String { self == .spatial ? "Spatial video" : "Standard movie" }
    }

    static let metadataKey = "com.fieldanchor.spatial-take.v1"
    static let fps: Int32 = 30
    static let maximumFileBytes = 180 * 1024 * 1024
    let replay: PreparedReplay
    let format: Format
    let width: Int
    var height: Int { width * 9 / 16 }

    init(_ replay: PreparedReplay, format: Format, width: Int = 1280) {
        self.replay = replay
        self.format = format
        self.width = width
    }

    /// Recover only a validated local movie. Transcoding or trimming may have
    /// removed the private metadata or invalidated the shared time axis.
    static func read(_ url: URL) async throws -> SpatialTake {
        guard url.isFileURL, url.pathExtension.lowercased() == "mov",
              let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize,
              size <= maximumFileBytes else { throw MovieProblem.unsupported }
        let asset = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        let entries = try await asset.loadMetadata(for: .quickTimeMetadata)
        let matching = entries.filter { $0.key as? String == metadataKey }
        guard matching.count == 1, let entry = matching.first,
              let value = try await entry.load(.stringValue) else { throw MovieProblem.unsupported }
        let take = try SpatialTake.decode(Data(value.utf8))
        let duration = try await asset.load(.duration).seconds
        let videos = try await asset.loadTracks(withMediaType: .video)
        guard videos.count == 1, let track = videos.first else { throw MovieProblem.unsupported }
        let range = try await track.load(.timeRange)
        let tolerance = 0.003
        guard take.duration >= 0.1, abs(range.start.seconds) < tolerance,
              abs(duration - take.duration) <= tolerance,
              abs(range.duration.seconds - take.duration) <= tolerance else { throw MovieProblem.duration }
        return take
    }

    private func settings() -> [String: Any] {
        var compression: [String: Any] = [
            AVVideoExpectedSourceFrameRateKey: Self.fps,
            AVVideoMaxKeyFrameIntervalKey: Self.fps,
            AVVideoAverageBitRateKey: format == .spatial ? 10_000_000 : 6_000_000
        ]
        if format == .spatial {
            // Two real off-axis renders, ordered left then right in each access unit.
            compression[kVTCompressionPropertyKey_MVHEVCVideoLayerIDs as String] = [0, 1]
            compression[kVTCompressionPropertyKey_MVHEVCViewIDs as String] = [0, 1]
            compression[kVTCompressionPropertyKey_MVHEVCLeftAndRightViewIDs as String] = [0, 1]
            compression[kVTCompressionPropertyKey_HasLeftStereoEyeView as String] = true
            compression[kVTCompressionPropertyKey_HasRightStereoEyeView as String] = true
            compression[kVTCompressionPropertyKey_StereoCameraBaseline as String] =
                UInt32((StageCamera.baselineMeters * 1_000_000).rounded())
            compression[kVTCompressionPropertyKey_HorizontalFieldOfView as String] =
                UInt32((StageCamera.horizontalFOV * 1_000).rounded())
            compression[kVTCompressionPropertyKey_HorizontalDisparityAdjustment as String] = Int32(0)
        }
        return [
            AVVideoCodecKey: format == .spatial ? AVVideoCodecType.hevc : AVVideoCodecType.h264,
            AVVideoWidthKey: width, AVVideoHeightKey: height,
            AVVideoColorPropertiesKey: [
                AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
                AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
                AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2
            ],
            AVVideoCompressionPropertiesKey: compression
        ]
    }

    @available(macOS 26.0, visionOS 26.0, *)
    private func render(_ frame: ReplayFrame, camera: StageCamera, eye: StageCamera.Eye,
                        pool: CVMutablePixelBuffer.Pool) throws -> CVReadOnlyPixelBuffer {
        var buffer = try pool.makeMutablePixelBuffer()
        try buffer.accessUnsafeMutableRawPlaneBytes { planes in
            guard let plane = planes.first, let address = plane.bytes.baseAddress,
                  let context = CGContext(data: address, width: width, height: height, bitsPerComponent: 8,
                      bytesPerRow: plane.properties.bytesPerRow, space: CGColorSpaceCreateDeviceRGB(),
                      bitmapInfo: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue)
            else { throw MovieProblem.pixels }
            context.translateBy(x: 0, y: CGFloat(height))
            context.scaleBy(x: 1, y: -1)
            let renderer = StagePainter(context, size: CGSize(width: width, height: height),
                                        camera: camera, eye: eye, frame: frame, parameters: replay.parameters)
            renderer.draw()
            renderer.drawCaptions(take: replay.take)
        }
        return CVReadOnlyPixelBuffer(buffer)
    }

    /// AVFoundation's async receivers apply backpressure before accepting the
    /// next frame. A receiver owns its pool, and only one frame pair is in flight here.
    @available(macOS 26.0, visionOS 26.0, *)
    func write(to url: URL, progress: @Sendable (Double) async -> Void = { _ in }) async throws {
        try Task.checkCancellation()
        guard replay.duration >= 0.1 else { throw MovieProblem.minimum }
        guard (320...1920).contains(width), width.isMultiple(of: 32), url.isFileURL,
              !FileManager.default.fileExists(atPath: url.path) else { throw MovieProblem.writer }
        guard format == .standard || VTIsStereoMVHEVCEncodeSupported() else { throw MovieProblem.unavailable }
        let take = try replay.take.withParameters(replay.parameters)
        let metadata = AVMutableMetadataItem()
        metadata.keySpace = .quickTimeMetadata
        metadata.key = Self.metadataKey as NSString
        metadata.value = String(decoding: try take.encode(), as: UTF8.self) as NSString
        metadata.dataType = kCMMetadataBaseDataType_UTF8 as String
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        var completed = false
        defer {
            if !completed {
                if writer.status == .writing { writer.cancelWriting() }
                try? FileManager.default.removeItem(at: url)
            }
        }
        writer.metadata = [metadata]
        writer.movieTimeScale = 60_000
        let settings = settings()
        guard writer.canApply(outputSettings: settings, forMediaType: .video) else { throw MovieProblem.writer }
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
        input.mediaTimeScale = 60_000
        guard writer.canAdd(input) else { throw MovieProblem.writer }
        var attributes = CVPixelBufferCreationAttributes(pixelFormatType: .init(rawValue: kCVPixelFormatType_32BGRA),
                                                         size: .init(width: width, height: height))
        attributes.backing = .ioSurface
        let mono = format == .standard ? writer.inputPixelBufferReceiver(for: input, pixelBufferAttributes: attributes) : nil
        let stereo = format == .spatial ? writer.inputTaggedPixelBufferGroupReceiver(for: input, pixelBufferAttributes: attributes) : nil
        try writer.start()
        writer.startSession(atSourceTime: .zero)
        guard let pool = mono?.pixelBufferPool ?? stereo?.pixelBufferPool else { throw MovieProblem.pixels }
        let camera = StageCamera(take: take)
        let frames = Int(ceil(take.duration * Double(Self.fps)))
        for i in 0..<frames {
            try Task.checkCancellation()
            let pts = CMTime(value: Int64(i), timescale: Self.fps)
            let frame = replay.sample(at: (pts.seconds * 1_000_000).rounded() / 1_000_000)
            if let mono {
                let pixels = try autoreleasepool { try render(frame, camera: camera, eye: .center, pool: pool) }
                try await mono.append(pixels, with: pts)
            } else if let stereo {
                let buffers = try autoreleasepool {
                    let l = try render(frame, camera: camera, eye: .left, pool: pool)
                    let r = try render(frame, camera: camera, eye: .right, pool: pool)
                    return [
                        CMTaggedDynamicBuffer(tags: [.videoLayerID(0), .stereoView(.leftEye)], content: l),
                        CMTaggedDynamicBuffer(tags: [.videoLayerID(1), .stereoView(.rightEye)], content: r)
                    ]
                }
                try await stereo.append(buffers, with: pts)
            }
            if i.isMultiple(of: 6) { await progress(Double(i) / Double(frames)) }
        }
        try Task.checkCancellation()
        writer.endSession(atSourceTime: CMTime(seconds: take.duration, preferredTimescale: 60_000))
        mono?.finish()
        stereo?.finish()
        await writer.finishWriting()
        guard writer.status == .completed else { throw writer.error ?? MovieProblem.writer }
        try Task.checkCancellation()
        guard try await Self.read(url) == take else { throw MovieProblem.unsupported }
        completed = true
        await progress(1)
    }
}
