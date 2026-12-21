import CoreGraphics
import CoreMedia
import Foundation
import Testing
import simd
@testable import FieldAnchor

@Suite("Picture identification independent of container time", .serialized)
struct StereoDialClockTests {
    private typealias Clock = StereoDialClock
    private typealias Point = Clock.Point

    private struct Landmarks {
        let moon, sun: Point
        let angle: Double

        init(_ index: Int, right: Bool = false) {
            let time = StereoLab.times[index].seconds
            let dial = StereoLab.Dial(near: true, seconds: time)
            angle = dial.spin
            // Explicit camera units, independent of the projection table.
            func project(_ c: SIMD3<Double>) -> Point {
                let f = 640 / tan(25 * Double.pi / 180)
                let x = right ? 0.0055 : -0.0055
                return Point(640 + (c.x - x) / c.z * f, 360 + c.y / c.z * f)
            }
            moon = project(dial.center)
            sun = project(StereoLab.Dial(near: false, seconds: time).center)
        }
    }

    @Test func everyDiscreteSlotIsUniqueOnlyWithTheCompass() {
        var ambiguous: [Clock.Slot] = []
        var all: [Landmarks] = []
        for i in 0..<240 {
            for right in [false, true] {
                let p = Landmarks(i, right: right)
                all.append(p)
                let slot = Clock.Slot(index: i, right: right)
                let result = Clock.identify(lunar: p.moon, solar: p.sun, direction: .init(angle: p.angle, strength: 1))
                #expect(result.resolved == slot)
                if result.candidates.count > 1 {
                    #expect(result.candidates.map(\.index) == [65, 135])
                    ambiguous.append(slot)
                }
            }
        }
        #expect(ambiguous.map(\.index) == [65, 65, 135, 135])

        // Two half-pixel acceptance discs can intersect only if centers
        // differ by at most one pixel for EACH pin. Check all 114,960 pairs.
        var overlaps = 0
        for (i, a) in all.enumerated() {
            for b in all.prefix(i) where distance(a.moon, b.moon) <= 1 && distance(a.sun, b.sun) <= 1 {
                overlaps += 1
                let separation = abs((a.angle - b.angle).remainder(dividingBy: .pi / 2))
                #expect(separation > 20 * .pi / 180)
            }
        }
        #expect(overlaps == 2)
    }

    @Test func aDifferenceRequiresBothTimesAndTheSameCamera() {
        let a = Clock.Slot(index: 120, right: false)
        let b = Clock.Slot(index: 135, right: false)
        let right = Clock.Slot(index: 135, right: true)
        #expect(DialComparison.seconds(a, b, first: 120, second: 135, requireLeft: true) == 0.375)
        #expect(DialComparison.seconds(a, nil, first: 120, second: 135, requireLeft: false) == nil)
        #expect(DialComparison.seconds(a, b, first: 120, second: 65, requireLeft: true) == nil)
        #expect(DialComparison.seconds(a, right, first: 120, second: 135, requireLeft: false) == nil)
        #expect(DialComparison.seconds(right, right, first: 135, second: 135, requireLeft: true) == nil)
        #expect(DialComparison.seconds(right, right, first: 135, second: 135, requireLeft: false) == 0)
        let alias = Landmarks(135)
        let read = Clock.identify(lunar: alias.moon, solar: alias.sun, direction: .init(angle: alias.angle, strength: 1))
        #expect(read.answer(withRays: false) == nil)
        #expect(read.answer(withRays: true) == b)
    }

    @Test func boundsAreInclusiveAndQuarterTurnsAreIndistinguishable() {
        for index in 0..<240 {
            let spin = Landmarks(index).angle
            for sign in [-1.0, 1.0] {
                let edge = spin + sign * .pi / 18
                #expect(Clock.Ray(angle: edge, strength: 0.35).agrees(with: spin))
                #expect(!Clock.Ray(angle: edge + sign * 1e-9, strength: 1).agrees(with: spin))
                #expect(Clock.Ray(angle: spin + sign * .pi / 2, strength: 1).agrees(with: spin))
            }
            #expect(!Clock.Ray(angle: spin, strength: 0.349).agrees(with: spin))
            #expect(!Clock.Ray(angle: .nan, strength: 1).agrees(with: spin))
        }
        let p = Landmarks(120)
        let axis = Point(0.5, 0)
        let ray = Clock.Ray(angle: p.angle, strength: 1)
        #expect(Clock.identify(lunar: p.moon + axis * 0.9999, solar: p.sun, direction: ray).resolved?.index == 120)
        #expect(Clock.identify(lunar: p.moon, solar: p.sun + axis * 1.0001, direction: ray).candidates.isEmpty)
        #expect(Clock.identify(lunar: p.moon, solar: p.sun, direction: nil).resolved == nil)
    }

    private enum PinFault { case missingMoon, hollowMoon, splitSun }

    // Draw only the evidence, with explicit row padding and no video decoder.
    // Each entry in rayPixels caps one ray's support in raster order.
    private func image(slot: Int = 65, spin: Double = 0, pinFault: PinFault? = nil,
                       rayPixels: [Int] = [.max, .max, .max, .max], rayLevel: UInt8 = 200,
                       alpha: CGImageAlphaInfo = .noneSkipLast, pad: UInt8 = 0,
                       invert: Bool = false, clipped: Bool = false) throws -> CGImage {
        let stride = 6_000, w = 1280, h = 720
        let p = Landmarks(slot)
        let center = clipped ? Point(18, 20) : p.moon
        var bytes = Data(repeating: 0, count: h * stride)
        bytes.withUnsafeMutableBytes { (pixels: UnsafeMutableRawBufferPointer) in
            if pad != 0 {
                for y in 0..<h {
                    for x in 0..<w { pixels[y * stride + 4 * x + 3] = pad }
                }
            }
            func put(_ x: Int, _ y: Int, _ value: UInt8) {
                let i = y * stride + 4 * x
                pixels[i] = value
                pixels[i + 1] = value
                pixels[i + 2] = value
            }
            for (pin, lunar) in [(center, true), (p.sun, false)] {
                if lunar && pinFault == .missingMoon { continue }
                for y in Int(pin.y) - 12 ... Int(pin.y) + 12 {
                    for x in Int(pin.x) - 12 ... Int(pin.x) + 12 {
                        let q = Point(Double(x) + 0.5, Double(y) + 0.5)
                        let r2 = distance_squared(q, pin)
                        guard r2 < 100 else { continue }
                        if lunar && pinFault == .hollowMoon && r2 < 36 { continue }
                        if !lunar && pinFault == .splitSun {
                            put(x - 45, y, 255)
                            put(x + 45, y, 255)
                        } else { put(x, y, 255) }
                    }
                }
            }
            if !clipped {
                for (ray, limit) in rayPixels.enumerated() {
                    var drawn = 0
                    let theta = p.angle + spin + Double(ray) * .pi / 2
                    let axis = Point(cos(theta), sin(theta))
                    for y in Int(center.y) - 84 ... Int(center.y) + 84 {
                        for x in Int(center.x) - 84 ... Int(center.x) + 84 {
                            let q = Point(Double(x) + 0.5, Double(y) + 0.5) - center
                            if drawn < limit, (73...82).contains(dot(axis, q)), abs(dot(Point(-axis.y, axis.x), q)) < 6 {
                                put(x, y, rayLevel)
                                drawn += 1
                            }
                        }
                    }
                }
            }
        }
        let provider = try #require(CGDataProvider(data: bytes as CFData))
        let space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        let table: [CGFloat] = [1, 0, 1, 0, 1, 0]
        return try table.withUnsafeBufferPointer { reverse in
            try #require(CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: stride,
                space: space, bitmapInfo: CGBitmapInfo(rawValue: alpha.rawValue), provider: provider,
                decode: invert ? reverse.baseAddress : nil, shouldInterpolate: false, intent: .defaultIntent))
        }
    }

    @Test func paddingIsNotAlphaAndFalseReinterpretationsAreRejected() throws {
        for padding: UInt8 in [0, 127, 255] {
            let result = try #require(try Clock.read(image(pad: padding)))
            #expect(result.candidates.map(\.index) == [65, 135])
            #expect(result.resolved?.index == 65)
        }
        #expect(try Clock.read(image(alpha: .last, pad: 255))?.resolved?.index == 65)
        #expect(try Clock.read(image(alpha: .last, pad: 0)) == nil)
        #expect(try Clock.read(image(invert: true)) == nil)
    }

    @Test func missingOrConflictingCluesDoNotSilentlyUseAPinFit() throws {
        #expect(try Clock.read(image(pinFault: .missingMoon)) == nil)
        #expect(try Clock.read(image(clipped: true))?.resolved == nil)
        let weak = try #require(try Clock.read(image(slot: 120, rayPixels: [1])))
        #expect(weak.candidates.count == 1 && weak.resolved == nil && weak.direction == nil)
        #expect(try Clock.read(image(slot: 120, spin: .pi / 6))?.resolved == nil)
        #expect(try Clock.read(image(slot: 120, spin: .pi / 2))?.resolved?.index == 120)
    }

    @Test func aPlausibleCentroidCanComeFromDisconnectedOrHollowMarks() throws {
        // Both false pins still have plausible areas and centers. Reject
        // them before offering even the pin-only answer.
        #expect(try Clock.read(image(slot: 120, pinFault: .splitSun)) == nil)
        #expect(try Clock.read(image(slot: 120, pinFault: .hollowMoon)) == nil)
    }

    @Test func aStrongMomentNeedsFourVisibleRays() throws {
        // All cases have over 100 contributing pixels and nearly identical
        // phase. A missing or weak sector must veto a unique pin fit.
        for limits in [[Int.max], [.max, .max], [.max, .max, .max], [.max, .max, .max, 11]] {
            let reading = try #require(try Clock.read(image(slot: 120, rayPixels: limits)))
            #expect(reading.answer(withRays: false)?.index == 120)
            #expect(reading.direction == nil && reading.resolved == nil)
        }
        let dim = try #require(try Clock.read(image(slot: 120, rayLevel: 124)))
        #expect(dim.direction == nil && dim.resolved == nil)
        let edge = try #require(try Clock.read(image(slot: 120, rayPixels: [.max, .max, .max, 12], rayLevel: 125)))
        #expect(edge.resolved?.index == 120)
    }

    @Test func aThirtyDegreeChangeCanImitateTheOtherAliasedTime() throws {
        // Identifying a pattern cannot authenticate a picture. A rotated
        // compass on pair 66 passes as pair 136. Withhold the time comparison
        // when that inferred time contradicts the sample we asked for.
        let changed = try #require(try Clock.read(image(slot: 65, spin: .pi / 6)))
        #expect(changed.candidates.map(\.index) == [65, 135])
        #expect(changed.resolved == Clock.Slot(index: 135, right: false))
        #expect(DialComparison.seconds(changed.resolved, changed.resolved, first: 65, second: 135,
                                       requireLeft: true) == nil)
    }

    @available(macOS 26, *)
    @Test func authoredPeakAndRepeatedPositionsSurviveRealDecoding() async throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let source = root.appendingPathComponent("BoxFieldLab/Docs/Media/Solar-Lunar.mov")
        let movie = try await ExternalStereoMovie.open(ScopedFile(source), policy: .available)
        #expect(movie.timestamps == StereoLab.times)
        for i in [135, 120, 65, 239, 0] {
            let image = try await movie.timingImage(i)
            let read = try #require(try Clock.read(image))
            #expect(read.candidates.count == (i == 135 || i == 65 ? 2 : 1))
            #expect(read.resolved?.index == i)
            if movie.stereoEnabled {
                let pair = try await movie.decode(i)
                #expect(try Clock.read(pair.right)?.resolved == Clock.Slot(index: i, right: true))
                #expect(read.resolved?.right == false)
            }
        }
    }
}
