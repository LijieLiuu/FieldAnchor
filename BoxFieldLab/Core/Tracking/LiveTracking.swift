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
        suspect = nil
        didRealign = false
        return true
    }

    mutating func resume(at now: Double) {
        guard paused, now.isFinite else { return }
        paused = false
        resumeBoundary = now
        awaitingFreshReport = true
        // The first delivery can bias an inferred offset. A host-time
        // cutoff on that stream could admit an old anchor as new.
        if mappedEpoch { needsRestart = true }
    }

    // A different epoch can look like a queue of old updates. Detect a
    // sustained clock conflict, but never promote the suspect poses to "now".
    private enum Transition { case restart, resumeRestart, realign, shared }
    private struct Discontinuity {
        let transition: Transition
        let sensor: Double
        let received: Double
        var latestSensor: Double
        var latestDelivery: Double
        var count: Int
    }
    private var suspect: Discontinuity?
    private static let epochDistance = 30.0
    var mappedEpoch: Bool { (offset ?? 0) != 0 }

    mutating func time(sensor: Double, received: Double) -> Double? {
        didRealign = false
        let difference = received - sensor
        guard difference.isFinite, !paused, !needsRestart else { return nil }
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
        if mapped > received + 0.15 {
            // A late first delivery can bias an inferred offset. Require the
            // same evidence of sustained progress as a full provider restart.
            // A burst of distinct updates must not retime a good segment.
            guard mappedEpoch, sensor + candidate <= received + 0.15 else {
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
        // Require distinct increasing reports whose source and delivery
        // intervals agree over at least 20 ms. A burst drained all at once
        // or two isolated spikes must not terminate a recording.
        // Multiple anchors in one provider tick can share a timestamp.
        // Ignore these without either confirming or breaking a valid run.
        // Evidence for one transition cannot confirm a different one.
        if suspect?.transition != transition { suspect = nil }
        if suspect?.latestSensor == sensor { return false }
        // A background queue can drain in several short bursts. Counting two
        // ticks from one burst as independent can make the interval between
        // bursts look like sustained progress. During resume, count at most
        // one delivery per 5 ms (a quarter of the minimum evidence span).
        if transition == .resumeRestart, let run = suspect, received >= run.latestDelivery,
           received - run.latestDelivery < 0.005 { return false }
        if var run = suspect, sensor > run.latestSensor, received > run.latestDelivery {
            let span = received - run.received
            let error = abs((sensor - run.sensor) - span)
            // A paused clock should resume with a roughly constant offset.
            // Don't widen the 10 ms jitter allowance as a long queue drains.
            let tolerance = transition == .resumeRestart ? 0.010 : max(0.010, 0.3 * span)
            if span <= 1, error <= tolerance {
                run.latestSensor = sensor
                run.latestDelivery = received
                run.count += 1
                suspect = run
                return run.count >= 3 && span >= 0.020 - 1e-9
            }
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
    }
    private var pending: PendingRecording?
    var armed: Bool { pending != nil }
    private(set) var recorder: TakeRecorder?
    private(set) var recording: SpatialTake?
    private(set) var notice: String?
    private(set) var previewOrigin: SIMD3<Float>?
    var recordingActive: Bool { armed || recorder != nil }

    init(parameters: StabilizerParameters) {
        filter = TrackingStabilizer(parameters: parameters)
    }

    /// A delayed provider event or an unrelated anchor must never silently
    /// become the first frame of a recording a person just requested.
    mutating func arm(at now: TimeInterval? = nil) {
        guard !recordingActive else { return }
        notice = nil
        pending = PendingRecording(expectedID: filter.activeID, requestedAt: now)
    }

    mutating func stopRecording(at time: TimeInterval, reason: String? = nil) {
        pending = nil
        guard let recorder else {
            notice = reason
            return
        }
        defer { self.recorder = nil }
        do {
            recording = try recorder.finish(at: time)
            notice = reason
        } catch {
            notice = error.localizedDescription
        }
    }

    mutating func dismissNotice() { notice = nil }

    func needsStop(at now: TimeInterval) -> Bool {
        if let recorder { return recorder.isFull || now >= recorder.deadline }
        if let requested = pending?.requestedAt { return now - requested >= 2 }
        return false
    }

    mutating func endIfNeeded(at now: TimeInterval) {
        guard needsStop(at: now) else { return }
        stopRecording(at: now, reason: armed ? "No usable pose arrived within two seconds." :
                        "The recording reached its limit.")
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
        if let current = filter.activeID, priorID != current { previewOrigin = nil }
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
                    guard pending.expectedID == nil || pending.expectedID == input.observationID else {
                        stopRecording(at: delivery, reason: SpatialTake.Problem.identity.localizedDescription)
                        return
                    }
                    guard input.isCurrentlyDetected, min(time, delivery) >= (pending.requestedAt ?? -.infinity),
                          result != .outlier, result != .yawRejected, let seed = filter.recordingSeed else { return }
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
            notice = error.localizedDescription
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
                          rawBoundingBoxCenter: pose.rawBoundingBoxCenter,
                          rawBoundingBoxExtent: pose.rawBoundingBoxExtent,
                          trackingState: pose.trackingState,
                          rawTimestamp: pose.rawTimestamp, lastSeenTimestamp: pose.lastSeenTimestamp)
        } else { state = pose }
        return .init(index: count, time: now, state: state, decision: decision, reference: nil)
    }
}
