#!/usr/bin/env python3
"""Verify or rebuild the three selected Trace Inspector windows after --source-order.

Use only the two derived traces and cutoff table. The source-order runner
checks the full timelines separately. Accept .csv or .csv.gz files.
"""
import argparse
import csv
import gzip
import json
import math
from pathlib import Path
import sys

PAGE = Path(__file__).resolve().parent.parent / "BoxFieldLab/Docs/Media/Trace-Inspector.html"
MARKER = '<script type="application/json" id="evidence">'
# Relative microseconds, inclusive. Keep each window fixed across reruns.
# room: (first, focus, last)
WINDOWS = {4: (45_133_333, 45_700_000, 45_850_000),
           6: (39_450_000, 42_658_333, 42_708_333),
           5: (132_341_666, 132_400_000, 132_458_333)}
INPUTS = ("optical", "noisy")
METRICS = ("kalman_mm", "kalmanCV_mm", "adaptive_mm", "velocity_mm")


def require(condition, message):
    if not condition:
        raise ValueError(message)


def records(folder, name):
    path = folder / (name + ".csv")
    opener = open
    if not path.is_file():
        path = path.with_suffix(".csv.gz")
        opener = gzip.open
    with opener(path, "rt", encoding="utf-8", newline="") as stream:
        yield from csv.DictReader(stream, strict=True)


def extract(folder, name):
    chosen = {room: {} for room in WINDOWS}
    for r in records(folder, name):
        room, t = int(r["room"]), int(r["query_us"])
        start, _, end = WINDOWS[room]
        if not start <= t <= end:
            continue
        rows = chosen[room].setdefault(t, {})
        require(r["input"] in INPUTS and r["input"] not in rows, f"Unexpected input in room {room} at {t}")
        scores = [float(r[k]) if r[k] else None for k in METRICS]
        visible = r["visible_mask"] == "7"
        require(visible or r["visible_mask"] == "0", "Partial visibility in a selected window")
        require(all((v is not None and v >= 0 and math.isfinite(v)) if visible else v is None
                    for v in scores), "Unexpected score or missing value")
        require(r["kalman_fallback"] == r["kalmanCV_fallback"], "Fallback mismatch")
        fallback = r["kalman_fallback"] == "1"
        require(not fallback or (visible and scores[0] == scores[1] == scores[2]), "Incorrect fallback")
        status = ("missing" if not visible else "fallback" if fallback else
                  "temporary" if int(r["temporary_mask"]) else "scored")
        rows[r["input"]] = ((int(r["pose_us"]), int(r["imu_us"]), status), scores)
    return chosen


def build(folder):
    grid, raw = (extract(folder, name + "-trace") for name in ("grid", "decimal"))
    tie = WINDOWS[5][1]
    cuts = [r for r in records(folder, "cutoffs") if int(r["room"]) == 5 and int(r["query_us"]) == tie]
    require(len(cuts) == 2 and {r["input"] for r in cuts} == set(INPUTS), "Missing highlighted cutoff")
    late, = {int(c["late_ns"]) for c in cuts}
    require(0 < late < 1000, "Expected a late reading within one microsecond")
    cases = []
    for room, (_, focus, _) in WINDOWS.items():
        times = sorted(grid[room])
        require(len(times) == 15 and times == sorted(raw[room]), "Unexpected query window")
        rows = []
        for t in times:
            def sample(trace):
                values = trace[room][t]
                sensor, = {values[key][0] for key in INPUTS}
                return (*sensor, [values[key][1] for key in INPUTS])

            p, i, s, e = sample(grid)
            require(p + 40_000 <= t and i + 5_000 <= t, "Sensor unavailable at query")
            row = dict(t=t, p=p, a=p+40_000, i=i, s=s, e=e)
            if room == 5 and t == tie:
                pose, prior, status, errors = sample(raw)
                require((pose, status) == (p, s) and prior < i == t - 5_000, "Invalid tie")
                for c in cuts:
                    index = INPUTS.index(c["input"])
                    require(int(c["decimal_age_us"]) == t - prior and
                            float(c["grid_kalman_mm"]) == e[index][0] and
                            float(c["decimal_kalman_mm"]) == errors[index][0], "Cutoff data differs")
                row.update(di=prior, de=errors)
            else:
                require(grid[room][t] == raw[room][t], f"Unexpected clock difference in room {room} at {t}")
            rows.append(row)
        cases.append(dict(room=room, focus=times.index(focus), rows=rows))
    return dict(poseDelay=40_000, imuDelay=5_000, lateNS=late, cases=cases)


def compare_tables(folder):
    # This is a same-build regression check. A changed field needs review,
    # even when all the arithmetic is self-consistent in the fresh output.
    for fresh, reference in (("cutoffs", "fusion-cutoffs"), ("sensitivity", "fusion-precision")):
        actual = list(records(folder, fresh))
        archived = list(records(PAGE.parent.parent / "Measurements", reference))
        require(actual == archived, f"{fresh}.csv differs from {reference}.csv. Inspect the per-query results.")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("folder", type=Path, help="Output directory from fusion.sh --source-order")
    parser.add_argument("--output", type=Path, help="Write a new HTML file instead of comparing with the archive")
    parser.add_argument("--compare", action="store_true", help="Also compare all fields of both archived summaries")
    args = parser.parse_args()
    if args.compare:
        compare_tables(args.folder)
        print("Cutoff rows and sensitivity summaries match the archive.")
    data = build(args.folder)
    page = PAGE.read_text(encoding="utf-8")
    require(page.count(MARKER) == 1, "Expected one data block")
    head, payload = page.split(MARKER)
    old, tail = payload.split("</script>", 1)
    if args.output:
        encoded = json.dumps(data, separators=(",", ":"), allow_nan=False)
        with args.output.open("x", encoding="utf-8", newline="") as output:
            output.write(head + MARKER + encoded + "</script>" + tail)
    else:
        require(json.loads(old) == data, "Trace Inspector data differs from the selected queries")
        print("Trace Inspector matches all 90 query/input states, including the decimal cutoff.")


if __name__ == "__main__":
    try:
        main()
    except (OSError, ArithmeticError, ValueError, KeyError, TypeError, csv.Error) as exc:
        sys.exit(f"Trace Inspector check failed. {exc}")
