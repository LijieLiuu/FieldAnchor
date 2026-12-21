import Foundation
import simd

/// One microsecond grid shared by recording and time-based gates. Rounding
/// after subtracting the first delivery can put two endpoints in different
/// bins in a take and on the live clock. Never persist the absolute ticks.
enum TrackingTimeGrid {
    @inline(__always)
    static func ticks(_ time: TimeInterval, since origin: TimeInterval) -> Double {
        let end = time * 1_000_000
        let start = origin * 1_000_000
        // Host uptime is comfortably below 2^52 µs. For a pathological
        // finite epoch, subtract first to avoid infinity minus infinity.
        guard abs(end) < 0x1p52, abs(start) < 0x1p52 else {
            return ((time - origin) * 1_000_000).rounded()
        }
        return end.rounded() - start.rounded()
    }

    @inline(__always)
    static func interval(_ time: TimeInterval, since origin: TimeInterval) -> TimeInterval {
        ticks(time, since: origin) / 1_000_000
    }
}

enum TrackedObjectKind: String, CaseIterable, Identifiable, Sendable, Codable {
    case box
    case phone
    case keyboard

    var id: String { rawValue }

    var label: String {
        switch self {
        case .box:
            return "Box"
        case .phone:
            return "Phone"
        case .keyboard:
            return "Keyboard"
        }
    }
}

enum TrackingInputMode: String, CaseIterable, Identifiable, Sendable {
    case replayScenario = "Replay"
    case manualScripted = "Manual"
    case objectTracking = "Vision Pro"
    var id: String { rawValue }
}

enum TrackingScenario: String, CaseIterable, Identifiable, Sendable {
    case hiddenStop
    case hiddenMotion
    case phoneLift
    case delayedSlide
    case steadyOrbit
    case microJitter
    case yawFlipStress
    case temporaryLoss
    case hardLoss
    case reacquireOffset

    var id: String { rawValue }

    var label: String {
        switch self {
        case .hiddenStop: return "Hidden stop"
        case .hiddenMotion: return "Hidden motion"
        case .phoneLift: return "Phone lift"
        case .delayedSlide: return "Delivery delay"
        case .steadyOrbit:
            return "Steady Orbit"
        case .microJitter:
            return "Micro Jitter"
        case .yawFlipStress:
            return "Yaw Flip Stress"
        case .temporaryLoss:
            return "Temporary Loss"
        case .hardLoss:
            return "Hard Loss"
        case .reacquireOffset:
            return "Reacquire Offset"
        }
    }

    var summary: String {
        switch self {
        case .hiddenStop: return "The box stops just as tracking disappears. A second loss hides a 120° turn."
        case .hiddenMotion: return "The box keeps moving behind the occluder. Both takes have identical observations through 2.50 s."
        case .phoneLift: return "Lift and turn a phone on three axes. A false rotation tests the jump detector before a brief dropout."
        case .delayedSlide: return "The box moves at 300 mm/s on both passes. Reports arrive 40 ms late on the way out and 80 ms late on return."
        case .steadyOrbit:
            return "Slow clean motion for baseline checks."
        case .microJitter:
            return "Mostly stationary object with small pose noise."
        case .yawFlipStress:
            return "Injects raw yaw flips to stress symmetric-box handling."
        case .temporaryLoss:
            return "Short disappearance that should recover before lost."
        case .hardLoss:
            return "Longer disappearance that should enter lost."
        case .reacquireOffset:
            return "Reappears after loss with a small position offset."
        }
    }
}

/// The acquisition bounds define the rigid local coordinate system for a take.
/// Later reports describe the current mesh and do not resize that system.
struct TrackedBounds: Equatable, Sendable {
    let center: SIMD3<Float>
    let extent: SIMD3<Float>

    var isValidReference: Bool {
        simd_length(center) < 2 && extent.min() > 0.0001 && simd_length(extent) < 3
    }
}

struct RawTrackedObservation: Sendable {
    let kind: TrackedObjectKind
    let observationID: UUID
    let timestamp: TimeInterval
    let rawWorldTransform: simd_float4x4
    let rawBoundingBoxCenter: SIMD3<Float>
    let rawBoundingBoxExtent: SIMD3<Float>
    let isCurrentlyDetected: Bool

    var rawBounds: TrackedBounds { .init(center: rawBoundingBoxCenter, extent: rawBoundingBoxExtent) }
}

enum TrackingLifecycleState: String, CaseIterable, Sendable {
    case notSeen
    case tracked
    case temporarilyLost
    case lost

    var label: String {
        switch self {
        case .notSeen:
            return "Not Seen"
        case .tracked:
            return "Tracked"
        case .temporarilyLost:
            return "Temporarily Lost"
        case .lost:
            return "Lost"
        }
    }
}

struct StabilizedTrackedState: Sendable {
    let kind: TrackedObjectKind
    let timestamp: TimeInterval
    let rawWorldTransform: simd_float4x4
    let displayWorldTransform: simd_float4x4
    let rawBounds: TrackedBounds
    let referenceBounds: TrackedBounds
    var rawBoundingBoxCenter: SIMD3<Float> { rawBounds.center }
    var rawBoundingBoxExtent: SIMD3<Float> { rawBounds.extent }
    let trackingState: TrackingLifecycleState
    /// Observation time of rawWorldTransform, including provisional jumps.
    let rawTimestamp: TimeInterval?
    /// Accepted observation time used for forecast, age and expiry.
    let lastSeenTimestamp: TimeInterval?

    static func notSeen(kind: TrackedObjectKind) -> StabilizedTrackedState {
        StabilizedTrackedState(
            kind: kind,
            timestamp: 0,
            rawWorldTransform: matrix_identity_float4x4,
            displayWorldTransform: matrix_identity_float4x4,
            rawBoundingBoxCenter: .zero,
            rawBoundingBoxExtent: .zero,
            trackingState: .notSeen,
            rawTimestamp: nil, lastSeenTimestamp: nil
        )
    }
}

extension StabilizedTrackedState {
    /// A standalone pose has no earlier acquisition.
    init(kind: TrackedObjectKind, timestamp: TimeInterval, rawWorldTransform: simd_float4x4,
         displayWorldTransform: simd_float4x4, rawBoundingBoxCenter: SIMD3<Float>, rawBoundingBoxExtent: SIMD3<Float>,
         trackingState: TrackingLifecycleState, rawTimestamp: TimeInterval?, lastSeenTimestamp: TimeInterval?) {
        let bounds = TrackedBounds(center: rawBoundingBoxCenter, extent: rawBoundingBoxExtent)
        self.init(kind: kind, timestamp: timestamp, rawWorldTransform: rawWorldTransform,
                  displayWorldTransform: displayWorldTransform, rawBounds: bounds, referenceBounds: bounds,
                  trackingState: trackingState, rawTimestamp: rawTimestamp, lastSeenTimestamp: lastSeenTimestamp)
    }
}

struct FieldAttachmentSpec: Sendable {
    let targetKind: TrackedObjectKind
    let localOffset: SIMD3<Float>
    let scale: Float

    static let phaseOneBox = FieldAttachmentSpec(
        targetKind: .box,
        localOffset: SIMD3<Float>(0, 0.08, 0),
        scale: 1.0
    )

    static let phaseOnePhone = FieldAttachmentSpec(
        targetKind: .phone,
        localOffset: SIMD3<Float>(0, 0.03, 0),
        scale: 0.65
    )

    static let phaseOneKeyboard = FieldAttachmentSpec(
        targetKind: .keyboard,
        localOffset: SIMD3<Float>(0, 0.015, 0),
        scale: 0.9
    )
}

/// No explicit model means the original response in version 1 and 2 takes.
enum TurnModel: String, Sendable, Codable {
    case sustained
    case adaptive
}

struct StabilizerParameters: Sendable, Equatable, Codable {
    var fullOrientation = false
    var turnModel: TurnModel? = nil
    var positionLerpFactor: Float = 0.18
    var positionDeadbandMeters: Float = 0.003
    var predictionAlpha: Float = 0.36
    var predictionBeta: Float = 0.045
    var predictionLeadTime: TimeInterval = 0.08
    var maxPredictionStepMeters: Float = 0.045
    var yawLerpFactor: Float = 0.16
    var yawFlipThresholdRadians: Float = .pi * 0.55
    var temporaryLossDuration: TimeInterval = 0.75

    static let maximumCorrectionMeters: Float = 0.2
    static let defaults = StabilizerParameters()

    func keepsTilt(for kind: TrackedObjectKind?) -> Bool {
        fullOrientation || kind == .phone
    }
}

enum StabilizerPreset: String, CaseIterable, Identifiable, Sendable {
    case balanced
    case smooth
    case responsive

    var id: String { rawValue }

    var label: String {
        switch self {
        case .balanced:
            return "Balanced"
        case .smooth:
            return "Smooth"
        case .responsive:
            return "Responsive"
        }
    }

    static func matching(_ parameters: StabilizerParameters) -> Self? {
        allCases.first { $0.response(for: parameters) == parameters }
    }

    /// A response preset controls motion gains and timing. Changing it
    /// shouldn't silently rotate a tilted reference back to world up.
    func response(for current: StabilizerParameters) -> StabilizerParameters {
        var response = parameters
        response.fullOrientation = current.fullOrientation
        response.turnModel = current.turnModel
        return response
    }

    var parameters: StabilizerParameters {
        switch self {
        case .balanced:
            return .defaults
        case .smooth:
            return StabilizerParameters(
                positionLerpFactor: 0.12,
                positionDeadbandMeters: 0.0045,
                predictionAlpha: 0.24,
                predictionBeta: 0.025,
                predictionLeadTime: 0.06,
                maxPredictionStepMeters: 0.030,
                yawLerpFactor: 0.10,
                yawFlipThresholdRadians: .pi * 0.48,
                temporaryLossDuration: 0.95
            )
        case .responsive:
            return StabilizerParameters(
                positionLerpFactor: 0.32,
                positionDeadbandMeters: 0.0015,
                predictionAlpha: 0.50,
                predictionBeta: 0.075,
                predictionLeadTime: 0.10,
                maxPredictionStepMeters: 0.060,
                yawLerpFactor: 0.28,
                yawFlipThresholdRadians: .pi * 0.70,
                temporaryLossDuration: 0.55
            )
        }
    }
}

struct DebugOptions: Sendable {
    var showRawAnchorGizmo = false
    var showDisplayAnchorGizmo = false
    var showBoundingBox = true
    var showRawPoseGhost = false
    var showDisplayPoseGhost = true
    var showAttachmentOffsetMarker = false
    var showFieldMountMarker = false
    var showRawTrail = false
    var showDisplayTrail = false
}

extension SIMD3 where Scalar == Float {
    var formattedVector: String {
        String(format: "(%.3f, %.3f, %.3f)", x, y, z)
    }
}
