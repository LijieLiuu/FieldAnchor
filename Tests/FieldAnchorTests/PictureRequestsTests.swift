import CoreMedia
import Foundation
import Testing
@testable import FieldAnchor

@Suite("Motion example thumbnail requests", .serialized)
struct PictureRequestsTests {
    private var movie: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("BoxFieldLab/Docs/Media/Slide-60.mov")
    }

    @Test func onlyAnActualStartCanIdentifyAPicture() {
        for i in 0..<180 {
            let start = CMTime(value: Int64(i) * 2_000, timescale: 60_000)
            #expect(PictureRequests.index(for: start, count: 180) == i)
            #expect(PictureRequests.index(for: start + CMTime(value: 1, timescale: 60_000), count: 180) == nil)
            #expect(PictureRequests.index(for: start - CMTime(value: 1, timescale: 60_000), count: 180) == nil)
        }
        #expect(PictureRequests.index(for: .zero, count: 0) == nil)
        for bad in [CMTime.invalid, .indefinite, .positiveInfinity, .negativeInfinity,
                    CMTime(value: 0, timescale: 30, flags: .valid, epoch: 1),
                    CMTime(value: Int64.max, timescale: 1), CMTime(value: 180, timescale: 30)] {
            #expect(PictureRequests.index(for: bad, count: 180) == nil)
        }
    }

    @Test func requestsUsePictureStartsAndReportTheGeneratorsOwnChoice() async throws {
        guard #available(macOS 26, *) else { return }
        let example = try await FrameInputExample.open(ScopedFile(movie))
        for tolerance in PictureRequests.Tolerance.allCases {
            let pair = try await PictureRequests.read(example, tolerance: tolerance)
            #expect(pair.cruise.requested.pts == CMTime(value: 45, timescale: 30))
            #expect(pair.stop.requested.pts == CMTime(value: 63, timescale: 30))
            for picture in [pair.cruise, pair.stop] {
                #expect((0..<180).contains(picture.index))
                #expect(picture.image.width == 1_280 && picture.image.height == 720)
                #expect(abs(picture.offsetMS - (picture.seconds - picture.requested.pts.seconds) * 1_000) < 1e-9)
            }
            // The system is allowed to pick differently on another device.
            if tolerance == .zero {
                #expect(pair.bothMatched)
                #expect(!pair.sameStart)
            }
            let diff = try await StereoPixelError.measure(pair.cruise.image, pair.stop.image)
            #expect((diff.peak == 0) == pair.sameStart)
            let times = PictureRequests(
                cruise: .init(requested: pair.cruise.requested, index: 58, image: pair.cruise.image),
                stop: .init(requested: pair.stop.requested, index: 58, image: pair.cruise.image))
            #expect(times.sameStart && !times.bothMatched)
            #expect(times.cruise.shift == 13 && times.stop.shift == -5)
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func cancellationWhileWaitingReleasesTheReader() async throws {
        guard #available(macOS 26, *) else { return }
        let example = try await FrameInputExample.open(ScopedFile(movie))
        let pool = MovieReaderPool(capacity: 1)
        try await pool.read {
            let pending = Task { try await PictureRequests.read(example, tolerance: .standard, pool: pool) }
            defer { pending.cancel() }
            while await pool.queued == 0 { try await Task.sleep(for: .milliseconds(2)) }
            pending.cancel()
            await #expect(throws: CancellationError.self) { try await pending.value }
            #expect(await pool.queued == 0)
        }
        let retry = try await PictureRequests.read(example, tolerance: .zero, pool: pool)
        #expect(retry.bothMatched)
    }

    @Test func evenAByteIdenticalReplacementRequiresReopening() async throws {
        guard #available(macOS 26, *) else { return }
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".mov")
        defer { try? FileManager.default.removeItem(at: temp) }
        try FileManager.default.copyItem(at: movie, to: temp)
        let example = try await FrameInputExample.open(ScopedFile(temp))
        try Data(contentsOf: movie).write(to: temp, options: .atomic)
        await #expect(throws: StereoMovieFrame.Problem.changed) {
            try await PictureRequests.read(example, tolerance: .standard)
        }
    }
}
