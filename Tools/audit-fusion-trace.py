#!/usr/bin/env python3
"""Check nominal fusion queries against the stored study. Python 3.9+, no dependencies.

Use --source TUM_VI_DIR to reconstruct the expected query and both eligible
prefixes independently from the original timestamp columns.
"""
import argparse
from bisect import bisect_right
import csv
import gzip
import hashlib
import math
from pathlib import Path
import sys
from typing import NamedTuple

TABLES = Path(__file__).resolve().parent.parent / "BoxFieldLab/Docs/Measurements"
METHODS = ("velocity", "adaptive", "kalmanCV", "kalman")
ROOMS = (4, 5, 6)
INPUTS = ("optical", "noisy")
HEAD = ("room,input,query_us,pose_count,pose_us,imu_count,imu_us,visible_mask,temporary_mask,"
        "velocity_mm,adaptive_mm,kalmanCV_mm,kalman_mm,kalmanCV_fallback,kalman_fallback")


def check(ok, detail):
    if not ok:
        raise ValueError(detail)


def rows(name):
    with (TABLES / name).open(encoding="utf8", newline="") as stream:
        yield from csv.DictReader(stream, strict=True)


def lookup(data, **keys):
    match, = (r for r in data if all(r[k] == str(v) for k, v in keys.items()))
    return match


def close(value, row, key, digits=6):
    target = float(row[key])
    check(abs(value - target) <= 0.501 * 10 ** -digits,
          f"{row.get('method', '')} {key} differs. Computed {value}, stored {target}")


def times(path):
    with path.open(encoding="utf8", newline="") as stream:
        data = csv.reader(stream, strict=True)
        check(next(data, [None])[0] == "Time", f"Missing timestamp header in {path.name}")
        return [float(row[0]) for row in data]


def schedule(folder, room):
    base = f"dataset-room{room}_512_16"
    poses = times(folder / (base + "_gt.csv"))
    imu = times(folder / (base + ".csv"))
    origin = poses[0]

    def ticks(stamps):
        # Preserve the source binary64 clock and Swift's ties away from zero.
        delta = ((t - origin) * 1e6 for t in stamps)
        result = [int(t + (0.5 if t >= 0 else -0.5)) for t in delta]
        check(all(a < b for a, b in zip(result, result[1:])), f"Unordered source in room {room}")
        return result

    poses, imu = ticks(poses), ticks(imu)
    expected = []
    for now in poses:
        if now >= 1_000_000:
            i, j = bisect_right(poses, now - 40_000), bisect_right(imu, now - 5_000)
            check(i and j, f"Empty sensor history in room {room}")
            expected.append((now, i, poses[i-1], j, imu[j-1]))
    return expected


def clock_hash(values):
    digest = hashlib.sha256()
    for row in values:
        digest.update(("%d,%d,%d,%d,%d\n" % row).encode("ascii"))
    return digest.hexdigest()


class Query(NamedTuple):
    room: int
    now: int
    age: int
    visible: int
    temporary: int
    points: tuple
    fallback: tuple


def read_group(reader, room, signal, expected, receipt):
    result, clocks = [], []
    masks = hashlib.sha256()
    scores = hashlib.sha256()
    ident = f"Room {room} {signal}"
    for _ in range(int(receipt["queries"])):
        row = next(reader, [])
        where = f"{ident}, line {reader.line_num}"
        check(len(row) == 15 and row[:2] == [str(room), signal], f"Missing or reordered row at {where}")
        clock = tuple(map(int, row[2:7]))
        now, count, pose, samples, imu = clock
        check(count > 0 and samples > 0 and now >= 1_000_000 and pose + 40_000 <= now
              and imu + 5_000 <= now, f"Unavailable input at {where}")
        if expected is not None:
            check(clock == expected[len(clocks)], f"Wrong source prefix at {where}")
        clocks.append(clock)
        visible, temporary = map(int, row[7:9])
        check(0 <= visible <= 7 and temporary & visible == temporary, f"Bad mask at {where}")
        points = flags = ()
        if visible == 7:
            points = tuple(map(float, row[9:13]))
            check(all(0 <= x and math.isfinite(x) for x in points), f"Invalid point error at {where}")
            check(row[13] in ("0", "1") and row[14] in ("0", "1"), f"Bad fallback at {where}")
            # A swap between two non-peak queries can preserve RMS and p95
            # while changing how much error occurred during tracking loss.
            values = ",".join(f"{x:.2f}" for x in points)
            scores.update(f"{now},{values}\n".encode("ascii"))
            flags = (0, 0, int(row[13]), int(row[14]))
            for k in (2, 3):
                check(not flags[k] or points[k] == points[1], f"Fallback differs from adaptive at {where}")
        else:
            check(not any(row[9:]), f"Unpaired query contains estimates at {where}")
        masks.update((",".join((row[2], *row[7:9], *row[13:15])) + "\n").encode("ascii"))
        result.append(Query(room, now, now - pose, visible, temporary, points, flags))
    check(clock_hash(clocks) == receipt["schedule_sha256"], f"Clock sequence changed in {ident}")
    check(masks.hexdigest() == receipt["mask_sha256"], f"Coverage or fallback changed in {ident}")
    check(scores.hexdigest() == receipt[signal + "_mm_sha256"],
          f"Ordered point errors rounded to 0.01 mm differ in {ident}")
    if signal == "optical":
        for name, age in (("optical", [r[0] - r[2] for r in clocks]), ("IMU", [r[0] - r[4] for r in clocks])):
            age.sort()
            print(f"Room {room} {name} age in us. p50 {age[(len(age)-1)//2]}, "
                  f"p95 {age[math.ceil(len(age) * 0.95)-1]}, peak {age[-1]}")
    return result


def score(queries, signal, room, metrics, tails, pool):
    paired = [q for q in queries if q.points]
    n = len(paired)
    if room != 456:
        for bit, model in enumerate(("standard", "sustained", "adaptive")):
            row = lookup(metrics, room=f"room{room}", input=signal, method=model)
            for attr, column in (("visible", "visible"), ("temporary", "predicting")):
                check(sum((getattr(q, attr) >> bit) & 1 for q in queries) == int(row[column]),
                      f"{model} {attr} mask count in room {room}")
    for k, method in enumerate(METHODS):
        group = dict(input=signal, method=method)
        tail = lookup(tails, rooms=room, **group)
        ordered = sorted(paired, key=lambda q: q.points[k])
        peak = ordered[-1]
        errors = [q.points[k] for q in ordered]
        sse = math.fsum(x * x for x in errors)
        rms = math.sqrt(sse / n)
        check(sse > 0, f"No measured error in {group} room {room}")
        p95 = errors[(95 * n - 1) // 100]
        worst = errors[-math.ceil(n / 100):]
        share = math.fsum(x * x for x in worst) / sse
        fallbacks = [q.points[k] for q in paired if q.fallback[k]]
        event = (peak.room, peak.now, peak.age, peak.fallback[k])
        check(tuple(int(tail["peak_" + name]) for name in ("room", "query_us", "optical_age_us", "fallback")) == event,
              f"Peak event mismatch in {group} room {room}")
        close(p95, tail, "point_p95_mm")
        close(errors[-1], tail, "point_peak_mm")
        close(share, tail, "top_point_share", 8)
        if room == 456:
            row = lookup(pool, **group)
            for value, key in ((rms, "point_rms"), (p95, "point_p95"), (errors[-1], "point_peak"),
                               (share, "top_1_pct_sse"), (errors[-1] ** 2 / sse, "peak_sse")):
                close(value, row, key, 8)
            temporary = math.fsum(q.points[k] ** 2 for q in paired if q.temporary)
            print(f"{signal:7} {method:8} {n}/{len(queries)}   RMS {rms:7.3f}   p95 {p95:7.3f}   "
                  f"peak {errors[-1]:7.3f} mm   top 1% {share:.3%}   peak {errors[-1]**2 / sse:.3%}   temporary {temporary / sse:.3%}")
        else:
            row = lookup(metrics, room=f"room{room}", **group)
            check(int(row["queries"]) == len(queries), f"Query count in room {room}")
            close(rms, row, "point_rms_mm")
            close(p95, row, "point_p95_mm")
            close(errors[-1], row, "point_peak_mm")
        check(int(row["paired"]) == int(tail["paired"]) == n and int(row["fallback"]) == len(fallbacks),
              f"Eligibility or fallback mismatch in {group} room {room}")
        close(math.fsum(x*x for x in fallbacks), row, "fallback_sse" if room == 456 else "fallback_point_sse_mm2")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("trace", type=Path, help="CSV or compressed CSV from fusion.sh --trace")
    parser.add_argument("--source", type=Path, help="Directory of the original TUM VI room extracts")
    args = parser.parse_args()
    metrics = [r for r in rows("fusion.csv") if r["condition"] == "nominal"]
    tails = [r for r in rows("fusion-tails.csv") if r["condition"] == "nominal"]
    pool = list(rows("vi-held-pool.csv"))
    receipts = list(rows("fusion-arrivals.csv"))
    check([r["room"] for r in receipts] == ["4", "5", "6"], "Missing arrival schedule")
    grouped = {s: [] for s in INPUTS}
    opener = gzip.open if args.trace.suffix == ".gz" else open
    with opener(args.trace, "rt", encoding="utf8", newline="") as stream:
        reader = csv.reader(stream, strict=True)
        check(next(reader, []) == HEAD.split(","), "Expected the nominal fusion trace header")
        for room, receipt in zip(ROOMS, receipts):
            expected = schedule(args.source, room) if args.source else None
            if expected is not None:
                check(len(expected) == int(receipt["queries"]) and clock_hash(expected) == receipt["schedule_sha256"],
                      f"Source schedule changed in room {room}")
            for signal in INPUTS:
                queries = read_group(reader, room, signal, expected, receipt)
                score(queries, signal, room, metrics, tails, pool)
                grouped[signal].extend(queries)
        check(next(reader, None) is None, "Additional queries")
    for signal, queries in grouped.items():
        score(queries, signal, 456, metrics, tails, pool)
    print("Source timestamps checked independently." if args.source else
          "Used archived schedules. Add --source TUM_VI_DIR to derive them from source timestamps.")
    print("PASS. Schedules, masks, fallbacks, ordered point errors (0.01 mm) and pooled statistics match.")


if __name__ == "__main__":
    try:
        main()
    except (OSError, ArithmeticError, ValueError, IndexError, KeyError, EOFError, csv.Error) as exc:
        sys.exit(f"Fusion trace check failed. {exc}")
