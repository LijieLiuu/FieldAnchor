import CoreGraphics
import CoreMedia
import Foundation
import simd

/// A kinetic sculpture, in metres. X points right, Y down and Z into the
/// scene. Both cameras have parallel axes. No convergence offset is baked in.
enum StereoLab {
    static let width = 1280, height = 720
    static let fov = 50_000, baseline = 11_000, adjustment = 140
    static let focal = 0.5 * Double(width) / tan(Double(fov) * .pi / 360_000)
    static let separation = Double(baseline) / 1_000_000
    static let scale: Int32 = 60_000
    static let end = CMTime(value: 8 * Int64(scale), timescale: scale)
    static let times: [CMTime] = {
        // Four 60-picture runs. The mean is exactly 30 Hz, hiding as much
        // as half a second of phase error if a viewer trusts the mean.
        var tick: Int64 = 0
        var times: [CMTime] = []
        for step: Int64 in [2000, 2500, 1500, 2000] {
            for _ in 0..<60 {
                times.append(CMTime(value: tick, timescale: scale))
                tick += step
            }
        }
        precondition(tick == end.value)
        return times
    }()

    struct Dial {
        let pivot: SIMD3<Double>
        let center: SIMD3<Double>
        let radius: Double
        let spin: Double

        init(near: Bool, seconds: Double) {
            let phase = seconds * .pi / 4
            let angle = near ? 0.42 * sin(3 * phase + 0.42) : 0.50 * cos(2 * phase + 0.72)
            let azimuth = near ? 0.91 : -0.88
            let arm = near ? 0.225 : 0.305
            pivot = near ? SIMD3(-0.189, -0.190, 0.984) : SIMD3(0.268, -0.250, 1.400)
            center = pivot + arm * SIMD3(sin(angle) * cos(azimuth), cos(angle), sin(angle) * sin(azimuth))
            radius = near ? 0.127 : 0.153
            spin = angle + (near ? phase : -phase)
        }
    }
}

/// Read one known calibration pattern. No sample time, query index, eye tag
/// or other frame is available to the detector. The caller makes the comparison.
enum StereoDialClock {
    typealias Point = SIMD2<Double>
    struct Slot: Equatable, Sendable {
        let index: Int
        let right: Bool
        var time: CMTime { StereoLab.times[index] }
    }

    struct Ray: Sendable {
        let angle: Double  // radians, modulo pi/2
        let strength: Double

        var usable: Bool { angle.isFinite && (0.35...1.000_001).contains(strength) }

        func agrees(with spin: Double) -> Bool {
            // Include the mathematical boundary after wrapping a quarter turn.
            usable && abs((angle - spin).remainder(dividingBy: .pi / 2)) <= .pi / 18 + 1e-12
        }
    }

    struct Reading: Sendable {
        let lunar: Point
        let solar: Point
        let direction: Ray?
        let candidates: [Slot]
        let resolved: Slot?

        func answer(withRays: Bool) -> Slot? {
            if withRays { return resolved }
            return candidates.count == 1 ? candidates[0] : nil
        }
    }

    private struct Projection: Sendable {
        let slot: Slot
        let lunar: Point
        let solar: Point
        let spin: Double
    }

    /// The same discrete positions that drive the original Metal sculpture.
    /// Build once for both cameras. Never look near the requested PTS first.
    private static let projections: [Projection] = {
        var table: [Projection] = []
        table.reserveCapacity(2 * StereoLab.times.count)
        for (index, time) in StereoLab.times.enumerated() {
            let moon = StereoLab.Dial(near: true, seconds: time.seconds)
            let sun = StereoLab.Dial(near: false, seconds: time.seconds)
            for right in [false, true] {
                let eye = Point((right ? 0.5 : -0.5) * StereoLab.separation, 0)
                func project(_ p: SIMD3<Double>) -> Point {
                    let center = Point(Double(StereoLab.width), Double(StereoLab.height)) * 0.5
                    return center + (Point(p.x, p.y) - eye) * (StereoLab.focal / p.z)
                }
                table.append(Projection(slot: Slot(index: index, right: right),
                                        lunar: project(moon.center), solar: project(sun.center), spin: moon.spin))
            }
        }
        return table
    }()

    static func identify(lunar: Point, solar: Point, direction: Ray?) -> Reading {
        let fits = projections.filter {
            distance_squared($0.lunar, lunar) <= 0.25 && distance_squared($0.solar, solar) <= 0.25
        }
        // A contradictory or missing engraving must veto even a unique pin fit.
        let supported = fits.filter { direction?.agrees(with: $0.spin) == true }
        return Reading(lunar: lunar, solar: solar, direction: direction, candidates: fits.map(\.slot),
                       resolved: supported.count == 1 ? supported[0].slot : nil)
    }

    private struct Pin {
        var sum = Point.zero
        var sumOfSquares = 0.0
        var count = 0

        var center: Point? {
            guard (100...750).contains(count) else { return nil }
            let area = Double(count)
            let center = sum / area
            // A filled disk has mean squared radius A / (2π). Allow 50%
            // extra spread for imperfect edges. Distant highlights can
            // share a pin's centroid but exceed this limit.
            let spread = sumOfSquares / area - length_squared(center)
            guard spread <= 1.5 * area / (2 * .pi) else { return nil }
            return center
        }

        mutating func record(_ x: Int, _ y: Int) {
            let point = Point(Double(x) + 0.5, Double(y) + 0.5)
            sum += point
            sumOfSquares += length_squared(point)
            count += 1
        }
    }

    /// The app passes its opaque upright RGBA8 movie frames. Do not interpret
    /// padding as alpha or convert an arbitrary external photo's pixel layout.
    static func read(_ image: CGImage) throws -> Reading? {
        try Task.checkCancellation()
        let width = StereoLab.width, height = StereoLab.height, stride = image.bytesPerRow
        guard image.width == width, image.height == height, image.bitsPerPixel == 32, image.bitsPerComponent == 8,
              (4 * width ... 8 * width).contains(stride),
              image.colorSpace?.name == CGColorSpace.sRGB, image.decode == nil,
              image.alphaInfo == .noneSkipLast || image.alphaInfo == .premultipliedLast || image.alphaInfo == .last,
              !image.bitmapInfo.contains(.byteOrder32Little),
              let data = image.dataProvider?.data as Data?, data.count >= height * stride else { return nil }
        let alpha = image.alphaInfo != .noneSkipLast
        return try data.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) -> Reading? in
            var moon = Pin(), sun = Pin()
            for y in 0..<height {
                if y.isMultiple(of: 32) { try Task.checkCancellation() }
                let row = y * stride
                for x in 0..<width {
                    let i = row + x * 4
                    if alpha && bytes[i + 3] != 255 { return nil }
                    if bytes[i] > 230 && bytes[i + 1] > 230 && bytes[i + 2] > 230 {
                        if x < width / 2 { moon.record(x, y) }
                        else { sun.record(x, y) }
                    }
                }
                if moon.count > 750 || sun.count > 750 { return nil }
            }
            guard let lunar = moon.center, let solar = sun.center else { return nil }
            return identify(lunar: lunar, solar: solar, direction: ray(lunar, stride: stride, bytes: bytes))
        }
    }

    /// Four long rays repeat every 90 degrees. In a thin ring around the pin,
    /// accumulate a fourth circular moment. Squaring the unit complex number
    /// twice avoids an atan2 and trigonometry at every contributing pixel.
    private static func ray(_ pin: Point, stride: Int, bytes: UnsafeRawBufferPointer) -> Ray? {
        let inner = 72, outer = 83
        let x0 = Int(pin.x), y0 = Int(pin.y)
        guard (outer ..< StereoLab.width - outer).contains(x0),
              (outer ..< StereoLab.height - outer).contains(y0) else { return nil }

        let radiiSquared = Double(inner * inner)...Double(outer * outer)
        func scanRing(_ visit: (Double, Double, Double, UInt8) -> Void) {
            for y in y0 - outer ... y0 + outer {
                for x in x0 - outer ... x0 + outer {
                    let dx = Double(x) + 0.5 - pin.x, dy = Double(y) + 0.5 - pin.y
                    let r2 = dx * dx + dy * dy
                    guard radiiSquared.contains(r2) else { continue }
                    let i = y * stride + x * 4
                    visit(dx, dy, r2, min(bytes[i], bytes[i + 1], bytes[i + 2]))
                }
            }
        }

        var moment = Point.zero, energy = 0.0
        var count = 0
        scanRing { dx, dy, r2, level in
            let weight = Double(level) - 100
            guard weight > 0 else { return }
            let cosine = (dx * dx - dy * dy) / r2, sine = 2 * dx * dy / r2
            moment += Point(cosine * cosine - sine * sine, 2 * cosine * sine) * weight
            energy += weight
            count += 1
        }
        guard count >= 100 else { return nil }
        let ray = Ray(angle: atan2(moment.y, moment.x) / 4, strength: length(moment) / energy)
        guard ray.usable else { return nil }

        // A single bright patch can have a strong fourth moment. Rotate
        // into the measured frame and require support within 15° of each
        // ray. No expected pose or sample time enters either pass.
        let c = cos(ray.angle), s = sin(ray.angle), slope = tan(Double.pi / 12)
        var hits = SIMD4<Int>.zero
        scanRing { dx, dy, _, level in
            guard level >= 125 else { return }
            let u = dx * c + dy * s, v = dy * c - dx * s
            if abs(v) <= abs(u) * slope { hits[u < 0 ? 2 : 0] += 1 }
            else if abs(u) <= abs(v) * slope { hits[v < 0 ? 3 : 1] += 1 }
        }
        return hits.min() >= 12 ? ray : nil
    }
}
