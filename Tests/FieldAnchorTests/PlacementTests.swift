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

    @Test @MainActor func closeUpRestoresAnEditedOverviewAndKeepsTheTakeAtItsOriginalScale() throws {
        let replay = try longReplay()
        let studio = AppModel()
        studio.install(replay, name: "Travel", time: 3.8)
        studio.camera.azimuth = 0.87
        studio.camera.elevation = -0.28
        studio.camera.zoom = 1.43
        let overview = studio.camera
        let placement = studio.replayPlacement
        let movie = StageCamera(movie: replay)
        let before = studio.frame
        #expect(studio.canInspectPose)
        studio.toggleCloseUp()
        let close = studio.previewCamera
        #expect(studio.inspectingPose && !studio.playing)
        #expect(close.azimuth == overview.azimuth && close.elevation == overview.elevation)
        #expect(close.zoom == 1 && close.distance * 2 < overview.distance)
        let center = before.state.displayWorldTransform.transformPoint(before.state.rawBoundingBoxCenter)
        #expect(simd_distance(close.focus, center) < 1e-6)
        #expect(studio.frame.time == before.time && studio.replayPlacement == placement)
        #expect(movie == StageCamera(movie: studio.replay))
        studio.previewCamera.azimuth -= 0.5
        studio.previewCamera.zoom = 1.25
        let edited = studio.previewCamera
        #expect(edited != close && studio.camera == overview)
        studio.toggleSection()
        studio.placeExampleProbes()
        studio.toggleSection()
        studio.clearProbes()
        studio.apply(StabilizerPreset.smooth.parameters)
        #expect(studio.previewCamera == edited)
        studio.toggleCloseUp()
        #expect(!studio.inspectingPose && studio.previewCamera == overview)
    }

    @Test @MainActor func closeUpFramesBothPosesAndAllProbesFromTheSelectedOrbit() throws {
        let studio = AppModel()
        studio.startDemo(.rotation)
        studio.camera.azimuth = -0.81
        studio.camera.elevation = 0.54
        let frame = studio.frame
        let reference = try #require(frame.reference)
        studio.toggleCloseUp()
        let close = studio.previewCamera
        let view = close.projection(in: CGSize(width: 1280, height: 720))
        let state = frame.state
        let center = state.rawBoundingBoxCenter
        let target = reference.transformPoint(center)
        #expect(simd_distance(close.focus, target) < 1e-6)
        let rect = CGRect(x: 0, y: 0, width: 1280, height: 720)
        for pose in [state.displayWorldTransform, state.rawWorldTransform, reference] {
            for step in 0..<24 {
                let angle = Float(step) * Float.pi / 12
                let rim = SIMD3<Float>(cos(angle), sin(angle), 0) * (1.45 * state.rawBoundingBoxExtent.max())
                let location = pose.transformPoint(center + rim)
                #expect(view.depth(location) > 0 && rect.contains(view.point(location)))
            }
        }
        let probe = try #require(FieldProbe([0.55, -0.28, 0]))
        let recovered = try #require(FieldProbe(point: view.point(probe.position(in: state)), projection: view, state: state))
        #expect(simd_distance(recovered.local, probe.local) < 0.00001)
        var turns = studio.parameters
        turns.turnModel = .sustained
        studio.apply(turns)
        #expect(studio.previewCamera == close)
        studio.toggleSection()
        #expect(studio.previewCamera == close)
        studio.toggleCloseUp()
        #expect(studio.previewCamera == studio.camera)
    }

    @Test @MainActor func closeUpExitsOnTimeChangesAndDoesNotReviveScrubsOrExpiredPoses() throws {
        let studio = AppModel()
        studio.startDemo(.delay)
        studio.play()
        let scrub = try #require(studio.beginScrub(in: studio.takeID))
        studio.toggleCloseUp()
        studio.finishScrub(scrub, at: 5.2)
        #expect(!studio.playing && studio.inspectingPose)
        studio.step(1)
        #expect(!studio.inspectingPose)
        studio.toggleCloseUp()
        studio.play()
        #expect(!studio.inspectingPose)
        studio.toggleCloseUp()
        #expect(!studio.playing && studio.inspectingPose)
        studio.resetView()
        #expect(!studio.inspectingPose)
        studio.toggleCloseUp()
        studio.startDemo(.blind)
        #expect(!studio.inspectingPose)
        studio.toggleCloseUp()
        #expect(studio.inspectingPose)
        studio.seek(4.5)
        #expect(!studio.inspectingPose && !studio.canInspectPose)
        studio.toggleCloseUp()
        #expect(!studio.inspectingPose)
        studio.seek(1.5)
        studio.toggleCloseUp()
        studio.select(.manualScripted)
        #expect(!studio.inspectingPose && !studio.canInspectPose)
        studio.disappear()
    }

    @Test @MainActor func interruptedOrbitCannotKeepOwnershipOfTheNextCamera() {
        let studio = AppModel()
        studio.startDemo(.rotation)
        let overview = studio.previewOwner
        studio.toggleCloseUp()
        let first = studio.previewOwner
        #expect(first != overview)
        studio.previewCamera.azimuth += 0.25
        studio.previewCamera.zoom = 1.1
        #expect(studio.previewOwner == first)
        studio.toggleCloseUp()
        studio.toggleCloseUp()
        let replacement = studio.previewOwner
        #expect(replacement != first)
        studio.step(1)
        let restored = studio.previewOwner
        #expect(restored != replacement && restored != overview)
        studio.resetView()
        #expect(studio.previewOwner != restored)
    }

    @Test @MainActor func invisiblePredictionDisablesEntryButDoesNotTrapTheCamera() {
        let studio = AppModel()
        studio.startDemo(.rotation)
        studio.seek(5.066667)
        #expect(studio.canInspectPose)
        studio.toggleCloseUp()
        var short = studio.parameters
        short.temporaryLossDuration = 0.1
        studio.apply(short)
        #expect(studio.frame.state.opacity(lossDuration: short.temporaryLossDuration) == 0)
        #expect(!studio.canInspectPose && studio.inspectingPose)
        studio.toggleCloseUp()
        #expect(!studio.inspectingPose && !studio.canInspectPose)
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
