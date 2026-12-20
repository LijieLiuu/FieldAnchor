import Foundation

/// A short history of scalar measurements, never transforms or identifiers.
/// Count sensor decisions on arrival and measure displayed poses at the display
/// clock. An outage can change the latter even if the provider goes silent.
struct LiveDiagnostics: Sendable {
    struct Transition: Identifiable, Equatable, Sendable {
        let time: TimeInterval
        let from: TrackingLifecycleState
        let to: TrackingLifecycleState
        var id: TimeInterval { time }
    }

    struct Snapshot: Equatable, Sendable {
        var sampleCount = 0
        var meanCorrectionMM: Float?
        var peakCorrectionMM: Float?
        var peakAngleDegrees: Float?
        var peakYawDegrees: Float?
        var ageP95MS: Float?
        var deliveryP95MS: Float?
        var perceivedOffsetP95MM: Float?
        var sourceHz: Float?
        var jumpRejects = 0
        var yawRejects = 0
        var transitions: [Transition] = []
        var gapCount: Int { transitions.lazy.filter { $0.to == .temporarilyLost }.count }
        var lossCount: Int { transitions.lazy.filter { $0.to == .lost }.count }
    }

    private struct Measurement: Sendable {
        let time: TimeInterval
        let correction: Float
        let angle: Float
        let yaw: Float
        let ageMS: Float
    }

    private struct Event: Sendable {
        let time: TimeInterval
        let decision: TrackingDecision
        let deliveryMS: Float?
        let perceivedOffsetMM: Float?
    }

    private var events: [Event] = []
    private var measurements: [Measurement] = []
    private var transitions: [Transition] = []
    private var lifecycle = TrackingLifecycleState.notSeen
    private var lastSample = -Double.infinity
    private var publishedAt = -Double.infinity
    private var published = Snapshot()

    var canSleep: Bool {
        (lifecycle == .notSeen || lifecycle == .lost) &&
            events.isEmpty && measurements.isEmpty && transitions.isEmpty
    }

    /// Bound storage even if sensor input continues while display ticks stall.
    /// Normal 120 Hz streams need only 960 entries for the eight-second window.
    private static func append<T>(_ item: T, to history: inout [T]) {
        if history.count == 2048 { history.removeFirst(256) }
        history.append(item)
    }

    mutating func record(_ decision: TrackingDecision, at time: TimeInterval,
                         receivedAt: TimeInterval? = nil, perceivedOffsetMM: Float? = nil) {
        guard decision != .ignored, time.isFinite else { return }
        if let last = events.last, time < last.time || (time == last.time && last.decision == decision) { return }
        let delay = receivedAt.map { Float(($0 - time) * 1_000) }
        Self.append(Event(time: time, decision: decision, deliveryMS: delay,
                          perceivedOffsetMM: perceivedOffsetMM), to: &events)
    }

    /// Publish changes at most four times per second, plus observed state transitions.
    /// Waiting for an object before the first detection produces no publications.
    mutating func sample(_ frame: ReplayFrame) -> Snapshot? {
        let now = frame.time
        let state = frame.state
        guard now.isFinite, now > lastSample else { return nil }
        let changed = state.trackingState != lifecycle
        guard changed || state.hasPose || !canSleep else {
            return nil
        }
        lastSample = now
        if changed {
            Self.append(Transition(time: now, from: lifecycle, to: state.trackingState), to: &transitions)
            lifecycle = state.trackingState
        }
        if let correction = state.correctionMM, let angle = state.angleCorrectionDegrees,
           let yaw = state.yawCorrectionDegrees, let age = frame.age {
            Self.append(Measurement(time: now, correction: correction, angle: angle,
                                    yaw: yaw, ageMS: Float(age * 1000)), to: &measurements)
        }
        guard changed || now - publishedAt >= 0.25 else { return nil }
        publishedAt = now
        let cutoff = now - 8
        events.removeFirst(events.prefix { $0.time <= cutoff }.count)
        measurements.removeFirst(measurements.prefix { $0.time <= cutoff }.count)
        transitions.removeFirst(transitions.prefix { $0.time <= cutoff }.count)

        var result = Snapshot()
        result.transitions = transitions
        result.sampleCount = measurements.count
        if !measurements.isEmpty {
            result.meanCorrectionMM = measurements.reduce(0) { $0 + $1.correction } / Float(measurements.count)
            result.peakCorrectionMM = measurements.lazy.map(\.correction).max()
            result.peakAngleDegrees = measurements.lazy.map(\.angle).max()
            result.peakYawDegrees = measurements.lazy.map(\.yaw).max()
            result.ageP95MS = Statistics(measurements.map(\.ageMS)).p95
        }
        summarizeEvents(at: now, into: &result)
        guard result != published else { return nil }
        published = result
        return result
    }

    private func summarizeEvents(at now: TimeInterval, into result: inout Snapshot) {
        // Estimate the effective rate of accepted translations over the most
        // recent two seconds of the current segment. Rejecting only yaw still
        // accepts position. Never bridge a loss or count a duplicate timestamp.
        var deliveries: [Float] = []
        var offsets: [Float] = []
        var first = 0.0
        var last = 0.0
        var count = 0
        for event in events where event.time <= now {
            switch event.decision {
            case .ignored: continue
            case .outlier:
                result.jumpRejects += 1
                continue
            case .yawRejected: result.yawRejects += 1
            case .missed, .removed:
                count = 0
                continue
            case .acquired, .reacquired: count = 0
            case .corrected, .turnConfirmed: break
            }
            // Sample each accepted translation once. Repeated display
            // frames would overweight slow reports or a single outage.
            if let delay = event.deliveryMS, delay.isFinite { deliveries.append(delay) }
            if let shift = event.perceivedOffsetMM, shift.isFinite && shift >= 0 { offsets.append(shift) }
            guard event.time > now - 2 else { continue }
            if count == 0 { first = event.time }
            else if event.time == last { continue }
            last = event.time
            count += 1
        }
        result.deliveryP95MS = Statistics(deliveries).p95
        result.perceivedOffsetP95MM = Statistics(offsets).p95
        if lifecycle == .tracked, count >= 2 {
            let rate = Float(Double(count - 1) / (last - first))
            if rate.isFinite { result.sourceHz = rate }
        }
    }
}
