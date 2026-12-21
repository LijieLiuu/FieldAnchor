import CoreGraphics
import Foundation

/// Compare CPU bitmap draws of the same replay, in-process, with alternating
/// order. Timing excludes setup, replay sampling, pixel checks, display and encoding.
@main struct PreviewBenchmark {
    static func main() throws {
        let replay = PreparedReplay(try TrackingScenario.hiddenStop.makeTake())
        let frames = (0..<120).map { index in
            // Match TakeMovie's microsecond timeline at shared image boundaries.
            let time = (Double(index) * replay.duration * 1e6 / 120).rounded() / 1e6
            return replay.sample(at: time)
        }
        guard let srgb = CGColorSpace(name: CGColorSpace.sRGB) else { fatalError("Missing sRGB color space") }
        let preview = CGSize(width: 816, height: 516)
        let movie = CGSize(width: 1280, height: 720)
        print("case,width_px,height_px,draws,mode,p50_ms,p95_ms")
        for (name, size, scale, eye) in [
            ("window", preview, CGFloat(1), StageCamera.Eye.center),
            ("retina", preview, 2, .center),
            ("left_eye", movie, 1, .left),
            ("right_eye", movie, 1, .right),
            ("orbit", preview, 2, .center),
            ("zoom", preview, 2, .center),
            ("alternate", preview, 2, .center),
            ("intermittent", preview, 2, .center)
        ] {
            let start = eye == .center ? StageCamera(preview: replay) : StageCamera(movie: replay)
            var camera = start
            let w = Int(size.width * scale)
            let h = Int(size.height * scale)
            func surface() -> CGContext {
                guard let cg = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8,
                    bytesPerRow: w * 4, space: eye == .center ? CGColorSpaceCreateDeviceRGB() : srgb,
                    bitmapInfo: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue)
                else { fatalError("Cannot allocate benchmark surface") }
                cg.translateBy(x: 0, y: CGFloat(h))
                cg.scaleBy(x: scale, y: -scale)
                return cg
            }
            let direct = surface()
            let reused = surface()
            let cache = StagePainter.Backdrop()
            func draw(_ frame: ReplayFrame, cached: Bool) -> Double {
                let cg = cached ? reused : direct
                let start = DispatchTime.now().uptimeNanoseconds
                StagePainter(cg, size: size, camera: camera, eye: eye, frame: frame,
                             parameters: replay.parameters).draw(backdrop: cached ? cache : nil, scale: scale)
                cg.flush()
                return Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000
            }

            for frame in frames.prefix(3) {
                _ = draw(frame, cached: false)
                _ = draw(frame, cached: true)
            }
            let painter = StagePainter(reused, size: size, camera: camera, eye: eye, frame: frames[0],
                                       parameters: replay.parameters)
            guard cache.layer(for: painter, scale: scale)?.includesGrid == true else {
                FileHandle.standardError.write(Data("No cached bitmap in \(name)\n".utf8))
                exit(1)
            }
            var samples = [[Double](), [Double]()]
            for (i, frame) in frames.enumerated() {
                // Repeated positions model a gesture feed slower than redraw.
                switch name {
                case "orbit":
                    camera.azimuth = start.azimuth + Float(i) * 0.016
                    camera.elevation = start.elevation + 0.45 * cos(Float(i) * 0.02)
                case "zoom": camera.zoom = start.zoom + 0.35 * sin(Float(i) * 0.08)
                case "alternate": camera.azimuth = start.azimuth + Float(i / 2) * 0.02
                case "intermittent": camera.elevation = start.elevation + 0.70 * cos(Float(i / 4) * 0.12)
                default: break
                }
                let first = i.isMultiple(of: 2) ? 0 : 1
                for mode in [first, 1 - first] {
                    samples[mode].append(draw(frame, cached: mode == 1))
                }
                let same = withExtendedLifetime((direct, reused)) {
                    memcmp(direct.data!, reused.data!, h * w * 4) == 0
                }
                if !same {
                    FileHandle.standardError.write(Data("Different pixels at \(frame.time) s in \(name)\n".utf8))
                    exit(1)
                }
            }
            for (mode, values) in zip(["direct", "cached"], samples) {
                let sorted = values.sorted()
                func percentile(_ p: Double) -> Double { sorted[Int(ceil(Double(sorted.count) * p)) - 1] }
                print("\(name),\(w),\(h),\(values.count),\(mode),\(percentile(0.5)),\(percentile(0.95))")
            }
        }
    }
}
