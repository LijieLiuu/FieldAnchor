import Foundation
import simd

/// A result belongs to a sensor event. Sampling a pose for display never emits an event.
enum TrackingDecision: String, Sendable, Codable {
    case acquired, corrected, reacquired, yawRejected, turnConfirmed, missed, removed, ignored, outlier
}

/// One active object. All times must be in the same monotonic time domain.
/// The corrected state lives at the last valid measurement, never at render time.
/// A value snapshot can therefore be sampled repeatedly and used as a replay checkpoint.
struct TrackingStabilizer: Sendable {
    var parameters: StabilizerParameters
    private var kind: TrackedObjectKind = .box
    private var last: RawTrackedObservation?
    private var eventTime = -Double.infinity
    private var wasRemoved = false
    private var missing = false
    private var cadence = 1.0 / 30
    private var position = SIMD3<Float>.zero
    private var velocity = SIMD3<Float>.zero
    private var smoothedVelocity = SIMD3<Float>.zero
    private var yawRate: Float = 0
    private var yawResponse: Float { ramp(abs(yawRate), 0.15, 0.5) }
    private var display = matrix_identity_float4x4
    private var motion: Float = 0
    private var pendingJump: RawTrackedObservation?
    private var turnCandidate: (yaw: Float, start: TimeInterval)?

    init(parameters: StabilizerParameters = .defaults) {
        self.parameters = parameters
    }

    mutating func reset(for kind: TrackedObjectKind) {
        self = TrackingStabilizer(parameters: parameters)
        self.kind = kind
    }

    var activeID: UUID? { wasRemoved ? nil : last?.observationID }
    var lastSourceTime: TimeInterval? { last?.timestamp }

    /// Allow several normal inter-sample intervals, but never trust a silent stream indefinitely.
    private var staleAfter: TimeInterval { min(0.25, max(0.1, cadence * 2.5)) }

    private func lifecycle(at time: TimeInterval) -> TrackingLifecycleState {
        guard let last else { return .notSeen }
        let age = time - last.timestamp
        if wasRemoved || age > parameters.temporaryLossDuration { return .lost }
        return missing || age > staleAfter ? .temporarilyLost : .tracked
    }

    @discardableResult
    mutating func remove(id: UUID, at time: TimeInterval) -> TrackingDecision {
        guard time.isFinite, time >= eventTime, id == activeID else { return .ignored }
        eventTime = time
        wasRemoved = true
        pendingJump = nil
        turnCandidate = nil
        return .removed
    }

    @discardableResult
    mutating func miss(at time: TimeInterval) -> TrackingDecision {
        guard time.isFinite, time >= eventTime, activeID != nil else { return .ignored }
        eventTime = time
        pendingJump = nil
        turnCandidate = nil
        guard !missing else { return .ignored }
        missing = true
        return .missed
    }

    @discardableResult
    mutating func ingest(_ input: RawTrackedObservation) -> TrackingDecision {
        let time = input.timestamp
        guard time.isFinite, time >= eventTime else { return .ignored }
        if !input.isCurrentlyDetected {
            guard input.observationID == activeID else { return .ignored }
            return miss(at: time)
        }
        // At a tied timestamp, tracking loss or removal wins over a pose.
        guard time > eventTime, input.isUsable else { return .ignored }
        let status = lifecycle(at: time)
        let same = input.observationID == activeID && input.kind == kind
        guard same || status == .lost || status == .notSeen else { return .ignored }

        let dt = time - (last?.timestamp ?? time)
        let acquired = !same || last == nil
        // Learn cadence from accepted intervals even if the old timeout was too
        // short. A 5 Hz stream must not look like a series of new acquisitions.
        let regular = !acquired && !missing && status != .lost && dt <= 0.25 && pendingJump == nil
        var resetMotion = acquired || status == .lost || dt > 0.25
        // A single implausible jump must not create a velocity impulse. Relock
        // immediately if a second independent sample corroborates the new pose.
        if !resetMotion {
            let delta = simd_distance(input.rawWorldTransform.translation, position + velocity * Float(dt))
            // Permit coherent motion, but don't let a quiet object's gate
            // expand to 12 cm just because the camera is delivering 30 Hz.
            let speedAllowance = min(2.5, 3 * simd_length(smoothedVelocity))
            if delta > 0.05 + speedAllowance * Float(dt) {
                let confirmed = pendingJump.map {
                    simd_distance(input.rawWorldTransform.translation, $0.rawWorldTransform.translation) <
                        0.04 + Float(time - $0.timestamp) * 2.5
                } ?? false
                if !confirmed {
                    pendingJump = input
                    eventTime = time
                    return .outlier
                }
                resetMotion = true
            }
        }
        pendingJump = nil
        kind = input.kind
        last = input
        eventTime = time
        missing = false
        wasRemoved = false

        if regular { cadence += 0.15 * (dt - cadence) }
        if resetMotion {
            if acquired || status == .lost { cadence = 1.0 / 30 }
            position = input.rawWorldTransform.translation
            velocity = .zero
            smoothedVelocity = .zero
            yawRate = 0
            motion = 0
            turnCandidate = nil
            display = preservesTilt ? input.rawWorldTransform :
                .worldUp(position: position, yaw: input.rawWorldTransform.yawRadians)
            return acquired ? .acquired : .reacquired
        }

        let seconds = Float(dt)
        let nextPosition = correctPosition(input.rawWorldTransform.translation, dt: seconds)
        let decision = correctOrientation(input.rawWorldTransform, dt: seconds, at: time)
        display = display.replacingTranslation(nextPosition)
        return status == .temporarilyLost && decision == .corrected ? .reacquired : decision
    }

    /// The lead setting is a horizon, not a fixed offset added to every measurement.
    /// At the sensor timestamp the output is exactly the corrected pose. Through
    /// a gap, velocity decays and displacement is capped against the last *raw* pose.
    func sample(at time: TimeInterval) -> StabilizedTrackedState {
        guard let last, time.isFinite, time >= last.timestamp else { return .notSeen(kind: kind) }
        let age = Float(time - last.timestamp)
        let horizon = Float(parameters.predictionLeadTime)
        let linear = horizon * 0.35
        let tail = horizon - linear
        let lead = age <= linear ? age : linear + (tail > 0 ? tail * (1 - exp(-(age - linear) / tail)) : 0)
        let raw = last.rawWorldTransform.translation
        let predicted = display.translation + velocity * (lead * motion)
        let bounded = raw + limit(predicted - raw, length: parameters.maxPredictionStepMeters)
        // Heading is observable for upright objects only. Keep the angular
        // forecast below 0.1 rad even after a fast turn or a long outage.
        let turn = max(-0.1, min(0.1, yawRate * lead * yawResponse))
        let shown = !preservesTilt && turn != 0 ?
            simd_float4x4.worldUp(position: bounded, yaw: display.yawRadians + turn) :
            display.replacingTranslation(bounded)
        return StabilizedTrackedState(
            kind: kind, timestamp: time, rawWorldTransform: last.rawWorldTransform,
            displayWorldTransform: shown,
            rawBoundingBoxCenter: last.rawBoundingBoxCenter,
            rawBoundingBoxExtent: last.rawBoundingBoxExtent,
            trackingState: lifecycle(at: time), lastSeenTimestamp: last.timestamp
        )
    }

    private var preservesTilt: Bool { kind == .phone || parameters.fullOrientation }

    /// Gains are specified at 30 Hz. Convert smoothing weights to the actual
    /// interval and raise bandwidth on coherent motion instead of amplifying jitter.
    private mutating func correctPosition(_ measured: SIMD3<Float>, dt: Float) -> SIMD3<Float> {
        let prior = position + velocity * dt
        let residual = measured - prior
        let noise = max(parameters.positionDeadbandMeters, 0.004)
        let speedWeight = max(motion * exp(-dt * 5), ramp(simd_length(smoothedVelocity), 0.015, 0.08))
        let innovationWeight = ramp(simd_length(residual), noise * 2.5, noise * 6)
        let response = max(speedWeight, innovationWeight)
        let nominalAlpha = mix(parameters.predictionAlpha, 0.79, response)
        let alpha = weight(nominalAlpha, dt: dt)
        let beta = min(1.2 * alpha, mix(parameters.predictionBeta, 0.37, response) *
                       pow(alpha / max(nominalAlpha, 0.001), 2))
        position = prior + residual * alpha
        velocity = limit(velocity + residual * (beta / max(dt, 0.0005)), length: 3)
        // Smooth the bandwidth control signal independently of the actual
        // velocity, so one noisy difference cannot switch to fast-motion gains.
        smoothedVelocity += (velocity - smoothedVelocity) * weight(0.3, dt: dt)
        motion = max(speedWeight, ramp(simd_length(smoothedVelocity), 0.015, 0.08))

        let previous = display.translation
        let projected = previous + velocity * (motion * dt)
        let delta = position - projected
        // A soft deadband converges at rest, unlike a hold that locks in the first noisy sample.
        let quiet = parameters.positionDeadbandMeters > 0 ?
            min(1, simd_length(delta) / parameters.positionDeadbandMeters) : 1
        let minGain = parameters.positionLerpFactor * (0.35 + 0.65 * quiet)
        return projected + delta * weight(mix(minGain, 0.94, response), dt: dt)
    }

    private mutating func correctOrientation(_ raw: simd_float4x4, dt: Float,
                                             at time: TimeInterval) -> TrackingDecision {
        if preservesTilt {
            let from = simd_quatf(display)
            let to = simd_quatf(raw)
            yawRate = 0
            let angle = angularDistance(from, to)
            let gain = mix(parameters.yawLerpFactor, 0.9, ramp(angle, 0.035, 0.25))
            display = simd_float4x4(simd_slerp(from, to, weight(gain, dt: dt)))
            return .corrected
        }

        let yaw = raw.yawRadians
        let previous = display.yawRadians
        let delta = shortestAngleDifference(from: previous, to: yaw)
        if abs(delta) > parameters.yawFlipThresholdRadians {
            yawRate = 0
            // Reject the isolated symmetry flips seen on a rectangular reference.
            // Sustained, consistent observations must eventually win over old yaw.
            if let candidate = turnCandidate,
               abs(shortestAngleDifference(from: candidate.yaw, to: yaw)) < .pi / 8 {
                if time - candidate.start >= 0.48 {
                    display = .worldUp(position: .zero, yaw: yaw)
                    turnCandidate = nil
                    return .turnConfirmed
                }
            } else {
                turnCandidate = (yaw, time)
            }
            return .yawRejected
        }
        turnCandidate = nil
        let gain = mix(parameters.yawLerpFactor, 0.92, max(yawResponse, ramp(abs(delta), 0.025, 0.07)))
        let step = delta * weight(gain, dt: dt)
        let measuredRate = min(5, max(-5, step / max(0.0005, dt)))
        yawRate += (measuredRate - yawRate) * weight(0.5, dt: dt)
        display = .worldUp(position: .zero, yaw: previous + step)
        return .corrected
    }
}

private func limit(_ v: SIMD3<Float>, length: Float) -> SIMD3<Float> {
    let magnitude = simd_length(v)
    return magnitude > length && magnitude > 0 ? v * (length / magnitude) : v
}

private func weight(_ gain: Float, dt: Float) -> Float {
    1 - pow(1 - gain, dt * 30)
}

private func ramp(_ value: Float, _ low: Float, _ high: Float) -> Float {
    let t = min(1, max(0, (value - low) / (high - low)))
    return t * t * (3 - 2 * t)
}

private func mix(_ from: Float, _ to: Float, _ fraction: Float) -> Float {
    from + (to - from) * fraction
}

extension RawTrackedObservation {
    /// Reject non-rigid transforms before passing them to quaternion math.
    var isUsable: Bool {
        let t = rawWorldTransform
        guard timestamp.isFinite, t.columns.0.w == 0, t.columns.1.w == 0,
              t.columns.2.w == 0, t.columns.3.w == 1,
              simd_length(t.translation) < 10_000,
              simd_length(rawBoundingBoxCenter) < 100,
              rawBoundingBoxExtent.min() > 0, simd_length(rawBoundingBoxExtent) < 100
        else { return false }
        let x = SIMD3(t.columns.0.x, t.columns.0.y, t.columns.0.z)
        let y = SIMD3(t.columns.1.x, t.columns.1.y, t.columns.1.z)
        let z = SIMD3(t.columns.2.x, t.columns.2.y, t.columns.2.z)
        return abs(simd_length_squared(x) - 1) < 0.002 &&
            abs(simd_length_squared(y) - 1) < 0.002 &&
            abs(simd_dot(x,y)) < 0.002 && simd_distance(simd_cross(x,y), z) < 0.002
    }
}
