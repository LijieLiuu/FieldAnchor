import Foundation
import simd
import Synchronization

extension StabilizedTrackedState {
    var hasPose: Bool { trackingState == .tracked || trackingState == .temporarilyLost }

    func opacity(lossDuration: Double) -> Float {
        guard hasPose, let lastSeenTimestamp else { return 0 }
        guard trackingState == .temporarilyLost else { return 1 }
        let fraction = Float(min(1, max(0, timestamp - lastSeenTimestamp) / max(0.001, lossDuration)))
        return (1 - fraction) * (1 - fraction)
    }

    var correctionMM: Float? {
        guard hasPose else { return nil }
        return simd_distance(displayWorldTransform.translation, rawWorldTransform.translation) * 1000
    }

    /// Lever-arm effect at the analytic field's center. The raw and
    /// corrected anchors can coincide while their centers differ.
    var centerCorrectionMM: Float? {
        guard hasPose else { return nil }
        let raw = rawWorldTransform.transformPoint(rawBoundingBoxCenter)
        let display = displayWorldTransform.transformPoint(rawBoundingBoxCenter)
        return simd_distance(display, raw) * 1_000
    }

    var angleCorrectionDegrees: Float? {
        guard hasPose else { return nil }
        return radiansToDegrees(angularDistance(simd_quatf(rawWorldTransform).normalized,
                                               simd_quatf(displayWorldTransform).normalized))
    }

    var yawCorrectionDegrees: Float? {
        guard hasPose, let raw = rawWorldTransform.diagnosticYawRadians,
              let display = displayWorldTransform.diagnosticYawRadians else { return nil }
        return abs(radiansToDegrees(shortestAngleDifference(from: raw, to: display)))
    }
}

extension ReplayFrame {
    /// Registration at the analytic field's actual attachment point. Rotate
    /// the same local center by each pose before comparing world positions.
    func centerErrorMM(for pose: simd_float4x4) -> Float? {
        guard let reference, state.hasPose else { return nil }
        let center = state.rawBoundingBoxCenter
        return simd_distance(reference.transformPoint(center), pose.transformPoint(center)) * 1000
    }

    var centerErrorMM: Float? { centerErrorMM(for: state.displayWorldTransform) }
}

struct Statistics: Sendable {
    let count: Int
    let mean: Float?
    let rms: Float?
    let p95: Float?
    let peak: Float?

    init(_ samples: [Float]) {
        count = samples.count
        guard !samples.isEmpty else {
            mean = nil
            rms = nil
            p95 = nil
            peak = nil
            return
        }
        let values = samples.sorted()
        mean = values.reduce(0, +) / Float(count)
        rms = Float(sqrt(values.reduce(0.0) { $0 + Double($1) * Double($1) } / Double(count)))
        p95 = values[Int(ceil(0.95 * Double(count))) - 1]
        peak = values.last
    }
}

/// Each group reads immutable samples. Concurrent preparation is optional.
/// Small takes evaluate the same closures inline when their results are read.
private final class SummaryGroup<Result: Sendable>: Sendable {
    private let compute: @Sendable () -> Result
    private let prepared = Mutex<Result?>(nil)

    init(_ compute: @escaping @Sendable () -> Result) { self.compute = compute }

    func prepare() {
        let result = compute()
        prepared.withLock { $0 = result }
    }

    var result: Result { prepared.withLock { $0 } ?? compute() }
}

struct ReplayAnalysis: Sendable {
    struct Point: Sendable {
        let time: Double
        let state: TrackingLifecycleState
        let correction: Float?
        let centerCorrection: Float?
        let error: Float?
        let centerError: Float?
        let heldCenterError: Float?
        let angleError: Float?
        let angleCorrection: Float?
        let heldError: Float?
        let heldAngle: Float?
        let poseAgeMS: Float?

        /// The plot samples at 90 Hz. The inspector and timeline also need
        /// these same measurements between samples, at the exact playhead.
        init(_ frame: ReplayFrame, comparingWith replay: PreparedReplay? = nil) {
            time = frame.time
            state = frame.state.trackingState
            correction = frame.state.correctionMM
            centerCorrection = frame.state.centerCorrectionMM
            centerError = frame.centerErrorMM
            error = frame.positionErrorMM
            angleError = frame.angularErrorDegrees
            angleCorrection = frame.state.angleCorrectionDegrees
            poseAgeMS = frame.state.hasPose ? frame.age.map { Float($0 * 1000) } : nil
            // Zero-order hold sees every report, including rejected spikes.
            // A recording has no ground truth and a lost pose has no score.
            if let reference = frame.reference, let held = replay?.heldObservation(for: frame) {
                heldCenterError = frame.centerErrorMM(for: held)
                heldError = simd_distance(held.translation, reference.translation) * 1000
                heldAngle = radiansToDegrees(angularDistance(simd_quatf(held), simd_quatf(reference)))
            } else {
                heldCenterError = nil
                heldError = nil
                heldAngle = nil
            }
        }
    }

    enum Metric: String, CaseIterable {
        case error = "Position error"
        case centerError = "Center error"
        case angleError = "Angle error"
        case correction = "Position correction"
        case centerCorrection = "Center correction"
        case angleCorrection = "Angle correction"
        case age = "Pose age"

        var requiresReference: Bool { self == .error || self == .centerError || self == .angleError }
        var unit: String {
            switch self {
            case .angleError, .angleCorrection: "°"
            case .age: "ms"
            default: "mm"
            }
        }

        func value(_ point: Point) -> Float? {
            switch self {
            case .error: point.error
            case .centerError: point.centerError
            case .centerCorrection: point.centerCorrection
            case .angleError: point.angleError
            case .correction: point.correction
            case .angleCorrection: point.angleCorrection
            case .age: point.poseAgeMS
            }
        }

        func held(_ point: Point) -> Float? {
            switch self {
            case .error: point.heldError
            case .centerError: point.heldCenterError
            case .angleError: point.heldAngle
            default: nil
            }
        }

        func limit(for analysis: ReplayAnalysis, compareHold: Bool) -> Float {
            let peaks = analysis.waveformPeaks[self]
            let peak = max(peaks?.value ?? 0, compareHold ? peaks?.held ?? 0 : 0)
            return max(1, ceil(peak * 1.05 * 2) / 2)
        }
    }

    struct Marker: Identifiable, Hashable, Sendable {
        let time: Double
        let title: String
        var id: Self { self }
    }

    let id = UUID()
    let points: [Point]
    // Statistics use only the 90 Hz grid. The plot must also include every
    // delivery, since two reports can arrive between consecutive display ticks.
    let waveform: [Point]
    private let waveformPeaks: [Metric: (value: Float, held: Float)]
    let markers: [Marker]
    let observedError: Statistics
    let gapError: Statistics
    let angularError: Statistics
    let heldTracked: Statistics
    let heldGap: Statistics
    let heldAngle: Statistics
    let poseAgeMS: Statistics
    let deliveryOffsetMS: Statistics
    let correction: Statistics
    let angleCorrection: Statistics
    let yawCorrection: Statistics
    let yawRejects: Int
    let outliers: Int
    let lostCount: Int
    let gaps: Int
    let lostSeconds: Double

    /// Uniform display sampling accounts for silent intervals with no input events.
    /// Include the final pose in the chart, but don't count it as an extra interval.
    static let frequency = 90.0

    init(_ replay: PreparedReplay) {
        var points: [Point] = []
        var merged: [Point]?
        var markers: [Marker] = []
        var angles: [Float] = []
        var corrections: [Float] = []
        var yaw: [Float] = []
        var previous = TrackingLifecycleState.notSeen
        var lost = 0.0
        var gaps = 0
        var losses = 0
        let steps = Int(ceil(replay.duration * Self.frequency))
        var cursor = 0
        points.reserveCapacity(steps + 1)
        if replay.take.source == .synthetic { angles.reserveCapacity(steps + 1) }
        corrections.reserveCapacity(steps + 1)
        yaw.reserveCapacity(steps + 1)
        for i in 0...steps {
            // Match the event format's microsecond precision at shared sampling instants.
            let time = min(replay.duration, (Double(i) * 1_000_000 / Self.frequency).rounded() / 1_000_000)
            // A final grid tick can round up to the exact endpoint (for
            // example 66,667 µs). Count that sample and its error only once.
            if let last = points.last {
                guard time > last.time else { break }
                if last.state == .lost { lost += time - last.time }
            }
            // On-grid sources share storage. Otherwise merge off-grid events
            // in order and advance the same cursor, never duplicating a tick.
            let frames = replay.take.frames
            while cursor + 1 < frames.count, frames[cursor + 1].seconds < time {
                if merged == nil { merged = points }
                let next = replay.sample(at: frames[cursor + 1].seconds, cursor: &cursor)
                merged?.append(Point(next, comparingWith: replay))
            }
            let frame = replay.sample(at: time, cursor: &cursor)
            let state = frame.state.trackingState
            if previous != state {
                if state == .temporarilyLost { gaps += 1 }
                if state == .lost { losses += 1 }
                markers.append(.init(time: time, title: state.label))
                previous = state
            }
            let point = Point(frame, comparingWith: replay)
            if let error = point.angleError { angles.append(error) }
            if let correction = point.angleCorrection { corrections.append(correction) }
            if let angle = frame.state.yawCorrectionDegrees { yaw.append(angle) }
            points.append(point)
            merged?.append(point)
        }
        var rejects = 0
        var outliers = 0
        var prior: TrackingDecision?
        var offsets: [Float] = []
        if replay.take.timing != nil { offsets.reserveCapacity(replay.take.frames.count) }
        for (index, event) in replay.take.frames.enumerated() {
            let decision = replay.checkpoints[index].decision
            // Match LiveDiagnostics. Count accepted translations once,
            // including yaw-only rejection, and leave loss notices out.
            if event.event == .pose, decision != .outlier, decision != .ignored,
               let offset = event.deliveryOffsetUs {
                offsets.append(Float(offset) / 1000)
            }
            if decision == .yawRejected { rejects += 1 }
            if decision == .outlier { outliers += 1 }
            if decision != prior {
                let title: String? = switch decision {
                case .yawRejected: "Flip rejected"
                case .turnConfirmed: "Turn confirmed"
                case .outlier: "Jump rejected"
                case .reacquired: "Reacquired"
                case .removed: "Anchor removed"
                default: nil
                }
                if let title { markers.append(.init(time: event.seconds, title: title)) }
            }
            prior = decision
        }
        self.points = points
        self.markers = markers.sorted { $0.time < $1.time }
        self.gaps = gaps
        self.lostCount = losses
        self.yawRejects = rejects
        self.outliers = outliers
        self.lostSeconds = lost
        let observed = SummaryGroup { [points] in
            (Statistics(points.compactMap { $0.state == .tracked ? $0.error : nil }),
             Statistics(points.compactMap { $0.state == .temporarilyLost ? $0.error : nil }),
             Statistics(points.compactMap(\.correction)))
        }
        let held = SummaryGroup { [points, corrections] in
            (Statistics(points.compactMap { $0.state == .tracked ? $0.heldError : nil }),
             Statistics(points.compactMap { $0.state == .temporarilyLost ? $0.heldError : nil }),
             Statistics(corrections))
        }
        let orientation = SummaryGroup { [angles, points, offsets] in
            (Statistics(angles),
             Statistics(points.compactMap(\.heldAngle)),
             Statistics(offsets))
        }
        let timing = SummaryGroup { [points, yaw] in
            (Statistics(points.compactMap(\.poseAgeMS)),
             Statistics(yaw))
        }
        if points.count >= 2_048 {
            let groups: [@Sendable () -> Void] = [observed.prepare, held.prepare, orientation.prepare, timing.prepare]
            DispatchQueue.concurrentPerform(iterations: groups.count) { groups[$0]() }
        }
        (self.observedError, self.gapError, self.correction) = observed.result
        (self.heldTracked, self.heldGap, self.angleCorrection) = held.result
        (self.angularError, self.heldAngle, self.deliveryOffsetMS) = orientation.result
        (self.poseAgeMS, self.yawCorrection) = timing.result
        let waveform = merged ?? points
        self.waveform = waveform
        self.waveformPeaks = Dictionary(uniqueKeysWithValues: Metric.allCases.map { metric in
            let value = waveform.lazy.compactMap(metric.value).max() ?? 0
            let held = metric.requiresReference ? waveform.lazy.compactMap(metric.held).max() ?? 0 : 0
            return (metric, (value, held))
        })
    }

    /// CSV never represents an absent measurement or unavailable reference as zero.
    static func csv(_ replay: PreparedReplay) -> String {
        var text = "event_us,source,event,decision,state,age_seconds,observed_x_m,observed_y_m,observed_z_m,display_x_m,display_y_m,display_z_m,correction_mm,yaw_correction_deg,angle_correction_deg,reference_error_mm,reference_angle_deg"
        if replay.take.timing != nil { text += ",sensor_us,delivery_offset_us,clock" }
        text += ",center_correction_mm,reference_center_error_mm\n"
        func coordinates(_ point: SIMD3<Float>?) -> [String] {
            guard let point else { return ["", "", ""] }
            return [String(point.x), String(point.y), String(point.z)]
        }
        var cursor = 0
        for event in replay.take.frames {
            let frame = replay.sample(at: event.seconds, cursor: &cursor)
            let state = frame.state
            var row = [String(event.timeUs), replay.take.source.rawValue, event.event.rawValue,
                       frame.decision.rawValue, state.trackingState.rawValue, csvValue(frame.age)]
            row += coordinates(event.observation?.position)
            row += coordinates(state.hasPose ? state.displayWorldTransform.translation - SpatialTake.stageOrigin : nil)
            // Holding a previous measurement for rendering is useful in a
            // gap. An event without a measurement has no measured correction.
            let measured = event.observation != nil
            row += [csvValue(measured ? state.correctionMM : nil),
                    csvValue(measured ? state.yawCorrectionDegrees : nil),
                    csvValue(measured ? state.angleCorrectionDegrees : nil),
                    csvValue(frame.positionErrorMM), csvValue(frame.angularErrorDegrees)]
            if let timing = replay.take.timing {
                row += [csvValue(event.sensorTimeUs), csvValue(event.deliveryOffsetUs), timing.rawValue]
            }
            row += [csvValue(measured ? state.centerCorrectionMM : nil), csvValue(frame.centerErrorMM)]
            text += row.joined(separator: ",") + "\n"
        }
        return text
    }
}

private func csvValue<T>(_ value: T?) -> String { value.map { String(describing: $0) } ?? "" }

struct ValidationResult: Identifiable, Sendable {
    let scenario: TrackingScenario
    let preset: StabilizerPreset
    let analysis: ReplayAnalysis
    let issues: [String]
    var id: String { "\(scenario.rawValue)-\(preset.rawValue)" }

    init(_ scenario: TrackingScenario, _ preset: StabilizerPreset) throws {
        self.scenario = scenario
        self.preset = preset
        let replay = PreparedReplay(try scenario.makeTake(parameters: preset.parameters))
        let report = ReplayAnalysis(replay)
        analysis = report
        var problems: [String] = []
        if (report.observedError.p95 ?? .infinity) > 15 { problems.append("Tracked p95 above 15 mm") }
        if replay.sample(at: replay.duration).state.trackingState != .tracked {
            problems.append("End pose missing")
        }
        switch scenario {
        case .delayedSlide:
            if report.gaps > 0 || report.lostCount > 0 { problems.append("Unexpected loss") }
            if (report.observedError.rms ?? .infinity) >= (report.heldTracked.rms ?? 0) {
                problems.append("No gain over holding delayed observations")
            }
            if (replay.sample(at: 1.5).positionErrorMM ?? .infinity) > 3 ||
               (replay.sample(at: 4.5).positionErrorMM ?? .infinity) > 10 {
                problems.append("Delayed delivery prediction")
            }
        case .phoneLift:
            if report.outliers != 1 || replay.sample(at: 3.5).decision != .outlier {
                problems.append("Rotation impulse")
            }
            if (report.angularError.p95 ?? .infinity) > 5 { problems.append("Tilt p95 above 5°") }
            if report.gaps != 1 || report.lostCount != 0 { problems.append("Phone gap") }
        case .temporaryLoss:
            if report.gaps != 1 || report.lostCount != 0 { problems.append("Short gap handling") }
        case .hardLoss:
            if report.lostCount != 1 { problems.append("Long gap handling") }
        case .reacquireOffset:
            if (replay.sample(at: 4.1).positionErrorMM ?? .infinity) > 5 { problems.append("Offset reset") }
        case .hiddenStop, .hiddenMotion:
            if report.gaps != 2 || report.lostCount != 1 { problems.append("Loss lifecycle") }
            if (replay.sample(at: 4.7).angularErrorDegrees ?? .infinity) > 0.5 { problems.append("120° turn") }
        case .yawFlipStress:
            if report.yawRejects == 0 || (report.angularError.peak ?? .infinity) > 15 {
                problems.append("Symmetry rejection")
            }
        case .steadyOrbit, .microJitter:
            if report.gaps > 0 || report.lostCount > 0 { problems.append("Unexpected loss") }
        }
        issues = problems
    }

    /// Compare like-for-like samples without giving credit for hiding an
    /// uncertain pose early. Lost time and validation always use the real run.
    struct Scores: Sendable {
        let tracked: Statistics
        let held: Statistics
        let gap: Statistics
        let angle: Statistics
    }
    private(set) var shared: Scores?

    func scores(sharedOnly: Bool) -> Scores {
        if sharedOnly, let shared { return shared }
        return Scores(tracked: analysis.observedError, held: analysis.heldTracked,
                      gap: analysis.gapError, angle: analysis.angularError)
    }

    static var pairCount: Int { TrackingScenario.allCases.count * StabilizerPreset.allCases.count }

    static func runAll() async throws -> [Self] {
        var results: [Self] = []
        for scenario in TrackingScenario.allCases {
            var group: [Self] = []
            for preset in StabilizerPreset.allCases {
                try Task.checkCancellation()
                group.append(try Self(scenario, preset))
            }
            // All presets run the same 90 Hz grid on the same input.
            guard let points = group.first?.analysis.points else { continue }
            let common = points.indices.filter { i in
                let p = points[i]
                return p.error != nil && group.allSatisfy { row in
                    let other = row.analysis.points[i]
                    return p.time == other.time && p.state == other.state && other.error != nil
                }
            }
            for var row in group {
                let samples = common.map { row.analysis.points[$0] }
                let tracked = samples.filter { $0.state == .tracked }
                row.shared = Scores(tracked: Statistics(tracked.compactMap(\.error)),
                                    held: Statistics(tracked.compactMap(\.heldError)),
                                    gap: Statistics(samples.compactMap { $0.state == .temporarilyLost ? $0.error : nil }),
                                    angle: Statistics(samples.compactMap(\.angleError)))
                results.append(row)
            }
        }
        return results
    }

    static func csv(_ results: [Self]) -> String {
        var text = "scenario,preset,tracked_rms_mm,tracked_p95_mm,gap_rms_mm,held_tracked_rms_mm,held_gap_rms_mm,angle_rms_deg,held_angle_rms_deg,peak_angle_deg,loss_s,yaw_rejects,jump_rejects,gaps,losses,issues,tracked_samples,gap_samples,lost_samples,tracked_peak_mm,shared_tracked_samples,shared_gap_samples,shared_tracked_rms_mm,shared_gap_rms_mm,shared_angle_rms_deg\n"
        for row in results {
            let a = row.analysis
            let fields = [row.scenario.rawValue, row.preset.rawValue, csvValue(a.observedError.rms),
                          csvValue(a.observedError.p95), csvValue(a.gapError.rms),
                          csvValue(a.heldTracked.rms), csvValue(a.heldGap.rms),
                          csvValue(a.angularError.rms), csvValue(a.heldAngle.rms), csvValue(a.angularError.peak),
                          String(a.lostSeconds), String(a.yawRejects), String(a.outliers), String(a.gaps), String(a.lostCount),
                          row.issues.joined(separator: " / ")]
            let coverage = [String(a.observedError.count), String(a.gapError.count),
                            String(a.points.filter { $0.state == .lost }.count), csvValue(a.observedError.peak)]
            let common = [csvValue(row.shared?.tracked.count), csvValue(row.shared?.gap.count),
                          csvValue(row.shared?.tracked.rms), csvValue(row.shared?.gap.rms), csvValue(row.shared?.angle.rms)]
            text += (fields + coverage + common).joined(separator: ",") + "\n"
        }
        return text
    }
}
/// Pool squared errors by the number of visible samples. Averaging per-take
/// RMS values would change the result when an identical take is split in two.
extension ValidationResult {
    struct Summary: Identifiable, Sendable {
        let preset: StabilizerPreset
        let trackedMM: Float?
        let gapMM: Float?
        let angleDegrees: Float?
        let lostSeconds: Double
        let passed: Int
        let total: Int
        var id: StabilizerPreset { preset }

        init?(_ preset: StabilizerPreset, results: [ValidationResult], sharedOnly: Bool = false) {
            let rows = results.filter { $0.preset == preset }
            guard !rows.isEmpty else { return nil }
            func pool(_ metric: KeyPath<Scores, Statistics>) -> Float? {
                var squares = 0.0
                var count = 0
                for row in rows {
                    let values = row.scores(sharedOnly: sharedOnly)[keyPath: metric]
                    guard let rms = values.rms else { continue }
                    squares += Double(values.count) * Double(rms) * Double(rms)
                    count += values.count
                }
                return count > 0 ? Float(sqrt(squares / Double(count))) : nil
            }
            self.preset = preset
            trackedMM = pool(\.tracked)
            gapMM = pool(\.gap)
            angleDegrees = pool(\.angle)
            lostSeconds = rows.reduce(0) { $0 + $1.analysis.lostSeconds }
            passed = rows.filter { $0.issues.isEmpty }.count
            total = rows.count
        }
    }

    static func report(_ results: [Self], sharedOnly: Bool = false) -> String {
        func number(_ value: Float?) -> String { value.map { String(format: "%.2f", $0) } ?? "—" }
        var lines = [
            "FieldAnchor synthetic evaluation   •   30 Hz input, 90 Hz sampling",
            sharedOnly ? "Error on shared samples only. Lost time per preset." : "Error on each preset’s visible samples.",
            "Position RMS in mm / gap RMS in mm / angle RMS in degrees / lost seconds"
        ]
        for preset in StabilizerPreset.allCases {
            guard let summary = Summary(preset, results: results, sharedOnly: sharedOnly) else { continue }
            lines.append("\(preset.label)   \(summary.passed)/\(summary.total) passed   \(number(summary.trackedMM)) / \(number(summary.gapMM)) / \(number(summary.angleDegrees)) / \(number(Float(summary.lostSeconds)))")
        }
        for row in results where !row.issues.isEmpty {
            lines.append("\(row.scenario.label), \(row.preset.label)   \(row.issues.joined(separator: ", "))")
        }
        lines.append("Lost poses excluded. Sensor accuracy and headset performance require physical tests.")
        return lines.joined(separator: "\n")
    }
}
