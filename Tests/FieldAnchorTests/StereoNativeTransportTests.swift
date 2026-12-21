import AVFoundation
import Foundation
import Testing
import VideoToolbox
@testable import FieldAnchor

@Suite("Native sample browser and import arbitration", .serialized)
@MainActor
struct StereoNativeTransportTests {
    @Test func timingUsesOnePictureUntilCoverageIsRequested() {
        let timing = StereoReadRequest(index: 120, needsPair: false)
        let coverage = StereoReadRequest(index: 120, needsPair: true)
        #expect(timing != coverage)
        for read in [timing, coverage] {
            #expect(read.canReuse(index: 120, hasPair: true, hasPicture: false))
            #expect(!read.canReuse(index: 119, hasPair: true, hasPicture: true))
            #expect(!read.canReuse(index: nil, hasPair: false, hasPicture: false))
            #expect(!read.canReuse(index: 120, hasPair: false, hasPicture: false))
        }
        #expect(timing.canReuse(index: 120, hasPair: false, hasPicture: true))
        #expect(!coverage.canReuse(index: 120, hasPair: false, hasPicture: true))
    }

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

    @Test func equalFrameCountAndDurationCanHideHalfASecondOfDrift() {
        var times = [CMTime]()
        var cursor = CMTime.zero
        for rate: Int32 in [30, 24, 40, 30] {
            for _ in 0..<60 {
                times.append(cursor)
                cursor = cursor + CMTime(value: 1, timescale: rate)
            }
        }
        let cadence = StereoCadence(times: times)
        #expect(cursor == CMTime(value: 8, timescale: 1) && times.count == 240)
        #expect(cadence.peakIndex == 120)
        #expect(cadence.offsetMilliseconds[120] == 500)
        #expect(cadence.offsetMilliseconds[180] == 0 && cadence.offsetMilliseconds.last == 0)
        let query = times[cadence.peakIndex]
        let wrong = StereoCadence.assumedIndex(at: query, count: times.count)
        #expect(wrong == 135)
        #expect(times[135] - query == CMTime(value: 375, timescale: 1_000))
        #expect(StereoCadence.assumedIndex(at: cursor, count: times.count) == nil)
    }

    @Test func timingUsesFloorAtExactStartsAndKeepsAnOutOfRangeLookupEmpty() {
        let regular = (0..<1800).map { CMTime(value: Int64($0), timescale: 30) }
        let cadence = StereoCadence(times: regular)
        #expect(cadence.peakIndex == 0 && cadence.offsetMilliseconds.allSatisfy { $0 == 0 })
        for i in regular.indices {
            let t = regular[i]
            #expect(StereoCadence.assumedIndex(at: t, count: 1800) == i)
            let before = t - CMTime(value: 1, timescale: 90_000)
            #expect(StereoCadence.assumedIndex(at: before, count: 1800) == (i == 0 ? nil : i - 1))
        }
        let slow = [CMTime.zero, CMTime(value: 1, timescale: 10)]
        #expect(StereoCadence.assumedIndex(at: slow[1], count: slow.count) == nil)
        #expect(StereoCadence.assumedIndex(at: .indefinite, count: slow.count) == nil)
        let fast = StereoCadence(times: (0..<3600).map { CMTime(value: Int64($0), timescale: 60) })
        #expect(fast.peakIndex == 3599 && fast.offsetMilliseconds[3599] < -59_980)
    }

    @Test func switchingToNanosecondsCannotRewindANativeCue() {
        let cue = CMTime(value: 8008, timescale: 30_000)
        let truncated = CMTime(value: 266_933_333, timescale: 1_000_000_000)
        let after = truncated + CMTime(value: 1, timescale: 1_000_000_000)
        #expect(truncated < cue && after > cue)
        #expect(MoviePlayback.forwardTick(current: truncated, landedAt: cue) == cue)
        #expect(MoviePlayback.forwardTick(current: after, landedAt: cue) == after)
        #expect(MoviePlayback.forwardTick(current: truncated, landedAt: .zero) == truncated)
        #expect(MoviePlayback.forwardTick(current: .invalid, landedAt: cue) == cue)
        #expect(MoviePlayback.forwardTick(current: .invalid, landedAt: nil) == nil)
    }

    @Test func playerTicksUseNativeRationalsAroundBoundariesAndEdits() {
        // An edited first interval can be much shorter than a single tick
        // on FieldAnchor's 60 kHz output grid.
        let stamps = [0, 1, 2, 1_001, 30_029].map { CMTime(value: Int64($0), timescale: 90_000) }
        func sample(_ t: CMTime) -> Int { StereoNativeTransport.sample(at: t, times: stamps) }
        for i in stamps.indices {
            #expect(sample(stamps[i]) == i)
            let boundary = stamps[i].convertScale(180_000, method: .default)
            #expect(sample(boundary - CMTime(value: 1, timescale: 180_000)) == max(0, i - 1))
        }
        #expect(sample(.invalid) == 0)
        #expect(sample(.indefinite) == 0)
        #expect(sample(CMTime(value: 2, timescale: 1)) == 4)
    }

    @available(macOS 26, *)
    @Test func indexedPreviewsDoNotRoundNativeTicksOrUseThePoseClock() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".mov")
        defer { try? FileManager.default.removeItem(at: url) }
        try await MovieIntegrityTests.write(nil, frames: [0, 2000], end: 4000, to: url)
        let file = ScopedFile(url)
        let end = CMTime(value: 5_999, timescale: 90_000)
        #expect(MoviePlayback(file: file, duration: end.seconds, nativeEnd: end) == nil)
        #expect(MoviePlayback(file: file, duration: 0.2, format: .spatial, nativeEnd: end) == nil)
        var ticks = [CMTime]()
        let candidate = MoviePlayback(file: file, duration: end.seconds, format: .spatial,
                                      nativeEnd: end, issueSeek: { _, t in ticks.append(t); return true })
        let movie = try #require(candidate)
        defer { movie.close() }
        #expect(movie.player.currentItem?.forwardPlaybackEndTime == end)
        #expect(movie.player.isMuted)
        movie.cue(.invalid)
        movie.cue(end)
        movie.seek(0.001)
        #expect(movie.target == nil)
        for tick in [1, 2, 1_001, 5_998] {
            let pts = CMTime(value: Int64(tick), timescale: 90_000)
            movie.cue(pts)
            #expect(movie.nativePosition == pts)
            let next = CMTime(value: min(5_998, pts.value + 1), timescale: 90_000)
            #expect(movie.nativePosition(at: next) == pts)
            try await wait { movie.target == nil }
            #expect(movie.nativePosition(at: next) == next)
            #expect(movie.nativePosition(at: .invalid) == pts)
            #expect(ticks.last?.value == pts.value && ticks.last?.timescale == 90_000)
        }
        #expect(movie.issuedSeeks == 4)
        movie.close()
        #expect(movie.nativePosition == nil && movie.player.currentItem == nil)
    }

    @available(macOS 26, *)
    @Test func nativePauseKeepsTheObservedTickUntilResumeOrRecue() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".mov")
        defer { try? FileManager.default.removeItem(at: url) }
        try await MovieIntegrityTests.write(nil, frames: [0, 2000], end: 4000, to: url)
        // A player tick less than a nanosecond before a native picture boundary.
        let cue = CMTime(value: 1, timescale: 90_000)
        let before = CMTime(value: 33_366_666, timescale: 1_000_000_000)
        let next = CMTime(value: 1_001, timescale: 30_000)
        let end = CMTime(value: 5_999, timescale: 90_000)
        let candidate = MoviePlayback(file: ScopedFile(url), duration: end.seconds, format: .spatial,
                                      nativeEnd: end, issueSeek: { _, _ in true })
        let movie = try #require(candidate)
        defer { movie.close() }
        movie.cue(cue)
        try await wait { movie.target == nil }
        movie.play()
        movie.update(loops: false) { _, _ in (false, before) }
        movie.update(loops: false) { _, _ in (true, .invalid) }
        movie.pause() // The preview also stops after a system interruption.
        #expect(!movie.playing && movie.time == before.seconds)
        #expect(movie.nativePosition(at: .invalid) == before)
        #expect(movie.nativePosition(at: next) == before)
        #expect(movie.issuedSeeks == 1)

        movie.play()
        #expect(movie.nativePosition(at: .invalid) == before)
        #expect(movie.nativePosition(at: cue) == before)
        #expect(movie.nativePosition(at: next) == next)
        movie.update(loops: false) { _, _ in (true, next) }
        #expect(movie.nativePosition(at: before) == next)
        movie.cue(cue)
        #expect(movie.nativePosition == cue)
        try await wait { movie.target == nil }
        #expect(movie.nativePosition(at: .invalid) == cue)
        movie.play()
        movie.update(loops: false) { _, _ in (true, end) }
        #expect(movie.nativePosition(at: .invalid) == end)
        #expect(!movie.playing && movie.issuedSeeks == 2)
    }

    @available(macOS 26, *)
    @Test(.enabled(if: VTIsStereoMVHEVCEncodeSupported() && VTIsStereoMVHEVCDecodeSupported(),
                   "Requires stereo MV-HEVC encoding and decoding"))
    func previewIsMutedAndReturnsToTheSamePairOnImmediateInterruption() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".mov")
        defer { try? FileManager.default.removeItem(at: url) }
        try await ExternalStereoMovieTests.writeFixture(to: url)
        let file = ScopedFile(url)
        let clip = try await ExternalStereoMovie.open(file)
        let cancelled = NativeClipPreview(clip, start: 2)
        cancelled.stop()
        try await cancelled.prepare()
        #expect(cancelled.movie == nil)
        for i in [3, 1, 4, 0] {
            let preview = NativeClipPreview(clip, start: i)
            try await preview.prepare()
            let movie = try #require(preview.movie)
            #expect(movie.playing && movie.player.isMuted && movie.file === file)
            #expect(movie.nativePosition == clip.timestamps[i])
            preview.stop()
            preview.stop()
            #expect(preview.stopped && preview.index == i)
            #expect(movie.player.currentItem == nil && preview.movie == nil)
        }
        let playing = NativeClipPreview(clip, start: 1)
        try await playing.prepare()
        try await wait { playing.observePosition(); return playing.stopped }
        #expect(playing.index == 4 && playing.message == nil && playing.movie == nil)
        try Data([0]).write(to: url, options: .atomic)
        let replaced = NativeClipPreview(clip, start: 0)
        await #expect(throws: ExternalStereoMovie.Problem.changed) { try await replaced.prepare() }
        #expect(replaced.movie == nil)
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

    @Test func timingDemoDoesNotDeferPublicationOrSurviveWindowClose() async {
        let model = AppModel(), pending = StudioFiles()
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let url = folder.appendingPathComponent("Solar-Lunar.mov")
        let lab = StudioFiles(timingDemoURL: url)
        model.openings.begin(in: pending, identifyingMovie: false)
        lab.open(folder.appendingPathComponent("import/Solar-Lunar.mov"), in: model)
        var published = false
        model.openings.publish(in: pending) { model.openings.finish(in: pending); published = true }
        #expect(!published)
        // A read-only replacement must release the previous, unidentified MOV.
        lab.open(url, in: model)
        #expect(published && lab.busy)
        lab.closeWindow()
        await Task.yield()
        #expect(!lab.busy && lab.problem == nil && lab.sheet == nil)
    }

    @available(macOS 26, *)
    @Test func timingDemoSurvivesAnotherWindowsImmediateTakeChange() async throws {
        guard VTIsStereoMVHEVCEncodeSupported() else { return }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".mov")
        defer { try? FileManager.default.removeItem(at: url) }
        try await ExternalStereoMovieTests.writeFixture(to: url)
        let model = AppModel(), lab = StudioFiles(timingDemoURL: url)
        lab.sheet = .help
        lab.presentingSheet = true
        lab.requestLab(.movie, in: model)
        #expect(!lab.busy)
        lab.sheet = nil
        lab.sheetDismissed()
        // Both actions execute in one main-actor turn, before metadata loads.
        model.startDemo(.rotation)
        let identity = model.takeID
        #expect(lab.busy)
        await lab.waitForCurrentPreparation()
        #expect(!lab.busy && lab.problem == nil)
        guard case let .externalVideo(clip, true) = lab.sheet else {
            Issue.record("Bundled inspector did not open at peak")
            return
        }
        #expect(clip.timestamps.count == 5)
        #expect(model.takeID == identity && model.frame.time == 3.5 && !model.playing)
    }

    @available(macOS 26, *)
    @Test func substitutedTimingDemoCannotInstallAnAuthoredTake() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".mov")
        defer { try? FileManager.default.removeItem(at: url) }
        let take = try TrackingScenario.hiddenStop.makeTake()
        try await TakeMovie(PreparedReplay(take), format: .standard, width: 320).write(to: url)
        let model = AppModel(), lab = StudioFiles(timingDemoURL: url)
        model.startDemo(.probes)
        let identity = model.takeID
        lab.requestLab(.movie, in: model)
        await lab.waitForCurrentPreparation()
        #expect(!lab.busy && lab.sheet == nil)
        #expect(lab.problem == ExternalStereoMovie.Problem.reserved.localizedDescription)
        #expect(model.takeID == identity && model.movie == nil && model.options.probes.count == 2)
    }

    private var demoPhoto: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("BoxFieldLab/Docs/Media/Solar-Lunar-121.heic")
    }

    @Test func savedPhotoOpensAfterDismissalWithoutChangingTheSharedReplay() async throws {
        let model = AppModel(), lab = StudioFiles(timingDemoURL: nil, photoDemoURL: demoPhoto)
        model.startDemo(.probes)
        let original = model.takeID, time = model.frame.time
        lab.sheet = .help
        lab.presentingSheet = true
        lab.requestLab(.photo, in: model)
        #expect(!lab.busy)
        lab.sheet = nil
        lab.sheetDismissed()
        #expect(lab.busy)
        await lab.waitForCurrentPreparation()
        guard case let .importedPhoto(photo) = lab.sheet else {
            Issue.record("The standalone HEIC should work without the movie")
            return
        }
        let expected = try Data(contentsOf: demoPhoto)
        #expect(photo.data == expected)
        #expect(photo.inspection.isExternal && !photo.inspection.matches.isEmpty)
        #expect(photo.inspection.left.width == 1280 && photo.inspection.right.height == 720)
        #expect(model.takeID == original && model.frame.time == time && model.options.probes.count == 2)
        #expect(!model.playing && !lab.busy && lab.problem == nil)
    }

    @Test func savedPhotoCannotReopenAClosedWindowOrInstallATake() async throws {
        let model = AppModel(), lab = StudioFiles(photoDemoURL: demoPhoto)
        lab.sheet = .help
        lab.presentingSheet = true
        lab.requestLab(.photo, in: model)
        lab.closeWindow()
        lab.sheetDismissed()
        #expect(!lab.busy && lab.sheet == nil)
        let identity = model.takeID
        let other = StudioFiles(photoDemoURL: demoPhoto.deletingPathExtension().appendingPathExtension("json"))
        other.requestLab(.photo, in: model)
        #expect(!other.busy && other.sheet == nil && other.problem == nil)
        let bad = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".heic")
        defer { try? FileManager.default.removeItem(at: bad) }
        try TrackingScenario.phoneLift.makeTake().encode().write(to: bad)
        let substituted = StudioFiles(photoDemoURL: bad)
        substituted.requestLab(.photo, in: model)
        await substituted.waitForCurrentPreparation()
        #expect(substituted.problem != nil && substituted.sheet == nil)
        #expect(model.takeID == identity)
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
        guard case let .externalVideo(clip, false) = b.sheet else {
            Issue.record("Missing read-only sheet")
            return
        }
        #expect(clip.timestamps.count == 5)
        studio.seek(1.623456)
        let identity = studio.takeID
        let pair = try await clip.decode(3)
        let left = try await clip.leftImage(3)
        #expect((left.dataProvider?.data as Data?) == (pair.left.dataProvider?.data as Data?))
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
