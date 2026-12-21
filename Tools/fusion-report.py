#!/usr/bin/env python3
"""Validate frozen fusion result invariants and build the portable offline viewer."""
import argparse
import csv
import itertools
import json
import math
from pathlib import Path

TOOLS = Path(__file__).resolve().parent
ROOT = TOOLS.parent / "BoxFieldLab" / "Docs" / "Measurements"
INPUTS = "optical noisy".split()
CONDITIONS = "zero short nominal long sparse occlusion clock mount bias outage late forceBias".split()
METHODS = ("hold velocity limited standard sustained adaptive integrated corrected biasAware "
           "cv45 inertial45 cv inertial cvBridge inertialBridge kalmanCVReset kalmanReset kalmanCV kalman").split()
FIELDS = ("queries paired angle_rms_deg point_rms_mm origin_rms_mm symmetric_rms_mm "
          "angle_peak_deg point_peak_mm angle_p95_deg point_p95_mm fallback predicting clipped").split()


TAILS = ("point_p95_mm point_peak_mm angle_p95_deg angle_peak_deg origin_p95_mm origin_peak_mm "
         "symmetric_p95_mm symmetric_peak_mm top_point_share peak_room peak_query_us peak_optical_age_us "
         "peak_fallback").split()


def require(value, message):
    if not value:
        raise ValueError(message)


def read(path):
    rows = {}
    with path.open(encoding="utf8", newline="") as f:
        for item in csv.DictReader(f):
            key = (item["room"], item["input"], item["condition"], item["method"])
            require(key not in rows, f"Duplicate result {key}")
            values = {k: float(v) for k, v in item.items() if k not in ("room", "input", "condition", "method") and v}
            require(all(math.isfinite(v) for v in values.values()), f"Nonfinite {key}")
            require(all(values[k] >= 0 for k in FIELDS), f"Negative input {key}")
            require(0 < values["paired"] <= values["visible"] <= values["queries"], f"Coverage {key}")
            for name in ("paired", "queries", "visible", "predicting", "fallback", "clipped", "rejected"):
                require(values[name].is_integer(), f"Fractional count {key}")
            require(max(values["clipped"], values["fallback"]) <= values["paired"], f"Pair counts {key}")
            for field, unit in [("point", "mm"), ("angle", "deg")]:
                peak = values[f"{field}_peak_{unit}"]
                for stat in ("p95", "rms"):
                    require(values[f"{field}_{stat}_{unit}"] <= peak, f"Peak {key}")
            require(values["origin_rms_mm"] <= values["symmetric_rms_mm"], f"Geometry {key}")
            require(values["pose_delay_us"] == {"zero": 0, "short": 20000, "long": 80000}.get(key[2], 40000)
                    and values["gyro_delay_us"] == (35000 if key[2] == "late" else 5000), f"Delays {key}")
            rows[key] = values
    return rows


def verify(rows):
    expected = list(itertools.product([f"room{i}" for i in range(1, 7)], INPUTS, CONDITIONS))
    require(len(rows) == len(expected) * len(METHODS), "Expected all six rooms and all methods")
    for case in expected:
        group = {method: rows[case + (method,)] for method in METHODS}
        require(len({(v["paired"], v["queries"]) for v in group.values()}) == 1, f"Unpaired {case}")
        if case[1:] == ("optical", "zero"):
            require(group["hold"]["point_peak_mm"] == group["hold"]["angle_peak_deg"] == 0, f"Hold control {case}")
        for a, b in [("cv45", "inertial45"), ("cv", "inertial"), ("cvBridge", "inertialBridge"),
                     ("kalmanCVReset", "kalmanReset"), ("kalmanCV", "kalman")]:
            for col in ("fallback", "angle_rms_deg", "angle_peak_deg", "angle_p95_deg"):
                require(group[a][col] == group[b][col], f"Unmatched {a}/{b} {col} {case}")
        for method in METHODS[6:]:
            v = group[method]
            if case[2] == "late":
                require(v["fallback"] == v["paired"], f"Stale sensor {method} {case}")
                require(all(v[k] == group["adaptive"][k] for k in FIELDS if k != "fallback"), f"Fallback {method} {case}")
            if method.startswith("kalman"):
                require(0 <= v["above99"] <= v["above95"] <= v["updates"], f"Innovation tails {case}")
                require(0 <= v["lag_pairs"] <= v["updates"], f"Lag pairs {case}")
                require(v["lag_xy"]**2 <= v["lag_xx"] * v["lag_yy"] + 1e-6, f"Lag product {case}")


def read_tails(path, rows):
    """Match each tail to the frozen run. Never average per-room quantiles."""
    tables = {}
    with path.open(encoding="utf8", newline="") as f:
        for item in csv.DictReader(f):
            key = (item["rooms"], item["input"], item["condition"], item["method"])
            group = key[0]
            require(group in [*"123456", "123", "456"] and key not in tables, f"Unknown or duplicate {key}")
            samples = [rows[("room" + room, *key[1:])] for room in group]
            require(int(item["paired"]) == sum(r["paired"] for r in samples), f"Unpaired tails {key}")
            v = {k: float(item[k]) for k in TAILS}
            require(all(math.isfinite(x) and x >= 0 for x in v.values()), f"Invalid tail {key}")
            require(v["top_point_share"] <= 1 and v["peak_fallback"] in (0, 1), f"Peak record {key}")
            for name in TAILS[-4:]:
                require(v[name].is_integer(), f"Nonintegral peak detail {name} {key}")
            room = str(int(v["peak_room"]))
            require(room in group and v["peak_query_us"] >= 1_000_000, f"Peak time {key}")
            require(v["peak_optical_age_us"] >= samples[0]["pose_delay_us"], f"Noncausal age {key}")
            require(v["point_peak_mm"] == rows[("room" + room, *key[1:])]["point_peak_mm"], f"Peak room {key}")
            for metric in ["point", "angle", "origin", "symmetric"]:
                unit = "deg" if metric == "angle" else "mm"
                peak, p95, rms = (f"{metric}_{s}_{unit}" for s in ("peak", "p95", "rms"))
                require(v[p95] <= v[peak] and max(r[rms] for r in samples) <= v[peak], f"Peak bound {key}")
                if metric in ("point", "angle"):
                    require(v[peak] == max(r[peak] for r in samples), f"Peak mismatch {key}")
                    require(min(r[p95] for r in samples) <= v[p95] <= max(r[p95] for r in samples),
                            f"Quantile mismatch {key}")
            tables[key] = v
    for key, result in tables.items():
        group = key[0]
        if len(group) == 1:
            continue
        for field in TAILS[:8]:
            values = [tables[(room, *key[1:])][field] for room in group]
            expected = max(values)
            minimum = expected if "peak" in field else min(values)
            require(minimum <= result[field] <= expected, f"Invalid pool {field} {key}")
    require(len(tables) == 8 * len(INPUTS) * len(CONDITIONS) * len(METHODS), "Missing pooled trials")
    return tables


def report(rows, tails):
    # Embed numbers only. All labels are fixed by the template. No network
    # requests or access to local files are needed when viewing the result.
    payload = []
    for (room, signal, trial, method), row in rows.items():
        values = [int(row[k]) if row[k].is_integer() else row[k] for k in FIELDS]
        payload.append([int(room[-1]), INPUTS.index(signal), CONDITIONS.index(trial), METHODS.index(method), *values])
    distributions = []
    for (rooms, signal, trial, method), row in tails.items():
        values = [int(row[k]) if row[k].is_integer() else row[k] for k in TAILS]
        distributions.append([int(rooms), INPUTS.index(signal), CONDITIONS.index(trial), METHODS.index(method), *values])
    template = TOOLS / "FusionReport.html"
    html = template.read_text(encoding="utf8")
    require(html.count("/*MEASUREMENTS*/") == 1, "Unexpected template")
    data = dict(inputs=INPUTS, trials=CONDITIONS, methods=METHODS, fields=FIELDS, rows=payload,
                tailFields=TAILS, tails=distributions)
    return html.replace("/*MEASUREMENTS*/", json.dumps(data, separators=(",", ":"), allow_nan=False))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--input", type=Path, default=ROOT / "fusion.csv")
    parser.add_argument("--tails", type=Path, default=ROOT / "fusion-tails.csv")
    parser.add_argument("--output", type=Path, help="New self-contained HTML file")
    args = parser.parse_args()
    rows = read(args.input)
    verify(rows)
    tails = read_tails(args.tails, rows)
    print(f"{len(rows):,} matched rows and {len(tails):,} sample distributions validated across six recordings")
    if args.output:
        page = report(rows, tails)
        with args.output.open("x", encoding="utf8") as f:
            f.write(page)


if __name__ == "__main__":
    main()
