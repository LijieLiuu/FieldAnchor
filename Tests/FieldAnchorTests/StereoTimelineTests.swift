import CoreGraphics
import Foundation
import Testing
@testable import FieldAnchor

@Suite("Stereo review cues")
struct StereoTimelineTests {
    private struct Fixture {
        let image: CGImage
        let replay: PreparedReplay
        init() throws {
            let context = try #require(CGContext(data: nil, width: 640, height: 360, bitsPerComponent: 8,
                                                 bytesPerRow: 640, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0))
            image = try #require(context.makeImage())
            replay = try PreparedReplay(TrackingScenario.hiddenStop.makeTake())
        }

        func row(_ index: Int = 0, _ dx: Double = 8, dy: Double = 0,
                 agreeing: Int = 10, other: Int = 0, rejected: Int = 0) -> StereoFrameSummary {
            let matches = (0..<(agreeing + other)).map { i -> StereoInspection.Match in
                let point = CGPoint(x: 150 + 20 * CGFloat(i), y: 110)
                let shift = i < agreeing ? dx : 8
                let vertical = i < agreeing ? dy : -dy
                return .init(leftPoint: point, rightPoint: CGPoint(x: point.x - shift, y: point.y - vertical))
            }
            let pair = StereoInspection(left: image, right: image,
                coverage: .init(matches: matches, unmatched: Array(repeating: .zero, count: rejected)),
                focalPixels: 628, baselineMeters: 0.012, adjustment: 0.02)
            return StereoFrameSummary(index: index, pair: pair,
                pose: replay.sample(at: MovieFrameTime.poseTime(for: index)), parameters: replay.parameters)
        }
    }

    @Test func noTexturesFailedSearchAndWeakSupportAreDistinct() throws {
        let f = try Fixture()
        let blank = f.row(agreeing: 0)
        let unmatched = f.row(agreeing: 0, rejected: 9)
        #expect(blank.finding == .texture && blank.matchFraction == nil)
        #expect(unmatched.finding == .unmatched && unmatched.matchFraction == 0)
        #expect(f.row(0, -4, agreeing: 7).finding == .sparse)
        #expect(f.row(0, -4, agreeing: 8, rejected: 8).matchFraction == 0.5)
        #expect(f.row(0, -4, agreeing: 8, rejected: 15).finding == .reversed)
    }

    @Test func quorumIsCeilingAndPositiveAndNegativeVerticalVotesDoNotAdd() throws {
        let f = try Fixture()
        #expect(f.row(dy: 2, agreeing: 4, other: 4).finding == nil)
        #expect(f.row(dy: 2, agreeing: 5, other: 3).finding == .vertical)
        #expect(f.row(dy: -2, agreeing: 6, other: 4).finding == .vertical)
        #expect(f.row(dy: 1).finding == nil)
        #expect(f.row(0, -1).finding == .coincident)
        #expect(f.row(0, -2, agreeing: 5, other: 4).finding == nil)
        #expect(f.row(0, -2, agreeing: 6, other: 4).finding == .reversed)
        #expect(f.row(0, 13).finding == nil)
        #expect(f.row(0, 14).finding == .near)
        #expect(f.row(0, -4, dy: 2).finding == .reversed)
    }

    @Test func consecutiveWeakRowsCoalesceButDirectionChangesDoNot() throws {
        let f = try Fixture()
        let rows = [f.row(0), f.row(1, agreeing: 0), f.row(2, agreeing: 0, rejected: 3),
                    f.row(3, agreeing: 3), f.row(4, dy: 2), f.row(5, dy: 3),
                    f.row(6, dy: -2), f.row(7), f.row(8, dy: -2), f.row(9, -9)]
        let timeline = try StereoTimeline(rows, count: 10)
        #expect(timeline.reviewStarts == [1, 4, 6, 8, 9])
        #expect(timeline.directionalIndices == [4, 5, 6, 8, 9])
        #expect(timeline.sparseIndices == [1, 2, 3])
        #expect(timeline.nextReview(after: 4) == 6)
        #expect(timeline.nextReview(after: 9) == 1)
        #expect(timeline.largestShift == 9)
        #expect(timeline.moments.first(where: { $0.label == "Lowest match rate" })?.index == 2)
        #expect(timeline.moments.first(where: { $0.label == "Largest vertical offset" })?.index == 5)
        #expect(Set(timeline.moments.map(\.id)).count == timeline.moments.count)
    }

    @Test func cellCentersRoundTripAndShortLastFramesRemainSelectable() throws {
        let f = try Fixture()
        let t = try StereoTimeline((0..<13).map { f.row($0) }, count: 13)
        #expect(t.nextReview(after: 6) == nil)
        #expect(t.index(at: .nan) == 0 && t.index(at: -.infinity) == 0)
        #expect(t.index(at: -1) == 0 && t.index(at: 1) == 12 && t.index(at: 2) == 12)
        for i in t.rows.indices {
            #expect(t.index(at: (Double(i) + 0.5) / 13) == i)
        }
        let one = try StereoTimeline([f.row()], count: 1)
        #expect(one.index(at: 1) == 0)
    }

    @Test func incompleteOutOfOrderAndDuplicateResultsAreRejected() throws {
        let f = try Fixture()
        for rows in [[], [f.row(0)], [f.row(1), f.row(0)], [f.row(0), f.row(0)], [f.row(0), f.row(2)]] {
            #expect(throws: StereoMovieFrame.Problem.frame) { try StereoTimeline(rows, count: 2) }
        }
        #expect(throws: StereoMovieFrame.Problem.frame) { try StereoTimeline([], count: 0) }
    }
}
