import CoreGraphics
import CoreText
import Foundation
import Synchronization
import simd

struct StageOptions: Sendable {
    var showField = true
    var showParticles = true
    var showReference = true
    var showRaw = true
    var showSection = false
    var probes: [FieldProbe] = []
}

/// A single renderer for the interactive diagnostic viewport and movie export.
/// Draw in logical top-left coordinates. Orthogonal HUD graphics sit at zero disparity.
struct StagePainter {
    private var context: CGContext
    private let camera: StageCamera
    private let eye: StageCamera.Eye
    let size: CGSize
    let projection: StageCamera.Projection
    let unit: CGFloat
    let frame: ReplayFrame
    let opacity: CGFloat
    let options: StageOptions

    init(_ context: CGContext, size: CGSize, camera: StageCamera, eye: StageCamera.Eye = .center,
         frame: ReplayFrame, parameters: StabilizerParameters, options: StageOptions = .init()) {
        self.context = context
        self.camera = camera
        self.eye = eye
        self.size = size
        self.projection = camera.projection(in: size, eye: eye)
        self.unit = max(0.1, min(size.width / 800, size.height / 450))
        self.frame = frame
        self.opacity = CGFloat(frame.state.opacity(lossDuration: parameters.temporaryLossDuration))
        self.options = options
    }

    private static func pigment(_ rgb: UInt32, _ alpha: CGFloat = 1) -> CGColor {
        CGColor(srgbRed: CGFloat((rgb >> 16) & 255) / 255, green: CGFloat((rgb >> 8) & 255) / 255,
                blue: CGFloat(rgb & 255) / 255, alpha: alpha)
    }

    private func ink(_ rgb: UInt32, _ alpha: CGFloat = 1) -> CGColor { Self.pigment(rgb, alpha) }

    /// One native-resolution bitmap per preview or export eye. A vignette
    /// depends on the backing surface. Only the grid depends on the camera.
    final class Backdrop: Sendable {
        private struct Surface: Equatable, Sendable {
            let size: CGSize
            let scale: CGFloat
            let flipped: Bool
            let space: CGColorSpace
            let recording: Bool

            var fits: Bool {
                let w = size.width * scale, h = size.height * scale
                return scale > 0 && w > 0 && h > 0 && w.rounded() == w && h.rounded() == h
                    && w * h <= 4_194_304 && space.model == .rgb
            }

            func bitmap() -> CGContext? {
                guard fits else { return nil }
                let w = Int(size.width * scale), h = Int(size.height * scale)
                guard let cg = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                    space: space, bitmapInfo: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue)
                else { return nil }
                if flipped { cg.translateBy(x: 0, y: CGFloat(h)) }
                cg.scaleBy(x: scale, y: flipped ? -scale : scale)
                return cg
            }
        }

        struct Layer: Sendable {
            let image: CGImage
            let includesGrid: Bool
            let flipped: Bool
        }

        private struct Slot {
            var surface: Surface?
            var camera: StageCamera?
            var eye: StageCamera.Eye?
            var layer: Layer?
            var settled = 0
            var preparing = false
            var profile: CGColorSpace?

            mutating func reload(_ surface: Surface?, camera: StageCamera? = nil, eye: StageCamera.Eye? = nil) {
                // A previous, unrelated surface may still be drawing. Keep
                // that job counted until it leaves the worker.
                self = Slot(surface: surface, camera: camera, eye: eye, preparing: preparing, profile: profile)
            }
        }

        private let last = Mutex(Slot())
        private static let settlingFrames = 6

        func setWindowProfile(_ profile: CGColorSpace?) {
            last.withLock { slot in
                guard slot.profile != profile else { return }
                if slot.surface?.recording == true { slot.reload(nil) }
                slot.profile = profile
            }
        }

        /// SwiftUI may record vector commands with no RGB destination. The
        /// hosting window supplies its display profile. Build the vignette
        /// away from the recording thread. Until ready, draw directly.
        /// Keep the grid live to avoid any rebuild on the first orbit frame.
        func recording(for size: CGSize, scale: CGFloat) -> Layer? {
            last.withLock { slot in
                guard let profile = slot.profile else { return nil }
                let surface = Surface(size: size, scale: scale, flipped: true, space: profile, recording: true)
                guard slot.surface == surface else {
                    slot.reload(surface)
                    return nil
                }
                if let layer = slot.layer { return layer }
                guard !slot.preparing, surface.fits else { return nil }
                slot.preparing = true
                DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                    guard let self else { return }
                    let bitmap = surface.bitmap()
                    if let bitmap { StagePainter.vignette(in: bitmap, size: size) }
                    let image = bitmap?.makeImage()
                    self.last.withLock { current in
                        current.preparing = false
                        guard current.surface == surface, let image else { return }
                        current.layer = Layer(image: image, includesGrid: false, flipped: true)
                    }
                }
                return nil
            }
        }

        func layer(for painter: StagePainter, scale: CGFloat) -> Layer? {
            let transform = painter.context.ctm
            guard let space = painter.context.colorSpace else {
                return transform.isIdentity ? recording(for: painter.size, scale: scale) : nil
            }
            // Avoid resampling the bitmap through a second transform.
            guard transform.a == scale, abs(transform.d) == scale, transform.b == 0, transform.c == 0,
                  transform.tx == 0, transform.ty == (transform.d < 0 ? painter.size.height * scale : 0)
            else { return nil }
            let surface = Surface(size: painter.size, scale: scale, flipped: transform.d < 0,
                                  space: space, recording: false)
            return last.withLock { slot in
                guard slot.surface == surface else {
                    slot.reload(surface, camera: painter.camera, eye: painter.eye)
                    return nil
                }
                let same = slot.camera == painter.camera && slot.eye == painter.eye
                slot.camera = painter.camera
                slot.eye = painter.eye
                // Avoid rebuilding the full background in the small gaps between
                // gesture events. A fixed projection still caches on draw two.
                slot.settled = same ? min(Self.settlingFrames, slot.settled + 1) : 0
                if let layer = slot.layer {
                    if layer.includesGrid && same { return layer }
                    if !layer.includesGrid && slot.settled < Self.settlingFrames { return layer }
                }
                let pixels = (surface.size.width * scale) * (surface.size.height * scale)
                // Promotion briefly needs two bitmaps. For larger surfaces
                // release the first to stay within the same 16 MiB budget.
                let base = same && pixels <= 2_097_152 ? slot.layer?.image : nil
                slot.layer = nil
                guard let bitmap = surface.bitmap() else { return nil }
                var background = painter
                background.context = bitmap
                background.prepareContext()
                if let base { background.copy(base, flipped: surface.flipped) }
                else { StagePainter.vignette(in: bitmap, size: surface.size) }
                if same { background.grid() }
                slot.layer = bitmap.makeImage().map { Layer(image: $0, includesGrid: same, flipped: surface.flipped) }
                return slot.layer
            }
        }
    }

    private func prepareContext() {
        // The stage is one opaque surface. Don't fade or shadow each primitive
        // independently on a direct draw and just the bitmap on a cache hit.
        // Keep the caller's transform and clip. draw() restores its state.
        context.setAlpha(1)
        context.setBlendMode(.normal)
        context.setShadow(offset: .zero, blur: 0, color: nil)
        context.clip(to: CGRect(origin: .zero, size: size))
        context.setLineCap(.round)
        context.setLineJoin(.round)
    }

    func draw(backdrop cache: Backdrop? = nil, scale pixelScale: CGFloat = 1) {
        context.saveGState()
        defer { context.restoreGState() }
        prepareContext()
        if let layer = cache?.layer(for: self, scale: pixelScale) {
            copy(layer.image, flipped: layer.flipped)
            if !layer.includesGrid { grid() }
        } else {
            Self.vignette(in: context, size: size)
            grid()
        }
        let state = frame.state
        if state.lastSeenTimestamp == nil { return }
        let pose = state.displayWorldTransform
        let bounds = state.referenceBounds
        let center = pose.transformPoint(bounds.center)
        let extent = bounds.extent
        let scale = extent.max()
        let orientation = simd_quatf(pose).normalized

        let visible = state.hasPose && opacity > 0
        if visible {
            // The lowest point of an oriented box depends on all three
            // half-extents. A phone can lie flat or stand on its short edge.
            let vertical = SIMD3(pose.columns.0.y, pose.columns.1.y, pose.columns.2.y)
            let halfHeight = simd_dot(simd_abs(vertical), extent) * 0.5
            let base = center - SIMD3<Float>(0, halfHeight, 0)
            let radius = CGFloat(projection.focal * scale / max(0.01, projection.depth(base)))
            Self.glow(in: context, projection.point(base), radius: radius * 1.35, color: ink(0x020811, 0.85 * opacity), aspect: 0.32)
            if options.showField {
                Self.glow(in: context, projection.point(center), radius: radius * 1.55,
                     color: ink(0x0BABCA, 0.22 * opacity), aspect: 0.8)
            }
            body(center, orientation, extent: extent)
            if options.showField { flux(center, orientation, scale: scale) }
            if options.showSection && state.trackingState == .tracked { section(center, orientation, scale: scale) }
        }

        if options.showRaw, state.trackingState == .tracked,
           (state.correctionMM ?? 0) > 0.75 || (state.centerCorrectionMM ?? 0) > 0.75 ||
           (state.angleCorrectionDegrees ?? 0) > 0.6 {
            wireframe(state.rawWorldTransform, bounds: state.rawBounds, color: ink(0xFF867B, 0.72), width: 1, dash: [4, 4])
        }

        if options.showReference, let reference = frame.reference {
            let truth = reference.transformPoint(bounds.center)
            let significant = (frame.positionErrorMM ?? 0) > 0.7 || (frame.centerErrorMM ?? 0) > 0.7 ||
                (frame.angularErrorDegrees ?? 0) > 0.6
            if state.trackingState != .tracked || significant {
                wireframe(reference, bounds: bounds, color: ink(0xF9C479, 0.92), width: 1.45, dash: [6, 4])
                if visible {
                    stroke([projection.point(center), projection.point(truth)], ink(0xF9C479, sqrt(opacity)), 1.6)
                    if state.trackingState == .temporarilyLost {
                        // Keep the estimated outline legible for comparison as
                        // the field fades. It vanishes with the display pose.
                        wireframe(pose, bounds: bounds, color: ink(0x6DEFE5, 0.55 * sqrt(opacity)), width: 1.3, dash: [3, 3])
                    }
                }
            }
            let p = projection.point(truth)
            dot(p, radius: 5.5, color: ink(0x102233))
            dot(p, radius: 3.5, color: ink(0xFFD189))
        }
        // Object-local pins share the pose's visibility, as in RealityKit.
        if visible {
            for (index, probe) in options.probes.enumerated() {
                let p = projection.point(probe.position(in: state))
                let color = ink(index == 0 ? 0xF8D489 : 0xC7AAFF, opacity)
                dot(p, radius: 11, color: color)
                text(index == 0 ? "A" : "B", at: CGPoint(x: p.x - 4.5 * unit, y: p.y + 4.5 * unit),
                     size: 13, color: ink(0x10182A, opacity), bold: true)
            }
        }
    }

    private func copy(_ image: CGImage, flipped: Bool) {
        context.saveGState()
        if flipped {
            context.translateBy(x: 0, y: size.height)
            context.scaleBy(x: 1, y: -1)
        }
        context.draw(image, in: CGRect(origin: .zero, size: size))
        context.restoreGState()
    }

    private static func vignette(in context: CGContext, size: CGSize) {
        context.setFillColor(pigment(0x07101D))
        pathRasterizer.withLock { _ in context.fill(CGRect(origin: .zero, size: size)) }
        glow(in: context, CGPoint(x: size.width * 0.5, y: size.height * 0.6), radius: size.width * 0.68,
             color: pigment(0x174052, 0.92), aspect: 0.74)
    }

    private func grid() {
        let d = projection.distance
        let step: Float = d * 0.08
        let pivot = projection.focus - SIMD3<Float>(0, d * 0.18, 0)
        for i in -9...9 {
            let part = Float(i) * step
            let color = ink(0x7FCEDD, i.isMultiple(of: 5) ? 0.15 : 0.073)
            let a = pivot + projection.right * part
            let z = simd_cross(projection.right, SIMD3<Float>(0, 1, 0))
            stroke([projection.point(a - z * d * 0.8), projection.point(a + z * d * 0.49)], color, 0.8)
            let b = pivot + z * part
            if i <= 6 {
                stroke([projection.point(b - projection.right * d * 0.9),
                        projection.point(b + projection.right * d * 0.9)], color, 0.85)
            }
        }
    }

    private static func glow(in context: CGContext, _ origin: CGPoint, radius: CGFloat, color: CGColor, aspect: CGFloat) {
        guard radius.isFinite, radius > 0, let gradient = CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB),
            colors: [color, color.copy(alpha: 0) ?? color] as CFArray, locations: [0, 1]) else { return }
        context.saveGState()
        context.translateBy(x: origin.x, y: origin.y)
        context.scaleBy(x: 1, y: aspect)
        context.drawRadialGradient(gradient, startCenter: .zero, startRadius: 0,
                                   endCenter: .zero, endRadius: radius, options: [])
        context.restoreGState()
    }

    private func flux(_ center: SIMD3<Float>, _ rotation: simd_quatf, scale: Float) {
        let eye = rotation.inverse.act(projection.eye - center) / scale
        let shadow = BoxOcclusion(eye: eye, half: frame.state.referenceBounds.extent * (0.5 / scale))
        // Shared brightness across eyes, but independent geometric visibility.
        let view = rotation.inverse.act(projection.focus + projection.toward * projection.distance - center)
        let direction = view / max(1e-6, simd_length(view))
        var points: [CGPoint] = []
        points.reserveCapacity(Dipole.paths.first?.points.count ?? 0)
        func project(_ p: SIMD3<Float>) -> CGPoint { projection.point(center + rotation.act(p * scale)) }
        func segment(_ a: SIMD3<Float>, _ b: SIMD3<Float>) {
            if points.isEmpty { points.append(project(a)) }
            points.append(project(b))
        }

        for path in Dipole.paths {
            let tint: UInt32 = path.outer ? 0x57E4FC : 0x62FFCB
            let cosAngle = simd_dot(simd_normalize(path.points[path.points.count / 2]), direction)
            let alpha = opacity * (0.52 + 0.20 * CGFloat(cosAngle)) * (options.showSection ? 0.26 : 1)
            let glowInk = ink(tint, 0.13 * alpha)
            let lineInk = ink(tint, alpha)
            func flush() {
                guard !points.isEmpty else { return }
                stroke(points, glowInk, path.outer ? 4.5 : 3.25)
                stroke(points, lineInk, path.outer ? 1.4 : 1.05)
                points.removeAll(keepingCapacity: true)
            }
            for i in 1..<path.points.count {
                let a = path.points[i - 1], b = path.points[i]
                if let hidden = shadow.interval(from: a, to: b) {
                    if hidden.lowerBound > 0 {
                        segment(a, a + (b - a) * hidden.lowerBound)
                    }
                    flush()
                    if hidden.upperBound < 1 {
                        segment(a + (b - a) * hidden.upperBound, b)
                    }
                } else { segment(a, b) }
            }
            flush()
            guard options.showParticles && !options.showSection else { continue }
            // Interpolate in 3D so both eyes see the same particle.
            let phase = (Float(frame.time.truncatingRemainder(dividingBy: 3)) / 3 + path.phase)
                .truncatingRemainder(dividingBy: 1)
            let scaled = max(0, phase) * Float(path.points.count - 1)
            let i = min(path.points.count - 2, Int(scaled))
            let a = path.points[i], b = path.points[i + 1]
            let particle = a + (b - a) * (scaled - Float(i))
            guard !shadow.hides(particle) else { continue }
            let spot = project(particle)
            dot(spot, radius: 4, color: ink(tint, 0.27 * alpha))
            dot(spot, radius: 1.8, color: ink(0xE6FFF8, alpha))
        }
    }

    private static let corners: [SIMD3<Float>] = [
        [-1,-1,-1], [1,-1,-1], [1,1,-1], [-1,1,-1],
        [-1,-1,1], [1,-1,1], [1,1,1], [-1,1,1]
    ]
    private static let faces: [([Int], SIMD3<Float>, UInt32)] = [
        ([4,5,6,7], [0,0,1], 0x1A6576), ([0,3,2,1], [0,0,-1], 0x204460),
        ([1,2,6,5], [1,0,0], 0x204C6A), ([4,7,3,0], [-1,0,0], 0x244E68),
        ([3,7,6,2], [0,1,0], 0x40BDBC), ([0,1,5,4], [0,-1,0], 0x274967)
    ]

    private func body(_ center: SIMD3<Float>, _ orientation: simd_quatf, extent: SIMD3<Float>) {
        let h = extent * 0.5
        let eye = orientation.inverse.act(projection.eye - center)
        func point(_ p: SIMD3<Float>) -> CGPoint {
            projection.point(center + orientation.act(h * p))
        }
        let corners = Self.corners.map(point)
        for (indices, normal, tint) in Self.faces where simd_dot(eye - normal * h, normal) > 0 {
            let points = indices.map { corners[$0] }
            polygon(points, fill: ink(tint, opacity * 0.98), outline: ink(0x8EFAF0, opacity * 0.88))
            let inset = indices.map { point(Self.corners[$0] * 0.88 + normal * 0.12) }
            stroke(inset + [inset[0]], ink(0xCBF4FF, 0.3 * opacity), 0.85)
        }
        // Mark local +X so symmetric boxes still have a visible heading.
        if eye.y > h.y {
            let arrow: [SIMD3<Float>] = [
                [-0.52,1,-0.1], [0.12,1,-0.1], [0.12,1,-0.4], [0.62,1,0],
                [0.12,1,0.4], [0.12,1,0.1], [-0.52,1,0.1]
            ]
            polygon(arrow.map(point), fill: ink(0xDBFFF6, opacity), outline: ink(0xCCFDF8, opacity))
        }
    }

    private func wireframe(_ pose: simd_float4x4, bounds: TrackedBounds, color: CGColor, width: CGFloat, dash: [CGFloat]) {
        let world = Self.corners.map { p in
            pose.transformPoint(bounds.center + bounds.extent * 0.5 * p)
        }
        let corners = world.map(projection.point)
        let pattern = dash.map { $0 * unit }
        context.saveGState()
        defer { context.restoreGState() }
        if eye == .center {
            context.setLineDash(phase: 0, lengths: pattern)
            for i in 0..<4 {
                let j = (i + 1) % 4
                stroke([corners[i], corners[j], corners[j+4], corners[i+4]], color, width)
            }
        } else {
            let center = world.map(camera.projection(in: size).point)
            context.beginPath()
            context.addPath(Self.stereoOutline(corners: corners, center: center, pattern: pattern))
            context.setStrokeColor(color)
            context.setLineWidth(unit * width)
            Self.pathRasterizer.withLock { _ in context.strokePath() }
        }
    }

    /// Dashing by each eye's own path length introduces vertical disparity.
    /// Rectified views share depth. The same fraction of a projected segment
    /// therefore maps to one physical point in all three projections.
    static func stereoOutline(corners: [CGPoint], center: [CGPoint], pattern: [CGFloat]) -> CGPath {
        let path = CGMutablePath()
        guard corners.count == 8, center.count == 8, pattern.count == 2,
              pattern[0] > 0, pattern[1] > 0 else { return path }
        for i in 0..<4 {
            let j = (i + 1) % 4
            var drawing = true
            var remaining = pattern[0]
            path.move(to: corners[i])
            for (a, b) in [(i, j), (j, j+4), (j+4, i+4)] {
                let p = corners[a], q = corners[b]
                let length = hypot(center[b].x - center[a].x, center[b].y - center[a].y)
                var cursor: CGFloat = 0
                while cursor + remaining < length {
                    cursor += remaining
                    let u = cursor / length
                    let point = CGPoint(x: p.x + (q.x - p.x) * u, y: p.y + (q.y - p.y) * u)
                    if drawing { path.addLine(to: point) } else { path.move(to: point) }
                    drawing.toggle()
                    remaining = pattern[drawing ? 0 : 1]
                }
                if drawing { path.addLine(to: q) }
                remaining = max(0, remaining - (length - cursor))
            }
        }
        return path
    }

    private func section(_ center: SIMD3<Float>, _ rotation: simd_quatf, scale: Float) {
        let border = (0...64).map { i -> CGPoint in
            let t = Float(i) * .pi / 32
            return projection.point(center + rotation.act([cos(t),sin(t),0]) * (1.45 * scale))
        }
        polygon(border, fill: ink(0xA199FF, 0.07), outline: ink(0xC3C7FF, 0.65))
        for contour in Dipole.contours {
            var line = contour.points.map { projection.point(center + rotation.act($0 * scale)) }
            line.append(line[0])
            stroke(line, ink(0x181236, 0.84), 3.6)
            stroke(line, ink(0xCBC5FF, 0.96), 1.45)
        }
    }

    // Translucent shapes and probe glyphs on independent bitmap contexts
    // have picked up each other's colors during concurrent draws. They need
    // the same lock. Layout, projection and image work can still overlap.
    private static let pathRasterizer = Mutex(())

    private func stroke(_ points: [CGPoint], _ color: CGColor, _ width: CGFloat) {
        context.beginPath()
        context.addLines(between: points)
        context.setStrokeColor(color)
        context.setLineWidth(unit * width)
        Self.pathRasterizer.withLock { _ in context.strokePath() }
    }

    private func polygon(_ points: [CGPoint], fill: CGColor, outline: CGColor) {
        context.beginPath()
        context.addLines(between: points)
        context.closePath()
        context.setFillColor(fill)
        context.setStrokeColor(outline)
        context.setLineWidth(1.4 * unit)
        Self.pathRasterizer.withLock { _ in context.drawPath(using: .fillStroke) }
    }

    private func dot(_ point: CGPoint, radius: CGFloat, color: CGColor) {
        let r = radius * unit
        context.setFillColor(color)
        Self.pathRasterizer.withLock { _ in
            context.fillEllipse(in: .init(x: point.x - r, y: point.y - r, width: r * 2, height: r * 2))
        }
    }

    private func text(_ value: String, at point: CGPoint, size: CGFloat, color: CGColor,
                      bold: Bool = false, exportCaption: Bool = false) {
        let font = CTFontCreateWithName((bold ? "HelveticaNeue-Bold" : "HelveticaNeue-Medium") as CFString,
                                        size * unit, nil)
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: value, attributes: [
            NSAttributedString.Key(kCTFontAttributeName as String): font,
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): color
        ]))
        context.saveGState()
        context.textMatrix = .identity
        context.translateBy(x: point.x, y: point.y)
        context.scaleBy(x: 1, y: -1)
        context.textPosition = .zero
        // Opaque ink alone is insufficient. An inherited alpha or blend mode
        // can still mix colors on other bitmaps. Only the writer owns a new
        // context with default blending. Keep all probe labels synchronized.
        if exportCaption && color.alpha == 1 {
            CTLineDraw(line, context)
        } else {
            Self.pathRasterizer.withLock { _ in CTLineDraw(line, context) }
        }
        context.restoreGState()
    }

    /// Only opt in on a writer-owned bitmap with unit alpha and normal blending.
    func drawCaptions(take: SpatialTake, onExportBitmap: Bool = false) {
        let state = frame.state.trackingState
        let title = take.source == .synthetic ? "SYNTHETIC   /   \(take.kind.label.uppercased())" :
            "RECORDED POSES   /   \(take.kind.label.uppercased())"
        func label(_ string: String, x: CGFloat, y: CGFloat, size: CGFloat, color: UInt32, bold: Bool = false) {
            text(string, at: CGPoint(x: x * unit, y: y * unit), size: size, color: ink(color),
                 bold: bold, exportCaption: onExportBitmap)
        }
        label("FieldAnchor", x: 30, y: 43, size: 23, color: 0xF5F9FF, bold: true)
        label(title, x: 30, y: 65, size: 11, color: 0x95B7C8)
        let rejected = frame.rejectedObservation && state == .tracked
        label(frame.statusLabel, x: rejected ? 629 : 652, y: 43, size: rejected ? 18 : 20,
              color: rejected ? 0xFF9284 : (state == .tracked ? 0x6BE8D0 : 0xFFBD7D), bold: true)
        let age = frame.age.map { String(format: "%.0f ms old", $0 * 1000) } ?? "No pose"
        label(age, x: 652, y: 65, size: 13, color: 0x9EC6D7)
        let time = String(format: "%.2f  /  %.2f s", frame.time, take.duration)
        label(time, x: 30, y: 406, size: 16, color: 0xE5F6FB, bold: true)
        label("Display", x: 253, y: 406, size: 14, color: 0x69E4D4)
        label("Raw", x: 330, y: 406, size: 14, color: 0xFF9284)
        if take.source == .synthetic { label("Reference", x: 386, y: 406, size: 14, color: 0xFFD08A) }
        let metric = take.source == .synthetic ? frame.positionErrorMM : frame.state.correctionMM
        let name = take.source == .synthetic ? "Error" : "Correction"
        let value = metric.map { String(format: "%.1f mm", $0) } ?? "–"
        if rejected, let angle = frame.state.angleCorrectionDegrees, angle > 15 {
            label(String(format: "Angle correction   %.1f°", angle), x: 565, y: 406, size: 16, color: 0xFF9284, bold: true)
        } else {
            label("\(name)   \(value)", x: 595, y: 406, size: 16, color: 0xF5F9FF, bold: true)
        }
        let y = 424 * unit
        let end = (30 + 740 * CGFloat(frame.time / take.duration)) * unit
        stroke([CGPoint(x: 30 * unit, y: y), CGPoint(x: 770 * unit, y: y)], ink(0x365066), 3.5)
        stroke([CGPoint(x: 30 * unit, y: y), CGPoint(x: end, y: y)], ink(0x62DCD4), 3.5)
    }
}
