import SwiftUI

/// The inspector owns one immutable file grant and take. Opening a pair from
/// the timeline changes only this sheet. A second window can keep playing.
struct StereoMovieInspector: View {
    let original: StereoMovieFrame
    let close: () -> Void
    var save: ((Data) -> Bool)?
    @Environment(\.scenePhase) private var phase
    @State private var summary: StereoTimeline?
    @State private var reviewing = false
    @State private var index: Int?
    @State private var progress = 0
    @State private var problem: String?
    @State private var attempt = UUID()

    var body: some View {
        let position = index ?? original.timing.index
        if reviewing {
            VStack(alignment: .leading, spacing: 16) {
                HStack(spacing: 16) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Stereo timeline").font(.title2.bold())
                        Text("Original movie   ·   MV-HEVC   ·   30 fps")
                            .font(StudioTheme.small).foregroundStyle(StudioTheme.muted)
                    }
                    Spacer()
                    Button(summary == nil ? "Back to pair" : "Inspect pair") { reviewing = false }
                        .buttonStyle(StudioButton(prominent: true))
                    Button("Done", action: close).keyboardShortcut(.cancelAction)
                }
                if let summary {
                    StereoTimelinePanel(timeline: summary, original: original.timing.index,
                                        index: Binding(get: { index ?? original.timing.index }, set: { index = $0 }))
                } else {
                    Spacer()
                    if let problem {
                        Text(problem).foregroundStyle(StudioTheme.amber)
                        Button("Try again", action: start)
                    } else {
                        let count = original.timing.count
                        ProgressView(value: Double(progress), total: Double(count)) {
                            Text("Comparing both eyes")
                        } currentValueLabel: {
                            Text("\(progress) of \(count) pairs").monospacedDigit()
                        }
                        Text("The playhead stays in place. Return to the pair to cancel the scan.")
                            .font(StudioTheme.small).foregroundStyle(StudioTheme.muted)
                    }
                    Spacer()
                }
            }
            .font(StudioTheme.body)
            .buttonStyle(StudioButton())
            .padding(.horizontal, 24).padding(.vertical, 20)
            #if os(visionOS)
            .frame(width: 688, height: 650, alignment: .top)
            #else
            .frame(width: 688, height: 625, alignment: .top)
            #endif
            .foregroundStyle(.white)
            .tint(StudioTheme.cyan)
            .background(StudioTheme.dark)
            .preferredColorScheme(.dark)
            .task(id: attempt) {
                if problem == nil { await scan(attempt) }
            }
            .onChange(of: phase) { _, phase in
                if phase == .background, summary == nil, problem == nil {
                    problem = "The scan stopped when the window moved to the background."
                    attempt = UUID()
                }
            }
        } else {
            let frame = position == original.timing.index ? original : (original.selecting(position) ?? original)
            StereoView(frame: .movie(frame), back: close, save: save, timeline: start,
                       hasTimeline: summary != nil, openedAt: original.timing.playheadSeconds)
                .id(position)
        }
    }

    private func start() {
        progress = 0
        problem = nil
        attempt = UUID()
        reviewing = true
    }

    private func scan(_ id: UUID) async {
        guard summary == nil else { return }
        do {
            guard #available(macOS 26, visionOS 26, *) else { throw StereoMovieFrame.Problem.decoder }
            let rows = try await original.scan { completed, _ in
                await MainActor.run {
                    if !Task.isCancelled, attempt == id, reviewing { progress = completed }
                }
            }
            try Task.checkCancellation()
            guard attempt == id, reviewing else { return }
            summary = try StereoTimeline(rows, count: original.timing.count)
        } catch {
            if !Task.isCancelled, attempt == id, reviewing { problem = error.localizedDescription }
        }
    }
}

struct StereoTimelinePanel: View {
    let timeline: StereoTimeline
    let original: Int
    @Binding var index: Int
    #if os(visionOS)
    private let spacing: CGFloat = 16
    #else
    private let spacing: CGFloat = 8
    #endif

    var body: some View {
        let row = timeline.rows[index]
        let total = timeline.rows.count
        let shifts = timeline.directionalIndices.count
        let sparse = timeline.sparseIndices.count
        VStack(alignment: .leading, spacing: 13) {
            HStack(spacing: spacing) {
                Text("Frame \(index + 1) of \(total)").font(.headline.monospacedDigit())
                Text("\(ReplayTime.text(row.poseSampleTime)) s").font(StudioTheme.mono)
                    .foregroundStyle(StudioTheme.cyan)
                Spacer()
                Button { step(-1) } label: { Image(systemName: "chevron.left") }
                    .keyboardShortcut(.leftArrow, modifiers: [])
                    .accessibilityLabel("Previous stereo pair").disabled(index == 0)
                Button { step(1) } label: { Image(systemName: "chevron.right") }
                    .keyboardShortcut(.rightArrow, modifiers: [])
                    .accessibilityLabel("Next stereo pair").disabled(index + 1 == total)
                Menu {
                    Button("Opening frame · \(original + 1)") { index = original }
                    if let next = timeline.directionalIndices.first(where: { $0 > index }) ?? timeline.directionalIndices.first,
                       next != index {
                        Button("Next shift · \(next + 1)") { index = next }
                    }
                    ForEach(timeline.moments) { moment in
                        Button("\(moment.label) · \(moment.index + 1)") { index = moment.index }
                    }
                } label: { Label("Jump", systemImage: "scope") }
                .accessibilityLabel("Jump to a review moment")
            }.buttonStyle(StudioButton(compact: true))

            plot(row)
            HStack(spacing: 12) {
                Image(systemName: row.finding == nil ? "viewfinder" : "exclamationmark.triangle")
                Text(row.finding?.rawValue ?? "No review flag").font(.headline)
                Spacer()
                Text("\(shifts) shifts · \(sparse) uncertain")
                    .font(StudioTheme.small).foregroundStyle(StudioTheme.muted)
                if let next = timeline.nextReview(after: index) {
                    Button("Next flag") { index = next }
                        .buttonStyle(StudioButton(compact: true))
                        .disabled(next == index)
                        .accessibilityHint("Jump to the start of the next flagged interval.")
                }
            }
            .foregroundStyle(row.finding == nil ? StudioTheme.muted :
                row.finding?.insufficient == true ? StudioTheme.amber : StudioTheme.coral)
            .frame(minHeight: 32)

            VStack(spacing: 10) {
                HStack {
                    detail("Mutual matches", "\(row.matchedCount) / \(row.attemptedCount)")
                    detail("Ambiguous", "\(row.ambiguousCount)")
                    detail("Depth estimates", "\(row.depthCount)")
                }
                Divider()
                HStack {
                    detail("Saved filter", row.trackingState == .temporarilyLost ? "Predicting" : row.trackingState.label)
                    detail("Pose opacity", opacityText(row.opacity))
                    detail("Vertical P95", pixels(row.verticalP95))
                }
            }.padding(14).studioPanel()
            Text("Matches include the floor. The saved filter determines visibility. Amber bands mean fewer than 8 matches. Red marks flag a shift in at least 60% of matches. Inspect the pixels to verify.")
                .font(StudioTheme.small).foregroundStyle(StudioTheme.muted)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func detail(_ name: String, _ text: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(name).foregroundStyle(StudioTheme.muted).font(StudioTheme.small)
            Text(text).font(StudioTheme.body.monospacedDigit())
        }.frame(maxWidth: .infinity, alignment: .leading).accessibilityElement(children: .combine)
    }

    private func step(_ delta: Int) {
        index = min(max(0, index + delta), timeline.rows.count - 1)
    }

    private func opacityText(_ value: Float) -> String {
        if value > 0, value < 0.01 { return "<1%" }
        if value < 1, value > 0.99 { return ">99%" }
        return String(format: "%.0f%%", value * 100)
    }

    private func pixels(_ value: Double?) -> String {
        value.map { String(format: "%.1f px", $0) } ?? "—"
    }

    private func select(x: CGFloat, width: CGFloat) {
        let selection = timeline.index(at: x / max(1, width))
        if selection != index { index = selection }
    }

    private func spoken(_ row: StereoFrameSummary) -> String {
        func shift(_ px: Double?) -> String {
            px.map { String(format: "%.1f pixels", $0) } ?? "unavailable"
        }
        let matches = row.attemptedCount == 0 ? "No tested patches" :
            "\(row.matchedCount) of \(row.attemptedCount) patches matched"
        return "Frame \(row.index + 1) of \(timeline.rows.count), \(row.finding?.rawValue ?? "no review flag"). "
            + "\(matches). Horizontal median \(shift(row.medianDisparity)), vertical median \(shift(row.medianVertical)). "
            + "Saved tracking state \(row.trackingState.label), visibility \(opacityText(row.opacity))."
    }

    private func plot(_ row: StereoFrameSummary) -> some View {
        let fraction = row.matchFraction.map { String(format: "%.0f%%", $0 * 100) } ?? "—"
        return VStack(spacing: 3) {
            lanes(row, fraction: fraction)
            HStack {
                Text("Frame 1")
                Spacer()
                Text("Dashed line = 0 px")
                Spacer()
                Text("Frame \(timeline.rows.count)")
            }
            .font(StudioTheme.small.monospacedDigit())
            .foregroundStyle(StudioTheme.muted)
            .padding(.leading, 120)
        }
        .frame(height: 188)
        .padding(.horizontal, 14).padding(.vertical, 8).studioPanel()
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Stereo timeline")
        .accessibilityValue(spoken(row))
        .accessibilityAdjustableAction { change in step(change == .increment ? 1 : -1) }
    }

    private func lanes(_ row: StereoFrameSummary, fraction: String) -> some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 0) {
                detail("Matched", fraction).frame(maxHeight: .infinity)
                detail("Median Δx", pixels(row.medianDisparity)).frame(maxHeight: .infinity)
                detail("Median Δy", pixels(row.medianVertical)).frame(maxHeight: .infinity)
                detail("Visibility", opacityText(row.opacity)).frame(maxHeight: .infinity)
            }.frame(width: 108)
            GeometryReader { proxy in
                let width = proxy.size.width
                let x = (Double(index) + 0.5) * width / Double(timeline.rows.count)
                ZStack(alignment: .leading) {
                    StereoPlot(timeline: timeline)
                    Rectangle().fill(.white).frame(width: 1.5).offset(x: x - 0.75)
                    Circle().fill(.white).frame(width: 7, height: 7)
                        .offset(x: x - 3.5, y: -proxy.size.height * 0.5)
                }
                .contentShape(.rect)
                .gesture(DragGesture(minimumDistance: 0)
                    .onChanged { select(x: $0.location.x, width: width) }
                    .onEnded { select(x: $0.location.x, width: width) })
            }
        }
    }
}

/// The four lanes share a sample grid. Draw holes where evidence is
/// missing. The two signed lanes have zero at their dashed center line.
private struct StereoPlot: View {
    let timeline: StereoTimeline
    var body: some View {
        Canvas { context, size in
            let lane = size.height / 4
            let cell = size.width / Double(timeline.rows.count)
            for i in 0..<4 {
                let top = CGFloat(i) * lane
                let band = CGRect(x: 0, y: top + 3, width: size.width, height: lane - 6)
                context.fill(Path(roundedRect: band, cornerRadius: 5), with: .color(.white.opacity(0.045)))
                if i == 1 || i == 2 {
                    var line = Path()
                    line.move(to: CGPoint(x: 0, y: band.midY))
                    line.addLine(to: CGPoint(x: size.width, y: band.midY))
                    context.stroke(line, with: .color(.white.opacity(0.36)), style: .init(lineWidth: 1, dash: [3, 4]))
                }
            }
            for i in timeline.sparseIndices {
                let bar = CGRect(x: cell * Double(i), y: 0, width: max(cell, 1.5), height: size.height)
                context.fill(Path(bar), with: .color(StudioTheme.amber.opacity(0.32)))
            }
            for i in timeline.directionalIndices {
                let x = cell * (Double(i) + 0.5)
                let bar = CGRect(x: x - max(cell, 2) / 2, y: 0, width: max(cell, 2), height: size.height)
                context.fill(Path(bar), with: .color(StudioTheme.coral.opacity(0.75)))
                let cue = Path { p in
                    p.move(to: CGPoint(x: x - 4, y: 0))
                    p.addLine(to: CGPoint(x: x + 4, y: 0))
                    p.addLine(to: CGPoint(x: x, y: 6))
                    p.closeSubpath()
                }
                context.fill(cue, with: .color(StudioTheme.coral))
            }
            func draw(_ offset: Int, _ color: Color, _ value: (StereoFrameSummary) -> Double?) {
                let bottom = CGFloat(offset + 1) * lane - 8
                var path = Path()
                var connected = false
                for row in timeline.rows {
                    guard let v = value(row) else { connected = false; continue }
                    let x = Double(row.index) * cell
                    let y = bottom - (lane - 16) * v
                    let p = CGPoint(x: x, y: y)
                    if connected { path.addLine(to: p) } else { path.move(to: p) }
                    path.addLine(to: CGPoint(x: x + cell, y: y))
                    connected = true
                }
                context.stroke(path, with: .color(color), style: .init(lineWidth: 1.6, lineJoin: .round))
            }
            draw(0, StudioTheme.cyan) { $0.matchFraction }
            draw(1, .white) { $0.medianDisparity.map { 0.5 + $0 / (2 * timeline.largestShift) } }
            draw(2, StudioTheme.amber) { $0.medianVertical.map { 0.5 + $0 / (2 * Double(StereoInspection.verticalSearchRadius)) } }
            draw(3, StudioTheme.cyan) { Double($0.opacity) }
        }
    }
}
