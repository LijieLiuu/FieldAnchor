import AVFoundation
import CoreImage
import VideoToolbox

/// One entry per authored image. Counts refer to the whole picture, including
/// the floor. Reconstruct the pose from the embedded take independently of those
/// matches. Neither a good match nor a missing one establishes tracking quality.
struct StereoFrameSummary: Equatable, Sendable, Identifiable {
    let index: Int
    var id: Int { index }
    var poseSampleTime: Double { MovieFrameTime.poseTime(for: index) }
    let eventIndex: Int
    let trackingState: TrackingLifecycleState
    let decision: TrackingDecision
    let opacity: Float
    let attemptedCount: Int
    let matchedCount: Int
    let ambiguousCount: Int
    let depthCount: Int
    let nonpositiveCount: Int
    let overWindowCount: Int
    let positiveVerticalCount: Int
    let negativeVerticalCount: Int
    let medianDisparity: Double?
    let medianVertical: Double?
    let verticalP95: Double?

    init(index: Int, pair: StereoInspection, pose: ReplayFrame, parameters: StabilizerParameters) {
        self.index = index
        eventIndex = pose.index
        trackingState = pose.state.trackingState
        decision = pose.decision
        opacity = pose.state.opacity(lossDuration: parameters.temporaryLossDuration)
        attemptedCount = pair.attemptedCount
        matchedCount = pair.matches.count
        ambiguousCount = pair.matches.count(where: \.ambiguous)
        depthCount = pair.matches.count { pair.estimatedDepth(for: $0) != nil }
        nonpositiveCount = pair.matches.count { $0.disparity <= 0 }
        // Same one-pixel allowance as the inspector's integer depth gate.
        let limit = Double(pair.left.width) * pair.adjustment + 1
        overWindowCount = pair.matches.count { $0.disparity > limit }
        medianDisparity = pair.medianDisparity
        // Keep the sign (left minus right) to distinguish a coherent shift
        // from isolated outliers or opposing residuals in different regions.
        let dy = pair.matches.map(\.verticalOffset).sorted()
        positiveVerticalCount = dy.count { $0 >= 2 }
        negativeVerticalCount = dy.count { $0 <= -2 }
        medianVertical = dy.isEmpty ? nil : (dy[(dy.count - 1) / 2] + dy[dy.count / 2]) / 2
        verticalP95 = pair.verticalP95
    }
}

/// Retain the local file grant, not the AVPlayer. A different window can
/// close the movie or change the reconstruction while this frame is inspected.
struct StereoMovieFrame: Sendable {
    // CIContext is thread-safe and caches command queues and compiled kernels.
    private static let context = CIContext(options: [.cacheIntermediates: false])
    private static let rgb = CGColorSpace(name: CGColorSpace.sRGB)

    enum Problem: String, LocalizedError {
        case decoder = "This device cannot decode both eyes of an MV-HEVC movie."
        case changed = "The movie changed since it was opened. Reopen it to inspect this frame."
        case frame = "The decoder did not return a complete stereo pair at this time."
        case picture = "The decoder did not return the expected movie pictures at this time."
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

    /// An independent selection in the frozen asset. Never seek a shared player.
    func selecting(_ index: Int) -> Self? {
        guard (0..<timing.count).contains(index) else { return nil }
        return Self(file: file, take: take, time: MovieFrameTime.poseTime(for: index))
    }

    @available(macOS 26, visionOS 26, *)
    func decode() async throws -> StereoInspection {
        let pairs = try await read(timing.index..<(timing.index + 1), maximumInFlight: 1) { _, pair in pair }
        guard let result = pairs.first else { throw Problem.frame }
        return result
    }

    /// Compare neighboring presentation times in one view. Without a layer
    /// request MV-HEVC supplies an untagged base picture. Never infer an eye
    /// from it or combine the two times into a spatial photo.
    @available(macOS 26, visionOS 26, *)
    func timingImages(format: TakeMovie.Format) async throws -> (active: CGImage, following: CGImage?) {
        try await MovieReaderPool.shared.read { try await loadTimingImages(format: format) }
    }

    @available(macOS 26, visionOS 26, *)
    private func loadTimingImages(format: TakeMovie.Format) async throws -> (active: CGImage, following: CGImage?) {
        let interval = FieldTrace.begin("Read frame timing")
        defer { interval?.end() }
        guard let asset = file.movieAsset else { throw MovieProblem.unsupported }
        let stamp = try await file.originalMovieStamp()
        guard try ScopedFile.MovieStamp(file.url) == stamp else { throw Problem.changed }
        let (track, description) = try await verifiedTrack(in: asset, format: format)
        let size = description.dimensions
        let indices = timing.index..<min(timing.index + 2, timing.count)
        let reader = try AVAssetReader(asset: asset)
        reader.timeRange = timeRange(indices)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA
        ])
        let provider = reader.outputProvider(for: output)
        try Task.checkCancellation()
        try reader.start()
        defer { if reader.status == .reading { reader.cancelReading() } }

        var pictures = [CGImage]()
        for index in indices {
            try Task.checkCancellation()
            guard let sample = try await provider.movieSample(), sample.presentationTimeStamp == pts(index),
                  case let .pixelBuffer(surface) = sample.content else { throw Problem.picture }
            do {
                pictures.append(try autoreleasepool {
                    try Self.image(surface, width: Int(size.width), height: Int(size.height))
                })
            } catch Problem.frame {
                throw Problem.picture
            }
        }
        try Task.checkCancellation()
        guard try await provider.movieSample() == nil, reader.status == .completed,
              let active = pictures.first else { throw Problem.picture }
        try Task.checkCancellation()
        guard try ScopedFile.MovieStamp(file.url) == stamp else { throw Problem.changed }
        try Task.checkCancellation()
        return (active, pictures.dropFirst().first)
    }

    /// Read in presentation order and analyze a bounded number of pairs at
    /// once. Keep only compact summaries (at most 1,800) across the full scan.
    /// Report completed pairs on the main actor. The synchronous callback
    /// cannot await another reader while this scan occupies a slot.
    @available(macOS 26, visionOS 26, *)
    func scan(maximumInFlight: Int = 3,
              progress: (@MainActor @Sendable (Int, Int) -> Void)? = nil) async throws -> [StereoFrameSummary] {
        try Task.checkCancellation()
        let interval = FieldTrace.begin("Scan stereo movie")
        defer { interval?.end() }
        let replay = PreparedReplay(take)
        return try await read(0..<timing.count, maximumInFlight: maximumInFlight, progress: progress) { index, pair in
            // A later image can finish first. Use the immutable checkpoints
            // instead of a shared forward cursor, always with the saved filter.
            let pose = replay.sample(at: MovieFrameTime.poseTime(for: index))
            return StereoFrameSummary(index: index, pair: pair, pose: pose, parameters: replay.parameters)
        }
    }

    /// The validated movie uses a 16:9 raster. Bound one scan's live input
    /// to three pairs and at most two 1080p pairs' worth of pixels.
    /// Decoder ahead-of-time buffering and Core Image caches are additional.
    static func workerLimit(width: Int, requested: Int = 3) -> Int {
        guard (320...1920).contains(width) else { return 1 }
        return max(1, min(3, requested, (2 * 1920 * 1080) / (width * (width * 9 / 16))))
    }

    /// Buffer order isn't a view identifier. Reject conflicting layer IDs and
    /// combined eye tags, including a second tag of the wrong representation.
    static func hasView(_ tags: [CMTag], left: Bool) -> Bool {
        let eye = CMTag.stereoView(left ? .leftEye : .rightEye)
        let layer = CMTag.videoLayerID(left ? 0 : 1)
        var foundEye = false, foundLayer = false
        for tag in tags {
            if tag.rawCategory == eye.rawCategory {
                guard tag == eye else { return false }
                foundEye = true
            }
            if tag.rawCategory == layer.rawCategory {
                guard tag == layer else { return false }
                foundLayer = true
            }
        }
        return foundEye && foundLayer
    }

    /// Native MOV inspection and authored replay share one full-raster
    /// conversion. The caller validates the eye tags for its own profile.
    @available(macOS 26, visionOS 26, *)
    static func image(_ buffer: CMTaggedDynamicBuffer, width: Int, height: Int) throws -> CGImage {
        try Task.checkCancellation()
        guard case let .pixelBuffer(surface) = buffer.content else { throw Problem.frame }
        return try image(surface, width: width, height: height)
    }

    @available(macOS 26, visionOS 26, *)
    static func image(_ surface: CVReadOnlyPixelBuffer, width: Int, height: Int) throws -> CGImage {
        try Task.checkCancellation()
        return try surface.withUnsafeBuffer { raw in
            guard CVPixelBufferGetPixelFormatType(raw) == kCVPixelFormatType_32BGRA else { throw Problem.frame }
            return try displayImage(CIImage(cvPixelBuffer: raw), width: width, height: height)
        }
    }

    /// Render the reader and the thumbnail generator through the same SDR
    /// color conversion. A generator can return a tagged Rec. 709 image.
    static func displayImage(_ frame: CIImage, width: Int, height: Int) throws -> CGImage {
        guard let rgb, frame.extent == CGRect(x: 0, y: 0, width: width, height: height),
              let result = context.createCGImage(
                frame, from: frame.extent, format: .RGBA8, colorSpace: rgb, deferred: false)
        else { throw Problem.frame }
        return result
    }

    /// No AVAssetReader crosses into a child task.
    @available(macOS 26, visionOS 26, *)
    private struct Decoder: Sendable {
        let width: Int
        let height: Int
        let focal: Double
        let baseline: Double
        let adjustment: Double

        init(_ description: CMFormatDescription) throws {
            guard let info = CMFormatDescriptionGetExtensions(description) as? [String: Any],
                  let distance = info[kCMFormatDescriptionExtension_StereoCameraBaseline as String] as? UInt32,
                  let fov = info[kCMFormatDescriptionExtension_HorizontalFieldOfView as String] as? UInt32,
                  let shift = info[kCMFormatDescriptionExtension_HorizontalDisparityAdjustment as String] as? Int32
            else { throw MovieProblem.calibration }
            width = Int(description.dimensions.width)
            height = Int(description.dimensions.height)
            focal = Double(width) / (2 * tan(Double(fov) * .pi / 360_000))
            baseline = Double(distance) / 1_000_000
            adjustment = Double(shift) / 10_000
        }

        private func image(_ buffers: [CMTaggedDynamicBuffer], left: Bool) throws -> CGImage {
            guard let tagged = buffers.first(where: { StereoMovieFrame.hasView($0.tags, left: left) }) else {
                throw Problem.frame
            }
            return try StereoMovieFrame.image(tagged, width: width, height: height)
        }

        func inspect(_ buffers: [CMTaggedDynamicBuffer]) throws -> StereoInspection {
            let left = try image(buffers, left: true), right = try image(buffers, left: false)
            let coverage = try StereoInspection.matchCoverage(left: left, right: right)
            return .init(left: left, right: right, coverage: coverage, focalPixels: focal,
                         baselineMeters: baseline, adjustment: adjustment)
        }
    }

    private func verifiedTrack(in asset: AVURLAsset, format: TakeMovie.Format) async throws
        -> (AVAssetTrack, CMFormatDescription) {
        let checked = try await TakeMovie.inspect(asset: asset)
        guard checked.format == format, checked.take == take else { throw Problem.changed }
        guard let track = try await asset.loadTracks(withMediaType: .video).first,
              let description = try await track.load(.formatDescriptions).first else { throw Problem.changed }
        try Task.checkCancellation()
        return (track, description)
    }

    private func pts(_ index: Int) -> CMTime {
        CMTime(value: Int64(index), timescale: MovieFrameTime.fps)
    }

    // A short final image may last just one 60 kHz tick.
    private func timeRange(_ indices: Range<Int>) -> CMTimeRange {
        CMTimeRange(start: pts(indices.lowerBound),
                    end: min(pts(indices.upperBound), MovieFrameTime.timestamp(take.duration)))
    }

    @available(macOS 26, visionOS 26, *)
    private func read<Element: Sendable>(
        _ indices: Range<Int>, maximumInFlight: Int,
        progress: (@MainActor @Sendable (Int, Int) -> Void)? = nil,
        reduce: @Sendable @escaping (Int, StereoInspection) -> Element
    ) async throws -> [Element] {
        try await MovieReaderPool.shared.read {
            try await loadPairs(indices, maximumInFlight: maximumInFlight, progress: progress, reduce: reduce)
        }
    }

    @available(macOS 26, visionOS 26, *)
    private func loadPairs<Element: Sendable>(
        _ indices: Range<Int>, maximumInFlight: Int,
        progress: (@MainActor @Sendable (Int, Int) -> Void)?,
        reduce: @Sendable @escaping (Int, StereoInspection) -> Element
    ) async throws -> [Element] {
        guard VTIsStereoMVHEVCDecodeSupported() else { throw Problem.decoder }
        guard let asset = file.movieAsset else { throw MovieProblem.unsupported }
        _ = try await file.originalMovieStamp()
        guard !indices.isEmpty else { throw Problem.frame }
        let (track, description) = try await verifiedTrack(in: asset, format: .spatial)
        let decoder = try Decoder(description)
        try Task.checkCancellation()

        let reader = try AVAssetReader(asset: asset)
        reader.timeRange = timeRange(indices)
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

        let limit = Self.workerLimit(width: decoder.width, requested: maximumInFlight)
        let results = try await withThrowingTaskGroup(of: (Int, Element).self) { group in
            var finished: [(Int, Element)] = []
            finished.reserveCapacity(indices.count)
            var next = indices.lowerBound
            for completed in 1...indices.count {
                // Include completed but uncollected children in the bound.
                // Reduce each pair inside its task before releasing the slot.
                while next < indices.upperBound && next - indices.lowerBound - finished.count < limit {
                    try Task.checkCancellation()
                    let index = next
                    guard let sample = try await provider.movieSample(), sample.presentationTimeStamp == pts(index),
                          case let .taggedBuffers(buffers) = sample.content, buffers.count == 2
                    else { throw Problem.frame }
                    group.addTask {
                        try autoreleasepool { (index, reduce(index, try decoder.inspect(buffers))) }
                    }
                    next += 1
                }
                guard let result = try await group.next() else { throw Problem.frame }
                finished.append(result)
                try Task.checkCancellation()
                if completed < indices.count && completed.isMultiple(of: 6) {
                    await progress?(completed, indices.count)
                }
            }
            finished.sort { $0.0 < $1.0 }
            return finished.map(\.1)
        }
        // Require end-of-stream before publishing completion. A correct sample
        // table alone does not guarantee a successful decode.
        guard try await provider.movieSample() == nil, reader.status == .completed else { throw Problem.frame }
        try Task.checkCancellation()
        await progress?(indices.count, indices.count)
        try Task.checkCancellation()
        return results
    }
}

/// Reserve a reader before creating decoder state. An arriving request
/// cannot displace another window, including during a cancellation race.
actor MovieReaderPool {
    static let shared = MovieReaderPool(capacity: 4)
    private var free: Int
    private struct Waiter {
        let id: UUID
        let reply: CheckedContinuation<Bool, Never>
    }
    private var waiters = [Waiter]()
    var queued: Int { waiters.count }

    init(capacity: Int) {
        precondition(capacity > 0)
        free = capacity
    }

    private func cancel(_ id: UUID) {
        guard let i = waiters.firstIndex(where: { $0.id == id }) else { return }
        waiters.remove(at: i).reply.resume(returning: false)
    }

    func read<T: Sendable>(_ work: @Sendable () async throws -> T) async throws -> T {
        try Task.checkCancellation()
        if free > 0 {
            free -= 1
        } else {
            let waiting = FieldTrace.begin("Wait for movie reader")
            defer { waiting?.end() }
            let id = UUID()
            let admitted = await withTaskCancellationHandler {
                await withCheckedContinuation { reply in
                    guard !Task.isCancelled else { reply.resume(returning: false); return }
                    waiters.append(Waiter(id: id, reply: reply))
                }
            } onCancel: {
                Task { await self.cancel(id) }
            }
            guard admitted else { throw CancellationError() }
        }
        let active = FieldTrace.begin("Hold movie reader")
        defer {
            active?.end()
            if waiters.isEmpty { free += 1 }
            else { waiters.removeFirst().reply.resume(returning: true) }
        }
        try Task.checkCancellation()
        let result = try await work()
        try Task.checkCancellation()
        return result
    }
}

// The framework may wait synchronously while fulfilling an async sample
// request. Keep that wait off Swift's cooperative pool without transferring
// ownership of the reader or moving analysis children onto this queue.
private let moviePulls = DispatchQueue(label: "FieldAnchor.movie-samples", qos: .userInitiated,
                                      attributes: .concurrent)

@available(macOS 26, visionOS 26, *)
extension AVAssetReaderOutput.Provider {
    func movieSample() async throws -> Payload? {
        try await withTaskExecutorPreference(moviePulls) {
            #if DEBUG
            dispatchPrecondition(condition: .onQueue(moviePulls))
            #endif
            try Task.checkCancellation()
            return try await next()
        }
    }
}
