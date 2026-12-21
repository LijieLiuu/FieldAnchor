#!/usr/bin/env python3
"""Recompute the paired rotation study from four summary tables and one replay, without Swift."""
import argparse
import csv
import itertools
import math
import re
import statistics
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1] / "BoxFieldLab/Docs/Measurements/returns"
# Unique timestamps and eligible disjoint trials for the frozen optical recordings.
TRACKS = {"fr2_rpy": (32989, 54), "fr2_360_hemisphere": (27174, 44), "fr2_pioneer_360": (21820, 35),
          "fr3_long_office_household": (8710, 42), "fr3_walking_static": (2483, 12), "fr3_walking_rpy": (3062, 15)}
FRESH = "original memory supported sustained standard".split()
SYNTH = "original capped skipped reset memory supported".split()
INPUTS, GAPS, PHASES = ["recorded", "perturbed"], ["120", "180", "230"], ["silent", "return", "settled"]
METRICS = [k + s for k in ("angle", "point") for s in ("RMS", "P95", "P99", "Peak")]


def require(ok, note):
    if not ok:
        raise ValueError(note)


def scores(row, where):
    n = row["visible"]
    require(0 <= row["temporary"] <= n == row["queries"] and n > 0, f"{where} invalid coverage")
    for k in METRICS:
        require(re.fullmatch(r"[0-9]{1,6}\.[0-9]{6}", row[k]), f"{where} invalid {k}")
        row[k] = float(row[k])
    # Nearest-rank order statistics bound the sum of squares even without the raw samples.
    a, b = (95*n - 1)//100, (99*n - 1)//100
    for k in ("angle", "point"):
        rms, p, q, top = (row[k+s] for s in ("RMS", "P95", "P99", "Peak"))
        require(p <= q <= top and (a < b or p == q) and (b < n-1 or q == top), f"{where} {k} ranks")
        lo = math.sqrt(((b-a)*p*p + (n-1-b)*q*q + top*top) / n)
        hi = math.sqrt(((a+1)*p*p + (b-a)*q*q + (n-1-b)*top*top) / n)
        require(lo - 1.01e-6 <= rms <= hi + 1.01e-6, f"{where} impossible {k} RMS")
    require(row["anglePeak"] <= 180.00001, f"{where} exceeds the shortest arc")


def load(path, keys, cases, policies, extra=""):
    keys = keys.split()
    counts = extra.split() + ["queries", "visible", "temporary"]
    groups = {key: {} for key in cases}
    with path.open(newline="", encoding="utf-8") as handle:
        reader = csv.DictReader(handle, strict=True)
        require(reader.fieldnames == keys + ["policy"] + counts + METRICS, f"{path.name} unexpected header")
        for item in reader:
            where = f"{path.name} line {reader.line_num}"
            require(None not in item and None not in item.values(), f"{where} row width")
            key, policy = tuple(item[k] for k in keys), item["policy"]
            require(key in groups and policy in policies, f"{where} unknown condition or policy")
            require(policy not in groups[key], f"{where} duplicate row")
            for k in counts:
                require(re.fullmatch(r"[0-9]{1,8}", item[k]), f"{where} invalid {k}")
                item[k] = int(item[k])
            scores(item, where)
            groups[key][policy] = item
    for key, group in groups.items():
        require(set(group) == set(policies), f"{path.name} missing policy for {key}")
    return groups


def same(a, b):
    return all(a[k] == b[k] for k in METRICS)


def deltas(pairs, policy, metric):
    return [round(row[policy][metric] - row["original"][metric], 6) for row in pairs]


def gain(pairs, policy, metric):
    def mean(model):
        return statistics.mean(row[model][metric] for row in pairs)
    require(mean("original") > 0, f"Zero baseline for {metric}")
    return 100 * (1 - mean(policy) / mean("original"))


def report(ties, pairs):
    print(f"{ties} ties, {len(pairs)} return conditions. RMS in degrees and mm. Gains compare mean condition RMS.")
    point_pool = {}
    for policy in FRESH:
        rows = [row[policy] for row in pairs]
        n = sum(x["visible"] for x in rows)
        print(f"  {policy:9} {n} visible, {sum(x['different'] for x in rows)} changed", end="")
        for k in ("angleRMS", "pointRMS"):
            macro = statistics.mean(x[k] for x in rows)
            pooled = math.sqrt(sum(x[k]**2 * x["visible"] for x in rows) / n)
            if k == "pointRMS":
                point_pool[policy] = pooled
            print(f"  {k} macro {macro:.6f} ({gain(pairs, policy, k):+.3f}%), pooled {pooled:.6f}", end="")
        print()
    for policy in ("memory", "supported"):
        for k in ("angleRMS", "angleP95", "anglePeak", "pointRMS", "pointPeak"):
            ds = deltas(pairs, policy, k)
            print(f"  {policy} {k} lower {sum(d < 0 for d in ds)}, higher {sum(d > 0 for d in ds)}, max change {max(ds):+.6f}")
        require(gain(pairs, policy, "angleRMS") >= 5 and point_pool[policy] <= point_pool["original"],
                f"{ties} {policy} failed the macro angle gain or pooled point gate")
        require(max(deltas(pairs, policy, "angleP95")) <= 0.5 and max(deltas(pairs, policy, "anglePeak")) <= 2,
                f"{ties} {policy} failed the measured tail gates")
    for k, values in (("recording", TRACKS), ("input", INPUTS), ("gapMS", GAPS)):
        for value in values:
            part = [row for row in pairs if row["original"][k] == value]
            print(f"  supported {k} {value} gains {gain(part, 'supported', 'angleRMS'):+.3f}% angle, "
                  f"{gain(part, 'supported', 'pointRMS'):+.3f}% point")
    for recording in TRACKS:
        others = [row for row in pairs if row["original"]["recording"] != recording]
        print(f"  supported without {recording} {gain(others, 'supported', 'angleRMS'):+.3f}% angle")
    require(round(gain(pairs, "supported", "angleRMS"), 2) == 6.79, f"{ties} changed supported return-angle gain")
    require(round(gain(pairs, "memory", "angleRMS"), 2) == 18.05, f"{ties} changed memory return-angle gain")


def fresh(root, ties, shared):
    cases = itertools.product([ties], TRACKS, INPUTS, GAPS, "01", PHASES)
    groups = load(root / (ties + ".csv"), "ties recording input gapMS withheld phase", cases, FRESH,
                  "samples trials crossings different")
    pairs, totals = [], [0, 0, 0]
    for key, row in groups.items():
        _, recording, _, gap, lost, phase = key
        base = row["original"]
        require(base["different"] == 0, f"{key} changed original")
        common = shared.setdefault((recording, gap, phase), base["queries"])
        if lost == "1":
            totals[PHASES.index(phase)] += common
        temporary = shared.setdefault((recording, gap, phase, lost), base["temporary"])
        for policy, result in row.items():
            require((result["samples"], result["trials"]) == TRACKS[recording], f"{key} changed trial design")
            require(result["crossings"] == result["trials"] * int(lost), f"{key} trigger count")
            require(result["queries"] == common and result["temporary"] == temporary, f"{key} unpaired")
            if lost == "0" or phase != "silent":
                require(result["temporary"] == 0, f"{key} unexpected temporary loss")
            different = result["different"]
            require(different <= common and (different or same(result, base)), f"{key} invalid changed count")
            if policy in ("memory", "supported") and (lost == "0" or phase == "silent"):
                require(different == 0, f"{key} {policy} changed a control")
        require(row["supported"]["different"] <= row["memory"]["different"], f"{key} unsupported changes")
        if lost == "1" and phase == "return":
            pairs.append(row)
    require(totals == [49974, 70176, 140426], f"{ties} silent, return or settled coverage")
    require(sum(row["supported"]["different"] for row in pairs) == 4658, f"{ties} changed return count")
    report(ties, pairs)
    return {key[1:]: group for key, group in groups.items()}


def synthetic(root, challenge):
    name = "challenge" if challenge else "turns"
    moving = "continue stopBefore stopAfter turnBack reverse restartBack reverseStop partial switchAxis".split()
    speeds = ["0.0", "0.4", "1.0", "2.0"]
    design = [("y", speed) for speed in speeds]
    if challenge:
        design = [("y", "0.2")] + [("x", speed) for speed in speeds + ["0.2"]]
    cases = ((axis, motion, hz, speed, gap, delay, impulse) for axis, speed in design
             for motion in (["still", "nudge", "pickup"] if speed == "0.0" else moving)
             for hz, gap, delay, impulse in itertools.product(["30", "100"], ["120", "200", "240"],
                                                            ["0", "40", "80"], ["0.0", "0.04"]))
    groups = load(root / (name + ".csv"), "axis motion hz speed gapMS delayMS impulse", cases, SYNTH)
    for key, row in groups.items():
        axis, motion, hz, _, _, _, impulse = key
        # One return per synthetic stream. The guard either retains or replaces memory.
        require(any(same(row["supported"], row[k]) for k in ("original", "memory")), f"{key} guard inconsistent")
        for result in row.values():
            require(result["queries"] == (int(hz)+3)//4 and result["temporary"] == 0, f"{key} wrong coverage")
            for s in ("RMS", "P95", "P99", "Peak"):
                require(result["point"+s] <= 81*math.radians(result["angle"+s]) + 0.0001, f"{key} lever bound")
            if motion == "still" and impulse == "0.0":
                require(result["anglePeak"] == result["pointPeak"] == 0, f"{key} static control moved")
            if axis == "y" and motion != "switchAxis" and impulse == "0.0":
                require(result["pointPeak"] < 0.0001, f"{key} on-axis point moved")
    print(f"{name} {len(groups)} paired scenarios. RMS diagnostic above 0.1°, gate violations above 0.5° P95 and 2° peak")
    for policy in SYNTH[1:]:
        counts = []
        for k, tolerance in (("angleRMS", 0.1), ("angleP95", 0.5), ("anglePeak", 2)):
            ds = deltas(groups.values(), policy, k)
            counts.append(sum(d > tolerance for d in ds))
        print(f"  {policy:9} RMS {counts[0]}, P95 {counts[1]}, peak {counts[2]}")
        if policy == "supported":
            require(counts[1:] == ([12, 0] if challenge else [0, 0]), f"{name} changed guard outcome")
        elif not challenge:
            require(any(counts[1:]), f"{policy} unexpectedly cleared the initial synthetic gates")
    if challenge:
        for axis in ("x", "y"):
            case = groups[(axis, "turnBack", "100", "0.2", "120", "80", "0.04")]
            a, b = case["original"], case["supported"]
            require(b["angleP95"] - a["angleP95"] > 1 and b["anglePeak"] == a["anglePeak"], "Lost angular counterexample")
            baseline = 0.967691 if axis == "x" else 0.967692
            points = (0.830435, 0.742332) if axis == "x" else (0.758647, 1.252194)
            require((a["angleP95"], b["angleP95"]) == (baseline, 1.978361), f"{axis} turnBack P95")
            require((a["angleRMS"], b["angleRMS"]) == (0.795615, 1.029714), f"{axis} turnBack angle RMS")
            require((a["pointRMS"], b["pointRMS"]) == points, f"{axis} turnBack endpoint effect")
            print(f"  {axis} turnBack " + ", ".join(f"{k} {a[k]:.6f} → {b[k]:.6f}" for k in METRICS))


def check_plant(path):
    expected = {11432499: (11192500, 11422500), 11432500: (11202600, 11432500),
                11462499: (11222500, 11452500), 11462500: (11422500, 11462500),
                11582600: (11542500, 11582600)}
    pairs = {}
    with path.open(newline="", encoding="utf-8") as handle:
        reader = csv.DictReader(handle, strict=True)
        require(reader.fieldnames == "policy timeUs latestSourceUs latestEventUs decision angleDegrees pointMM".split(),
                "Plant columns")
        for row in reader:
            require(None not in row and None not in row.values(), "Plant row width")
            tick, policy = int(row["timeUs"]), row["policy"]
            require(tick in expected and policy in SYNTH and (policy, tick) not in pairs, "Plant key")
            require((int(row["latestSourceUs"]), int(row["latestEventUs"])) == expected[tick] and
                    row["decision"] == "corrected", "Plant timing or decision")
            error = float(row["angleDegrees"]), float(row["pointMM"])
            require(0 <= error[0] <= 180 and 0 <= error[1] < 1000, "Plant errors")
            pairs[policy, tick] = error
    require(len(pairs) == len(SYNTH)*len(expected), "Incomplete Plant replay")
    for tick in expected:
        if tick <= 11462500:
            for policy in ("memory", "supported"):
                require(pairs[policy, tick] == pairs["original", tick], "Plant first correction changed")
    require(pairs["original", 11582600] == pairs["supported", 11582600] == (6.195056, 9.547429) and
            pairs["memory", 11582600] == (1.432929, 2.916497), "Plant counterexample changed")
    print("Plant clocks, first correction and 11.582600 s verified.")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("directory", nargs="?", type=Path, default=ROOT)
    root, shared = parser.parse_args().directory, {}
    first, last = (fresh(root, ties, shared) for ties in ("first", "last"))
    # Only the Freiburg 2 recordings have tied timestamps.
    changed = set()
    for key in first:
        for policy in FRESH:
            a, b = first[key][policy], last[key][policy]
            require(a["different"] == b["different"], f"{key} changed count across tie rules")
            if not same(a, b):
                changed.add(key[0])
    require(changed == {name for name in TRACKS if name.startswith("fr2_")}, "Inconsistent tie sensitivity")
    synthetic(root, False)
    synthetic(root, True)
    check_plant(root / "plant.csv")
    print("Tables verified. The supported policy fails the extended P95 gate.")
    print("The Swift run checks equality of each individual first return.")


if __name__ == "__main__":
    try:
        main()
    except (ValueError, OSError, csv.Error) as error:
        raise SystemExit(f"Return audit failed. {error}")
