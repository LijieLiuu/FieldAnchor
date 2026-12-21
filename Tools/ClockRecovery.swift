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
        realignmentChallenge()
        futureChallenge()
        futureJitterChallenge()
        boundaryChallenge()
        settlingChallenge()
        shortPauseChallenge()
    }

    // A shared sensor may briefly lead the host. Probe both adjacent
    // representable times and the cost if a new source reports host time.
    private static func shortPauseChallenge() {
        var trials = 0, repeated = 0, earlier = 0, delayed = 0
        var blocked = 0, sameTick = 0, requests = 0
        for origin in [1.0, 100, 12_345, 1_000_000] {
            for leadMS in stride(from: -10, through: 150, by: 5) {
                let last = origin + Double(leadMS) / 1_000
                for gapMS in stride(from: 0, through: 200, by: 5) {
                    let resume = origin + Double(gapMS) / 1_000
                    var clock = SensorClock()
                    precondition(clock.time(sensor: last, received: origin) == last)
                    precondition(clock.pause())
                    clock.resume(at: resume)
                    trials += 1
                    // Start each alternative from the same resumed state.
                    var old = clock
                    if old.time(sensor: last, received: resume) != nil { repeated += 1 }
                    var older = clock
                    if older.time(sensor: last.nextDown, received: resume) != nil { earlier += 1 }
                    var fresh = clock
                    if fresh.time(sensor: resume, received: resume) == nil { delayed += 1 }
                    let first = last >= resume ? last.nextUp : resume
                    let delivery = resume + 0.001
                    if clock.time(sensor: first, received: delivery) != first { blocked += 1 }
                    if clock.time(sensor: first, received: delivery + 0.001) != first { sameTick += 1 }
                    if clock.needsRestart || fresh.needsRestart || old.needsRestart || older.needsRestart {
                        requests += 1
                    }
                }
            }
        }
        print("short_pauses,repeated_passed,earlier_passed,host_at_resume_blocked,first_blocked,twin_blocked,restarts")
        print([trials, repeated, earlier, delayed, blocked, sameTick, requests].map(String.init).joined(separator: ","))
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

    private static func realignmentChallenge() {
        print("arrival_jitter_ms,mapped_trials,realigned_by_5,realigned_by_12")
        for amplitude in [0.002, 0.004, 0.008, 0.012] {
            var seed: UInt64 = 201
            var trials = 0, byFive = 0, byTwelve = 0
            for rate in [24.0, 30, 60, 90, 120] {
                for origin in [1.0, 1_001, 0] {
                    for _ in 0..<10_000 {
                        trials += 1
                        var clock = SensorClock()
                        _ = clock.time(sensor: origin == 0 ? 1 : origin, received: 501.24)
                        var prior = 0.0
                        for tick in 0..<12 {
                            seed = seed &* 6_364_136_223_846_793_005 &+ 1
                            let jitter = Double(seed >> 32) / Double(UInt32.max) * (2 * amplitude) - amplitude
                            let dt = 0.25 + Double(tick) / rate
                            let source = (origin == 0 ? 501 : origin) + dt
                            prior = max(prior + 1e-6, 501 + dt + 0.020 + jitter)
                            _ = clock.time(sensor: source, received: prior)
                            if clock.didRealign {
                                if tick < 5 { byFive += 1 }
                                byTwelve += 1
                            }
                        }
                    }
                }
            }
            print([Int(amplitude * 1_000), trials, byFive, byTwelve].map(String.init).joined(separator: ","))
        }
    }

    private static func futureChallenge() {
        var trials = 0, restarts = 0, early = 0, blocked = 0
        for rate in [5, 24, 30, 60, 90, 120] {
            for skew in [0.151, 0.175, 0.190, 0.191, 0.25, 0.5, 1, 2, 29.9] {
                var clock = SensorClock()
                precondition(clock.time(sensor: 100, received: 100) == 100)
                precondition(clock.pause())
                clock.resume(at: 140)
                trials += 1
                let confirmation = skew <= 0.190 ? 2 * rate : (rate + 1) / 2
                for tick in 0...(3 * rate) {
                    let dt = Double(tick) / Double(rate)
                    if tick == confirmation {
                        var interrupted = clock
                        if interrupted.needsRestart { early += 1 }
                        let fresh = 140 + dt
                        if interrupted.time(sensor: fresh, received: fresh) != fresh { blocked += 1 }
                    }
                    precondition(clock.time(sensor: 140 + dt + skew, received: 140 + dt) == nil)
                }
                if clock.needsRestart { restarts += 1 }
            }
        }
        print("future_trials,requests,early_requests,blocked_fresh")
        print([trials, restarts, early, blocked].map(String.init).joined(separator: ","))
    }

    private static func futureJitterChallenge() {
        print("lead_ms,trials,requests,requests_in_first_second")
        for lead in [0.120, 0.140, 0.145, 0.149, 0.150, 0.500] {
            var trials = 0, requests = 0, early = 0
            for rate in [5, 15, 24, 60, 120] {
                for jitter in [0.004, 0.010, 0.020] {
                    var seed: UInt64 = 138
                    for _ in 0..<1_000 {
                        trials += 1
                        var clock = SensorClock()
                        _ = clock.time(sensor: 100, received: 100)
                        _ = clock.pause()
                        clock.resume(at: 140)
                        var prior = 140.0
                        for tick in 0..<(3 * rate) {
                            seed = seed &* 6_364_136_223_846_793_005 &+ 1
                            let noise = (Double(seed >> 32) / Double(UInt32.max) * 2 - 1) * jitter
                            let t = 140.05 + Double(tick) / Double(rate)
                            prior = max(prior + 0.00003, t + noise)
                            _ = clock.time(sensor: t + lead, received: prior)
                            if tick == rate - 1 && clock.needsRestart { early += 1 }
                        }
                        if clock.needsRestart { requests += 1 }
                    }
                }
            }
            print([Int(lead * 1_000), trials, requests, early].map(String.init).joined(separator: ","))
        }
    }

    private static func boundaryChallenge() {
        var trials = 0, stalled = 0, requests = 0
        for first in [1.0, 501, 1_001] {
            for lead in [0.151, 0.170, 0.30, 1, 29.999, 30, 30.001, 30.040, 30.041, 31] {
                for swing in [0.0, 0.001, 0.019, 0.021] {
                    var clock = SensorClock()
                    precondition(clock.time(sensor: first, received: 501) == 501)
                    var delivered = false
                    for tick in 1...150 {
                        let t = 501 + Double(tick) / 5
                        let delivery = t + (tick.isMultiple(of: 2) ? -swing : swing)
                        if clock.time(sensor: t + lead, received: delivery) != nil { delivered = true }
                        if clock.needsRestart { break }
                    }
                    trials += 1
                    if clock.needsRestart { requests += 1 }
                    if !delivered && !clock.needsRestart { stalled += 1 }
                }
            }
        }
        print("boundary_trials,no_output_or_request,requests")
        print("\(trials),\(stalled),\(requests)")
    }

    private static func settlingChallenge() {
        var short = 0, shortRequests = 0, long = 0, longRequests = 0
        for rate in [5, 7, 15, 24, 30, 60, 75, 90, 120] {
            for startMS in stride(from: 155, through: 600, by: 5) {
                for durationMS in stride(from: 550, through: 1_200, by: 25) {
                    var clock = SensorClock()
                    precondition(clock.time(sensor: 500, received: 500) == 500)
                    let ticks = rate * durationMS / 1_000
                    for tick in 0...ticks {
                        let t = 501 + Double(tick) / Double(rate)
                        let leadMS = Double(startMS) + Double((149 - startMS) * tick) / Double(ticks)
                        _ = clock.time(sensor: t + leadMS / 1_000, received: t)
                    }
                    if durationMS <= 900 {
                        short += 1
                        if clock.needsRestart { shortRequests += 1 }
                    } else {
                        long += 1
                        if clock.needsRestart { longRequests += 1 }
                    }
                }
            }
        }
        print("settle_550_900_ms,requests,settle_925_1200_ms,requests")
        print("\(short),\(shortRequests),\(long),\(longRequests)")
    }
}
