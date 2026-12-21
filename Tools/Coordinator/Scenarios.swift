import Foundation

@MainActor private func until(_ test: () -> Bool, line: Int = #line) async {
    let deadline = ContinuousClock.now + .seconds(5)
    while ContinuousClock.now < deadline {
        if test() { return }
        await Task.yield()
    }
    fatalError("No rendezvous for line \(line)")
}

@MainActor private func join(_ handles: [Task<Void, Never>]) async {
    for task in handles { await task.value }
}

@MainActor final class Owner {
    var live = LiveTracking(parameters: .defaults)
    var interruptions = 0
    var routes = 0

    func receive(_ event: SensorEvent, _ delivery: Double, mappedClock: Bool) {
        routes += 1
        live.consume(event, receivedAt: delivery, mappedClock: mappedClock)
    }
    func interrupt() {
        interruptions += 1
        live.clearSource(at: Host.now, parameters: .defaults)
    }
}

@MainActor extension ARKitSession {
    var anchors: Feed<Change>.Channel { provider!.anchorUpdates.channel }
    var states: Feed<Event>.Channel { events.channel }
    func ready() async {
        await until { self.provider?.state == .running && self.anchors.ready && self.states.ready }
    }
    func deliver(_ change: Change, at now: Double) async {
        Host.now = now
        anchors.send(change)
        await until { self.anchors.ready }
    }
    func state(_ state: State, _ now: Double, terminal: Bool = false) async {
        Host.now = now
        provider!.state = state
        states.send(.dataProviderStateChanged([], state, nil))
        if !terminal { await until { self.states.ready } }
    }
}

@MainActor final class Case {
    let coordinator = TrackingCoordinator()
    let owner = Owner()
    let old = UUID(uuidString: "11111111-2222-4333-8444-000000000001")!
    let fresh = UUID(uuidString: "11111111-2222-4333-8444-000000000002")!
    init() {
        precondition(Host.sessions.allSatisfy { $0.stopped })
        Host.sessions.removeAll()
        Host.now = 100
    }
    func start(_ replacement: Owner? = nil, plan: Host.Plan = .init(),
               afterInterrupt: (() -> Void)? = nil) -> ARKitSession {
        let target = replacement ?? owner
        Host.next = plan
        coordinator.start(kind: .box, highRate: false, receive: { [weak coordinator] event, delivery, _ in
            target.receive(event, delivery, mappedClock: coordinator?.mappedClock ?? false)
        }, onInterrupt: {
            target.interrupt()
            afterInterrupt?()
        })
        return Host.sessions.last!
    }
    func running() async -> ARKitSession {
        let session = start()
        await session.ready()
        precondition(coordinator.phase == "Running")
        return session
    }
    func stop() async {
        let jobs = coordinator.joins
        coordinator.stop()
        await join(jobs)
        precondition(Host.sessions.allSatisfy { $0.stopped })
        precondition(coordinator.phase == "Idle" && coordinator.joins.isEmpty)
    }
}

@main @MainActor struct Scenarios {
    static let revision = CommandLine.arguments[1]
    static let baseline = revision == "baseline"

    static func shortPause() async {
        let c = Case(), stamp = 100.090
        let s = await c.running()
        await s.deliver(Change(c.old, stamp), at: 100)
        precondition(c.owner.live.filter.activeID == c.old)
        // The provider reports "paused" ahead of its independent state event.
        s.provider!.state = .paused
        await s.deliver(Change(c.old, stamp), at: 100.010)
        await s.state(.paused, 100.011)
        precondition(c.owner.interruptions == 1 && c.owner.live.filter.activeID == nil)
        s.provider!.state = .running
        await s.deliver(Change(c.old, stamp), at: 100.030)
        precondition(c.owner.routes == 1)
        await s.state(.running, 100.040)
        await s.deliver(Change(c.old, stamp), at: 100.041)
        let duplicate = c.owner.routes - 1
        await s.deliver(Change(c.fresh, 100.042), at: 100.043)
        let stale = c.owner.live.filter.activeID == c.old
        precondition(duplicate == (baseline ? 1 : 0) && stale == baseline)
        if !baseline { precondition(c.owner.routes == 1 && c.owner.live.count == 0) }
        await s.deliver(Change(c.fresh, 100.100), at: 100.101)
        let acquired = c.owner.live.filter.activeID == c.fresh
        precondition(acquired != baseline)
        if !baseline {
            precondition(c.owner.live.count == 1)
            await s.deliver(Change(c.fresh, 100.100, .removed), at: 100.102)
            precondition(c.owner.live.decision == .removed)
            let third = UUID(uuidString: "11111111-2222-4333-8444-000000000003")!
            await s.deliver(Change(third, 100.100), at: 100.103)
            precondition(c.owner.live.filter.activeID == third && c.owner.live.count == 3)
        }
        print("shortPause duplicateRoutes=\(duplicate) staleOwner=\(stale) replacement=\(acquired)")
        await c.stop()
    }

    static func emptyPause() async {
        let c = Case(), s = await c.running()
        await s.state(.paused, 100.001)
        await s.state(.running, 100.020)
        await s.state(.running, 100.021)
        await s.deliver(Change(c.old, 100.020.nextDown), at: 100.022)
        await s.deliver(Change(c.fresh, 100.020), at: 100.023)
        precondition(c.owner.routes == 1 && c.owner.interruptions == 1)
        precondition(c.owner.live.filter.activeID == c.fresh)
        await c.stop()
    }

    static func streamEnd(_ which: String) async {
        let c = Case(), s = await c.running()
        await s.deliver(Change(c.old, 100), at: 100.001)
        c.owner.live.arm(at: 100.002)
        await s.deliver(Change(c.old, 100.010), at: 100.011)
        precondition(c.owner.live.recorder != nil)
        let jobs = c.coordinator.joins
        precondition(jobs.count == 3)
        Host.now = 100.020
        if which != "anchors" { s.states.finish() }
        if which != "events" { s.anchors.finish() }
        if which == "events" && baseline {
            await jobs[1].value // event task exited, provider updates still pending
            await s.deliver(Change(c.old, 100.030), at: 100.031)
            precondition(!s.stopped && c.owner.routes == 3 && c.owner.live.recorder != nil)
            precondition(c.coordinator.error == nil && c.owner.interruptions == 0)
        } else {
            await join(jobs)
            precondition(s.stopped && c.owner.interruptions == 1 && c.owner.routes == 2)
            precondition(c.owner.live.recording != nil && !c.owner.live.recordingActive)
            precondition(c.owner.live.filter.activeID == nil && c.coordinator.phase == "Stopped")
            precondition(c.coordinator.error?.contains("stream ended") == true)
        }
        print("end=\(which) stopped=\(s.stopped) interrupts=\(c.owner.interruptions) recording=\(c.owner.live.recordingActive) routes=\(c.owner.routes)")
        await c.stop()
    }

    static func replace(_ when: String) async {
        let c = Case(), next = Owner()
        let s = c.start(plan: .init(denied: when == "authorization",
                                  holdAuthorization: when == "authorization", holdRun: when == "run"))
        switch when {
        case "authorization": await until { s.authorizationGate != nil }
        case "run": await until { s.runGate != nil && s.states.ready && s.anchors.ready }
        default:
            await s.ready()
            // Resume both waiters but replace the owner before yielding the actor.
            s.states.send(.authorizationChanged(.sensing, .denied))
            s.anchors.send(Change(c.old, 100))
        }
        let oldJobs = c.coordinator.joins
        let active = c.start(next)
        await active.ready()
        s.authorizationGate?.resume()
        s.runGate?.resume()
        await join(oldJobs)
        precondition(s.stopped && !active.stopped && c.coordinator.error == nil)
        precondition(c.coordinator.phase == "Running" && c.coordinator.authorization == "Allowed")
        if when == "authorization" { precondition(s.provider == nil) }
        await active.deliver(Change(c.fresh, 100.1), at: 100.11)
        precondition(c.owner.interruptions == 0 && c.owner.routes == 0)
        precondition(next.interruptions == 0 && next.routes == 1 && next.live.filter.activeID == c.fresh)
        precondition(Host.sessions.count == 2)
        await c.stop()
        precondition(next.interruptions == 0)
    }

    static func failures(_ when: String) async {
        let c = Case(), s = c.start(plan: .init(denied: when == "denied"))
        var jobs = c.coordinator.joins
        if when != "denied" {
            await s.ready()
            jobs = c.coordinator.joins
            await s.deliver(Change(c.old, 100), at: 100.001)
            if when == "revoked" { s.states.send(.authorizationChanged(.sensing, .denied)) }
            else { await s.state(.stopped, 100.010, terminal: true) }
        }
        await join(jobs)
        precondition(s.stopped && c.coordinator.phase == "Stopped" && c.coordinator.error != nil)
        precondition(c.owner.interruptions == 1 && c.owner.live.filter.activeID == nil)
        if when == "denied" { precondition(s.provider == nil && c.owner.routes == 0) }
        if when != "stopped" { precondition(c.coordinator.authorization == "Denied") }
        await c.stop()
    }

    static func mappedRestart() async {
        let c = Case()
        var s = await c.running()
        for round in 0...1 {
            let host = 100 + Double(round)
            await s.deliver(Change(round == 0 ? c.old : c.fresh, 1), at: host)
            precondition(c.coordinator.mappedClock && c.owner.live.filter.activeID != nil)
            let jobs = c.coordinator.joins
            await s.state(.paused, host + 0.001)
            await s.state(.running, host + 0.010, terminal: true)
            await join(jobs)
            precondition(s.stopped && c.owner.live.filter.activeID == nil)
            if round == 0 {
                precondition(Host.sessions.count == 2 && c.coordinator.error == nil)
                s = Host.sessions.last!
                await s.ready()
            }
        }
        precondition(Host.sessions.count == 2 && c.owner.routes == 2)
        precondition(c.coordinator.error?.contains("clock changed again") == true)
        precondition(c.coordinator.phase == "Stopped")
        print("mappedPause sessions=\(Host.sessions.count) routes=\(c.owner.routes) repeatedConflictStopped=true")
        await c.stop()
    }

    static func realign(_ s: ARKitSession, _ id: UUID) async {
        await s.deliver(Change(id, 1.260), at: 100.010)
        await s.deliver(Change(id, 1.275), at: 100.025)
        Host.now = 100.040
        s.anchors.send(Change(id, 1.290))
    }

    static func uninterruptedOwner() async {
        let c = Case(), s = await c.running()
        await s.deliver(Change(c.old, 1), at: 100)
        await realign(s, c.fresh)
        await until { s.anchors.ready }
        precondition(c.owner.routes == 2 && c.owner.interruptions == 1)
        precondition(!s.stopped && Host.sessions.count == 1 && c.coordinator.mappedClock)
        precondition(c.owner.live.filter.activeID == c.fresh && c.owner.live.count == 1)
        await c.stop()
    }

    // Test a client that replaces its provider synchronously when interrupted.
    // AppModel itself clears the filter and render state without replacing it.
    static func reentrant(_ trigger: String) async {
        let c = Case(), next = Owner()
        let s = c.start {
            if c.owner.interruptions == (trigger == "realign" ? 1 : 2) {
                _ = c.start(next)
            }
        }
        await s.ready()
        let oldJobs = c.coordinator.joins
        await s.deliver(Change(c.old, 1), at: 100)
        if trigger == "realign" {
            await realign(s, c.old)
        } else {
            await s.state(.paused, 100.010)
            await s.state(.running, 100.040, terminal: true)
        }
        await until { Host.sessions.count >= 2 }
        await join(oldJobs)
        let active = Host.sessions.last!
        await active.ready()
        precondition(Host.sessions.count == 2 && s.stopped && !active.stopped)
        precondition(c.owner.routes == 1 && next.interruptions == 0)
        let stale = next.routes
        await active.deliver(Change(c.fresh, 100.050), at: 100.051)
        let genuine = next.live.filter.activeID == c.fresh
        print("callbackRestart=\(trigger) staleRoutes=\(stale) acquiredFresh=\(genuine)")
        let expectStale = trigger == "realign" && revision != "candidate"
        precondition(stale == (expectStale ? 1 : 0) && genuine != expectStale)
        precondition(next.routes == stale + 1 && !c.coordinator.mappedClock)
        await c.stop()
    }

    static func main() async {
        await shortPause()
        await emptyPause()
        for which in ["events","anchors","both"] { await streamEnd(which) }
        for when in ["authorization","run","bothUpdatesQueued"] { await replace(when) }
        for when in ["denied","revoked","stopped"] { await failures(when) }
        await mappedRestart()
        await uninterruptedOwner()
        for trigger in ["recover", "realign"] { await reentrant(trigger) }
        print("PASS emptyPause replacement[authorization,run,queued] denial revocation providerStop sameOwnerRealign")
    }
}
