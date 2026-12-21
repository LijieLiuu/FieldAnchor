import SwiftUI

/// A local review step. Saving hands the exact previewed HEIC to the
/// window's document exporter. There is no second encode or player seek.
struct StereoStillView: View {
    let still: StereoStill
    let gate: StereoDecodeGate
    let back: () -> Void
    let save: (Data) -> Bool

    private enum ViewMode: String, CaseIterable {
        case movie = "Movie", photo = "HEIC", difference = "Difference"
    }

    private struct Comparison: Equatable {
        let right: Bool
        let quality: StereoStill.Quality
    }

    @State private var quality = StereoStill.Quality.standard
    @State private var prepared: StereoStill.Photo?
    private var photo: StereoStill.Photo? { prepared?.quality == quality ? prepared : nil }
    @State private var difference: (selection: Comparison, error: StereoPixelError)?
    @State private var right = false
    @State private var mode = ViewMode.photo
    @State private var problem: String?
    @State private var compareFailed = false
    @State private var busy = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Button(action: back) { Label("Back", systemImage: "chevron.left") }
                    .keyboardShortcut(.cancelAction)
                Spacer()
                VStack(spacing: 3) {
                    Text("Pair \(still.index + 1)").font(.headline)
                    Text(String(format: "PTS   %.6f s", still.pts.seconds))
                        .font(StudioTheme.mono).foregroundStyle(StudioTheme.cyan)
                }
                .accessibilityElement(children: .combine)
                Spacer()
                Button {
                    quality = quality == .standard ? .maximum : .standard
                    problem = nil
                } label: {
                    Label("Max detail", systemImage: quality == .maximum ? "checkmark.circle.fill" : "circle")
                }
                .buttonStyle(StudioButton(selected: quality == .maximum, compact: true))
                .accessibilityValue(quality == .maximum ? "On" : "Off")
                .accessibilityHint("Switch HEIC quality. Maximum detail can produce a larger file.")
                .help("Encode at maximum quality. Check playback on the intended device.")
                Button("Save HEIC") {
                    if let photo { busy = !save(photo.data) }
                }
                .buttonStyle(StudioButton(prominent: true))
                .disabled(photo == nil)
                .accessibilityHint("Save both eyes of the reviewed photo without the movie or pose log.")
            }
            if let photo {
                controls
                picture(photo)
                measurement
                details(photo)
            } else {
                Spacer()
                if let problem {
                    Label(problem, systemImage: "exclamationmark.triangle").foregroundStyle(StudioTheme.amber)
                        .fixedSize(horizontal: false, vertical: true)
                } else {
                    ProgressView("Encoding and reopening both eyes…").frame(maxWidth: .infinity)
                }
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
        .task(id: quality) {
            guard photo == nil else { return }
            let selected = quality
            prepared = nil
            difference = nil
            compareFailed = false
            do {
                guard #available(macOS 26, visionOS 26, *) else { throw SpatialPhoto.Problem.unavailable }
                let ready = try await gate.run { [still] in try await still.prepare(quality: selected) }
                try Task.checkCancellation()
                if selected == quality { prepared = ready }
            } catch {
                if !Task.isCancelled, selected == quality { problem = error.localizedDescription }
            }
        }
        .alert("An export is already in progress", isPresented: $busy) {
            Button("OK") { busy = false }
        } message: { Text("Finish the other export, then save this photo.") }
    }

    private var controls: some View {
        HStack(spacing: 10) {
            ForEach(ViewMode.allCases, id: \.self) { option in
                Button(option.rawValue) { mode = option }
                    .buttonStyle(StudioButton(selected: mode == option, compact: true))
                    .accessibilityAddTraits(mode == option ? .isSelected : [])
            }
            Spacer()
            ForEach([false, true], id: \.self) { isRight in
                Button(isRight ? "Right" : "Left") { right = isRight }
                    .buttonStyle(StudioButton(selected: right == isRight, compact: true))
                    .accessibilityLabel(isRight ? "Right eye" : "Left eye")
                    .accessibilityAddTraits(right == isRight ? .isSelected : [])
            }
        }
    }

    private var current: StereoPixelError? {
        difference?.selection == Comparison(right: right, quality: quality) ? difference?.error : nil
    }

    private func picture(_ photo: StereoStill.Photo) -> some View {
        let original = right ? still.pair.right : still.pair.left
        let copy = right ? photo.decoded.right : photo.decoded.left
        let eye = right ? "Right eye" : "Left eye"
        return ZStack {
            Color.black
            switch mode {
            case .movie:
                Image(original, scale: 1, label: Text("\(eye), original movie picture"))
                    .resizable().aspectRatio(contentMode: .fit)
            case .photo:
                Image(copy, scale: 1, label: Text("\(eye), decoded HEIC photo"))
                    .resizable().aspectRatio(contentMode: .fit)
            case .difference:
                if let current {
                    Image(current.map, scale: 1, label: Text("\(eye), absolute RGB difference amplified \(StereoPixelError.gain) times"))
                        .resizable().aspectRatio(contentMode: .fit)
                        .overlay { locator(current) }
                } else if compareFailed {
                    Text("Pixel comparison unavailable").foregroundStyle(StudioTheme.amber)
                } else {
                    ProgressView("Comparing pixels…")
                }
            }
        }
        .frame(width: 640, height: 320)
        .clipShape(RoundedRectangle(cornerRadius: 16))
        .task(id: Comparison(right: right, quality: photo.quality)) {
            let eye = right
            guard current == nil else { return }
            compareFailed = false
            do {
                let error = try await gate.run { try await StereoPixelError.measure(original, copy) }
                try Task.checkCancellation()
                if right == eye, photo.quality == quality {
                    difference = (Comparison(right: eye, quality: photo.quality), error)
                }
            } catch {
                if !Task.isCancelled, right == eye, photo.quality == quality { compareFailed = true }
            }
        }
    }

    private var measurement: some View {
        HStack {
            Text(verbatim: "\(still.pair.left.width) × \(still.pair.left.height)")
            Spacer()
            if let current {
                Text(current.psnr.map { String(format: "PSNR  %.1f dB", $0) } ?? "Identical RGB")
                    .foregroundStyle(StudioTheme.cyan)
                Spacer()
                Text("Peak  \(current.peak)/255")
                Spacer()
            }
            Text(String(format: "%.2f MiB", Double(photo?.data.count ?? 0) / 1_048_576))
        }
        .font(StudioTheme.mono)
        .accessibilityElement(children: .combine)
    }

    private func locator(_ error: StereoPixelError) -> some View {
        GeometryReader { proxy in
            if error.peak > 0 {
                // Image and crop coordinates both start at the upper left.
                let scale = min(proxy.size.width / CGFloat(error.map.width), proxy.size.height / CGFloat(error.map.height))
                let x = CGFloat(error.peakX) + 0.5 - CGFloat(error.map.width) / 2
                let y = CGFloat(error.peakY) + 0.5 - CGFloat(error.map.height) / 2
                Circle().stroke(StudioTheme.amber, lineWidth: 2)
                    .frame(width: 18, height: 18)
                    .position(x: proxy.size.width / 2 + x * scale, y: proxy.size.height / 2 + y * scale)
                    .accessibilityHidden(true)
            }
        }
        .allowsHitTesting(false)
    }

    @ViewBuilder private func sample(_ label: String, _ image: CGImage, in crop: CGRect) -> some View {
        if let patch = image.cropping(to: crop) {
            VStack(spacing: 3) {
                Image(decorative: patch, scale: 1)
                    .resizable().interpolation(.none)
                    .frame(width: 74, height: 74)
                    .clipShape(RoundedRectangle(cornerRadius: 10))
                    .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(StudioTheme.stroke))
                Text(label)
            }.accessibilityHidden(true)
        }
    }

    private func details(_ photo: StereoStill.Photo) -> some View {
        let sparse = [still.pair, photo.decoded].contains { pair in
            pair.matches.count < 8 || pair.matches.count * 4 < pair.attemptedCount
        }
        return HStack(alignment: .top, spacing: 14) {
            if mode == .difference, let current {
                let rect = current.crop(side: 32)
                sample("Movie", right ? still.pair.right : still.pair.left, in: rect)
                sample("HEIC", right ? photo.decoded.right : photo.decoded.left, in: rect)
                sample("×\(StereoPixelError.gain)", current.map, in: rect)
            }
            VStack(alignment: .leading, spacing: 6) {
                if mode == .difference, let current {
                    if current.peak > 0 {
                        Text(verbatim: "Peak at  (\(current.peakX), \(current.peakY))")
                            .font(StudioTheme.mono).foregroundStyle(StudioTheme.amber)
                    }
                    Text("Absolute sRGB error ×\(StereoPixelError.gain). Scores use unscaled differences in this eye.")
                } else {
                    Text("Both views come from this movie pair. The HEIC uses a centered, parallel camera model.")
                }
                if sparse {
                    Text("Too few matches to check alignment.").foregroundStyle(StudioTheme.amber)
                } else if quality == .maximum {
                    Text("Larger file. Check device compatibility.").foregroundStyle(StudioTheme.amber)
                } else {
                    Text("The file excludes audio, time and poses.")
                }
            }
            .fixedSize(horizontal: false, vertical: true)
        }
        .font(StudioTheme.small).foregroundStyle(StudioTheme.muted)
    }
}
