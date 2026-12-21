import Foundation
import simd

/// Analytic dipole model for the preview. The moment is along local +X. Lengths
/// are relative to the longest side of the object. No measured values are implied.
enum Dipole {
    static let axis = SIMD3<Float>(1, 0, 0)

    static func field(at p: SIMD3<Float>) -> SIMD3<Float>? {
        let r = simd_length(p)
        guard r.isFinite, r >= 0.1 else { return nil }
        let n = p / r
        return (3 * simd_dot(n, axis) * n - axis) / (r * r * r)
    }

    /// The norm of the vector above is sqrt(r² + 3(p · a)²) / r⁴ for a
    /// unit direction a. A grid can rotate the axis once per pose.
    static func magnitude(at p: SIMD3<Float>, along direction: SIMD3<Float> = axis) -> Float? {
        let r2 = simd_length_squared(p)
        guard r2.isFinite, r2 >= 0.01 else { return nil }
        let axial = simd_dot(p, direction)
        return sqrt(r2 + 3 * axial * axial) / (r2 * r2)
    }

    struct Contour: Sendable {
        let level: Float
        let points: [SIMD3<Float>]
    }

    /// In the local XY plane |B| = sqrt(1 + 3 cos² φ) / r³. Invert this
    /// directly so both views use the same level sets as the probe readout.
    /// Store one vertex per angle. Each renderer closes the final segment.
    static let contours: [Contour] = [Float(1), 2, 4, 8].map { level in
        let points = (0..<64).map { i -> SIMD3<Float> in
            let angle = Float(i) * .pi / 32
            let x = cos(angle)
            let radius = cbrt(sqrt(1 + 3 * x * x) / level)
            return SIMD3(x, sin(angle), 0) * radius
        }
        return Contour(level: level, points: points)
    }

    static func line(radius: Float, azimuth: Float, t: Float) -> SIMD3<Float> {
        // A meridian of an ideal point dipole has r = C sin²(theta).
        let theta = 0.55 + (.pi - 1.1) * t
        let s = sin(theta)
        return radius * s * s * SIMD3(cos(theta), s * cos(azimuth), s * sin(azimuth))
    }

    struct Path: Sendable {
        let points: [SIMD3<Float>]
        let phase: Float
        let outer: Bool
    }

    static let paths: [Path] = (0..<24).map { i in
        let azimuth = Float(i) * .pi / 12
        let outer = i.isMultiple(of: 2)
        let radius: Float = outer ? 1.08 : 0.8
        let points = (0...48).map { line(radius: radius, azimuth: azimuth, t: Float($0) / 48) }
        return Path(points: points, phase: Float(i * 7 % 24) / 24, outer: outer)
    }
}

/// Rectified stereo rig with parallel optical axes and centered principal points.
/// Encode any convergence adjustment in the file, never in the eye images.
struct StageCamera: Sendable, Equatable {
    enum Eye: Sendable { case center, left, right }
    static let horizontalFOV: Float = 54
    static let baselineMeters: Float = 0.012
    static let minimumDistance: Float = 0.86

    /// Reserve the front 40% of the camera distance for subject motion.
    /// The nearest grid line is at 0.615d. Place the spatial window just
    /// in front of it, once per clip. Adjustment is in 1/10000 of image width.
    var disparityAdjustment: Int32 {
        let normalizedFocal = 0.5 / tan(Self.horizontalFOV * .pi / 360)
        return Int32(ceil(10_000 * normalizedFocal * Self.baselineMeters / (0.60 * distance)))
    }

    var focus: SIMD3<Float>
    var distance: Float
    var azimuth: Float = -0.42
    var elevation: Float = 0.39
    var zoom: Float = 1

    init(focus: SIMD3<Float>, distance: Float) {
        self.focus = focus
        self.distance = distance
    }

    init(take: SpatialTake) {
        self.init(centers: take.frames.lazy.compactMap { $0.observation?.matrix.transformPoint(take.center) },
                  width: take.extent.max())
    }

    private init(centers: some Sequence<SIMD3<Float>>, width: Float) {
        var minimum = SIMD3<Float>(repeating: .infinity)
        var maximum = SIMD3<Float>(repeating: -.infinity)
        for center in centers {
            minimum = simd_min(minimum, center)
            maximum = simd_max(maximum, center)
        }
        focus = (minimum + maximum) * 0.5
        let span = maximum - minimum
        distance = max(Self.minimumDistance, width * 4.65 + max(span.x, span.z) * 0.52 + span.y * 1.6,
                       simd_length(span) * 1.4 + width * 2.6)
    }

    /// Frame a window once, including the corrected pose. A rotated local
    /// center may be far from the raw center when the upright prior is on.
    init(preview replay: PreparedReplay, section: Bool = false) {
        self.init(take: replay.take)
        let fit = Framing(self, width: replay.take.extent.max(), section: section)
        for (index, frame) in replay.take.frames.enumerated() {
            let state = replay.state(atDelivery: index)
            distance = max(distance, fit.distance(state, reference: frame.reference?.matrix, center: replay.take.center))
        }
    }

    /// A single, fixed view for paused inspection. Include the entire probe
    /// section, the raw pose and any reference. Reuse the overview's orbit,
    /// but compute the fit at unity zoom even if the overview was magnified.
    init(closeUp frame: ReplayFrame, orbit: StageCamera) {
        let state = frame.state
        let center = state.referenceBounds.center
        let target = (frame.reference ?? state.displayWorldTransform).transformPoint(center)
        self.init(focus: target, distance: Self.minimumDistance)
        azimuth = orbit.azimuth
        elevation = orbit.elevation
        let fit = Framing(self, width: state.referenceBounds.extent.max(), section: true)
        distance = max(distance, fit.distance(state, reference: frame.reference, center: center))
    }

    /// One camera for both sides of a report boundary. Fit the estimates and
    /// references together. An invisible raw outlier should not shrink the pair.
    init(comparing earlier: ReplayFrame, with later: ReplayFrame, in take: SpatialTake, sideView: Bool) {
        var points: [SIMD3<Float>] = []
        for frame in [earlier, later] {
            if frame.state.hasPose { points.append(frame.state.displayWorldTransform.transformPoint(take.center)) }
            if let reference = frame.reference { points.append(reference.transformPoint(take.center)) }
        }
        let focus = points.isEmpty ? SpatialTake.stageOrigin : points.reduce(.zero, +) / Float(points.count)
        self.init(focus: focus, distance: Self.minimumDistance)
        if sideView {
            // Set the horizontal sightline perpendicular to the center shift.
            // Both points then have the same depth, even for vertical motion.
            // Keep the hemisphere closest to the standard inspection camera.
            let a = earlier.state.displayWorldTransform.transformPoint(take.center)
            let delta = later.state.displayWorldTransform.transformPoint(take.center) - a
            elevation = 0
            if delta.x != 0 || delta.z != 0 {
                let angle = atan2(-delta.z, delta.x)
                azimuth = cos(angle - azimuth) >= 0 ? angle : angle + .pi
            }
        }
        let fit = Framing(self, width: take.extent.max())
        for point in points { distance = max(distance, fit.distance(to: point)) }
    }

    /// Fit every encoded instant in both eyes before locking stereo metadata.
    /// This is presentation-only and never feeds the estimator.
    init(movie replay: PreparedReplay, captions: Bool = false, including instant: Double? = nil) {
        let width = replay.take.extent.max()
        let count = MovieFrameTime.frameCount(until: MovieFrameTime.timestamp(replay.duration))
        let times = (0..<count).lazy.map { MovieFrameTime.poseTime(for: $0) }
        var cursor = 0
        if !captions {
            // Clean stereo never draws the raw or reference pose. A single
            // rejected report must not shrink the entire clip or still.
            var centers: [SIMD3<Float>] = []
            centers.reserveCapacity(times.count + 1)
            func include(_ time: Double) {
                let state = replay.sample(at: time, cursor: &cursor).state
                if state.hasPose && state.opacity(lossDuration: replay.parameters.temporaryLossDuration) > 0 {
                    centers.append(state.displayWorldTransform.transformPoint(replay.take.center))
                }
            }
            times.forEach(include)
            if let instant { include(instant) }
            if !centers.isEmpty {
                self.init(centers: centers, width: width)
                let fit = Framing(self, width: width, stereo: true)
                for center in centers { distance = max(distance, fit.distance(to: center)) }
                return
            }
        }
        self.init(take: replay.take)
        let fit = Framing(self, width: width, stereo: true, captions: captions)
        func required(_ t: Double) -> Float {
            let frame = replay.sample(at: t, cursor: &cursor)
            return fit.distance(frame.state, reference: frame.reference, center: replay.take.center)
        }
        for t in times { distance = max(distance, required(t)) }
        if let instant { distance = max(distance, required(instant)) }
    }

    /// A sphere tested against the four image edges. In camera coordinates
    /// each plane has normal (1, 0, m) or (0, 1, m), so its support radius
    /// is r * sqrt(1 + m²). A window has at least the field of view of 16:9.
    private struct Framing {
        let view: Projection
        let radius: Float
        let xSlope: Float
        let ySlope: Float
        let lateral: Float
        let vertical: Float

        init(_ camera: StageCamera, width: Float, stereo: Bool = false, captions: Bool = false,
             section: Bool = false) {
            view = camera.projection(in: CGSize(width: 1280, height: 720))
            let slope = tan(StageCamera.horizontalFOV * .pi / 360)
            let usable: Float = stereo ? 0.92 : 0.95
            radius = width * (section ? 1.45 : 1.08)
            xSlope = slope * usable
            ySlope = slope * (9 / 16) * (captions ? 0.68 : usable)
            lateral = radius * sqrt(1 + xSlope * xSlope) + (stereo ? StageCamera.baselineMeters * 0.5 : 0)
            vertical = radius * sqrt(1 + ySlope * ySlope)
        }

        func distance(to world: SIMD3<Float>) -> Float {
            let offset = world - view.focus
            let front = simd_dot(offset, view.toward)
            return max((front + radius) / 0.40,
                       front + (abs(simd_dot(offset, view.right)) + lateral) / xSlope,
                       front + (abs(simd_dot(offset, view.up)) + vertical) / ySlope)
        }

        func distance(_ state: StabilizedTrackedState, reference: simd_float4x4?, center: SIMD3<Float>) -> Float {
            func required(_ pose: simd_float4x4) -> Float {
                distance(to: pose.transformPoint(center))
            }
            var minimum: Float = 0
            if state.hasPose {
                minimum = max(required(state.displayWorldTransform), required(state.rawWorldTransform))
            }
            if let reference { minimum = max(minimum, required(reference)) }
            return minimum
        }
    }

    struct Projection: Sendable {
        let right: SIMD3<Float>
        let up: SIMD3<Float>
        let toward: SIMD3<Float>
        let focus: SIMD3<Float>
        let distance: Float
        let eyeX: Float
        let focal: Float
        let center: SIMD2<Float>
        var eye: SIMD3<Float> { focus + toward * distance + right * eyeX }

        func depth(_ world: SIMD3<Float>) -> Float {
            distance - simd_dot(world - focus, toward)
        }

        func point(_ world: SIMD3<Float>) -> CGPoint {
            let v = world - focus
            let inverseDepth = 1 / max(0.01, distance - simd_dot(v, toward))
            let x = (simd_dot(v, right) - eyeX) * inverseDepth
            let y = simd_dot(v, up) * inverseDepth
            return CGPoint(x: Double(center.x + focal * x), y: Double(center.y - focal * y))
        }

        func ray(through point: CGPoint) -> SIMD3<Float> {
            let x = (Float(point.x) - center.x) / focal
            let y = (center.y - Float(point.y)) / focal
            return simd_normalize(right * x + up * y - toward)
        }
    }

    func projection(in size: CGSize, eye: Eye = .center) -> Projection {
        let right = SIMD3<Float>(cos(azimuth), 0, -sin(azimuth))
        let toward = SIMD3<Float>(sin(azimuth) * cos(elevation), sin(elevation), cos(azimuth) * cos(elevation))
        let eyeX: Float = switch eye {
        case .center: 0
        case .left: -Self.baselineMeters * 0.5
        case .right: Self.baselineMeters * 0.5
        }
        let width = Float(size.width)
        let height = Float(size.height)
        let focal = min(width, height * 16 / 9) * 0.5 / tan(Self.horizontalFOV * .pi / 360)
        return Projection(right: right, up: simd_cross(toward, right), toward: toward,
                          focus: focus, distance: distance / zoom, eyeX: eyeX,
                          focal: focal, center: [width * 0.5, height * 0.5])
    }
}

/// A probe stays in object coordinates. It samples a modeled section through the
/// center, so camera motion and filter corrections cannot change the reading.
struct FieldProbe: Sendable, Equatable {
    let local: SIMD3<Float>
    let magnitude: Float

    init?(_ local: SIMD3<Float>) {
        guard simd_length(local) <= 1.45, let strength = Dipole.magnitude(at: local) else { return nil }
        self.local = local
        magnitude = strength
    }

    /// The UI accepts either decimal separator, no grouping, and a typographic
    /// minus from a pasted coordinate. Keep the same radial limits as a tap.
    init?(x: String, y: String) {
        func coordinate(_ text: String) -> Float? {
            guard text.utf8.count <= 32 else { return nil }
            let input = text.trimmingCharacters(in: .whitespacesAndNewlines)
                .replacingOccurrences(of: ",", with: ".")
                .replacingOccurrences(of: "−", with: "-")
            guard input.utf8.allSatisfy({ (48...57).contains($0) || [43, 45, 46, 69, 101].contains($0) }),
                  let value = Float(input), value.isFinite else { return nil }
            return value
        }
        guard let x = coordinate(x), let y = coordinate(y) else { return nil }
        self.init([x, y, 0])
    }

    init?(point: CGPoint, projection: StageCamera.Projection, state: StabilizedTrackedState) {
        guard state.trackingState == .tracked else { return nil }
        let pose = state.displayWorldTransform
        let center = pose.transformPoint(state.referenceBounds.center)
        // Back-project to the object-local XY plane with the inverse rigid pose.
        let inverse = simd_quatf(pose).normalized.inverse
        let source = inverse.act(projection.eye - center)
        let direction = inverse.act(projection.ray(through: point))
        guard abs(direction.z) > 0.12 else { return nil }
        let t = -source.z / direction.z
        guard t > 0 else { return nil }
        let intersection = (source + t * direction) / state.referenceBounds.extent.max()
        self.init([intersection.x, intersection.y, 0])
    }

    private func objectPoint(_ state: StabilizedTrackedState) -> SIMD3<Float> {
        state.referenceBounds.center + local * state.referenceBounds.extent.max()
    }

    func position(in state: StabilizedTrackedState) -> SIMD3<Float> {
        state.displayWorldTransform.transformPoint(objectPoint(state))
    }

    /// Measure a rigidly attached point. Comparing magnitudes would miss
    /// registration errors because the field moves with the object.
    func errorMM(in frame: ReplayFrame, for pose: simd_float4x4) -> Float? {
        guard let reference = frame.reference, frame.state.hasPose else { return nil }
        let point = objectPoint(frame.state)
        return simd_distance(pose.transformPoint(point), reference.transformPoint(point)) * 1_000
    }

    /// Raw and display are in the same frame. Their difference is observable
    /// even without independent ground truth.
    func correctionMM(in state: StabilizedTrackedState) -> Float? {
        guard state.hasPose else { return nil }
        let point = objectPoint(state)
        return simd_distance(state.rawWorldTransform.transformPoint(point),
                             state.displayWorldTransform.transformPoint(point)) * 1_000
    }
}

/// In object-local coordinates, the convex shadow behind a solid box as
/// seen by one eye. For each visible face, include its supporting plane
/// and the planes joining the eye to its silhouette edges.
struct BoxOcclusion {
    private let planes: [SIMD4<Float>]

    init(eye: SIMD3<Float>, half: SIMD3<Float>) {
        // Negative inside, with opposite faces in adjacent pairs.
        let faces: [SIMD4<Float>] = [
            [1, 0, 0, -half.x], [-1, 0, 0, -half.x],
            [0, 1, 0, -half.y], [0, -1, 0, -half.y],
            [0, 0, 1, -half.z], [0, 0, -1, -half.z]
        ]
        let camera = SIMD4<Float>(eye, 1)
        var shadow: [SIMD4<Float>] = []
        shadow.reserveCapacity(9)
        for (i, front) in faces.enumerated() {
            let d = simd_dot(front, camera)
            guard d > 0 else { continue }
            shadow.append(front)
            for (j, back) in faces.enumerated() where i / 2 != j / 2 {
                let f = simd_dot(back, camera)
                // Combining adjacent planes cancels the value at the eye
                // and keeps the box in the negative half-space.
                if f <= 0 {
                    shadow.append(d * back - f * front)
                }
            }
        }
        planes = shadow
    }

    func hides(_ point: SIMD3<Float>) -> Bool {
        let p = SIMD4(point, 1)
        return planes.allSatisfy { simd_dot($0, p) <= 0 }
    }

    /// Parameter interval hidden by the box along the segment from a to b.
    /// Both endpoints may be visible even when the middle is hidden.
    func interval(from a: SIMD3<Float>, to b: SIMD3<Float>) -> ClosedRange<Float>? {
        var start: Float = 0
        var end: Float = 1
        let p = SIMD4(a, 1), q = SIMD4(b, 1)
        for plane in planes {
            let left = simd_dot(plane, p)
            let right = simd_dot(plane, q)
            if left > 0 {
                guard right <= 0 else { return nil }
                start = max(start, left / (left - right))
            } else if right > 0 {
                end = min(end, left / (left - right))
            }
            if start >= end { return nil }
        }
        return start...end
    }
}

/// One presentation transform for the entire take. Recenter long trajectories
/// before entering the space, including observations that the estimator rejects.
/// Never use a fitted replay transform for ARKit or for any exported measurement.
struct ReplayPlacement: Equatable, Sendable {
    let scale: Float
    let translation: SIMD3<Float>
    static let identity = Self(scale: 1, translation: .zero)

    private init(scale: Float, translation: SIMD3<Float>) {
        self.scale = scale
        self.translation = translation
    }

    init(_ take: SpatialTake) {
        var low = SIMD3<Float>(repeating: .infinity)
        var high = SIMD3<Float>(repeating: -.infinity)
        func include(_ point: SIMD3<Float>) {
            low = simd_min(low, point)
            high = simd_max(high, point)
        }
        for frame in take.frames {
            if let pose = frame.observation { include(pose.position) }
            if let pose = frame.reference { include(pose.position) }
        }

        // The correction is bounded relative to an accepted observation.
        // A sphere about the anchor origin covers every orientation, including
        // between reports. Reserve space for both visual modes to avoid moving
        // the stage when a user toggles the field or the asset finishes loading.
        // Reserve the *entire* tuning range so changing a preset or moving
        // the correction slider never moves the room during an A/B comparison.
        let centers = simd_length(take.center) + StabilizerParameters.maximumCorrectionMeters
        let width = take.extent.max()
        let margin = centers + FieldAttachmentSpec.forKind(take.kind).replayRadius(take.extent)
        let occupied = simd_max(simd_abs(low), simd_abs(high)) + margin
        // Keep desk-scale takes in real units. Allow for the interactive
        // section and pin labels in front, and for the larger particle field
        // on every axis. These are layout choices, not headset safety bounds.
        let usualSize = occupied.max() <= 1.3 && occupied.z <= 1.05
        if usualSize && high.z + centers + max(0.18, 1.6 * width) <= 0.65 {
            self = .identity
            return
        }

        // Bound the fitted presentation relative to the stage's starting
        // coordinates. This cannot know the viewer's current head position.
        let radius = ((high - low) * 0.5).max() + margin
        let scale = min(1, 0.60 / radius)
        let midpoint = SpatialTake.stageOrigin + (low + high) * 0.5
        self.init(scale: scale, translation: SpatialTake.stageOrigin - midpoint * scale)
    }

    var label: String? {
        guard self != .identity else { return nil }
        if scale == 1 { return "Recentered replay" }
        return String(format: "Replay at %.1f%% scale", scale * 100)
    }
}

extension FieldAttachmentSpec {
    static func forKind(_ kind: TrackedObjectKind) -> Self {
        switch kind {
        case .box: .phaseOneBox
        case .phone: .phaseOnePhone
        case .keyboard: .phaseOneKeyboard
        }
    }

    static func particleScale(_ width: Float) -> Float { max(3.4 * width, 0.18) }

    func fallbackScale(width: Float, synthetic: Bool) -> Float {
        // Keep the original ring size for the demo box. Tiny captures
        // should never acquire a meter-wide orbit when asset loading fails.
        synthetic ? scale * 2.8 * min(1, width / 0.18) : scale
    }

    func replayRadius(_ extent: SIMD3<Float>) -> Float {
        // A normalized USD within a unit cube shifted by 0.22 of its height
        // has corner radius sqrt(0.5² + 0.72² + 0.5²) < 1.02. This exceeds
        // the 1.45-width section (including pin glyphs) and raw axis length.
        let asset = 1.02 * Self.particleScale(extent.max())
        let fallback = simd_length(localOffset) + extent.y * 0.5
            + 0.21 * fallbackScale(width: extent.max(), synthetic: true)
        return max(asset, fallback)
    }
}
