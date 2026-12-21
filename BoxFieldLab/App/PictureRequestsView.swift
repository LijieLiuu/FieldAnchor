import CoreMedia
import SwiftUI

/// Run a fresh request on each switch. The generator never touches the
/// displayed pose or the reader supplying the original motion inspector.
struct PictureRequestsView: View {
    let example: FrameInputExample
    let back: () -> Void
    #if os(visionOS) && targetEnvironment(simulator)
    @State private var tolerance: PictureRequests.Tolerance =
        CommandLine.arguments.contains("--zero-tolerance") ? .zero : .standard
    @State private var comparison: PictureRequests.Comparison =
        CommandLine.arguments.contains("--one-tick") ? .tick : .starts
    #else
    @State private var comparison: PictureRequests.Comparison = .starts
    @State private var tolerance: PictureRequests.Tolerance = .standard
    #endif

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 12) {
                Text("Picture requests").font(.title2.bold())
                Spacer()
                ForEach(PictureRequests.Tolerance.allCases, id: \.self) { mode in
                    Button(mode.rawValue) { tolerance = mode }
                        .buttonStyle(StudioButton(selected: tolerance == mode, compact: true))
                        .accessibilityAddTraits(tolerance == mode ? .isSelected : [])
                }
                Button("Back", action: back)
                    .keyboardShortcut(.cancelAction)
                    .accessibilityHint("Return to the previous motion and pose time.")
            }
            HStack(spacing: 10) {
                ForEach(PictureRequests.Comparison.allCases, id: \.self) { mode in
                    Button(mode.rawValue) { comparison = mode }
                        .buttonStyle(StudioButton(selected: comparison == mode, compact: true))
                        .accessibilityAddTraits(comparison == mode ? .isSelected : [])
                        .accessibilityHint(mode == .starts ? "Request two different picture starts." :
                            "Move one media tick within the same picture.")
                }
                Spacer(minLength: 0)
                Text(comparison == .starts ? "600 ms apart. Reports arrive halfway through each frame." :
                    "16.7 µs apart. Both are inside picture 44.")
                    .font(StudioTheme.small)
            }
            Replies(example: example, tolerance: tolerance, scenario: comparison)
                .id(comparison).id(tolerance).id(example.cruise.id)
            Spacer(minLength: 0)
            Text(comparison == .starts ? "Offset = returned time − requested time. Positive values mean a later picture." :
                 "Offset = picture start − request. One tick is 1/60,000 s. Seconds rounded for display.")
                .font(StudioTheme.small).foregroundStyle(StudioTheme.muted)
            Text("AVAssetImageGenerator  ·  H.264 at 30 fps  ·  Thumbnail times can vary by system.")
                .font(StudioTheme.small).foregroundStyle(StudioTheme.muted)
        }
    }

    private struct Replies: View {
        let example: FrameInputExample
        let tolerance: PictureRequests.Tolerance
        let scenario: PictureRequests.Comparison
        @State private var pair: PictureRequests?
        @State private var failure: Error?
        @State private var attempt = 0

        var body: some View {
            Group {
                if let pair {
                    HStack(alignment: .top, spacing: 16) {
                        card(scenario == .starts ? "Cruise" : "Tick 87,000", pair.first)
                        card(scenario == .starts ? "Stop" : "Tick 87,001", pair.second)
                    }
                    comparison(pair)
                } else if let failure {
                    StereoReadIssue(error: failure, retryLabel: "Retry both picture requests") {
                        self.failure = nil
                        attempt += 1
                    }.frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ProgressView("Requesting thumbnails…").frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .task(id: attempt) { [attempt] in
                guard pair == nil, failure == nil else { return }
                do {
                    guard #available(macOS 26, visionOS 26, *) else { throw MovieProblem.unsupported }
                    let result = try await PictureRequests.read(example, tolerance: tolerance, comparison: scenario)
                    guard !Task.isCancelled, self.attempt == attempt else { return }
                    pair = result
                } catch {
                    guard !Task.isCancelled, self.attempt == attempt else { return }
                    failure = error
                }
            }
        }

        private func card(_ label: String, _ picture: PictureRequests.Picture) -> some View {
            let wanted = picture.target + 1
            let returned = picture.index + 1
            let color = picture.shift == 0 ? StudioTheme.cyan : StudioTheme.amber
            return VStack(spacing: 8) {
                HStack {
                    Text(scenario == .starts ? "\(label)  ·  Ask for \(wanted)" : label)
                    Spacer()
                    Text(seconds(picture.requested.seconds)).font(StudioTheme.mono)
                }
                Image(picture.image, scale: 1, label: Text("\(label) returned picture \(returned)"))
                    .resizable().scaledToFit()
                    .frame(width: 312, height: 175.5)
                    .clipShape(RoundedRectangle(cornerRadius: 12))
                    .accessibilityHidden(true)
                HStack {
                    Text("Returned \(returned)").foregroundStyle(color)
                    Spacer()
                    Text(seconds(picture.start.seconds)).font(StudioTheme.mono)
                }
            }
            .frame(width: 312)
            .accessibilityElement(children: .combine)
        }

        private func seconds(_ time: Double) -> String { String(format: "%.6f s", time) }

        private func comparison(_ pair: PictureRequests) -> some View {
            let title: String
            let details: String
            if scenario == .tick {
                title = pair.sameStart ? "Both returned picture \(pair.first.index + 1)" :
                    String(format: "Picture starts %.3f ms apart", pair.separationMS)
                details = pair.bothMatched ?
                    "Both requests selected picture 44. It started before either request." :
                    "Picture 44 spans both requests. Compare which picture each tolerance returns."
            } else {
                if pair.bothMatched {
                    title = "Both starts matched"
                } else if pair.sameStart {
                    title = "Both returned picture \(pair.first.index + 1)"
                } else {
                    title = pair.first.shift == 0 || pair.second.shift == 0 ? "One start matched" : "Neither start matched"
                }
                details = tolerance == .standard ?
                    "The default allows earlier or later pictures. Compare with zero tolerance." :
                    "Zero tolerance requests the exact start. Decoding may take longer."
            }
            return VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text(title).font(.headline)
                    Spacer()
                    Text(String(format: "%.2f s span    ○ Asked    ● Returned",
                                pair.chartRange.upperBound - pair.chartRange.lowerBound))
                        .font(StudioTheme.small).foregroundStyle(StudioTheme.muted)
                        .accessibilityHidden(true)
                }
                let range = pair.chartRange
                row(scenario == .starts ? "Cruise" : "87,000", pair.first, range)
                row(scenario == .starts ? "Stop" : "87,001", pair.second, range)
                Text(details).font(StudioTheme.small).foregroundStyle(StudioTheme.muted)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(16)
            .studioPanel()
        }

        private func row(_ phase: String, _ picture: PictureRequests.Picture, _ range: ClosedRange<Double>) -> some View {
            let color = picture.shift == 0 ? StudioTheme.cyan : StudioTheme.amber
            let offset = picture.offsetMS == 0 ? "0 ms" :
                String(format: "%+.3f ms", picture.offsetMS).replacingOccurrences(of: "-", with: "−")
            return HStack(spacing: 16) {
                Text(phase).frame(width: 58, alignment: .leading)
                Canvas { context, size in
                    func x(_ i: Double) -> CGFloat {
                        8 + (size.width - 16) * CGFloat(i - range.lowerBound) /
                            CGFloat(range.upperBound - range.lowerBound)
                    }
                    let y = size.height / 2
                    let a = x(picture.requested.seconds), b = x(picture.start.seconds)
                    context.fill(Path(CGRect(x: 8, y: y - 1, width: size.width - 16, height: 2)),
                                 with: .color(StudioTheme.stroke))
                    if a != b {
                        context.fill(Path(CGRect(x: min(a, b), y: y - 1.5, width: abs(b - a), height: 3)),
                                     with: .color(color))
                    }
                    let close = a != b && abs(a - b) < 15
                    let ring: CGFloat = close ? 4 : 7
                    let start = Path(ellipseIn: CGRect(x: a - ring, y: y - ring, width: 2 * ring, height: 2 * ring))
                    context.fill(start, with: .color(StudioTheme.panel))
                    context.stroke(start, with: .color(.white), lineWidth: 1.5)
                    let radius: CGFloat = close ? 3 : (a == b ? 4 : 6)
                    context.fill(Path(ellipseIn: CGRect(x: b - radius, y: y - radius,
                                                        width: 2 * radius, height: 2 * radius)), with: .color(color))
                }
                .frame(height: 19)
                Text(offset).font(StudioTheme.mono).foregroundStyle(color).frame(width: 112, alignment: .trailing)
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(scenario == .tick ? "Tick \(phase) offset" : "\(phase) offset")
            .accessibilityValue(picture.offsetMS == 0 ? "Matched" :
                String(format: "%.3f milliseconds ", abs(picture.offsetMS)) + (picture.offsetMS < 0 ? "early" : "late"))
        }
    }
}
