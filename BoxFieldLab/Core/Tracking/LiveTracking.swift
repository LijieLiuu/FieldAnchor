import Foundation
import simd

/// The event order is defined by source time. If the provider uses a different
/// epoch, align it once per session and preserve *all* subsequent intervals.
struct SensorClock: Sendable {
    private(set) var offset: TimeInterval?
    var mappedEpoch: Bool { (offset ?? 0) != 0 }

    mutating func time(sensor: Double, received: Double) -> Double? {
        guard sensor.isFinite, received.isFinite else { return nil }
        if offset == nil { offset = abs(sensor - received) > 30 ? received - sensor : 0 }
        let mapped = sensor + (offset ?? 0)
        guard mapped.isFinite, mapped <= received + 0.15 else { return nil }
        return mapped
    }
}

enum SensorEvent: Sendable {
    case update(RawTrackedObservation)
    case removed(UUID, Double)
}

struct LiveTracking {
    struct LogEntry: Identifiable {
        let time: Double
        let decision: TrackingDecision
        var id: String { "\(time)-\(decision.rawValue)" }
    }

    private(set) var filter: TrackingStabilizer
    private(set) var decision: TrackingDecision = .ignored
    private(set) var count = 0
    private(set) var rejected = 0
    private(set) var log: [LogEntry] = []
    private(set) var armed = false
    private(set) var recorder: TakeRecorder?
    private(set) var recording: SpatialTake?
    private(set) var notice: String?
    private(set) var previewOrigin: SIMD3<Float>?
    var recordingActive: Bool { armed || recorder != nil }

    init(parameters: StabilizerParameters) {
        filter = TrackingStabilizer(parameters: parameters)
    }

    mutating func arm() {
        guard !recordingActive else { return }
        notice = nil
        armed = true
    }

    mutating func stopRecording(at time: TimeInterval, reason: String? = nil) {
        armed = false
        guard let recorder else { return }
        defer { self.recorder = nil }
        do {
            recording = try recorder.finish(at: time)
            notice = reason
        } catch {
            notice = error.localizedDescription
        }
    }

    mutating func endIfNeeded(at now: TimeInterval) {
        if let recorder, recorder.isFull || now - recorder.start >= 60 {
            stopRecording(at: now, reason: "The recording reached its limit.")
        }
    }

    /// Leave recordings available for export after closing the immersive space.
    mutating func clearSource(at now: TimeInterval, parameters: StabilizerParameters) {
        if recordingActive { stopRecording(at: now) }
        filter = TrackingStabilizer(parameters: parameters)
        count = 0
        rejected = 0
        decision = .ignored
        previewOrigin = nil
        log.removeAll(keepingCapacity: true)
    }

    mutating func consume(_ event: SensorEvent) {
        let priorID = filter.activeID
        let result: TrackingDecision
        let time: TimeInterval
        switch event {
        case let .update(input):
            result = filter.ingest(input)
            time = input.timestamp
        case let .removed(id, timestamp):
            result = filter.remove(id: id, at: timestamp)
            time = timestamp
        }
        guard result != .ignored else { return }
        if result == .outlier || result == .yawRejected { rejected += 1 }
        if result != decision, result != .corrected {
            log.append(.init(time: time, decision: result))
            if log.count > 40 { log.removeFirst() }
        }
        decision = result
        count += 1
        if priorID != filter.activeID { previewOrigin = nil }
        endIfNeeded(at: time)
        do {
            switch event {
            case let .update(input):
                if input.isCurrentlyDetected && previewOrigin == nil {
                    previewOrigin = input.rawWorldTransform.translation
                }
                if armed, input.isCurrentlyDetected, result != .outlier {
                    recorder = try TakeRecorder(first: input, parameters: filter.parameters)
                    armed = false
                } else if let id = recorder?.id, id != input.observationID {
                    stopRecording(at: time, reason: SpatialTake.Problem.identity.localizedDescription)
                } else {
                    try recorder?.append(input)
                }
            case .removed:
                try recorder?.mark(.removed, at: time)
                stopRecording(at: time, reason: "The recorded anchor was removed.")
            }
        } catch {
            stopRecording(at: time, reason: error.localizedDescription)
            notice = error.localizedDescription
        }
    }

    func sample(at now: Double, relative: Bool) -> ReplayFrame {
        let pose = filter.sample(at: now)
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
                          trackingState: pose.trackingState, lastSeenTimestamp: pose.lastSeenTimestamp)
        } else { state = pose }
        return .init(index: count, time: now, state: state, decision: decision, reference: nil)
    }
}
