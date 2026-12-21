import AVFoundation
import CoreGraphics
import Foundation

/// The writer logs what it rendered. The reader sees only decoded pixels.
/// Score against that log and the container independently, after the reads.
enum StereoClockStudy {
    typealias Slot = StereoDialClock.Slot

    struct Exposure {
        let time: CMTime
        let right: Bool
        let control: String
        var turnDegrees = 0
    }

    enum Fixture: String, CaseIterable {
        case native14, native6, native3, faults14, uniform14

        var megabits: Int {
            switch self {
            case .native6: 6
            case .native3: 3
            default: 14
            }
        }

        /// Zero-based frame indices. Only the indicated eye changes on
        /// one-sided faults. The engraved rays rotate independently of the
        /// center in the final three controls and repeat every quarter turn.
        func exposure(_ i: Int, right: Bool) -> Exposure {
            let times = StereoLab.times
            let native = Exposure(time: times[i], right: right, control: "native")
            if self == .uniform14 {
                let time = CMTime(value: Int64(i) * 2_000, timescale: StereoLab.scale)
                return Exposure(time: time, right: right, control: "uniform")
            }
            guard self == .faults14 else { return native }
            func substitute(_ index: Int, _ name: String) -> Exposure {
                Exposure(time: times[index], right: right, control: name)
            }
            switch i {
            case 24: return substitute(23, "duplicate")
            case 50: return substitute(170, "distant")
            case 65 where right: return substitute(135, "alias")
            case 96: return Exposure(time: times[i], right: !right, control: "swapEyes")
            case 120: return substitute(135, "meanRate")
            case 135 where !right: return substitute(65, "alias")
            case 150 where right: return substitute(151, "oneEye")
            case 169, 170: return substitute(339 - i, "exchange")
            case 210, 220, 230:
                let turn = i == 210 ? 30 : (i == 220 ? 90 : 2)
                return Exposure(time: times[i], right: right, control: "engraving", turnDegrees: turn)
            default: return native
            }
        }
    }

    private struct Observation {
        let reading: StereoDialClock.Reading?
        let elapsed: UInt64

        init(_ image: CGImage) throws {
            let start = DispatchTime.now().uptimeNanoseconds
            reading = try StereoDialClock.read(image)
            elapsed = DispatchTime.now().uptimeNanoseconds - start
        }
    }

    private static func observe(_ url: URL) async throws -> [Observation] {
        let clip = try await ExternalStereoMovie.open(ScopedFile(url))
        var views = [Observation]()
        for i in clip.timestamps.indices {
            let pair = try await clip.decode(i)
            try autoreleasepool {
                views.append(try Observation(pair.left))
                views.append(try Observation(pair.right))
            }
        }
        guard clip.timestamps == StereoLab.times, clip.duration == StereoLab.end else {
            throw LabError("The container schedule changed.")
        }
        return views
    }

    private struct Score {
        var correct = 0, wrong = 0, unresolved = 0

        mutating func compare(_ guess: Slot?, with exposure: Exposure) -> String {
            guard let guess else {
                unresolved += 1
                return "unresolved"
            }
            if guess.time == exposure.time && guess.right == exposure.right {
                correct += 1
                return "correct"
            }
            wrong += 1
            return "wrong"
        }

        var counts: String { "\(correct)/\(wrong)/\(unresolved)" }
    }

    private static func eye(_ right: Bool) -> String { right ? "right" : "left" }

    private static func verdict(_ guess: Slot?, _ declared: Slot) -> String {
        guard let guess else { return "unresolved" }
        return guess == declared ? "match" : "conflict"
    }

    private static func describe(_ slot: Slot?) -> [String] {
        guard let slot else { return ["", "", ""] }
        return [String(slot.index), eye(slot.right), String(slot.time.value)]
    }

    static func run(in folder: URL) async throws {
        var csv = "fixture,index,eye,target_mbps,pts_60000,control,render_60000,render_eye,turn_deg,"
        csv += "lunar_x,lunar_y,solar_x,solar_y,ray_deg,ray_strength,pin_count,"
        csv += "pin_index,pin_eye,pin_60000,read_index,read_eye,read_60000,"
        csv += "metadata_vs_render,pins_vs_render,read_vs_render,pins_vs_pts,read_vs_pts\n"
        var costs = "fixture,index,eye,read_ns\n"
        var summary = "Solar & Lunar    \(ProcessInfo.processInfo.operatingSystemVersionString)\n"
        summary += "240 pairs per fixture. Counts show correct/wrong/unresolved time and eye against the rendered input.\n"
        summary += "Read times exclude decode and scoring. First read included.\n"

        for fixture in Fixture.allCases {
            // Use the shell's private staging folder even if Foundation
            // chooses a system temp directory. Only the tables get published.
            let url = folder.appendingPathComponent(UUID().uuidString + ".mov")
            defer { try? FileManager.default.removeItem(at: url) }
            let log = try await MakeStereoLab.write(to: url, fixture: fixture)
            let views = try await observe(url)
            guard views.count == log.count, views.count == 2 * StereoLab.times.count else {
                throw LabError("Incomplete view log.")
            }
            var metadata = Score(), pins = Score(), clock = Score(), ambiguous = 0
            for (j, observation) in views.enumerated() {
                let declared = Slot(index: j / 2, right: !j.isMultiple(of: 2))
                let input = log[j], reading = observation.reading
                let count = reading?.candidates.count ?? 0
                if count > 1 { ambiguous += 1 }
                let pin = count == 1 ? reading?.candidates.first : nil
                let result = reading?.resolved
                var row = [fixture.rawValue, String(declared.index), eye(declared.right)]
                costs += (row + [String(observation.elapsed)]).joined(separator: ",") + "\n"
                row += [String(fixture.megabits), String(declared.time.value), input.control,
                        String(input.time.value), eye(input.right), String(input.turnDegrees)]
                let measures = [reading?.lunar.x, reading?.lunar.y, reading?.solar.x, reading?.solar.y,
                                reading?.direction.map { $0.angle * 180 / .pi }, reading?.direction?.strength]
                row += measures.map { $0.map { String($0) } ?? "" }
                row += [String(count)] + describe(pin) + describe(result)
                row += [metadata.compare(declared, with: input), pins.compare(pin, with: input),
                        clock.compare(result, with: input), verdict(pin, declared), verdict(result, declared)]
                csv += row.joined(separator: ",") + "\n"
            }
            let times = views.map(\.elapsed).sorted()
            let mid = times.count / 2
            let p50 = Double(times[mid - 1] + times[mid]) / 2e6
            let p95 = Double(times[(95 * times.count - 1) / 100]) / 1e6
            summary += "\(fixture.rawValue)    metadata \(metadata.counts)    pins \(pins.counts) "
            summary += "(\(ambiguous) ambiguous)    pins + rays \(clock.counts)"
            summary += String(format: "    P50 %.3f ms    P95 %.3f ms\n", p50, p95)
        }
        for (name, contents) in [("picture-time.csv", csv), ("picture-time-cost.csv", costs), ("summary.txt", summary)] {
            try contents.write(to: folder.appendingPathComponent(name), atomically: true, encoding: .utf8)
        }
    }
}
