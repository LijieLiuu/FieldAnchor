import Foundation
import simd
import Testing
@testable import FieldAnchor

@Suite("A single correction inside an authored picture", .serialized)
@MainActor
struct FrameInputExampleTests {
    private var source: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("BoxFieldLab/Docs/Media/Slide-60.mov")
    }

    @Test func theSavedMovieUsesTheExactScheduleAndTheSameScaleForBothSelections() async throws {
        guard #available(macOS 26, *) else { return }
        let file = ScopedFile(source)
        let example = try await FrameInputExample.open(file)
        let replay = example.cruise.replay
        #expect(replay.take == (try TrackingScenario.delayedSlide.makeTake(hz: 60)))
        #expect(replay.parameters == .defaults && replay.take.frames.count == 361)
        #expect(example.cruise.id != example.stop.id)
        for i in 0..<180 {
            let interval = AuthoredInterval(file: file, format: .standard, replay: replay,
                                            time: MovieFrameTime.poseTime(for: i))
            let tick = try #require(interval.lastReport)
            #expect(interval.number == i + 1)
            #expect(tick == (i == 179 ? 6_000_000 : Int64(replay.take.frames[2 * i + 1].timeUs)))
            #expect(interval.centerChange(at: tick - 1)?.events == (i == 179 ? 1 : 0))
            #expect(interval.centerChange(at: interval.last)?.events == (i == 179 ? 2 : 1))
        }

        for phase in FrameInputExample.Phase.allCases {
            let item = example.interval(for: phase)
            let cruise = phase == .cruise
            #expect(item.id == example.interval(for: phase).id && item.selection.file === file)
            #expect(item.number == (cruise ? 46 : 64))
            #expect(item.paused == item.lastReport && item.paused == (cruise ? 1_516_667 : 2_116_667))
            let before = try #require(item.centerChange(at: item.paused - 1))
            let at = try #require(item.centerChange(at: item.paused))
            #expect(before.events == 0 && before.updates == .zero && before.prediction == before.total)
            #expect(at.events == 1 && at.end.state.lastSeenTimestamp == Double(item.paused - 40_000) / 1e6)
            let p = try #require(at.prediction) * 1_000
            let u = try #require(at.updates) * 1_000
            let n = try #require(at.total) * 1_000
            #expect(abs(p.x - (cruise ? 3.396 : 0.985)) < 0.001)
            #expect(abs(u.x - (cruise ? 1.604 : -1.024)) < 0.001)
            #expect(abs(n.x - (cruise ? 5.000 : -0.039)) < 0.001)
            #expect(simd_distance(p + u, n) < 0.002)
            // The arrows represent true signed motion along X, on one fixed grid.
            for step in 0...100 {
                let c = try #require(item.centerChange(at: item.cursor(at: Double(step) / 100)))
                for v in [try #require(c.prediction), try #require(c.total)] {
                    #expect(v.y == 0 && v.z == 0 && (-0.8...10.25).contains(v.x * 1_000))
                }
            }
            let frames = try await item.selection.timingImages(format: .standard)
            let next = try #require(frames.following)
            #expect(frames.active.width == 1_280 && frames.active.height == 720)
            let difference = try await StereoPixelError.measure(frames.active, next)
            #expect(difference.rms > 0)
        }
    }

    @Test func openingFromHelpPreservesPinsAndDoesNotCompeteWithAnotherWindow() async throws {
        guard #available(macOS 26, *) else { return }
        let studio = AppModel(), lab = StudioFiles(inputDemoURL: source), other = StudioFiles()
        defer { studio.disappear() }
        studio.startDemo(.probes)
        studio.play()
        #expect(studio.playing)
        let original = studio.takeID
        studio.openings.begin(in: other, identifyingMovie: false)
        lab.sheet = .help
        lab.presentingSheet = true
        lab.requestLab(.inputs, in: studio)
        #expect(!lab.busy)
        lab.sheet = nil
        lab.sheetDismissed()
        #expect(lab.busy)
        var published = false
        studio.openings.publish(in: other) { published = true }
        #expect(published)
        studio.openings.finish(in: other)
        await lab.waitForCurrentPreparation()
        guard case .motionInputs = lab.sheet else { Issue.record("Missing example"); return }
        #expect(!lab.busy && lab.problem == nil)
        #expect(studio.takeID == original && studio.movie == nil && studio.options.probes.count == 2)
        #expect(studio.playing)
    }

    @Test func cancelledOrDismissedGuideDoesNotLeakIntoLaterRequests() async throws {
        guard #available(macOS 26, *) else { return }
        let studio = AppModel(), lab = StudioFiles(inputDemoURL: source)
        defer { studio.disappear() }
        lab.sheet = .help
        lab.requestLab(.inputs, in: studio)
        lab.closeWindow()
        lab.sheetDismissed()
        #expect(!lab.busy && lab.sheet == nil)
        lab.requestLab(.inputs, in: studio)
        #expect(lab.busy)
        // Join the preparation we started, even after cancel clears its slot.
        let replacement = Task { @MainActor in
            lab.cancel()
            lab.requestOpen()
        }
        await lab.waitForCurrentPreparation()
        await replacement.value
        #expect(lab.importing && lab.sheet == nil && lab.problem == nil)
        lab.closeWindow()
    }

    @Test func matchingDurationAloneCannotSelectOrInstallAnUnrelatedMovie() async throws {
        guard #available(macOS 26, *) else { return }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".mov")
        defer { try? FileManager.default.removeItem(at: url) }
        let wrong = try TrackingScenario.temporaryLoss.makeTake(hz: 60)
        #expect(wrong.duration == 6 && wrong.frames.count == 361)
        try await TakeMovie(PreparedReplay(wrong), format: .standard, width: 320).write(to: url)
        let studio = AppModel(), lab = StudioFiles(inputDemoURL: url)
        defer { studio.disappear() }
        let original = studio.takeID
        lab.requestLab(.inputs, in: studio)
        await lab.waitForCurrentPreparation()
        #expect(lab.problem == FrameInputExample.Problem.different.localizedDescription)
        #expect(!lab.busy && lab.sheet == nil && studio.movie == nil && studio.takeID == original)
    }
}
