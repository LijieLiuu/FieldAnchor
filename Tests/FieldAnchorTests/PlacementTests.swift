import Foundation
import Testing
import simd
@testable import FieldAnchor

private func longReplay() throws -> PreparedReplay {
    func slide(_ index: Int) -> RawTrackedObservation {
        observation(Double(index) / 30, kind: .phone,
                    transform: .worldUp(position: [0, 0, Float(index) / 100], yaw: 0))
    }
    var recorder = try TakeRecorder(first: slide(0), parameters: .defaults)
    for i in 1...150 { try recorder.append(slide(i)) }
    return PreparedReplay(try recorder.finish(at: 5))
}

@Suite("Immersive replay placement")
struct PlacementTests {
    @Test(arguments: TrackingScenario.allCases)
    func builtInTakesRemainAtOneToOneScale(_ scenario: TrackingScenario) throws {
        let fit = ReplayPlacement(try scenario.makeTake())
        #expect(fit == .identity)
        #expect(fit.label == nil)
    }

    @Test @MainActor func stageFitsAnEntireRecordingWithoutChangingTheData() throws {
        let replay = try longReplay()
        let fit = ReplayPlacement(replay.take)
        let before = try replay.take.encode()
        let studio = AppModel()
        studio.install(replay, name: "Travel")
        #expect(studio.replayPlacement == fit)
        #expect(fit.scale < 1 && fit.scale > 0)
        #expect(fit.label?.contains("%") == true)
        let originalEnd = replay.sample(at: 5).state.rawWorldTransform.translation
        #expect(originalEnd.z > 0)
        for i in 0...450 {
            let state = replay.sample(at: Double(i) / 90).state
            for pose in [state.rawWorldTransform, state.displayWorldTransform] {
                let visible = fit.translation + pose.translation * fit.scale
                #expect(simd_abs(visible - SpatialTake.stageOrigin).max() <= 0.60)
            }
        }
        studio.seek(5)
        #expect(studio.frame.state.rawWorldTransform.translation == originalEnd)
        #expect(try studio.replay.take.encode() == before)
        studio.install(PreparedReplay(try TrackingScenario.hiddenStop.makeTake()), name: "Short")
        #expect(studio.replayPlacement == .identity)
    }

    @Test @MainActor func windowIncludesLiftInvertedCenterAndSeparateReference() throws {
        let studio = AppModel()
        for (height, center, ref) in [(Float(1.5), Float(0.081), Float(0)), (4, 0.08, 0), (0, 0.2, 1)] {
            let frames = (0...150).map { i in
                let pose = SpatialTake.Pose(position: [0, height * Float(i) / 150, 0], rotation: [1, 0, 0, 0])
                let truth = SpatialTake.Pose(position: [0, ref, 0], rotation: [0, 0, 0, 1])
                return SpatialTake.Frame(timeUs: i * 1_000_000 / 30, event: .pose, observation: pose,
                                         reference: ref > 0 ? truth : nil)
            }
            let take = try SpatialTake(source: ref > 0 ? .synthetic : .arkit, kind: ref > 0 ? .box : .phone,
                                       center: [0, center, 0], extent: [0.08, 0.162, 0.012],
                                       parameters: .defaults, frames: frames)
            let replay = PreparedReplay(take)
            studio.install(replay, name: "Lift")
            let view = studio.camera.projection(in: CGSize(width: 1280, height: 720))
            var inset = CGFloat.infinity
            for i in 0...450 {
                let frame = replay.sample(at: Double(i) / 90)
                for pose in [frame.state.displayWorldTransform, frame.state.rawWorldTransform, frame.reference].compactMap({ $0 }) {
                    let origin = pose.transformPoint(take.center)
                    for axis in [view.right, view.up, -view.up, -view.right] {
                        let point = view.point(origin + axis * (1.08 * take.extent.max()))
                        inset = min(inset, point.x, 1280 - point.x, point.y, 720 - point.y)
                    }
                }
            }
            #expect(inset > 0)
        }
    }

    @Test @MainActor func openingASectionFitsItsRimAndRespectsTheUsersOrbit() throws {
        let studio = AppModel()
        for scenario in TrackingScenario.allCases {
            let replay = PreparedReplay(try scenario.makeTake())
            studio.install(replay, name: "Framing")
            let normal = studio.camera
            studio.toggleSection()
            let view = studio.camera.projection(in: CGSize(width: 1280, height: 720))
            var minimum = CGFloat.infinity
            for record in replay.take.frames {
                let state = replay.sample(at: record.seconds).state
                guard state.trackingState == .tracked else { continue }
                for i in 0..<24 {
                    let angle = Float(i) * Float.pi / 12
                    let local = SIMD3<Float>(cos(angle), sin(angle), 0) * (1.45 * replay.take.extent.max())
                    let p = view.point(state.displayWorldTransform.transformPoint(replay.take.center + local))
                    minimum = min(minimum, p.x, 1280 - p.x, p.y, 720 - p.y)
                }
            }
            #expect(minimum > 0)
            studio.toggleSection()
            #expect(studio.camera == normal)
            studio.camera.azimuth = 0.9
            studio.camera.zoom = 1.35
            let custom = studio.camera
            studio.toggleSection()
            #expect(studio.camera == custom)
            studio.resetView()
            #expect(studio.camera == StageCamera(preview: replay, section: true))
        }
    }

    @Test @MainActor func tuningCannotResizeOrRecenterTheSameRecording() throws {
        var recorder = try TakeRecorder(first: observation(0), parameters: .defaults)
        let pose = simd_float4x4.worldUp(position: [0, 1, -0.89], yaw: 0)
        try recorder.append(observation(5, transform: pose))
        let take = try recorder.finish(at: 5)
        let studio = AppModel()
        studio.install(PreparedReplay(take), name: "Forward motion")
        let placement = studio.replayPlacement
        var maximum = StabilizerParameters.defaults
        maximum.maxPredictionStepMeters = StabilizerParameters.maximumCorrectionMeters
        for choice in StabilizerPreset.allCases.map(\.parameters) + [maximum] {
            studio.apply(choice)
            #expect(studio.replayPlacement == placement)
            #expect(ReplayPlacement(try take.withParameters(choice)) == placement)
        }
    }

    @Test func boundsIncludeRotatingOffsetLargeObjectReferenceAndRejectedObservation() throws {
        let first = SpatialTake.Pose(position: .zero, rotation: [0, 0, 0, 1])
        let spike = SpatialTake.Pose(position: [0, 0, 4.8], rotation: [0, 1, 0, 0])
        let reference = SpatialTake.Pose(position: [0, 0, -3.8], rotation: [1, 0, 0, 0])
        let take = try SpatialTake(source: .synthetic, kind: .keyboard, center: [0.4, 0, 0], extent: [1, 0.2, 0.1],
                                   parameters: .defaults, frames: [
            .init(timeUs: 0, event: .pose, observation: first, reference: first),
            .init(timeUs: 15_000, event: .pose, observation: spike, reference: reference)
        ])
        let replay = PreparedReplay(take)
        let fit = ReplayPlacement(replay.take)
        #expect(replay.sample(at: 0.015).decision == .outlier)
        let radius = simd_length(take.center) + FieldAttachmentSpec.forKind(.keyboard).replayRadius(take.extent)
        for point in [first, spike, reference] {
            let visible = fit.translation + point.matrix.translation * fit.scale
            #expect(simd_abs(visible - SpatialTake.stageOrigin).max() + radius * fit.scale <= 0.60001)
        }
    }
}

#if os(macOS)
import RealityKit

extension RealityKitTests {
    @Test func fittedSectionPreservesLocalProbesAndLiveReturnsToWorldScale() throws {
        let renderer = FieldRenderer()
        renderer.mount(UUID())
        let replay = try longReplay()
        let fit = ReplayPlacement(replay.take)
        let probe = try #require(FieldProbe([0.4, 0.6, 0]))
        let options = StageOptions(showSection: true, probes: [probe])
        let state = replay.sample(at: 4).state
        for synthetic in [true, false, true] {
            renderer.update(state: state, debugOptions: DebugOptions(), options: options,
                            isSynthetic: synthetic, lossDuration: 0.75, analytic: true, now: 4, placement: fit)
            let placement = synthetic ? fit : ReplayPlacement.identity
            let point = renderer.section.convert(position: probe.local, to: nil)
            let expected = probe.position(in: state) * placement.scale + placement.translation
            #expect(simd_distance(point, expected) < 1e-5)
            let local = renderer.section.convert(position: point, from: nil)
            #expect(simd_distance(local, probe.local) < 1e-5)
        }
    }
}
#endif
