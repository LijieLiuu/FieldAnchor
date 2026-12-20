import Testing
@testable import FieldAnchor

@Suite("Rate-dependent live and replay thresholds")
struct RateBoundaryTests {
    @Test(arguments: [-0.000025, 0.0, 0.000025])
    func roundedReportTimesKeepTheSameDecision(bias: Double) throws {
        // The delay places reports on opposite sides of a microsecond
        // rounding boundary. Exercise real cadences and both sides of a tie.
        enum Case: CaseIterable { case phoneTurn, secondJump, gapTurn, sparseReset }
        for gate in Case.allCases {
            var live = LiveTracking(parameters: .defaults)
            live.arm()
            var receipt = 0.0
            let expected: TrackingDecision
            func send(_ t: Double, _ delay: Double, x: Float = 0, yaw: Float = 0,
                      seen: Bool = true, kind: TrackedObjectKind = .box) {
                receipt = t + delay
                let input = observation(t, x: x, yaw: yaw, kind: kind, detected: seen)
                live.consume(.update(input), receivedAt: receipt)
            }
            switch gate {
            case .phoneTurn:
                for i in 0...3 { send(Double(i) / 6, 0.022, yaw: -3, kind: .phone) }
                send(4.0 / 6, 0.022, yaw: -3 + Float(0.4 + 7.0 / 6 + bias), kind: .phone)
                expected = bias > 0 ? .outlier : .corrected
            case .secondJump:
                let delay = 0.022124712
                send(0, delay)
                send(1.0 / 9, delay, x: 0.1)
                send(2.0 / 9, delay, x: 0.14 + 2.5 / 9 + Float(bias))
                expected = bias > 0 ? .outlier : .reacquired
            case .gapTurn:
                let delay = 0.022031178, epoch = 2008.698
                for i in 0...5 { send(epoch + Double(i) / 5, delay, yaw: -1.6) }
                send(epoch + 1.05, delay, yaw: -1.6, seen: false)
                send(epoch + 1.3, delay, yaw: -1.6 + .pi * 0.875 + Float(bias))
                expected = bias > 0 ? .outlier : .reacquired
            case .sparseReset:
                let delay = 0.022249424
                for i in 0...5 { send(Double(i) / 7, delay) }
                send(7.5 / 7 + bias, delay, x: 0.27)
                expected = bias > 0 ? .reacquired : .outlier
            }
            live.stopRecording(at: receipt)
            let take = try #require(live.recording)
            #expect(live.decision == expected)
            #expect(PreparedReplay(take).sample(at: take.duration).decision == expected)
        }
    }
}
