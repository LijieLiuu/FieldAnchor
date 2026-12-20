import CoreGraphics
import Foundation
import Testing
@testable import FieldAnchor

@Suite("Preview and movie background reuse")
struct StageDrawingTests {
    private let size = CGSize(width: 320, height: 180)

    private func surface(scale: CGFloat, flipped: Bool) throws -> CGContext {
        let w = Int(size.width * scale)
        let h = Int(size.height * scale)
        let cg = try #require(CGContext(data: nil, width: w, height: h, bitsPerComponent: 8,
            bytesPerRow: w * 4, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue))
        if flipped { cg.translateBy(x: 0, y: CGFloat(h)) }
        cg.scaleBy(x: scale, y: flipped ? -scale : scale)
        return cg
    }

    @Test func rejectionLabelsDistinguishMotionFromProviderVisibility() throws {
        let phone = PreparedReplay(try TrackingScenario.phoneLift.makeTake())
        let outlier = phone.sample(at: 3.5)
        #expect(outlier.rejectedObservation && outlier.statusLabel == "Jump rejected")
        #expect((outlier.state.angleCorrectionDegrees ?? 0) > 120)
        #expect(phone.sample(at: 3.6).statusLabel == "Tracked")
        #expect(phone.sample(at: 5.2).statusLabel == "Predicting")
        let flip = PreparedReplay(try TrackingScenario.yawFlipStress.makeTake())
        #expect(flip.sample(at: 2.6).statusLabel == "Flip rejected")
    }

    @Test(arguments: [false, true], [false, true])
    func directAndCachedPixelsMatch(flipped: Bool, orbit: Bool) throws {
        let replay = PreparedReplay(try TrackingScenario.hiddenStop.makeTake())
        var camera = StageCamera(take: replay.take)
        if orbit {
            camera.azimuth = 0.87
            camera.elevation = -0.28
            camera.zoom = 1.25
        }
        let probe = try #require(FieldProbe([0.4, 0.6, 0]))
        let cache = StagePainter.Backdrop()
        for (eye, scale) in [(StageCamera.Eye.center, CGFloat(2)), (.left, 1), (.right, 1)] {
            let direct = try surface(scale: scale, flipped: flipped)
            let reused = try surface(scale: scale, flipped: flipped)
            for t in [0.0, 1.6, 2.5, 4.5, 4.7, 7.2] {
                let frame = replay.sample(at: t)
                let options = StageOptions(showField: t != 7.2, showSection: t == 4.7,
                                           probes: t == 4.7 ? [probe] : [])
                func draw(_ context: CGContext, _ cache: StagePainter.Backdrop?) {
                    let painter = StagePainter(context, size: size, camera: camera, eye: eye, frame: frame,
                                               parameters: replay.parameters, options: options)
                    painter.draw(backdrop: cache, scale: scale)
                    if eye == .center { painter.drawCaptions(take: replay.take) }
                    context.flush()
                }
                draw(direct, nil)
                draw(reused, cache)
                let match = withExtendedLifetime((direct, reused)) {
                    memcmp(direct.data!, reused.data!, direct.bytesPerRow * direct.height) == 0
                }
                #expect(match, "Different pixels for \(eye) at \(t) s")
            }
        }
    }

    @Test func reducedMotionRemovesTimeVaryingDotsWhilePreservingTheField() throws {
        let replay = PreparedReplay(try TrackingScenario.hiddenStop.makeTake())
        let camera = StageCamera(take: replay.take)
        let pose = replay.sample(at: 1.6)
        func pixels(at time: Double, particles: Bool, field: Bool = true) throws -> Data {
            let frame = ReplayFrame(index: pose.index, time: time, state: pose.state,
                                    decision: pose.decision, reference: pose.reference)
            let context = try surface(scale: 1, flipped: false)
            StagePainter(context, size: size, camera: camera, frame: frame, parameters: replay.parameters,
                         options: StageOptions(showField: field, showParticles: particles)).draw()
            context.flush()
            return Data(bytes: context.data!, count: context.bytesPerRow * context.height)
        }
        let quiet = try pixels(at: 1.6, particles: false)
        #expect(try quiet == pixels(at: 2.1, particles: false))
        #expect(try quiet != pixels(at: 1.6, particles: false, field: false))
        #expect(try pixels(at: 1.6, particles: true) != pixels(at: 2.1, particles: true))
    }

    @Test func invalidatesOnProjectionAndScaleChanges() throws {
        let replay = PreparedReplay(try TrackingScenario.hiddenStop.makeTake())
        var camera = StageCamera(take: replay.take)
        let context = try surface(scale: 1, flipped: true)
        let cache = StagePainter.Backdrop()
        func image(_ time: Double = 0, eye: StageCamera.Eye = .center, scale: CGFloat = 1,
                   width: CGFloat = 320) -> CGImage? {
            let painter = StagePainter(context, size: CGSize(width: width, height: size.height), camera: camera,
                                       eye: eye, frame: replay.sample(at: time), parameters: replay.parameters)
            return cache.image(for: painter, scale: scale)
        }

        #expect(image() == nil)
        let first = try #require(image())
        #expect(image(4.5) === first)
        camera.azimuth += 0.1
        #expect(image() == nil)
        camera.elevation += 0.2
        #expect(image() == nil)
        camera.zoom = 1.4
        #expect(image() == nil)
        let changed = try #require(image())
        #expect(changed !== first)
        #expect(image(scale: 2) == nil)
        #expect(image(scale: 2)?.width == 640)
        #expect(image(scale: 2, width: 320.5) == nil)
        #expect(image(scale: 2, width: 320.5)?.width == 641)
        #expect(image(eye: .left) == nil)
        let left = try #require(image(eye: .left))
        #expect(image(eye: .right) == nil)
        let right = try #require(image(eye: .right))
        #expect(left !== right)

        // A fractional pixel or a bitmap exceeding 16 MiB stays on the direct path.
        for scale: CGFloat in [0, 1.001, 10, .infinity] {
            #expect(image(scale: scale) == nil)
            #expect(image(scale: scale) == nil)
        }
    }
}
