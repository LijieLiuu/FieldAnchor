#!/usr/bin/env python3
"""Reduce a 16-job reader trace to relative intervals. Exclude process, thread and file data."""
import csv
import math
import sys
import xml.etree.ElementTree as ET
from collections import Counter
from pathlib import Path

NAMES = {"Wait for movie reader": "wait", "Hold movie reader": "hold", "Read frame timing": "interval"}


def intervals(root):
    # xctrace can reuse earlier column values by reference.
    values = {element.get("id"): element.text for element in root.iter() if element.get("id")}

    def value(row, key):
        item = row.find(key)
        if item is None:
            raise ValueError(f"Expected column {key} in the single-process os-signpost table")
        return values[item.get("ref")] if "ref" in item.attrib else item.text

    if len(root.findall("./node")) != 1:
        raise ValueError("Expected exactly one signpost table")
    pending, seen, result = {}, set(), []
    for row in root.iter("row"):
        if row.find("subsystem") is None or value(row, "subsystem") != "io.github.lijieliuu.FieldAnchor":
            continue
        name = value(row, "signpost-name")
        if name not in NAMES:
            continue
        key = (name, value(row, "os-signpost-identifier"))
        t = int(value(row, "event-time"))
        kind = value(row, "event-type")
        if kind == "Begin" and key not in seen:
            seen.add(key)
            pending[key] = t
        elif kind == "End" and key in pending:
            start = pending.pop(key)
            if t <= start:
                raise ValueError(f"Invalid duration for {name}")
            result.append((start, t, NAMES[name]))
        else:
            raise ValueError(f"Unmatched {kind} for {name}")
    if pending:
        raise ValueError("Unfinished signposts")
    return sorted(result)


def report(rows):
    counts = Counter(name for _, _, name in rows)
    # 8 imported-file validations, 16 serial requests and 6 bursts of 16.
    # One quarter of the 112 requests are authored time comparisons.
    if counts["hold"] != 120 or counts["interval"] != 28 or not 0 < counts["wait"] <= 72:
        raise ValueError(f"Incomplete trace or unexpected workload. Observed {dict(counts)}")
    active = peak = 0
    for _, delta in sorted((time, change) for a, b, kind in rows if kind == "hold"
                           for time, change in ((a, 1), (b, -1))):
        active += delta
        peak = max(peak, active)
    if active or peak != 4:
        raise ValueError(f"Expected four simultaneous readers at peak, observed {peak}")
    print(f"Paired {counts['hold']} holds, {counts['wait']} waits and {counts['interval']} "
          f"frame intervals. Peak reader count {peak}.", file=sys.stderr)
    output = csv.writer(sys.stdout, lineterminator="\n")
    output.writerow(("sequence", "operation", "start_ns", "duration_ns"))
    for i, (start, end, kind) in enumerate(rows, 1):
        output.writerow((i, kind, start - rows[0][0], end - start))


def benchmark(text):
    # Instruments can mix framework diagnostics with target stdout. The driver
    # emits exactly one numeric record, only after all comparisons succeed.
    lines = text.splitlines()
    records = [line.split(",") for line in lines if line.partition(",")[0].isdecimal()]
    if len(records) != 1 or any("Reader burst failed." in line for line in lines):
        raise ValueError("Expected one successful benchmark record")
    row = records[0]
    if (len(row) != 10 or row[:4] != ["16", "6", "96", "144"] or int(row[8]) <= 0 or
            len(row[9]) != 64 or any(c not in "0123456789abcdef" for c in row[9])):
        raise ValueError("The profiled benchmark did not report successful picture comparisons")
    wall, median, p95, maximum = map(float, row[4:8])
    if not 0 < median <= p95 <= maximum <= wall or not math.isfinite(wall):
        raise ValueError("Invalid benchmark timing")
    print(f"Verified 144 pictures. Serial reference {row[9]}.", file=sys.stderr)


if __name__ == "__main__":
    try:
        if len(sys.argv) != 3:
            sys.exit("Use bash Tools/reader-burst.sh --trace new.trace standard.mov spatial.mov")
        benchmark(Path(sys.argv[2]).read_text())
        report(intervals(ET.parse(sys.argv[1])))
    except (ValueError, KeyError, TypeError, OSError, ET.ParseError) as error:
        sys.exit(f"Reader trace failed. {error}")
