#!/usr/bin/env python3
"""Does rounding the source timestamps change the available IMU measurements?

Without arguments, recheck the archived sensitivity calculation. To rerun the
experiment on macOS, use fusion.sh with the room extracts and a nominal trace.
Keep the full per-query data local.
"""
import argparse
from array import array
from contextlib import ExitStack
from bisect import bisect_right
import csv
from decimal import Decimal
import filecmp
from itertools import zip_longest
import math
from pathlib import Path
import subprocess
import sys

TOOLS = Path(__file__).resolve().parent
HEADER = "room,phase,time_us,pose_count,imu_count"
METHODS = ("velocity", "adaptive", "kalmanCV", "kalman")
TABLES = TOOLS.parent / "BoxFieldLab/Docs/Measurements"
CUTS = ("room input query_us late_ns decimal_age_us grid_kalmanCV_mm decimal_kalmanCV_mm "
        "grid_kalman_mm decimal_kalman_mm").split()


def require(condition, message):
    if not condition:
        raise ValueError(message)


def timestamps(path):
    with path.open(encoding="utf-8", newline="") as f:
        reader = csv.reader(f, strict=True)
        require(next(reader)[0] == "Time", f"Missing time column in {path.name}")
        return [Decimal(row[0]) for row in reader]


def events(source, room):
    base = f"dataset-room{room}_512_16"
    pose = timestamps(source / (base + "_gt.csv"))
    imu = timestamps(source / (base + ".csv"))
    origin = float(pose[0])

    def ticks(times):
        # Match TUMVisualInertial's binary64 input and nearest µs grid.
        delta = ((float(t) - origin) * 1e6 for t in times)
        return [int(t + (0.5 if t >= 0 else -0.5)) for t in delta]

    camera, rates = ticks(pose), ticks(imu)
    # Correct first if a delivery and a scoring time share a tick.
    order = sorted((now + lag, phase, pose[i] + Decimal(lag).scaleb(-6))
                   for i, now in enumerate(camera)
                   for phase, lag in (("query", 0), ("correction", 40_000))
                   if now + lag <= camera[-1])
    previous = None
    for now, phase, raw in order:
        require(previous is None or previous <= raw, "Changing event order lies outside this test")
        previous = raw
        count = bisect_right(camera, now - 40_000)
        require(count == bisect_right(pose, raw - Decimal("0.04")), "Optical eligibility changed")
        a = bisect_right(rates, now - 5_000)
        b = bisect_right(imu, raw - Decimal("0.005"))
        tie = a > 0 and rates[a-1] == now - 5_000
        require(a == b or (tie and a == b + 1), "Expected only a one-packet difference at a tie")
        late = (imu[a-1] + Decimal("0.005") - raw) * 1_000_000 if a != b else Decimal(0)
        # Retain both expected sample times, independently of the Swift cursor.
        yield [room, phase, now, count], a, b, tie, late, rates[b-1] if b else None


def schedules(source, out):
    edits = {}
    with ExitStack() as stack:
        def output(name):
            f = stack.enter_context((out / name).open("x", encoding="ascii"))
            print(HEADER, file=f)
            return f

        grid, decimal, corrections = (output(f"{n}.csv") for n in ("grid", "decimal", "corrections"))
        for room in (4, 5, 6):
            ties = {"correction": 0, "query": 0}
            late = {k: [] for k in ties}
            for event, a, b, tie, delayed, stamp in events(source, room):
                print(*event, a, sep=",", file=grid)
                print(*event, b, sep=",", file=decimal)
                _, phase, now, _ = event
                print(*event, b if phase == 'correction' else a, sep=",", file=corrections)
                if phase == "query" and now < 1_000_000:
                    require(a == b, "Unexpected warm-up difference")
                    continue
                ties[phase] += tie
                if delayed:
                    late[phase].append(delayed)
                    if phase == "query":
                        ns = delayed * 1000
                        require(stamp is not None and int(ns) == ns, "Missing sample or nonintegral delay in ns")
                        edits[str(room), str(now)] = (str(b), str(stamp), int(ns))
            for phase, values in late.items():
                print(f"Room {room} {phase} | ties {ties[phase]}, late {len(values)}, "
                      f"largest lead {max(values, default=0):.3f} us")
    return edits


def stats(values):
    # The caller orders each column once for both the ranks and the tail check.
    n = len(values)
    total = math.fsum(e * e for e in values)
    return (math.sqrt(total / n), values[(95 * n - 1) // 100], values[-1],
            math.fsum(v*v for v in values[-math.ceil(n / 100):]) / total)


def compare(folder, edits):
    # Keep excluded queries in the join and require identical coverage.
    # Scores at unaffected queries must already be identical. Store only
    # the nominal columns and the sparse replacements, keeping row order.
    samples = {key: [array("d") for _ in METHODS] for key in ("optical", "noisy")}
    replacements = {signal: [] for signal in samples}
    changed = []
    with (folder / "grid-trace.csv").open() as a, (folder / "decimal-trace.csv").open() as b:
        for i, (grid, raw) in enumerate(zip_longest(csv.reader(a), csv.reader(b))):
            require(grid and raw and len(grid) == len(raw) == 15, f"Missing row at {i}")
            if i == 0:
                require(grid == raw, "Header changed")
                continue
            edit = edits.get((grid[0], grid[2]))
            if edit is None:
                # A query reads state without changing it. The corrections-only
                # run has already verified that its state matched the grid.
                require(grid == raw, f"Change away from an IMU cutoff at {grid[:3]}")
            else:
                count, stamp, late_ns = edit
                require(grid[:5] == raw[:5] and grid[7:11] == raw[7:11] and grid[13:] == raw[13:],
                        f"Schedule, optical estimate, mask or fallback changed at {grid[:3]}")
                require(raw[5:7] == [count, stamp] and int(count) == int(grid[5]) - 1 and
                        int(grid[6]) == int(grid[2]) - 5_000, f"Wrong IMU cursor at {grid[:3]}")
                require(raw[7] == "7" and raw[13:] == ["0", "0"], f"Unexpected cutoff state at {grid[:3]}")
                index = len(samples[grid[1]][0])
                replacements[grid[1]].append((index, grid[0], grid[2], tuple(map(float, raw[9:13]))))
                changed.append([*grid[:3], late_ns, int(grid[2]) - int(stamp),
                                grid[11], raw[11], grid[12], raw[12]])
            if grid[7] == "7":
                for column, error in zip(samples[grid[1]], grid[9:13]):
                    column.append(float(error))
            else:
                require(not any(raw[9:]), "Unpaired result")
    require(all(len(v) == len(edits) for v in replacements.values()), "Incomplete cutoff comparison")
    with (folder / "cutoffs.csv").open("x", newline="") as output:
        csv.writer(output, lineterminator="\n").writerows([CUTS, *changed])
    with (folder / "sensitivity.csv").open("x", newline="") as output:
        write = csv.writer(output, lineterminator="\n").writerow
        write(["input", "method", "paired", "changed", "max_delta_mm", "room", "query_us"] +
              [mode + "_" + key for mode in ("grid", "decimal")
               for key in ("rms_mm", "p95_mm", "peak_mm", "top_one_percent_share")])
        for signal, columns in samples.items():
            updates = replacements[signal]
            print(f"{signal} | {len(updates)} changed IMU prefixes")
            for j, method in enumerate(METHODS):
                values = columns[j]
                revised = values[:]
                changes = []
                for index, room, when, errors in updates:
                    revised[index] = errors[j]
                    changes.append((abs(values[index] - errors[j]), room, when))
                require(all(math.isfinite(x) and x >= 0 for x in revised), f"Invalid {method} error")
                peak, room, when = max(changes, default=(0, "", ""))
                count = sum(delta > 0 for delta, _, _ in changes)
                grid, raw = sorted(values), sorted(revised)
                before, after = stats(grid), stats(raw)
                size = math.ceil(len(raw) / 100)
                require(grid[-size:] == raw[-size:],
                        f"Worst 1% changed for {method}. Revisit the tail-share calculation.")
                write([signal, method, len(raw), count, f"{peak:.9f}", room if peak else "", when if peak else ""] +
                      [f"{x:.9f}" for x in before + after])
                print(f"  {method:8} changed {count:2}   max {peak:.6f} mm   "
                      f"RMS {before[0]:.9f} -> {after[0]:.9f}")


def verify_summary(precision, cutoffs):
    """Apply just the changed squared residuals to the previous pooled RMS.

    This reconstruction needs neither the traces nor Apple frameworks. It
    cannot independently recover the percentile ranks from summary rows.
    """
    def table(path):
        with path.open(encoding="utf-8", newline="") as stream:
            return list(csv.DictReader(stream, strict=True))

    def close(a, b, tolerance, label):
        require(abs(float(a) - float(b)) <= tolerance, f"{label} differs: {a} vs {b}")

    pool = table(TABLES / "vi-held-pool.csv")
    summary = table(precision)
    updates = table(cutoffs)
    require(len(updates) == 18 and list(updates[0]) == CUTS and len(summary) == 8,
            "Incomplete timing study")
    seen = {}
    for signal in ("optical", "noisy"):
        changes = [r for r in updates if r["input"] == signal]
        times = {(r["room"], r["query_us"]): (int(r["late_ns"]), int(r["decimal_age_us"])) for r in changes}
        require(len(times) == len(changes) == 9 and all(0 < late < 1000 and age > 5000
                                                        for late, age in times.values()), "Invalid cutoff")
        require(all(sum(r == room for r, _ in times) == 3 for room in ("4", "5", "6")),
                "Wrong number of cutoffs by room")
        require(not seen or seen == times, "Sensor availability must be the same for both inputs")
        seen = times
        for method in METHODS:
            def match(rows):
                item, = (r for r in rows if r["input"] == signal and r["method"] == method)
                return item

            row, ref = match(summary), match(pool)
            n = int(row["paired"])
            require(n == int(ref["paired"]) == 44953, "Unexpected paired count")
            for key, target in (("rms_mm", "point_rms"), ("p95_mm", "point_p95"),
                                ("peak_mm", "point_peak"), ("top_one_percent_share", "top_1_pct_sse")):
                close(row["grid_" + key], ref[target], 6e-9, method + " grid " + key)
            before, after = float(row["grid_rms_mm"]), float(row["decimal_rms_mm"])
            tail = float(row["grid_p95_mm"])
            terms, deltas = [], []
            if method in ("kalmanCV", "kalman"):
                for r in changes:
                    x, y = (float(r[clock + "_" + method + "_mm"]) for clock in ("grid", "decimal"))
                    require(0 <= min(x, y) and max(x, y) < float(row["grid_peak_mm"]) and
                            math.isfinite(x + y) and (x-tail)*(y-tail) > 0, "Cutoff crossed p95 or peak")
                    terms.append((y - x) * (y + x))
                    deltas.append((abs(y - x), r["room"], r["query_us"]))
            delta, room, time = max(deltas, default=(0, "", ""))
            require(int(row["changed"]) == sum(d > 0 for d, _, _ in deltas) and
                    (row["room"], row["query_us"]) == (room, time), "Change count or maximum event differs")
            close(delta, row["max_delta_mm"], 5.01e-10, "Maximum absolute change")
            close(math.sqrt(before * before + math.fsum(terms) / n), after, 1.01e-9, "Updated RMS")
            for name in ("p95_mm", "peak_mm"):
                require(row["grid_" + name] == row["decimal_" + name], "Unexpected change to " + name)
            # The full sorted runs had the same top-450 sum of squares. A new
            # denominator still changes its share. Allow for 9-place rounding.
            share = float(row["grid_top_one_percent_share"]) * (before / after) ** 2
            close(share, row["decimal_top_one_percent_share"], 3e-9, "Updated tail share")
    print("Reconstructed 8 pooled RMS results from 18 changed IMU prefixes and checked the reported tails.")


def main():
    if len(sys.argv) == 1:
        verify_summary(TABLES / "fusion-precision.csv", TABLES / "fusion-cutoffs.csv")
        return
    parser = argparse.ArgumentParser(description=__doc__)
    for name in ("source", "trace", "out", "runner"):
        parser.add_argument(name, type=Path)
    args = parser.parse_args()
    subprocess.run([sys.executable, "-EBO", "-X", "utf8", TOOLS / "audit-fusion-trace.py",
                    args.trace, "--source", args.source], check=True)
    args.out.mkdir(mode=0o700)
    edits = schedules(args.source, args.out)
    for variant in ("grid", "corrections", "decimal"):
        target = args.out / f"{variant}-trace.csv"
        with target.open("xb") as stream:
            subprocess.run([args.runner.resolve(), args.source, args.out / f"{variant}.csv"],
                           stdout=stream, check=True)
        if variant == "grid":
            require(filecmp.cmp(target, args.trace, shallow=False), "Staged replay differs from nominal trace")
        if variant == "corrections":
            require(filecmp.cmp(target, args.trace, shallow=False),
                    "Correction-only replay changed. Inspect the two traces before attributing query effects.")
            print("Correction-only trace identical.")
    compare(args.out, edits)
    verify_summary(args.out / "sensitivity.csv", args.out / "cutoffs.csv")


if __name__ == "__main__":
    try:
        main()
    except (OSError, ArithmeticError, ValueError, KeyError, IndexError, StopIteration,
            subprocess.CalledProcessError, csv.Error) as exc:
        sys.exit(f"IMU order test failed. {exc}")
