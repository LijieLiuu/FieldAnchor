import AVFoundation
import Foundation
import Testing
import VideoToolbox
@testable import FieldAnchor

@Suite("Native sample browser and import arbitration", .serialized)
@MainActor
struct StereoNativeTransportTests {
    @Test func nativeIntervalsIncludeEveryStartAndATinyLastCell() {
        let stamps = [0, 1_001, 2_500, 3_700, 5_300].map { CMTime(value: Int64($0), timescale: 30_000) }
        let end = CMTime(value: 5_301, timescale: 30_000)
        func sample(_ x: Double) -> Int { StereoNativeTransport.sample(at: x, times: stamps, duration: end) }
        for i in stamps.indices {
            let x = stamps[i].seconds / end.seconds
            #expect(sample(x) == i)
            #expect(sample(x.nextDown) == max(0, i - 1))
        }
        #expect(sample(-1) == 0 && sample(.nan) == 0 && sample(1) == 4 && sample(1.1) == 4)
        #expect(StereoNativeTransport.sample(at: 1, times: [.zero], duration: end) == 0)
    }

    @Test func laterUnclassifiedMoviesHoldEarlierPublicationUntilTheyResolve() {
        let pending = TakeOpenings()
        let a = StudioFiles(), b = StudioFiles(), c = StudioFiles()
        var shown = [String]()
        pending.begin(in: a, identifyingMovie: false)
        pending.begin(in: b, identifyingMovie: true)
        pending.begin(in: c, identifyingMovie: true)
        pending.publish(in: a) { pending.finish(in: a); shown.append("a") }
        #expect(shown.isEmpty)
        pending.finish(in: b)
        #expect(shown.isEmpty)
        pending.finish(in: c)
        pending.finish(in: c)
        #expect(shown == ["a"])

        // C is read-only. B is a newer take. A cannot win even if it has
        // already finished parsing and B finishes its preflight after C.
        pending.begin(in: a, identifyingMovie: false)
        pending.begin(in: b, identifyingMovie: true)
        pending.begin(in: c, identifyingMovie: true)
        pending.publish(in: a) { shown.append("revived") }
        pending.finish(in: c)
        pending.confirmTake(in: b)
        pending.publish(in: b) { pending.finish(in: b); shown.append("b") }
        pending.publish(in: a) { shown.append("stale") }
        #expect(shown == ["a", "b"])

        pending.begin(in: a, identifyingMovie: false)
        pending.begin(in: b, identifyingMovie: true)
        pending.publish(in: a) { shown.append("late") }
        pending.cancelAll()
        pending.finish(in: b)
        #expect(shown == ["a", "b"])
    }

    @Test func sameWindowReplacementCannotPublishAnOlderWaitingTake() {
        for suffix in ["mov", "json", "heic"] {
            let model = AppModel()
            let older = StudioFiles(), changing = StudioFiles()
            let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            var count = 0
            model.openings.begin(in: older, identifyingMovie: false)
            changing.open(base.appendingPathExtension("mov"), in: model)
            model.openings.publish(in: older) { model.openings.finish(in: older); count += 1 }
            changing.open(base.appendingPathExtension(suffix), in: model)
            #expect(count == (suffix == "heic" ? 1 : 0))
            changing.cancel()
            #expect(count == (suffix == "json" ? 0 : 1))
        }
    }

    private func wait(_ condition: () async -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(10)
        while !(await condition()) {
            try #require(ContinuousClock.now < deadline)
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    @Test func openingAReadOnlyMovieDoesNotPreemptAnotherWindowsTake() async throws {
        guard #available(macOS 26, *), VTIsStereoMVHEVCEncodeSupported(), VTIsStereoMVHEVCDecodeSupported()
        else { return }
        let studio = AppModel(), a = StudioFiles(), b = StudioFiles()
        let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let json = base.appendingPathExtension("json"), mov = base.appendingPathExtension("mov")
        defer { try? FileManager.default.removeItem(at: mov); try? FileManager.default.removeItem(at: json) }
        let take = try TrackingScenario.phoneLift.makeTake()
        try take.encode().write(to: json)
        try await ExternalStereoMovieTests.writeFixture(to: mov)

        a.open(json, in: studio)
        b.open(mov, in: studio)
        #expect(a.busy && b.busy)
        try await wait { !a.busy && !b.busy }
        #expect(studio.replay.take == take && a.problem == nil && b.problem == nil)
        guard case let .externalVideo(clip) = b.sheet else {
            Issue.record("Missing read-only sheet")
            return
        }
        #expect(clip.timestamps.count == 5)
        studio.seek(1.623456)
        let identity = studio.takeID
        let pair = try await clip.decode(3)
        #expect(pair.isExternal && pair.matches.allSatisfy { pair.estimatedDepth(for: $0) == nil })
        #expect(studio.movie == nil && studio.frame.time == 1.623456 && studio.takeID == identity)
        b.closeWindow()
        b.open(mov, in: studio)
        a.open(json, in: studio)
        #expect(!b.busy)
        try await wait { !a.busy }
        #expect(b.sheet == nil && b.problem == nil)
        #expect(studio.replay.take == take && studio.takeID != identity)
    }

    @available(macOS 26, *)
    @Test func unsupportedUnmarkedMovieDoesNotDiscardAnotherWindowsReadyTake() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".mov")
        defer { try? FileManager.default.removeItem(at: url) }
        try await MovieIntegrityTests.write(nil, frames: [0, 2000], end: 4000, to: url)
        let model = AppModel(), a = StudioFiles(), b = StudioFiles()
        var count = 0
        model.openings.begin(in: a, identifyingMovie: false)
        b.open(url, in: model)
        model.openings.publish(in: a) { model.openings.finish(in: a); count += 1 }
        #expect(count == 0)
        try await wait { !b.busy }
        #expect(b.sheet == nil && b.problem == ExternalStereoMovie.Problem.profile.localizedDescription)
        #expect(count == 1 && a.problem == nil)
    }

    private actor Suspension {
        private var pending: CheckedContinuation<Int, Never>?
        var ready: Bool { pending != nil }
        func hold() async -> Int { await withCheckedContinuation { pending = $0 } }
        func finish() { pending?.resume(returning: 1); pending = nil }
    }

    @Test func onlyOneDecodeRunsAndOnlyTheLatestCanFollowIt() async throws {
        let gate = StereoDecodeGate(), first = Suspension()
        let a = Task { try await gate.run { await first.hold() } }
        try await wait { await first.ready }
        let cancelled = Task { try await gate.run { 0 } }
        try await wait { await gate.queued }
        cancelled.cancel()
        try await wait { await !gate.queued }
        await #expect(throws: CancellationError.self) { try await cancelled.value }
        #expect(await first.ready)
        let b = Task { try await gate.run { 2 } }
        try await wait { await gate.queued }
        let c = Task { try await gate.run { 3 } }
        await #expect(throws: CancellationError.self) { try await b.value }
        a.cancel()
        await first.finish()
        await #expect(throws: CancellationError.self) { try await a.value }
        let last = try await c.value
        #expect(last == 3)
        #expect(await gate.busy == false)
        #expect(await gate.queued == false)
        await #expect(throws: CocoaError.self) {
            try await gate.run { () throws -> Int in throw CocoaError(.fileReadCorruptFile) }
        }
        #expect(await gate.busy == false)
    }
}
