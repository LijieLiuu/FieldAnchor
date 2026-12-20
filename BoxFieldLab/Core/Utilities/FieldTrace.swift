import os

/// Timelines are opt-in through Instruments. Only static operation names
/// are recorded. A fresh ID keeps overlapping windows and tasks distinct.
enum FieldTrace {
    private static let poster = OSSignposter(subsystem: "io.github.lijieliuu.FieldAnchor",
                                              category: .dynamicTracing)

    struct Interval {
        fileprivate let name: StaticString
        fileprivate let state: OSSignpostIntervalState

        func end() { poster.endInterval(name, state) }
    }

    static func begin(_ name: StaticString) -> Interval? {
        guard poster.isEnabled else { return nil }
        return Interval(name: name, state: poster.beginInterval(name, id: poster.makeSignpostID()))
    }
}
