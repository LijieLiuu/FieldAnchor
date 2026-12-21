import SwiftUI

/// Run a fresh request on each switch. The generator never touches the
/// displayed pose or the reader supplying the original motion inspector.
struct PictureRequestsView: View {
    let example: FrameInputExample
    let back: () -> Void
    #if os(visionOS) && targetEnvironment(simulator)
    @State private var tolerance: PictureRequests.Tolerance =
        CommandLine.arguments.contains("--zero-tolerance") ? .zero : .standard
    #else
    @State private var tolerance: PictureRequests.Tolerance = .standard
    #endif

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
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
            Text("The starts are 600 ms apart. Each report arrives 16.667 ms into its picture.")
                .font(StudioTheme.body)
            Replies(example: example, tolerance: tolerance)
                .id(tolerance)
            Spacer(minLength: 0)
            Text("Offset = returned time − requested time. Positive values mean a later picture.")
                .font(StudioTheme.small).foregroundStyle(StudioTheme.muted)
            Text("AVAssetImageGenerator  ·  H.264 at 30 fps  ·  Thumbnail times can vary by system.")
                .font(StudioTheme.small).foregroundStyle(StudioTheme.muted)
        }
    }

    private struct Replies: View {
        let example: FrameInputExample
        let tolerance: PictureRequests.Tolerance
        @State private var pair: PictureRequests?
        @State private var failure: Error?
        @State private var attempt = 0

        var body: some View {
            Group {
                if let pair {
                    HStack(alignment: .top, spacing: 16) {
                        card("Cruise", pair.cruise)
                        card("Stop", pair.stop)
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
                    let result = try await PictureRequests.read(example, tolerance: tolerance)
                    guard !Task.isCancelled, self.attempt == attempt else { return }
                    pair = result
                } catch {
                    guard !Task.isCancelled, self.attempt == attempt else { return }
                    failure = error
                }
            }
        }

        private func card(_ label: String, _ picture: PictureRequests.Picture) -> some View {
            let wanted = picture.requested.index + 1
            let returned = picture.index + 1
            let color = picture.shift == 0 ? StudioTheme.cyan : StudioTheme.amber
            return VStack(spacing: 8) {
                HStack {
                    Text("\(label)  ·  Ask for \(wanted)")
                    Spacer()
                    Text(seconds(picture.requested.pts.seconds)).font(StudioTheme.mono)
                }
                Image(picture.image, scale: 1, label: Text("\(label) returned picture \(returned)"))
                    .resizable().scaledToFit()
                    .frame(width: 312, height: 175.5)
                    .clipShape(RoundedRectangle(cornerRadius: 12))
                    .accessibilityHidden(true)
                HStack {
                    Text("Returned \(returned)").foregroundStyle(color)
                    Spacer()
                    Text(seconds(picture.seconds)).font(StudioTheme.mono)
                }
            }
            .frame(width: 312)
            .accessibilityElement(children: .combine)
        }

        private func seconds(_ time: Double) -> String { String(format: "%.6f s", time) }

        private func comparison(_ pair: PictureRequests) -> some View {
            let title = pair.bothMatched ? "Both starts matched" : pair.sameStart ?
                "Both returned picture \(pair.cruise.index + 1)" : (pair.cruise.shift == 0 || pair.stop.shift == 0 ? "One start matched" : "Neither start matched")
            let details = tolerance == .standard ?
                "The default allows earlier or later pictures. Compare with zero tolerance." :
                "Zero tolerance requests the exact start. Decoding may take longer."
            return VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text(title).font(.headline)
                    Spacer()
                    Text("○  Asked    ●  Returned").font(StudioTheme.small).foregroundStyle(StudioTheme.muted)
                        .accessibilityHidden(true)
                }
                let marks = [pair.cruise.requested.index, pair.cruise.index,
                             pair.stop.requested.index, pair.stop.index]
                let range = (marks.min() ?? 0)...(marks.max() ?? 0)
                row("Cruise", pair.cruise, range)
                row("Stop", pair.stop, range)
                Text(details).font(StudioTheme.small).foregroundStyle(StudioTheme.muted)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(16)
            .studioPanel()
        }

        private func row(_ phase: String, _ picture: PictureRequests.Picture, _ range: ClosedRange<Int>) -> some View {
            let color = picture.shift == 0 ? StudioTheme.cyan : StudioTheme.amber
            let offset = picture.shift == 0 ? "0 ms" :
                String(format: "%+.3f ms", picture.offsetMS).replacingOccurrences(of: "-", with: "−")
            return HStack(spacing: 16) {
                Text(phase).frame(width: 58, alignment: .leading)
                Canvas { context, size in
                    func x(_ i: Int) -> CGFloat {
                        8 + (size.width - 16) * CGFloat(i - range.lowerBound) /
                            CGFloat(max(1, range.upperBound - range.lowerBound))
                    }
                    let y = size.height / 2
                    let a = x(picture.requested.index), b = x(picture.index)
                    context.fill(Path(CGRect(x: 8, y: y - 1, width: size.width - 16, height: 2)),
                                 with: .color(StudioTheme.stroke))
                    if a != b {
                        context.fill(Path(CGRect(x: min(a, b), y: y - 1.5, width: abs(b - a), height: 3)),
                                     with: .color(color))
                    }
                    let start = Path(ellipseIn: CGRect(x: a - 7, y: y - 7, width: 14, height: 14))
                    context.fill(start, with: .color(StudioTheme.panel))
                    context.stroke(start, with: .color(.white), lineWidth: 1.5)
                    let radius: CGFloat = a == b ? 4 : 6
                    context.fill(Path(ellipseIn: CGRect(x: b - radius, y: y - radius,
                                                        width: 2 * radius, height: 2 * radius)), with: .color(color))
                }
                .frame(height: 19)
                Text(offset).font(StudioTheme.mono).foregroundStyle(color).frame(width: 112, alignment: .trailing)
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("\(phase) offset")
            .accessibilityValue(picture.shift == 0 ? "Matched" :
                String(format: "%.3f milliseconds ", abs(picture.offsetMS)) + (picture.shift < 0 ? "early" : "late"))
        }
    }
}
