import CoreGraphics
import Foundation

/// Compare CPU bitmap draws of the same replay, in-process, with alternating
/// order. Timing excludes setup, replay sampling, pixel checks, display and encoding.
@main struct PreviewBenchmark {
    #if COMPARE_PREVIEW
    private typealias Control = OriginalPainter
    private static let archived = true
    #else
    private typealias Control = StagePainter
    private static let archived = false
    #endif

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
        typealias Workload = (String, CGSize, CGFloat, StageCamera.Eye)
        #if COMPARE_PREVIEW
        // Reproduce preview-compare.csv. Switch changes eyes on a single
        // preview-fit camera and Device RGB surface to stress invalidation.
        let modes = ["old", "new"]
        let cases: [Workload] = [
            ("orbit", preview, 2, .center),
            ("fixed", preview, 2, .center),
            ("alternate", preview, 2, .center),
            ("intermittent", preview, 2, .center),
            ("zoom", preview, 2, .center),
            ("mixed", preview, 1, .center),
            ("left", movie, 1, .left),
            ("right", movie, 1, .right),
            ("switch", movie, 1, .center)
        ]
        #else
        let modes = ["direct", "cached"]
        let cases: [Workload] = [
            ("window", preview, 1, .center),
            ("retina", preview, 2, .center),
            ("left_eye", movie, 1, .left),
            ("right_eye", movie, 1, .right),
            ("orbit", preview, 2, .center),
            ("zoom", preview, 2, .center),
            ("alternate", preview, 2, .center),
            ("intermittent", preview, 2, .center)
        ]
        #endif
        let suffix = archived ? ",p99_ms,total_ms" : ""
        print("case,width_px,height_px,draws,mode,p50_ms,p95_ms\(suffix)")
        for (name, size, scale, baseEye) in cases {
            let start = baseEye == .center ? StageCamera(preview: replay) : StageCamera(movie: replay)
            var camera = start
            var eye = baseEye
            // Two of the historical controls use an unflipped bitmap.
            let flipped = !archived || (name != "zoom" && name != "mixed")
            let w = Int(size.width * scale)
            let h = Int(size.height * scale)
            func surface() -> CGContext {
                guard let cg = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8,
                    bytesPerRow: w * 4, space: baseEye == .center ? CGColorSpaceCreateDeviceRGB() : srgb,
                    bitmapInfo: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue)
                else { fatalError("Cannot allocate benchmark surface") }
                if flipped { cg.translateBy(x: 0, y: CGFloat(h)) }
                cg.scaleBy(x: scale, y: flipped ? -scale : scale)
                return cg
            }
            let control = surface()
            let controlCache = archived ? Control.Backdrop() : nil
            let candidate = surface()
            let cache = StagePainter.Backdrop()
            func draw(_ frame: ReplayFrame, current: Bool) -> Double {
                let cg = current ? candidate : control
                let start = DispatchTime.now().uptimeNanoseconds
                if current {
                    StagePainter(cg, size: size, camera: camera, eye: eye, frame: frame,
                                 parameters: replay.parameters).draw(backdrop: cache, scale: scale)
                } else {
                    Control(cg, size: size, camera: camera, eye: eye, frame: frame,
                            parameters: replay.parameters).draw(backdrop: controlCache, scale: scale)
                }
                cg.flush()
                return Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000
            }

            func move(to i: Int) {
                // Repeated positions model a gesture feed slower than redraw.
                switch name {
                case "orbit":
                    camera.azimuth = start.azimuth + Float(i) * 0.016
                    camera.elevation = start.elevation + 0.45 * cos(Float(i) * 0.02)
                case "zoom": camera.zoom = start.zoom + 0.35 * sin(Float(i) * 0.08)
                case "alternate": camera.azimuth = start.azimuth + Float(i / 2) * 0.02
                case "intermittent": camera.elevation = start.elevation + 0.70 * cos(Float(i / 4) * 0.12)
                case "mixed": camera.azimuth = start.azimuth + Float(max(5, min(89, i))) * 0.016
                case "switch": eye = i.isMultiple(of: 2) ? .left : .right
                default: break
                }
            }
            // The paired runs warmed at their initial gesture position.
            if archived { move(to: 0) }
            for frame in frames.prefix(3) {
                _ = draw(frame, current: archived)
                _ = draw(frame, current: !archived)
            }
            #if COMPARE_PREVIEW
            let old = Control(control, size: size, camera: camera, eye: eye, frame: frames[0],
                              parameters: replay.parameters)
            guard controlCache?.image(for: old, scale: scale) != nil else {
                FileHandle.standardError.write(Data("No original cached bitmap in \(name)\n".utf8))
                exit(1)
            }
            #endif
            let painter = StagePainter(candidate, size: size, camera: camera, eye: eye, frame: frames[0],
                                       parameters: replay.parameters)
            guard cache.layer(for: painter, scale: scale)?.includesGrid == true else {
                FileHandle.standardError.write(Data("No cached bitmap in \(name)\n".utf8))
                exit(1)
            }
            var samples = [[Double](), [Double]()]
            for (i, frame) in frames.enumerated() {
                move(to: i)
                let first = i.isMultiple(of: 2) ? 0 : 1
                for mode in [first, 1 - first] {
                    samples[mode].append(draw(frame, current: mode == 1))
                }
                let same = withExtendedLifetime((control, candidate)) {
                    memcmp(control.data!, candidate.data!, h * w * 4) == 0
                }
                if !same {
                    FileHandle.standardError.write(Data("Different pixels at \(frame.time) s in \(name)\n".utf8))
                    exit(1)
                }
            }
            for (mode, values) in zip(modes, samples) {
                let sorted = values.sorted()
                func percentile(_ p: Double) -> Double { sorted[Int(ceil(Double(sorted.count) * p)) - 1] }
                let extra = archived ? ",\(percentile(0.99)),\(values.reduce(0, +))" : ""
                print("\(name),\(w),\(h),\(values.count),\(mode),\(percentile(0.5)),\(percentile(0.95))\(extra)")
            }
        }
    }
}
