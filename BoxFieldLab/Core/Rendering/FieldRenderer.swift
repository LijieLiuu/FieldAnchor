import RealityKit
#if os(macOS)
import AppKit
private typealias FieldColor = NSColor
#else
import UIKit
private typealias FieldColor = UIColor
#endif

/// The raw pose, display pose and optional known reference each own one transform.
/// All field geometry and pins live under the display pose in object-local space.
@MainActor
final class FieldRenderer {
    let rootEntity = Entity()
    private(set) var section = Entity()
    private var hasOfferedProbeActions = false
    let occlusion = ReferenceOcclusion()
    private(set) var presentation: UUID?
    private(set) var fieldVisualSourceName = "Particle trace not loaded"
    private(set) var geometryError: String?
    var reduceMotion = false

    private let rawAnchor = Entity()
    private let displayAnchor = Entity()
    private let mountPoint = Entity()
    private let normalizedField = Entity()
    private let dipole = Entity()
    private let externalField = Entity()
    private let rawTrail = Trail(color: .systemRed)
    private let displayTrail = Trail(color: .systemMint)

    // Construct meshes only when an immersive scene first needs them.
    private lazy var unitBox = MeshResource.generateBox(size: 1)
    private lazy var markerMesh = MeshResource.generateSphere(radius: 0.046)
    private lazy var probes = [FieldColor.systemOrange, FieldColor.systemPurple].map {
        ModelEntity(mesh: markerMesh, materials: [UnlitMaterial(color: $0)])
    }
    private lazy var rawGizmo = makeAxisGizmo(scale: 0.12)
    private lazy var displayGizmo = makeAxisGizmo(scale: 0.09, thickness: 0.003)
    private let bounds = ModelEntity()
    private let referenceBox = ModelEntity()
    private let heading = ModelEntity()
    private lazy var referenceDot = ModelEntity(mesh: markerMesh, materials: [UnlitMaterial(color: .systemOrange)])
    private lazy var rawGhost = ghostBox(.systemRed, opacity: 0.16)
    private lazy var displayGhost = ghostBox(.systemMint, opacity: 0.22)
    private lazy var offset = ModelEntity(mesh: unitBox, materials: [UnlitMaterial(color: .yellow)])
    private lazy var mountMarker = ModelEntity(
        mesh: .generateSphere(radius: 0.012), materials: [UnlitMaterial(color: .yellow)]
    )

    private var built = false
    private var externalLoaded = false
    private var fallbackLoaded = false
    private var lastRaw: simd_float4x4?
    private var lastRawBounds: TrackedBounds?
    private var lastDisplay: simd_float4x4?
    private var lastReference: simd_float4x4?
    private var lastOpacity: Float?
    private var inspecting = false
    private var lastLayout: Layout?
    private var placement = ReplayPlacement.identity
    private var lastTime: Double?
    private var lastFallbackTime: Double?
    private var inspection: Inspection?

    private struct Layout: Equatable {
        let center: SIMD3<Float>
        let extent: SIMD3<Float>
        let kind: TrackedObjectKind
        let synthetic: Bool
        let elevatedFallback: Bool
    }

    func mount(_ owner: UUID) {
        presentation = owner
        if !built {
            configureHierarchy()
            built = true
        }
        reset()
    }

    func unmount() {
        presentation = nil
        reset()
        // Keep small procedural meshes for remounts. The optional USD hierarchy
        // can be tens of megabytes and should not survive a closed space.
        externalField.children.removeAll()
        externalField.orientation = simd_quatf()
        externalLoaded = false
        fallbackLoaded = false
        fieldVisualSourceName = "Particle trace not loaded"
    }

    func reset(keepingReferenceGeometry: Bool = false) {
        occlusion.clear(keepingGeometry: keepingReferenceGeometry)
        rootEntity.isEnabled = false
        describeInspection(nil)
        lastRaw = nil
        lastRawBounds = nil
        lastDisplay = nil
        lastReference = nil
        lastOpacity = nil
        lastTime = nil
        lastFallbackTime = nil
        lastLayout = nil
        rawTrail.clear()
        displayTrail.clear()
    }

    func updateOcclusion(frame: ReplayFrame, anchorID: UUID?, options: StageOptions, analytic: Bool,
                         source: (TrackedObjectKind) -> URL?) {
        let inspectingField = options.showSection || (analytic && !options.probes.isEmpty)
        let available = analytic ? !dipole.children.isEmpty : (externalLoaded || fallbackLoaded)
        occlusion.update(owner: presentation, anchorID: anchorID, frame: frame,
                         fieldVisible: available && options.showField && !inspectingField,
                         under: rootEntity, source: source)
    }

    func loadPreferredFieldVisualIfNeeded(
        for owner: UUID,
        locate: (String) -> URL? = { ext in
            Bundle.main.url(forResource: "ParticleField", withExtension: ext,
                            subdirectory: "EffectAssets/demo_static_trim")
        }
    ) async {
        guard presentation == owner, !externalLoaded, !fallbackLoaded else { return }
        var failures: [String] = []
        for ext in ["usdz", "usda"] {
            guard presentation == owner, !Task.isCancelled else { return }
            guard let url = locate(ext) else {
                failures.append("\(ext) missing")
                continue
            }
            do {
                let loaded = try await Entity(contentsOf: url)
                guard presentation == owner, !Task.isCancelled, !externalLoaded, !fallbackLoaded else { return }
                let bounds = loaded.visualBounds(recursive: true, relativeTo: nil)
                let size = bounds.extents.max()
                guard size.isFinite, size > 0.0001, simd_length(bounds.center).isFinite else {
                    failures.append("\(ext) has invalid bounds")
                    continue
                }
                // Center above the object as in the original particle trace. Move
                // a wrapper so translations authored inside the USD stay intact.
                let normalized = Entity()
                let centered = Entity()
                centered.position = -bounds.center + [0, bounds.extents.y * 0.22, 0]
                centered.addChild(loaded)
                normalized.scale = .init(repeating: 1 / size)
                normalized.addChild(centered)
                externalField.addChild(normalized)
                externalLoaded = true
                fieldVisualSourceName = "Particle trace (\(ext.uppercased()))"
                return
            } catch {
                failures.append("\(ext) failed to load")
            }
        }
        guard presentation == owner, !Task.isCancelled, !externalLoaded, !fallbackLoaded else { return }
        fallbackLoaded = true
        externalField.addChild(makeMagneticFieldModel())
        fieldVisualSourceName = "Procedural fallback • " + failures.joined(separator: ", ")
    }

    func update(
        state: StabilizedTrackedState, debugOptions debug: DebugOptions, options: StageOptions,
        isSynthetic: Bool, lossDuration: Double, analytic: Bool, now: TimeInterval,
        reference: simd_float4x4? = nil, placement requested: ReplayPlacement = .identity
    ) {
        guard built, presentation != nil else { return }
        let placement = isSynthetic ? requested : .identity
        if self.placement != placement {
            rootEntity.transform = Transform(scale: .init(repeating: placement.scale), rotation: simd_quatf(),
                                             translation: placement.translation)
            self.placement = placement
            rawTrail.clear()
            displayTrail.clear()
        }
        if let lastTime, now < lastTime || now - lastTime > 0.25 {
            rawTrail.clear()
            displayTrail.clear()
        }
        lastTime = now
        let showReference = options.showReference && reference != nil
        guard state.hasPose || showReference else {
            if rootEntity.isEnabled { reset() }
            return
        }
        let layout = Layout(center: state.referenceBounds.center, extent: state.referenceBounds.extent,
                            kind: state.kind, synthetic: isSynthetic, elevatedFallback: !analytic && fallbackLoaded)
        if lastLayout != layout {
            sizeGeometry(layout)
            lastLayout = layout
        }
        rootEntity.show(true)
        let tracked = state.trackingState == .tracked
        let opacity = state.opacity(lossDuration: lossDuration)
        let visible = state.hasPose && opacity > 0
        rawAnchor.show(tracked && options.showRaw)
        displayAnchor.show(visible)
        if lastOpacity != opacity {
            displayAnchor.components.set(OpacityComponent(opacity: opacity))
            lastOpacity = opacity
        }
        if let reference, showReference {
            referenceDot.show(true)
            if reference != lastReference {
                let center = reference.transformPoint(layout.center)
                referenceDot.position = center
                referenceBox.transform = Transform(scale: layout.extent, rotation: simd_quatf(reference),
                                                   translation: center)
                lastReference = reference
            }
            // A synthetic reference remains available through total loss. Real
            // observations never supply this transform.
            let display = state.displayWorldTransform
            let alignment = abs(simd_dot(simd_quatf(reference).vector, simd_quatf(display).vector))
            referenceBox.show(!tracked || simd_distance(reference.translation, display.translation) > 0.0007 ||
                              simd_distance(reference.transformPoint(layout.center), display.transformPoint(layout.center)) > 0.0007 ||
                              alignment < cos(0.6 * .pi / 360))
        } else {
            referenceBox.show(false)
            referenceDot.show(false)
        }
        guard visible else {
            describeInspection(nil)
            rawTrail.clear()
            displayTrail.clear()
            return
        }

        if tracked && options.showRaw && state.rawWorldTransform != lastRaw {
            rawAnchor.transform = Transform(matrix: state.rawWorldTransform)
            lastRaw = state.rawWorldTransform
        }
        if tracked && options.showRaw && lastRawBounds != state.rawBounds {
            for box in [bounds, rawGhost] {
                box.position = state.rawBounds.center
                box.scale = state.rawBounds.extent
            }
            lastRawBounds = state.rawBounds
        }
        if state.displayWorldTransform != lastDisplay {
            displayAnchor.transform = Transform(matrix: state.displayWorldTransform)
            lastDisplay = state.displayWorldTransform
        }

        bounds.show(debug.showBoundingBox)
        rawGizmo.show(debug.showRawAnchorGizmo)
        rawGhost.show(debug.showRawPoseGhost)
        displayGizmo.show(debug.showDisplayAnchorGizmo)
        displayGhost.show(debug.showDisplayPoseGhost)
        heading.show(debug.showDisplayPoseGhost)
        offset.show(debug.showAttachmentOffsetMarker && simd_length_squared(mountPoint.position) > 1e-8)
        mountMarker.show(debug.showFieldMountMarker)
        dipole.show(options.showField && analytic)
        // Keep the surrounding flux quiet while picking points, including
        // during a brief fade. Only change components when the mode changes.
        if inspecting != options.showSection {
            inspecting = options.showSection
            if inspecting { dipole.components.set(OpacityComponent(opacity: 0.26)) }
            else { dipole.components.remove(OpacityComponent.self) }
        }
        externalField.show(options.showField && !analytic && (externalLoaded || fallbackLoaded))
        // Freeze just the decorative spin. Its parent must still follow
        // the object, including when the person turns on Reduce Motion.
        if layout.elevatedFallback && options.showField && !reduceMotion && lastFallbackTime != now {
            lastFallbackTime = now
            // Absolute time prevents spin while paused and drift after a seek.
            externalField.orientation = simd_quatf(angle: Float((now * 0.35).truncatingRemainder(dividingBy: 2 * .pi)),
                                                  axis: [0, 1, 0])
        }
        let showSection = options.showSection && tracked
        section.show(showSection)
        for (index, pin) in probes.enumerated() {
            let exists = analytic && options.probes.indices.contains(index)
            pin.show(exists)
            if exists && pin.position != options.probes[index].local {
                pin.position = options.probes[index].local
            }
        }
        if analytic && (showSection || !options.probes.isEmpty) {
            let mode: Inspection.Mode = !tracked ? .predicted : showSection ? .editing : .readOnly
            describeInspection(Inspection(mode: mode, probes: options.probes))
        } else { describeInspection(nil) }

        if debug.showRawTrail && options.showRaw && tracked, let rawTime = state.rawTimestamp {
            rawTrail.append(state.rawWorldTransform.transformPoint(state.rawBounds.center), at: rawTime, opacity: 1)
        } else { rawTrail.clear() }
        if debug.showDisplayTrail {
            displayTrail.append(state.displayWorldTransform.transformPoint(layout.center), at: now, opacity: opacity)
        } else { displayTrail.clear() }
    }

    private func sizeGeometry(_ layout: Layout) {
        // Extents are already in anchor axes, including tilted phones. Apply
        // the object's full rotation once, at the parent, without swapping axes.
        for box in [displayGhost, heading] {
            box.position = layout.center
            box.scale = layout.extent
        }
        lastReference = nil
        let width = layout.extent.max()
        referenceDot.scale = .init(repeating: width * 0.7)
        normalizedField.position = layout.center
        normalizedField.scale = .init(repeating: width)
        let spec = FieldAttachmentSpec.forKind(layout.kind)
        var anchor = layout.center
        if layout.elevatedFallback { anchor += spec.localOffset + [0, layout.extent.y * 0.5, 0] }
        mountPoint.position = anchor
        let length = simd_length(anchor)
        offset.position = anchor * 0.5
        offset.scale = [0.004, max(length, 0.001), 0.004]
        if length > 0.0001 { offset.orientation = simd_quatf(from: [0, 1, 0], to: anchor / length) }
        let scale = layout.elevatedFallback
            ? spec.fallbackScale(width: width, synthetic: layout.synthetic)
            : FieldAttachmentSpec.particleScale(width)
        externalField.scale = .init(repeating: scale)
    }

    private func configureHierarchy() {
        rootEntity.name = "FieldAnchor"
        rawAnchor.name = "Observation"
        displayAnchor.name = "Display"
        mountPoint.name = "Mount"
        normalizedField.name = "Object-local field"
        referenceBox.name = "Synthetic reference"
        externalField.name = "Particle trace"
        rawTrail.root.name = "Raw trail"
        displayTrail.root.name = "Display trail"
        for node in [rawAnchor, displayAnchor, referenceBox, referenceDot, rawTrail.root, displayTrail.root] {
            rootEntity.addChild(node)
        }
        for node in [rawGizmo, bounds, rawGhost] { rawAnchor.addChild(node) }
        for node in [displayGhost, heading, normalizedField, mountPoint, offset] { displayAnchor.addChild(node) }
        for node in [displayGizmo, mountMarker, externalField] { mountPoint.addChild(node) }
        normalizedField.addChild(dipole)
        normalizedField.addChild(section)
        for (pin, label) in zip(probes, ["A", "B"]) {
            pin.name = "Probe " + label
            pin.components.set(BillboardComponent())
            let text = MeshResource.generateText(label, extrusionDepth: 0.04, font: .boldSystemFont(ofSize: 12))
            let glyph = ModelEntity(mesh: text, materials: [UnlitMaterial(color: .black)])
            let scale = 0.052 / max(text.bounds.extents.y, 0.001)
            glyph.scale = .init(repeating: scale)
            glyph.position = SIMD3<Float>(0, 0, 0.049) - text.bounds.center * scale
            pin.addChild(glyph)
            normalizedField.addChild(pin)
        }
        configureSection()

        do {
            let wire = try FieldMesh.box()
            bounds.model = ModelComponent(mesh: wire, materials: [UnlitMaterial(color: .systemRed)])
            referenceBox.model = ModelComponent(mesh: wire, materials: [UnlitMaterial(color: .systemOrange)])
            let lines = ModelEntity(mesh: try FieldMesh.flux(), materials: [
                UnlitMaterial(color: .systemCyan), UnlitMaterial(color: .systemMint)
            ])
            lines.name = "Dipole lines"
            dipole.addChild(lines)
            var white = UnlitMaterial(color: .white)
            white.faceCulling = .none
            heading.model = ModelComponent(mesh: try FieldMesh.heading(), materials: [white])
        } catch {
            geometryError = "Unable to build the analytic field. Switch to the particle trace."
        }
    }

    private func configureSection() {
        section.name = "XY inspection section"
        let disk = ModelEntity(mesh: .generateCylinder(height: 0.004, radius: 1.45),
                               materials: [UnlitMaterial(color: .systemPurple)])
        disk.orientation = simd_quatf(angle: .pi / 2, axis: [1, 0, 0])
        disk.components.set(OpacityComponent(opacity: 0.16))
        section.addChild(disk)
        do {
            var edge = UnlitMaterial(color: FieldColor(red: 0.094, green: 0.071, blue: 0.212, alpha: 1))
            var core = UnlitMaterial(color: FieldColor(red: 0.796, green: 0.773, blue: 1, alpha: 1))
            edge.faceCulling = .none
            core.faceCulling = .none
            let contours = ModelEntity(mesh: try FieldMesh.contours(), materials: [edge, core])
            contours.name = "Dipole contours"
            section.addChild(contours)
        } catch {
            geometryError = "Couldn’t draw the section contours. Probe readings remain available."
        }
        // Keep local Z normal to this section. Its thin collision hull is for
        // spatial input only, with physics interactions disabled.
        var hull: [SIMD3<Float>] = []
        for i in 0..<32 {
            let angle = Float(i) * .pi / 16
            let xy = SIMD2<Float>(cos(angle), sin(angle)) * 1.45
            hull.append(SIMD3(xy, 0.005))
            hull.append(SIMD3(xy, -0.005))
        }
        var collision = CollisionComponent(shapes: [.generateConvex(from: hull)])
        collision.filter = CollisionFilter(group: [], mask: [])
        section.components.set(collision)
        section.components.set(InputTargetComponent())
        #if os(visionOS)
        section.components.set(HoverEffectComponent())
        #endif
    }

    // Accessibility follows the object-local measurements. Neither a camera
    // orbit nor a changing anchor pose requires new labels or scene elements.
    private struct Inspection: Equatable {
        enum Mode { case editing, readOnly, predicted }
        let mode: Mode
        let probes: [FieldProbe]
        static let examples: LocalizedStringResource = "Place example probes"
        static let perpendicular: LocalizedStringResource = "Place B a quarter turn from A"
        static let clear: LocalizedStringResource = "Clear probes"

        var section: AccessibilityComponent {
            var item = AccessibilityComponent()
            item.isAccessibilityElement = true
            item.label = "Dipole field section"
            switch probes.count {
            case 0:
                item.value = "No probes placed"
                item.customActions = [Self.examples]
            case 1:
                item.value = "Probe A placed"
                item.customActions = [Self.perpendicular, Self.clear]
            default:
                let ratio = probes[0].magnitude / probes[1].magnitude
                item.value = "Modeled magnitude of A divided by B, \(ratio, format: .number.precision(.significantDigits(1...3)))"
                item.customActions = [Self.clear]
            }
            return item
        }

        func pin(_ index: Int) -> AccessibilityComponent {
            let probe = probes[index]
            var item = AccessibilityComponent()
            item.isAccessibilityElement = true
            item.label = index == 0 ? "Probe A" : "Probe B"
            let radius = simd_length(probe.local)
            let length = FloatingPointFormatStyle<Float>.number.precision(.fractionLength(2))
            let value = FloatingPointFormatStyle<Float>.number.precision(.fractionLength(3))
            item.value = "Radius \(radius, format: length) object lengths. Modeled magnitude \(probe.magnitude, format: value) relative units."
            let x = probe.local.x == 0 ? Float.zero : probe.local.x
            let y = probe.local.y == 0 ? Float.zero : probe.local.y
            let coordinates: LocalizedStringResource = "X \(x, format: length), Y \(y, format: length)"
            item.customContent = [.init(label: "Local coordinates", value: coordinates, importance: .default)]
            if mode == .editing {
                #if os(visionOS)
                item.traits = [.adjustable]
                #endif
                if probe.steppingRadius(outward: true) != nil { item.systemActions.insert(.increment) }
                if probe.steppingRadius(outward: false) != nil { item.systemActions.insert(.decrement) }
            } else if mode == .predicted {
                item.customContent.append(.init(label: "Pose", value: "Predicted", importance: .high))
            }
            return item
        }
    }

    /// A queued accessibility event identifies its entity, even when the
    /// replacement object presents the very same actions and pin values.
    /// Keep the scene and its mesh resources, but retire those input targets.
    func retireProbeTargets() {
        guard hasOfferedProbeActions else { return }
        hasOfferedProbeActions = false
        describeInspection(nil)
        func replace<T: Entity>(_ target: T) -> T {
            target.isEnabled = false
            let replacement = target.clone(recursive: true)
            target.removeFromParent()
            normalizedField.addChild(replacement)
            return replacement
        }
        section = replace(section)
        probes = probes.map(replace)
    }

    private func describeInspection(_ next: Inspection?) {
        guard inspection != next else { return }
        let prior = inspection
        inspection = next
        if let next, next.mode == .editing {
            hasOfferedProbeActions = true
            section.components.set(next.section)
        } else if prior?.mode == .editing {
            section.components.remove(AccessibilityComponent.self)
        }
        for (index, pin) in probes.enumerated() {
            let existed = prior?.probes.indices.contains(index) == true
            if let next, next.probes.indices.contains(index) {
                if existed, prior?.mode == next.mode, prior?.probes[index] == next.probes[index] { continue }
                pin.components.set(next.pin(index))
            } else if existed {
                pin.components.remove(AccessibilityComponent.self)
            }
        }
    }

    enum ProbeInput {
        case custom(LocalizedStringResource)
        case increment, decrement
    }

    enum ProbeEdit: Equatable {
        case examples, clear
        case set(Int, FieldProbe)
    }

    /// Ignore detached controls and changes another window has made to the
    /// inspected pair that have not reached the scene yet.
    func probeEdit(_ input: ProbeInput, on entity: Entity, owner: UUID, options: StageOptions) -> ProbeEdit? {
        guard presentation == owner, options.showSection, section.isEnabledInHierarchy,
              entity.isEnabledInHierarchy, let inspection, inspection.mode == .editing,
              inspection.probes == options.probes else { return nil }
        switch input {
        case let .custom(key):
            guard entity === section else { return nil }
            if options.probes.isEmpty { return key.key == Inspection.examples.key ? .examples : nil }
            if key.key == Inspection.perpendicular.key, options.probes.count == 1 {
                let a = options.probes[0].local
                guard let b = FieldProbe([-a.y, a.x, 0]) else { return nil }
                return .set(1, b)
            }
            return key.key == Inspection.clear.key ? .clear : nil
        case .increment, .decrement:
            guard let index = probes.firstIndex(where: { $0 === entity }),
                  options.probes.indices.contains(index) else { return nil }
            let outward = if case .increment = input { true } else { false }
            guard let next = options.probes[index].steppingRadius(outward: outward) else { return nil }
            return .set(index, next)
        }
    }

    private func ghostBox(_ color: FieldColor, opacity: Float) -> ModelEntity {
        let box = ModelEntity(mesh: unitBox, materials: [UnlitMaterial(color: color)])
        box.components.set(OpacityComponent(opacity: opacity))
        return box
    }

    private func makeAxisGizmo(scale: Float, thickness: Float = 0.005) -> Entity {
        let gizmo = Entity()

        let xAxis = ModelEntity(
            mesh: .generateBox(size: SIMD3<Float>(scale, thickness, thickness)),
            materials: [SimpleMaterial(color: .red, isMetallic: false)]
        )
        xAxis.position = SIMD3<Float>(scale * 0.5, 0, 0)

        let yAxis = ModelEntity(
            mesh: .generateBox(size: SIMD3<Float>(thickness, scale, thickness)),
            materials: [SimpleMaterial(color: .green, isMetallic: false)]
        )
        yAxis.position = SIMD3<Float>(0, scale * 0.5, 0)

        let zAxis = ModelEntity(
            mesh: .generateBox(size: SIMD3<Float>(thickness, thickness, scale)),
            materials: [SimpleMaterial(color: .blue, isMetallic: false)]
        )
        zAxis.position = SIMD3<Float>(0, 0, scale * 0.5)

        gizmo.addChild(xAxis)
        gizmo.addChild(yAxis)
        gizmo.addChild(zAxis)
        return gizmo
    }

    private func makeMagneticFieldModel() -> Entity {
        let root = Entity()

        let core = ModelEntity(
            mesh: .generateCylinder(height: 0.12, radius: 0.012),
            materials: [SimpleMaterial(color: .orange, roughness: 0.2, isMetallic: true)]
        )
        core.position = SIMD3<Float>(0, 0.06, 0)
        root.addChild(core)

        let ringHeights: [Float] = [0.02, 0.06, 0.10]
        for (index, height) in ringHeights.enumerated() {
            let radiusX: Float = 0.09 + Float(index) * 0.04
            let radiusZ: Float = 0.05 + Float(index) * 0.025
            let orbit = Entity()
            orbit.position = SIMD3<Float>(0, height, 0)

            for step in 0..<18 {
                let angle = (Float(step) / 18.0) * (.pi * 2)
                let point = ModelEntity(
                    mesh: .generateSphere(radius: 0.006),
                    materials: [SimpleMaterial(color: .cyan, roughness: 0.35, isMetallic: false)]
                )
                point.position = SIMD3<Float>(cos(angle) * radiusX, 0, sin(angle) * radiusZ)
                orbit.addChild(point)
            }

            root.addChild(orbit)
        }

        return root
    }
}

private extension FieldProbe {
    /// Match the numeric editor's annulus. Scaling at a diagonal can round a
    /// boundary point just outside the allowed radius. Retry slightly inside.
    func steppingRadius(outward: Bool) -> FieldProbe? {
        let radius = simd_length(local)
        let target: Float = min(1.45, max(0.1, radius + (outward ? 0.1 : -0.1)))
        guard abs(radius - target) > 1e-6 else { return nil }
        let direction = local / radius
        return FieldProbe(direction * target) ??
            FieldProbe(direction * (outward ? target.nextDown.nextDown : target.nextUp.nextUp))
    }
}

private extension Entity {
    func show(_ visible: Bool) {
        if isEnabled != visible { isEnabled = visible }
    }
}

/// Bounded history, allocated only if diagnostics turn it on. The ring assigns
/// age by marker index, so there are no per-frame arrays or material changes.
@MainActor
private final class Trail {
    let root = Entity()
    private let color: FieldColor
    private var markers: [ModelEntity] = []
    private var positions = [SIMD3<Float>](repeating: .zero, count: 18)
    private var cursor = 0
    private var count = 0
    private var previous: Double?
    private var lastOpacity: Float?

    init(color: FieldColor) {
        self.color = color
        root.isEnabled = false
    }

    func clear() {
        guard count > 0 else { return }
        root.isEnabled = false
        count = 0
        previous = nil
    }

    func append(_ position: SIMD3<Float>, at time: Double, opacity: Float) {
        if markers.isEmpty {
            let mesh = MeshResource.generateSphere(radius: 0.004)
            let material = UnlitMaterial(color: color)
            for i in positions.indices {
                let dot = ModelEntity(mesh: mesh, materials: [material])
                dot.components.set(OpacityComponent(opacity: 0.85 - Float(i) * 0.04))
                markers.append(dot)
                root.addChild(dot)
            }
        }
        if lastOpacity != opacity {
            root.components.set(OpacityComponent(opacity: opacity))
            lastOpacity = opacity
        }
        if let previous, time >= previous && time - previous < 1.0 / 30 - 0.00001 { return }
        previous = time
        cursor = (cursor + 1) % positions.count
        positions[cursor] = position
        count = min(count + 1, markers.count)
        root.show(true)
        for (i, marker) in markers.enumerated() {
            marker.show(i < count)
            if i < count { marker.position = positions[(cursor - i + positions.count) % positions.count] }
        }
    }
}

/// Batch all meridians into a single mesh with two material groups. A dipole
/// meridian lies in one plane, so its binormal is constant and never twists.
private struct FieldMesh {
    private var positions: [SIMD3<Float>] = []
    private var normals: [SIMD3<Float>] = []
    private var indices: [UInt32] = []

    @MainActor static func flux() throws -> MeshResource {
        let descriptors = [true, false].map { outer in
            var mesh = FieldMesh()
            for path in Dipole.paths where path.outer == outer {
                let radial = path.points[path.points.count / 2]
                let binormal = simd_normalize(simd_cross(Dipole.axis, radial))
                mesh.addTube(path.points, binormal: binormal, radius: outer ? 0.006 : 0.0045)
            }
            return mesh.descriptor(name: outer ? "Outer" : "Inner", material: outer ? 0 : 1)
        }
        return try MeshResource.generate(from: descriptors)
    }

    /// Double-sided ribbons share their edges with a dark border so the
    /// lines stay legible against both dark and bright surroundings. Wrap
    /// the indices at the seam rather than overlapping translucent strokes.
    @MainActor static func contours() throws -> MeshResource {
        var mesh = FieldMesh()
        var materials: [UInt32] = []
        for contour in Dipole.contours {
            let points = contour.points
            let base = UInt32(mesh.positions.count)
            for i in points.indices {
                let next = (i + 1) % points.count
                let previous = (i + points.count - 1) % points.count
                let tangent = simd_normalize(points[next] - points[previous])
                let outward = SIMD3(tangent.y, -tangent.x, 0)
                for offset: Float in [-0.017, -0.007, 0.007, 0.017] {
                    mesh.positions.append(points[i] + outward * offset)
                    mesh.normals.append([0, 0, 1])
                }
                for band: UInt32 in 0..<3 {
                    let a = base + UInt32(i) * 4 + band
                    let b = base + UInt32(next) * 4 + band
                    mesh.indices.append(contentsOf: [a, a+1, b, b, a+1, b+1])
                    let slot: UInt32 = band == 1 ? 1 : 0
                    materials.append(contentsOf: [slot, slot])
                }
            }
        }
        var descriptor = mesh.descriptor(name: "Contours", material: 0)
        descriptor.materials = .perFace(materials)
        return try MeshResource.generate(from: [descriptor])
    }

    /// Mark local +X on the upper face, matching the movie's direction arrow.
    @MainActor static func heading() throws -> MeshResource {
        var descriptor = MeshDescriptor(name: "Heading")
        let vertices: [SIMD3<Float>] = [
            [-0.26, 0.51, -0.05], [0.06, 0.51, -0.05], [0.06, 0.51, -0.2], [0.31, 0.51, 0],
            [0.06, 0.51, 0.2], [0.06, 0.51, 0.05], [-0.26, 0.51, 0.05]
        ]
        descriptor.positions = MeshBuffer(vertices)
        descriptor.primitives = .triangles([0, 6, 1, 1, 6, 5, 2, 4, 3])
        return try MeshResource.generate(from: [descriptor])
    }

    @MainActor static func box() throws -> MeshResource {
        var mesh = FieldMesh()
        let axes: [SIMD3<Float>] = [[1, 0, 0], [0, 1, 0], [0, 0, 1]]
        for i in axes.indices {
            let u = axes[(i + 1) % 3]
            let v = axes[(i + 2) % 3]
            let edge = axes[i] * 0.5
            for a: Float in [-0.5, 0.5] {
                for b: Float in [-0.5, 0.5] {
                    let center = u * a + v * b
                    mesh.addTube([center - edge, center + edge], binormal: u, radius: 0.007)
                }
            }
        }
        return try MeshResource.generate(from: [mesh.descriptor(name: "Wireframe", material: 0)])
    }

    private mutating func addTube(_ path: [SIMD3<Float>], binormal: SIMD3<Float>, radius: Float) {
        let sides: UInt32 = 6
        for i in path.indices {
            let tangent = simd_normalize(path[min(i + 1, path.count - 1)] - path[max(i - 1, 0)])
            let normal = simd_cross(tangent, binormal)
            let start = UInt32(positions.count)
            for j in 0..<sides {
                let angle = Float(j) * 2 * .pi / Float(sides)
                let n = binormal * cos(angle) + normal * sin(angle)
                positions.append(path[i] + n * radius)
                normals.append(n)
                if i > 0 {
                    let a = start + j
                    let b = start + (j + 1) % sides
                    indices.append(contentsOf: [a - sides, b - sides, a, a, b - sides, b])
                }
            }
        }
    }

    private func descriptor(name: String, material: UInt32) -> MeshDescriptor {
        var descriptor = MeshDescriptor(name: name)
        descriptor.positions = MeshBuffer(positions)
        descriptor.normals = MeshBuffer(normals)
        descriptor.primitives = .triangles(indices)
        descriptor.materials = .allFaces(material)
        return descriptor
    }
}
