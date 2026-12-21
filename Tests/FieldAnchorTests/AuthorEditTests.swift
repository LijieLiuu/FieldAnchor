import AVFoundation
import Foundation
import Testing
import VideoToolbox
@testable import FieldAnchor

@Suite("Authored movie edit lists", .serialized)
struct AuthorEditTests {
    /// Change playback via AVFoundation's edit list without touching the
    /// encoded pictures, raw presentation timestamps or embedded take.
    private enum Edit: CaseIterable {
        case identity, firstHalfSlowed, secondHalfSlowed, repeated, swapped

        func apply(to url: URL, duration: CMTime) throws {
            let editor = AVMutableMovie(url: url)
            let track = try #require(editor.tracks(withMediaType: .video).first)
            let whole = CMTimeRange(start: .zero, duration: duration)
            let half = CMTimeMultiplyByRatio(duration, multiplier: 1, divisor: 2)
            let first = CMTimeRange(start: .zero, duration: half)
            let second = CMTimeRange(start: half, duration: half)
            track.removeTimeRange(whole)
            switch self {
            case .firstHalfSlowed, .secondHalfSlowed:
                try #require(track.insertMediaTimeRange(self == .firstHalfSlowed ? first : second, into: whole))
            case .identity, .repeated, .swapped:
                try #require(track.insertMediaTimeRange(self == .swapped ? second : first, into: first))
                try #require(track.insertMediaTimeRange(self == .identity ? second : first, into: second))
            }
            try editor.writeHeader(to: url, fileType: .mov, options: [])
        }
    }

    @available(macOS 26, *)
    @Test(arguments: [TakeMovie.Format.standard, .spatial])
    func identicalSampleTablesCanConcealDifferentPlayback(_ format: TakeMovie.Format) async throws {
        if format == .spatial && !VTIsStereoMVHEVCEncodeSupported() { return }
        let source = try TrackingScenario.steadyOrbit.makeTake()
        let take = try SpatialTake(source: source.source, kind: source.kind, center: source.center,
                                   extent: source.extent, parameters: source.parameters,
                                   frames: Array(source.frames.prefix(13)))
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let original = folder.appendingPathComponent("Original.mov")
        try await TakeMovie(PreparedReplay(take), format: format, width: 320).write(to: original)
        #expect(try await TakeMovie.read(original) == take)
        let end = CMTime(value: 12, timescale: 30)
        for edit in Edit.allCases {
            let url = folder.appendingPathComponent("\(edit).mov")
            try FileManager.default.copyItem(at: original, to: url)
            try edit.apply(to: url, duration: end)
            let asset = TakeMovie.asset(url)
            let tracks = try await asset.loadTracks(withMediaType: .video)
            let track = try #require(tracks.first)
            try #require(try await asset.load(.duration) == end)
            try #require(try await track.load(.timeRange) == CMTimeRange(start: .zero, duration: end))
            let cursor = try #require(track.makeSampleCursor(presentationTimeStamp: .zero))
            for index in 0..<12 {
                try #require(cursor.presentationTimeStamp == CMTime(value: Int64(index), timescale: 30))
                try #require(cursor.stepInPresentationOrder(byCount: 1) == (index == 11 ? 0 : 1))
            }
            if edit == .identity {
                #expect(try await TakeMovie.read(url) == take)
            } else {
                await #expect(throws: MovieProblem.duration, "Unexpectedly accepted \(edit) in \(format)") {
                    _ = try await TakeMovie.inspect(asset: asset)
                }
            }
        }
    }
}
