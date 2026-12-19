import Foundation
import SwiftUI
import UniformTypeIdentifiers

struct StudioDocument: FileDocument {
    static let readableContentTypes: [UTType] = [.json, .commaSeparatedText, .quickTimeMovie, .heic, .zip]
    let data: Data
    init(_ data: Data) { self.data = data }
    init(configuration: ReadConfiguration) throws {
        guard let data = configuration.file.regularFileContents else { throw MovieProblem.unsupported }
        self.data = data
    }
    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: data)
    }
}

/// Own the lifetime of each file operation independently of the playing scene.
@MainActor @Observable
final class StudioFiles {
    var importing = false
    var exporting = false
    private(set) var document: StudioDocument?
    private(set) var name = "FieldAnchor"
    private(set) var type: UTType = .json
    private(set) var progress: Double?
    private(set) var activity: String?
    var problem: String?
    @ObservationIgnored private var job: Task<Void, Never>?
    @ObservationIgnored private var preparingExport = false
    var busy: Bool { activity != nil || importing || exporting || document != nil }

    func cancel() {
        job?.cancel()
        job = nil
        preparingExport = false
        activity = nil
        progress = nil
    }

    func open(_ url: URL, in studio: AppModel) {
        guard !studio.live.recordingActive else {
            problem = "Stop recording before opening a different take."
            return
        }
        guard !preparingExport && document == nil else {
            problem = "Finish or cancel the export before opening another file."
            return
        }
        cancel()
        activity = "Opening take"
        studio.pause()
        let file = ScopedFile(url)
        job = Task { [weak self, weak studio] in
            guard let self else { return }
            do {
                let (replay, analysis, format) = try await Self.prepare(file)
                try Task.checkCancellation()
                studio?.install(replay, name: url.deletingPathExtension().lastPathComponent,
                                file: format == nil ? nil : file, format: format ?? .standard, analysis: analysis)
            } catch is CancellationError { return }
            catch { if !Task.isCancelled { self.problem = error.localizedDescription } }
            if !Task.isCancelled { self.activity = nil }
        }
    }

    nonisolated private static func prepare(_ file: ScopedFile) async throws -> (PreparedReplay, ReplayAnalysis, TakeMovie.Format?) {
        let take: SpatialTake
        var format: TakeMovie.Format?
        if file.url.pathExtension.lowercased() == "mov" {
            let checked = try await TakeMovie.inspect(file.url)
            take = checked.take
            format = checked.format
        } else { take = try await file.take() }
        let replay = PreparedReplay(take)
        try Task.checkCancellation()
        return (replay, ReplayAnalysis(replay), format)
    }

    private func save(_ data: Data, type: UTType, name: String) {
        preparingExport = false
        self.name = name
        self.type = type
        document = StudioDocument(data)
        exporting = true
    }

    func saveTake(_ replay: PreparedReplay) {
        export(type: .json, name: "FieldAnchor-Take") {
            try replay.take.withParameters(replay.parameters).encode()
        }
    }

    func saveEvents(_ replay: PreparedReplay) {
        export(type: .commaSeparatedText, name: "FieldAnchor-Events") {
            Data(ReplayAnalysis.csv(replay).utf8)
        }
    }

    func saveEvaluation(_ rows: [ValidationResult]) {
        export(type: .commaSeparatedText, name: "FieldAnchor-Evaluation") {
            Data(ValidationResult.csv(rows).utf8)
        }
    }

    func savePhoto(_ replay: PreparedReplay, at time: Double) {
        export(type: .heic, name: "FieldAnchor-Photo") {
            try await SpatialPhoto.encode(replay, at: time)
        }
    }

    func savePhotoData(_ data: Data) {
        guard !busy else { return }
        save(data, type: .heic, name: "FieldAnchor-Photo")
    }

    #if os(macOS)
    func saveVolume(_ replay: PreparedReplay) {
        export(type: .zip, name: "FieldAnchor-Volume") {
            try await FieldArchive.encode(replay)
        }
    }
    #endif

    private func export(type: UTType, name: String, data: @escaping @Sendable () async throws -> Data) {
        guard !busy else { return }
        preparingExport = true
        activity = "Preparing export"
        job = Task { [weak self] in
            guard let self else { return }
            do {
                let bytes = try await Self.serialize(data)
                try Task.checkCancellation()
                self.save(bytes, type: type, name: name)
            } catch is CancellationError { return }
            catch { if !Task.isCancelled { self.problem = error.localizedDescription } }
            if !Task.isCancelled {
                self.activity = nil
                self.preparingExport = false
            }
        }
    }

    nonisolated private static func serialize(_ body: @Sendable () async throws -> Data) async throws -> Data {
        try Task.checkCancellation()
        return try await body()
    }

    @available(macOS 26.0, visionOS 26.0, *)
    func movie(_ replay: PreparedReplay, format: TakeMovie.Format) {
        guard !busy else { return }
        preparingExport = true
        activity = "Rendering \(format.name.lowercased())"
        progress = 0
        job = Task { [weak self] in
            guard let self else { return }
            let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".mov")
            defer { try? FileManager.default.removeItem(at: url) }
            do {
                try await TakeMovie(replay, format: format).write(to: url) { [weak self] fraction in
                    guard !Task.isCancelled else { return }
                    await self?.updateProgress(fraction)
                }
                try Task.checkCancellation()
                let data = try await Self.serialize { try Data(contentsOf: url, options: .mappedIfSafe) }
                try Task.checkCancellation()
                self.save(data, type: .quickTimeMovie, name: format == .spatial ? "FieldAnchor-Spatial" : "FieldAnchor")
            } catch is CancellationError { return }
            catch { if !Task.isCancelled { self.problem = error.localizedDescription } }
            if !Task.isCancelled {
                self.activity = nil
                self.progress = nil
                self.preparingExport = false
            }
        }
    }

    private func updateProgress(_ value: Double) {
        if !Task.isCancelled { progress = value }
    }

    func discardExport() {
        document = nil
        exporting = false
    }

    func finish(_ result: Result<URL, Error>) {
        discardExport()
        if case .failure(let error) = result, (error as NSError).code != NSUserCancelledError {
            problem = error.localizedDescription
        }
    }
}
