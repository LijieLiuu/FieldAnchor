import CoreMedia
import Foundation

/// The authored image containing an exact pose time. This does not measure
/// when AVPlayer or the display actually presented the image.
struct MovieFrameTime: Equatable, Sendable {
    static let fps: Int32 = 30
    static let timeScale: Int32 = 60_000

    let index: Int
    let count: Int
    let time: Double
    var pts: CMTime { CMTime(value: Int64(index), timescale: Self.fps) }
    // The author rounded each presentation sample to the nearest take tick.
    var poseSampleTime: Double { Self.poseTime(for: index) }
    // A drag can stop one representable value before the next event.
    // Do not round the displayed playhead up to an undelivered image.
    var playheadSeconds: Double { ReplayTime.elapsedSeconds(time) }
    var offsetMS: Double { max(0, playheadSeconds - poseSampleTime) * 1_000 }

    init(at time: Double, duration: Double) {
        self.time = min(duration, max(0, time))
        let seek = Self.seekTime(for: self.time, duration: duration)
        index = Int(seek.convertScale(Self.fps, method: .roundTowardNegativeInfinity).value)
        count = Self.frameCount(until: Self.timestamp(duration))
    }

    static func frameCount(until end: CMTime) -> Int {
        Int(end.convertScale(fps, method: .roundTowardPositiveInfinity).value)
    }

    static func poseTime(for index: Int) -> Double {
        Double(poseMicroseconds(for: Int64(index))) / 1_000_000
    }

    private static func poseMicroseconds(for index: Int64) -> Int64 {
        CMTime(value: index, timescale: fps).convertScale(1_000_000, method: .roundHalfAwayFromZero).value
    }

    /// Convert the moving player clock back to the author's microsecond grid.
    /// Rounding alone can select a new pose up to 5/6 µs before its image.
    /// Keep the original rational tick for deciding which interval owns it.
    static func replayTime(at tick: CMTime, duration: Double) -> Double {
        guard tick.isNumeric, tick.epoch == 0, tick > .zero else { return 0 }
        guard tick < timestamp(duration) else { return duration }
        let frame = tick.convertScale(fps, method: .roundTowardNegativeInfinity).value
        let first = poseMicroseconds(for: frame)
        let outside = min(poseMicroseconds(for: frame + 1), Int64((duration * 1_000_000).rounded()))
        // The pose for frame 2 starts at 66,667 µs, just after its exact
        // presentation start. Within a picture, consume elapsed ticks only.
        let elapsed = tick.convertScale(1_000_000, method: .roundTowardNegativeInfinity).value
        return Double(min(max(elapsed, first), outside - 1)) / 1_000_000
    }

    /// Both the author and player convert from the take's microsecond clock
    /// using the same rounding rule. CMTime(seconds:) can truncate a frame edge.
    static func timestamp(_ seconds: Double) -> CMTime {
        let microseconds = CMTime(value: Int64((seconds * 1_000_000).rounded()), timescale: 1_000_000)
        return CMTimeConvertScale(microseconds, timescale: timeScale, method: .roundHalfAwayFromZero)
    }

    /// The first authored PTS at or after a sensor event can be up to one
    /// frame away. Constrain a seek to the image containing the event so a
    /// rounded 60 kHz seek never leaks the next image before its pose.
    static func seekTime(for seconds: Double, duration: Double) -> CMTime {
        let t = min(max(0, seconds), duration)
        let us = ReplayTime.elapsedMicroseconds(t)
        // The renderer samples frame i at round(i / fps * 1e6) microseconds.
        let index = (2 * us + 1) * Int64(fps) / 2_000_000
        let lastTick = (index + 1) * Int64(timeScale / fps) - 1
        let tick = min(timestamp(t).value, lastTick, timestamp(duration).value - 1)
        return CMTime(value: max(0, tick), timescale: timeScale)
    }
}
