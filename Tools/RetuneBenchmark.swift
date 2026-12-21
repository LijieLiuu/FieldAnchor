import Dispatch
import Foundation
import Observation
import Synchronization
import simd

/// Compare equivalent edits on two paused studios in the same optimized
/// process. Includes the model's complete work. No window, GPU or decoder.
@main @MainActor struct RetuneBenchmark {
    private static let trials = 40
    private static let warmups = 4
    private static let playhead = 17.315
    private typealias Fixture = StudioBenchmark.Fixture

    private final class Stamp: Sendable {
        private let recorded = Mutex<UInt64>(0)
        func mark() {
            let timestamp = DispatchTime.now().uptimeNanoseconds
            recorded.withLock { $0 = timestamp }
        }
        var value: UInt64 { recorded.withLock { $0 } }
    }

    /// The timer becomes due 1 ms after scheduling. Lateness includes timer,
    /// task scheduling and MainActor queue delay. It is not a frame deadline.
    private static func ping() -> Task<UInt64, Never> {
        let deadline = DispatchTime.now().uptimeNanoseconds + 1_000_000
        return Task.detached(priority: .userInitiated) {
            let now = DispatchTime.now().uptimeNanoseconds
            if now < deadline { try? await Task.sleep(nanoseconds: deadline - now) }
            return await MainActor.run { max(deadline, DispatchTime.now().uptimeNanoseconds) - deadline }
        }
    }

    @MainActor private struct Results {
        var samples: [String: [UInt64]] = [:]

        mutating func measure(_ studio: AppModel, edits: [StabilizerParameters], queued: Bool) async {
            var row: [String: UInt64] = [:]
            if queued {
                // Synchronous Observation callbacks bracket publication, from
                // parameters' willSet through the pending request's final willSet.
                let first = Stamp(), last = Stamp()
                withObservationTracking { _ = studio.parameters } onChange: { first.mark() }
                let timer = ping()
                let start = DispatchTime.now().uptimeNanoseconds
                for edit in edits { studio.requestRetune(edit) }
                let sent = DispatchTime.now().uptimeNanoseconds
                precondition(studio.retuning && studio.requestedParameters == edits.last)
                withObservationTracking { _ = studio.retuning } onChange: { last.mark() }
                await studio.waitForRetune()
                let finished = DispatchTime.now().uptimeNanoseconds
                precondition(sent <= first.value && first.value <= last.value && last.value <= finished)
                row["request"] = sent - start
                row["install"] = last.value - first.value
                row["completion"] = finished - start
                row["queued_ping_late"] = await timer.value
            } else {
                let timer = ping()
                let start = DispatchTime.now().uptimeNanoseconds
                for edit in edits { studio.apply(edit) }
                row["synchronous"] = DispatchTime.now().uptimeNanoseconds - start
                row["sync_ping_late"] = await timer.value
            }
            for (key, value) in row { samples[key, default: []].append(value) }
        }

        func printRows(_ label: String, checksum: Double) {
            for key in samples.keys.sorted() {
                let times = samples[key]!.sorted().map { Double($0) / 1_000 }
                let n = times.count
                let median = (times[(n - 1) / 2] + times[n / 2]) / 2
                let p95 = times[Int(ceil(Double(n) * 0.95)) - 1]
                print("\(label),\(key),\(n),\(median),\(p95),\(times[n-1]),\(checksum)")
            }
        }
    }

    static func main() async throws {
        print("take,events,operation,camera,edits,phase,trials,median_us,p95_us,max_us,checksum")
        for fixture in [Fixture.syntheticPhone, .providerPhone] {
            let take = try SpatialTake.decode(fixture.makeTake().encode())
            var noLead = take.parameters
            noLead.predictionLeadTime = 0
            let presets = [StabilizerPreset.smooth.parameters, StabilizerPreset.responsive.parameters]
            for manual in [false, true] {
                await run(fixture, take, "lead", [noLead, take.parameters], manual: manual)
                await run(fixture, take, "preset", presets, manual: manual)
            }
            if fixture == .syntheticPhone {
                // Submit all 16 edits without returning control to the actor.
                // Compare to performing every edit synchronously in turn.
                let earlier = (1...15).map { index in
                    var edit = StabilizerParameters.defaults
                    edit.predictionAlpha = Float(index) / 20
                    return edit
                }
                await run(fixture, take, "burst", presets, manual: false, earlier: earlier)
            }
        }
    }

    private static func run(_ fixture: Fixture, _ take: SpatialTake, _ operation: String,
                            _ settings: [StabilizerParameters], manual: Bool,
                            earlier: [StabilizerParameters] = []) async {
        let models = [AppModel(), AppModel()]
        defer { for studio in models { studio.disappear() } }
        let source = PreparedReplay(take)
        let analysis = ReplayAnalysis(source)
        for studio in models {
            studio.install(source, name: fixture.rawValue, time: playhead, analysis: analysis)
            if manual { studio.camera.zoom = 1.25 }
        }
        let initial = models[0].camera
        // Compare both paths to reconstruction from the original take, outside timing.
        let oracle = settings.map { parameters in
            let replay = PreparedReplay(take, parameters: parameters)
            return (replay.sample(at: playhead), ReplayAnalysis(replay), StageCamera(preview: replay))
        }
        var results = Results()
        var checksum = 0.0
        for i in 0..<(trials + warmups) {
            if i == warmups { results = Results() }
            let slot = i % 2
            let edits = earlier + [settings[slot]]
            let (expected, report, camera) = oracle[slot]
            // Alternate both order and target to exercise both timings per target.
            for choice in (i % 4 == 0 || i % 4 == 3 ? [0, 1] : [1, 0]) {
                let studio = models[choice]
                await results.measure(studio, edits: edits, queued: choice == 1)
                precondition(!studio.retuning && studio.parameters == settings[slot])
                precondition(studio.replay.parameters == settings[slot] && studio.frame.time == playhead)
                precondition(studio.frame.state.displayWorldTransform == expected.state.displayWorldTransform)
                precondition(studio.camera == (manual ? initial : camera))
                precondition(studio.analysis.markers == report.markers)
                precondition(studio.analysis.correction.rms == report.correction.rms)
                precondition(studio.analysis.angleCorrection.p95 == report.angleCorrection.p95)
                precondition(studio.analysis.observedError.peak == report.observedError.peak)
                if i >= warmups {
                    checksum += Double(studio.frame.state.displayWorldTransform.translation.x)
                    checksum += Double(studio.analysis.correction.rms ?? 0)
                    checksum += Double(studio.analysis.angleCorrection.p95 ?? 0)
                }
            }
        }
        // A live filter edit intentionally leaves the hidden take alone.
        // Measure the one-time rebuild when switching back to that take.
        if operation == "preset" && !manual {
            let studio = models[0]
            for i in 0..<(trials + warmups) {
                let slot = i % 2
                let (expected, report, camera) = oracle[slot]
                let hidden = studio.analysis.id
                studio.select(.manualScripted)
                studio.requestRetune(settings[slot])
                precondition(studio.analysis.id == hidden && studio.live.filter.parameters == settings[slot])
                let start = DispatchTime.now().uptimeNanoseconds
                studio.select(.replayScenario)
                let elapsed = DispatchTime.now().uptimeNanoseconds - start
                precondition(!studio.retuning && studio.replay.parameters == settings[slot])
                precondition(studio.frame.time == playhead && studio.camera == camera)
                precondition(studio.frame.state.displayWorldTransform == expected.state.displayWorldTransform)
                precondition(studio.analysis.correction.rms == report.correction.rms)
                if i >= warmups { results.samples["live_return", default: []].append(elapsed) }
            }
        }
        let label = "\(fixture.rawValue),\(take.frames.count),\(operation),\(manual ? "manual" : "auto"),\(earlier.count+1)"
        results.printRows(label, checksum: checksum)
    }
}
