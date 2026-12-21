import Foundation
import SwiftUI
import UniformTypeIdentifiers

/// Each presentation keeps a read-only snapshot. PreparedReplay shares its
/// immutable arrays with the active take until the studio changes sources.
struct ExportSelection {
    let title: String
    let source: String
    let replay: PreparedReplay
    let frame: ReplayFrame
    let inspectPhoto: Bool
    let probes: [FieldProbe]

    #if os(macOS)
    var fixedCells: FieldArchive.ProbeSelection? {
        guard frame.state.trackingState == .tracked, let first = probes.first else { return nil }
        return .init(time: frame.time, a: first.local, b: probes.dropFirst().first?.local)
    }
    #endif
}

/// A read-only inspector owns a finite snapshot. Never reload the path for
/// spatial presentation or offer to redistribute an imported file's metadata.
struct ImportedPhoto: Sendable {
    let data: Data
    let inspection: StereoInspection

    nonisolated static func open(_ file: ScopedFile) async throws -> Self {
        let data = try file.snapshot(limit: SpatialPhoto.maximumFileBytes)
        return Self(data: data, inspection: try await StereoInspection.analyze(data, allowCalibrated: true))
    }
}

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

/// Windows share a replay, but each owns its read-only media inspector.
/// An unidentified MOV defers publication of an earlier take until the MOV
/// resolves. Only a confirmed newer take may supersede the older intent.
/// At most one prepared result can wait. Confirmation cancels all older
/// work before that window starts constructing its replay.
@MainActor
final class TakeOpenings {
    private struct Intent {
        weak var files: StudioFiles?
        var publish: (() -> Void)?
    }
    private var intents: [Intent] = []

    func begin(in files: StudioFiles, identifyingMovie: Bool) {
        if !identifyingMovie { cancelAll() }
        intents.append(Intent(files: files))
    }

    func confirmTake(in files: StudioFiles) {
        guard let i = intents.firstIndex(where: { $0.files === files }) else { return }
        cancelFirst(i)
    }

    func publish(in files: StudioFiles, _ action: @escaping () -> Void) {
        guard let i = intents.firstIndex(where: { $0.files === files }) else { return }
        if i == intents.count - 1 { action() }
        else { intents[i].publish = action }
    }

    func finish(in files: StudioFiles, replacing: Bool = false) {
        guard let i = intents.firstIndex(where: { $0.files === files }) else { return }
        intents.remove(at: i)
        // A replacement from this window will append its own intent in
        // the same main-actor turn. Do not publish between those actions.
        guard !replacing, let last = intents.indices.last, let publish = intents[last].publish else { return }
        intents[last].publish = nil
        publish()
    }

    func cancelAll() { cancelFirst(intents.count) }

    // A recording review belongs to the current input session. A provider
    // restart should leave other windows' independent file reads alone.
    func cancelReview() {
        intents.first(where: { $0.files?.reviewingRecording == true })?.files?.cancel()
    }

    private func cancelFirst(_ count: Int) {
        // Remove slots before cancellation can re-enter finish(in:).
        let earlier = intents.prefix(count).compactMap(\.files)
        intents.removeFirst(count)
        for files in earlier { files.cancel() }
    }
}

/// Own the lifetime of each file operation independently of the playing scene.
@MainActor @Observable
final class StudioFiles {
    private(set) var importing = false
    private(set) var importAttempt: UUID?
    var exporting = false
    private(set) var saveAttempt: UUID?
    private(set) var saveFailure: String?
    private(set) var document: StudioDocument?
    private(set) var name = "FieldAnchor"
    private(set) var type: UTType = .json
    private(set) var progress: Double?
    private(set) var activity: String?
    var problem: String?
    @ObservationIgnored private var job: Task<Void, Never>?
    @ObservationIgnored private var preparingExport = false
    enum LabMedia { case movie, photo, inputs }

    private struct GuideRequest {
        weak var studio: AppModel?
        let media: LabMedia
    }
    @ObservationIgnored private var guideRequest: GuideRequest?

    /// The visionOS target and optional desktop demo include the test movie.
    /// Open still validates its contents like any other external clip.
    static let labURL: URL? = {
        guard #available(macOS 26, visionOS 26, *) else { return nil }
        return Bundle.main.url(forResource: "Solar-Lunar", withExtension: "mov")
    }()
    static let labPhotoURL = Bundle.main.url(forResource: "Solar-Lunar-121", withExtension: "heic")
    static let inputExampleURL: URL? = {
        guard #available(macOS 26, visionOS 26, *) else { return nil }
        return Bundle.main.url(forResource: "Slide-60", withExtension: "mov")
    }()
    let inputDemoURL: URL?
    let timingDemoURL: URL?
    let photoDemoURL: URL?
    @ObservationIgnored private weak var openingStudio: AppModel?
    @ObservationIgnored fileprivate var reviewingRecording = false
    var busy: Bool { activity != nil || importAttempt != nil || exporting || document != nil }

    // A menu command can reach the window even while another sheet owns
    // presentation. Latching the importer then leaves it stuck at true.
    var sheet: StudioSheet?
    var presentingSheet = false
    var canOpen: Bool { sheet == nil && !presentingSheet && !busy && problem == nil }

    init(timingDemoURL: URL? = StudioFiles.labURL, photoDemoURL: URL? = StudioFiles.labPhotoURL,
         inputDemoURL: URL? = StudioFiles.inputExampleURL) {
        self.inputDemoURL = inputDemoURL
        self.timingDemoURL = timingDemoURL
        self.photoDemoURL = photoDemoURL
    }

    /// Acknowledge only the messages displayed when the button was pressed.
    struct Notice {
        let issue: String?
        let problem: String?
        var message: String { [issue, problem].compactMap { $0 }.joined(separator: "\n\n") }
    }

    func notice(in studio: AppModel) -> Notice? {
        guard !busy, sheet == nil, !presentingSheet, studio.issue != nil || problem != nil else { return nil }
        return Notice(issue: studio.issue, problem: problem)
    }

    func dismiss(_ notice: Notice, in studio: AppModel) {
        if studio.issue == notice.issue { studio.issue = nil }
        if problem == notice.problem { problem = nil }
    }

    func inspectPoseTiming(in studio: AppModel) {
        guard canOpen, studio.issue == nil, studio.isReplay, !studio.retuning else { return }
        studio.pause()
        let timeline = PoseTimeline(title: studio.title, replay: studio.replay, time: studio.frame.time)
        sheet = .poseTiming(timeline)
    }

    func openDemo(_ example: StudioDemo, in studio: AppModel) {
        guard canOpen, !studio.live.recordingActive, studio.issue == nil else { return }
        studio.startDemo(example)
        if example == .stereo {
            sheet = .exporting(studio, inspectPhoto: true)
        }
    }

    func requestLab(_ media: LabMedia, in studio: AppModel) {
        // Keep the saved HEIC on the photo route even if the bundle is
        // misconfigured. No bundled shortcut may install a take.
        let source = switch media {
        case .photo: photoDemoURL
        case .movie: timingDemoURL
        case .inputs: inputDemoURL
        }
        guard let url = source, url.pathExtension.lowercased() == (media == .photo ? "heic" : "mov"),
              !studio.live.recordingActive, studio.issue == nil else { return }
        if case .help = sheet {
            // The guide dismisses first. Never compete with the sheet being
            // dismissed or leave a latent request when this window closes.
            guideRequest = GuideRequest(studio: studio, media: media)
        } else if canOpen {
            if media == .inputs {
                inspectLocally("Opening motion example") {
                    .motionInputs(try await FrameInputExample.open(ScopedFile(url)))
                }
            } else {
                open(url, in: studio)
            }
        }
    }

    func requestOpen() {
        guard canOpen else { return }
        importAttempt = UUID()
        importing = true
    }

    // SwiftUI sets isPresented to false before delivering the result. Keep
    // ownership until completion or cancellation, even across window reuse.
    func importPanel(for attempt: UUID?) -> Binding<Bool> {
        Binding(get: { self.importing && self.importAttempt == attempt },
                set: { if let attempt, self.importAttempt == attempt { self.importing = $0 } })
    }

    func finishImport(_ result: Result<[URL], Error>, attempt: UUID?, in studio: AppModel) {
        guard let attempt, attempt == importAttempt else { return }
        importAttempt = nil
        importing = false
        switch result {
        case .success(let urls):
            if let url = urls.first { open(url, in: studio) }
        case .failure(let error):
            if !(error is CancellationError), (error as? CocoaError)?.code != .userCancelled {
                problem = error.localizedDescription
            }
        }
    }

    func sheetDismissed() {
        presentingSheet = false
        presentExport()
        if let pending = guideRequest {
            guideRequest = nil
            if canOpen, let studio = pending.studio { requestLab(pending.media, in: studio) }
        }
    }

    func closeWindow() {
        guideRequest = nil
        cancel()
        discardExport()
        importAttempt = nil
        importing = false
        sheet = nil
        presentingSheet = false
        problem = nil
    }

    func cancel() {
        job?.cancel()
        finishJob()
    }

    /// Join just this window's current worker. Publication can still be
    /// deferred while another window is identifying a newer MOV.
    func waitForCurrentPreparation() async { await job?.value }

    private func finishJob(replacing: Bool = false) {
        openingStudio?.openings.finish(in: self, replacing: replacing)
        openingStudio = nil
        job = nil
        preparingExport = false
        reviewingRecording = false
        activity = nil
        progress = nil
    }

    func open(_ url: URL, in studio: AppModel) {
        guard !studio.live.recordingActive else {
            problem = "Stop recording before opening a different take."
            return
        }
        // Finder can deliver a URL even while this window owns a modal.
        // Keep its pending selection and any synchronous photo save intact.
        guard sheet == nil, !presentingSheet, importAttempt == nil else {
            problem = "Close the current dialog, then open the file again."
            return
        }
        guard !preparingExport, !exporting, document == nil else {
            problem = "Finish or cancel the export before opening another file."
            return
        }
        let ext = url.pathExtension.lowercased()
        guard url.isLocalStudioFile, ["mov", "json", "heic"].contains(ext) else {
            problem = "Choose a local FieldAnchor JSON take, MOV movie or stereo HEIC."
            return
        }
        // Only the exact bundled URL is known to be read-only before probing.
        // A different MOV with the same filename still needs normal arbitration.
        let timingDemo = ext == "mov" && url == timingDemoURL
        job?.cancel()
        finishJob(replacing: ext != "heic" && !timingDemo && openingStudio === studio)
        problem = nil
        let file = ScopedFile(url)
        if ext == "heic" {
            inspectLocally("Opening stereo photo") { .importedPhoto(try await ImportedPhoto.open(file)) }
            return
        }
        openTake(.file(file), in: studio, timingDemo: timingDemo)
    }

    /// A menu can outlive the take it displayed. Validate both before
    /// displacing another window's request and again when the replay is ready.
    func reviewRecording(_ take: SpatialTake, in studio: AppModel) {
        guard canOpen, studio.issue == nil, studio.canReview(take) else { return }
        openTake(.recording(take), in: studio)
    }

    private enum Input: Sendable {
        case file(ScopedFile)
        case recording(SpatialTake)
    }

    private func openTake(_ input: Input, in studio: AppModel, timingDemo: Bool = false) {
        let movie: ScopedFile?
        let title: String
        switch input {
        case let .file(file):
            movie = file.movieAsset == nil ? nil : file
            title = file.url.deletingPathExtension().lastPathComponent
            activity = timingDemo ? "Reading spatial video timestamps" : "Opening take"
        case .recording:
            movie = nil
            title = "Last recording"
            reviewingRecording = true
            activity = "Preparing recording"
        }
        if !timingDemo {
            studio.openings.begin(in: self, identifyingMovie: movie != nil)
            openingStudio = studio
        }
        // Only install pauses the current take. A failed or superseded read
        // must not change another window's transport or undo a later pause.
        job = Task { [weak self, weak studio] in
            guard let self else { return }
            do {
                try Task.checkCancellation()
                if #available(macOS 26, visionOS 26, *), let file = movie,
                   try await ExternalStereoMovie.recognizes(file) {
                    // The candidate has no take markers. Release ownership of
                    // the shared replay while indexing this window's media.
                    try Task.checkCancellation()
                    self.openingStudio?.openings.finish(in: self)
                    self.openingStudio = nil
                    self.activity = "Reading spatial video timestamps"
                    let clip = try await ExternalStereoMovie.open(file, policy: .available)
                    try Task.checkCancellation()
                    self.finishJob()
                    if self.canOpen {
                        self.sheet = .externalVideo(clip, startAtPeak: timingDemo)
                    }
                    return
                }
                try Task.checkCancellation()
                // Never fall through to the take reader for a substituted demo.
                guard !timingDemo else { throw ExternalStereoMovie.Problem.reserved }
                studio?.openings.confirmTake(in: self)
                let (replay, analysis, framing, format) = try await Self.prepare(input)
                try Task.checkCancellation()
                guard let studio else { self.finishJob(); return }
                studio.openings.publish(in: self) { [weak self, weak studio] in
                    guard let self else { return }
                    self.finishJob()
                    guard let studio else { return }
                    if case let .recording(take) = input, !studio.canReview(take) { return }
                    studio.install(replay, name: title, file: movie, format: format ?? .standard,
                                   analysis: analysis, framing: framing)
                }
            } catch {
                // A cancelled job may share this owner with a newer request.
                guard !Task.isCancelled else { return }
                self.finishJob()
                if !(error is CancellationError) { self.problem = error.localizedDescription }
            }
        }
    }

    /// Saved inspections belong to their own window. They cannot pause
    /// the shared player or supersede another window's pending take.
    private func inspectLocally(_ title: String, load: @escaping @MainActor () async throws -> StudioSheet) {
        activity = title
        job = Task { [weak self] in
            do {
                let result = try await load()
                try Task.checkCancellation()
                guard let self else { return }
                self.finishJob()
                guard self.canOpen else { return }
                self.sheet = result
            } catch {
                guard !Task.isCancelled, let self else { return }
                self.finishJob()
                if !(error is CancellationError) { self.problem = error.localizedDescription }
            }
        }
    }

    #if compiler(>=6.2)
    @concurrent
    #endif
    nonisolated private static func prepare(_ input: Input) async throws
        -> (PreparedReplay, ReplayAnalysis, ReplayFraming, TakeMovie.Format?) {
        try Task.checkCancellation()
        let interval = FieldTrace.begin("Prepare replay")
        defer { interval?.end() }
        let take: SpatialTake
        var format: TakeMovie.Format?
        switch input {
        case let .recording(recorded):
            take = recorded
        case let .file(file):
            if let asset = file.movieAsset {
                _ = try await file.originalMovieStamp()
                let checked = try await TakeMovie.inspect(asset: asset)
                take = checked.take
                format = checked.format
            } else { take = try await file.take() }
        }
        try Task.checkCancellation()
        let replay = PreparedReplay(take)
        try Task.checkCancellation()
        let analysis = ReplayAnalysis(replay)
        try Task.checkCancellation()
        return (replay, analysis, ReplayFraming(replay), format)
    }

    private func save(_ data: Data, type: UTType, name: String) {
        self.name = name
        self.type = type
        document = StudioDocument(data)
        // The HEIC inspector can hand off its finished bytes synchronously.
        // Let the owning sheet finish dismissing before opening a save panel.
        presentExport()
    }

    private func presentExport() {
        guard document != nil, !presentingSheet, saveAttempt == nil, saveFailure == nil else { return }
        saveAttempt = UUID()
        exporting = true
    }

    func retryExport() {
        guard saveFailure != nil else { return }
        saveFailure = nil
        presentExport()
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

    @discardableResult func savePhotoData(_ data: Data) -> Bool {
        guard !busy else { return false }
        save(data, type: .heic, name: "FieldAnchor-Photo")
        return true
    }

    #if os(macOS)
    func saveVolume(_ replay: PreparedReplay, probes: FieldArchive.ProbeSelection? = nil) {
        let name = probes == nil ? "FieldAnchor-Volume" : "FieldAnchor-Probes"
        export(type: .zip, name: name) {
            try await FieldArchive.encode(replay, probes: probes)
        }
    }
    #endif

    private func export(type: UTType, name: String, data: @escaping @Sendable () async throws -> Data) {
        guard !busy else { return }
        preparingExport = true
        problem = nil
        activity = "Preparing export"
        job = Task { [weak self] in
            guard let self else { return }
            do {
                let bytes = try await Self.serialize(data)
                try Task.checkCancellation()
                self.save(bytes, type: type, name: name)
            } catch {
                if !Task.isCancelled && !(error is CancellationError) { self.problem = error.localizedDescription }
            }
            if !Task.isCancelled { self.finishJob() }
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
        problem = nil
        activity = "Rendering \(format.name.lowercased())"
        progress = 0
        job = Task { [weak self] in
            guard let self else { return }
            let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".mov")
            defer { try? FileManager.default.removeItem(at: url) }
            do {
                let interval = FieldTrace.begin("Export movie")
                defer { interval?.end() }
                try await TakeMovie(replay, format: format).write(to: url) { [weak self] fraction in
                    guard !Task.isCancelled else { return }
                    await self?.updateProgress(fraction)
                }
                try Task.checkCancellation()
                let data = try await Self.serialize { try Data(contentsOf: url, options: .mappedIfSafe) }
                try Task.checkCancellation()
                self.save(data, type: .quickTimeMovie, name: format == .spatial ? "FieldAnchor-Spatial" : "FieldAnchor")
            } catch {
                if !Task.isCancelled && !(error is CancellationError) { self.problem = error.localizedDescription }
            }
            if !Task.isCancelled { self.finishJob() }
        }
    }

    private func updateProgress(_ value: Double) {
        if !Task.isCancelled { progress = value }
    }

    func discardExport() {
        document = nil
        saveAttempt = nil
        saveFailure = nil
        exporting = false
    }

    func finish(_ result: Result<URL, Error>, attempt: UUID?) {
        // A late cancellation after window teardown or a retry belongs only
        // to its original panel. Keep the frozen bytes on actual write errors.
        guard let attempt, attempt == saveAttempt else { return }
        guard case .failure(let error) = result, !(error is CancellationError),
              (error as? CocoaError)?.code != .userCancelled else {
            discardExport()
            return
        }
        saveAttempt = nil
        exporting = false
        saveFailure = error.localizedDescription
    }
}
