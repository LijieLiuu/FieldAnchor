import AVFoundation
import Foundation
import Synchronization
import Testing
import VideoToolbox
@testable import FieldAnchor

@Suite("Sequential stereo inspection", .serialized)
struct StereoMovieScanTests {
    /// The final image is only one tick long. One report arrives a
    /// microsecond after image index 6 starts. The camera must still show loss.
    private func fixture() throws -> SpatialTake {
        let first = try TrackingScenario.hiddenStop.makeTake().frames[0]
        var settings = StabilizerParameters.defaults
        settings.temporaryLossDuration = 0.10
        return try SpatialTake(source: .synthetic, kind: .box, center: .zero, extent: [0.19, 0.1, 0.13],
                               parameters: settings, frames: [
            first,
            .init(timeUs: 33_333, event: .unavailable, observation: nil, reference: first.reference),
            .init(timeUs: 200_001, event: .pose, observation: first.observation, reference: first.reference),
            .init(timeUs: 400_009, event: .removed, observation: nil, reference: first.reference)
        ])
    }

    @Test func selectingAnImageKeepsTheSnapshotAndRejectsInvalidOffsets() throws {
        let take = try fixture()
        let file = ScopedFile(URL(fileURLWithPath: "/unused.mov"))
        let source = StereoMovieFrame(file: file, take: take, time: 0.139)
        #expect(source.timing.count == 13)
        for i in 0..<13 {
            let selected = try #require(source.selecting(i))
            #expect(selected.file === file && selected.take == take)
            #expect(selected.timing.index == i && selected.timing.offsetMS == 0)
        }
        for outside in [Int.min, -1, 13, Int.max] { #expect(source.selecting(outside) == nil) }
    }

    @Test func eachViewRequiresUnambiguousTags() {
        let left: [CMTag] = [.stereoView(.leftEye), .videoLayerID(0), .mediaType(.video)]
        let right: [CMTag] = [.videoLayerID(1), .stereoView(.rightEye)]
        #expect(StereoMovieFrame.hasView(left, left: true))
        #expect(StereoMovieFrame.hasView(right, left: false))
        #expect(!StereoMovieFrame.hasView(right, left: true))
        #expect(!StereoMovieFrame.hasView(left, left: false))
        let invalid = CMTag(rawCategory: left[1].rawCategory, rawTagValue: .float64(0))
        for other in [CMTag.stereoView(.rightEye), .stereoView([.leftEye, .rightEye]), .videoLayerID(2), invalid] {
            #expect(!StereoMovieFrame.hasView(left + [other], left: true))
        }
        #expect(!StereoMovieFrame.hasView([left[0]], left: true))
        #expect(!StereoMovieFrame.hasView([left[1]], left: true))
    }

    @Test func boundsOutstandingPairsIncludingUncollectedResults() {
        #expect(StereoMovieFrame.workerLimit(width: 320, requested: Int.max) == 3)
        #expect(StereoMovieFrame.workerLimit(width: 1280) == 3)
        #expect(StereoMovieFrame.workerLimit(width: 1920) == 2)
        for width in stride(from: 320, through: 1920, by: 16) {
            let count = StereoMovieFrame.workerLimit(width: width)
            #expect((1...3).contains(count))
            #expect(count * width * (width * 9 / 16) <= 2 * 1920 * 1080)
            #expect(StereoMovieFrame.workerLimit(width: width, requested: Int.min) == 1)
        }
    }

    @Test func matchingCountsAndPoseVisibilityStayIndependent() throws {
        let replay = PreparedReplay(try fixture())
        let pose = replay.sample(at: 0.2)
        let surface = try #require(CGContext(data: nil, width: 640, height: 360, bitsPerComponent: 8,
                                             bytesPerRow: 640, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0))
        let image = try #require(surface.makeImage())
        func summarize(_ matches: [StereoInspection.Match], unmatched: [CGPoint]) -> StereoFrameSummary {
            let pair = StereoInspection(left: image, right: image,
                coverage: .init(matches: matches, unmatched: unmatched), focalPixels: 628,
                baselineMeters: 0.012, adjustment: 0.02)
            return StereoFrameSummary(index: 6, pair: pair, pose: pose, parameters: replay.parameters)
        }
        let none = summarize([], unmatched: [])
        let rejected = summarize([], unmatched: [.zero])
        #expect(none.attemptedCount == 0 && rejected.attemptedCount == 1)
        #expect(none.medianDisparity == nil && rejected.verticalP95 == nil && none.medianVertical == nil)

        func match(_ dx: Double, _ dy: Double = 0, ambiguous: Bool = false) -> StereoInspection.Match {
            .init(leftPoint: CGPoint(x: 320, y: 180), rightPoint: CGPoint(x: 320 - dx, y: 180 - dy),
                  ambiguous: ambiguous)
        }
        let row = summarize([match(-3), match(0), match(6, -3), match(10), match(10, ambiguous: true),
                             match(14)], unmatched: [.zero])
        #expect(row.matchedCount == 6 && row.attemptedCount == 7)
        #expect(row.nonpositiveCount == 2 && row.overWindowCount == 1)
        #expect(row.ambiguousCount == 1 && row.depthCount == 1)
        #expect(row.medianDisparity == 8 && row.verticalP95 == 3)
        #expect(row.medianVertical == 0 && row.negativeVerticalCount == 1 && row.positiveVerticalCount == 0)
        #expect(row.trackingState == .lost && row.opacity == 0)

        let shifts = summarize([-2, -1, 1, 2, 2, 3].map { match(6, $0) }, unmatched: [])
        #expect(shifts.medianVertical == 1.5 && shifts.verticalP95 == 3)
        #expect(shifts.negativeVerticalCount == 1 && shifts.positiveVerticalCount == 3)
    }

    @available(macOS 26, *)
    @Test(.enabled(if: VTIsStereoMVHEVCEncodeSupported() && VTIsStereoMVHEVCDecodeSupported(),
                   "Requires native MV-HEVC stereo encoding and decoding"))
    func exactTimingParityCancellationAndReplacement() async throws {
        let take = try fixture()
        let replay = PreparedReplay(take)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".mov")
        defer { try? FileManager.default.removeItem(at: url) }
        try await TakeMovie(replay, format: .spatial, width: 640).write(to: url)
        let file = ScopedFile(url)
        let frozen = StereoMovieFrame(file: file, take: try await file.take(), time: 0.347)
        let progress = Mutex<[Int]>([])
        let rows = try await frozen.scan { completed, count in
            #expect(count == 13)
            progress.withLock { $0.append(completed) }
        }
        #expect(progress.withLock { $0 } == [6, 12, 13])
        try #require(rows.count == 13)
        let serial = try await frozen.scan(maximumInFlight: 1)
        #expect(rows == serial)
        for i in rows.indices {
            let frame = try #require(frozen.selecting(i))
            let pair = try await frame.decode()
            let pose = replay.sample(at: (Double(i) * 1e6 / 30).rounded() / 1e6)
            #expect(rows[i].poseSampleTime == pose.time)
            #expect(rows[i] == StereoFrameSummary(index: i, pair: pair, pose: pose, parameters: replay.parameters))
        }
        #expect(rows[6].eventIndex == 1 && rows[6].trackingState == .lost)
        #expect(rows[7].eventIndex == 2 && rows[7].trackingState == .tracked)
        #expect(rows[12].eventIndex == 2)
        #expect(rows[1].opacity > 0 && rows[1].opacity < 1)

        for cutoff in [6, 13] {
            let job = Task {
                try await frozen.scan { completed, _ in
                    #expect(completed <= cutoff)
                    if completed == cutoff { withUnsafeCurrentTask { $0?.cancel() } }
                }
            }
            await #expect(throws: CancellationError.self) { try await job.value }
        }
        // Continue using the loaded AVURLAsset even after Finder replaces
        // its path. A new import must validate the replacement independently.
        try Data().write(to: url, options: .atomic)
        #expect(try await frozen.scan() == rows)
        let replacement = StereoMovieFrame(file: ScopedFile(url), take: take, time: 0)
        await #expect(throws: (any Error).self) { try await replacement.scan() }
    }

    @available(macOS 26, *)
    @Test func colorReadbackIsStrictOnlyForNewExports() async throws {
        let take = try fixture()
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".mov")
        defer { try? FileManager.default.removeItem(at: url) }
        try await TakeMovie(PreparedReplay(take), format: .standard, width: 320).write(to: url)
        let data = try Data(contentsOf: url)
        // QuickTime nclc stores three big-endian UInt16 values. Change one
        // at a time without touching the sample table or embedded recording.
        let declarations = ["colrnclc", "colrnclx"].map { Data($0.utf8) + Data([0, 1, 0, 1, 0, 1]) }
        let location = try #require(declarations.compactMap { data.range(of: $0) }.first)
        try #require(data.range(of: data[location], options: .backwards) == location)
        for (offset, alternate) in [(9, UInt8(9)), (11, 13), (13, 6)] {
            var changed = data
            changed[location.lowerBound + offset] = alternate
            let copy = url.deletingPathExtension().appendingPathExtension("tag\(offset).mov")
            defer { try? FileManager.default.removeItem(at: copy) }
            try changed.write(to: copy)
            let asset = TakeMovie.asset(copy)
            #expect(try await TakeMovie.inspect(asset: asset).take == take)
            await #expect(throws: MovieProblem.color) {
                try await TakeMovie.inspect(asset: asset, requireBT709: true)
            }
        }
    }

    @available(macOS 26, *)
    @Test func rejectionBeforeDecode() async throws {
        let take = try fixture()
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".mov")
        defer { try? FileManager.default.removeItem(at: url) }
        let frame = StereoMovieFrame(file: ScopedFile(url), take: take, time: 0)
        let job = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await frame.scan()
        }
        await #expect(throws: CancellationError.self) { try await job.value }
        guard VTIsStereoMVHEVCDecodeSupported() else {
            await #expect(throws: StereoMovieFrame.Problem.decoder) { try await frame.scan() }
            return
        }
        try await TakeMovie(PreparedReplay(take), format: .standard, width: 320).write(to: url)
        let mono = StereoMovieFrame(file: ScopedFile(url), take: take, time: 0)
        await #expect(throws: StereoMovieFrame.Problem.changed) { try await mono.scan() }
    }
}
