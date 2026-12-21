import Foundation
import simd

// Audit motion of an attached point on the author's pose grid. No decoding,
// display timing, inertial ground truth or physical device measurements.
private typealias Change = PreparedReplay.CenterChange
private typealias Point = SIMD3<Float>
private func seconds(_ tick: Int) -> Double { Double(tick) / 1e6 }
private func fail(_ reason: String) -> Never {
    FileHandle.standardError.write(Data("Frame motion check failed: \(reason)\n".utf8))
    exit(1)
}

// A forward-only oracle. A value copy at picture start can never ingest a later report.
private struct Stream {
    let take: SpatialTake
    var filter: TrackingStabilizer
    let id = UUID()
    var next = 0, reports = 0, removals = 0
    var decision = TrackingDecision.ignored

    mutating func advance(to tick: Int) {
        while next < take.frames.count, take.frames[next].timeUs <= tick {
            let frame = take.frames[next]
            next += 1
            if frame.event != .end { reports += 1 }
            let stamp = seconds(frame.sensorTimeUs ?? frame.timeUs)
            switch frame.event {
            case .pose:
                let pose = RawTrackedObservation(
                    kind: take.kind, observationID: id, timestamp: stamp,
                    rawWorldTransform: frame.observation!.matrix, rawBoundingBoxCenter: take.center,
                    rawBoundingBoxExtent: take.extent, isCurrentlyDetected: true)
                decision = filter.ingest(pose, receivedAt: seconds(frame.timeUs))
            case .removed:
                removals += 1
                decision = filter.remove(id: id, at: stamp)
            case .unavailable: decision = filter.miss(at: stamp)
            case .end: decision = .ignored
            }
        }
    }

    func sample(_ tick: Int) -> StabilizedTrackedState {
        filter.sample(at: max(seconds(tick), filter.lastSourceTime ?? seconds(tick)))
    }
}

private func matches(_ a: StabilizedTrackedState, _ b: StabilizedTrackedState) -> Bool {
    a.timestamp == b.timestamp && a.lastSeenTimestamp == b.lastSeenTimestamp && a.trackingState == b.trackingState
        && a.rawTimestamp == b.rawTimestamp && a.displayWorldTransform == b.displayWorldTransform
        && a.rawWorldTransform == b.rawWorldTransform
}

private struct Study {
    let name: String
    let rate: String
    let replay: PreparedReplay
    var checks = 0, reports = 0, empty = 0, multiple = 0, netVisible = 0, emptyVisible = 0
    var both = 0, opposing = 0, reduced = 0, belowBoth = 0, halved = 0
    var maxResidual = 0.0
    var net = [Float](), prediction = [Float](), input = [Float]()
    var plant = [String]()

    // Compute visibility independently on integer microseconds. All fixtures
    // use Balanced's exact 750 ms expiry, including the zero-opacity final tick.
    private func center(_ pose: StabilizedTrackedState, _ tick: Int) -> Point? {
        guard let seen = pose.lastSeenTimestamp else { return nil }
        let expiry = Int((seen * 1e6).rounded()) + 750_000
        guard pose.trackingState == .tracked || (pose.trackingState == .temporarilyLost && tick < expiry)
        else { return nil }
        let p = pose.displayWorldTransform * SIMD4<Float>(replay.take.center, 1)
        return Point(p.x, p.y, p.z)
    }

    private mutating func verify(_ first: Int, _ tick: Int, _ frozen: Stream, _ live: Stream) -> Change {
        func check(_ ok: Bool, _ label: String) {
            if !ok { fail("\(name) \(rate) Hz [\(first), \(tick)] \(label)") }
        }
        checks += 1
        guard let c = replay.centerChange(from: seconds(first), to: seconds(tick)) else { fail("missing interval") }
        check(c.start.index == frozen.next - 1 && c.end.index == live.next - 1, "delivery boundary")
        check(c.start.decision == frozen.decision && c.end.decision == live.decision, "decisions")
        check(c.start.time == seconds(first) && c.end.time == seconds(tick), "timestamp")
        check(c.events == live.reports - frozen.reports && c.removed == (live.removals != frozen.removals), "events")
        let start = frozen.sample(first)
        let forecast = frozen.sample(tick)
        let end = live.sample(tick)
        check(matches(c.start.state, start) && matches(c.forecast, forecast) && matches(c.end.state, end), "states")
        let x = center(start, first)
        let y = center(forecast, tick)
        let z = center(end, tick)
        let total = x.flatMap { a in z.map { $0 - a } }
        check(c.total == total && c.totalMM == total.map { simd_length($0) * 1_000 }, "net")
        if let x, let y, let z, !c.removed {
            check(c.prediction == y - x && c.updates == z - y, "signed vectors")
            check(
                c.predictionMM == simd_length(y - x) * 1_000 && c.updatesMM == simd_length(z - y) * 1_000, "lengths")
            if c.events == 0 { check(c.updates == .zero && c.prediction == c.total, "update without reports") }
            let residual = SIMD3<Double>(c.prediction!) + SIMD3<Double>(c.updates!) - SIMD3<Double>(c.total!)
            let mm = simd_length(residual) * 1_000
            check(mm <= 0.002, "closure")
            maxResidual = max(maxResidual, mm)
        } else {
            check(
                c.prediction == nil && c.updates == nil && c.predictionMM == nil && c.updatesMM == nil, "hidden split"
            )
        }
        return c
    }

    // Only final legal ticks enter the distribution. Count each picture once,
    // and use the same denominator for all three lengths.
    private mutating func score(_ c: Change) {
        reports += c.events
        if c.events == 0 { empty += 1 }
        if c.events > 1 { multiple += 1 }
        if c.total != nil { netVisible += 1 }
        guard let n = c.totalMM, let p = c.predictionMM, let u = c.updatesMM else { return }
        net.append(n)
        prediction.append(p)
        input.append(u)
        if c.events == 0 { emptyVisible += 1 }
        guard min(p, u) >= 1 else { return }
        both += 1
        guard simd_dot(c.prediction!, c.updates!) < 0 else { return }
        opposing += 1
        if n < p { reduced += 1 }
        if n < min(p, u) { belowBoth += 1 }
        if n <= (p + u) / 2 { halved += 1 }
    }

    mutating func run() -> String {
        let take = replay.take
        let frames = take.frames
        let end = frames.last!.timeUs
        guard replay.parameters.temporaryLossDuration == 0.75, MovieFrameTime.fps == 30,
            MovieFrameTime.timeScale == 60_000
        else { fail("unexpected timing configuration") }
        // Independent integer rounding: end to 60 kHz, picture starts to µs.
        let lastPTS = (end * 60_000 + 500_000) / 1_000_000
        let pictures = (lastPTS + 1_999) / 2_000
        func start(_ i: Int) -> Int { (i * 1_000_000 + 15) / 30 }
        var live = Stream(take: take, filter: TrackingStabilizer(parameters: replay.parameters))
        for i in 0..<pictures {
            let first = start(i)
            let last = i + 1 == pictures ? end : start(i + 1) - 1
            live.advance(to: first)
            let frozen = live
            var ticks: Set<Int> = [first, last]
            for frame in frames[live.next...] {
                if frame.timeUs > last { break }
                if frame.event != .end { ticks.formUnion([frame.timeUs - 1, frame.timeUs]) }
            }
            for tick in ticks.sorted() {
                let timing = MovieFrameTime(at: seconds(tick), duration: take.duration)
                guard timing.index == i, timing.count == pictures, timing.poseSampleTime == seconds(first)
                else { fail("\(name) picture ownership at \(tick)") }
                live.advance(to: tick)
                let change = verify(first, tick, frozen, live)
                if tick == last { score(change) }
                if name == "fr1_plant", tick == 11_462_499 || tick == 11_462_500 {
                    guard let p = change.predictionMM, let u = change.updatesMM, let n = change.totalMM else {
                        fail("Plant")
                    }
                    plant += [String(change.events), String(p), String(u), String(n)]
                }
            }
        }
        guard live.next == frames.count, !net.isEmpty, name != "fr1_plant" || plant.count == 8 else {
            fail("incomplete \(name)")
        }
        let model = replay.parameters.turnModel?.rawValue ?? (take.kind == .phone ? "standard" : "upright")
        let counts = [
            pictures, checks, live.reports, reports, empty, multiple, netVisible, net.count, emptyVisible,
            both, opposing, reduced, belowBoth, halved,
        ].map(String.init)
        let stats = [net, prediction, input].flatMap { values -> [String] in
            let sorted = values.sorted()
            return [50, 95, 100].map { String(sorted[($0 * sorted.count - 1) / 100]) }
        }
        let example = plant.isEmpty ? Array(repeating: "", count: 8) : plant
        return ([name, rate, model] + counts + [String(maxResidual)] + stats + example).joined(separator: ",")
    }
}

// Hidden forecast and removal are distinct reasons to suppress a split.
// These controls include a final .end marker, absent from the measured takes.
private func controls() throws {
    let pose = SpatialTake.Pose(position: .zero, rotation: [0, 0, 0, 1])
    for remove in [false, true] {
        var frames = [
            SpatialTake.Frame(
                timeUs: 0, event: .pose, observation: pose, reference: nil,
                sensorTimeUs: remove ? nil : -740_000)
        ]
        if remove { frames.append(.init(timeUs: 10_000, event: .removed, observation: nil, reference: nil)) }
        frames.append(
            .init(
                timeUs: 20_000, event: .pose, observation: pose, reference: nil, sensorTimeUs: remove ? nil : 15_000))
        frames.append(.init(timeUs: 60_000, event: .end, observation: nil, reference: nil))
        let take = try SpatialTake(
            source: .arkit, kind: .phone, center: [0, 0.081, 0], extent: [0.08, 0.162, 0.012],
            parameters: .defaults, frames: frames, timing: remove ? nil : .provider)
        var study = Study(name: "control", rate: "", replay: PreparedReplay(take))
        _ = study.run()
        guard study.netVisible == 2, study.net.count == 1, study.emptyVisible == 1,
            study.reports == frames.count - 2
        else { fail("terminal, removal or expiry control") }
    }
}

@main private enum FrameMotionCheck {
    static func main() {
        do { try run() } catch { fail("could not read a valid take: \(error.localizedDescription)") }
    }

    static func run() throws {
        try controls()
        var rows = [String]()
        for scenario in TrackingScenario.allCases {
            for hz in [30, 60, 100] {
                let take = try scenario.makeTake(hz: hz, parameters: .defaults)
                var study = Study(name: scenario.rawValue, rate: String(hz), replay: PreparedReplay(take))
                rows.append(study.run())
            }
        }
        if let path = CommandLine.arguments.dropFirst().first {
            let folder = URL(fileURLWithPath: path, isDirectory: true)
            // Structural checks on mocap.sh's unperturbed lag4 exports. Never
            // pass the reference into a tracking filter or write out its poses.
            for (name, count) in [
                ("xyz", 2996), ("rpy", 2738), ("desk", 2331), ("desk2", 2424), ("360", 2866), ("plant", 4120),
            ] {
                let url = folder.appendingPathComponent("TUM-fr1-\(name)-lag4.json")
                let take = try SpatialTake.decode(Data(contentsOf: url))
                let frames = take.frames
                guard take.timing == .simulated, take.kind == .phone, take.parameters == .defaults,
                    frames.count == count, frames.allSatisfy({ $0.event == .pose }),
                    frames.prefix(4).allSatisfy({ $0.sensorSeconds < 0 }),
                    zip(frames, frames.dropFirst(4)).allSatisfy({
                        $0.timeUs == $1.sensorTimeUs && $0.reference == $1.observation
                    })
                else { fail("expected lag4 export for \(name)") }
                for model in [TurnModel?.none, .adaptive] {
                    var settings = StabilizerParameters.defaults
                    settings.turnModel = model
                    var study = Study(
                        name: "fr1_\(name)", rate: "recorded", replay: PreparedReplay(take, parameters: settings))
                    rows.append(study.run())
                }
            }
        }
        let metrics = ["net", "prediction", "input"].flatMap { term in
            ["p50", "p95", "max"].map { "\(term)_\($0)_mm" }
        }
        let plant = ["11462499", "11462500"].flatMap { tick in
            ["events", "prediction_mm", "input_mm", "net_mm"].map { "plant_\(tick)_\($0)" }
        }
        let labels = [
            "take", "input_hz", "model", "pictures", "checked_ticks", "reports", "after_start_reports",
            "no_report", "multi_report", "net_visible", "split_visible", "no_report_split", "both_ge_1mm", "opposing",
            "net_lt_prediction", "net_lt_both", "net_le_half_sum", "max_closure_mm",
        ]
        print((labels + metrics + plant).joined(separator: ","))
        for row in rows { print(row) }
    }
}
