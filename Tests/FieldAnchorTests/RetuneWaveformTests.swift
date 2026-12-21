import Testing
import simd
@testable import FieldAnchor

@Suite("Retune waveform partitions", .serialized)
struct RetuneWaveformTests {
    private typealias Point = ReplayAnalysis.Point

    private func same(_ a: Point, _ b: Point) -> Bool {
        a.time == b.time && a.state == b.state && ReplayAnalysis.Metric.allCases.allSatisfy {
            $0.value(a) == $0.value(b) && $0.held(a) == $0.held(b)
        }
    }

    // At 90 Hz the first delivery contributes one point, every subsequent
    // delivery two. An optional terminal event adds just the endpoint.
    @Test(arguments: [4_095, 4_096, 4_097, 6_143, 6_144, 6_145, 8_191, 8_192, 8_193])
    func continuousAndPartitionedSamplingMatchIndependentSeeks(count: Int) throws {
        let truth = SpatialTake.Pose(position: .zero, rotation: [0, 0, 0, 1])
        let last = count / 2
        var frames: [SpatialTake.Frame] = []
        var times: [Double] = []
        for i in 0...last {
            let us = (i * 1_000_000 + 45) / 90
            let event: SpatialTake.Event
            if i == last && count.isMultiple(of: 2) { event = .end }
            else if i == 1_024 { event = .removed }
            else if (2_010..<2_115).contains(i) { event = .unavailable }
            else { event = .pose }
            let value = Float(i % 11) * 0.0001
            let pose = SpatialTake.Pose(position: [i == 3_072 ? 1 : value, 0, 0],
                                       rotation: simd_quatf(angle: value * 20, axis: [0, 1, 0]).vector)
            frames.append(.init(timeUs: us, event: event, observation: event == .pose ? pose : nil,
                                reference: truth))
            if i > 0 && event != .end { times.append(Double(us - 1) / 1_000_000) }
            times.append(Double(us) / 1_000_000)
        }
        let take = try SpatialTake(source: .synthetic, kind: .box, center: [0.04, 0.05, 0.02],
                                   extent: [0.2, 0.1, 0.1], parameters: .defaults, frames: frames)
        let replay = PreparedReplay(take)
        let report = ReplayAnalysis(replay)
        try #require(report.waveform.count == count && report.points.count == frames.count)
        for (time, actual) in zip(times, report.waveform) {
            let expected = Point(replay.sample(at: time), comparingWith: replay)
            if !same(actual, expected) {
                Issue.record("Waveform differs from a random seek at \(time) s with \(count) samples")
                return
            }
        }
        var yaw: [Float] = []
        for (event, actual) in zip(frames, report.points) {
            let frame = replay.sample(at: event.seconds)
            if !same(actual, Point(frame, comparingWith: replay)) {
                Issue.record("Scored sample differs at \(event.timeUs) µs with \(count) samples")
                return
            }
            if let value = frame.state.yawCorrectionDegrees { yaw.append(value) }
        }
        let expected = Statistics(yaw)
        #expect(report.yawCorrection.count == expected.count && report.yawCorrection.rms == expected.rms)
        for metric in ReplayAnalysis.Metric.allCases {
            for held in [false, true] {
                let read = held ? metric.held : metric.value
                let largest = report.waveform.compactMap(read).max()
                let first = largest.flatMap { peak in report.waveform.first { read($0) == peak } }
                #expect(report.peak(metric, held: held)?.value == largest)
                #expect(report.peak(metric, held: held)?.time == first?.time)
            }
        }
    }
}
