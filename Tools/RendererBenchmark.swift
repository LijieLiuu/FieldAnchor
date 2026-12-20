import Foundation
import Metal
import RealityKit

// Minimal equivalents of the two retired inputs consumed by b50b556.
// The old renderer only reads these values for synthetic replay.
struct TrackingRuntimeSummary {
    let inputMode = TrackingInputMode.replayScenario
    let isSyntheticInput = true
}
enum ValidationMode { case normalField, diagnosticsOnly }

/// Measure only CPU wall time spent updating an unattached RealityKit hierarchy.
/// No filter sampling, asset loading, draw calls or simulated device frame rates.
@main @MainActor
struct RendererBenchmark {
    static let repetitions = 20
    static let rounds = 7

    static func main() async throws {
        guard MTLCreateSystemDefaultDevice() != nil else {
            FileHandle.standardError.write(Data("RealityKit requires access to a Metal device.\n".utf8))
            exit(1)
        }
        let original = ArchivedFieldRenderer()
        let current = FieldRenderer()
        let owner = UUID()
        current.mount(owner)
        await original.loadPreferredFieldVisualIfNeeded()
        await current.loadPreferredFieldVisualIfNeeded(for: owner)
        guard original.fieldVisualSourceName.lowercased().contains("(usdz)"),
              current.fieldVisualSourceName.lowercased().contains("(usdz)"), current.geometryError == nil else {
            FileHandle.standardError.write(Data("Both renderers must load the same particle USDZ.\n".utf8))
            exit(1)
        }

        let runtime = TrackingRuntimeSummary()
        let options = StageOptions()
        var archivedDefaults = DebugOptions()
        archivedDefaults.showRawAnchorGizmo = true
        archivedDefaults.showDisplayAnchorGizmo = true
        archivedDefaults.showRawPoseGhost = true
        archivedDefaults.showAttachmentOffsetMarker = true
        archivedDefaults.showFieldMountMarker = true

        print("case,scenario,renderer,run,updates,total_ms,us_per_update")
        for name in ["matched_clean", "matched_occlusion", "matched_trails", "matched_paused", "default_visuals"] {
            let scenario: TrackingScenario = name == "matched_clean" ? .steadyOrbit : .hiddenStop
            let replay = PreparedReplay(try scenario.makeTake())
            let frames = (0..<720).map { index in
                let time = (Double(index) * 1e6 / 90).rounded() / 1e6
                return replay.sample(at: name == "matched_paused" ? 1.5 : time)
            }
            let defaults = name == "default_visuals"
            var debug = DebugOptions()
            debug.showRawTrail = name == "matched_trails"
            debug.showDisplayTrail = name == "matched_trails"
            let oldDebug = defaults ? archivedDefaults : debug

            // Match the USDZ, toggles and poses. The current renderer throttles
            // trails to 30 Hz and hides stale content sooner. The last case
            // compares each app's own default visuals on the occlusion trace.
            func archivedPass() {
                for frame in frames {
                    original.update(state: frame.state, debugOptions: oldDebug, runtimeSummary: runtime,
                                    validationMode: .normalField, now: frame.time)
                }
            }
            func currentPass() {
                for frame in frames {
                    current.update(state: frame.state, debugOptions: debug, options: options,
                                   isSynthetic: true, lossDuration: replay.parameters.temporaryLossDuration,
                                   analytic: defaults, now: frame.time, reference: defaults ? frame.reference : nil)
                }
            }
            archivedPass()
            currentPass()
            let count = repetitions * frames.count
            for i in 1...rounds {
                // Alternate order to reduce bias from shared load and CPU frequency changes.
                for archived in [i.isMultiple(of: 2), !i.isMultiple(of: 2)] {
                    let start = DispatchTime.now().uptimeNanoseconds
                    for _ in 0..<repetitions {
                        if archived { archivedPass() } else { currentPass() }
                    }
                    let elapsed = Double(DispatchTime.now().uptimeNanoseconds - start)
                    let renderer = archived ? "b50b556" : "current"
                    print("\(name),\(scenario.rawValue),\(renderer),\(i),\(count),\(elapsed / 1e6),\(elapsed / 1e3 / Double(count))")
                }
            }
        }
    }
}
