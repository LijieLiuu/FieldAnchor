import Dispatch
import Foundation
import simd

// Exercise the production timeline on artificial data. Real capture, file I/O,
// replay preparation and drawing are outside the timed sections.
private typealias Frame = SpatialTake.Frame
private typealias Column = (String, any CustomStringConvertible)
private let outcomes: [TrackingDecision] = [
    .acquired, .corrected, .reacquired, .yawRejected, .turnConfirmed, .missed, .removed, .ignored, .outlier,
]

private func fail(_ reason: String) -> Never {
    FileHandle.standardError.write(Data("Pose timing check failed: \(reason)\n".utf8))
    exit(1)
}

private struct Generator {
    var state: UInt64 = 0xcefe_1965_1614_773b
    mutating func pick(_ count: Int) -> Int {
        state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
        return Int(state >> 20) % count
    }
}

// The ARKit schema exercises signed sensor time and missing references.
// The poses here come entirely from this generator.
private func generated(_ count: Int, _ variant: Int, _ rng: inout Generator) throws -> SpatialTake {
    let dual = variant % 4 != 0
    let timing: SpatialTake.Timing? = dual ? (variant.isMultiple(of: 2) ? .aligned : .provider) : nil
    let kinds = TrackedObjectKind.allCases
    let kind = kinds[variant % kinds.count]
    let presets = StabilizerPreset.allCases
    var settings = presets[(variant / 4) % presets.count].parameters
    settings.turnModel = [TurnModel?.none, .sustained, .adaptive][(variant / 2) % 3]
    settings.temporaryLossDuration = [0.1, 0.75, 2.0][(variant / 5) % 3]
    settings.fullOrientation = variant.isMultiple(of: 7)
    let offsets = [-2_000_000, -40_001, -1, 0, 75_000, 150_000]
    let gaps = [1, 2, 10, 100, 1_000, 16_666, 33_333, 100_000, 100_001, 250_000, 250_001, 750_000, 750_001]
    var source = offsets[(variant / 4) % offsets.count]
    var delivery = 0
    var frames = [Frame]()
    for i in 0..<count {
        var event: SpatialTake.Event = .pose
        if i > 0 {
            let dt = count > 1_000 ? rng.pick(13_700) + 1 : gaps[rng.pick(gaps.count)]
            // Reserve a delivery tick for every remaining frame.
            delivery = min(SpatialTake.maximumDurationUs - (count - 1 - i), delivery + dt)
            if variant.isMultiple(of: 3) && i == count - 1 && count > 2 { delivery = SpatialTake.maximumDurationUs }
            if i == count - 1 && dual {
                event = .end
            } else if i == count - 2 && variant.isMultiple(of: 3) {
                event = .removed
            } else if rng.pick(8) == 0 {
                event = .unavailable
            }
            let mayTie = event == .removed || (event == .unavailable && frames.last?.event == .pose)
            let tie = mayTie && delivery - source <= 2_000_000 && rng.pick(2) == 0
            if !tie { source = min(delivery + 150_000, max(source + 1, delivery + rng.pick(300_001) - 150_000)) }
        }
        let yaw = i % 71 == 18 ? Float.pi : Float(i % 71) * 0.006
        let shift: Float = i % 17 == 7 ? 0.65 : 0
        let pose = SpatialTake.Pose(
            position: [0.035 * sin(Float(i) / 22) + shift, 0, 0.01 * cos(Float(i) / 7)],
            rotation: simd_quatf(angle: yaw, axis: [0, 1, 0]).vector)
        frames.append(
            Frame(
                timeUs: delivery, event: event, observation: event == .pose ? pose : nil,
                reference: nil, sensorTimeUs: dual && event != .end ? source : nil))
    }
    return try SpatialTake(
        source: .arkit, kind: kind, center: [0, 0.081, 0], extent: [0.08, 0.162, 0.012],
        parameters: settings, frames: frames, timing: timing)
}

private func sustainedTurn() throws -> SpatialTake {
    var frames = [Frame]()
    for i in 0..<40 {
        let q = simd_quatf(angle: i < 4 ? 0 : Float.pi, axis: [0, 1, 0])
        let pose = SpatialTake.Pose(position: .zero, rotation: q.vector)
        frames.append(
            Frame(
                timeUs: i * 20_000, event: .pose, observation: pose, reference: nil, sensorTimeUs: i * 20_000 - 40_000
            ))
    }
    frames.append(
        Frame(timeUs: 800_000, event: .unavailable, observation: nil, reference: nil, sensorTimeUs: 740_000))
    frames.append(Frame(timeUs: 3_000_000, event: .end, observation: nil, reference: nil))
    return try SpatialTake(
        source: .arkit, kind: .box, center: [0, 0.081, 0], extent: [0.08, 0.162, 0.012],
        parameters: .defaults, frames: frames, timing: .provider)
}

private struct Audit {
    var traces = 0, events = 0, reads = 0, starts = 0, ties = 0, future = 0, negative = 0
    var decisions: [TrackingDecision: Int] = [:]
    var checksum: UInt64 = 0
    var columns: [Column] {
        guard outcomes.allSatisfy({ decisions[$0, default: 0] > 0 }), decisions.count == outcomes.count,
            decisions.values.reduce(0, +) == events, ties > 0, future > 0, negative > 0
        else { fail("missing coverage") }
        return [
            ("traces", traces), ("events", events), ("ticks", reads), ("openings", starts),
            ("tiedSources", ties), ("futureReads", future), ("preZeroReads", negative), ("auditChecksum", checksum),
        ] + outcomes.map { ($0.rawValue, decisions[$0]!) }
    }

    // A fresh chronological filter supplies the pose. Track accepted positions
    // from its event decisions independently of replay's checkpoint lookup.
    mutating func verify(_ take: SpatialTake, _ rng: inout Generator, retune: StabilizerParameters? = nil) {
        traces += 1
        let frames = take.frames
        let end = frames.last!.timeUs
        let original = PreparedReplay(take)
        let replay = retune.map { PreparedReplay(retuning: original, parameters: $0) } ?? original
        let timeline = PoseTimeline(title: "Audit", replay: replay, time: 0)
        let settings = retune ?? take.parameters
        let loss = Int((settings.temporaryLossDuration * 1e6).rounded())
        guard Double(loss) / 1e6 == settings.temporaryLossDuration else { fail("loss duration off tick grid") }
        let id = UUID()
        var filter = TrackingStabilizer(parameters: settings)
        var last: Int?
        var biggest: Int?
        var rejected: Int?
        var latest: Int?
        var longest = 0
        var expected = [TrackingDecision]()
        func source(_ i: Int) -> Int { frames[i].sensorTimeUs ?? frames[i].timeUs }
        func check(_ ok: Bool, _ index: Int, _ label: String, line: Int = #line) {
            if !ok { fail("trace \(traces), event \(index), \(label), line \(line)") }
        }

        for (i, frame) in frames.enumerated() {
            events += 1
            let stamp = Double(source(i)) / 1e6
            let decision: TrackingDecision
            switch frame.event {
            case .pose:
                let report = RawTrackedObservation(
                    kind: take.kind, observationID: id, timestamp: stamp,
                    rawWorldTransform: frame.observation!.matrix, rawBoundingBoxCenter: take.center,
                    rawBoundingBoxExtent: take.extent, isCurrentlyDetected: true)
                decision = filter.ingest(report, receivedAt: Double(frame.timeUs) / 1e6)
            case .unavailable: decision = filter.miss(at: stamp)
            case .removed: decision = filter.remove(id: id, at: stamp)
            case .end: decision = .ignored
            }
            decisions[decision, default: 0] += 1
            expected.append(decision)
            if frame.event != .end {
                latest = i
                if i > 0 && source(i - 1) == source(i) { ties += 1 }
            }
            if rejected == nil && (decision == .outlier || decision == .yawRejected) { rejected = i }
            let accepted =
                switch decision {
                case .acquired, .reacquired, .corrected, .yawRejected, .turnConfirmed: true
                case .outlier, .ignored, .missed, .removed: false
                }
            check(replay.acceptedPosition(at: i) == accepted, i, "acceptance")
            if accepted, let prior = last {
                let span = source(i) - source(prior)
                let step = timeline.step(at: i)
                check(step?.source == span && step?.event == frame.timeUs - frames[prior].timeUs, i, "step")
                if span > longest {
                    longest = span
                    biggest = i
                }
            } else {
                check(timeline.step(at: i) == nil, i, "no step")
            }
            if accepted { last = i }
            // Every valid take begins with a pose. Terminal markers are not reports.
            guard let last, let latest else { fail("first pose rejected") }
            let left = timeline.cursor(event: i, before: true)
            check(left.focus == i && left.tick == max(0, frame.timeUs - 1), i, "left limit")
            check(timeline.cursor(event: i) == .init(tick: frame.timeUs, focus: i), i, "event")
            let next = i + 1 < frames.count ? frames[i + 1].timeUs : end + 1
            let reported = source(last)
            let expiry = reported + loss
            let ticks = Set([
                frame.timeUs, frame.timeUs + 1, next - 1, frame.timeUs + rng.pick(next - frame.timeUs),
                reported - 1, reported, reported + 1, reported + 100_000, reported + 250_000, reported + 750_000,
                expiry - 1, expiry, expiry + 1,
            ])
            // Stable order matters for both the checksum and the focus sequence.
            checksum = checksum &* 31 &+ UInt64(outcomes.firstIndex(of: decision)! + 1)
            for t in ticks.sorted() where t >= frame.timeUs && t < next {
                let reading = timeline.read(.init(tick: t, focus: rng.pick(2) == 0 ? Int.min : Int.max))
                let pose = filter.sample(at: Double(max(t, reported)) / 1e6)
                let shown = pose.trackingState == .tracked || (pose.trackingState == .temporarilyLost && t < expiry)
                reads += 1
                if reported > t { future += 1 }
                if reported < 0 { negative += 1 }
                let active = reading.frame
                check(reading.tick == t && active.time == Double(t) / 1e6 && active.index == i, i, "boundary")
                check(
                    active.decision == decision && reading.latest?.index == latest && reading.accepted?.index == last,
                    i, "selection")
                check(
                    reading.atEndMarker == (frame.event == .end) && reading.latest?.event == frames[latest], i,
                    "marker")
                check(
                    reading.latest?.decision == expected[latest] && reading.accepted?.decision == expected[last], i,
                    "decisions")
                check(reading.accepted?.source == reported && reading.accepted?.event == frames[last], i, "source")
                check(active.state.lastSeenTimestamp == Double(reported) / 1e6, i, "timestamp")
                check(active.state.trackingState == pose.trackingState && reading.visible == shown, i, "visibility")
                check(active.state.displayWorldTransform == pose.displayWorldTransform, i, "display pose")
                check(active.state.rawWorldTransform == pose.rawWorldTransform, i, "raw pose")
                check(
                    reading.signedAge == t - reported && reading.age == (shown ? max(0, t - reported) : nil), i, "age"
                )
                check(reading.sinceArrival == (take.timing == nil ? nil : t - frames[last].timeUs), i, "arrival")
                checksum = checksum &* 1_000_003 &+ UInt64(t) &+ UInt64(last) &+ UInt64(reading.age ?? 0)
            }
        }
        check(timeline.firstRejection == rejected && timeline.largestInterval == biggest, -1, "bookmarks")
        check(timeline.step(at: Int.min) == nil && timeline.step(at: Int.max) == nil, -1, "invalid step")
        check(
            timeline.cursor(event: Int.min, before: true).tick == 0 && timeline.cursor(event: Int.max).tick == end,
            -1, "clamp")
        for tick in [Int.min, Int.max] {
            check(timeline.read(.init(tick: tick, focus: 0)).tick == (tick > 0 ? end : 0), -1, "read clamp")
        }
        func opening(_ time: Double, at tick: Int) {
            let focus = frames.firstIndex { $0.timeUs >= tick }!
            let start = PoseTimeline(title: "", replay: replay, time: time).opening
            check(start == .init(tick: tick, focus: focus), focus, "opening")
            starts += 1
        }
        for time in [Double.greatestFiniteMagnitude, -Double.greatestFiniteMagnitude, .infinity, -.infinity, .nan] {
            opening(time, at: time.isFinite && time > 0 ? end : 0)
        }
        for index in [0, 1, frames.count / 2, frames.count - 1] {
            let frame = frames[index]
            opening(frame.seconds.nextDown, at: max(0, frame.timeUs - 1))
            opening(frame.seconds, at: frame.timeUs)
            opening(frame.seconds.nextUp, at: frame.timeUs)
        }
    }
}

// Separate calls keep each allocation and actual timeline query in the timed loop.
@inline(never) private func open(_ replay: PreparedReplay, _ time: Double) -> PoseTimeline {
    PoseTimeline(title: "Maximum", replay: replay, time: time)
}

@inline(never) private func inspect(_ timeline: PoseTimeline, _ cursor: PoseTimeline.Cursor) -> Int {
    let reading = timeline.read(cursor)
    return (reading.age ?? -1) &+ (reading.accepted?.index ?? -1) &+ (reading.latest?.source ?? -1)
        &+ Int(reading.frame.state.displayWorldTransform.translation.x.bitPattern) &+ (reading.visible ? 1 : 0)
}

private func benchmark() throws -> [Column] {
    // Dedicated stream keeps the timed workload stable when the audit grows.
    var rng = Generator(state: 0x9fcb_12e9_2a6c_4323)
    let take = try generated(SpatialTake.maximumFrameCount, 33, &rng)
    guard take.frames.last?.timeUs == SpatialTake.maximumDurationUs else { fail("short timing fixture") }
    let replay = PreparedReplay(take)
    let timeline = open(replay, 0)
    let warmups = 3
    let batches = 31
    let opens = 16
    let reads = 16_384
    let cursors = (0..<reads).map { _ in
        PoseTimeline.Cursor(tick: rng.pick(take.frames.last!.timeUs + 1), focus: 0)
    }
    var snapshots = [Double]()
    var queries = [Double]()
    var checksum = 0
    for batch in 0..<(warmups + batches) {
        let start = DispatchTime.now().uptimeNanoseconds
        for j in 0..<opens {
            let snapshot = open(replay, Double(cursors[batch * opens + j].tick) / 1e6)
            checksum &+= (snapshot.firstRejection ?? 0) &+ (snapshot.largestInterval ?? 0) &+ snapshot.opening.focus
            checksum &+= inspect(snapshot, snapshot.opening)
        }
        let middle = DispatchTime.now().uptimeNanoseconds
        for cursor in cursors { checksum &+= inspect(timeline, cursor) }
        let finish = DispatchTime.now().uptimeNanoseconds
        if batch >= warmups {
            snapshots.append(Double(middle - start) / Double(opens) / 1_000)
            queries.append(Double(finish - middle) / Double(reads))
        }
    }
    // Nearest-rank percentiles of per-operation batch means, not individual calls.
    snapshots.sort()
    queries.sort()
    let median = (batches - 1) / 2
    let p95 = Int(ceil(0.95 * Double(batches))) - 1
    return [
        ("openReadMedianUs", snapshots[median]), ("openReadP95Us", snapshots[p95]),
        ("readMedianNs", queries[median]), ("readP95Ns", queries[p95]),
        ("benchEvents", take.frames.count), ("benchSeconds", take.duration), ("warmups", warmups),
        ("batches", batches), ("opensPerBatch", opens), ("readsPerBatch", reads), ("benchChecksum", checksum),
    ]
}

@main private enum PoseTimingCheck {
    static func main() throws {
        // Queries must never affect the distribution of subsequent input tracks.
        var audit = Audit()
        var fixtures = Generator()
        var rng = Generator(state: 0x21f2_ae72_3606_fbca)
        for scenario in TrackingScenario.allCases {
            for rate in [5, 30, 89, 120] { audit.verify(try scenario.makeTake(hz: rate), &rng) }
        }
        for variant in 0..<192 {
            let count = variant < 12 ? variant % 4 + 2 : 20 + fixtures.pick(260)
            audit.verify(try generated(count, variant, &fixtures), &rng)
        }
        for variant in [0, 18, 23, 33] {
            audit.verify(try generated(SpatialTake.maximumFrameCount, variant, &fixtures), &rng)
        }
        let turn = try sustainedTurn()
        audit.verify(turn, &rng)
        for var settings in [turn.parameters, StabilizerPreset.responsive.parameters] {
            settings.predictionLeadTime = 0.035
            settings.maxPredictionStepMeters = 0.03
            audit.verify(turn, &rng, retune: settings)
        }
        let adaptive = StabilizerParameters(fullOrientation: true, turnModel: .adaptive, temporaryLossDuration: 0.1)
        audit.verify(turn, &rng, retune: adaptive)
        let checks = audit.columns
        let row = try benchmark() + checks
        print(row.map { $0.0 }.joined(separator: ","))
        print(row.map { $0.1.description }.joined(separator: ","))
    }
}
