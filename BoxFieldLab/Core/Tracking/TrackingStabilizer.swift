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
    // A take has one rigid reference, even if recording starts mid-track.
    // Keep the latest reported bounds in last for live mesh validation.
    private var referenceBounds = TrackedBounds(center: .zero, extent: .zero)
    private var eventTime = -Double.infinity
    private var acceptedDelivery: TimeInterval?
    private var wasRemoved = false
    private var missing = false
    private var cadence = 0.0
    private var previousInterval = 0.0
    private var position = SIMD3<Float>.zero
    private var velocity = SIMD3<Float>.zero
    private var smoothedVelocity = SIMD3<Float>.zero
    private var recentVelocity = SIMD3<Float>.zero
    private var innovationScale: Float = 0.0045
    // Body-local angular rate. Upright objects use only the Y component.
    private var angularVelocity = SIMD3<Float>.zero
    private var turnAgreement: Float = 0
    private var adaptive = AdaptiveRotation()
    private static let maxAngularRate: Float = 5
    // Converting an absolute clock to relative microseconds can put an
    // exact boundary one floating-point step to either side. Resolve ties
    // within half a replay tick. Keep event ordering and identity exact.
    private static let tick = 1e-6
    private static let halfTick = tick / 2
    private static let maxSpeed: Float = 3
    // An interval uses two rounded event times. Allow one microsecond
    // at the gate's rate plus the pose rebase/rotation round-trip error.
    private static let maxJumpSpeed: Float = 2.5
    private static let maxJumpTurnRate: Float = 7
    private static let distanceSlack: Float = 0.5e-6 + maxJumpSpeed * Float(tick)
    private static let angleSlack: Float = 2e-6 + maxJumpTurnRate * Float(tick)
    private var angularResponse: Float {
        let speed = simd_length(angularVelocity)
        guard preservesTilt else { return ramp(speed, 0.15, 0.5) }
        if parameters.turnModel == .adaptive { return adaptive.authority }
        let response = ramp(speed, 0.1, 1)
        guard parameters.turnModel == .sustained else { return response }
        return max(response, ramp(turnAgreement, 0.7, 0.9))
    }
    private var display = matrix_identity_float4x4
    private var motion: Float = 0
    // Provisional poses never supply geometry. Keep replay checkpoints compact.
    private var pendingJump: (rawWorldTransform: simd_float4x4, timestamp: TimeInterval, delivery: TimeInterval)?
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

    /// Rebase the recording at the accepted pose, using the same reference as the jump gate.
    var recordingSeed: RawTrackedObservation? {
        guard let last, !wasRemoved, !missing, pendingJump == nil else { return nil }
        return .init(kind: kind, observationID: last.observationID, timestamp: last.timestamp,
                     rawWorldTransform: last.rawWorldTransform, rawBoundingBoxCenter: referenceBounds.center,
                     rawBoundingBoxExtent: referenceBounds.extent, isCurrentlyDetected: true)
    }

    /// Allow several normal inter-sample intervals, but never trust a silent stream indefinitely.
    private var staleAfter: TimeInterval { min(0.25, max(0.1, cadence * 2.5)) }

    private func lifecycle(at time: TimeInterval, receivedAt: TimeInterval? = nil) -> TrackingLifecycleState {
        guard let last else { return .notSeen }
        let age = TrackingTimeGrid.interval(time, since: last.timestamp)
        if wasRemoved || age > parameters.temporaryLossDuration + Self.halfTick { return .lost }
        // Measure silence from arrival. A regular 5 Hz stream delivered
        // 70 ms late is already 270 ms old just before the next report.
        // Bound age independently so a steady backlog still shows a gap.
        let silence = TrackingTimeGrid.interval(receivedAt ?? time, since: acceptedDelivery ?? last.timestamp)
        let silent = silence > staleAfter + Self.halfTick
        let maxAge = min(0.35, max(0.25, cadence + 0.15))
        let stale = age > maxAge + Self.halfTick || (silent && age > staleAfter + Self.halfTick)
        return missing || stale ? .temporarilyLost : .tracked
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
        // A second miss can invalidate an intervening outlier. Preserve that
        // event in the recording so replay won't confirm a spurious jump.
        let changesState = !missing || pendingJump != nil || turnCandidate != nil
        pendingJump = nil
        turnCandidate = nil
        guard changesState else { return .ignored }
        missing = true
        recentVelocity = .zero
        return .missed
    }

    @discardableResult
    mutating func ingest(_ input: RawTrackedObservation, receivedAt: TimeInterval? = nil) -> TrackingDecision {
        let time = input.timestamp
        if let receivedAt, !receivedAt.isFinite { return .ignored }
        guard time.isFinite, time >= eventTime else { return .ignored }
        if !input.isCurrentlyDetected {
            guard input.observationID == activeID else { return .ignored }
            return miss(at: time)
        }
        let status = lifecycle(at: time, receivedAt: receivedAt)
        // Loss wins a tie for the same identity. Once that track expires, an
        // unrelated visible anchor at the same provider tick may take over.
        let takeover = status == .lost && input.observationID != last?.observationID
        guard (time > eventTime || takeover), input.isUsable else { return .ignored }
        let same = input.observationID == activeID && input.kind == kind
        guard same || status == .lost || status == .notSeen else { return .ignored }

        // Only deadlines and cadence use the recording grid. Keep raw
        // intervals for motion, speed, distance and rotation calculations.
        let priorTime = last?.timestamp ?? time
        let dt = time - priorTime
        let gap = TrackingTimeGrid.interval(time, since: priorTime)
        let acquired = !same || last == nil
        // Reject an unusable reference before claiming the identity or event time.
        // Later raw reports can still reveal a mesh mismatch without moving the field.
        guard !acquired || input.rawBounds.isValidReference else { return .ignored }
        // Learn cadence from accepted intervals even if the old timeout was too
        // short. A 5 Hz stream must not look like a series of new acquisitions.
        let regular = !acquired && !missing && status != .lost && gap <= 0.25 + Self.halfTick && pendingJump == nil
        // At a learned 5 Hz cadence a dropped packet can leave 400 ms
        // between reports. Explicit loss still uses the shorter deadline.
        let resetAfter = missing ? 0.25 : min(0.5, max(0.25, cadence * 2.5))
        // A learned threshold adds up to 2.5 ticks of interval error.
        let learnedDeadline = resetAfter > 0.25 + Self.halfTick && resetAfter < 0.5 - Self.halfTick
        let resetSlack = learnedDeadline ? 3.5 * Self.tick : Self.halfTick
        var resetMotion = acquired || status == .lost || gap > resetAfter + resetSlack
        // Check the *new* pair of reports, independently of the old motion.
        func rotationJump(from old: simd_float4x4, after seconds: Double) -> Bool {
            preservesTilt && angularDistance(simd_quatf(old), simd_quatf(input.rawWorldTransform)) >
                0.4 + Self.maxJumpTurnRate * Float(seconds) + Self.angleSlack
        }
        func corroborated(requireHeading: Bool = false) -> Bool {
            guard let prior = pendingJump else { return false }
            let elapsed = time - prior.timestamp
            let travel = simd_distance(input.rawWorldTransform.translation, prior.rawWorldTransform.translation)
            guard travel < 0.04 + Float(elapsed) * Self.maxJumpSpeed + Self.distanceSlack,
                  !rotationJump(from: prior.rawWorldTransform, after: elapsed) else { return false }
            if !requireHeading { return true }
            let delta = shortestAngleDifference(from: prior.rawWorldTransform.yawRadians,
                                                to: input.rawWorldTransform.yawRadians)
            return abs(delta) <= .pi / 8 + Self.maxAngularRate * Float(elapsed) + Self.angleSlack
        }
        // Discard stale velocity without giving the first report after a
        // short gap unlimited travel. Allow the full tracked speed plus
        // one noise margin in any direction. Hard loss starts a new track.
        if resetMotion, status == .temporarilyLost, let last {
            let travel = simd_distance(input.rawWorldTransform.translation, last.rawWorldTransform.translation)
            let tooFar = travel > 0.05 + Self.maxSpeed * Float(dt + Self.tick) + 0.5e-6
            let ambiguous = !preservesTilt &&
                abs(shortestAngleDifference(from: display.yawRadians, to: input.rawWorldTransform.yawRadians))
                    > max(parameters.yawFlipThresholdRadians, .pi * 0.875, Self.maxAngularRate * Float(dt)) + Self.angleSlack
            // A quick turn can teleport an off-axis attachment while its
            // origin stays fixed. Require both the existing angular outlier
            // and more than the normal 50 mm jump margin at the center.
            // w = 0 excludes translation, which has its own gate above.
            let arm = SIMD4<Float>(referenceBounds.center, 0)
            let swingsCenter = rotationJump(from: last.rawWorldTransform, after: dt) &&
                simd_distance(last.rawWorldTransform * arm, input.rawWorldTransform * arm) > 0.05 + 0.5e-6
            if (tooFar || ambiguous || swingsCenter) && !corroborated(requireHeading: ambiguous) {
                pendingJump = (input.rawWorldTransform, time, receivedAt ?? time)
                eventTime = time
                return .outlier
            }
        }

        // A single implausible jump must not create a velocity impulse. Relock
        // immediately if a second independent sample corroborates the new pose.
        if !resetMotion {
            let residual = input.rawWorldTransform.translation - (position + velocity * Float(dt))
            let delta = simd_length(residual)
            // Fast travel expands the gate along the direction of movement
            // (including reversals), not sideways. Over longer intervals a
            // real turn is increasingly plausible. Relax to the full speed.
            let speed = max(simd_length(smoothedVelocity), simd_length(velocity))
            let projected = max(abs(simd_dot(smoothedVelocity, residual)),
                                abs(simd_dot(velocity, residual))) / max(delta, 1e-6)
            let speedAllowance = min(Self.maxJumpSpeed, 3 * mix(projected, speed, ramp(Float(dt), 0.06, 0.11)))
            var bound = 0.05 + speedAllowance * Float(dt)
            // At 5 Hz a pause can erase all current speed before a reversal.
            // Only widen the gate back along the recent path. Cap the whole
            // extra hypothesis at 0.55 m/s, including the 50 mm noise margin.
            // Never use this history to extrapolate or extend a loss.
            let returnLimit = 0.55 * Float(dt)
            if bound < returnLimit {
                let reverse = -simd_dot(recentVelocity, residual) / max(delta, 1e-6)
                bound = max(bound, min(returnLimit, 0.05 + 3 * reverse * Float(dt)))
            }
            // Rebasing a relative recording can move an exact 50 mm step
            // across the gate. Resolve submicrometer ties consistently.
            if delta > bound + 0.5e-6 || rotationJump(from: display, after: dt) {
                guard corroborated() else {
                    pendingJump = (input.rawWorldTransform, time, receivedAt ?? time)
                    eventTime = time
                    return .outlier
                }
                resetMotion = true
            }
        }

        // Check the last two observed displacements even when their combined
        // duration exceeds the motion timeout (e.g. 0.4 s for a 5 Hz source).
        var relockVelocity = SIMD3<Float>.zero
        if resetMotion, !acquired, status != .lost, !missing, let prior = pendingJump {
            let interval = Float(time - prior.timestamp)
            let first = prior.rawWorldTransform.translation - position
            let step = input.rawWorldTransform.translation - prior.rawWorldTransform.translation
            let distance = simd_length(step)
            if TrackingTimeGrid.interval(time, since: prior.timestamp) <= 0.25 + Self.halfTick,
               simd_length(first) > 0.05, distance > 0.05,
               distance <= Self.maxJumpSpeed * interval + Self.distanceSlack,
               simd_dot(step, first) > 0.5 * distance * simd_length(first) {
                relockVelocity = step / interval
                cadence = 0.5 * gap
            }
        }
        pendingJump = nil
        let lastPosition = last?.rawWorldTransform.translation ?? position
        kind = input.kind
        if acquired { referenceBounds = input.rawBounds }
        last = input
        acceptedDelivery = receivedAt
        eventTime = time
        missing = false
        wasRemoved = false

        if regular {
            let smoothed = cadence > 0 ? cadence + 0.15 * (gap - cadence) : gap
            // Two consecutive longer intervals support a slower source rate.
            // One missed update alone should not buy a full extra timeout.
            cadence = max(smoothed, min(previousInterval, gap))
            previousInterval = gap
        } else {
            previousInterval = 0
        }
        if resetMotion {
            if acquired || status == .lost { cadence = 0 }
            position = input.rawWorldTransform.translation
            // Gate the next report at the observed rate. Continue to
            // discount extrapolation until further motion corroborates it.
            velocity = relockVelocity * 0.6
            smoothedVelocity = relockVelocity
            recentVelocity = .zero
            innovationScale = 0.0045
            angularVelocity = .zero
            turnAgreement = 0
            // A slower relocation needs one further coherent observation
            // before it is extrapolated. Fast pickups can resume sooner.
            motion = ramp(simd_length(velocity), 0.4, 0.6)
            turnCandidate = nil
            display = preservesTilt ? input.rawWorldTransform :
                .worldUp(position: position, yaw: input.rawWorldTransform.yawRadians)
            if preservesTilt && parameters.turnModel == .adaptive {
                adaptive = AdaptiveRotation(at: simd_quatf(display).normalized)
            }
            return acquired ? .acquired : .reacquired
        }

        let seconds = Float(dt)
        let nextPosition = correctPosition(input.rawWorldTransform.translation, previousPosition: lastPosition,
                                           dt: seconds)
        let decision = correctOrientation(input.rawWorldTransform, dt: seconds, at: time)
        display = display.replacingTranslation(nextPosition)
        return status == .temporarilyLost && decision == .corrected ? .reacquired : decision
    }

    /// The lead setting is a horizon, not a fixed offset added to every measurement.
    /// At the sensor timestamp the output is exactly the corrected pose. Through
    /// a gap, velocity decays and displacement is capped against the last *raw* pose.
    func sample(at time: TimeInterval) -> StabilizedTrackedState {
        sample(at: time, predictionLeadTime: parameters.predictionLeadTime,
               maxPredictionStepMeters: parameters.maxPredictionStepMeters)
    }

    /// Immutable replay checkpoints can be sampled with new display limits.
    func sample(at time: TimeInterval, predictionLeadTime: TimeInterval,
                maxPredictionStepMeters: Float) -> StabilizedTrackedState {
        guard let last, time.isFinite, time >= last.timestamp else { return .notSeen(kind: kind) }
        let age = Float(time - last.timestamp)
        let horizon = Float(predictionLeadTime)
        let linear = horizon * 0.35
        let tail = horizon - linear
        let lead = age <= linear ? age : linear + (tail > 0 ? tail * (1 - exp(-(age - linear) / tail)) : 0)
        let raw = last.rawWorldTransform.translation
        let predicted = display.translation + velocity * (lead * motion)
        let bounded = raw + limit(predicted - raw, length: maxPredictionStepMeters)
        // Right multiplication applies body-local rotation. Never forecast
        // more than 0.1 rad, even during a fast spin or a long outage.
        let speed = simd_length(angularVelocity)
        let turn = min(0.1, speed * lead * angularResponse)
        let shown: simd_float4x4
        if turn > 0 {
            let increment = simd_quatf(angle: turn, axis: angularVelocity / speed)
            shown = simd_float4x4(simd_quatf(display).normalized * increment).replacingTranslation(bounded)
        } else { shown = display.replacingTranslation(bounded) }
        // Diagnostics pair each delivered raw pose with its source time, even
        // for rejected jumps. Only an accepted pose controls prediction and age.
        let reported = pendingJump.flatMap { $0.delivery <= time ? $0 : nil }
        return StabilizedTrackedState(
            kind: kind, timestamp: time,
            rawWorldTransform: reported?.rawWorldTransform ?? last.rawWorldTransform,
            displayWorldTransform: shown,
            rawBounds: last.rawBounds, referenceBounds: referenceBounds,
            trackingState: lifecycle(at: time),
            rawTimestamp: reported?.timestamp ?? last.timestamp, lastSeenTimestamp: last.timestamp
        )
    }

    private var preservesTilt: Bool { parameters.keepsTilt(for: kind) }

    /// Gains are specified at 30 Hz. Convert smoothing weights to the actual
    /// interval and raise bandwidth on coherent motion instead of amplifying jitter.
    private mutating func correctPosition(_ measured: SIMD3<Float>, previousPosition: SIMD3<Float>,
                                          dt: Float) -> SIMD3<Float> {
        let prior = position + velocity * dt
        let residual = measured - prior
        let magnitude = simd_length(residual)
        let speed = simd_length(smoothedVelocity)
        // Lag the scale by one event. A single maneuver must not raise its
        // own threshold, and no run of noisy poses can expand it indefinitely.
        let noise = max(parameters.positionDeadbandMeters, 0.0045, innovationScale)
        let velocityGain = weight(0.3, dt: dt)
        // A difference quotient amplifies noise most at small intervals.
        // Reduce its influence when recent innovations are consistently large.
        let jitter = ramp(noise, 0.0045, 0.010) * (1 - velocityGain)
        let speedWeight = max(motion * exp(-dt * 5), ramp(speed, 3 * noise, 15 * noise))

        // Repeated movement along the innovation direction supports a pickup.
        // At cruising speed incremental accelerations need no extra boost.
        let rate = simd_length(velocity)
        let alignment = simd_dot(velocity, residual) / max(1e-6, rate * magnitude)
        let direction = ramp(alignment, 0.4, 0.95)
        // Rise to full gain only if the projected motion over 50 ms
        // clears recent noise and the latest observed step agrees with it.
        // Keep a 3 mm step floor even after a long run of perfect stillness.
        let forward = simd_dot(measured - previousPosition, residual) / max(1e-6, magnitude)
        let uncertainty = min(0.003, innovationScale)
        let aligned = direction * ramp(rate, 5 * uncertainty, max(0.03, 20 * uncertainty))
            * ramp(forward, 0.003, 0.006)
        let moving = ramp(speed, 0.06, 0.25)
        let threshold = noise * (1 - 0.6 * aligned * (1 - moving) * (1 - jitter))
        let innovation = ramp(magnitude, threshold * 2.5, threshold * 6)
        let response = max(speedWeight, innovation)

        let nominalAlpha = mix(parameters.predictionAlpha, 0.72, response)
        let baseAlpha = weight(nominalAlpha, dt: dt)
        let fastBeta = 0.32 + 0.38 * max(innovation * direction, moving * (1 - 0.5 * jitter))
        let baseBeta = min(1.2 * baseAlpha, mix(parameters.predictionBeta, fastBeta, response) *
                           pow(baseAlpha / max(nominalAlpha, 0.001), 2))
        // For corroborated, large innovations, approach the gain of two
        // corrections (1 - (1 - g)²). Preserve the small-dt limit and any
        // sparse-source velocity gain already above one.
        let maneuver = innovation * max(aligned, moving)
        let roughness = min(0.010, 0.8 * magnitude) * (1 - velocityGain * maneuver)
        innovationScale += (roughness - innovationScale) * weight(0.1, dt: dt)
        let alpha = baseAlpha + maneuver * baseAlpha * (1 - baseAlpha)
        let beta = baseBeta + maneuver * baseBeta * max(0, 1 - baseBeta)
        position = prior + residual * alpha
        velocity = limit(velocity + residual * (beta / max(dt, 0.0005)), length: Self.maxSpeed)
        // Smooth the bandwidth control signal independently of the actual
        // velocity, so one noisy difference cannot switch to fast-motion gains.
        smoothedVelocity += (velocity - smoothedVelocity) * velocityGain
        motion = max(speedWeight, ramp(simd_length(smoothedVelocity), 3 * noise, 15 * noise))

        // Decay the peak speed with a 0.5 s time constant, retaining its
        // direction so a stopped object gains no extra lateral tolerance.
        recentVelocity *= exp(-2 * dt)
        if simd_length_squared(smoothedVelocity) > simd_length_squared(recentVelocity) {
            recentVelocity = smoothedVelocity
        }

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
            if parameters.turnModel == .adaptive {
                let corrected = adaptive.correct(simd_quatf(raw).normalized, dt: dt,
                    gain: parameters.yawLerpFactor, rate: &angularVelocity, limit: Self.maxAngularRate)
                display = simd_float4x4(corrected)
                return .corrected
            }
            let from = simd_quatf(display).normalized
            let to = simd_quatf(raw).normalized
            let relative = from.inverse * to
            let angle = 2 * atan2(simd_length(relative.imag), abs(relative.real))
            // Choose the shortest arc, including when two sensors use
            // opposite quaternion signs for exactly the same orientation.
            let sign: Float = relative.real < 0 ? -1 : 1
            let axis = relative.imag * (sign / max(0.000001, simd_length(relative.imag)))
            if parameters.turnModel == .sustained {
                // A slow turn can be coherent despite a low angular speed.
                // Compare with the previous body rate before updating it.
                // Discount near-zero rates and limit the weight of one report.
                let agreement = simd_dot(angularVelocity, axis) / max(0.025, simd_length(angularVelocity))
                turnAgreement += (agreement - turnAgreement) * min(0.25, weight(0.16, dt: dt))
            }
            let gain = mix(parameters.yawLerpFactor, 0.95, max(angularResponse, ramp(angle, 0.07, 0.15)))
            let fraction = weight(gain, dt: dt)
            let speed = min(Self.maxAngularRate, angle * fraction / max(0.0005, dt))
            angularVelocity += (axis * speed - angularVelocity) * weight(0.5, dt: dt)
            display = simd_float4x4(simd_slerp(from, to, fraction))
            return .corrected
        }

        let yaw = raw.yawRadians
        let previous = display.yawRadians
        let delta = shortestAngleDifference(from: previous, to: yaw)
        // Quaternion round trips can shift a tie by several Float ulps at ±π.
        if abs(delta) > parameters.yawFlipThresholdRadians + 2e-6 {
            angularVelocity = .zero
            // Reject the isolated symmetry flips seen on a rectangular reference.
            // Sustained, consistent observations must eventually win over old yaw.
            if let candidate = turnCandidate,
               abs(shortestAngleDifference(from: candidate.yaw, to: yaw)) < .pi / 8 {
                if TrackingTimeGrid.interval(time, since: candidate.start) >= 0.48 - Self.halfTick {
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
        // Apply a temporal prior on the shortest arc. It may help a slow
        // turn, but it cannot overshoot or counteract a measured reversal.
        let response = max(angularResponse, ramp(abs(delta), 0.035, 0.07))
        let alpha = weight(mix(parameters.yawLerpFactor, 0.92, response), dt: dt)
        let predicted = angularVelocity.y * dt * ramp(abs(angularVelocity.y), 0.025, 0.1)
        let prior = min(max(0, delta), max(min(0, delta), predicted))
        let step = mix(prior, delta, alpha)
        let rate = min(Self.maxAngularRate, max(-Self.maxAngularRate, step / max(0.0005, dt)))
        angularVelocity.y += (rate - angularVelocity.y) * weight(mix(0.25, 0.55, response), dt: dt)
        display = .worldUp(position: .zero, yaw: previous + step)
        return .corrected
    }
}

/// Compare two one-step predictions on SO(3). A quiet reference rejects
/// stationary jitter. A body-rate predictor follows deliberate rotation.
/// Both see only accepted orientations. Their errors are measured before
/// correction, so the higher-gain model cannot win by fitting this report.
private struct AdaptiveRotation: Sendable {
    private var quiet: simd_quatf
    private var moving: simd_quatf
    private var quietError: Float = 0
    private var movingError: Float = 0
    private(set) var authority: Float = 0

    init(at orientation: simd_quatf = .init(ix: 0, iy: 0, iz: 0, r: 1)) {
        quiet = orientation
        moving = orientation
    }

    mutating func correct(_ measured: simd_quatf, dt: Float, gain: Float,
                          rate: inout SIMD3<Float>, limit maxRate: Float) -> simd_quatf {
        let prior = moving * Self.rotation(rate * dt)
        let error = Self.rotationVector(prior.inverse * measured)
        let quietAngle = angularDistance(quiet, measured)
        let evidence = -expm1(-dt / 0.125)
        quietError += evidence * (quietAngle * quietAngle - quietError)
        movingError += evidence * (simd_length_squared(error) - movingError)
        // Keep the denominator above a small noise floor (radians squared).
        // At low cadence even the first movement can be substantial. Reuse
        // the full-orientation maneuver band while evidence catches up.
        let advantage = quietError / max(0.00003, movingError)
        authority = max(ramp(advantage, 3, 6), ramp(quietAngle, 0.07, 0.15))

        let scale = min(1.3, max(0.75, sqrt(0.16 / gain)))
        let interval = dt / (0.018 * scale)
        let alpha = -expm1(-interval)
        let half = -expm1(-interval / 2)
        let beta = min(1, 2 * half * half)
        moving = (prior * Self.rotation(error * alpha)).normalized
        rate = limit(rate + error * (beta / max(dt, 0.0005)), length: maxRate)
        quiet = simd_slerp(quiet, measured, -expm1(-dt / (0.22 * scale))).normalized
        return simd_slerp(quiet, moving, authority).normalized
    }

    // Right increments are expressed in the tracked body's coordinates.
    private static func rotationVector(_ q: simd_quatf) -> SIMD3<Float> {
        let length = simd_length(q.imag)
        let scale = length > 1e-6 ? 2 * atan2(length, abs(q.real)) / length : 2
        return q.imag * (q.real < 0 ? -scale : scale)
    }

    private static func rotation(_ vector: SIMD3<Float>) -> simd_quatf {
        let angle = simd_length(vector)
        if angle > 1e-6 { return simd_quatf(angle: angle, axis: vector / angle) }
        return simd_quatf(vector: SIMD4(vector * 0.5, 1))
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
