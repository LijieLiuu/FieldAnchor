import SwiftUI
#if os(visionOS)
import ImageIO
import RealityKit
#endif

/// Snapshot the selection once. A second window may continue scrubbing while
/// the encoder runs, but Save must always write the exact pair on screen.
enum StereoSource {
    case photo(replay: PreparedReplay, time: Double)
    case movie(StereoMovieFrame)
    case imported(ImportedPhoto)
    case external(ExternalStereoMovie)
}

/// A full pair can satisfy a timing request. A single picture must never
/// be promoted to a matched pair, even when the selected PTS is unchanged.
struct StereoReadRequest: Sendable, Equatable {
    let index: Int
    let needsPair: Bool
    var attempt = 0

    func canReuse(index loaded: Int?, hasPair: Bool, hasPicture: Bool) -> Bool {
        loaded == index && (hasPair || (!needsPair && hasPicture))
    }
}

/// A transient reader or Files error can recover on the original grant.
/// Never use a retry to reclassify a file or bypass a changed-file warning.
struct StereoReadIssue: View {
    let error: Error
    let retryLabel: String
    let retry: () -> Void

    static func canRetry(_ error: Error) -> Bool {
        if let issue = error as? ExternalStereoMovie.Problem {
            return issue == .frame || issue == .baseFrame
        }
        if let issue = error as? StereoMovieFrame.Problem {
            return issue == .frame || issue == .picture
        }
        return !(error is MovieProblem)
    }

    var body: some View {
        VStack(spacing: 10) {
            Text(error.localizedDescription)
                .font(StudioTheme.small).foregroundStyle(StudioTheme.amber)
                .multilineTextAlignment(.center).lineLimit(3)
            if Self.canRetry(error) {
                Button(action: retry) { Label("Retry", systemImage: "arrow.clockwise") }
                    .buttonStyle(StudioButton(compact: true))
                    .accessibilityLabel(Text(retryLabel))
                    .accessibilityHint("Read this picture again without moving the playhead.")
            }
        }
    }
}

struct StereoView: View {
    let frame: StereoSource
    let back: () -> Void
    var save: ((Data) -> Bool)?
    var timeline: (() -> Void)?
    var hasTimeline = false
    var openedAt: Double?
    var openAtPeak = false

    private enum Mode: String {
        case matches = "Matches", coverage = "Coverage", left = "Left", right = "Right", timing = "Timing"
        #if os(visionOS)
        case spatial = "Spatial"
        #endif
    }

    @State private var data: Data?
    @State private var stereo: StereoInspection?
    @State private var loadedStill: StereoStill?
    @State private var reviewingPhoto = false
    @State private var handoffBusy = false
    @State private var explainProfile = false
    @State private var timingImage: CGImage?
    @State private var dialMode = StereoTimingView.DialMode.chart
    @State private var failure: (request: StereoReadRequest, error: Error)?
    @State private var readAttempt = 0
    @State private var mode = Mode.matches
    @State private var selected = 0
    @State private var index = 0
    @State private var resultIndex: Int?
    @State private var dragging = false
    @State private var gate = StereoDecodeGate()
    @State private var preview: NativeClipPreview?
    @State private var previewMessage: NativeClipPreview.Message?
    @State private var positioned = false
    @Environment(\.scenePhase) private var phase

    private var external: ExternalStereoMovie? {
        if case let .external(movie) = frame { return movie }
        return nil
    }

    private var request: StereoReadRequest? {
        guard let external else { return .init(index: index, needsPair: true) }
        guard preview == nil, !dragging, phase != .background else { return nil }
        return .init(index: index, needsPair: external.stereoEnabled && mode != .timing, attempt: readAttempt)
    }
    #if os(visionOS)
    @State private var status = "Preparing presentation"
    private let controlSpacing: CGFloat = 16
    #else
    private let controlSpacing: CGFloat = 6
    #endif

    private var currentStill: StereoStill? {
        guard let loadedStill, request?.needsPair == true, resultIndex == index,
              phase != .background, mode != .timing else { return nil }
        switch frame {
        case let .movie(selection): return loadedStill.belongs(to: selection) ? loadedStill : nil
        case let .external(movie): return loadedStill.belongs(to: movie, at: index) ? loadedStill : nil
        case .imported, .photo: return nil
        }
    }

    var body: some View {
        Group {
            if reviewingPhoto, let currentStill, let save {
                StereoStillView(still: currentStill, gate: gate, back: { reviewingPhoto = false }, save: save)
            } else {
                inspector
            }
        }
        .onChange(of: phase) { _, phase in
            if phase == .background { reviewingPhoto = false }
        }
    }

    private var inspector: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: controlSpacing) {
                switch frame {
                case let .photo(_, time):
                    Button { back() } label: { Label("Back", systemImage: "chevron.left") }
                        .keyboardShortcut(.cancelAction)
                    Spacer()
                    Text("Spatial photo").font(.title2.bold())
                    Text("\(ReplayTime.text(time)) s").font(StudioTheme.mono).foregroundStyle(StudioTheme.muted)
                    Spacer()
                    Button("Save HEIC") { if let data, let save { handoffBusy = !save(data) } }
                        .buttonStyle(StudioButton(prominent: true))
                        .disabled(data == nil || save == nil)
                case .imported:
                    Text("Saved stereo photo").font(.title2.bold())
                    Text("Read only").font(StudioTheme.small).foregroundStyle(StudioTheme.muted)
                    Spacer()
                    Button("Done", action: back).keyboardShortcut(.cancelAction)
                case let .external(movie):
                    Text("Spatial video").font(.title2.bold())
                    Text(movie.stereoEnabled ? "Read only" : "2D only")
                        .font(StudioTheme.small).foregroundStyle(StudioTheme.muted)
                    Spacer()
                    Text(String(format: "%.1f°  ·  %.1f mm", movie.horizontalFOVDegrees, movie.baselineMeters * 1_000))
                        .font(StudioTheme.mono).foregroundStyle(StudioTheme.cyan)
                        .accessibilityLabel(String(format: "Horizontal field of view %.1f degrees, camera baseline %.1f millimeters",
                                                   movie.horizontalFOVDegrees, movie.baselineMeters * 1_000))
                    if preview == nil {
                        let restart = index + 1 == movie.timestamps.count
                        Button {
                            previewMessage = nil
                            let start = restart ? 0 : index
                            preview = NativeClipPreview(movie, start: start)
                            stereo = nil
                            loadedStill = nil
                            timingImage = nil
                            resultIndex = nil
                        } label: {
                            Label(restart ? "Replay" : "Play", systemImage: restart ? "arrow.counterclockwise" : "play.fill")
                        }
                        .keyboardShortcut(.space, modifiers: [])
                        .disabled(dragging || phase == .background || (stereo == nil && timingImage == nil) || resultIndex != index)
                        .accessibilityHint(restart ? "Play from the first pair." : "Start a muted preview at this pair.")
                    }
                    Button("Done", action: back).keyboardShortcut(.cancelAction)
                case let .movie(selection):
                    let t = selection.timing
                    Text("Frame \(t.index + 1) of \(t.count)").font(.title2.bold())
                    Spacer()
                    VStack(alignment: .trailing, spacing: 3) {
                        Text(String(format: "Original   %.6f s", t.poseSampleTime))
                        Text(String(format: "Opened at   %.6f s", openedAt ?? t.playheadSeconds))
                            .foregroundStyle(StudioTheme.cyan)
                    }.font(StudioTheme.mono)
                    Spacer()
                    if let timeline {
                        Button(action: timeline) {
                            Label(hasTimeline ? "Timeline" : "Scan movie", systemImage: "waveform")
                        }
                        .disabled(stereo == nil && !hasTimeline)
                        .accessibilityHint("Review every original stereo pair without moving the playhead.")
                    }
                    Button("Done", action: back).keyboardShortcut(.cancelAction)
                }
            }
            if let external, preview == nil {
                StereoNativeTransport(movie: external, index: $index, dragging: $dragging)
                if external.stereoEnabled {
                    modes(width: external.width, height: external.height)
                } else {
                    Text("Stereo decoding unavailable  ·  Comparing one camera at two times")
                        .foregroundStyle(StudioTheme.amber)
                        .font(StudioTheme.small)
                }
            }
            if let preview {
                NativeClipPlayer(preview: preview) { sample, message in
                    guard self.preview === preview else { return }
                    index = sample
                    self.preview = nil
                    previewMessage = message
                }
                .id(ObjectIdentifier(preview))
            } else if let external, let timingImage, resultIndex == index, !external.stereoEnabled || mode == .timing {
                if request != nil {
                    StereoTimingView(clip: external, original: timingImage, gate: gate, index: $index, dialMode: $dialMode)
                        .id(index)
                }
            } else if let stereo, resultIndex == index {
                if external == nil {
                    modes(width: stereo.left.width, height: stereo.left.height)
                }
                if mode == .timing, let external {
                    if request != nil {
                        StereoTimingView(clip: external, original: stereo.left, gate: gate, index: $index, dialMode: $dialMode)
                            .id(index)
                    }
                } else {
                    presentation(stereo, data)
                        .frame(width: 640, height: external == nil ? 360 : 306)
                    if mode == .matches {
                        matches(stereo)
                    } else if mode == .coverage {
                        ScrollView {
                            coverage(stereo)
                        }.scrollBounceBehavior(.basedOnSize)
                    } else {
                        calibration(stereo)
                    }
                }
            } else {
                Spacer()
                Group {
                    if let failure, failure.request == request {
                        if external != nil {
                            StereoReadIssue(error: failure.error, retryLabel: "Retry selected video frame") {
                                readAttempt += 1
                            }
                        } else {
                            Text(failure.error.localizedDescription).foregroundStyle(StudioTheme.amber)
                        }
                    } else if dragging {
                        Text("Release to inspect this pair.").foregroundStyle(StudioTheme.muted)
                    } else {
                        if external?.stereoEnabled == false {
                            ProgressView("Reading the base view…")
                        } else if request?.needsPair == false {
                            ProgressView("Reading the left eye…")
                        } else {
                            ProgressView("Preparing both eyes for comparison…")
                        }
                    }
                }.frame(maxWidth: .infinity)
            }
            Spacer(minLength: 0)
        }
        .font(StudioTheme.body)
        .buttonStyle(StudioButton())
        .padding(.horizontal, 24).padding(.vertical, 20)
        #if os(visionOS)
        .frame(width: 688, height: 650)
        #else
        .frame(width: 688, height: 625)
        #endif
        .foregroundStyle(.white)
        .tint(StudioTheme.cyan)
        .background(StudioTheme.dark)
        .preferredColorScheme(.dark)
        .alert("An export is already in progress", isPresented: $handoffBusy) {
            Button("OK") { handoffBusy = false }
        }
        .alert("View only", isPresented: $explainProfile) {
            Button("OK") { explainProfile = false }
        } message: {
            Text("This camera needs calibration that Freeze cannot preserve. You can still inspect both original views.")
        }
        .alert(previewMessage?.title ?? "", isPresented: Binding(get: { previewMessage != nil },
                                                               set: { if !$0 { previewMessage = nil } })) {
            Button("OK") { previewMessage = nil }
        } message: { Text(previewMessage?.text ?? "") }
        .onAppear {
            guard let external, !positioned else { return }
            positioned = true
            #if os(visionOS) && targetEnvironment(simulator)
            let peak = openAtPeak || CommandLine.arguments.contains("--demo-timing")
            if openAtPeak {
                if CommandLine.arguments.contains("--read-pins") { dialMode = .pins }
                if CommandLine.arguments.contains("--read-rays") { dialMode = .rays }
            }
            #else
            let peak = openAtPeak
            #endif
            if peak {
                index = StereoCadence(times: external.timestamps).peakIndex
                mode = .timing
            }
        }
        .task(id: request) { [request] in
            guard !Task.isCancelled, let request, self.request == request,
                  !request.canReuse(index: resultIndex, hasPair: stereo != nil, hasPicture: timingImage != nil)
            else { return }
            stereo = nil
            loadedStill = nil
            timingImage = nil
            failure = nil
            do {
                var candidate: StereoStill?
                let pair: StereoInspection
                let source: Data?
                switch frame {
                case let .photo(replay, time):
                    let bytes = try await SpatialPhoto.encode(replay, at: time)
                    pair = try await StereoInspection.analyze(bytes)
                    source = bytes
                case let .imported(snapshot):
                    pair = snapshot.inspection
                    source = snapshot.data
                case let .external(movie):
                    guard #available(macOS 26, visionOS 26, *) else { throw ExternalStereoMovie.Problem.decoder }
                    if !request.needsPair {
                        let image = try await gate.run { try await movie.timingImage(request.index) }
                        try Task.checkCancellation()
                        guard self.request == request else { return }
                        timingImage = image
                        resultIndex = request.index
                        return
                    }
                    let still = try await gate.run { try await StereoStill(movie: movie, index: request.index) }
                    candidate = still
                    pair = still.pair
                    source = nil
                case let .movie(selection):
                    guard #available(macOS 26, visionOS 26, *) else { throw StereoMovieFrame.Problem.decoder }
                    let still = try await gate.run { try await StereoStill(frame: selection) }
                    candidate = still
                    pair = still.pair
                    source = nil
                }
                try Task.checkCancellation()
                guard self.request == request else { return }
                resultIndex = request.index
                loadedStill = candidate
                data = source
                selected = nearest(to: CGPoint(x: Double(pair.left.width) / 2, y: Double(pair.left.height) / 2), in: pair)
                #if os(visionOS) && targetEnvironment(simulator)
                if #available(visionOS 26.0, *), data != nil, !pair.isExternal,
                   CommandLine.arguments.contains("--demo-stereo") { mode = .spatial }
                if CommandLine.arguments.contains("--demo-coverage") { mode = .coverage }
                #endif
                stereo = pair
            } catch {
                guard !Task.isCancelled, self.request == request else { return }
                resultIndex = request.index
                failure = (request, error)
            }
        }
    }

    private func modes(width: Int, height: Int) -> some View {
        HStack(spacing: controlSpacing) {
            choice(.matches)
            choice(.coverage)
            choice(.left)
            choice(.right)
            if external != nil { choice(.timing) }
            #if os(visionOS)
            if #available(visionOS 26.0, *), data != nil, stereo?.isExternal == false { choice(.spatial) }
            #endif
            Spacer()
            if save != nil, let currentStill, SpatialPhoto.isSupported {
                if external?.hasLensCalibration == true || SpatialPhoto.Calibration.moviePair(currentStill.pair) == nil {
                    Button { explainProfile = true } label: { Label("View only", systemImage: "info.circle") }
                        .buttonStyle(StudioButton(compact: true))
                        .accessibilityHint("Learn why Freeze is unavailable for this camera.")
                } else {
                    Button { reviewingPhoto = true } label: { Label("Freeze", systemImage: "camera") }
                        .buttonStyle(StudioButton(prominent: true, compact: true))
                        .accessibilityLabel("Freeze this stereo pair")
                        .accessibilityHint("Review both eyes as a spatial photo before saving.")
                        .help("Make a spatial photo from this original pair")
                }
            } else {
                Text(String(format: "%d × %d per eye", width, height))
                    .foregroundStyle(StudioTheme.muted).font(StudioTheme.small)
            }
        }
    }

    private func choice(_ option: Mode) -> some View {
        Button(option.rawValue) { mode = option }
            .buttonStyle(StudioButton(selected: option == mode, compact: true))
            .accessibilityAddTraits(option == mode ? .isSelected : [])
    }

    @ViewBuilder private func presentation(_ pair: StereoInspection, _ bytes: Data?) -> some View {
        switch mode {
        case .timing: EmptyView()
        case .matches, .coverage, .left, .right:
            if pair.isExternal, mode == .matches {
                HStack(spacing: 14) {
                    eye(pair, right: false, labelled: true)
                    eye(pair, right: true, labelled: true)
                }
            } else {
                eye(pair, right: mode == .right, labelled: false)
            }
        #if os(visionOS)
        case .spatial:
            if #available(visionOS 26.0, *), let bytes {
                PhotoPortal(data: bytes, status: $status).offset(z: 2)
            }
        #endif
        }
    }

    private func eye(_ pair: StereoInspection, right: Bool, labelled: Bool) -> some View {
        let image = right ? pair.right : pair.left
        let title = right ? "Right eye" : "Left eye"
        return Image(image, scale: 1, label: Text(pair.isExternal ? title : title + ", object and field"))
            .resizable().interpolation(.high).aspectRatio(contentMode: .fit)
            .overlay {
                if mode == .matches || mode == .coverage { markers(pair, right: right) }
            }
            .overlay(alignment: .topLeading) {
                if labelled {
                    Text(title).font(StudioTheme.small).padding(.horizontal, 9).padding(.vertical, 5)
                        .background(.black.opacity(0.72), in: .capsule).padding(9)
                        .allowsHitTesting(false).accessibilityHidden(true)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 14))
    }

    private func nearest(to point: CGPoint, in pair: StereoInspection, right: Bool = false) -> Int {
        func distance(_ i: Int) -> CGFloat {
            let p = right ? pair.matches[i].rightPoint : pair.matches[i].leftPoint
            return hypot(p.x - point.x, p.y - point.y)
        }
        return pair.matches.indices.min { distance($0) < distance($1) } ?? 0
    }

    private func markers(_ pair: StereoInspection, right: Bool) -> some View {
        GeometryReader { proxy in
            let scale = proxy.size.width / Double(pair.left.width)
            Canvas { context, _ in
                if mode == .coverage {
                    var rejected = Path()
                    for point in pair.coverage.unmatched {
                        let x = point.x * scale, y = point.y * scale
                        rejected.move(to: CGPoint(x: x - 2.5, y: y - 2.5))
                        rejected.addLine(to: CGPoint(x: x + 2.5, y: y + 2.5))
                        rejected.move(to: CGPoint(x: x + 2.5, y: y - 2.5))
                        rejected.addLine(to: CGPoint(x: x - 2.5, y: y + 2.5))
                    }
                    context.stroke(rejected, with: .color(.black.opacity(0.7)), lineWidth: 3.5)
                    context.stroke(rejected, with: .color(StudioTheme.coral), lineWidth: 1.5)
                }
                // Dense side-by-side media can contain hundreds of points.
                // A full ring per point hides the scene. Keep the overview
                // subtle and draw the selected pair last in both eyes.
                let dense = mode == .matches && pair.isExternal
                func ring(_ i: Int, radius: CGFloat) -> Path {
                    let point = right ? pair.matches[i].rightPoint : pair.matches[i].leftPoint
                    return Path(ellipseIn: CGRect(x: point.x * scale - radius, y: point.y * scale - radius,
                                                  width: 2 * radius, height: 2 * radius))
                }
                var others = Path()
                for i in pair.matches.indices where mode != .matches || i != selected {
                    others.addPath(ring(i, radius: dense ? 1.15 : 2.7))
                }
                if dense {
                    context.stroke(others, with: .color(.black.opacity(0.55)), lineWidth: 1)
                    context.fill(others, with: .color(StudioTheme.amber.opacity(0.78)))
                } else {
                    context.stroke(others, with: .color(.black.opacity(0.7)), lineWidth: 3.5)
                    context.stroke(others, with: .color(StudioTheme.amber), lineWidth: 1.5)
                }
                if mode == .matches && pair.matches.indices.contains(selected) {
                    let active = ring(selected, radius: 9)
                    context.stroke(active, with: .color(.black.opacity(0.85)), lineWidth: 4)
                    context.stroke(active, with: .color(.white), lineWidth: 2)
                }
            }
            .contentShape(Rectangle())
            .gesture(SpatialTapGesture().onEnded { tap in
                guard scale > 0 else { return }
                selected = nearest(to: CGPoint(x: tap.location.x / scale, y: tap.location.y / scale), in: pair, right: right)
            })
            .allowsHitTesting(mode == .matches)
            .accessibilityHidden(true)
        }
    }

    private func coverage(_ pair: StereoInspection) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 18) {
                Label("\(pair.matches.count) matched", systemImage: "circle")
                    .foregroundStyle(StudioTheme.amber)
                Label("\(pair.coverage.unmatched.count) unmatched", systemImage: "xmark")
                    .foregroundStyle(StudioTheme.coral)
                Spacer()
                Text("\(pair.attemptedCount) patches tested")
            }.monospacedDigit()
            if pair.attemptedCount == 0 {
                Text("No sampled left-eye patch passed the texture test. Try a brighter moment.")
            } else {
                Text("Only mutual matches count toward shift statistics. Vertical search ±\(StereoInspection.verticalSearchRadius) px.")
                    .font(StudioTheme.small).foregroundStyle(StudioTheme.muted)
                let similar = pair.matches.indices.filter { pair.matches[$0].ambiguous }
                if let first = similar.first {
                    HStack {
                        Text("Similar details in \(similar.count) of \(pair.matches.count) matches. Depth hidden.")
                            .foregroundStyle(StudioTheme.amber)
                        Spacer()
                        Button(similar.count == 1 ? "Inspect match" : "Inspect next") {
                            selected = similar.first { $0 > selected } ?? first
                            mode = .matches
                        }
                        .buttonStyle(StudioButton(compact: true))
                        .accessibilityHint("Shows a match with another similar patch in either eye.")
                    }
                } else {
                    Text("A small vertical shift can coexist with poor coverage.")
                        .font(StudioTheme.small).foregroundStyle(StudioTheme.muted)
                }
            }
        }
        .font(StudioTheme.body)
        .frame(maxWidth: .infinity, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder private func matches(_ pair: StereoInspection) -> some View {
        if pair.matches.indices.contains(selected), let median = pair.medianDisparity, let p95 = pair.verticalP95 {
            let match = pair.matches[selected]
            HStack(spacing: 12) {
                let crops = StereoCrops(match: match, image: pair.left)
                patch(pair.left, crop: crops.rect, point: match.leftPoint, label: "L")
                patch(pair.right, crop: crops.rect, point: match.rightPoint, label: "R")
                VStack(alignment: .leading, spacing: 7) {
                    HStack(spacing: controlSpacing) {
                        Button { step(-1, count: pair.matches.count) } label: { Image(systemName: "chevron.left") }
                            .keyboardShortcut(.leftArrow, modifiers: [])
                            .accessibilityLabel("Previous match")
                        Button { step(1, count: pair.matches.count) } label: { Image(systemName: "chevron.right") }
                            .keyboardShortcut(.rightArrow, modifiers: [])
                            .accessibilityLabel("Next match")
                        Text("Match \(selected + 1) of \(pair.matches.count)").monospacedDigit()
                        Spacer()
                        Text(String(format: "Δx  %.0f px", match.disparity))
                            .accessibilityLabel(String(format: "Horizontal shift %.0f pixels", match.disparity))
                            .font(StudioTheme.mono).foregroundStyle(StudioTheme.cyan)
                    }.buttonStyle(StudioButton(compact: true))
                    HStack {
                        Text(String(format: "Δy  %.0f px", match.verticalOffset))
                            .accessibilityLabel(String(format: "Vertical shift %.0f pixels", match.verticalOffset))
                        if pair.isExternal {
                            Text("Source pixels · no depth model").foregroundStyle(StudioTheme.muted)
                        } else if let z = pair.estimatedDepth(for: match) {
                            Text(String(format: "Render depth ≈ %.2f m", z))
                                .accessibilityLabel(String(format: "Estimated render depth %.2f meters", z))
                        } else {
                            Group {
                                if abs(match.verticalOffset) > 1 { Text("Depth uncertain · vertical mismatch") }
                                else if match.disparity <= 1 { Text("Depth uncertain · weak disparity") }
                                else if match.ambiguous { Text("Depth uncertain · similar detail") }
                                else { Text("Depth uncertain · outside scene") }
                            }.foregroundStyle(StudioTheme.amber)
                        }
                    }.font(StudioTheme.mono)
                    Text(String(format: "Matched only   Median Δx %.1f   P95 |Δy| %.1f px", median, p95))
                        .accessibilityLabel(String(format: "Matched patches only. Median horizontal shift %.1f pixels. 95th percentile absolute vertical shift %.1f pixels.", median, p95))
                        .font(StudioTheme.mono).foregroundStyle(StudioTheme.muted)
                }
            }
            Text("\(pair.matches.count) of \(pair.attemptedCount) patches matched  ·  Vertical search ±\(StereoInspection.verticalSearchRadius) px  ·  Left minus right in source pixels")
                .font(StudioTheme.small).foregroundStyle(StudioTheme.muted).fixedSize(horizontal: false, vertical: true)
        } else {
            Text(pair.attemptedCount == 0 ? "No distinctive patches to test. Try a different moment." :
                 "No match among \(pair.attemptedCount) patches. Check Coverage or inspect each eye.")
                .foregroundStyle(StudioTheme.amber).fixedSize(horizontal: false, vertical: true)
        }
    }

    private func step(_ by: Int, count: Int) { selected = (selected + by + count) % count }

    @ViewBuilder private func patch(_ image: CGImage, crop: CGRect, point: CGPoint, label: String) -> some View {
        if let tile = image.cropping(to: crop) {
            Image(decorative: tile, scale: 1)
                .resizable().interpolation(.none)
                .frame(width: 90, height: 90)
                .overlay {
                    Circle().stroke(StudioTheme.amber, lineWidth: 1.6).frame(width: 13, height: 13)
                        .position(x: (point.x - crop.minX) * 90 / crop.width, y: (point.y - crop.minY) * 90 / crop.height)
                }
                .overlay(alignment: .topLeading) {
                    Text(label).font(StudioTheme.tag).padding(5).background(.black.opacity(0.7), in: .circle).padding(3)
                }
                .clipShape(RoundedRectangle(cornerRadius: 11))
                .overlay(RoundedRectangle(cornerRadius: 11).strokeBorder(StudioTheme.stroke))
                .accessibilityHidden(true)
        }
    }

    @ViewBuilder private func calibration(_ pair: StereoInspection) -> some View {
        HStack(spacing: 22) {
            Text(String(format: "Baseline   %.1f mm", 1000 * pair.baselineMeters))
            Text(String(format: "Derived focal   %.1f px", pair.focalPixels))
            Text(String(format: "Adjustment   %+.2f%%", pair.adjustment * 100))
        }.font(StudioTheme.mono).foregroundStyle(StudioTheme.cyan).padding(.top, 6)
        #if os(visionOS)
        if mode == .spatial { Text(status).font(StudioTheme.body) }
        #endif
        if pair.matches.indices.contains(selected),
           let range = pair.roundingSensitivity(for: pair.matches[selected]) {
            Text(String(format: "Match %d at ±0.5 px   %.2f–%.2f m  ·  Rounding sensitivity only",
                        selected + 1, range.lowerBound, range.upperBound))
                .font(StudioTheme.small)
                .accessibilityLabel(String(format: "At match %d, a half-pixel change in horizontal shift gives render depths from %.2f to %.2f meters. This only models rounding.", selected + 1, range.lowerBound, range.upperBound))
        }
        if pair.isExternal, let external {
            let time = external.timestamps[index]
            Text(verbatim: "Presentation time  \(time.value) / \(time.timescale) s  ·  \(external.timestamps.count) visible pairs")
                .font(StudioTheme.mono)
            Text("Focal length uses the image width and the movie’s horizontal field of view. This comparison is independent of the active take. No motion or depth is inferred.")
                .font(StudioTheme.small).fixedSize(horizontal: false, vertical: true).foregroundStyle(StudioTheme.muted)
        } else if pair.isExternal {
            Text("Read-only calibrated photo. The cameras have parallel optical axes. No motion or depth is inferred.")
                .font(StudioTheme.small).fixedSize(horizontal: false, vertical: true).foregroundStyle(StudioTheme.muted)
        } else {
            Text("The cameras have parallel optical axes. Nearby features move farther between views. The file stores a separate horizontal adjustment for presentation.")
                .font(StudioTheme.small).fixedSize(horizontal: false, vertical: true).foregroundStyle(StudioTheme.muted)
        }
    }
}

/// Both crops use the same pixel origin, even at an image boundary. Centering
/// the crops independently would erase the horizontal shift being measured.
struct StereoCrops {
    let rect: CGRect

    init(match: StereoInspection.Match, image: CGImage) {
        let a = match.leftPoint, b = match.rightPoint
        let size = min(CGFloat(min(image.width, image.height)), max(75, ceil(abs(a.x - b.x) + 38)))
        let x = min(max(0, floor((a.x + b.x - size) / 2)), CGFloat(image.width) - size)
        let y = min(max(0, floor((a.y + b.y - size) / 2)), CGFloat(image.height) - size)
        rect = CGRect(x: x, y: y, width: size, height: size)
    }
}
#if os(visionOS)
@available(visionOS 26.0, *)
private struct PhotoPortal: View {
    let data: Data
    @Binding var status: String
    @State private var surface = Entity()
    @State private var transition: EventSubscription?
    @State private var screen = SIMD2<Float>(16.0 / 9.0, 1)

    var body: some View {
        GeometryReader3D { proxy in
            RealityView { content in
                guard !Task.isCancelled else { return }
                status = "Preparing presentation"
                do {
                    guard let source = SpatialPhoto.validatedSource(data)?.source else {
                        throw StereoInspection.Problem.decode
                    }
                    var photo = try await ImagePresentationComponent(imageSource: source)
                    try Task.checkCancellation()
                    let mode: ImagePresentationComponent.ViewingMode = photo.availableViewingModes.contains(.spatialStereo)
                        ? .spatialStereo : .mono
                    photo.desiredViewingMode = mode
                    let extents = content.convert(proxy.frame(in: .local), from: .local, to: .scene).extents
                    photo.screenHeight = 1
                    screen = photo.presentationScreenSize
                    fit(extents)
                    transition = content.subscribe(to: ImagePresentationEvents.TransitionCompleted.self, on: surface) { event in
                        if let view = surface.components[ImagePresentationComponent.self] {
                            screen = view.presentationScreenSize
                        }
                        report(event.currentViewingMode)
                    }
                    surface.components.set(photo)
                    content.add(surface)
                    report(photo.viewingMode)
                } catch {
                    if !Task.isCancelled { status = "System preview unavailable. Use Left and Right to inspect the stereo pair." }
                }
            } update: { content in
                fit(content.convert(proxy.frame(in: .local), from: .local, to: .scene).extents)
            }
        }
        .onDisappear {
            transition?.cancel()
            transition = nil
            surface.components.remove(ImagePresentationComponent.self)
            surface.removeFromParent()
        }
    }

    private func fit(_ extents: SIMD3<Float>) {
        guard screen.x > 0, screen.y > 0 else { return }
        let scale = min(extents.x / screen.x, extents.y / screen.y)
        guard scale.isFinite, scale > 0 else { return }
        // Spatial presentation can extend beyond the reported screen in a
        // sheet. Leave 10% on each side so the toolbar remains selectable.
        surface.scale = SIMD3(repeating: scale * 0.8)
        surface.position = [0, 0, 0.001]
    }

    private func report(_ mode: ImagePresentationComponent.ViewingMode) {
        if mode == .spatialStereo { status = "System presentation · Spatial stereo" }
        else if mode == .mono { status = "System presentation · Mono preview" }
        else { status = "System presentation · Transitioning" }
    }
}
#endif
