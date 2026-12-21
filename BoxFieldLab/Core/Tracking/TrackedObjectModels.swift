import Foundation
import simd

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

struct RawTrackedObservation: Sendable {
    let kind: TrackedObjectKind
    let observationID: UUID
    let timestamp: TimeInterval
    let rawWorldTransform: simd_float4x4
    let rawBoundingBoxCenter: SIMD3<Float>
    let rawBoundingBoxExtent: SIMD3<Float>
    let isCurrentlyDetected: Bool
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
    let rawBoundingBoxCenter: SIMD3<Float>
    let rawBoundingBoxExtent: SIMD3<Float>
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
