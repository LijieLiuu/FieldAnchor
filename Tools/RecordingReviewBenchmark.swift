import Dispatch
import Foundation
import Observation
import QuartzCore
import simd

/// Exercise the former inline operation and the actual window action in one
/// optimized macOS process. The generated reports go through LiveTracking.
/// No camera, display, GPU work or headset timing is measured.
@main @MainActor struct RecordingReviewBenchmark {
    private static let trials = 40
    private static let warmups = 4

    private static func capture(_ model: AppModel, count: Int, seconds: Double) -> SpatialTake {
        let id = UUID()
        func send(_ elapsed: Double, at time: Double) {
            let t = Float(elapsed)
            let pose = simd_float4x4.worldUp(position: [0.05 * sin(t), 1, -1], yaw: 0.4 * sin(t))
            let input = RawTrackedObservation(kind: .phone, observationID: id, timestamp: time - 0.017,
                rawWorldTransform: pose, rawBoundingBoxCenter: [0, 0.081, 0],
                rawBoundingBoxExtent: [0.08, 0.162, 0.012], isCurrentlyDetected: true)
            model.receive(.update(input), receivedAt: time)
        }
        model.select(.objectTracking)
        send(0, at: CACurrentMediaTime())
        model.startRecording()
        precondition(model.live.armed)
        let start = CACurrentMediaTime() + 0.1
        for i in 0..<count {
            let t = seconds * Double(i) / Double(count - 1)
            send(t, at: start + t)
        }
        model.stopRecording()
        guard let recording = model.live.recording, recording.frames.count == count,
              recording.timing == .provider, recording.duration == seconds else {
            preconditionFailure("Fixture capture did not preserve its timing")
        }
        return recording
    }

    /// Includes timer wakeup and executor scheduling. Compare both paths
    /// against an idle queue before interpreting a difference in lateness.
    private static func ping() -> Task<UInt64, Never> {
        let deadline = DispatchTime.now().uptimeNanoseconds + 1_000_000
        return Task.detached(priority: .userInitiated) {
            let now = DispatchTime.now().uptimeNanoseconds
            if now < deadline { try? await Task.sleep(nanoseconds: deadline - now) }
            return await MainActor.run { max(DispatchTime.now().uptimeNanoseconds, deadline) - deadline }
        }
    }

    private static func measure(_ label: String, count: Int, seconds: Double) async {
        let model = AppModel(), owner = StudioFiles()
        defer { model.disappear() }
        let take = capture(model, count: count, seconds: seconds)
        let replay = PreparedReplay(take), reference = ReplayAnalysis(replay)
        let camera = StageCamera(preview: replay)
        var samples: [String: [UInt64]] = [:]
        for i in -warmups..<trials {
            var row = ["idle_ping_late": await ping().value]
            for queued in [i.isMultiple(of: 2), !i.isMultiple(of: 2)] {
                model.select(.objectTracking)
                let previous = model.takeID
                let timer = ping()
                let start = DispatchTime.now().uptimeNanoseconds
                if queued {
                    owner.reviewRecording(take, in: model)
                    let sent = DispatchTime.now().uptimeNanoseconds
                    precondition(owner.busy && model.takeID == previous)
                    // The busy flag clears just before installation. This tail
                    // also includes returning control to the caller's task.
                    let ready: UInt64 = await withCheckedContinuation { reply in
                        withObservationTracking { _ = owner.activity } onChange: {
                            reply.resume(returning: DispatchTime.now().uptimeNanoseconds)
                        }
                    }
                    let end = DispatchTime.now().uptimeNanoseconds
                    row["request"] = sent - start
                    row["after_ready"] = end - ready
                    row["completion"] = end - start
                    row["queued_ping_late"] = await timer.value
                } else {
                    model.install(PreparedReplay(take), name: "Last recording")
                    row["synchronous"] = DispatchTime.now().uptimeNanoseconds - start
                    row["sync_ping_late"] = await timer.value
                }
                precondition(owner.canOpen && model.takeID != previous && model.replay.take == take)
                precondition(model.isReplay && !model.playing && model.frame.time == 0 && model.camera == camera)
                precondition(model.analysis.correction.rms == reference.correction.rms)
                precondition(model.analysis.peak(.correction) == reference.peak(.correction))
                precondition(model.analysis.waveform.count == reference.waveform.count)
            }
            if i >= 0 { for (key, value) in row { samples[key, default: []].append(value) } }
        }
        for key in samples.keys.sorted() {
            let times = samples[key]!.sorted().map { Double($0) / 1_000 }
            let n = times.count
            let median = (times[(n - 1) / 2] + times[n / 2]) / 2
            let p95 = times[Int(ceil(Double(n) * 0.95)) - 1]
            print("\(label),\(count),\(seconds),\(key),\(n),\(median),\(p95),\(times[n - 1]),\(reference.waveform.count)")
        }
    }

    static func main() async {
        print("fixture,events,seconds,phase,trials,median_us,p95_us,max_us,waveform_points")
        await measure("short", count: 2, seconds: 0.034)
        await measure("typical", count: 301, seconds: 10)
        await measure("sparse", count: 2, seconds: 60)
        await measure("full", count: SpatialTake.maximumFrameCount, seconds: 60)
    }
}
