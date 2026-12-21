import Testing
@testable import FieldAnchor

@Suite("Discontinuous provider clocks")
struct SensorClockRecoveryTests {
    @Test(arguments: [0.35, 27.0, 31, 100, 500])
    func twoBurstsCannotChangeTheClock(jump: Double) {
        var clock = SensorClock()
        #expect(clock.time(sensor: 1, received: 501) == 501)
        for (tick, delivery) in [0.0, 0.0001, 0.020].enumerated() {
            let report = clock.time(sensor: 1 + jump + Double(tick) / 120, received: 501 + delivery)
            #expect(report == nil && !clock.needsRestart && !clock.didRealign)
            #expect(clock.offset == 500)
        }
        #expect(clock.time(sensor: 1.03, received: 501.04) == 501.03)
    }

    @Test(arguments: [5, 30, 60, 90, 120])
    func persistentFutureReportsRequestAFreshSubscriptionWithoutRetiming(hz: Int) {
        for resumed in [false, true] {
            var clock = SensorClock()
            if resumed {
                #expect(clock.time(sensor: 100, received: 100) == 100)
                _ = clock.pause()
                clock.resume(at: 140)
            }
            for tick in 0...hz {
                let dt = Double(tick) / Double(hz)
                for copy in 0..<3 {
                    let receipt = 140 + dt + Double(copy) * 0.00001
                    #expect(clock.time(sensor: 140.5 + dt, received: receipt) == nil)
                    #expect(clock.needsRestart == (dt >= 0.5))
                    #expect(!clock.didRealign && !clock.mappedEpoch)
                }
            }
        }
    }

    @Test(arguments: [0.30, 1.0, 29.999])
    func anUnusableReplacementClockNeedsTwoSecondsOfEvidence(lead: Double) {
        var clock = SensorClock()
        #expect(clock.time(sensor: 1, received: 501) == 501)
        for tick in 0...10 {
            let t = 502 + Double(tick) / 5
            #expect(clock.time(sensor: t + lead, received: t) == nil)
            #expect(!clock.didRealign && clock.offset == 500)
            #expect(clock.needsRestart == (tick == 10))
        }
    }

    @Test(arguments: [0.001, 0.019, 0.021])
    func crossingTheEpochThresholdCannotStallTheStream(jitter: Double) {
        for initial in [1.0, 501] {
            var clock = SensorClock()
            #expect(clock.time(sensor: initial, received: 501) == 501)
            for tick in 1...15 {
                let t = 501 + Double(tick) / 5
                let receipt = t + (tick.isMultiple(of: 2) ? -jitter : jitter)
                #expect(clock.time(sensor: t + 30, received: receipt) == nil)
                #expect(!clock.didRealign && clock.offset == 501 - initial)
                if clock.needsRestart { break }
            }
            #expect(clock.needsRestart)
        }
    }

    @Test func aValidMappedReportClearsPriorFutureRejections() {
        var clock = SensorClock()
        for start in [501.0, 503, 505] {
            #expect(clock.time(sensor: start - 500, received: start) == start)
            for tick in 1..<10 {
                let t = start + Double(tick) / 5
                #expect(clock.time(sensor: t + 1, received: t) == nil)
                #expect(!clock.needsRestart && !clock.didRealign)
            }
        }
    }

    @Test func aSettlingLeadNearTheLimitDoesNotConsumeTheAutomaticRestart() {
        var clock = SensorClock()
        #expect(clock.time(sensor: 500, received: 500) == 500)
        for tick in 0...54 {
            let t = 501 + Double(tick) / 60
            let lead = 0.210 - 0.061 * Double(tick) / 54
            let value = clock.time(sensor: t + lead, received: t)
            #expect(value == (tick == 54 ? t + lead : nil))
            #expect(!clock.needsRestart && !clock.didRealign)
        }
    }

    @Test func shortFutureSpikesCannotInterruptAnActiveRecording() throws {
        var clock = SensorClock()
        var live = LiveTracking(parameters: .defaults)
        live.arm(at: 100)
        for start in [100.0, 100.5, 101] {
            let accepted = clock.time(sensor: start, received: start)
            let time = try #require(accepted)
            live.consume(.update(observation(time)), receivedAt: start)
            for i in 1..<30 {
                let receipt = start + Double(i) / 60
                #expect(clock.time(sensor: receipt + 0.5, received: receipt) == nil)
                #expect(!clock.needsRestart)
            }
        }
        #expect(live.recordingActive && live.notice == nil)
        live.stopRecording(at: 101.5)
        #expect(live.recording?.frames.map(\.timeUs) == [0, 500_000, 1_000_000, 1_500_000])
    }

    @Test(arguments: [0.151, 0.175, 0.190])
    func borderlineFutureReportsAtFiveHertzNeedSustainedRejection(lead: Double) {
        var clock = SensorClock()
        #expect(clock.time(sensor: 100, received: 100) == 100)
        for start in [101.0, 102, 103] {
            for tick in 0..<4 {
                let t = start + Double(tick) / 5
                #expect(clock.time(sensor: t + 0.159, received: t) == nil)
                #expect(!clock.needsRestart)
            }
            let fresh = start + 0.8
            #expect(clock.time(sensor: fresh + 0.149, received: fresh) == fresh + 0.149)
        }
        for tick in 0...10 {
            let t = 104 + Double(tick) / 5
            #expect(clock.time(sensor: t + lead, received: t) == nil)
            #expect(clock.needsRestart == (tick == 10))
        }
    }

    @Test(arguments: [0.5, 0.8, 1.0])
    func aLateFirstPoseWaitsForTrackingWithinTheOriginalDeadline(lag: Double) {
        var live = LiveTracking(parameters: .defaults)
        live.arm(at: 100)
        live.consume(.update(observation(100)), receivedAt: 100 + lag)
        #expect(live.armed && live.recorder == nil)
        var expired = live
        expired.endIfNeeded(at: 102)
        #expect(!expired.recordingActive && expired.recording == nil)
        #expect(expired.notice?.contains("too late") == true)
        live.consume(.update(observation(101.1)), receivedAt: 101.12)
        #expect(live.recorder?.start == 101.12 && live.notice == nil)
    }

    @Test func delayedReportsWarnOnceAndStayInTheRecording() throws {
        var live = LiveTracking(parameters: .defaults)
        live.arm(at: 100)
        live.consume(.update(observation(100)), receivedAt: 100)
        for i in 1...10 {
            let stamp = 100 + Double(i) / 10
            live.consume(.update(observation(stamp)), receivedAt: stamp + 0.8)
            #expect(live.recordingActive)
            if i == 7 {
                #expect(live.notice != nil)
                live.dismissNotice()
            }
            if i < 5 || i > 7 { #expect(live.notice == nil) }
        }
        live.consume(.update(observation(101.9)), receivedAt: 101.92)
        #expect(live.notice == nil && live.recordingActive)
        live.stopRecording(at: 102)
        let take = try #require(live.recording)
        #expect(take.frames.count == 13 && take.timing == .provider)
        #expect(take.frames[1...10].allSatisfy { $0.deliveryOffsetUs == 800_000 })
        let replay = PreparedReplay(take)
        #expect(replay.sample(at: 1.8).state.trackingState == .lost)
        #expect(replay.sample(at: 1.92).state.trackingState == .tracked)
    }

    @Test func explicitLossAndFreshDeliveryClearOnlyTheDelayWarning() {
        var live = LiveTracking(parameters: .defaults)
        for start in [100.0, 102] {
            for i in 0...6 {
                let t = start + Double(i) / 10
                live.consume(.update(observation(t)), receivedAt: t + 0.8)
            }
            #expect(live.notice != nil)
            live.consume(.update(observation(start + 1.5, detected: start == 102)), receivedAt: start + 1.5)
            #expect(live.notice == nil)
        }
        live.stopRecording(at: 104, reason: "Previous take available")
        live.consume(.removed(boxID, 104.1), receivedAt: 104.1)
        #expect(live.notice == "Previous take available")
    }

    @Test func slowDeliveryAndUnavailableReportsDoNotTriggerDelayWarnings() {
        var live = LiveTracking(parameters: .defaults)
        live.arm(at: 100)
        for tick in 0..<10 {
            let t = 100 + Double(tick) / 5
            live.consume(.update(observation(t)), receivedAt: t + 0.07)
            #expect(live.recorder != nil && live.notice == nil)
        }
        for tick in 0..<10 {
            let t = 102 + Double(tick) / 5
            live.consume(.update(observation(t, detected: false)), receivedAt: t + 0.8)
            #expect(live.recorder != nil && live.notice == nil)
        }
    }

    @Test(arguments: [5, 30, 60, 90, 120])
    func clockThatStoppedDuringPauseRequestsANewStreamWithoutRetiming(hz: Int) {
        for initial in [0.0, 100.01, 109.0] {
            var clock = SensorClock()
            #expect(clock.time(sensor: 100, received: 100) == 100)
            _ = clock.pause()
            clock.resume(at: 140)
            // A rejected future report cannot establish that the clock resumed.
            #expect(clock.time(sensor: 140.5, received: 140) == nil)
            for tick in 0..<8 {
                let dt = Double(tick) / Double(hz)
                for copy in 0..<3 {
                    let delivery = 140 + dt + Double(copy) * 0.00001
                    #expect(clock.time(sensor: initial + dt, received: delivery) == nil)
                    #expect(clock.needsRestart == (tick >= 2 && dt >= 0.020))
                    #expect(clock.offset == 0 && !clock.didRealign)
                }
            }
            // Even apparently healthy packets cannot enter a retired stream.
            #expect(clock.time(sensor: 142, received: 142) == nil)
        }
    }

    @Test(arguments: [0.0, 0.00001], [false, true])
    func onlyIndependentDeliveriesCanConfirmAPostPauseConflict(spacing: Double, freshFirst: Bool) {
        for interval in [0.025, 0.044, 0.050] {
            let compressed = interval < 0.050
            var clock = SensorClock()
            #expect(clock.time(sensor: 100, received: 100) == 100)
            _ = clock.pause()
            clock.resume(at: 140)
            if freshFirst {
                #expect(clock.time(sensor: 140, received: 140) == 140)
            }
            // Three 60 Hz ticks per batch with three anchors per tick.
            // The 25 ms queue drain can look plausible across two bursts,
            // although source time advances twice as fast as delivery.
            // At 44 ms, two intervals drift 12 ms from the source clock.
            for batch in 0..<4 {
                let arrival = 140 + Double(batch) * interval
                for copy in 0..<9 {
                    let start = compressed ? 99.8 : 100.01
                    let stamp = start + Double(3 * batch + copy / 3) / 60
                    #expect(clock.time(sensor: stamp, received: arrival + Double(copy) * spacing) == nil)
                    #expect(clock.needsRestart == (!compressed && batch >= 2))
                }
            }
            if compressed {
                #expect(clock.time(sensor: 140.2, received: 140.2) == 140.2)
            }
        }
    }

    @Test func longBackgroundBacklogDoesNotRestartOrMoveTheResumeBoundary() {
        var clock = SensorClock()
        #expect(clock.time(sensor: 100, received: 100) == 100)
        for resume in [160.0, 280.0] {
            _ = clock.pause()
            clock.resume(at: resume)
            // Many anchors in one tick, then a compressed queue of distinct ticks.
            for i in 0..<60 {
                let arrival = resume + Double(i) * 0.001
                #expect(clock.time(sensor: resume - 60, received: arrival) == nil)
            }
            for i in 0..<60 {
                let stamp = resume - 59 + Double(i) / 90
                for copy in 0..<3 {
                    let arrival = resume + 0.06 + Double(3 * i + copy) * 0.00001
                    #expect(clock.time(sensor: stamp, received: arrival) == nil)
                }
            }
            #expect(!clock.needsRestart && !clock.didRealign && clock.offset == 0)
            #expect(clock.time(sensor: resume, received: resume + 0.1) == resume)
            clock.resume(at: resume + 0.2) // duplicate running notification
            for i in 0..<4 {
                let dt = Double(i) / 60
                #expect(clock.time(sensor: resume - 0.1 + dt, received: resume + 31 + dt) == nil)
            }
            // The boundary still rejects old reports. Late post-resume ticks
            // keep their source time for the normal staleness checks.
            for i in 0..<4 {
                let t = resume + 0.01 + Double(i) / 60
                #expect(clock.time(sensor: t, received: t + 32) == t)
            }
            #expect(!clock.needsRestart && !clock.didRealign && clock.offset == 0)
        }
    }

    @Test(arguments: [0.151, 0.25, 1, 3, 20, 29, 30])
    func aRejectedFirstTimestampCannotPoisonTheNextEpoch(future: Double) throws {
        for epoch in [1.0, 501, 1_001] {
            var clock = SensorClock()
            #expect(clock.time(sensor: 501 + future, received: 501) == nil)
            #expect(clock.offset == nil && !clock.needsRestart && !clock.didRealign)
            for i in 1...90 {
                let dt = Double(i) / 90
                let accepted = clock.time(sensor: epoch + dt, received: 501 + dt)
                let t = try #require(accepted)
                #expect(abs(t - (501 + dt)) < 1e-9)
                #expect(clock.mappedEpoch == (epoch != 501))
                #expect(!clock.didRealign && !clock.needsRestart)
            }
        }
    }

    @Test func aRollbackRequiresAFreshStreamAndNeverRestampsTheConflictingPoses() throws {
        var clock = SensorClock()
        var live = LiveTracking(parameters: .defaults)
        live.arm(at: 500)
        let initialTime = clock.time(sensor: 500, received: 500)
        let first = try #require(initialTime)
        live.consume(.update(observation(first)), receivedAt: 500)
        for i in 1...3 {
            let t = Double(i) / 100
            #expect(clock.time(sensor: t, received: 500 + t) == nil)
            #expect(clock.needsRestart == (i == 3))
            #expect(!clock.didRealign && !clock.mappedEpoch)
        }
        // Simulate the provider replacement. A queued fourth report cannot
        // enter either take. Only a new subscription can establish an epoch.
        #expect(clock.time(sensor: 500.04, received: 500.04) == nil)
        live.clearSource(at: 500.03, parameters: .defaults)
        let recorded = try #require(live.recording)
        #expect(recorded.timing == .provider)
        #expect(recorded.frames.map(\.event) == [.pose, .end])
        #expect(recorded.frames.map(\.timeUs) == [0, 30_000])
        clock = SensorClock()
        let nextTime = clock.time(sensor: 0.05, received: 500.05)
        let mapped = try #require(nextTime)
        live.consume(.update(observation(mapped)), receivedAt: 500.05, mappedClock: clock.mappedEpoch)
        #expect(clock.mappedEpoch && !clock.needsRestart)
        #expect(live.decision == .acquired)
        #expect(!live.recordingActive && live.recording == recorded)
    }

    @Test func duplicatesBurstsAndTwoOldPacketsDoNotStopTheCurrentStream() {
        var clock = SensorClock()
        #expect(clock.time(sensor: 500, received: 500) == 500)
        for i in 1...60 {
            #expect(clock.time(sensor: 10, received: 500 + Double(i) / 100) == nil)
        }
        for i in 1...60 {
            #expect(clock.time(sensor: 10 + Double(i) / 90, received: 501 + Double(i) / 100_000) == nil)
        }
        #expect(!clock.needsRestart)
        #expect(clock.time(sensor: 11, received: 501.1) == nil)
        #expect(clock.time(sensor: 11.05, received: 501.15) == nil)
        #expect(clock.time(sensor: 501.2, received: 501.21) == 501.2)
        #expect(clock.time(sensor: 11.15, received: 501.25) == nil)
        #expect(!clock.needsRestart && !clock.didRealign)
    }

    @Test(arguments: [30, 90, 120])
    func multipleAnchorsInOneTickNeitherBlockNorAccelerateRecovery(hz: Int) {
        for target in [0.0, 1_000] {
            var clock = SensorClock()
            #expect(clock.time(sensor: 500, received: 500) == 500)
            let required = hz == 120 ? 4 : 3
            for i in 1...required {
                let t = Double(i) / Double(hz)
                for copy in 0..<3 {
                    #expect(clock.time(sensor: target + t, received: 500 + t + Double(copy) * 0.00001) == nil)
                    #expect(clock.needsRestart == (i == required))
                }
            }
        }
    }

    @Test func burstFromAnotherInferredEpochCannotAdoptItsOwnArrivalTime() {
        var clock = SensorClock()
        #expect(clock.time(sensor: 1, received: 501) == 501)
        for i in 0..<12 {
            #expect(clock.time(sensor: 300 + Double(i) * 0.01, received: 501.1 + Double(i) * 0.0001) == nil)
        }
        #expect(!clock.needsRestart && !clock.didRealign && clock.offset == 500)
        #expect(clock.time(sensor: 1.2, received: 501.2) == 501.2)
        for i in 1...3 {
            let t = Double(i) / 30
            #expect(clock.time(sensor: 301 + t, received: 501.2 + t) == nil)
            #expect(clock.needsRestart == (i == 3))
        }
    }

    @Test(arguments: [24.0, 30, 60, 90, 120])
    func compressedDeliveriesCannotRebaseAnInferredClock(hz: Double) throws {
        // 350 traces with positive or negative inferred offsets, on both
        // sides of the 30 second threshold for restarting the provider.
        for initial in [1.0, 1_001.0] {
            for jump in [0.25, 1, 10, 20, 29, 31, 100] {
                for spacing in [0.0, 0.00001, 0.0001, 0.0005, 0.001] {
                    var clock = SensorClock()
                    #expect(clock.time(sensor: initial, received: 501) == 501)
                    for i in 0..<12 {
                        let source = initial + jump + Double(i) / hz
                        let delivery = 501.01 + Double(i) * spacing
                        #expect(clock.time(sensor: source, received: delivery) == nil)
                        #expect(!clock.needsRestart && !clock.didRealign)
                    }
                    #expect(clock.offset == 501 - initial)
                    let next = clock.time(sensor: initial + 0.2, received: 501.2)
                    let recovered = try #require(next)
                    #expect(abs(recovered - 501.2) < 1e-9)
                }
            }
        }
    }

    @Test func jitteredClockChangesRecoverWithinFiveReports() throws {
        // 1,500 valid traces. Realignment must happen exactly once even
        // when arrival jitter changes sign near the confirmation threshold.
        var seed: UInt64 = 201
        for hz in [24.0, 30, 60, 90, 120] {
            for start in [1.0, 1_001, 0] {
                let shared = start == 0
                for _ in 0..<100 {
                    var clock = SensorClock()
                    _ = clock.time(sensor: shared ? 1 : start, received: 501.24)
                    var corrected = false
                    for i in 0..<12 {
                        seed = seed &* 6_364_136_223_846_793_005 &+ 1
                        let jitter = Double(seed >> 32) / Double(UInt32.max) * 0.008 - 0.004
                        let t = 0.25 + Double(i) / hz
                        let source = (shared ? 501 : start) + t
                        let receipt = 501 + t + 0.020 + jitter
                        let result = clock.time(sensor: source, received: receipt)
                        #expect(!clock.needsRestart)
                        if clock.didRealign {
                            #expect(!corrected && i < 5)
                            let recovered = try #require(result)
                            #expect(abs(recovered - (shared ? source : receipt)) < 1e-9)
                            corrected = true
                        }
                    }
                    #expect(corrected)
                }
            }
        }
    }

    @Test func compressedSharedClockReadingsCannotInterruptAnInferredClock() {
        var clock = SensorClock()
        #expect(clock.time(sensor: 1, received: 501) == 501)
        for i in 0..<3 {
            let source = 501.01 + Double(i) / 30
            let delivery = 501.01 + Double(i) / 10_000
            #expect(clock.time(sensor: source, received: delivery) == nil)
        }
        #expect(clock.mappedEpoch && !clock.needsRestart && !clock.didRealign)
        #expect(clock.time(sensor: 1.2, received: 501.2) == 501.2)
    }

    @Test(arguments: [30, 60, 90, 120])
    func advancingClocksRecoverOnceDespiteDuplicateAnchors(hz: Int) throws {
        for shared in [false, true] {
            var clock = SensorClock()
            #expect(clock.time(sensor: 1, received: 501) == 501)
            let required = hz == 120 ? 4 : 3
            for i in 1...required {
                let t = Double(i) / Double(hz)
                let source = shared ? 501 + t : 1.22 + t
                let result = clock.time(sensor: source, received: 501 + t)
                if i == required {
                    let recovered = try #require(result)
                    #expect(abs(recovered - (501 + t)) < 1e-9)
                    #expect(clock.didRealign)
                    #expect(clock.mappedEpoch == !shared)
                } else {
                    #expect(result == nil && !clock.didRealign)
                }
                let duplicate = clock.time(sensor: source, received: 501 + t + 0.00001)
                #expect(duplicate == result)
                #expect(!clock.didRealign && !clock.needsRestart)
            }
        }
    }

    @Test func sharedClockCanAlsoJumpForwardWithoutRetimingPackets() {
        var clock = SensorClock()
        #expect(clock.time(sensor: 15, received: 15) == 15)
        for i in 1...4 {
            let dt = Double(i) / 120
            #expect(clock.time(sensor: 1_000 + dt, received: 15 + dt) == nil)
            #expect(clock.needsRestart == (i == 4))
        }
    }

    @Test func monotonicQueueAndOrdinaryJitterStayOnTheirOriginalClock() {
        var clock = SensorClock()
        #expect(clock.time(sensor: 1, received: 1.1) == 1)
        for i in 1...10 {
            let t = Double(i) / 30
            #expect(clock.time(sensor: 1 + t, received: 61 + t) == 1 + t)
        }
        #expect(!clock.needsRestart && !clock.mappedEpoch)
        #expect(clock.time(sensor: 62.01, received: 62) == 62.01)
    }
}
