// Compile beside FusionBenchmark.swift with -D SOURCE_ORDER. The schedule
// changes only which IMU packets have arrived. All solver times remain in µs.
import Foundation

private struct ScheduleError: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

private struct Event {
    let time: Int
    let poses: Int
    let rates: Int
    let query: Int?  // nil for optical corrections
}

private struct Schedule {
    private var rows: ArraySlice<Substring>

    init(_ file: URL) throws {
        let limit = 8_000_000
        let info = try file.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
        guard info.isRegularFile == true, let size = info.fileSize, size > 0, size <= limit
        else { throw ScheduleError("Expected a small, regular schedule file.") }
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        guard let data = try handle.read(upToCount: limit + 1), data.count == size,
              let text = String(data: data, encoding: .ascii)
        else { throw ScheduleError("Cannot read the ASCII schedule.") }
        rows = text.split(maxSplits: 100_000, omittingEmptySubsequences: false, whereSeparator: \.isNewline)[...]
        guard rows.popFirst() == "room,phase,time_us,pose_count,imu_count"
        else { throw ScheduleError("Unexpected schedule header.") }
        if rows.last == "" { rows.removeLast() }
    }

    // Reconstruct every event, including the warm-up, independently of the
    // supplied rows. A stricter clock may omit only a packet tied on this grid.
    mutating func events(_ room: Int, _ data: TUMVisualInertial) throws -> [Event] {
        var result = [Event]()
        var poses = 0, available = 0
        func consume(_ time: Int, query: Int?) throws {
            let phase = query == nil ? "correction" : "query"
            let cutoff = time - 5_000
            while available < data.gyro.count, data.gyro[available].time <= cutoff { available += 1 }
            let tie = available > 0 && data.gyro[available - 1].time == cutoff
            let expected = "\(room),\(phase),\(time),\(poses),"
            guard let line = rows.popFirst(), line.hasPrefix(expected),
                  let rates = Int(line.dropFirst(expected.count)), line == expected + String(rates),
                  rates >= (result.last?.rates ?? 0), rates == available || (tie && rates == available - 1)
            else { throw ScheduleError("Unexpected event or IMU prefix at \(expected) grid count \(available).") }
            result.append(Event(time: time, poses: poses, rates: rates, query: query))
        }

        for (index, pose) in data.optical.enumerated() {
            while poses < data.optical.count, data.optical[poses].time <= pose.time - 40_000 {
                let delivery = data.optical[poses].time + 40_000
                poses += 1
                try consume(delivery, query: nil)
            }
            try consume(pose.time, query: index)
        }
        return result
    }

    var complete: Bool { rows.isEmpty }
}

private func replay(_ data: TUMVisualInertial, _ optical: [TUMVisualInertial.Pose],
                    events: [Event], label: String) throws {
    var pipeline = FusionBenchmark.Pipeline(trial: .nominal)
    let format = FusionBenchmark.Trace(label)
    var poses = [TUMVisualInertial.Pose]()
    var rates = [BodyRateHistory.Sample]()
    for event in events {
        if event.query == nil { poses.append(optical[poses.count]) }
        while rates.count < event.rates { rates.append(data.gyro[rates.count]) }
        pipeline.deliver(poses, rates, through: event.time)
        let cursor = pipeline.cursor
        guard cursor.poses == event.poses, cursor.rates == event.rates,
              cursor.poseTime == poses.last?.time, cursor.rateTime == rates.last?.time else {
            throw ScheduleError("\(label) at \(event.time) us consumed a different prefix: \(cursor).")
        }
        guard let index = event.query, event.time >= 1_000_000 else { continue }
        guard let poseTime = cursor.poseTime, let imuTime = cursor.rateTime, poses.count >= 2
        else { throw ScheduleError("Incomplete warm-up in \(label) at \(event.time) us.") }
        let states = pipeline.filters.map { $0.sample(at: Double(event.time) * 1e-6) }
        let (visible, temporary) = format.masks(states)
        let fields = "\(label),\(event.time),\(cursor.poses),\(poseTime),\(cursor.rates),\(imuTime),\(visible),\(temporary)"
        guard states.allSatisfy(\.hasPose) else { print(fields + ",,,,,,"); continue }
        let answers = pipeline.estimates(event.time, states: states)
        format.emit(fields, answers, truth: FusionBenchmark.Estimate(data.optical[index]))
    }
}

@main enum SourceOrder {
    static func main() {
        do {
            let args = CommandLine.arguments
            guard args.count == 3 else { throw ScheduleError("Usage: runner DATA_DIR SCHEDULE.csv") }
            let folder = URL(fileURLWithPath: args[1], isDirectory: true)
            var schedule = try Schedule(URL(fileURLWithPath: args[2]))
            let runs = try (4...6).map { room in
                let data = try TUMVisualInertial(folder: folder, room: room)
                return (room, data, try schedule.events(room, data))
            }
            guard schedule.complete else { throw ScheduleError("Extra rows after room 6.") }
            print(FusionBenchmark.Trace.header)
            for (room, data, events) in runs {
                try replay(data, data.optical, events: events, label: "\(room),optical")
                let noisy = data.noisy(seed: 81_200 + UInt64(room))
                try replay(data, noisy, events: events, label: "\(room),noisy")
            }
        } catch {
            FileHandle.standardError.write(Data("Source order replay failed: \(error.localizedDescription)\n".utf8))
            exit(1)
        }
    }
}
