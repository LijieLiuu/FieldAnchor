import AVFoundation
import Darwin
import Foundation

/// One fresh process per trial. The script checks equality of all rows,
/// including missing measurements, before printing the timing table.
@main
struct StereoScanBenchmark {
    private struct Failure: LocalizedError {
        let errorDescription: String?
        init(_ message: String) { errorDescription = message }
    }

    static func main() async {
        do {
            guard #available(macOS 26, *) else { throw Failure("Requires macOS 26 or later.") }
            try await run()
        } catch {
            FileHandle.standardError.write(Data("Stereo scan failed. \(error.localizedDescription)\n".utf8))
            exit(1)
        }
    }

    @available(macOS 26, *)
    private static func run() async throws {
        let args = CommandLine.arguments
        guard args.count == 6 else { throw Failure("Run bash Tools/stereo-scan.sh movie.mov") }
        let source = ScopedFile(URL(fileURLWithPath: args[1]))
        guard let asset = source.movieAsset else { throw MovieProblem.unsupported }
        let checked = try await TakeMovie.inspect(asset: asset)
        guard checked.format == .spatial,
              let track = try await asset.loadTracks(withMediaType: .video).first else {
            throw Failure("Choose a FieldAnchor spatial MOV.")
        }
        let width = Int(try await track.load(.naturalSize).width)
        let take = checked.take
        let frame = StereoMovieFrame(file: source, take: take, time: 0)
        let method = args[2]
        let start = DispatchTime.now().uptimeNanoseconds
        let rows: [StereoFrameSummary]
        let workers: Int
        switch method {
        case "scan":
            workers = StereoMovieFrame.workerLimit(width: width)
            rows = try await frame.scan()
        case "serial", "two":
            workers = method == "serial" ? 1 : 2
            rows = try await frame.scan(maximumInFlight: workers)
        #if COMPARE
        case "isolated":
            workers = 1
            rows = try await isolated(frame)
        #endif
        default: throw Failure("Unknown benchmark method.")
        }
        let elapsed = Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6
        // Darwin's process high-water mark is in bytes. Measure before CSV
        // formatting. This includes library caches and the loaded asset.
        var usage = rusage()
        guard getrusage(RUSAGE_SELF, &usage) == 0 else { throw Failure("Cannot measure peak RSS.") }
        guard let end = take.frames.last else { throw MovieProblem.duration }
        let count = (end.timeUs * 60_000 + 500_000) / 1_000_000
        guard rows.count == (count + 1_999) / 2_000,
              rows.enumerated().allSatisfy({ $0.offset == $0.element.index }) else { throw MovieProblem.duration }
        let total = rows.reduce(into: (candidates: 0, matches: 0, labels: 0)) { value, row in
            value.candidates += row.attemptedCount
            value.matches += row.matchedCount
            value.labels += row.depthCount
        }
        let bytes = MemoryLayout<StereoFrameSummary>.stride * rows.count
        let values = [method, args[3], args[4], String(workers), String(width), String(count), String(take.frames.count),
                      String(rows.count), String(elapsed), String(elapsed / Double(rows.count)),
                      String(usage.ru_maxrss), String(bytes), String(total.candidates), String(total.matches),
                      String(total.labels)]
        try Self.csv(rows).write(to: URL(fileURLWithPath: args[5]), atomically: true, encoding: .utf8)
        print(values.joined(separator: ","))
    }

    #if COMPARE
    /// Archived inspector with its original one-reader-per-frame path.
    /// Share the same replay and output reduction as the new scan.
    @available(macOS 26, *)
    private static func isolated(_ frame: StereoMovieFrame) async throws -> [StereoFrameSummary] {
        let replay = PreparedReplay(frame.take)
        var rows: [StereoFrameSummary] = []
        rows.reserveCapacity(frame.timing.count)
        var cursor = 0
        for index in 0..<frame.timing.count {
            let t = MovieFrameTime.poseTime(for: index)
            let query = ArchivedStereoMovieFrame(file: frame.file, take: frame.take, time: t)
            guard query.timing.index == index else { throw MovieProblem.duration }
            let pair = try await query.decode()
            let pose = replay.sample(at: t, cursor: &cursor)
            rows.append(StereoFrameSummary(index: index, pair: pair, pose: pose, parameters: replay.parameters))
        }
        return rows
    }
    #endif

    private static func csv(_ rows: [StereoFrameSummary]) -> String {
        var output = "index,time_us,event_index,state,decision,opacity,attempted,matched,ambiguous,"
            + "depth_labels,nonpositive,over_window,median_dx_px,p95_abs_dy_px,"
            + "dy_ge_2,dy_le_negative_2,median_dy_px\n"
        func optional(_ value: Double?) -> String { value.map { String($0) } ?? "" }
        for row in rows {
            let fields = [String(row.index), String(Int((row.poseSampleTime * 1e6).rounded())),
                          String(row.eventIndex), row.trackingState.rawValue, row.decision.rawValue,
                          String(row.opacity), String(row.attemptedCount), String(row.matchedCount),
                          String(row.ambiguousCount), String(row.depthCount), String(row.nonpositiveCount),
                          String(row.overWindowCount), optional(row.medianDisparity), optional(row.verticalP95),
                          String(row.positiveVerticalCount), String(row.negativeVerticalCount), optional(row.medianVertical)]
            output += fields.joined(separator: ",") + "\n"
        }
        return output
    }
}
