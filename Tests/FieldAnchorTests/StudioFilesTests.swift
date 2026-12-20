import Foundation
import Testing
import UniformTypeIdentifiers
@testable import FieldAnchor

@Suite("Document ownership", .serialized)
@MainActor struct StudioFilesTests {
    private func ready(_ owner: StudioFiles) async throws {
        let deadline = ContinuousClock.now + .seconds(10)
        while owner.activity != nil {
            try #require(ContinuousClock.now < deadline)
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    @Test func cancelledFileSelectionSkipsIOAndDecoding() async {
        for ext in ["json", "mov"] {
            let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + "." + ext)
            let operation = Task {
                // No such file exists. Reading it would yield a file error.
                withUnsafeCurrentTask { $0?.cancel() }
                return try await ScopedFile(url).take()
            }
            await #expect(throws: CancellationError.self) { try await operation.value }
        }
    }

    @Test func exportKeepsItsOwnTakeFilterAndPhotoTimeAcrossWindowChanges() async throws {
        let model = AppModel()
        model.startDemo(.rotation)
        model.apply(StabilizerPreset.smooth.parameters)
        let originalTitle = model.title
        let originalTake = model.replay.take
        let sheet = try #require(StudioSheet.exporting(model))
        guard case let .export(selection) = sheet else { Issue.record("Expected an export sheet"); return }
        model.startDemo(.delay)
        model.select(.manualScripted)
        #expect(StudioSheet.exporting(model) == nil)
        #expect(selection.title == originalTitle && selection.source == "Synthetic")
        #expect(selection.replay.take == originalTake && selection.frame.time == 3.5)
        #expect(selection.frame.state.hasPose)
        let owner = StudioFiles()
        owner.saveTake(selection.replay)
        try await ready(owner)
        let data = try #require(owner.document?.data)
        #expect(try SpatialTake.decode(data) == originalTake.withParameters(StabilizerPreset.smooth.parameters))
    }

    @Test func spatialShortcutOwnsAStableVisibleFrameAndRespectsPendingSheets() throws {
        let model = AppModel()
        let owner = model.files
        owner.sheet = .help
        owner.openDemo(.stereo, in: model)
        #expect(model.frame.time == 0 && !owner.canOpen)
        owner.sheet = nil
        owner.openDemo(.stereo, in: model)
        guard case let .export(snapshot) = owner.sheet else { Issue.record("Expected the stereo demo"); return }
        #expect(snapshot.inspectPhoto && snapshot.frame.time == 1.6 && snapshot.frame.state.hasPose)
        owner.requestOpen()
        #expect(!owner.importing)
        let other = StudioFiles()
        other.openDemo(.delay, in: model)
        #expect(model.frame.time == 4.5 && snapshot.frame.time == 1.6)
        owner.closeWindow()
        #expect(owner.sheet == nil && owner.canOpen)
    }

    @Test func modalCommandsCannotStrandAnImporterOrPresentASavePanelEarly() {
        let owner = StudioFiles()
        let other = StudioFiles()
        owner.presentingSheet = true
        owner.requestOpen()
        #expect(!owner.importing && !owner.canOpen && other.canOpen)
        owner.sheetDismissed()
        owner.requestOpen()
        #expect(owner.importing)
        owner.importing = false

        let bytes = Data([0, 1, 2])
        owner.presentingSheet = true
        owner.savePhotoData(bytes)
        #expect(owner.busy && !owner.exporting && owner.document?.data == bytes)
        owner.sheetDismissed()
        #expect(owner.exporting)
        owner.requestOpen()
        #expect(!owner.importing)
        owner.discardExport()
        #expect(owner.canOpen)
        owner.presentingSheet = true
        owner.savePhotoData(bytes)
        owner.closeWindow()
        owner.sheetDismissed()
        #expect(owner.canOpen && owner.document == nil && !owner.exporting)
    }

    @Test func newerWindowOrExplicitSelectionWins() async throws {
        let a = StudioFiles(), b = StudioFiles(), model = AppModel()
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".json")
        defer { try? FileManager.default.removeItem(at: url) }
        let take = try TrackingScenario.phoneLift.makeTake()
        try take.encode().write(to: url)
        let missingURL = url.appendingPathExtension("mov")
        a.open(missingURL, in: model)
        b.open(url, in: model)
        #expect(!a.busy)
        try await ready(b)
        #expect(a.problem == nil && b.problem == nil && model.replay.take == take)
        b.open(missingURL, in: model)
        model.select(.hiddenMotion)
        #expect(!b.busy && model.scenario == .hiddenMotion)
        model.pause()
        a.open(url, in: model)
        model.select(.manualScripted)
        #expect(!a.busy && model.mode == .manualScripted)
        b.open(url, in: model)
        model.disappear()
        await Task.yield()
        #expect(!b.busy && b.problem == nil)
        #expect(model.mode == .manualScripted && model.scenario == .hiddenMotion)
    }

    @Test func newerJSONDisplacesPendingMovieInAnotherWindow() async throws {
        guard #available(macOS 26, *) else { return }
        let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let url = base.appendingPathExtension("mov")
        let json = base.appendingPathExtension("json")
        defer {
            try? FileManager.default.removeItem(at: url)
            try? FileManager.default.removeItem(at: json)
        }
        let older = StudioFiles(), newer = StudioFiles(), studio = AppModel()
        let capture = PreparedReplay(try TrackingScenario.phoneLift.makeTake())
        try await TakeMovie(capture, format: .standard, width: 320).write(to: url)
        let take = try TrackingScenario.hiddenMotion.makeTake()
        try take.encode().write(to: json)
        older.open(url, in: studio)
        await Task.yield()
        newer.open(json, in: studio)
        try await ready(newer)
        #expect(!older.busy && older.problem == nil)
        #expect(studio.movie == nil && studio.replay.take == take)
    }

    @Test func replayReturnsToSameViewAfterSuspension() {
        let studio = AppModel()
        studio.camera.zoom = 1.5
        studio.camera.azimuth = -0.33
        studio.seek(1.5)
        studio.pin(FieldProbe([0.6, 0.5, 0]))
        let view = studio.camera
        let probes = studio.options.probes
        studio.suspend()
        studio.resume()
        #expect(studio.camera == view && studio.frame.time == 1.5)
        #expect(studio.options.probes == probes && !studio.playing)
    }

    @Test func exportBelongsToOneWindowAndFreezesItsFilter() async throws {
        let files = StudioFiles(), other = StudioFiles(), studio = AppModel()
        let take = studio.replay.take
        let smooth = StabilizerPreset.smooth.parameters
        studio.apply(smooth)
        files.saveTake(studio.replay)
        files.saveEvents(studio.replay)
        studio.apply(.defaults)
        other.saveEvents(studio.replay)
        try await ready(files)
        try await ready(other)
        let json = try #require(files.document?.data)
        #expect(files.exporting && files.type == .json)
        #expect(try SpatialTake.decode(json) == take.withParameters(smooth))
        let events = try #require(other.document?.data)
        #expect(other.exporting && other.type == .commaSeparatedText)
        #expect(events == Data(ReplayAnalysis.csv(studio.replay).utf8))
        files.discardExport()
        #expect(!files.busy && other.busy)
        other.finish(.failure(CocoaError(.userCancelled)))
        #expect(!other.busy && other.problem == nil)
    }

    @Test func cancellingAnArchiveCannotClearTheNewExport() async throws {
        let studio = AppModel()
        let files = studio.files
        files.saveVolume(studio.replay)
        files.cancel()
        files.saveVolume(studio.replay)
        files.open(URL(fileURLWithPath: "/nonexistent/unused.json"), in: studio)
        #expect(files.problem != nil)
        try await ready(files)
        #expect(files.type == .zip && files.exporting)
        let data = try #require(files.document?.data)
        #expect(data.starts(with: [0x50, 0x4b, 0x03, 0x04]))
        files.discardExport()
        #expect(!files.busy)
    }

    @Test(.enabled(if: SpatialPhoto.isSupported))
    func inspectedBytesAreTheOnlyBytesSaved() async throws {
        let model = AppModel()
        let data = try await SpatialPhoto.encode(model.replay, at: 1.5, width: 320)
        let files = model.files
        files.savePhotoData(data)
        files.saveTake(model.replay)
        #expect(files.exporting && files.type == .heic)
        #expect(files.document?.data == data)
        files.discardExport()
        files.savePhoto(model.replay, at: 4.4)
        try await ready(files)
        #expect(files.problem == SpatialPhoto.Problem.pose.localizedDescription)
        #expect(files.document == nil && !files.busy)
    }
}
