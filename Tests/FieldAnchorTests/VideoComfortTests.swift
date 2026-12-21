import Foundation
import Testing
import VideoToolbox
@testable import FieldAnchor

/// Inject notifications at the portal boundary. macOS cannot reproduce
/// visionOS motion detection, presentation modes or VoiceOver announcements.
@Suite("Video comfort notifications", .serialized)
@MainActor
struct VideoComfortTests {
    @available(macOS 26, *)
    @Test func onlyThePresentingWindowCanInterruptAScrub() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".mov")
        defer { try? FileManager.default.removeItem(at: url) }
        // A tiny mono file suffices to exercise portal ownership and the
        // shared transport without requiring an MV-HEVC encoder.
        try await MovieIntegrityTests.write(nil, frames: [0, 2_000, 4_000], end: 6_000, to: url)
        let source = try TrackingScenario.hiddenStop.makeTake()
        let take = try SpatialTake(source: source.source, kind: source.kind, center: source.center,
                                   extent: source.extent, parameters: source.parameters,
                                   frames: Array(source.frames.prefix(4)))
        let studio = AppModel()
        defer { studio.disappear() }
        studio.install(PreparedReplay(take), name: "Portal", file: ScopedFile(url), format: .spatial)
        let movie = try #require(studio.movie)
        let first = UUID(), second = UUID()
        movie.claimPortal(first)
        studio.play()
        movie.reportComfort(.reducedImmersion, from: first, onPause: studio.pause)
        #expect(movie.comfortNotice == .reducedImmersion && studio.playing)
        movie.reportComfort(nil, from: first, onPause: studio.pause)
        #expect(movie.comfortNotice == nil && studio.playing)
        movie.reportComfort(.reducedImmersion, from: first, onPause: studio.pause)
        movie.releasePortal(first)
        movie.claimPortal(second)
        movie.reportComfort(.paused, from: first, onPause: studio.pause)
        #expect(movie.comfortNotice == nil && studio.playing)

        let drag = try #require(studio.beginScrub(in: studio.takeID))
        studio.scrub(to: 0.04, owner: drag)
        movie.reportComfort(.paused, from: second, onPause: studio.pause)
        movie.reportComfort(nil, from: second, onPause: studio.pause)
        studio.finishScrub(drag, at: 0.06)
        #expect(!studio.playing && movie.time == 0.04 && movie.comfortNotice == .paused)
        movie.releasePortal(second)
        movie.claimPortal(first)
        #expect(movie.comfortNotice == .paused)
        studio.play()
        #expect(studio.playing && movie.comfortNotice == nil)
        movie.close()
        movie.reportComfort(.paused, from: first) { Issue.record("Closed player accepted a stale event") }
        #expect(movie.comfortNotice == nil)
    }

    @available(macOS 26, *)
    @Test(.enabled(if: VTIsStereoMVHEVCEncodeSupported() && VTIsStereoMVHEVCDecodeSupported(),
                   "Requires stereo MV-HEVC encoding and decoding"))
    func pauseReturnsToTheNativePictureWithAReason() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".mov")
        defer { try? FileManager.default.removeItem(at: url) }
        try await ExternalStereoMovieTests.writeFixture(to: url)
        let clip = try await ExternalStereoMovie.open(ScopedFile(url))
        let preview = NativeClipPreview(clip, start: 3)
        try await preview.prepare()
        let movie = try #require(preview.movie)
        let owner = UUID()
        movie.claimPortal(owner)
        movie.reportComfort(.paused, from: owner, onPause: preview.stop)
        #expect(preview.stopped && preview.index == 3 && preview.movie == nil)
        #expect(preview.message?.title == "Playback paused")
        #expect(preview.message?.text == MoviePlayback.ComfortNotice.paused.rawValue)
        #expect(movie.portalOwner == nil && movie.player.currentItem == nil)
    }
}
