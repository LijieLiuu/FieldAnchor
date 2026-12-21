import Foundation
import QuartzCore
import Testing
@testable import FieldAnchor

@Suite("Probe edits across sensor and display ticks")
@MainActor struct LiveProbeOwnershipTests {
    private let a = FieldProbe([0.8, 0, 0])!
    private let b = FieldProbe([0, 1.2, 0])!

    // Advance the simulated sensor and display together, independently of test runner load.
    private func tracked(age: Double = -1) -> (AppModel, Double) {
        let studio = AppModel()
        studio.select(.objectTracking)
        let t = CACurrentMediaTime() - age
        studio.receive(.update(observation(t)), receivedAt: t)
        studio.tick(at: t, force: true)
        studio.toggleSection()
        return (studio, t)
    }

    @Test(arguments: [false, true])
    func removalAndReplacementBetweenTicksInvalidateQueuedEdits(reuseID: Bool) {
        let (studio, t) = tracked()
        let old = studio.probeOwner
        studio.pin(a, owner: old)
        #expect(studio.options.probes == [a])
        studio.receive(.removed(boxID, t + 0.010), receivedAt: t + 0.010)
        let id = reuseID ? boxID : UUID()
        studio.receive(.update(observation(t + 0.011, x: 0.1, id: id)), receivedAt: t + 0.011)
        #expect(studio.frame.state.trackingState == .tracked && studio.live.filter.activeID == id)
        studio.pin(b)
        #expect(!studio.setProbe(a, at: 0))
        studio.placeExampleProbes()
        #expect(studio.options.probes.isEmpty)

        // A tap or keyboard callback captured on A can arrive after B is displayed.
        studio.tick(at: t + 0.011, force: true)
        let current = studio.probeOwner
        #expect(current != old)
        studio.pin(a, owner: old)
        #expect(!studio.setProbe(a, at: 0, owner: old))
        studio.placeExampleProbes(owner: old)
        #expect(studio.options.probes.isEmpty)
        studio.pin(b, owner: current)
        studio.clearProbes(owner: old)
        #expect(studio.options.probes == [b])
    }

    @Test func changedReferenceCanAcquireWithoutAnExplicitRemoval() {
        let (studio, t) = tracked()
        let owner = studio.probeOwner
        studio.pin(a)
        // The prior box expired between display ticks. Even a reused UUID
        // must not transfer its pins to a newly acquired phone.
        studio.receive(.update(observation(t + 1, kind: .phone)), receivedAt: t + 1)
        #expect(studio.live.decision == .acquired)
        studio.pin(a)
        #expect(studio.options.probes.isEmpty)
        studio.tick(at: t + 1, force: true)
        #expect(studio.probeOwner != owner)
        studio.pin(b, owner: studio.probeOwner)
        #expect(studio.options.probes == [b])
    }

    @Test func bothLatestAndDisplayedPoseMustBeTracked() {
        let (studio, t) = tracked()
        let owner = studio.probeOwner
        studio.pin(a)
        studio.receive(.update(observation(t + 0.01, detected: false)), receivedAt: t + 0.01)
        #expect(studio.frame.state.trackingState == .tracked)
        studio.pin(b, owner: owner)
        #expect(!studio.setProbe(b, at: 0))
        #expect(studio.options.probes == [a])

        studio.tick(at: t + 0.01, force: true)
        studio.receive(.update(observation(t + 0.02)), receivedAt: t + 0.02)
        #expect(studio.frame.state.trackingState == .temporarilyLost)
        #expect(!studio.setProbe(b, at: 0, owner: owner))
        studio.tick(at: t + 0.02, force: true)
        #expect(studio.setProbe(b, at: 0, owner: owner))
        #expect(studio.options.probes == [b])
    }

    @Test func laterSamplesOnTheSameAnchorDoNotStarveEdits() {
        let (studio, t) = tracked()
        let owner = studio.probeOwner
        for i in 1...12 {
            let time = t + Double(i) / 120
            studio.receive(.update(observation(time)), receivedAt: time)
        }
        #expect(studio.live.count == studio.frame.index + 12)
        studio.placeExampleProbes(owner: owner)
        #expect(studio.options.probes.count == 2)
        studio.tick(at: t + 0.1, force: true)
        #expect(studio.probeOwner == owner)
        #expect(studio.setProbe(b, at: 1, owner: owner))
        #expect(studio.options.probes == [a, b])
    }

    @Test func silentStreamCannotStayEditableOnAnOldDisplayFrame() {
        let (studio, _) = tracked(age: 1)
        #expect(studio.frame.state.trackingState == .tracked)
        studio.pin(a)
        #expect(!studio.setProbe(b, at: 0))
        #expect(studio.options.probes.isEmpty)
    }

    @Test func queuedTapCannotReopenAHiddenSectionOrEditAnotherReplay() {
        let studio = AppModel()
        studio.select(.steadyOrbit, autoplay: false)
        studio.toggleSection()
        let owner = studio.probeOwner
        studio.toggleSection()
        studio.pin(a, owner: owner)
        #expect(studio.options.probes.isEmpty)
        studio.startDemo(.probes)
        let pair = studio.options.probes
        studio.pin(b, owner: owner)
        studio.clearProbes(owner: owner)
        #expect(pair.count == 2 && studio.options.probes == pair)
    }
}
