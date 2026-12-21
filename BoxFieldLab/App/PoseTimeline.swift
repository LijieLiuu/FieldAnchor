import Foundation

/// A sheet owns an immutable replay, never a player, file grant or live transport.
/// Event and source times are signed microseconds relative to the take's origin.
struct PoseTimeline: Identifiable, Sendable {
    let id = UUID()
    let title: String
    let replay: PreparedReplay
    let opening: Cursor
    let largestInterval: Int?
    let firstRejection: Int?
    private let lastAccepted: [Int?]

    /// Keep the selected event fixed when inspecting its left limit. An event
    /// immediately before it may be just one microsecond away.
    struct Cursor: Equatable, Sendable {
        let tick: Int
        let focus: Int
    }

    struct Report: Sendable {
        let index: Int
        let event: SpatialTake.Frame
        let decision: TrackingDecision
        var source: Int { event.sensorTimeUs ?? event.timeUs }
    }

    struct Reading: Sendable {
        let tick: Int
        let frame: ReplayFrame
        let visible: Bool
        let accepted: Report?
        let latest: Report?
        let atEndMarker: Bool

        // A future-dated accepted update has a signed offset. Prediction
        // starts at zero age until the app clock catches up with the stamp.
        var signedAge: Int? { accepted.map { tick - $0.source } }
        var age: Int? { visible ? signedAge.map { max(0, $0) } : nil }
        var sinceArrival: Int? {
            guard let accepted, accepted.event.sensorTimeUs != nil else { return nil }
            return tick - accepted.event.timeUs
        }
    }

    init(title: String, replay: PreparedReplay, time: Double) {
        self.title = title
        self.replay = replay
        let frames = replay.take.frames
        let bound = time.isFinite ? max(0, min(time, replay.duration)) : 0
        let tick = Int(ReplayTime.elapsedMicroseconds(bound))
        let index = replay.index(at: Double(tick) / 1_000_000)
        // Between updates, the next boundary is the one worth crossing.
        let focus = frames[index].timeUs == tick ? index : min(index + 1, frames.count - 1)
        opening = Cursor(tick: tick, focus: focus)

        // One bounded pass only on opening. A held raw pose can be an outlier.
        // Track the filter's accepted translation, even if it rejected the yaw.
        var latest: Int?
        var accepted: [Int?] = []
        var largest: Int?
        var longest = 0
        var rejection: Int?
        accepted.reserveCapacity(frames.count)
        for i in frames.indices {
            let decision = replay.checkpoints[i].decision
            if rejection == nil, decision == .outlier || decision == .yawRejected { rejection = i }
            if replay.acceptedPosition(at: i) {
                if let latest {
                    let interval = (frames[i].sensorTimeUs ?? frames[i].timeUs)
                        - (frames[latest].sensorTimeUs ?? frames[latest].timeUs)
                    if interval > longest {
                        longest = interval
                        largest = i
                    }
                }
                latest = i
            }
            accepted.append(latest)
        }
        lastAccepted = accepted
        largestInterval = largest
        firstRejection = rejection
    }

    var count: Int { replay.take.frames.count }

    func cursor(event: Int, before: Bool = false) -> Cursor {
        let index = min(count - 1, max(0, event))
        let tick = replay.take.frames[index].timeUs
        return Cursor(tick: before && tick > 0 ? tick - 1 : tick, focus: index)
    }

    func report(_ index: Int) -> Report {
        Report(index: index, event: replay.take.frames[index], decision: replay.checkpoints[index].decision)
    }

    /// Only the active checkpoint contributes to this reading. The event chosen
    /// for comparison can lie in the future and must never affect these values.
    func read(_ cursor: Cursor) -> Reading {
        let tick = min(max(0, cursor.tick), replay.take.frames[count - 1].timeUs)
        let frame = replay.sample(at: Double(tick) / 1_000_000)
        let marker = replay.take.frames[frame.index].event == .end
        let latest = marker ? frame.index - 1 : frame.index
        let opacity = frame.state.opacity(lossDuration: replay.parameters.temporaryLossDuration)
        return Reading(tick: tick, frame: frame, visible: opacity > 0,
                       accepted: lastAccepted[frame.index].map(report),
                       latest: latest >= 0 ? report(latest) : nil, atEndMarker: marker)
    }

    /// Consecutive *accepted* positions can span any number of loss messages.
    func step(at index: Int) -> (source: Int, event: Int)? {
        guard index > 0, index < count, lastAccepted[index] == index,
              let prior = lastAccepted[index - 1] else { return nil }
        let a = report(prior)
        let b = report(index)
        return (b.source - a.source, b.event.timeUs - a.event.timeUs)
    }
}
