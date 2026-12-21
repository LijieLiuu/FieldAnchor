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

    private func requireSamePixels(_ direct: CGContext, _ reused: CGContext, _ scene: String,
                                   sourceLocation: SourceLocation = #_sourceLocation) throws {
        try withExtendedLifetime((direct, reused)) {
            let stride = direct.bytesPerRow, bytes = stride * direct.height
            try #require(reused.width == direct.width && reused.height == direct.height && reused.bytesPerRow == stride,
                         sourceLocation: sourceLocation)
            let a = try #require(direct.data).assumingMemoryBound(to: UInt8.self)
            let b = try #require(reused.data).assumingMemoryBound(to: UInt8.self)
            guard memcmp(a, b, bytes) != 0 else { return }
            var changed = 0, peak = 0, location = 0
            var x0 = direct.width, y0 = direct.height, x1 = 0, y1 = 0
            for i in 0..<bytes where a[i] != b[i] {
                let x = (i % stride) / 4, y = i / stride
                x0 = min(x0, x)
                y0 = min(y0, y)
                x1 = max(x1, x)
                y1 = max(y1, y)
                changed += 1
                let delta = abs(Int(a[i]) - Int(b[i]))
                if delta > peak {
                    peak = delta
                    location = i
                }
            }
            let pixel = location - location % 4
            let first = (0..<4).map { a[pixel + $0] }
            let second = (0..<4).map { b[pixel + $0] }
            let message = "\(scene). \(changed) bytes differ in (\(x0),\(y0))…(\(x1),\(y1)). "
                + "Peak \(peak) at \((pixel % stride) / 4),\(pixel / stride). BGRA \(first) vs \(second)."
            try #require(changed == 0, Comment(rawValue: message), sourceLocation: sourceLocation)
        }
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
                // Fading labels must be as reproducible as opaque ones.
                let options = StageOptions(showField: t != 7.2, showSection: t == 4.7,
                                           probes: t == 2.5 || t == 4.7 ? [probe] : [])
                if t == 2.5 {
                    let opacity = frame.state.opacity(lossDuration: replay.parameters.temporaryLossDuration)
                    try #require(opacity > 0 && opacity < 1)
                }
                func draw(_ context: CGContext, _ cache: StagePainter.Backdrop?) {
                    let painter = StagePainter(context, size: size, camera: camera, eye: eye, frame: frame,
                                               parameters: replay.parameters, options: options)
                    painter.draw(backdrop: cache, scale: scale)
                    if eye == .center {
                        // Compare serialized captions to the movie writer's fast path.
                        painter.drawCaptions(take: replay.take, onExportBitmap: cache != nil)
                    }
                    context.flush()
                }
                draw(direct, nil)
                draw(reused, cache)
                try requireSamePixels(direct, reused, "t=\(t) s, \(eye), \(scale)×, flipped \(flipped), orbit \(orbit)")
            }
        }
    }

    @Test func pinnedMarkersFadeWithThePredictedPose() throws {
        let replay = PreparedReplay(try TrackingScenario.hiddenStop.makeTake())
        let camera = StageCamera(preview: replay, section: true)
        let probe = try #require(FieldProbe([0.75, 0.46, 0]))
        func contrast(_ time: Double) throws -> Int {
            let frame = replay.sample(at: time)
            func pixels(_ pins: [FieldProbe]) throws -> Data {
                let target = try surface(scale: 1, flipped: false)
                StagePainter(target, size: size, camera: camera, frame: frame, parameters: replay.parameters,
                             options: StageOptions(probes: pins)).draw()
                target.flush()
                return Data(bytes: target.data!, count: target.bytesPerRow * target.height)
            }
            let a = try pixels([]), b = try pixels([probe])
            var peak = 0
            for i in a.indices { peak = max(peak, abs(Int(a[i]) - Int(b[i]))) }
            return peak
        }
        let last = try #require(replay.sample(at: 4).state.lastSeenTimestamp)
        let endpoint = last + replay.parameters.temporaryLossDuration
        #expect(replay.sample(at: endpoint).state.trackingState == .temporarilyLost)
        #expect(try contrast(1.5) > 150)
        #expect(try (1...60).contains(contrast(2.5)))
        #expect(try contrast(endpoint) == 0)

        // At zero opacity there is no residual contact shadow or connector.
        // Hide synthetic truth, which remains meaningful after total loss.
        func withoutReference(_ time: Double) throws -> Data {
            let target = try surface(scale: 1, flipped: false)
            StagePainter(target, size: size, camera: camera, frame: replay.sample(at: time),
                         parameters: replay.parameters, options: StageOptions(showReference: false, probes: [probe])).draw()
            target.flush()
            return Data(bytes: target.data!, count: target.bytesPerRow * target.height)
        }
        #expect(try withoutReference(endpoint) == withoutReference(endpoint + 0.001))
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

    @Test(arguments: [false, true])
    func changingAndSettledCamerasMatchDirectPixels(flipped: Bool) throws {
        let replay = PreparedReplay(try TrackingScenario.phoneLift.makeTake())
        var camera = StageCamera(preview: replay, section: true)
        let cache = StagePainter.Backdrop()
        let probe = try #require(FieldProbe([0.4, 0.6, 0]))
        for scale: CGFloat in [1, 1.5, 2] {
            let direct = try surface(scale: scale, flipped: flipped)
            let reused = try surface(scale: scale, flipped: flipped)
            for i in 0..<36 {
                let eye: StageCamera.Eye = i < 15 ? .center : i < 24 ? .left : .right
                if (2...7).contains(i) { camera.azimuth += 0.3 }
                if (8...13).contains(i) { camera.elevation -= 0.13 }
                if (25...27).contains(i) { camera.zoom += 0.05 }
                let frame = replay.sample(at: replay.duration * Double(i) / 36)
                let options = StageOptions(showField: i % 5 != 1, showSection: i.isMultiple(of: 3), probes: [probe])
                func draw(_ target: CGContext, _ backdrop: StagePainter.Backdrop?) {
                    StagePainter(target, size: size, camera: camera, eye: eye, frame: frame,
                                 parameters: replay.parameters, options: options).draw(backdrop: backdrop, scale: scale)
                    target.flush()
                }
                draw(direct, nil)
                draw(reused, cache)
                try requireSamePixels(direct, reused, "frame \(i), \(eye), \(scale)×, flipped \(flipped)")
            }
        }
    }

    enum InheritedState: CaseIterable, Sendable {
        case faded, shadow, blend

        func apply(to target: CGContext) {
            switch self {
            case .faded:
                target.setAlpha(0.6)
            case .shadow:
                target.setShadow(offset: CGSize(width: 3, height: 2), blur: 1,
                                 color: CGColor(srgbRed: 1, green: 0, blue: 0, alpha: 0.75))
            case .blend:
                target.setBlendMode(.sourceAtop)
            }
        }
    }

    @Test(arguments: InheritedState.allCases, [false, true])
    func opaqueStageRestoresItsCallersState(_ state: InheritedState, cached: Bool) throws {
        let replay = PreparedReplay(try TrackingScenario.phoneLift.makeTake())
        let frame = replay.sample(at: 5)
        let probe = try #require(FieldProbe([0.4, 0.6, 0]))
        func painter(_ cg: CGContext) -> StagePainter {
            StagePainter(cg, size: size, camera: StageCamera(preview: replay), eye: .right, frame: frame,
                         parameters: replay.parameters, options: StageOptions(probes: [probe]))
        }
        let control = try surface(scale: 2, flipped: true)
        let actual = try surface(scale: 2, flipped: true)
        let cache = cached ? StagePainter.Backdrop() : nil
        if let cache {
            _ = cache.layer(for: painter(actual), scale: 2)
            try #require(cache.layer(for: painter(actual), scale: 2) != nil)
        }
        let description = "\(state), cached \(cached)"
        painter(control).draw()
        state.apply(to: actual)
        painter(actual).draw(backdrop: cache, scale: 2)
        control.flush()
        actual.flush()
        try requireSamePixels(control, actual, "Opaque stage, \(description)")

        // Subsequent drawing by the caller must still see its original state.
        state.apply(to: control)
        painter(control).drawCaptions(take: replay.take)
        painter(actual).drawCaptions(take: replay.take)
        control.flush()
        actual.flush()
        try requireSamePixels(control, actual, "Restored state, \(description)")
    }

    @Test func invalidatesOnProjectionAndScaleChanges() throws {
        let replay = PreparedReplay(try TrackingScenario.hiddenStop.makeTake())
        var camera = StageCamera(take: replay.take)
        let context = try surface(scale: 1, flipped: true)
        let retina = try surface(scale: 2, flipped: true)
        let cache = StagePainter.Backdrop()
        func layer(_ time: Double = 0, eye: StageCamera.Eye = .center, scale: CGFloat = 1,
                   width: CGFloat = 320) -> StagePainter.Backdrop.Layer? {
            let painter = StagePainter(scale == 2 ? retina : context, size: CGSize(width: width, height: size.height), camera: camera,
                                       eye: eye, frame: replay.sample(at: time), parameters: replay.parameters)
            return cache.layer(for: painter, scale: scale)
        }

        #expect(layer() == nil)
        let first = try #require(layer())
        #expect(first.includesGrid)
        for _ in 0..<10 { #expect(layer(4.5)?.image === first.image) }
        camera.azimuth += 0.1
        let vignette = try #require(layer())
        #expect(!vignette.includesGrid && vignette.image !== first.image)
        camera.elevation += 0.2
        #expect(layer()?.image === vignette.image)
        camera.zoom = 1.4
        #expect(layer()?.image === vignette.image)
        // Slower gesture events must not continually rebuild the full image.
        for _ in 0..<5 { #expect(layer()?.image === vignette.image) }
        let settled = try #require(layer())
        #expect(settled.includesGrid && settled.image !== first.image && settled.image !== vignette.image)
        #expect(layer()?.image === settled.image)
        #expect(layer(scale: 2) == nil)
        #expect(layer(scale: 2)?.image.width == 640)
        #expect(layer(scale: 2, width: 320.5) == nil)
        #expect(layer(scale: 2, width: 320.5)?.image.width == 641)
        #expect(layer(eye: .left) == nil)
        let left = try #require(layer(eye: .left))
        #expect(left.includesGrid)
        #expect(layer(eye: .right)?.includesGrid == false)
        for _ in 0..<5 { #expect(layer(eye: .right)?.includesGrid == false) }
        let right = try #require(layer(eye: .right))
        #expect(right.includesGrid && left.image !== right.image)

        // A fractional pixel or a bitmap exceeding 16 MiB stays on the direct path.
        for width: CGFloat in [320.5, 25_000] {
            #expect(layer(width: width) == nil)
            #expect(layer(width: width) == nil)
        }
        for scale: CGFloat in [0, 1.001, 10, .infinity] {
            #expect(layer(scale: scale) == nil)
            #expect(layer(scale: scale) == nil)
        }
    }

    @Test func nonNativeTransformsStayOnTheVectorPath() throws {
        let replay = PreparedReplay(try TrackingScenario.hiddenStop.makeTake())
        let camera = StageCamera(preview: replay)
        let cache = StagePainter.Backdrop()
        let cg = try surface(scale: 2, flipped: true)
        let painter = StagePainter(cg, size: size, camera: camera, frame: replay.sample(at: 0), parameters: replay.parameters)
        let _ = cache.layer(for: painter, scale: 2)
        #expect(cache.layer(for: painter, scale: 2)?.includesGrid == true)
        for transform in [CGAffineTransform(translationX: 0.25, y: 0), CGAffineTransform(rotationAngle: 0.05),
                          CGAffineTransform(scaleX: 1.2, y: 0.9), CGAffineTransform(scaleX: -1, y: 1)] {
            cg.saveGState()
            cg.concatenate(transform)
            #expect(cache.layer(for: painter, scale: 2) == nil)
            #expect(cache.layer(for: painter, scale: 2) == nil)
            cg.restoreGState()
        }
        #expect(cache.layer(for: painter, scale: 2)?.includesGrid == true)
    }

    @Test(.timeLimit(.minutes(1)))
    func recordedCanvasUsesOnlyTheCurrentProfileAndSize() async throws {
        let cache = StagePainter.Backdrop()
        func waitForLayer(scale: CGFloat) async throws -> StagePainter.Backdrop.Layer {
            // These probes also request the replacement after a stale draw
            // finishes. Always check readiness when rescheduled. Cancellation
            // from the test time limit interrupts the sleep if drawing stalls.
            while true {
                if let layer = cache.recording(for: size, scale: scale) { return layer }
                try await Task.sleep(for: .milliseconds(2))
            }
        }
        #expect(cache.recording(for: size, scale: 1) == nil)
        let rgb = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        let p3 = try #require(CGColorSpace(name: CGColorSpace.displayP3))
        cache.setWindowProfile(rgb)
        #expect(cache.recording(for: size, scale: 1) == nil)
        let first = try await waitForLayer(scale: 1)
        #expect(first.image.colorSpace == rgb && !first.includesGrid && first.flipped)
        cache.setWindowProfile(rgb)
        #expect(cache.recording(for: size, scale: 1)?.image === first.image)
        let transient = CGSize(width: 1500, height: 900)
        #expect(cache.recording(for: transient, scale: 1) == nil)
        #expect(cache.recording(for: transient, scale: 1) == nil)
        cache.setWindowProfile(p3)
        #expect(cache.recording(for: size, scale: 2) == nil)
        let next = try await waitForLayer(scale: 2)
        #expect(next.image.width == 640 && next.image.height == 360 && next.image.colorSpace == p3)
        cache.setWindowProfile(nil)
        #expect(cache.recording(for: size, scale: 2) == nil)
        cache.setWindowProfile(p3)
        #expect(cache.recording(for: size, scale: 2) == nil)
    }
}
