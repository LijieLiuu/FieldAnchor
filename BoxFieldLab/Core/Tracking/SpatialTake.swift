import Foundation
import simd

/// Relative, right-handed, Y-up poses in meters with XYZW unit quaternions.
/// V1 uses the source clock for everything. V2 separately preserves when the
/// app received each update. Both clocks are relative to the first delivery.
/// V3 records sustained turns, V4 adaptive rotation. Both preserve either clock layout.
/// Camera pixels, world origin, absolute timestamps and ARKit UUIDs are never encoded.
struct SpatialTake: Codable, Sendable, Equatable {
    enum Source: String, Codable { case synthetic, arkit }
    enum Timing: String, Codable { case provider, aligned, simulated }
    enum Event: String, Codable { case pose, unavailable, removed, end }

    struct Pose: Codable, Sendable, Equatable {
        let position: SIMD3<Float>
        let rotation: SIMD4<Float>

        init(position: SIMD3<Float>, rotation: SIMD4<Float>) {
            self.position = position
            self.rotation = rotation
        }

        init(transform: simd_float4x4, origin: SIMD3<Float>) {
            self.init(position: transform.translation - origin, rotation: simd_quatf(transform).normalized.vector)
        }

        var valid: Bool {
            simd_length(position) <= 5 && abs(simd_length_squared(rotation) - 1) < 0.002
        }

        var matrix: simd_float4x4 {
            simd_float4x4(simd_quatf(vector: rotation).normalized)
                .replacingTranslation(position + SpatialTake.stageOrigin)
        }
    }

    struct Frame: Codable, Sendable, Equatable {
        let timeUs: Int
        let event: Event
        let observation: Pose?
        let reference: Pose?
        // Signed because the first measurement often predates the first delivery.
        let sensorTimeUs: Int?
        var seconds: Double { Double(timeUs) / 1_000_000 }
        var sensorSeconds: Double { Double(sensorTimeUs ?? timeUs) / 1_000_000 }
        var deliveryOffsetUs: Int? { sensorTimeUs.map { timeUs - $0 } }

        init(timeUs: Int, event: Event, observation: Pose?, reference: Pose?, sensorTimeUs: Int? = nil) {
            self.timeUs = timeUs
            self.event = event
            self.observation = observation
            self.reference = reference
            self.sensorTimeUs = sensorTimeUs
        }
    }

    static let stageOrigin = SIMD3<Float>(0, 1.32, -1.2)
    static let maximumDurationUs = 60_000_000
    static let maximumFrameCount = 8_192
    static let maximumFileBytes = 4 * 1024 * 1024
    let version: Int
    let timing: Timing?
    let source: Source
    let kind: TrackedObjectKind
    let center: SIMD3<Float>
    let extent: SIMD3<Float>
    let parameters: StabilizerParameters
    let frames: [Frame]

    var duration: Double { frames.last?.seconds ?? 0 }

    private static func formatVersion(timing: Timing?, parameters: StabilizerParameters) -> Int {
        switch parameters.turnModel {
        case .adaptive: 4
        case .sustained: 3
        case nil: timing == nil ? 1 : 2
        }
    }

    init(source: Source, kind: TrackedObjectKind, center: SIMD3<Float>, extent: SIMD3<Float>,
         parameters: StabilizerParameters, frames: [Frame], timing: Timing? = nil) throws {
        version = Self.formatVersion(timing: timing, parameters: parameters)
        self.timing = timing
        self.source = source
        self.kind = kind
        self.center = center
        self.extent = extent
        self.parameters = parameters
        self.frames = frames
        try validate()
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let version = try c.decode(Int.self, forKey: .version)
        let timing = try c.decodeIfPresent(Timing.self, forKey: .timing)
        let parameters = try c.decode(StabilizerParameters.self, forKey: .parameters)
        guard version == Self.formatVersion(timing: timing, parameters: parameters) else { throw Problem.version }
        try self.init(source: c.decode(Source.self, forKey: .source),
                      kind: c.decode(TrackedObjectKind.self, forKey: .kind),
                      center: c.decode(SIMD3<Float>.self, forKey: .center),
                      extent: c.decode(SIMD3<Float>.self, forKey: .extent),
                      parameters: parameters,
                      frames: c.decode([Frame].self, forKey: .frames), timing: timing)
    }

    func withParameters(_ updated: StabilizerParameters) throws -> SpatialTake {
        try Self(source: source, kind: kind, center: center, extent: extent,
                 parameters: updated, frames: frames, timing: timing)
    }

    enum Problem: String, LocalizedError {
        case size = "Choose a JSON take under 4 MiB."
        case version = "This take needs a different version of FieldAnchor."
        case duration = "A take needs at least two events, up to 60 seconds and 8,192 events."
        case sequence = "The take must start with a pose at zero and use increasing timestamps."
        case timing = "The update and delivery clocks are missing, out of order or too far apart."
        case invalid = "A pose, object dimension or filter setting is out of range."
        case identity = "Recording stopped when the tracked object changed."
        var errorDescription: String? { rawValue }
    }

    func validate() throws {
        guard version == Self.formatVersion(timing: timing, parameters: parameters) else { throw Problem.version }
        if let timing, (source == .synthetic) != (timing == .simulated) { throw Problem.timing }
        guard (2...Self.maximumFrameCount).contains(frames.count),
              let first = frames.first, let last = frames.last,
              last.timeUs <= Self.maximumDurationUs else { throw Problem.duration }
        guard first.timeUs == 0, first.event == .pose else { throw Problem.sequence }
        guard TrackedBounds(center: center, extent: extent).isValidReference,
              parameters.isValid else { throw Problem.invalid }
        var previous = -1
        var prior: Frame?
        for frame in frames {
            guard frame.timeUs > previous, frame.timeUs <= Self.maximumDurationUs else { throw Problem.sequence }
            guard (frame.event != .end || frame.timeUs == last.timeUs),
                  (frame.event == .pose) == (frame.observation != nil),
                  frame.observation?.valid != false, frame.reference?.valid != false,
                  (source == .synthetic) == (frame.reference != nil) else { throw Problem.invalid }
            if timing != nil, frame.event != .end {
                // Bound before subtraction so an untrusted Int.min cannot overflow.
                guard let t = frame.sensorTimeUs, (frame.timeUs - 2_000_000...frame.timeUs + 150_000).contains(t)
                else { throw Problem.timing }
                if let prior, let last = prior.sensorTimeUs {
                    let loss = frame.event == .removed || (frame.event == .unavailable && prior.event == .pose)
                    guard prior.event != .removed, t > last || (t == last && loss) else { throw Problem.timing }
                }
            } else if frame.sensorTimeUs != nil { throw Problem.timing }
            previous = frame.timeUs
            prior = frame
        }
    }

    static func decode(_ data: Data) throws -> SpatialTake {
        guard data.count <= maximumFileBytes else { throw Problem.size }
        return try JSONDecoder().decode(Self.self, from: data)
    }

    func encode() throws -> Data {
        try validate()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(self)
        guard data.count <= Self.maximumFileBytes else { throw Problem.size }
        return data
    }
}

extension StabilizerParameters {
    var isValid: Bool {
        (0.01...1).contains(positionLerpFactor) && (0...0.02).contains(positionDeadbandMeters) &&
        (0.01...1).contains(predictionAlpha) && (0...0.5).contains(predictionBeta) &&
        (0...0.25).contains(predictionLeadTime) && (0...Self.maximumCorrectionMeters).contains(maxPredictionStepMeters) &&
        (0.01...1).contains(yawLerpFactor) && (0.1...Float.pi).contains(yawFlipThresholdRadians) &&
        (0.1...2).contains(temporaryLossDuration)
    }
}

/// One explicitly started, bounded, in-memory recording of a single anchor.
/// Capture the actual sensor events, not the renderer's repeated or predicted poses.
struct TakeRecorder {
    private let first: RawTrackedObservation
    private let parameters: StabilizerParameters
    private var lastSourceTime = -Double.infinity
    private var lastDelivery = -Double.infinity
    private let timing: SpatialTake.Timing?
    private(set) var frames: [SpatialTake.Frame] = []
    var id: UUID { first.observationID }
    var duration: Double { frames.last?.seconds ?? 0 }
    let start: Double
    var deadline: Double { start + Double(SpatialTake.maximumDurationUs) / 1_000_000 }
    var isFull: Bool {
        frames.count >= SpatialTake.maximumFrameCount ||
        frames.last?.timeUs == SpatialTake.maximumDurationUs
    }

    init(first: RawTrackedObservation, parameters: StabilizerParameters, receivedAt: Double? = nil,
         mappedClock: Bool = false) throws {
        guard first.isCurrentlyDetected, first.isUsable, parameters.isValid, first.rawBounds.isValidReference else {
            throw SpatialTake.Problem.invalid
        }
        self.first = first
        self.parameters = parameters
        start = receivedAt ?? first.timestamp
        timing = receivedAt == nil ? nil : (mappedClock ? .aligned : .provider)
        try append(first, receivedAt: receivedAt)
    }

    mutating func append(_ input: RawTrackedObservation, receivedAt: Double? = nil) throws {
        guard input.observationID == id, input.kind == first.kind else { throw SpatialTake.Problem.identity }
        guard input.isCurrentlyDetected else { return try mark(.unavailable, at: input.timestamp, receivedAt: receivedAt) }
        guard input.isUsable else { throw SpatialTake.Problem.invalid }
        let pose = SpatialTake.Pose(transform: input.rawWorldTransform, origin: first.rawWorldTransform.translation)
        guard pose.valid else { throw SpatialTake.Problem.invalid }
        try record(at: input.timestamp, receivedAt: receivedAt, event: .pose, pose: pose)
    }

    mutating func mark(_ event: SpatialTake.Event, at time: Double, receivedAt: Double? = nil) throws {
        guard event == .unavailable || event == .removed else { throw SpatialTake.Problem.invalid }
        try record(at: time, receivedAt: receivedAt, event: event, pose: nil)
    }

    private mutating func record(at time: Double, receivedAt: Double? = nil,
                                 event: SpatialTake.Event, pose: SpatialTake.Pose?) throws {
        let delivery = receivedAt ?? time
        guard delivery.isFinite, time.isFinite, delivery >= start else { throw SpatialTake.Problem.sequence }
        guard delivery <= deadline, !isFull else { throw SpatialTake.Problem.duration }
        guard delivery >= lastDelivery, event == .end || time >= lastSourceTime else { return }
        guard event == .end || (timing == nil) == (receivedAt == nil) else { throw SpatialTake.Problem.timing }
        // At the inclusive endpoint, binary rounding can move one host
        // tick across the boundary. Reserve the final tick for a report
        // exactly at the deadline, unless a collision already needed it.
        var timeUs = delivery == deadline && delivery > start
            ? SpatialTake.maximumDurationUs
            : min(SpatialTake.maximumDurationUs - 1, Int(TrackingTimeGrid.ticks(delivery, since: start)))
        var sensorTimeUs: Int?
        if receivedAt != nil {
            guard (delivery - 2...delivery + 0.15).contains(time) else { throw SpatialTake.Problem.timing }
            // The raw range check owns the endpoints. Clamp a one-tick
            // rounding excursion before enforcing source and arrival order.
            let raw = time == delivery ? timeUs : Int(TrackingTimeGrid.ticks(time, since: start))
            var sample = min(timeUs + 150_000, max(timeUs - 2_000_000, raw))
            if let prior = frames.last?.sensorTimeUs {
                sample = max(sample, prior + (time > lastSourceTime ? 1 : 0))
            }
            sensorTimeUs = sample
        }
        if let previous = frames.last {
            if time == lastSourceTime && event != .end {
                // On one clock a terminal removal wins a tie, except for
                // the required first pose. Ignore duplicate poses and notices.
                if timing == nil && event == .removed && previous.timeUs != 0 {
                    frames[frames.count - 1] = .init(timeUs: previous.timeUs, event: event,
                                                     observation: nil, reference: nil)
                    return
                }
                guard (previous.event == .pose && event == .unavailable) ||
                      (previous.event != .removed && event == .removed) else { return }
            }
            // Preserve a pose before a simultaneous miss since it drives
            // prediction during the gap. Order sub-microsecond arrivals by
            // advancing ties one tick, never by moving a pose into the past.
            if event == .end && timeUs <= previous.timeUs { return }
            timeUs = max(timeUs, previous.timeUs + 1)
        }
        if let sensor = sensorTimeUs {
            // Ordering a tied arrival can put a valid boundary report one
            // tick outside the representable offset. Advance only its other
            // clock by the minimum needed. Never retime a previous event.
            timeUs = max(timeUs, sensor - 150_000)
            guard timeUs <= SpatialTake.maximumDurationUs else { throw SpatialTake.Problem.duration }
            sensorTimeUs = max(sensor, timeUs - 2_000_000)
        }
        frames.append(.init(timeUs: timeUs, event: event, observation: pose, reference: nil, sensorTimeUs: sensorTimeUs))
        lastDelivery = delivery
        lastSourceTime = time
    }

    func finish(at time: Double? = nil) throws -> SpatialTake {
        var copy = self
        if let time, time.isFinite, !isFull, time > start + duration {
            // A stop can occur during silence. Preserve its endpoint without
            // manufacturing a measurement or changing the loss state.
            try copy.record(at: min(time, deadline), event: .end, pose: nil)
        }
        return try SpatialTake(source: .arkit, kind: first.kind, center: first.rawBoundingBoxCenter,
                               extent: first.rawBoundingBoxExtent, parameters: parameters, frames: copy.frames, timing: timing)
    }
}
