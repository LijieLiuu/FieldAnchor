import Foundation
import simd

/// Align an unfamiliar epoch once per continuous segment. A late first
/// delivery can bias that estimate, but one bad packet must never move time
/// or retime a duplicate. A realignment always starts a new segment.
struct SensorClock: Sendable {
    private(set) var offset: TimeInterval?
    private(set) var didRealign = false
    private var newestSensor = -Double.infinity
    private(set) var needsRestart = false
    private var paused = false
    private var resumeBoundary: Double?
    private var awaitingFreshReport = false

    /// State changes and anchors arrive on independent sequences. Once a pause
    /// is observed, even a provider whose state already reads "running" must
    /// wait for the matching event before it can seed the next acquisition.
    mutating func pause() -> Bool {
        guard !paused else { return false }
        paused = true
        rejection = nil
        suspect = nil
        didRealign = false
        return true
    }

    mutating func resume(at now: Double) {
        guard paused, now.isFinite else { return }
        paused = false
        // A timestamp already accepted on a shared clock can still lead
        // the host after a short pause. Freeze the lower bound here so a
        // duplicate cannot seed a new acquisition. Keep equality with a
        // later host boundary and allow multiple anchors at a new tick.
        resumeBoundary = max(now, newestSensor.nextUp)
        awaitingFreshReport = true
        // The first delivery can bias an inferred offset. A host-time
        // cutoff on that stream could admit an old anchor as new.
        if mappedEpoch { needsRestart = true }
    }

    // A different epoch can look like a queue of old updates. Detect a
    // sustained clock conflict, but never promote the suspect poses to "now".
    private enum Transition { case restart, resumeRestart, future, realign, shared }
    private struct Discontinuity {
        let transition: Transition
        let sensor: Double
        let received: Double
        var latestSensor: Double
        var latestDelivery: Double
        var count: Int
    }
    private var suspect: Discontinuity?
    private var rejection: Discontinuity?
    private static let epochDistance = 30.0
    private static let futureLimit = 0.15
    private static let futureJitter = 0.020
    var mappedEpoch: Bool { (offset ?? 0) != 0 }

    mutating func time(sensor: Double, received: Double) -> Double? {
        didRealign = false
        let difference = received - sensor
        guard difference.isFinite, !paused, !needsRestart else { return nil }
        let accepted = align(sensor: sensor, received: received, difference: difference)
        // Jitter can change the rejection reason on every tick near the
        // epoch boundary. This separate run can only request a fresh stream.
        // It can never confirm a new offset or admit a rejected pose.
        if accepted == nil, !needsRestart, sensor + (offset ?? 0) > received + Self.futureLimit {
            needsRestart = Self.confirmed(.future, sensor: sensor, received: received,
                                          suspect: &rejection, mappedEpoch: mappedEpoch)
        } else {
            rejection = nil
        }
        return accepted
    }

    private mutating func align(sensor: Double, received: Double, difference: Double) -> Double? {
        if let resumeBoundary {
            // Even a previously shared clock can stop during a long pause.
            // It can then advance past the old high-water mark while staying
            // far behind delivery. Never realign these packets to "now".
            // A late rollback from before the boundary could be the same
            // backlog even if a fresh report arrived first.
            let mismatch = awaitingFreshReport && abs(difference) > Self.epochDistance
            let oldRollback = sensor < resumeBoundary && sensor < newestSensor - Self.epochDistance
                && difference > Self.epochDistance
            if mismatch || oldRollback {
                needsRestart = confirmed(.resumeRestart, sensor: sensor, received: received)
                return nil
            }
            if sensor < resumeBoundary { return nil }
        }
        // Never let a rejected first packet commit an epoch. In particular
        // a small future timestamp must not lock a later relative stream
        // into the host time base before a single valid report has arrived.
        let candidate = abs(difference) > Self.epochDistance ? difference : 0
        let mapped = sensor + (offset ?? candidate)
        guard mapped.isFinite else { return nil }
        let rollback = sensor < newestSensor - Self.epochDistance && mapped < received - Self.epochDistance
        // A jump to another inferred epoch requires a new subscription.
        // A usable shared clock can instead pass the realignment check below.
        let ahead = mapped > received + Self.epochDistance && abs(difference) > Self.epochDistance
        if rollback || ahead {
            needsRestart = confirmed(.restart, sensor: sensor, received: received)
            return nil
        }
        if mapped > received + Self.futureLimit {
            // A late first delivery can bias an inferred offset. Require the
            // same evidence of sustained progress as a full provider restart.
            // A burst of distinct updates must not retime a good segment.
            guard mappedEpoch, sensor + candidate <= received + Self.futureLimit else {
                suspect = nil
                return nil
            }
            let transition: Transition = candidate == 0 ? .shared : .realign
            guard confirmed(transition, sensor: sensor, received: received) else { return nil }
            didRealign = true
        }
        if offset == nil || didRealign { offset = candidate }
        suspect = nil
        awaitingFreshReport = false // Keep the boundary for late pre-pause reports.
        newestSensor = didRealign ? sensor : max(sensor, newestSensor)
        return sensor + (offset ?? 0)
    }

    private mutating func confirmed(_ transition: Transition, sensor: Double, received: Double) -> Bool {
        Self.confirmed(transition, sensor: sensor, received: received, suspect: &suspect)
    }

    private static func confirmed(_ transition: Transition, sensor: Double, received: Double,
                                  suspect: inout Discontinuity?, mappedEpoch: Bool = false) -> Bool {
        // Require distinct increasing reports whose source and delivery
        // intervals agree over at least 20 ms. A burst drained all at once
        // or two isolated spikes must not terminate a recording.
        // Multiple anchors in one provider tick can share a timestamp.
        // Ignore these without either confirming or breaking a valid run.
        // Evidence for one transition cannot confirm a different one.
        if suspect?.transition != transition { suspect = nil }
        if suspect?.latestSensor == sensor { return false }
        // A queue can drain in several short bursts. Count at most one
        // delivery per 5 ms so two bursts cannot masquerade as three ticks.
        if let run = suspect, received >= run.latestDelivery,
           received - run.latestDelivery < 0.005 { return false }
        if var run = suspect, sensor > run.latestSensor, received > run.latestDelivery {
            let span = received - run.received
            let error = abs((sensor - run.sensor) - span)
            let tolerance: Double
            var minimumSpan = 0.020
            switch transition {
            case .future:
                // A mapped source can resume in its original epoch. Use
                // the fast path only for a shared clock where both ends
                // clear the limit by the full peak-to-peak jitter margin.
                tolerance = 2 * Self.futureJitter
                let lead = min(run.sensor - run.received, sensor - received)
                minimumSpan = !mappedEpoch && lead > Self.futureLimit + tolerance + 1e-9 ? 0.5 : 2
            case .resumeRestart:
                // Don't widen the jitter allowance as a long queue drains.
                tolerance = 0.010
            default:
                tolerance = max(0.010, 0.3 * span)
            }
            if span <= (transition == .future ? 3 : 1), error <= tolerance + 1e-9 {
                run.latestSensor = sensor
                run.latestDelivery = received
                run.count += 1
                suspect = run
                return run.count >= 3 && span >= minimumSpan - 1e-9
            }
            // An outlying delivery can disagree with both its neighbors.
            // Don't count it. Reseed after a second without comparable ticks.
            if transition == .future, span <= 3, received - run.latestDelivery <= 1 { return false }
        }
        suspect = Discontinuity(transition: transition, sensor: sensor, received: received,
                                latestSensor: sensor, latestDelivery: received, count: 1)
        return false
    }
}

enum SensorEvent: Sendable {
    case update(RawTrackedObservation)
    case removed(UUID, Double)
}

struct LiveTracking {
    struct LogEntry: Identifiable {
        // Removal and reacquisition can share a source timestamp.
        let id: Int
        let time: Double
        let decision: TrackingDecision
    }

    private(set) var filter: TrackingStabilizer
    private(set) var decision: TrackingDecision = .ignored
    private(set) var count = 0
    private(set) var rejected = 0
    private(set) var log: [LogEntry] = []
    private(set) var firstDelivery: TimeInterval?
    private struct PendingRecording {
        let expectedID: UUID?
        let requestedAt: TimeInterval?
        var sawLatePose = false
    }
    private var pending: PendingRecording?
    var armed: Bool { pending != nil }
    private(set) var recorder: TakeRecorder?
    private(set) var recording: SpatialTake?
    private var captureNotice: String?
    private var delayed: (since: Double, latest: Double, dismissed: Bool)?
    var notice: String? {
        if let captureNotice { return captureNotice }
        guard let delayed, !delayed.dismissed, delayed.latest - delayed.since >= 0.5 else { return nil }
        return "Tracking reports are arriving after the pose expires. Wait for fresh tracking or restart tracking."
    }
    private(set) var previewOrigin: SIMD3<Float>?
    var recordingActive: Bool { armed || recorder != nil }

    init(parameters: StabilizerParameters) {
        filter = TrackingStabilizer(parameters: parameters)
    }

    /// A delayed provider event or an unrelated anchor must never silently
    /// become the first frame of a recording a person just requested.
    mutating func arm(at now: TimeInterval? = nil) {
        guard !recordingActive else { return }
        captureNotice = nil
        pending = PendingRecording(expectedID: filter.activeID, requestedAt: now)
    }

    mutating func stopRecording(at time: TimeInterval, reason: String? = nil) {
        pending = nil
        guard let recorder else {
            captureNotice = reason
            return
        }
        defer { self.recorder = nil }
        do {
            recording = try recorder.finish(at: time)
            captureNotice = reason
        } catch {
            captureNotice = error.localizedDescription
        }
    }

    mutating func dismissNotice() {
        captureNotice = nil
        delayed?.dismissed = true
    }

    func needsStop(at now: TimeInterval) -> Bool {
        if let recorder { return recorder.isFull || now >= recorder.deadline }
        if let requested = pending?.requestedAt { return now - requested >= 2 }
        return false
    }

    mutating func endIfNeeded(at now: TimeInterval) {
        guard needsStop(at: now) else { return }
        let timeout = pending?.sawLatePose == true
            ? "Tracking reports arrived too late to start recording. Wait for a fresh pose."
            : "No usable pose arrived within two seconds."
        stopRecording(at: now, reason: armed ? timeout : "The recording reached its limit.")
    }

    /// Leave recordings available for export after closing the immersive space.
    mutating func clearSource(at now: TimeInterval, parameters: StabilizerParameters, interruption: String? = nil) {
        if recordingActive {
            let reason = armed ? "Tracking stopped before the first pose." :
                "Tracking stopped. Your take is available for review."
            stopRecording(at: now, reason: interruption ?? reason)
        }
        filter = TrackingStabilizer(parameters: parameters)
        count = 0
        rejected = 0
        decision = .ignored
        delayed = nil
        previewOrigin = nil
        firstDelivery = nil
        log.removeAll(keepingCapacity: true)
    }

    mutating func consume(_ event: SensorEvent, receivedAt: Double? = nil, mappedClock: Bool = false) {
        let priorID = filter.activeID
        let result: TrackingDecision
        let time: TimeInterval
        switch event {
        case let .update(input):
            result = filter.ingest(input, receivedAt: receivedAt)
            time = input.timestamp
        case let .removed(id, timestamp):
            result = filter.remove(id: id, at: timestamp)
            time = timestamp
        }
        guard result != .ignored else { return }
        let delivery = receivedAt ?? time
        // A delayed but coherent queue is still useful to replay. Warn once
        // per sustained episode, without changing time or stopping capture.
        if case let .update(input) = event, input.isCurrentlyDetected,
           delivery > time + filter.parameters.temporaryLossDuration {
            if let lag = delayed, (0...0.5).contains(delivery - lag.latest) {
                delayed?.latest = delivery
            } else {
                delayed = (delivery, delivery, false)
            }
        } else {
            delayed = nil
        }
        if firstDelivery == nil { firstDelivery = delivery }
        if result == .outlier || result == .yawRejected { rejected += 1 }
        if result != decision, result != .corrected {
            log.append(.init(id: count, time: delivery, decision: result))
            if log.count > 40 { log.removeFirst() }
        }
        decision = result
        count += 1
        // Even a hidden terminal sample must remain in the preview's local
        // frame. Choose a new origin only once a replacement anchor arrives.
        // A new reference kind can reuse an identifier after a hard loss.
        // Reacquisition of the same reference retains its existing origin.
        if let current = filter.activeID, priorID != current || result == .acquired { previewOrigin = nil }
        // Capture through the exact deadline. A later report must never
        // replace the endpoint, even if it rounds to the same microsecond.
        if armed || (recorder.map { delivery > $0.deadline } ?? false) {
            endIfNeeded(at: delivery)
        }
        do {
            switch event {
            case let .update(input):
                if input.isCurrentlyDetected && previewOrigin == nil {
                    previewOrigin = input.rawWorldTransform.translation
                }
                if let pending {
                    guard pending.expectedID == nil ||
                          (pending.expectedID == input.observationID && result != .acquired) else {
                        stopRecording(at: delivery, reason: SpatialTake.Problem.identity.localizedDescription)
                        return
                    }
                    guard input.isCurrentlyDetected, min(time, delivery) >= (pending.requestedAt ?? -.infinity),
                          result != .outlier, result != .yawRejected, let seed = filter.recordingSeed else { return }
                    // As at the Record button, require a tracked pose when
                    // the first frame actually arrives. A slightly future
                    // provider timestamp has zero age at presentation.
                    guard filter.sample(at: max(delivery, seed.timestamp)).trackingState == .tracked else {
                        self.pending?.sawLatePose = true
                        return
                    }
                    recorder = try TakeRecorder(first: seed, parameters: filter.parameters,
                                                receivedAt: receivedAt, mappedClock: mappedClock)
                    self.pending = nil
                } else if let id = recorder?.id, id != input.observationID {
                    stopRecording(at: delivery, reason: SpatialTake.Problem.identity.localizedDescription)
                } else {
                    try recorder?.append(input, receivedAt: receivedAt)
                    endIfNeeded(at: delivery)
                }
            case .removed:
                guard recordingActive else { return }
                try recorder?.mark(.removed, at: time, receivedAt: receivedAt)
                stopRecording(at: delivery, reason: armed ? "Anchor removed before capture." :
                                "The recorded anchor was removed.")
            }
        } catch {
            stopRecording(at: delivery, reason: error.localizedDescription)
            captureNotice = error.localizedDescription
        }
    }

    func sample(at now: Double, relative: Bool) -> ReplayFrame {
        // A delivered pose may be timestamped just ahead of this process's
        // clock. Show it with zero forecast until the local clock catches up.
        // Replay uses the same rule, but only after the recorded delivery.
        let pose = filter.sample(at: max(now, filter.lastSourceTime ?? now))
        let state: StabilizedTrackedState
        if relative, let previewOrigin {
            let offset = SpatialTake.stageOrigin - previewOrigin
            func shifted(_ matrix: simd_float4x4) -> simd_float4x4 {
                matrix.replacingTranslation(matrix.translation + offset)
            }
            state = .init(kind: pose.kind, timestamp: pose.timestamp,
                          rawWorldTransform: shifted(pose.rawWorldTransform),
                          displayWorldTransform: shifted(pose.displayWorldTransform),
                          rawBounds: pose.rawBounds, referenceBounds: pose.referenceBounds,
                          trackingState: pose.trackingState,
                          rawTimestamp: pose.rawTimestamp, lastSeenTimestamp: pose.lastSeenTimestamp)
        } else { state = pose }
        return .init(index: count, time: now, state: state, decision: decision, reference: nil)
    }
}
