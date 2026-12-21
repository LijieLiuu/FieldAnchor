import Foundation
import simd

/// Reference data is deliberately separate from observations. It is never sent
/// through the estimator and is never inferred for a recording of a real object.
struct ReplayFrame: Sendable {
    let index: Int
    let time: Double
    let state: StabilizedTrackedState
    let decision: TrackingDecision
    let reference: simd_float4x4?

    var age: Double? { state.lastSeenTimestamp.map { max(0, time - $0) } }
    var rejectedObservation: Bool { decision == .outlier || decision == .yawRejected }

    var statusLabel: String {
        switch state.trackingState {
        case .tracked where decision == .outlier: "Jump rejected"
        case .tracked where decision == .yawRejected: "Flip rejected"
        case .temporarilyLost: "Predicting"
        case .notSeen: "Searching"
        default: state.trackingState.label
        }
    }

    var positionErrorMM: Float? {
        guard let reference, state.trackingState != .lost, state.trackingState != .notSeen else { return nil }
        return simd_distance(reference.translation, state.displayWorldTransform.translation) * 1000
    }
    var angularErrorDegrees: Float? {
        guard let reference, positionErrorMM != nil else { return nil }
        let a = simd_quatf(reference).normalized
        let b = simd_quatf(state.displayWorldTransform).normalized
        return radiansToDegrees(angularDistance(a, b))
    }
}

/// One immutable checkpoint per sensor event. For the bounded take format this
/// trades a few megabytes at most for O(log n) random access with no resimulation.
struct PreparedReplay: Sendable {
    struct Checkpoint: Sendable {
        fileprivate let filter: TrackingStabilizer
        let decision: TrackingDecision
        let heldIndex: Int?
    }

    let take: SpatialTake
    let checkpoints: [Checkpoint]
    let parameters: StabilizerParameters
    var duration: Double { take.duration }

    init(_ take: SpatialTake, parameters: StabilizerParameters? = nil) {
        self.take = take
        let settings = parameters ?? take.parameters
        self.parameters = settings
        var filter = TrackingStabilizer(parameters: settings)
        // Take files contain a single local track. No original UUID is needed.
        let id = UUID()
        var heldIndex: Int?
        checkpoints = take.frames.enumerated().map { index, frame in
            let t = frame.sensorSeconds
            let decision: TrackingDecision
            if let pose = frame.observation {
                heldIndex = index
                decision = filter.ingest(.init(kind: take.kind, observationID: id, timestamp: t,
                    rawWorldTransform: pose.matrix, rawBoundingBoxCenter: take.center,
                    rawBoundingBoxExtent: take.extent, isCurrentlyDetected: true), receivedAt: frame.seconds)
            } else if frame.event == .end {
                decision = .ignored
            } else if frame.event == .removed {
                heldIndex = nil
                decision = filter.remove(id: id, at: t)
            } else {
                decision = filter.miss(at: t)
            }
            return Checkpoint(filter: filter, decision: decision, heldIndex: heldIndex)
        }
    }

    /// Lead and displacement bounds affect sampling only. Reuse the
    /// event decisions and corrected states when just these two change.
    init(retuning replay: Self, parameters: StabilizerParameters) {
        var samplingOnly = replay.parameters
        samplingOnly.predictionLeadTime = parameters.predictionLeadTime
        samplingOnly.maxPredictionStepMeters = parameters.maxPredictionStepMeters
        guard samplingOnly == parameters else {
            self = PreparedReplay(replay.take, parameters: parameters)
            return
        }
        self.take = replay.take
        self.parameters = parameters
        self.checkpoints = replay.checkpoints
    }

    /// A source stamp uniquely identifies a pose within a valid take. A loss
    /// or removal may share that stamp. The filter retains it verbatim through
    /// display sampling, including when only the orientation was rejected.
    func acceptedPosition(at index: Int) -> Bool {
        let event = take.frames[index]
        return event.event == .pose && checkpoints[index].filter.lastSourceTime == event.sensorSeconds
    }

    /// Zero-order hold retains the latest report (including outliers) across
    /// misses. Use the same baseline for chart samples and exact-time seeks.
    func heldObservation(for frame: ReplayFrame) -> simd_float4x4? {
        guard frame.state.hasPose, let index = checkpoints[frame.index].heldIndex else { return nil }
        return take.frames[index].observation?.matrix
    }

    /// Change of the attached field between two reconstruction samples. Apply
    /// the same filter at both times so changing settings cannot appear as motion.
    func motion(from start: TimeInterval, to end: ReplayFrame) -> (centerMM: Float, degrees: Float)? {
        let timeout = parameters.temporaryLossDuration
        guard start <= end.time, end.state.opacity(lossDuration: timeout) > 0 else { return nil }
        let earlier = sample(at: start).state
        guard earlier.opacity(lossDuration: timeout) > 0 else { return nil }
        let a = earlier.displayWorldTransform
        let b = end.state.displayWorldTransform
        let delta = simd_distance(a.transformPoint(take.center), b.transformPoint(take.center))
        let angle = angularDistance(simd_quatf(a).normalized, simd_quatf(b).normalized)
        return (delta * 1_000, radiansToDegrees(angle))
    }

    /// Motion of one attached point. Keep the vectors in world coordinates.
    /// A correction can reverse a prediction, so their lengths need not add.
    struct CenterChange: Sendable {
        let start: ReplayFrame
        let end: ReplayFrame
        let forecast: StabilizedTrackedState
        let events: Int
        let removed: Bool
        let prediction: SIMD3<Float>?
        let updates: SIMD3<Float>?
        let total: SIMD3<Float>?

        var predictionMM: Float? { prediction.map { simd_length($0) * 1_000 } }
        var updatesMM: Float? { updates.map { simd_length($0) * 1_000 } }
        var totalMM: Float? { total.map { simd_length($0) * 1_000 } }
    }

    /// Evaluate both histories at the same instant. The frozen checkpoint
    /// predicts normally but cannot see a report delivered after the start.
    /// It can expire even when a fresh observation kept the real track alive.
    func centerChange(from start: TimeInterval, to end: TimeInterval) -> CenterChange? {
        guard start.isFinite, end.isFinite, start >= 0, start <= end, end <= duration else { return nil }
        let a = sample(at: start)
        let b = sample(at: end)
        let forecast = state(at: end, from: checkpoints[a.index])
        let timeout = parameters.temporaryLossDuration
        func center(_ state: StabilizedTrackedState) -> SIMD3<Float>? {
            guard state.opacity(lossDuration: timeout) > 0 else { return nil }
            return state.displayWorldTransform.transformPoint(take.center)
        }
        // The terminal marker advances time without delivering a report.
        func delivered(_ index: Int) -> Int {
            take.frames[index].event == .end ? index - 1 : index
        }
        let events = delivered(b.index) - delivered(a.index)
        let x = center(a.state)
        let y = center(forecast)
        let z = center(b.state)
        let total = x.flatMap { first in z.map { $0 - first } }
        // A one-clock legacy take can remove and reacquire a track in the
        // same picture. The two endpoint estimates still have a displacement,
        // but attributing motion across the explicit break would mislead.
        let removed = take.frames[(a.index + 1)..<(b.index + 1)].contains { $0.event == .removed }
        // Never present a split when any of the three positions is hidden.
        let prediction: SIMD3<Float>?
        let updates: SIMD3<Float>?
        if !removed, let x, let y, let z {
            prediction = y - x
            updates = z - y
        } else {
            prediction = nil
            updates = nil
        }
        return CenterChange(start: a, end: b, forecast: forecast, events: events, removed: removed,
                            prediction: prediction, updates: updates, total: total)
    }

    func index(at time: TimeInterval) -> Int {
        var lo = 0
        var hi = take.frames.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if take.frames[mid].seconds <= time { lo = mid + 1 } else { hi = mid }
        }
        return max(0, lo - 1)
    }

    func sample(at time: TimeInterval) -> ReplayFrame {
        let t = time.isFinite ? min(duration, max(time, 0)) : 0
        return sample(at: t, deliveredIndex: index(at: t))
    }

    /// Chart and CSV timestamps advance in order. Scan the deliveries once
    /// and retain the same right-inclusive boundary as a random seek.
    func sample(at time: TimeInterval, cursor: inout Int) -> ReplayFrame {
        let t = time.isFinite ? min(duration, max(time, 0)) : 0
        if !take.frames.indices.contains(cursor) || take.frames[cursor].seconds > t {
            cursor = index(at: t)
        }
        while cursor + 1 < take.frames.count, take.frames[cursor + 1].seconds <= t {
            cursor += 1
        }
        return sample(at: t, deliveredIndex: cursor)
    }

    func state(atDelivery index: Int) -> StabilizedTrackedState {
        state(at: take.frames[index].seconds, from: checkpoints[index])
    }

    private func state(at t: TimeInterval, from checkpoint: Checkpoint) -> StabilizedTrackedState {
        // Only delivered events may affect the pose. If a provider has
        // stamped one just ahead of host time, mirror live zero-lead sampling.
        let time = max(t, checkpoint.filter.lastSourceTime ?? t)
        return checkpoint.filter.sample(at: time, predictionLeadTime: parameters.predictionLeadTime,
                                        maxPredictionStepMeters: parameters.maxPredictionStepMeters)
    }

    private func sample(at t: TimeInterval, deliveredIndex i: Int) -> ReplayFrame {
        let checkpoint = checkpoints[i]
        let state = state(at: t, from: checkpoint)
        let frame = take.frames[i]
        var reference = frame.reference?.matrix
        // Interpolate the known synthetic trajectory only. The causal display path
        // above cannot see the future, even at an arbitrary seek between two poses.
        if i + 1 < take.frames.count, let a = frame.reference, let b = take.frames[i+1].reference {
            let u = Float((t - frame.seconds) / (take.frames[i+1].seconds - frame.seconds))
            let q = simd_slerp(simd_quatf(vector: a.rotation).normalized, simd_quatf(vector: b.rotation).normalized, u)
            reference = simd_float4x4(q).replacingTranslation(
                SpatialTake.stageOrigin + a.position + (b.position - a.position) * u)
        }
        return ReplayFrame(index: i, time: t, state: state, decision: checkpoint.decision, reference: reference)
    }
}

/// User edits and media selection share the take's integer microsecond grid.
enum ReplayTime {
    /// Input is already bounded by the take. Avoid crossing an undelivered
    /// event when the floating-point playhead is just before its timestamp.
    static func elapsedMicroseconds(_ seconds: Double) -> Int64 {
        let nearest = Int64((seconds * 1_000_000).rounded())
        return Double(nearest) / 1_000_000 > seconds ? nearest - 1 : nearest
    }

    static func elapsedSeconds(_ time: Double) -> Double {
        Double(elapsedMicroseconds(time)) / 1_000_000
    }

    static func text(_ time: Double) -> String {
        String(format: "%.6f", elapsedSeconds(time))
    }

    /// Accept either decimal separator. Parsing integer ticks avoids a
    /// second rounding step, including at a terminal removal or frame edge.
    static func parse(_ text: String, duration: Double) -> Double? {
        let input = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !input.isEmpty, input.utf8.count <= 16 else { return nil }
        let parts = input.split(omittingEmptySubsequences: false) { $0 == "." || $0 == "," }
        guard parts.count <= 2, parts.allSatisfy({ $0.utf8.allSatisfy { (48...57).contains($0) } }),
              let whole = Int64(parts[0].isEmpty ? "0" : parts[0]),
              whole <= SpatialTake.maximumDurationUs / 1_000_000 else { return nil }
        let fraction = parts.count == 2 ? parts[1] : ""
        guard fraction.count <= 6, !parts[0].isEmpty || !fraction.isEmpty,
              let micros = Int64(fraction + String(repeating: "0", count: 6 - fraction.count))
        else { return nil }
        let seconds = Double(whole * 1_000_000 + micros) / 1_000_000
        return seconds <= duration ? seconds : nil
    }
}

/// Continuous time mapping. Time advances only in play, independently of render
/// count, dropped display frames and UI refresh rate. Rates preserve the playhead.
struct Transport: Sendable {
    private var anchor: TimeInterval = 0
    private var started: TimeInterval?
    private(set) var rate: Double = 1
    var loops = true
    let duration: TimeInterval
    var playing: Bool { started != nil }

    init(duration: TimeInterval) {
        self.duration = max(0, duration)
    }

    func time(at now: TimeInterval) -> TimeInterval {
        guard let started, duration > 0 else { return anchor }
        guard now.isFinite else { return anchor }
        let t = anchor + max(0, now - started) * rate
        guard t.isFinite else { return anchor }
        return loops ? t.truncatingRemainder(dividingBy: duration) : min(t, duration)
    }

    mutating func play(at now: TimeInterval) {
        guard started == nil, duration > 0, now.isFinite else { return }
        if anchor == duration { anchor = 0 }
        started = now
    }

    mutating func pause(at now: TimeInterval) {
        anchor = time(at: now)
        started = nil
    }

    mutating func seek(to time: TimeInterval, at now: TimeInterval) {
        guard time.isFinite, now.isFinite else { return }
        anchor = min(duration, max(0, time))
        if playing { started = now }
    }

    mutating func setRate(_ newRate: Double, at now: TimeInterval) {
        guard now.isFinite, (0.1...4).contains(newRate) else { return }
        seek(to: time(at: now), at: now)
        rate = newRate
    }
}
