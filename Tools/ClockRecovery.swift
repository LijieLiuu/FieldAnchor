// Deterministic SensorClock comparison. See BoxFieldLab/Docs/PAUSE_RECOVERY.md.
import Foundation

@main enum ClockRecovery {
    private enum Control: CaseIterable {
        case duplicate, compressed, pair, beforeBoundary, running, future
    }

    static func main() {
        var conflicts = 0, restarts = 0, conflictPacketsPassed = 0
        var controls = 0, falseRestarts = 0, blockedFresh = 0, oldPacketsPassed = 0
        for prior in [10.0, 50, 100, 12_345] {
            for pause in [0.01, 0.2, 1, 10, 30, 30.01, 31, 60, 120] {
                let resume = prior + pause
                var initial = SensorClock()
                precondition(initial.time(sensor: prior, received: prior) == prior)
                precondition(initial.pause() && !initial.pause())
                initial.resume(at: resume)
                for hz in [5.0, 30, 60, 90, 120] {
                    let origins = [0.0, prior, prior + 1, resume - 31, resume + 31, resume + 500]
                    for origin in origins where abs(resume - origin) > 30.000001 {
                        conflicts += 1
                        var clock = initial
                        for tick in 0..<8 {
                            let dt = Double(tick) / hz
                            for copy in 0..<3 {
                                let receipt = resume + dt + Double(copy) * 0.00001
                                if clock.time(sensor: origin + dt, received: receipt) != nil {
                                    conflictPacketsPassed += 1
                                }
                            }
                        }
                        if clock.needsRestart { restarts += 1 }
                    }
                    for mode in Control.allCases {
                        controls += 1
                        var clock = initial
                        for tick in 0..<(mode == .pair ? 2 : 10) {
                            let i = Double(tick)
                            let packet: (sensor: Double, received: Double) = switch mode {
                            case .duplicate: (prior, resume + i * 0.01)
                            case .compressed: (prior + i / hz, resume + i * 0.000001)
                            case .pair: (prior - 40 + i * 0.05, resume + i * 0.05)
                            case .beforeBoundary: (resume - 0.11 + i * 0.01, resume + i * 0.01)
                            case .running: (resume + i * 0.01, resume + i * 0.01)
                            case .future: (resume + 0.5, resume + 0.02)
                            }
                            let result = clock.time(sensor: packet.sensor, received: packet.received)
                            if packet.sensor < resume && result != nil { oldPacketsPassed += 1 }
                        }
                        let next = resume + 0.2
                        if clock.time(sensor: next, received: next) != next { blockedFresh += 1 }
                        if clock.needsRestart { falseRestarts += 1 }
                    }
                }
            }
        }
        print("conflicts,requests,misses,conflict_packets_passed,controls,false_requests,blocked_fresh,pre_resume_passed")
        print([conflicts, restarts, conflicts - restarts, conflictPacketsPassed, controls,
               falseRestarts, blockedFresh, oldPacketsPassed].map(String.init).joined(separator: ","))
        batchChallenge(freshFirst: false)
        batchChallenge(freshFirst: true)
        jitterChallenge()
    }

    private static func batchChallenge(freshFirst: Bool) {
        var initial = SensorClock()
        precondition(initial.time(sensor: 100, received: 100) == 100)
        precondition(initial.pause())
        initial.resume(at: 140)
        if freshFirst {
            precondition(initial.time(sensor: 140, received: 140) == 140)
        }
        var rapid = 0, rapidRequests = 0, other = 0, otherRequests = 0
        var aligned = 0, alignedRequests = 0
        for hz in [5.0, 24, 30, 60, 90, 120, 240] {
            for width in [1, 2, 3, 4, 6, 8] {
                func requested(start: Double, batches: Int, gap: Double) -> Bool {
                    var clock = initial
                    for i in 0..<(batches * width) {
                        let stamp = start + Double(i) / hz
                        let delivery = 140 + Double(i / width) * gap + Double(i) * 0.00003
                        for copy in 0..<3 {
                            let arrival = delivery + Double(copy) * 0.00001
                            precondition(clock.time(sensor: stamp, received: arrival) == nil)
                        }
                    }
                    return clock.needsRestart
                }
                // Three independent batches must fit in the one-second evidence window.
                let cadence = Double(width) / hz
                if cadence <= 0.5 {
                    aligned += 1
                    if requested(start: 100.01, batches: 8, gap: cadence) { alignedRequests += 1 }
                }
                guard width > 1 else { continue }
                for ms in [0.0, 1, 5, 8, 10, 12, 16.667, 20, 25, 30, 40, 50, 100] {
                    let gap = ms * 0.001
                    let restart = requested(start: 100 - 4 * cadence, batches: 4, gap: gap)
                    let intervals = Double(4 * width - 1)
                    if 3 * gap + intervals * 0.00003 < 0.5 * intervals / hz {
                        rapid += 1
                        if restart { rapidRequests += 1 }
                    } else {
                        other += 1
                        if restart { otherRequests += 1 }
                    }
                }
            }
        }
        print("fresh_first,rapid_drains,rapid_requests,other_drains,other_requests,aligned_conflicts,aligned_requests")
        print([freshFirst ? 1 : 0, rapid, rapidRequests, other, otherRequests, aligned, alignedRequests]
            .map(String.init).joined(separator: ","))
    }

    private static func jitterChallenge() {
        var seed: UInt64 = 0xCA23EA211
        var initial = SensorClock()
        precondition(initial.time(sensor: 100, received: 100) == 100)
        precondition(initial.pause())
        initial.resume(at: 140)
        var trials = 0, byFive = 0, byEight = 0, byTwenty = 0
        for hz in [5.0, 24, 30, 60, 90, 120] {
            for jitter in [0.0, 0.002, 0.004, 0.006, 0.010] {
                for _ in 0..<1_000 {
                    trials += 1
                    var clock = initial
                    var previous = 139.0
                    for tick in 0..<20 {
                        // Advance the generator for every report even after a restart.
                        seed = seed &* 6_364_136_223_846_793_005 &+ 1
                        let noise = (2 * Double(seed >> 32) / Double(UInt32.max) - 1) * jitter
                        let dt = Double(tick) / hz
                        let delivery = max(previous + 0.00003, 140.01 + dt + noise)
                        previous = delivery
                        for copy in 0..<3 {
                            let arrival = delivery + Double(copy) * 0.00001
                            precondition(clock.time(sensor: 100.01 + dt, received: arrival) == nil)
                        }
                        if tick == 4 && clock.needsRestart { byFive += 1 }
                        if tick == 7 && clock.needsRestart { byEight += 1 }
                    }
                    if clock.needsRestart { byTwenty += 1 }
                }
            }
        }
        print("jitter_trials,requested_by_5,requested_by_8,requested_by_20")
        print([trials, byFive, byEight, byTwenty].map(String.init).joined(separator: ","))
    }
}
