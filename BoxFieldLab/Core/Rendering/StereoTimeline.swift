import Foundation

extension StereoFrameSummary {
    enum Finding: String, Sendable, CaseIterable {
        case texture = "No textured samples"
        case unmatched = "No mutual matches"
        case sparse = "Sparse evidence"
        case reversed = "Negative disparity"
        case coincident = "Near-zero disparity"
        case vertical = "Vertical shift"
        case near = "Beyond the window"

        var insufficient: Bool {
            switch self {
            case .texture, .unmatched, .sparse: true
            case .reversed, .coincident, .vertical, .near: false
            }
        }
    }

    /// A review cue for this rectified, parallel virtual rig. P95 alone can
    /// change because of one bad patch. Require eight mutual matches and
    /// agreement among at least 60% before flagging a directional defect.
    /// Keep lack of evidence distinct from evidence of a shift.
    var finding: Finding? {
        guard attemptedCount > 0 else { return .texture }
        guard matchedCount > 0 else { return .unmatched }
        guard matchedCount >= 8 else { return .sparse }
        let quorum = (3 * matchedCount + 4) / 5
        if nonpositiveCount >= quorum, let medianDisparity {
            return medianDisparity < -1 ? .reversed : .coincident
        }
        if max(positiveVerticalCount, negativeVerticalCount) >= quorum { return .vertical }
        if overWindowCount >= quorum { return .near }
        return nil
    }

    var matchFraction: Double? {
        attemptedCount == 0 ? nil : Double(matchedCount) / Double(attemptedCount)
    }
}

/// An ordered, bounded summary of a completed scan. No pixel buffers, track
/// handles, player seeks or mutable studio settings enter the timeline.
struct StereoTimeline: Sendable {
    struct Moment: Identifiable, Equatable, Sendable {
        let label: String
        let index: Int
        var id: String { label }
    }
    let rows: [StereoFrameSummary]
    let directionalIndices: [Int]
    let sparseIndices: [Int]
    let reviewStarts: [Int]
    let moments: [Moment]
    let largestShift: Double

    init(_ rows: [StereoFrameSummary], count: Int) throws {
        guard !rows.isEmpty, rows.count == count, rows.enumerated().allSatisfy({ $0.offset == $0.element.index })
        else { throw StereoMovieFrame.Problem.frame }
        self.rows = rows
        directionalIndices = rows.compactMap { $0.finding?.insufficient == false ? $0.index : nil }
        sparseIndices = rows.compactMap { $0.finding?.insufficient == true ? $0.index : nil }
        // Skip a consecutive run of weak evidence in one step. A change
        // in the direction of a fault is still worth a separate stop.
        var starts: [Int] = []
        for row in rows {
            guard let cue = row.finding else { continue }
            if row.index > 0, let prior = rows[row.index - 1].finding {
                if cue.insufficient && prior.insufficient { continue }
                if cue == prior {
                    guard cue == .vertical, let dy = row.medianVertical,
                          let previous = rows[row.index - 1].medianVertical, dy.sign != previous.sign
                    else { continue }
                }
            }
            starts.append(row.index)
        }
        reviewStarts = starts
        largestShift = max(1, rows.compactMap(\.medianDisparity).map(abs).max() ?? 0)
        var targets = [Moment]()
        func add(_ label: String, _ row: StereoFrameSummary?) {
            if let row { targets.append(Moment(label: label, index: row.index)) }
        }
        for finding in StereoFrameSummary.Finding.allCases {
            add(finding.rawValue, rows.first { $0.finding == finding })
        }
        add("Lowest match rate", rows.filter { $0.matchFraction != nil }.min {
            ($0.matchFraction ?? 1) < ($1.matchFraction ?? 1)
        })
        add("Largest vertical offset", rows.filter { $0.matchedCount >= 8 && $0.medianVertical != 0 }.max {
            abs($0.medianVertical ?? 0) < abs($1.medianVertical ?? 0)
        })
        add("First gap", rows.first { $0.trackingState == .temporarilyLost })
        add("Tracking lost", rows.first { $0.trackingState == .lost })
        add("Rejected report", rows.first { $0.decision == .outlier || $0.decision == .yawRejected })
        add("Reacquired", rows.first { $0.decision == .reacquired })
        moments = targets
    }

    /// The strip uses equal-width sample cells with the cursor at the center.
    /// The last image may last less than 1/30 s, so map by index, not duration.
    func index(at fraction: Double) -> Int {
        guard fraction.isFinite else { return 0 }
        return min(rows.count - 1, Int(min(1, max(0, fraction)) * Double(rows.count)))
    }

    func nextReview(after index: Int) -> Int? {
        reviewStarts.first { $0 > index } ?? reviewStarts.first
    }
}
