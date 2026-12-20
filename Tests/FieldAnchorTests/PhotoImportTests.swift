import CoreGraphics
import Foundation
import Testing
@testable import FieldAnchor

@Suite("Read-only spatial photo imports", .serialized)
@MainActor struct PhotoImportTests {
    private func temporaryFile(_ ext: String) -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).appendingPathExtension(ext)
    }

    private func waitForImport(_ files: StudioFiles) async throws {
        let deadline = ContinuousClock.now + .seconds(10)
        while files.activity != nil {
            try #require(ContinuousClock.now < deadline, "Photo import timed out")
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    @Test(.enabled(if: SpatialPhoto.isSupported, "Image I/O needs a HEIC encoder"))
    func reopeningInspectsTheSavedBytesWithoutChangingTheReplay() async throws {
        let studio = AppModel()
        let files = studio.files
        let url = temporaryFile("HEIC")
        defer { try? FileManager.default.removeItem(at: url) }
        let data = try await SpatialPhoto.encode(studio.replay, at: 1.625, width: 640)
        let expected = try await StereoInspection.analyze(data)
        try data.write(to: url)

        // Open a different scene first. Re-rendering the current selection
        // would yield the wrong pair and could also reset the camera or pins.
        studio.startDemo(.probes)
        studio.apply(StabilizerPreset.smooth.parameters)
        studio.seek(0.123456)
        studio.camera.zoom = 1.5
        let id = studio.takeID, camera = studio.camera, pins = studio.options.probes
        try #require(pins.count == 2)
        files.open(url, in: studio)
        try await waitForImport(files)
        guard case let .importedPhoto(photo) = files.sheet else {
            Issue.record("Expected a photo inspector")
            return
        }
        #expect(files.problem == nil && !files.canOpen)
        #expect(files.document == nil && !files.exporting)
        #expect(studio.takeID == id && studio.frame.time == 0.123456 && !studio.playing)
        #expect(studio.preset == .smooth && studio.camera == camera && studio.options.probes == pins)
        #expect(try Data(contentsOf: url) == data)
        try Data([0]).write(to: url, options: .atomic)
        #expect(photo.data == data)
        #expect(photo.inspection.left.width == 640 && photo.inspection.right.height == 360)
        #expect(photo.inspection.matches == expected.matches)
        #expect(photo.inspection.coverage.unmatched == expected.coverage.unmatched)

        // Dismissal must not undo a different window's selection.
        studio.startDemo(.delay)
        files.sheet = nil
        files.sheetDismissed()
        #expect(files.canOpen && files.document == nil && !files.exporting)
        #expect(studio.scenario == .delayedSlide && studio.frame.time == 4.5)
    }

    @Test(.enabled(if: SpatialPhoto.isSupported, "Image I/O needs a HEIC encoder"))
    func photoAndTakeInDifferentWindowsCanFinishIndependently() async throws {
        let photos = StudioFiles(), takes = StudioFiles(), studio = AppModel()
        let heic = temporaryFile("heic"), json = temporaryFile("json")
        defer {
            try? FileManager.default.removeItem(at: heic)
            try? FileManager.default.removeItem(at: json)
        }
        // This fade can lack matches. It still has a valid stereo image.
        let data = try await SpatialPhoto.encode(studio.replay, at: 2.5, width: 640)
        try data.write(to: heic)
        let take = try TrackingScenario.phoneLift.makeTake()
        try take.encode().write(to: json)
        takes.open(json, in: studio)
        photos.open(heic, in: studio)
        #expect(takes.busy && photos.busy)
        try await waitForImport(takes)
        try await waitForImport(photos)
        #expect(takes.problem == nil && studio.replay.take == take)
        guard case let .importedPhoto(photo) = photos.sheet else {
            Issue.record("The take displaced an independent photo")
            return
        }
        #expect(photo.data == data && photos.problem == nil)
        photos.closeWindow()
        #expect(photos.sheet == nil && photos.canOpen && studio.replay.take == take)
    }

    @Test(.enabled(if: SpatialPhoto.isSupported, "Image I/O needs a HEIC encoder"))
    func validPhotoBytesDoNotOverrideTheFileTypeOrSizeLimit() async throws {
        let studio = AppModel()
        let data = try await SpatialPhoto.encode(studio.replay, at: 1.625, width: 640)
        let id = studio.takeID
        for ext in ["jpg", "heic"] {
            let url = temporaryFile(ext)
            defer { try? FileManager.default.removeItem(at: url) }
            try data.write(to: url)
            if ext == "heic" {
                // A sparse tail puts a real photo just over the read limit.
                let handle = try FileHandle(forWritingTo: url)
                defer { try? handle.close() }
                try handle.truncate(atOffset: 16 * 1_024 * 1_024 + 1)
            }
            let files = StudioFiles()
            files.open(url, in: studio)
            try await waitForImport(files)
            #expect(files.sheet == nil && files.problem != nil && !files.busy)
            #expect(studio.takeID == id && files.document == nil)
        }
    }

    @Test func failedAndCancelledReadsLeavePlaybackAlone() async throws {
        let studio = AppModel(), files = studio.files
        let url = temporaryFile("heic")
        defer { try? FileManager.default.removeItem(at: url) }
        try studio.replay.take.encode().write(to: url)
        let id = studio.takeID
        studio.play()
        defer { studio.pause() }
        files.open(url, in: studio)
        files.cancel()
        #expect(files.canOpen)
        files.open(url, in: studio)
        files.closeWindow()
        await Task.yield()
        #expect(files.canOpen && files.sheet == nil && files.problem == nil)
        #expect(studio.playing && studio.takeID == id)

        files.open(url, in: studio)
        try await waitForImport(files)
        #expect(files.problem != nil && files.sheet == nil && !files.busy)
        #expect(files.document == nil && studio.playing && studio.takeID == id)
    }

    @Test func fileOpenCannotReplaceAModalOrPendingSaveInItsWindow() {
        let studio = AppModel(), files = studio.files
        let url = temporaryFile("heic")
        files.sheet = .help
        files.open(url, in: studio)
        guard case .help = files.sheet else { Issue.record("Help was replaced"); return }
        #expect(files.activity == nil)
        files.sheet = nil
        files.presentingSheet = true
        files.open(url, in: studio)
        #expect(files.activity == nil)
        files.sheetDismissed()
        let pending = Data([1, 2, 3])
        files.savePhotoData(pending)
        files.open(url, in: studio)
        #expect(files.document?.data == pending && files.exporting && files.activity == nil)
        files.closeWindow()
    }
}
