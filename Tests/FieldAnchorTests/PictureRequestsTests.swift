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

    @Test func oneTickIsInsideOnePictureButNotAtItsStart() async throws {
        guard #available(macOS 26, *) else { return }
        let example = try await FrameInputExample.open(ScopedFile(movie))
        for tolerance in PictureRequests.Tolerance.allCases {
            let pair = try await PictureRequests.read(example, tolerance: tolerance, comparison: .tick)
            #expect(pair.first.requested == CMTime(value: 87_000, timescale: 60_000))
            #expect(pair.second.requested - pair.first.requested == CMTime(value: 1, timescale: 60_000))
            for picture in [pair.first, pair.second] {
                #expect(picture.target == 43)
                #expect(picture.offsetMS != 0)
                #expect(abs(picture.offsetMS - (picture.start.seconds - picture.requested.seconds) * 1000) < 1e-9)
                // Reopen the returned interval through the checked movie reader.
                // Do not assume a particular default tolerance policy on another OS.
                let frame = try #require(example.cruise.selection.selecting(picture.index))
                let images = try await frame.timingImages(format: .standard)
                let diff = try await StereoPixelError.measure(images.active, picture.image)
                #expect(diff.peak == 0)
            }
            if tolerance == .zero {
                #expect(pair.bothMatched && pair.sameStart)
                #expect(pair.separationMS == 0)
                #expect(abs(pair.first.offsetMS + 1000.0 / 60) < 1e-9)
                #expect(abs(pair.second.offsetMS + 1001.0 / 60) < 1e-9)
            }
        }
    }

    @Test func chartKeepsTheSameScaleForOneTickAndExpandsForDistantReplies() async throws {
        guard #available(macOS 26, *) else { return }
        let example = try await FrameInputExample.open(ScopedFile(movie))
        let times = PictureRequests.Comparison.tick.times(example)
        let image = try await example.cruise.selection.timingImages(format: .standard).active
        func pair(_ a: Int, _ b: Int) -> PictureRequests {
            PictureRequests(first: .init(requested: times.0, index: a, image: image),
                            second: .init(requested: times.1, index: b, image: image))
        }
        #expect(pair(43, 43).bothMatched)
        #expect(pair(29, 29).sameStart && !pair(29, 29).bothMatched)
        #expect(!pair(43, 58).sameStart && !pair(43, 58).bothMatched)
        #expect(abs(pair(29, 58).separationMS - 29000.0 / 30) < 1e-9)
        #expect(pair(29, 58).separationMS == pair(58, 29).separationMS)
        #expect(pair(29, 58).chartRange == pair(43, 43).chartRange)
        let outliers = pair(0, 179)
        #expect(outliers.chartRange.lowerBound <= outliers.first.start.seconds)
        #expect(outliers.chartRange.upperBound >= outliers.second.start.seconds)
    }

    @Test func requestsUsePictureStartsAndReportTheGeneratorsOwnChoice() async throws {
        guard #available(macOS 26, *) else { return }
        let example = try await FrameInputExample.open(ScopedFile(movie))
        for tolerance in PictureRequests.Tolerance.allCases {
            let pair = try await PictureRequests.read(example, tolerance: tolerance)
            #expect(pair.first.requested == CMTime(value: 45, timescale: 30))
            #expect(pair.second.requested == CMTime(value: 63, timescale: 30))
            for picture in [pair.first, pair.second] {
                #expect((0..<180).contains(picture.index))
                #expect(picture.image.width == 1_280 && picture.image.height == 720)
                #expect(abs(picture.offsetMS - (picture.start.seconds - picture.requested.seconds) * 1_000) < 1e-9)
            }
            // The system is allowed to pick differently on another device.
            if tolerance == .zero {
                #expect(pair.bothMatched)
                #expect(!pair.sameStart)
            }
            let diff = try await StereoPixelError.measure(pair.first.image, pair.second.image)
            #expect((diff.peak == 0) == pair.sameStart)
            let times = PictureRequests(
                first: .init(requested: pair.first.requested, index: 58, image: pair.first.image),
                second: .init(requested: pair.second.requested, index: 58, image: pair.first.image))
            #expect(times.sameStart && !times.bothMatched)
            #expect(times.first.shift == 13 && times.second.shift == -5)
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func cancellationWhileWaitingReleasesTheReader() async throws {
        guard #available(macOS 26, *) else { return }
        let example = try await FrameInputExample.open(ScopedFile(movie))
        let pool = MovieReaderPool(capacity: 1)
        for comparison in PictureRequests.Comparison.allCases {
            let pending = try await pool.read {
                let task = Task {
                    try await PictureRequests.read(example, tolerance: .standard, comparison: comparison, pool: pool)
                }
                defer { task.cancel() }
                let deadline = ContinuousClock.now + .seconds(10)
                for expected in [1, 0] {
                    if expected == 0 { task.cancel() }
                    while await pool.queued != expected {
                        try #require(ContinuousClock.now < deadline)
                        try await Task.sleep(for: .milliseconds(2))
                    }
                }
                return task
            }
            // Release the only slot before joining the cancelled operation.
            await #expect(throws: CancellationError.self) { try await pending.value }
            let retry = try await PictureRequests.read(example, tolerance: .zero, comparison: comparison, pool: pool)
            #expect(retry.bothMatched)
        }
    }

    @Test func evenAByteIdenticalReplacementRequiresReopening() async throws {
        guard #available(macOS 26, *) else { return }
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".mov")
        defer { try? FileManager.default.removeItem(at: temp) }
        try FileManager.default.copyItem(at: movie, to: temp)
        let example = try await FrameInputExample.open(ScopedFile(temp))
        try Data(contentsOf: movie).write(to: temp, options: .atomic)
        for mode in PictureRequests.Comparison.allCases {
            await #expect(throws: StereoMovieFrame.Problem.changed) {
                try await PictureRequests.read(example, tolerance: .standard, comparison: mode)
            }
        }
    }
}
