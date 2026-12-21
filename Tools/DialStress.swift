import CoreGraphics
import Foundation
import simd

/// Construct only two pin masks and a sampled compass on black. An agreement
/// means an answer equal to the authored slot. Some deliberately damaged
/// patterns can satisfy that condition. Report abstentions separately.
@main enum DialStress {
    private enum Pins { case solid, split, hollow }

    private struct Pattern {
        let name: String
        var pins = Pins.solid
        var rays = 4
        var level: UInt8 = 190
        var pixelsPerRay = Int.max
        var turn = 0.0
    }

    private static let controls: [Pattern] = [
        .init(name: "four"),
        .init(name: "missing", rays: 0),
        .init(name: "one", rays: 1),
        .init(name: "two", rays: 2),
        .init(name: "three", rays: 3),
        .init(name: "weakOne", rays: 1, level: 101),
        .init(name: "weakFour", level: 101),
        .init(name: "splitPins", pins: .split),
        .init(name: "splitAndWeak", pins: .split, rays: 1, level: 101),
        .init(name: "hollowPins", pins: .hollow),
        .init(name: "sparsePatches", level: 150, pixelsPerRay: 26),
        .init(name: "rotated45", turn: 45),
        .init(name: "rotated90", turn: 90),
        .init(name: "rotated30", turn: 30)
    ]

    private static func image(_ pattern: Pattern, index: Int, right: Bool) -> CGImage {
        typealias Point = SIMD2<Double>
        let width = 1280, height = 720
        let time = StereoLab.times[index].seconds
        let moon = StereoLab.Dial(near: true, seconds: time)
        let sun = StereoLab.Dial(near: false, seconds: time)
        func project(_ center: SIMD3<Double>) -> Point {
            let x = right ? 0.0055 : -0.0055
            let focal = 640 / tan(25 * Double.pi / 180)
            return Point(640, 360) + Point(center.x - x, center.y) * (focal / center.z)
        }
        let pivot = project(moon.center)
        var data = Data(repeating: 0, count: width * height * 4)
        data.withUnsafeMutableBytes { (bytes: UnsafeMutableRawBufferPointer) in
            func mark(_ x: Int, _ y: Int, _ level: UInt8) {
                let j = (y * width + x) * 4
                bytes[j] = level
                bytes[j + 1] = level
                bytes[j + 2] = level
            }
            for pin in [pivot, project(sun.center)] {
                for y in Int(pin.y) - 10 ... Int(pin.y) + 10 {
                    for x in Int(pin.x) - 10 ... Int(pin.x) + 10 {
                        let r2 = distance_squared(Point(Double(x) + 0.5, Double(y) + 0.5), pin)
                        guard pattern.pins == .hollow ? (25..<85).contains(r2) : r2 < 60 else { continue }
                        if pattern.pins == .split {
                            mark(x - 45, y, 255)
                            mark(x + 45, y, 255)
                        } else { mark(x, y, 255) }
                    }
                }
            }
            for ray in 0..<pattern.rays {
                let angle = moon.spin + pattern.turn * .pi / 180 + Double(ray) * .pi / 2
                let u = Point(cos(angle), sin(angle))
                let v = Point(-u.y, u.x)
                var hits = 0
                for y in Int(pivot.y) - 83 ... Int(pivot.y) + 83 {
                    for x in Int(pivot.x) - 83 ... Int(pivot.x) + 83 {
                        let p = Point(Double(x) + 0.5, Double(y) + 0.5) - pivot
                        guard hits < pattern.pixelsPerRay, (73...82).contains(dot(p, u)), abs(dot(p, v)) < 6.3
                        else { continue }
                        mark(x, y, pattern.level)
                        hits += 1
                    }
                }
            }
        }
        guard let space = CGColorSpace(name: CGColorSpace.sRGB), let source = CGDataProvider(data: data as CFData),
              let result = CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                    bytesPerRow: width * 4, space: space, bitmapInfo: .init(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                    provider: source, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
        else { fatalError("Could not build dial fixture") }
        return result
    }

    private struct Score {
        var agree = 0, other = 0, unresolved = 0
        mutating func record(_ matches: Bool?) {
            switch matches {
            case true: agree += 1
            case false: other += 1
            case nil: unresolved += 1
            }
        }
        var csv: String { "\(agree),\(other),\(unresolved)" }
    }

    static func main() throws {
        print("pattern,views,frozen_agree,frozen_other,frozen_unresolved,current_agree,current_other,current_unresolved")
        for control in controls {
            var frozen = Score(), current = Score()
            for i in StereoLab.times.indices {
                for right in [false, true] {
                    try autoreleasepool {
                        let picture = image(control, index: i, right: right)
                        let before = try FrozenClock.read(picture)?.resolved
                        let after = try StereoDialClock.read(picture)?.resolved
                        frozen.record(before.map { $0.index == i && $0.right == right })
                        current.record(after.map { $0.index == i && $0.right == right })
                    }
                }
            }
            print("\(control.name),\(2 * StereoLab.times.count),\(frozen.csv),\(current.csv)")
        }
    }
}
