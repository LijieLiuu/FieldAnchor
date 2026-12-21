import Foundation
import Testing
import UniformTypeIdentifiers
@testable import FieldAnchor

extension StudioFiles {
    /// For operations with no later movie awaiting identification. When
    /// publication can be deferred, join the two windows independently.
    func requireFinishedPreparation(sourceLocation: SourceLocation = #_sourceLocation) async throws {
        await waitForCurrentPreparation()
        try #require(activity == nil, "File preparation ended without publication", sourceLocation: sourceLocation)
    }
}

@Suite("Document ownership", .serialized)
@MainActor struct StudioFilesTests {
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
        try await owner.requireFinishedPreparation()
        let data = try #require(owner.document?.data)
        #expect(try SpatialTake.decode(data) == originalTake.withParameters(StabilizerPreset.smooth.parameters))
    }

    @Test func photoSelectionIsReproducibleOnBothSidesOfReacquisition() throws {
        let model = AppModel()
        model.startDemo(.blind)
        let arrival = 2.533333
        for time in [arrival.nextDown, arrival, arrival + 0.00000042] {
            model.seek(time)
            guard case let .export(snapshot) = StudioSheet.exporting(model) else {
                Issue.record("Expected an export selection")
                return
            }
            let expected = time < arrival ? 2.533332 : arrival
            #expect(snapshot.frame.time == expected)
            #expect(snapshot.frame.state.trackingState == (time < arrival ? .temporarilyLost : .tracked))
            let label = ReplayTime.text(snapshot.frame.time)
            let repeated = try #require(ReplayTime.parse(label, duration: model.replay.duration))
            #expect(snapshot.frame.state.displayWorldTransform == model.replay.sample(at: repeated).state.displayWorldTransform)
        }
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
        let studio = AppModel(), owner = studio.files
        let other = StudioFiles()
        owner.presentingSheet = true
        owner.requestOpen()
        #expect(!owner.importing && !owner.canOpen && other.canOpen)
        owner.sheetDismissed()
        owner.requestOpen()
        #expect(owner.importing)
        owner.finishImport(.failure(CancellationError()), attempt: owner.importAttempt, in: studio)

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

    @Test func finderOpenCannotConsumeAPhotoSaveOrInterruptItsWindow() throws {
        let studio = AppModel()
        let files = studio.files
        files.openDemo(.stereo, in: studio)
        files.presentingSheet = true
        let id = studio.takeID
        files.open(URL(fileURLWithPath: "/tmp/untouched-take.json"), in: studio)
        #expect(!files.busy && files.problem != nil && studio.takeID == id)
        let bytes = Data([12, 34, 56])
        files.savePhotoData(bytes)
        files.sheet = nil
        files.sheetDismissed()
        #expect(files.exporting && files.document?.data == bytes)
        files.discardExport()
        files.problem = nil
        files.requestOpen()
        files.open(try #require(URL(string: "file://example.invalid/open.mov")), in: studio)
        #expect(files.importing && files.activity == nil && files.problem != nil)
        files.closeWindow()
    }

    @Test func obsoletePickerCannotDismissOrReplaceANewerSelection() throws {
        let studio = AppModel(), files = studio.files
        files.requestOpen()
        let old = try #require(files.importAttempt)
        let oldPanel = files.importPanel(for: old)
        files.closeWindow()
        files.requestOpen()
        let current = try #require(files.importAttempt)
        let panel = files.importPanel(for: current)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".json")
        oldPanel.wrappedValue = false
        files.finishImport(.success([url]), attempt: old, in: studio)
        files.finishImport(.failure(CocoaError(.fileReadNoPermission)), attempt: old, in: studio)
        #expect(panel.wrappedValue && !oldPanel.wrappedValue && files.importAttempt == current)
        #expect(files.activity == nil && files.problem == nil)

        panel.wrappedValue = false
        #expect(files.busy && !files.importing && !files.canOpen)
        files.requestOpen()
        #expect(files.importAttempt == current)
        files.finishImport(.failure(CancellationError()), attempt: current, in: studio)
        #expect(files.canOpen && files.importAttempt == nil)
        files.requestOpen()
        files.finishImport(.failure(CocoaError(.userCancelled)), attempt: files.importAttempt, in: studio)
        #expect(files.canOpen && files.problem == nil)
    }

    @Test func pickerDismissalKeepsOwnershipUntilCompletionInItsOwnWindow() async throws {
        let studio = AppModel(), files = studio.files, other = StudioFiles()
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".json")
        defer { try? FileManager.default.removeItem(at: url) }
        let take = try TrackingScenario.phoneLift.makeTake()
        try take.encode().write(to: url)
        files.requestOpen()
        other.requestOpen()
        let attempt = try #require(files.importAttempt)
        files.importPanel(for: attempt).wrappedValue = false
        files.open(url, in: studio)
        #expect(files.activity == nil && files.problem != nil && files.notice(in: studio) == nil)
        other.finishImport(.failure(CocoaError(.fileReadNoPermission)), attempt: other.importAttempt, in: studio)
        #expect(other.notice(in: studio) != nil && files.importAttempt == attempt)
        files.finishImport(.success([url]), attempt: attempt, in: studio)
        try await files.requireFinishedPreparation()
        #expect(studio.replay.take == take && files.canOpen && other.problem != nil)
    }

    @Test func writeFailureRetriesTheFrozenExportAndIgnoresStalePanelCallbacks() async throws {
        let studio = AppModel(), files = studio.files
        studio.apply(StabilizerPreset.smooth.parameters)
        files.saveTake(studio.replay)
        try await files.requireFinishedPreparation()
        let original = try #require(files.document?.data)
        let first = try #require(files.saveAttempt)
        files.exporting = false // SwiftUI dismisses the panel before delivering its result.
        files.finish(.failure(CocoaError(.fileWriteOutOfSpace)), attempt: first)
        #expect(files.saveFailure != nil && files.busy && !files.canOpen)
        files.sheetDismissed()
        files.requestOpen()
        files.savePhotoData(Data([1]))
        #expect(!files.importing && !files.exporting && files.saveAttempt == nil)

        StudioFiles().openDemo(.delay, in: studio)
        files.retryExport()
        let second = try #require(files.saveAttempt)
        #expect(second != first && files.exporting && files.saveFailure == nil)
        files.finish(.failure(CancellationError()), attempt: first)
        #expect(files.document?.data == original && files.type == .json && files.name == "FieldAnchor-Take")
        #expect(files.saveAttempt == second)
        files.finish(.success(URL(fileURLWithPath: "/tmp/saved.json")), attempt: second)
        #expect(files.canOpen && files.document == nil && files.saveAttempt == nil)
    }

    @Test func failedSaveDefersUnrelatedErrorsAndCanBeDiscarded() throws {
        let studio = AppModel(), files = studio.files
        files.savePhotoData(Data([7, 3]))
        // The numeric cancellation code alone has no meaning in a different domain.
        let error = NSError(domain: "Provider", code: NSUserCancelledError)
        files.finish(.failure(error), attempt: files.saveAttempt)
        studio.issue = "Playback stopped"
        files.problem = "Another file was declined"
        #expect(files.saveFailure != nil && files.notice(in: studio) == nil)
        files.discardExport()
        let notice = try #require(files.notice(in: studio))
        #expect(notice.message.contains("Playback stopped") && notice.message.contains("Another file was declined"))
        files.problem = "New error"
        files.dismiss(notice, in: studio)
        #expect(studio.issue == nil && files.problem == "New error")
        files.closeWindow()
        #expect(files.canOpen && files.saveFailure == nil && files.document == nil)
    }

    @Test func acknowledgingAnEarlierNoticeKeepsNewWindowAndPlaybackErrorsVisible() throws {
        let studio = AppModel(), files = studio.files, other = StudioFiles()
        files.problem = "First file"
        other.problem = "Other window"
        studio.issue = "Playback stopped"
        let before = try #require(files.notice(in: studio))
        files.problem = "Second file"
        studio.issue = "Playback failed"
        files.dismiss(before, in: studio)
        let current = try #require(files.notice(in: studio))
        #expect(current.problem == "Second file" && current.issue == "Playback failed")
        files.dismiss(current, in: studio)
        #expect(files.notice(in: studio) == nil && files.canOpen)
        #expect(other.notice(in: studio)?.message == "Other window")
    }

    @available(macOS 26.0, *)
    @Test func movieRetryStillContainsTheTakeAfterTemporaryRenderCleanup() async throws {
        var capture = try TakeRecorder(first: observation(0), parameters: .defaults)
        try capture.append(observation(0.1, x: 0.01))
        let take = try capture.finish(), files = StudioFiles()
        files.movie(PreparedReplay(take), format: .standard)
        try await files.requireFinishedPreparation()
        let first = try #require(files.saveAttempt)
        files.finish(.failure(CocoaError(.fileWriteOutOfSpace)), attempt: first)
        files.retryExport()
        #expect(files.exporting && files.saveAttempt != first && files.type == .quickTimeMovie)
        let bytes = try #require(files.document?.data)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".mov")
        defer { try? FileManager.default.removeItem(at: url) }
        try bytes.write(to: url)
        let inspected = try await TakeMovie.inspect(url)
        #expect(inspected.format == .standard && inspected.take == take)
        files.finish(.success(url), attempt: files.saveAttempt)
        #expect(files.canOpen)
    }

    @Test func retryCanBeCancelledOrClosedWithoutConsumingAnotherExport() throws {
        let files = StudioFiles()
        files.savePhotoData(Data([1]))
        files.finish(.failure(CocoaError(.fileWriteNoPermission)), attempt: files.saveAttempt)
        files.retryExport()
        let old = try #require(files.saveAttempt)
        files.closeWindow()
        files.savePhotoData(Data([2]))
        files.finish(.failure(CocoaError(.fileWriteOutOfSpace)), attempt: old)
        #expect(files.exporting && files.document?.data == Data([2]) && files.saveFailure == nil)
        files.finish(.failure(CancellationError()), attempt: files.saveAttempt)
        #expect(files.canOpen && files.document == nil && files.saveFailure == nil)
    }

    @Test func rejectedAndCancelledImportsLeaveTransportUnderTheCurrentWindowControl() async throws {
        let studio = AppModel(), files = studio.files
        let other = StudioFiles()
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".json")
        defer { try? FileManager.default.removeItem(at: url) }
        try Data("{}".utf8).write(to: url)
        let original = studio.takeID
        studio.play()
        files.open(url, in: studio)
        #expect(studio.playing)
        other.open(url, in: studio)
        #expect(!files.busy && studio.playing)
        try await other.requireFinishedPreparation()
        #expect(other.problem != nil && studio.playing && studio.takeID == original)

        let take = try TrackingScenario.phoneLift.makeTake()
        try take.encode().write(to: url)
        files.open(url, in: studio)
        studio.pause()
        files.cancel()
        #expect(!studio.playing && studio.takeID == original)
        studio.play()
        files.open(url, in: studio)
        #expect(studio.playing)
        try await files.requireFinishedPreparation()
        #expect(!studio.playing && studio.replay.take == take && studio.frame.time == 0)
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
        try await b.requireFinishedPreparation()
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
        try await newer.requireFinishedPreparation()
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
        try await files.requireFinishedPreparation()
        try await other.requireFinishedPreparation()
        let json = try #require(files.document?.data)
        #expect(files.exporting && files.type == .json)
        #expect(try SpatialTake.decode(json) == take.withParameters(smooth))
        let events = try #require(other.document?.data)
        #expect(other.exporting && other.type == .commaSeparatedText)
        #expect(events == Data(ReplayAnalysis.csv(studio.replay).utf8))
        files.discardExport()
        #expect(!files.busy && other.busy)
        other.finish(.failure(CocoaError(.userCancelled)), attempt: other.saveAttempt)
        #expect(!other.busy && other.problem == nil)
    }

    @Test func fixedProbesUseThePoseAndPinsFromTheExportingWindow() async throws {
        let studio = AppModel()
        studio.startDemo(.probes)
        studio.seek(0.123456)
        guard case let .export(selection) = StudioSheet.exporting(studio) else {
            Issue.record("Expected an export sheet")
            return
        }
        studio.clearProbes()
        studio.startDemo(.blind)
        let frozen = try #require(selection.fixedCells)
        #expect(frozen.time == 0.123456)
        #expect(frozen.a == SIMD3<Float>(0.8, 0, 0))
        #expect(frozen.b == SIMD3<Float>(0, 0.8, 0))
        let files = StudioFiles()
        files.saveVolume(selection.replay, probes: frozen)
        try await files.requireFinishedPreparation()
        #expect(files.exporting && files.type == .zip)
        let data = try #require(files.document?.data)
        let expected = try await FieldArchive.encode(selection.replay, probes: frozen)
        #expect(data == expected)
    }

    @Test func fixedCellsUseAnInstantReproducibleFromTheDisplayedTime() throws {
        let studio = AppModel()
        studio.startDemo(.delay)
        // A sits on opposite sides of a voxel face at these two instants.
        studio.seek(1.942592314313531)
        studio.toggleSection()
        studio.placeExampleProbes()
        guard case let .export(selection) = StudioSheet.exporting(studio) else {
            Issue.record("Expected an export sheet")
            return
        }
        let frozen = try #require(selection.fixedCells)
        let text = ReplayTime.text(selection.frame.time)
        #expect(frozen.time == 1.942592)
        #expect(ReplayTime.parse(text, duration: selection.replay.duration) == frozen.time)
    }

    @Test func onlyTrackedPinnedInstantsOfferFixedCells() throws {
        let studio = AppModel()
        studio.startDemo(.blind)
        studio.seek(1.5)
        studio.toggleSection()
        guard case let .export(empty) = StudioSheet.exporting(studio) else {
            Issue.record("Expected an export sheet")
            return
        }
        #expect(empty.fixedCells == nil)
        studio.pin(FieldProbe([0.8, 0, 0]))
        guard case let .export(single) = StudioSheet.exporting(studio) else {
            Issue.record("Expected one probe")
            return
        }
        #expect(single.fixedCells?.a == SIMD3<Float>(0.8, 0, 0))
        #expect(single.fixedCells?.b == nil)
        studio.seek(2.5)
        guard case let .export(gap) = StudioSheet.exporting(studio) else {
            Issue.record("Expected a sheet during tracking loss")
            return
        }
        #expect(gap.frame.state.trackingState == .temporarilyLost)
        #expect(gap.probes.count == 1)
        #expect(gap.fixedCells == nil)
    }

    @Test func cancellingAnArchiveCannotClearTheNewExport() async throws {
        let studio = AppModel()
        let files = studio.files
        files.saveVolume(studio.replay)
        files.cancel()
        files.saveVolume(studio.replay)
        files.open(URL(fileURLWithPath: "/nonexistent/unused.json"), in: studio)
        #expect(files.problem != nil)
        try await files.requireFinishedPreparation()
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
        #expect(files.savePhotoData(data))
        #expect(!files.savePhotoData(Data([5, 3, 8])))
        files.saveTake(model.replay)
        #expect(files.exporting && files.type == .heic)
        #expect(files.document?.data == data)
        files.discardExport()
        files.savePhoto(model.replay, at: 4.4)
        try await files.requireFinishedPreparation()
        #expect(files.problem == SpatialPhoto.Problem.pose.localizedDescription)
        #expect(files.document == nil && !files.busy)
    }
}
