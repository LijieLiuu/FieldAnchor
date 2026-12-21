import CoreGraphics
import Foundation
import Synchronization

/// Exercise the same painter used by preview and export, on independent
/// bitmaps. Compare every picture to a serial reference, including the alpha.
@main struct ProbeContention {
    enum Policy: String, Sendable {
        case paths      // Older renderer. Text can run alongside a shape.
        case shared     // Serialize every label and shape.
        case scoped     // Only bypass for opaque movie captions.

        // For captions, compare all three in every possible order. Elsewhere
        // shared and scoped are identical, so alternate just two policies.
        static let captionOrders: [[Policy]] = [
            [.paths, .shared, .scoped], [.scoped, .shared, .paths],
            [.shared, .scoped, .paths], [.paths, .scoped, .shared],
            [.scoped, .paths, .shared], [.shared, .paths, .scoped]
        ]
    }

    enum Scene: String, CaseIterable, Sendable {
        case pair, captions, opaque, fading, inherited
        var sheet: Bool { self != .pair && self != .captions }
    }

    struct Job: Sendable {
        let camera: StageCamera
        let eye: StageCamera.Eye
        let frame: ReplayFrame
        let parameters: StabilizerParameters
        let pins: [FieldProbe]
        let captions: SpatialTake?
        let scene: Scene
        let lane: Int
        let size = CGSize(width: 320, height: 180)

        func surface() -> CGContext {
            guard let cg = CGContext(data: nil, width: 640, height: 360, bitsPerComponent: 8,
                bytesPerRow: 2560, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue)
            else { fatalError("Cannot allocate a contention surface") }
            cg.translateBy(x: 0, y: 360)
            cg.scaleBy(x: 2, y: -2)
            return cg
        }

        func render(_ cg: CGContext, policy: Policy) {
            if policy != .paths {
                let painter = StagePainter(cg, size: size, camera: camera, eye: eye, frame: frame, parameters: parameters,
                    options: StageOptions(showSection: captions == nil, probes: pins))
                if scene.sheet {
                    painter.markSheet(lane: lane, fade: scene == .fading, inherited: scene == .inherited)
                } else {
                    painter.draw()
                    if let captions { painter.drawCaptions(take: captions, onExportBitmap: policy == .scoped) }
                }
            } else {
                let painter = OriginalPainter(cg, size: size, camera: camera, eye: eye, frame: frame, parameters: parameters,
                    options: OriginalOptions(showSection: captions == nil, probes: pins))
                if scene.sheet {
                    painter.markSheet(lane: lane, fade: scene == .fading, inherited: scene == .inherited)
                } else {
                    painter.draw()
                    if let captions { painter.drawCaptions(take: captions) }
                }
            }
            cg.flush()
        }

        func reference() -> Data {
            let cg = surface()
            render(cg, policy: .paths)
            let bytes = cg.height * cg.bytesPerRow
            let data = withExtendedLifetime(cg) { Data(bytes: cg.data!, count: bytes) }
            for policy in [Policy.shared, .scoped] {
                let check = surface()
                render(check, policy: policy)
                let current = withExtendedLifetime(check) { Data(bytes: check.data!, count: bytes) }
                precondition(data == current, "Serial renderer changed")
            }
            return data
        }
    }

    struct Counts: Sendable {
        let lane: Int
        let start = DispatchTime.now().uptimeNanoseconds
        var end: UInt64 = 0
        var different = 0
        var changedBytes = 0
        var peak = 0

        mutating func check(_ cg: CGContext, against reference: Data) {
            defer { withExtendedLifetime(cg) {} }
            reference.withUnsafeBytes { bytes in
                guard memcmp(cg.data!, bytes.baseAddress!, bytes.count) != 0 else { return }
                different += 1
                let actual = cg.data!.assumingMemoryBound(to: UInt8.self)
                for i in bytes.indices where actual[i] != bytes[i] {
                    changedBytes += 1
                    peak = max(peak, abs(Int(actual[i]) - Int(bytes[i])))
                }
            }
        }
    }

    static func main() throws {
        let replay = PreparedReplay(try TrackingScenario.phoneLift.makeTake())
        let pair = [FieldProbe([0.4, 0.6, 0])!, FieldProbe([-0.7, 0.2, 0])!]
        let eyes: [StageCamera.Eye] = [.left, .right, .center, .right]
        let repeats = 200
        var failed = false
        var serialized = false
        print("case,round,position,renderer,contexts,draws,mismatches,lane0_bad,changed_bytes,peak,overlap_ms,wall_ms")
        for scene in Scene.allCases {
            let captions = scene == .captions
            let jobs = eyes.enumerated().map { i, eye in
                var camera = captions ? StageCamera(movie: replay) : StageCamera(preview: replay, section: true)
                if !captions { camera.azimuth += Float(i) * 0.45 }
                let frame = replay.sample(at: scene.sheet ? 5.0 : 5.0 + Double(i) * 0.05)
                let alpha = frame.state.opacity(lossDuration: replay.parameters.temporaryLossDuration)
                precondition(alpha > 0 && alpha < 1)
                return Job(camera: camera, eye: captions ? .center : eye, frame: frame, parameters: replay.parameters,
                           pins: captions ? [] : pair, captions: captions ? replay.take : nil,
                           scene: scene, lane: i)
            }
            let reference = jobs.map { $0.reference() }
            for round in 1...6 {
                let order: [Policy] = captions ? Policy.captionOrders[round - 1] :
                    (round.isMultiple(of: 2) ? [.scoped, .paths] : [.paths, .scoped])
                for (position, policy) in order.enumerated() {
                    let results = Mutex([Counts]())
                    let start = DispatchTime.now().uptimeNanoseconds
                    DispatchQueue.concurrentPerform(iterations: jobs.count) { i in
                        let target = jobs[i].surface()
                        var counts = Counts(lane: i)
                        for _ in 0..<repeats {
                            autoreleasepool {
                                jobs[i].render(target, policy: policy)
                                counts.check(target, against: reference[i])
                            }
                        }
                        counts.end = DispatchTime.now().uptimeNanoseconds
                        results.withLock { $0.append(counts) }
                    }
                    let elapsed = Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6
                    let totals = results.withLock { $0 }
                    precondition(totals.count == jobs.count)
                    let different = totals.map(\.different).reduce(0, +)
                    let changed = totals.map(\.changedBytes).reduce(0, +)
                    let peak = totals.map(\.peak).max()!
                    let first = totals.first { $0.lane == 0 }!
                    let startLast = totals.map(\.start).max()!
                    let endFirst = totals.map(\.end).min()!
                    let overlap = endFirst > startLast ? Double(endFirst - startLast) / 1e6 : 0
                    print("\(scene.rawValue),\(round),\(position + 1),\(policy.rawValue),\(jobs.count),\(jobs.count * repeats),"
                        + "\(different),\(first.different),\(changed),\(peak),\(String(format: "%.3f", overlap)),"
                        + "\(String(format: "%.3f", elapsed))")
                    failed = failed || policy != .paths && different > 0
                    serialized = serialized || overlap < 0.001
                }
            }
        }
        if failed {
            FileHandle.standardError.write(Data("Current renderer differs from serial output.\n".utf8))
            exit(1)
        }
        if serialized {
            FileHandle.standardError.write(Data("Inconclusive. A batch lacked a measurable common interval.\n".utf8))
            exit(2)
        }
    }
}
