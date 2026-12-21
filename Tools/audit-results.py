#!/usr/bin/env python3
"""Cross-check frozen measurement tables offline with Python 3.8+.

Recompute derived results, join comparable cells by ID and check coverage.
Only the recorded summaries are available here. No raw sensor or pixel data is replayed.
"""
import argparse
import csv
import hashlib
import math
import sys
from itertools import accumulate, product
from pathlib import Path
from statistics import median

DEFAULT = Path(__file__).resolve().parents[1] / "BoxFieldLab/Docs/Measurements"
WIDTHS = (320, 640, 1280, 1920)
INPUTS = ("optical", "noisy")


def check(condition, context):
    if not condition:
        raise ValueError(context)


def close(actual, expected, context, tolerance=1e-6):
    # Most exports round to six decimals. No relative tolerance for timestamps.
    check(abs(actual - expected) <= tolerance, f"{context}: got {actual}, expected {expected}")


def number(value):
    if value.isdecimal():
        return int(value)
    try:
        x = float(value)
    except ValueError:
        return value
    check(math.isfinite(x), f"Nonfinite value {value}")
    return x


def table(root, name, columns, expected, measures=None, convert=number):
    """Join by experiment IDs, never file order. Validate the complete design, including empty results."""
    rows = {}
    with (root / (name + ".csv")).open(encoding="utf-8", newline="") as source:
        data = csv.DictReader(source, strict=True)
        header = data.fieldnames
        check(header and len(set(header)) == len(header) and set(columns.split()) <= set(header), f"{name}: bad header")
        if measures is not None:
            check(set(header) == set(columns.split() + measures.split()), f"{name}: unexpected columns")
        for raw in data:
            check(None not in raw and None not in raw.values(), f"{name}:{data.line_num}: row width")
            row = {k: convert(v) for k, v in raw.items()}
            key = tuple(row[k] for k in columns.split())
            check(key not in rows, f"{name}: duplicate {key}")
            rows[key] = row
    if isinstance(expected, int):
        check(len(rows) == expected, f"{name}: expected {expected} IDs, found {len(rows)}")
    elif expected is not None:
        difference = set(expected) ^ rows.keys()
        check(not difference, f"{name}: missing or unexpected ID {next(iter(difference), '')}")
    return rows


def total(rows, field):
    return sum(row[field] for row in rows)


def p95(values):
    return sorted(values)[(95 * len(values) - 1) // 100]


def pooled(rows, field, weight="paired"):
    check(all(r[field] >= 0 and 0 < r[weight] for r in rows), f"Invalid RMS inputs for {field}")
    return math.sqrt(math.fsum(r[weight] * r[field] ** 2 for r in rows) / total(rows, weight))


def shared(rows, columns, context):
    for k in columns.split():
        check(len({r[k] for r in rows}) == 1, f"{context}: unpaired {k}")


def fusion(root):
    methods = ("hold velocity limited standard sustained adaptive integrated corrected biasAware cv45 "
               "inertial45 cv inertial cvBridge inertialBridge kalmanCVReset kalmanReset kalmanCV kalman").split()
    conditions = "zero short nominal long sparse occlusion clock mount bias outage late forceBias".split()
    cases = list(product(INPUTS, conditions, methods))
    rooms = ["room" + str(i) for i in range(1, 7)]
    runs = table(root, "fusion", "room input condition method", ((r, *c) for r in rooms for c in cases))
    tails = table(root, "fusion-tails", "rooms input condition method",
                  ((g, *c) for g in (1, 2, 3, 4, 5, 6, 123, 456) for c in cases))
    for room, signal, trial in product(rooms, INPUTS, conditions):
        group = [runs[room, signal, trial, method] for method in methods]
        key = room, signal, trial
        shared(group, "paired queries pose_delay_us gyro_delay_us", key)
        pose = {"zero": 0, "short": 20000, "long": 80000}.get(trial, 40000)
        gyro = 35000 if trial == "late" else 5000
        check(group[0]["pose_delay_us"] == pose and group[0]["gyro_delay_us"] == gyro, key)
        # Removing specific force must preserve the attitude and support mask.
        shared([runs[(*key, m)] for m in ("kalmanCV", "kalman")],
               "fallback fallback_point_sse_mm2 angle_rms_deg angle_p95_deg angle_peak_deg updates lag_pairs", key)
        if trial == "zero" and signal == "optical":
            check(group[0]["point_peak_mm"] == group[0]["angle_peak_deg"] == 0, key)
        if trial == "late":
            check(runs[(*key, "kalman")]["fallback"] == group[0]["paired"], key)
            shared([runs[(*key, "kalman")], runs[(*key, "adaptive")]],
                   "point_rms_mm point_p95_mm point_peak_mm angle_rms_deg origin_rms_mm symmetric_rms_mm", key)
            # A delayed IMU invalidates the forecast, not the earlier optical corrections.
            shared([runs[(*key, "kalman")], runs[room, signal, "nominal", "kalman"]],
                   "updates nis_sum above95 above99 lag_pairs lag_xy lag_xx lag_yy", key)
        if trial in ("mount", "clock", "bias", "forceBias", "outage", "late"):
            for m in ("adaptive", "velocity"):
                shared([runs[(*key, m)], runs[room, signal, "nominal", m]],
                       "paired point_rms_mm angle_rms_deg origin_rms_mm", key)
        for r in group:
            check(0 <= r["fallback"] <= r["paired"] <= r["visible"] <= r["queries"], f"Coverage {room}")
    for key, row in tails.items():
        split, *case = key
        parts = [runs[("room" + i, *case)] for i in str(split)]
        check(row["paired"] == total(parts, "paired") > 0, f"Tail coverage {key}")
        for quantile, peak in [("point_p95_mm", "point_peak_mm"), ("angle_p95_deg", "angle_peak_deg")]:
            check(min(r[quantile] for r in parts) <= row[quantile] <= max(r[quantile] for r in parts)
                  and row[peak] == max(r[peak] for r in parts), f"Tail mismatch {key} {quantile}")

    ref = table(root, "vi-held-pool", "input method", product(INPUTS, methods))
    for (signal, method), r in ref.items():
        case = signal, "nominal", method
        parts = [runs[(room, *case)] for room in rooms[3:]]
        tail = tails[(456, *case)]
        check(total(parts, "queries") == 44958 and total(parts, "paired") == r["paired"] == 44953
              and total(parts, "fallback") == r["fallback"], f"Held-out coverage {case}")
        for field in ("angle", "point", "origin", "symmetric"):
            unit = "_deg" if field == "angle" else "_mm"
            close(pooled(parts, field + "_rms" + unit), r[field + "_rms"], f"{case} {field} RMS")
            if field in ("angle", "point"):
                # Compare pooled quantiles directly. Room P95 values cannot reconstruct a pooled P95.
                for stat in ("_p95", "_peak"):
                    close(tail[field + stat + unit], r[field + stat], f"{case} {field}{stat}")
        close(total(parts, "fallback_point_sse_mm2"), r["fallback_sse"], case, 2e-6)
        close(tail["top_point_share"], r["top_1_pct_sse"], case, 1e-8)
        close(r["point_peak"] ** 2 / (r["paired"] * r["point_rms"] ** 2), r["peak_sse"], case, 1e-8)
    worst = table(root, "vi-held-worst", "input method room query_us", 60)
    for signal, method in product(INPUTS, ("adaptive", "corrected", "kalman")):
        group = [r for k, r in worst.items() if k[:2] == (signal, method)]
        check(len(group) == 10, f"Missing worst cases {signal} {method}")
        peak = max(group, key=lambda r: r["point_mm"])
        tail = tails[456, signal, "nominal", method]
        close(peak["point_mm"], tail["point_peak_mm"], method)
        close(peak["age_ms"] * 1000, tail["peak_optical_age_us"], method)
        check(all(peak[k] == tail["peak_" + k] for k in ("room", "query_us", "fallback")), f"Peak ID {signal} {method}")
    for signal in INPUTS:
        arms = ("velocity", "adaptive", "kalmanCV", "kalman")
        velocity, adaptive, cv, fused = [ref[signal, m]["point_rms"] for m in arms]
        nominal = [runs[room, signal, "nominal", "kalman"] for room in rooms[3:]]
        gains = [1 - r["point_rms_mm"] / runs[r["room"], signal, "nominal", m]["point_rms_mm"]
                 for r in nominal for m in ("adaptive", "kalmanCV")]
        check(fused <= .8 * min(adaptive, cv) and min(gains) >= .2 and fused < velocity, f"Frozen criterion {signal}")
        print(f"Held-out {signal}, 44,953/44,958 paired. Two-sample velocity / Adaptive / Kalman without acceleration / "
              f"fused point RMS (mm) {velocity:.3f} / {adaptive:.3f} / {cv:.3f} / {fused:.3f}, "
              f'fused P95/peak {ref[signal, "kalman"]["point_p95"]:.3f}/{ref[signal, "kalman"]["point_peak"]:.2f}, '
              f"smallest room gain over Adaptive or matched Kalman {min(gains):.1%}")
        # Pool corrections by updates, not by the number of pose queries.
        updates = total(nominal, "updates")
        nis = total(nominal, "nis_sum") / updates
        rate = total(nominal, "above95") / updates
        lag = total(nominal, "lag_xy") / math.sqrt(total(nominal, "lag_xx") * total(nominal, "lag_yy"))
        check(updates == 44954 and abs(lag) <= 1 and all(
            0 <= r["above99"] <= r["above95"] <= r["updates"] and 0 <= r["lag_pairs"] < r["updates"]
            and r["nis_sum"] >= 0 for r in nominal), signal)
        print(f"Nominal {signal}, {updates:,} corrections, mean NIS {nis:.3f}, "
              f"above 95% cutoff {rate:.3%}, lag one {lag:.3f}")
    faults = ("short", "nominal", "long", "mount", "occlusion", "outage")
    effects = [[runs[r, "optical", c, "kalman"] for r in rooms[3:]] for c in faults]
    short, nominal, long, mount, occlusion, outage = [pooled(g, "point_rms_mm") for g in effects]
    check(short < nominal < long and mount > ref["optical", "velocity"]["point_rms"]
          and nominal < occlusion < outage and total(effects[-1], "fallback") == 6141, "Timing and sensor faults")
    print(f"Held-out clean RMS (mm), 20/40/80 ms optical delay {short:.3f}/{nominal:.3f}/{long:.3f}, "
          f"15° mount error {mount:.3f}, optical / IMU gaps {occlusion:.3f}/{outage:.3f}, 35 ms IMU delay all fallback")
    for models, subset, label in [(("sustained", "adaptive"), rooms, "All six rooms"),
                                  (("adaptive", "corrected"), rooms[3:], "Held-out gyro")]:
        groups = [[runs[room, "optical", "nominal", m] for room in subset] for m in models]
        a, b = groups
        check(pooled(a, "angle_rms_deg") > pooled(b, "angle_rms_deg")
              and pooled(a, "point_rms_mm") < pooled(b, "point_rms_mm")
              and pooled(a, "symmetric_rms_mm") > pooled(b, "symmetric_rms_mm"), label)
        print(label, " / ".join(models), "angle (°), +Y and symmetric point RMS (mm)",
              " → ".join(f'{pooled(g, "angle_rms_deg"):.3f}, {pooled(g, "point_rms_mm"):.3f}, '
                         f'{pooled(g, "symmetric_rms_mm"):.3f}' for g in groups))
    controls = "matched halfPositionNoise doublePositionNoise tenfoldProcessDensity correlatedMeasurements"
    for key, r in table(root, "fusion-calibration", "condition", product(controls.split())).items():
        for num, ratio in [("nis_sum", "mean_nis"), ("above95", "fraction_above95"), ("above99", "fraction_above99")]:
            close(r[num] / r["updates"], r[ratio], key, 1e-12)
        close(r["lag_xy"] / math.sqrt(r["lag_xx"] * r["lag_yy"]), r["lag1"], key, 1e-12)
        check(r["updates"] == 245760 and r["lag_pairs"] == 244736, key)
        if r["condition"] == "matched":
            close(r["mean_nis"], 2.999, key, .0005)
            close(r["fraction_above95"], .0494, key, .00005)
            print(f'Matched synthetic control, mean NIS {r["mean_nis"]:.3f}, '
                  f'above 95% cutoff {r["fraction_above95"]:.2%}')


def synthetic(root, tilts):
    dense = "still noisyStill slow sweep stopGo reversal occlusion impulses reach fastPickup lateralSpike corner".split()
    sparse = ("still slide300 slide500 interruptedSlide stopGo reversal impulses "
              "pairedClutter pairedRamp pauseReturn pauseEcho").split()
    base = {}
    for name, motions, rates, seeds, trials, scored, paired in [
        ("dense", dense + tilts, (15, 30, 60, 90), (71, 517, 9041, 20021, 34019, 74131), 12, 3525120, 3525051),
        ("sparse", sparse, (5, 8, 15), (29,), 30, 980020, 978254)
    ]:
        ids = list(product(motions, rates, seeds))
        origin, point = [table(root, prefix + name, "motion hz first_seed", ids) for prefix in ("", "attachment-")]
        queries = 8640 if name == "dense" else 29700
        for k, r in origin.items():
            p = point[k]
            visible = [p[m + "_visible"] for m in ("balanced", "smooth", "responsive")]
            phone = k[0] in tilts
            check((p["target"], p["center_y_mm"]) == (("phone", 81) if phone else ("box", 60))
                  and p["trials"] == trials and p["total"] == r["scored"] + r["lost"] == queries
                  and 0 <= r["temporary"] <= r["scored"] == p["balanced_visible"]
                  and 0 < p["paired"] <= min(visible) <= max(visible) <= p["union"] <= p["total"], k)
            # A pure yaw cannot move a Y-axis attachment. Compare only equal masks.
            if not phone and r["scored"] == p["paired"]:
                for method, label in (("held", "held"), ("display", "balanced")):
                    for stat in ("_rms_mm", "_p95_mm", "_peak_mm"):
                        close(r[method + stat], p[label + stat], k, .001001)
        rows = list(origin.values())
        check(total(rows, "scored") == scored and total(point.values(), "paired") == paired, name)
        check((total(rows, "temporary"), total(rows, "stale")) ==
              ((43931, 299203) if name == "dense" else (34446, 0)), name)
        methods = ("held", "kalman", "ungated", "display")
        print(f"{name} origin, {scored:,} scored, {total(rows, 'temporary'):,} temporary, "
              f"{total(rows, 'lost')} lost, Hold / gated Kalman / plain Kalman / Balanced RMS (mm)",
              " / ".join(f"{pooled(rows, m + '_rms_mm', 'scored'):.3f}" for m in methods))
        if name == "dense":
            base.update(dense=origin, attachment=point)
        else:
            clean = [r for r in rows if r["motion"] not in ("impulses", "pairedClutter", "pairedRamp", "pauseEcho")]
            plain = pooled(clean, "ungated_rms_mm", "scored")
            balanced = pooled(clean, "display_rms_mm", "scored")
            check(plain < balanced, "Sparse comparison without injected corruption")
            print(f"Sparse without injected corruption, plain Kalman / Balanced RMS (mm) {plain:.3f} / {balanced:.3f}")
    return base


def adaptive(root):
    motions = "tiltStill tiltNoisy tiltCarry tiltTurn tiltSpike".split()
    standard = synthetic(root, motions)
    ids = [key for key in standard["dense"] if key[0] in motions]
    for study, error, weight, label in [("dense", "display_angle_rms_deg", "scored", "Dense angle (°)"),
                                        ("attachment", "balanced_rms_mm", "paired", "Attachment (mm)")]:
        before, after = [table(root, model + "-" + study, "motion hz first_seed", ids)
                         for model in ("turns", "adaptive")]
        for k in ids:
            a, b = before[k], after[k]
            check(a["turn_model"] == "sustained" and b["turn_model"] == "adaptive"
                  and a[weight] == b[weight] == 8640, f"{study} {k}")
            control = standard[study][k]
            # Only the displayed angle and derived attachment errors may change.
            fixed = " ".join(f for f in control if f != error) if study == "dense" else (
                "trials target center_y_mm total paired union balanced_visible smooth_visible responsive_visible "
                "held_rms_mm held_peak_mm held_p95_mm")
            shared([control, a, b], fixed, k)
        wins = sum(after[k][error] < before[k][error] for k in ids)
        print(f"{label} sustained → adaptive RMS {pooled(before.values(), error, weight):.3f} → "
              f"{pooled(after.values(), error, weight):.3f}, lower in {wins}/{len(ids)} cells")

    sequences = ["fr1_" + s for s in "xyz rpy desk desk2 360 plant".split()]
    signals = ("asRecorded", "perturbed")
    cases = [(s, x, delay, stride, p) for s, x, delay, stride in product(sequences, signals, (0, 2, 4, 8), (1, 3))
             for p in range(stride)]
    presets = ("balanced", "smooth", "responsive")
    names = ["hold", "velocity", "limited", "noLead", *presets, *(p + "Turns" for p in presets)]
    keys = "sequence input delay_samples stride phase method"
    base = table(root, "mocap", keys, ((*c, m) for c in cases for m in names))
    new = table(root, "adaptive-mocap", keys, ((*c, p + "Adaptive") for c in cases for p in presets))
    support = "paired visible queries mean_age_ms max_age_ms mean_delay_ms max_delay_ms"
    check(sum(base[(*c, "hold")]["queries"] for c in cases) == 540864, "Freiburg queries per method")
    for c in cases:
        shared([base[(*c, m)] for m in names], support, c)
    wins = {p: 0 for p in presets}
    improved = higher_peak = 0
    for k, r in new.items():
        p = k[-1].replace("Adaptive", "")
        prior = base[(*k[:-1], p + "Turns")]
        shared([prior, r], support + " translation_mm_rms translation_mm_p95 translation_mm_max", k)
        wins[p] += r["rotation_deg_rms"] < prior["rotation_deg_rms"]
        if p == "balanced":
            check(r["rotation_deg_p95"] < prior["rotation_deg_p95"] and r["paired"] == r["visible"] == r["queries"], k)
            improved += r["point_mm_rms"] < prior["point_mm_rms"]
            higher_peak += r["point_mm_max"] > prior["point_mm_max"]
    check((wins["balanced"], improved, higher_peak) == (192, 184, 37), "Balanced Freiburg gains and losses")
    print("Freiburg angular RMS lower than sustained,", ", ".join(f"{p} {n}/{len(cases)}" for p, n in wins.items()))
    print(f"Balanced Adaptive point RMS lower in {improved} conditions, point peak higher in {higher_peak}")
    for signal in signals:
        groups = [[dataset[s, signal, 4, 1, 0, name] for s in sequences] for dataset, name in
                  [(base, "velocity"), (base, "balancedTurns"), (new, "balancedAdaptive")]]
        check(all(total(g, "paired") == 16902 for g in groups), f"Freiburg coverage {signal}")
        angles = [pooled(g, "rotation_deg_rms") for g in groups]
        check(angles[2] < angles[1] and (angles[0] < angles[2]) == (signal == "asRecorded"), signal)
        print(f"Freiburg {signal}, four-sample delay, velocity / Sustained / Adaptive angle (°), point RMS (mm)",
              " / ".join(f"{a:.3f}, {pooled(g, 'point_mm_rms'):.3f}" for a, g in zip(angles, groups)))

    cases = list(product(motions, (5, 8, 15, 30, 60, 90), ("false", "true")))
    models = ("hold", "balanced", "balancedTurns", "balancedAdaptive")
    data = table(root, "adaptive-recovery", "motion hz gap model", ((*c, m) for c in cases for m in models))
    for c in cases:
        group = [data[(*c, m)] for m in models]
        shared(group, "first_seed trials total paired", c)
        check(group[0]["first_seed"] == 274001 and group[0]["trials"] == 30, c)
        check(all(0 < r["paired"] <= r["visible"] <= r["total"] == 29700 for r in group), c)
    wins = sum(data[(*c, models[-1])]["angle_rms_deg"] < data[(*c, models[-2])]["angle_rms_deg"] for c in cases)
    paired = sum(data[(*c, "hold")]["paired"] for c in cases if c[-1] == "true")
    hold, adaptive = [data["tiltCarry", 5, "true", m]["center_rms_mm"] for m in ("hold", models[-1])]
    check(paired == 890065 and hold < adaptive, "Sparse recovery")
    print(f"Recovery angular RMS lower than sustained in {wins}/{len(cases)} cells, "
          f"{paired:,}/891,000 paired with gaps. 5 Hz carry point RMS, Hold / Adaptive (mm) {hold:.3f} / {adaptive:.3f}")


def outages(root):
    cases = []
    for split, signal in product(("1-3", "4-6"), INPUTS):
        for gap in (0, 250, 700, 900):
            biases = ("nominal", "bias", "forceBias") if gap == 250 else ("nominal",)
            for bias, fault in product(biases, ("", "+outage")):
                for t in ((1250000, 1700000) if gap else (0,)):
                    for window in (("all", "gap", "return") if gap else ("all",)):
                        cases.append((split, signal, bias + fault, t, gap, window))
    methods = ("adaptive", "kalman", "cache", "coast")
    data = table(root, "fusion-outages", "rooms input condition base_us gap_ms window method",
                 ((*c, m) for c in cases for m in methods))
    wins = overlap = same_peak = 0
    for c in cases:
        group = [data[(*c, m)] for m in methods]
        shared(group, "queries paired missing carry_fallback no_cache adjacent bright bright_onsets waiting resumed linked", c)
        _, carry, cache, coast = group
        n = carry["carry_fallback"] - carry["no_cache"]
        check(carry["queries"] == carry["paired"] + carry["missing"]
              and 0 <= n <= carry["carry_fallback"] <= carry["paired"]
              and 0 <= carry["linked"] <= carry["resumed"] <= carry["paired"]
              and (c[4] != 900 or carry["linked"] == 0)
              and 0 <= carry["bright_onsets"] <= carry["bright"] <= carry["adjacent"] <= carry["paired"], c)
        for r in group:
            used = r["held"] + r["secant"]
            check(r["held"] == (n if r is cache else 0) and r["secant"] == (n if r is coast else 0)
                  and (r["relock_rms_mps"] != "") == (r["relock_peak_mps"] != "") == bool(r["linked"]), c)
            for reference in ("carry", "cache"):
                good, bad, loss = r["better_" + reference], r["worse_" + reference], r["peak_loss_" + reference + "_mm"]
                if used and (reference == "carry" or r is coast):
                    check(min(good, bad, loss) >= 0 and good + bad <= used and (bad > 0) == (loss > 1), c)
                else:
                    check(good == bad == loss == "", c)
        if c[2].endswith("+outage") and c[-1] == "gap":
            overlap += 1
            wins += coast["point_rms_mm"] < carry["point_rms_mm"]
            same_peak += coast["point_peak_mm"] == carry["point_peak_mm"]
            shared([data[(*c[:-1], "return", m)] for m in methods[1:]], "step_peak_mm", c)
    c = ("4-6", "optical", "nominal+outage", 1250000, 250, "gap")
    r = data[(*c, "coast")]
    check(r["better_carry"] == r["secant"] and r["worse_cache"] == 5, f"Documented individual losses {c}")
    print(f"Outages, coast lower RMS in {wins}/{overlap}, unchanged peak in {same_peak}. 250 ms example, "
          f'{r["worse_cache"]}/{r["secant"]} worse than cache by >1 mm, peak loss {r["peak_loss_cache_mm"]:.2f} mm')
    returns = [data[(*c[:-1], "return", m)] for m in methods[1:]]
    shared(returns, "point_peak_mm relock_peak_mps", c)
    v = [r["relock_rms_mps"] for r in returns]
    r = returns[0]
    check((r["linked"], r["resumed"]) == (184, 185) and v[0] > v[1] > v[2], "Return velocity")
    print(f'250 ms example, {r["linked"]}/{r["resumed"]} returns with predecessors. Carry / cache / coast velocity '
          f'RMS (m/s) {v[0]:.2f} / {v[1]:.2f} / {v[2]:.2f}, unchanged peak {r["relock_peak_mps"]:.2f} m/s')


def returns(root):
    cases = list(product((250000, 250001, 275000, 300000, 350000, 400000, 750000, 750001), (5, 30, 90), (90, 120, 150, 180)))
    for name in ("turn-returns-prior", "turn-returns"):
        data = table(root, name, "gap_us hz rotation_deg truth", ((*c, t) for c in cases for t in ("spike", "genuine")))
        for c in cases:
            spike, genuine = data[(*c, "spike")], data[(*c, "genuine")]
            shared([spike, genuine], "axes deferred", c)
            gap, hz, degrees = c
            angle = math.radians(degrees)
            # The distance from an 81 mm +Y pin to each Fibonacci-sphere axis
            # sets its chord length. The first observation is identical in both arms.
            n = 256
            chord = 2 * 81 * math.sin(angle / 2)
            distances = [chord * math.sqrt(1 - (1 - (2 * i + 1) / n) ** 2) for i in range(n)]
            fast = angle > .4 + 7 * gap / 1e6 + 9e-6
            defer = [fast and (gap == 250000 or (name == "turn-returns" and gap <= 750000 and d > 50.0005))
                     for d in distances]
            check(spike["axes"] == n and spike["deferred"] == sum(defer), (name, c))
            for real, r in ((False, spike), (True, genuine)):
                errors = [d if held == real else 0 for d, held in zip(distances, defer)]
                for stat, expected in (("rms", math.sqrt(math.fsum(e * e for e in errors) / n)),
                                       ("p95", p95(errors)), ("peak", max(errors))):
                    close(r["first_" + stat + "_mm"], expected, (name, c, r["truth"], stat), .00051)
                    check(0 <= r["second_" + stat + "_mm"] <= r["second_peak_mm"], (name, c))
                    check(r["third_" + stat + "_mm"] == 0, (name, c))
                    if not real and gap > 250000:
                        expected = 0 if hz == 5 and angle <= 1.8 else expected
                        close(r["second_" + stat + "_mm"], expected, (name, c, "second", stat), .00051)
            check(genuine["second_untracked"] == genuine["second_peak_mm"] == 0
                  and spike["second_untracked"] == (n - sum(defer) if hz == 5 and angle > 1.8 else 0), (name, c))
        a, b = [data[300000, 30, 180, t] for t in ("spike", "genuine")]
        print(f'{name}, 300 ms, 30 Hz, 180°, {a["deferred"]}/{n} deferred. Spike RMS {a["first_rms_mm"]:.3f} mm, '
              f'genuine first → second RMS {b["first_rms_mm"]:.3f} → {b["second_rms_mm"]:.3f} mm')

    for name in ("occlusion-relock", "occlusion-recovery"):
        data = table(root, name, "kind policy", product(("box", "phone", "keyboard"), ("discard", "reuse")))
        for (kind, policy), r in data.items():
            shared([r, data[kind, "discard"]], "changes lookups", kind)
            check(r["changes"] == 30 and r["lookups"] == 31 and r["loads"] == (1 if policy == "reuse" else r["lookups"])
                  and 0 < r["ready_p50_ns"] <= r["ready_p95_ns"] <= r["ready_peak_ns"], (kind, policy))
        print(name, "loads across three meshes, discard → reuse",
              " → ".join(str(sum(r["loads"] for r in data.values() if r["policy"] == p)) for p in ("discard", "reuse")))


def reference_drift(root):
    offsets = [("fixed", 0), *product("xyz", (-9, -.5, .5, 9))]
    policies = ("reported", "acquired")
    ids = ((kind, axis, d, arm, policy) for kind, (axis, d), arm, policy in
           product(("box", "phone", "keyboard"), offsets, ("start", "midstream"), policies))
    counts = "trials moved_over_1um missed_picks"
    peaks = "peak_shift_mm peak_replay_mm peak_hit_local"
    data = table(root, "reference-drift", "kind axis delta_mm recording policy", ids, counts + " " + peaks)

    # For a Z shift the camera ray intersects a different local XY plane.
    # Transform its direction into the object's tilted and yaw-only frames.
    x, y, z = (v / math.sqrt(1.41) for v in (.4, 1, -.5))
    tilted, upright = [], []
    for angle in (-.5, 0, .5):
        c, s = math.cos(angle), math.sin(angle)
        dz = c + z * z * (1 - c)
        tilted.append(((x * z * (1 - c) - y * s) / dz, (y * z * (1 - c) + x * s) / dz))
        upright.append((-(x * z * (1 - c) + y * s) / dz, 0))
    for key, r in data.items():
        kind, axis, delta, arm, policy = key
        check(all(isinstance(r[k], int) for k in counts.split()) and r["trials"] == 18, key)
        check(all(r[k] >= 0 for k in peaks.split()), key)
        shared([r, data[kind, axis, delta, "start", policy]], "peak_shift_mm peak_hit_local", key)
        if policy == "acquired" or axis == "fixed":
            shared([r, data[kind, "fixed", 0, arm, "acquired"]], counts + " " + peaks, key)
            check(r["moved_over_1um"] == r["missed_picks"] == 0 and r["peak_hit_local"] < 1e-6
                  and max(r["peak_shift_mm"], r["peak_replay_mm"]) < 1e-5, key)
            continue
        # Center moves by d along one axis, longest extent changes by 2d.
        dx, dy = .6 + (axis == "x"), 2.4 + (axis == "y")
        shift = abs(delta) * math.sqrt(dx * dx + dy * dy + (axis == "z"))
        close(r["peak_shift_mm"], shift, key, .001)
        close(r["peak_replay_mm"], shift, key, .001)
        # Each of six orientations is sampled at three reporting intervals.
        rays = tilted + (tilted if kind == "phone" else upright) if axis == "z" else [(0, 0)] * 6
        scale = delta / (162 + 2 * delta)
        hits = []
        for a, b in rays:
            u, v = scale * (dx - a), scale * (dy - b)
            if math.hypot(.3 - u, 1.2 - v) <= 1.45:
                hits.append(math.hypot(u, v))
        check(r["moved_over_1um"] == 18 and r["missed_picks"] == 3 * (6 - len(hits)), key)
        close(r["peak_hit_local"], max(hits, default=0), key, 1e-6 if hits else 0)
    for p in policies:
        group = [r for r in data.values() if r["axis"] != "fixed" and r["policy"] == p]
        print(f'Reference {p}, changing bounds, {total(group, "trials")} trials, '
              f'{total(group, "moved_over_1um")} moved, {total(group, "missed_picks")} missed picks, '
              f'peak replay error {max(r["peak_replay_mm"] for r in group):.6f} mm')


def stereo(root):
    for name, widths, trials, duration in [("scan", (1280,), 6, 480000), ("scan-tails", (320, 1280, 1440, 1920), 1, 480001),
                                          ("scan-stress", (1280,), 1, 3600000)]:
        methods = ("two" if name == "scan-stress" else "isolated", "serial", "scan")
        data = table(root, name, "width_px trial method", product(widths, range(1, trials + 1), methods))
        for width in widths:
            group = [r for r in data.values() if r["width_px"] == width]
            shared(group, "pairs events summary_bytes attempted matched depth_labels", (name, width))
            for r in group:
                check(r["duration_ticks_60000"] == duration and r["pairs"] == (duration + 1999) // 2000
                      and 0 < r["workers"] <= (2 if width == 1920 else 3) and r["elapsed_ms"] > 0
                      and 0 < r["depth_labels"] <= r["matched"] <= r["attempted"], name)
                close(r["elapsed_ms"] / r["pairs"], r["ms_per_pair"], name)
        if name == "scan":
            scan = group[0]
            frames = photos(root, "stop", scan["pairs"], (width, width * 9 // 16, 12000, 54000, 196))
            check(all(total(frames, "movie_" + k) == scan[k] for k in ("attempted", "matched")), "Hidden Stop scan")
            times = [median(r["elapsed_ms"] for r in group if r["method"] == m) for m in methods]
            print(f"240-pair scan medians, isolated / serial / parallel {times[0]:.1f} / {times[1]:.1f} / {times[2]:.1f} ms, "
                  f"{times[0]/times[2]:.2f}× vs isolated")

    scenes = {"hiddenStop": 240, "phoneLift": 225, "delayedSlide": 180}
    defects = {2: "swapped", 6: "duplicate", 10: "verticalUp", 14: "verticalDown",
               19: "outsideSearch", 23: "missingRight", 27: "flat"}
    challenge = table(root, "stereo-challenge", "scenario width index",
                      ((s, w, i) for s, w in product(scenes, WIDTHS) for i in range(scenes[s])))
    cues = {"swapped": "Negative disparity", "duplicate": "Near-zero disparity",
            "verticalUp": "Vertical shift", "verticalDown": "Vertical shift"}
    abstentions = {"No textured samples", "No mutual matches", "Sparse evidence"}
    hits = directional = clean = clean_abstain = 0
    for key, r in challenge.items():
        defect, flag = r["defect"], r["flag"]
        check(defect == defects.get(key[-1] % 30, "clean") and r["spot_sample"] == str(key[-1] % 15 == 0).lower()
              and 0 <= r["depth"] <= r["matched"] <= r["attempts"], key)
        clean += defect == "clean"
        directional += defect in cues
        hits += flag == cues.get(defect)
        clean_abstain += defect == "clean" and flag in abstentions
        check(flag in abstentions or flag == cues.get(defect, "" if defect == "clean" else None), key)
    print(f"Stereo, {hits}/{directional} directional cues, all {len(challenge)-directional-clean} other faults lacked evidence, "
          f"{clean_abstain}/{clean} clean abstentions")

    initial = list(product("distinct noisy repeated shading vertical3 vertical4".split(), WIDTHS, (7, 113, 239)))
    extra = list(product("woven gain unique diagonal sensor".split(), WIDTHS, (827, 1369, 2917)))
    old = table(root, "truth-calibration", "scene width seed", initial)
    truth = table(root, "truth-depth", "scene width seed", initial + extra + list(product(["exposure"], WIDTHS, range(7130, 7142))))
    for k, r in truth.items():
        check(r["exact"] + r["wrong_visible"] + r["false_occluded"] == r["accepted"] <= r["attempted"]
              and 0 <= r["wrong_depth_labels"] <= r["depth_labels"] <= r["initial_depth_labels"] <= r["accepted"]
              and r["wrong_depth_labels"] <= r["initial_wrong_depth_labels"], k)
        if k in old:
            shared([old[k], r], "attempted accepted exact wrong_visible false_occluded", k)
            for field in ("depth_labels", "wrong_depth_labels"):
                check(r["initial_" + field] == old[k][field], k)
    # At the vertical search limit a correct match is still ineligible for a depth label.
    for w, seed in product(WIDTHS, (7, 113, 239)):
        clean, edge, beyond = [truth[s, w, seed] for s in ("distinct", "vertical3", "vertical4")]
        shared([clean, edge, beyond], "attempted near_dx far_dx", (w, seed))
        check(edge["dy"] == 3 and beyond["dy"] == 4 and edge["depth_labels"] == beyond["accepted"] == 0
              and edge["accepted"] == edge["exact"] == clean["exact"] == clean["depth_labels"] > 0, (w, seed))
    for prefix in ("initial_", ""):
        wrong = total(truth.values(), prefix + "wrong_depth_labels")
        print(f'Known planes {"before" if prefix else "after"} guard, {wrong:,} wrong, '
              f'{total(truth.values(), prefix + "depth_labels") - wrong:,} correct depth labels')

    trials = [(s, t) for scenes, modes in [("sawtooth venus", "plain"), ("cones teddy Jadeplant Piano", "plain center"),
                                           ("Adirondack Motorcycle", "plain center exposure light")]
              for s, t in product(scenes.split(), modes.split())]
    methods = "integer unambiguous_integer half combined agreement half_only".split()
    phases = table(root, "phase-challenge", "scene trial method", ((*c, m) for c in trials for m in methods))
    for c in trials:
        group = [phases[(*c, m)] for m in methods]
        shared(group, "year right_shift_px integer_radius_px attempted known", c)
        for r in group:
            faults = [r[k] for k in ("bad_dx", "bad_dy", "right_nearer")]
            check(0 <= r["flagged"] <= r["scored"] <= min(r["known"], r["accepted"]) <= r["attempted"]
                  and 0 <= min(faults) <= max(faults) <= r["flagged"] <= sum(faults)
                  and 0 <= r["flagged_edge"] <= min(r["on_edge"], r["flagged"])
                  and max(r["on_edge"], r["over_integer_range"]) <= r["scored"]
                  and (c[1] != "exposure" or r["scored"] == 0)
                  and (r["max_abs_dx_px"] != "") == (r["scored"] > 0), c)
    # Even agreement can select the wrong surface when the truth is outside the search.
    jade = phases["Jadeplant", "center", "agreement"]
    check(jade["right_shift_px"] == 107 and jade["integer_radius_px"] == 35
          and jade["over_integer_range"] > 0 and jade["max_abs_dx_px"] > 112, "Jadeplant range failure")
    combined = [phases[(*c, "combined")] for c in trials]
    print(f'Middlebury, {len(trials)} trials including repeated scenes. Combined flags '
          f'{total(combined, "flagged")}/{total(combined, "scored")}, worst {max(r["max_abs_dx_px"] or 0 for r in combined):.2f} px')
    photometric(root, truth, {c: phases[(*c, "integer")] for c in trials})


def photometric(root, truth, trials):
    planes = table(root, "photometric-truth", "set scene width seed_or_time_s", 450)
    for key, r in truth.items():
        p = planes[("original", *key)]
        check((p["eligible"], p["wrong"]) == (r["depth_labels"], r["wrong_depth_labels"]), key)
    for dataset, widths in [("original", WIDTHS), ("transfer", (*WIDTHS, 960, 1600))]:
        group = [r for r in planes.values() if r["set"] == dataset]
        expected = {(r["scene"], w, r["seed_or_time_s"]) for r in group for w in widths}
        check(len(expected) == len(group) == 45 * len(widths), f"Plane coverage {dataset}")
        for r in group:
            check(r["width"] in widths and 0 <= r["wrong_retained"] <= r["wrong"] <= r["eligible"]
                  and 0 <= r["retained"] - r["wrong_retained"] <= r["eligible"] - r["wrong"], r)
        before, after = total(group, "wrong"), total(group, "wrong_retained")
        lost = total(group, "eligible") - total(group, "retained") - (before - after)
        print(f"Photometric {dataset}, wrong labels {before} → {after}, {lost} correct withheld")
    more = product("Playroom Pipes Recycle Shelves".split(), ("plain", "center"))
    paired = list(trials) + list(more)
    images = table(root, "photometric-scenes", "scene trial method",
                   ((*c, m) for c in paired for m in ("eligible", "photometric")))
    for c in paired:
        a, b = images[(*c, "eligible")], images[(*c, "photometric")]
        shared([a, b, trials.get(c, a)], "attempted known right_shift_px", c)
        check(0 <= b["flagged"] <= a["flagged"] and 0 <= b["scored"] - b["flagged"] <= a["scored"] - a["flagged"], c)
    ids = "scenario width_px time_s"
    before = table(root, "stereo", ids, 231)
    decoded = table(root, "stereo-depth", ids, before)
    for k, r in decoded.items():
        shared([before[k], r], " ".join(f for f in before[k] if f not in ("encode_ms", "inspect_ms")), k)
        if r["outcome"] in ("matched", "no_matches"):
            n = r["matches"]
            check(r["vertical_search_radius_px"] == 3 and n + r["unmatched_patches"] == r["attempted_patches"]
                  and r["depth_labels"] + r["ambiguous_matches"] + r["over_1px_dy"] == n
                  and (0 <= r["p95_abs_dy_px"] <= r["max_abs_dy_px"] <= 3 if n else r["max_abs_dy_px"] == ""), k)
    eligible = {k: r["depth_labels"] for k, r in decoded.items() if r["outcome"] in ("matched", "no_matches")}
    encoded = [decoded[k] for k in eligible]
    print(f'HEIC {len(encoded)} pairs, {total(encoded, "matches"):,}/{total(encoded, "attempted_patches"):,} matches, '
          f'{total(encoded, "over_1px_dy")} over 1 px vertical and {total(encoded, "ambiguous_matches")} ambiguous')
    heic = table(root, "photometric-heic", "scene width seed_or_time_s", eligible)
    for k, r in heic.items():
        check(r["wrong"] == r["wrong_retained"] == "" and 0 <= r["retained"] <= r["eligible"] == eligible[k], k)
    groups = [[images[(*c, m)] for c in paired] for m in ("eligible", "photometric")]
    print("Photographic flags/scored", " → ".join(f'{total(g, "flagged")}/{total(g, "scored")}' for g in groups),
          f'HEIC labels retained {total(heic.values(), "retained")}/{sum(eligible.values())}')


# Reconstruct the two pendulum trajectories in metres. X right, Y down, Z into the scene.
STEPS = [step for step in (2000, 2500, 1500, 2000) for _ in range(60)]
TICKS = list(accumulate(STEPS, initial=0))
FOCAL = 640 / math.tan(math.radians(25))


def project(dial, t):
    phase = math.pi * t / 4
    if dial == "lunar":
        x, y, z, arm, yaw = -.189, -.190, .984, .225, .91
        swing = .42 * math.sin(3 * phase + .42)
    else:
        x, y, z, arm, yaw = .268, -.250, 1.4, .305, -.88
        swing = .50 * math.cos(2 * phase + .72)
    x += arm * math.sin(swing) * math.cos(yaw)
    y += arm * math.cos(swing)
    z += arm * math.sin(swing) * math.sin(yaw)
    scale = FOCAL / z
    return z, .011 * scale, [(640 + (x - eye) * scale, 360 + y * scale) for eye in (-.0055, .0055)]


def dials(root, lab):
    data = table(root, lab + "-calibration", "index dial", product(range(240), ("lunar", "solar")))
    errors = {"": [], "uniform30_": []}
    bins = [[] for _ in range(5)]
    for (i, dial), r in data.items():
        key = lab, i, dial
        check((r["pts_60000"], r["interval_60000"]) == (TICKS[i], STEPS[i]), key)
        z, disparity, actual = project(dial, TICKS[i] / 60000)
        uniform = project(dial, i / 30)[2]
        close(r["z_m"], z, key)
        close(r["disparity_px"], disparity, key)
        # Three independently rounded values contribute up to 1.5e-6 px to a scalar residual.
        close(r["pin_left_x"] - r["pin_right_x"] - disparity, r["pin_dx_error_px"], key, 1.6e-6)
        close(r["pin_left_y"] - r["pin_right_y"], r["pin_dy_px"], key, 1.6e-6)
        for side, p, q in zip(("left", "right"), actual, uniform):
            observed = (r["pin_" + side + "_x"], r["pin_" + side + "_y"])
            for prefix, target in [("", p), ("uniform30_", q)]:
                error = math.dist(observed, target)
                close(error, r[prefix + side + "_error_px"], key, 1.3e-6)
                errors[prefix].append(error)
        bins[min(4, int(abs(disparity - round(disparity)) * 10))].append(r)
    grids = {"integer": "", "half": "half_", "combined": "combined_"}
    groups = {(i / 10, (i + 1) / 10): b for i, b in enumerate(bins)}
    groups[0, .5] = list(data.values())
    phases = table(root, lab + "-phases", "grid fraction_low fraction_high",
                   ((g, *bounds) for g in grids for bounds in groups))
    for (g, lo, hi), r in phases.items():
        group, prefix = groups[lo, hi], grids[g]
        check(total(group, "attempts") == r["candidates"] and total(group, prefix + "mutual") == r["accepted"]
              and total(group, prefix + "within_1px") == r["within_1px"]
              and total(group, prefix + "ambiguous") == r["ambiguous"]
              and sum(x[prefix + "mutual"] == 0 for x in group) == r["empty_dials"], (lab, g, lo, hi))
    residuals = [p95([abs(r[k]) for r in data.values()]) for k in ("pin_dx_error_px", "pin_dy_px")]
    print(f"{lab}, {len(errors[''])} eye observations, PTS / uniform 30 Hz pin RMS (px)",
          " / ".join(f"{math.sqrt(math.fsum(e*e for e in values) / len(values)):.4f}" for values in errors.values()),
          f"absolute X/Y residual P95 {residuals[0]:.4f}/{residuals[1]:.4f} px")


def psnr(mse):
    return 10 * math.log10(255**2 / mse) if mse else math.inf


def photo_scores(r, key):
    # PSNR is nonlinear. Compare pooled eye MSE, never average decibels.
    mse = (r["left_mse"] + r["right_mse"]) / 2
    for side in ("left_", "right_", ""):
        error = r[side + "mse"] if side else mse
        db = r[side + "psnr_db"]
        if side:
            check(0 <= error <= 255**2 and r[side + "bias"]**2 <= error + 1e-12, key)
        if error:
            close(db, psnr(error), (key, side), 1e-9)
        else:
            check(db == "", key)  # Infinite PSNR.

    def inverse(db):
        if db == "":
            return 0
        check(db >= 0, key)
        return 255**2 * 10**(-db / 10)

    swapped = (inverse(r["left_swapped_db"]) + inverse(r["right_swapped_db"])) / 2
    for control, error in [("swap", swapped), ("neighbor", inverse(r["neighbor_psnr_db"]))]:
        tied = math.isclose(mse, error, rel_tol=1e-12)  # dB round trip
        result = "tie" if tied else "selected" if mse < error else "control"
        check(r[control + "_result"] == result, (key, control))
    return mse


def photos(root, source, count, profile, parity=None):
    """Check every quality against one selected pair. Return one source row per frame."""
    levels = (.8, .95, 1)
    data = table(root, "still-" + source, "index quality", product(range(count), levels))
    shared(data.values(), "platform", source)
    for q in levels:
        shared([data[i, q] for i in range(count)], "chroma", (source, q))
    fields = "width height movie_baseline_um movie_hfov_mdeg movie_shift_1e4".split()
    errors = {q: [] for q in levels}
    for i in range(count):
        group = [data[i, q] for q in levels]
        shared(group, "movie_attempted movie_matched movie_median_abs_dy_px movie_review pts_value pts_timescale", (source, i))
        movie = group[0]
        if parity is not None:
            previous = parity[i,]
            shared([previous, movie], "pts_value pts_timescale", (source, i))
            check(all(movie["movie_" + k] == previous[k] for k in ("attempted", "matched")), (source, i))
        else:
            # Authored Hidden Stop follows a 30 Hz grid. The scan has aggregate counts only.
            check((movie["pts_value"], movie["pts_timescale"]) == (i, 30), (source, i))

        for j, r in enumerate(group):
            q = r["quality"]
            key = source, i, q
            check(r["count"] == count and r["order"] == (j - i) % len(levels)
                  and r["neighbor_index"] == (i - 1 if i else 1) and r["metric"] == "sRGB8_Y709"
                  and r["source"] == ("external" if parity is not None else "authored"), key)
            check(tuple(r[k] for k in fields) == profile and r["photo_shift_1e4"] == r["movie_shift_1e4"]
                  and 0 < r["bytes"] <= 16 * 1024**2 and min(r["encode_ms"], r["reopen_ms"]) > 0
                  and r["chroma"] in ("4:2:0", "4:2:2", "4:4:4", "unknown"), key)
            close(r["photo_baseline_um"], r["movie_baseline_um"], key, 1)
            focal = r["width"] / (2 * math.tan(math.radians(r["movie_hfov_mdeg"] / 2000)))
            check(0 <= r["max_intrinsic_error_px"] < .001, key)
            close(r["photo_focal_px"], focal, key, r["max_intrinsic_error_px"] + 1e-10)
            for k in ("movie_", "photo_"):
                n, dy, review = r[k + "matched"], r[k + "median_abs_dy_px"], r[k + "review"]
                check(all(isinstance(v, int) for v in (r["identical_matches"], n, r[k + "attempted"]))
                      and 0 <= r["identical_matches"] <= n <= r[k + "attempted"]
                      and (review == "false" or (review == "true" and n >= 8)), key)
                step = 1 if n % 2 else .5  # Median of integer pixel offsets.
                check((0 <= dy <= 3 and dy % step == 0) if n else dy == "", key)
            if r["identical_matches"] == r["movie_matched"] == r["photo_matched"]:
                check(r["photo_median_abs_dy_px"] == r["movie_median_abs_dy_px"]
                      and r["photo_review"] == r["movie_review"], key)
            errors[q].append(photo_scores(r, key))

    def counts(field):
        return "/".join(str(sum(r[field] == label for r in data.values())) for label in ("tie", "control"))

    db = " / ".join(f"{psnr(math.fsum(errors[q]) / count):.2f}" for q in levels)
    same = " / ".join(str(sum(data[i, q]["identical_matches"] for i in range(count))) for q in levels)
    frames = [data[i, 1] for i in range(count)]
    if source == "stop":
        photo_cost(root, data[48, .95])
    matched = total(frames, "movie_matched")
    margins = [r["psnr_db"] - r["neighbor_psnr_db"] for r in frames if "" not in (r["psnr_db"], r["neighbor_psnr_db"])]
    weakest = f"{min(margins):+.3f} dB" if margins else "unavailable"
    print(f"Still {source}, {count} pairs at .8 / .95 / 1. Pooled PSNR (dB) {db}, same matches {same} of {matched}, "
          f'ties/losses neighbor {counts("neighbor_result")}, swapped {counts("swap_result")}. '
          f"Quality 1 minimum finite neighbor margin {weakest}")
    return frames


def photo_cost(root, still):
    policies = ("ordinary-scalar", "ordinary-simd", "resolved-scalar", "resolved-simd")
    metrics = "heic_bytes matches left_rms left_peak left_x left_y right_rms right_peak right_x right_y"
    times = "analysis_ms left_ms right_ms through_left_ms through_both_ms"
    sizes = "samples before_peak_rss_bytes peak_rss_bytes"
    data = table(root, "photo-cost", "width_px round position", product((1280, 1920), range(1, 5), range(1, 5)),
                 " ".join(("policy", sizes, times, metrics)))
    integers = ("width_px round position " + sizes + " " + metrics).split()
    for (width, trial, slot), r in data.items():
        key = "photo-cost", width, trial, slot
        check(all(isinstance(r[k], int) for k in integers if not k.endswith("_rms")), key)
        check(r["policy"] == policies[((0, 1, 3, 2)[slot - 1] + trial - 1) % 4] and r["samples"] == 9, key)
        check(0 < r["before_peak_rss_bytes"] <= r["peak_rss_bytes"] and 0 < r["heic_bytes"] <= 16 * 1024**2, key)
        # Independent medians preserve ordering but need not add up.
        analysis, left, right, first, both = (r[k] for k in times.split())
        check(min(analysis, left, right) > 0 and max(analysis, left) < first < both and right < both, key)
    groups = {w: [r for r in data.values() if r["width_px"] == w] for w in (1280, 1920)}
    for width, group in groups.items():
        shared(group, metrics, ("photo-cost", width))
        r = group[0]
        height = width * 9 // 16
        if width == 1280:
            check((r["heic_bytes"], r["matches"]) == (still["bytes"], still["photo_matched"]), "Hidden Stop pair 48")
        # At most one accepted feature per search tile.
        tile = max(8, width // 44, height // 25)
        columns = len(range(5 + width // 25, width - 5 - width // 25, tile))
        check(0 < r["matches"] <= columns * len(range(8, height - 8, tile)), ("photo-cost", width))
        for side in ("left_", "right_"):
            rms, peak, x, y = (r[side + k] for k in ("rms", "peak", "x", "y"))
            check(0 <= x < width and 0 <= y < height and 0 < rms <= peak <= 255, (width, side))
            # The unamplified three-channel sum of squared code differences is integral.
            channels = 3 * width * height
            squared = round(rms * rms * channels)
            check(squared >= peak**2 and math.sqrt(squared / channels) == rms, (width, side, "RGB RMS"))

    for width, group in groups.items():
        def medians(field):
            return [median(r[field] for r in group if r["policy"] == p) for p in policies]

        both = medians("through_both_ms")
        first = medians("through_left_ms")
        peaks = medians("peak_rss_bytes")
        print(f'Photo review {width}, ordinary scalar / SIMD then resolved scalar / SIMD, both eyes (ms) '
              + " / ".join(f"{t:.2f}" for t in both)
              + f", first / both reductions {1 - first[-1] / first[0]:.1%} / {1 - both[-1] / both[0]:.1%}, "
              f"peak RSS change {(peaks[-1] - peaks[0]) / 1024**2:+.2f} MiB")


def playback(root):
    for source, n, size in [("lab", 240, 3686400), ("sample", 122, 6553600)]:
        data = table(root, "timing-" + source, "pass index primary", product(range(2), range(n), ("matched", "timing")))
        for (p, i, mode), r in data.items():
            alternate = TICKS[i] // 2000 if source == "lab" else i
            check(r["order"] == (p + i + (mode == "timing")) % 2 and r["rgba_equal"] == 1
                  and r["alternate"] == alternate and (r["alternate_ms"] > 0) == (i != alternate)
                  and r["primary_ms"] > 0 and r["extra_raster_bytes"] == (size if mode == "matched" else 0),
                  (source, p, i, mode))
        trials = [[r for r in data.values() if r["primary"] == m] for m in ("matched", "timing")]
        primary = [[r["primary_ms"] for r in g] for g in trials]
        print(f"Timing {source}, {n*2} equal pairs, primary median/P95 (ms)",
              " → ".join(f"{median(t):.2f}/{p95(t):.2f}" for t in primary))
        if source == "lab":
            full = [[r["primary_ms"] + r["alternate_ms"] for r in g] for g in trials]
            print("Including alternate reads, P95/peak (ms)", " → ".join(f"{p95(t):.2f}/{max(t):.2f}" for t in full))

    apple = [i * 1001 for i in range(122)]
    clocks = {"apple": apple, "lab6": TICKS[:-1], "lab14": TICKS[:-1], "right": [0, 1001, 2500, 3700, 5300]}
    base = table(root, "base-view", "fixture index", ((s, i) for s, pts in clocks.items() for i in range(len(pts))))
    for (s, i), r in base.items():
        scale = 60000 if s.startswith("lab") else 30000
        check(r["base_indexed"] == "equal" and (r["pts_value"], r["pts_timescale"]) == (clocks[s][i], scale)
              and (r["right_equal"], r["left_equal"]) == (("true", "false") if s == "right" else ("false", "true")), (s, i))
    parity = []
    solar = (1280, 720, 11000, 50000, 140)
    for name, s, label, profile in [("spatial-sample", "apple", "apple", (1280, 1280, 11800, 46900, 200)),
                                   ("solar-6-parity", "lab6", "solar-6", solar),
                                   ("solar-14-parity", "lab14", "solar-14", solar)]:
        reference = table(root, name, "index", product(range(len(clocks[s]))))
        photos(root, label, len(reference), profile, reference)
        for (i,), r in reference.items():
            shared([base[s, i], r], "pts_value pts_timescale", (s, i))
            parity.append(r)
    ends = [25999, 26820, 27899, 28030, 28150]
    cuts = table(root, "spatial-tails", "end_30k index", ((t, i) for t in ends for i, pts in enumerate(apple) if pts < t))
    for (end, i), r in cuts.items():
        check((r["pts_value"], r["pts_timescale"]) == (apple[i], 30000), (end, i))
        parity.append(r)
    check(all(r["indexed"] == "equal" and r["direct"] in ("empty", "equal")
              and 0 <= r["matched"] <= r["attempted"] for r in parity), "Reverse-seek parity")
    print(f'Reverse seeks, {len(parity)} indexed equal, {sum(r["direct"] == "empty" for r in parity)} direct empty. '
          f'{len(base)} base-view checks, {len(clocks["right"])} right-eye controls')

    leading = [0, 1, 1000, 1001, 1002, 10011, 22022, 25024, 25025, 26026, 27027, 28028, 29029, 39039, 83083]
    edits = [(s, 8870) for s in leading]
    for i in range(120):
        start = 1001 * i + (0, 1, 1000, 999, 500, 733)[i % 6]
        edits.append((start, min((1, 3, 317, 1000, 1001, 2002, 8044)[i % 7], 121615 - start)))
    trims = table(root, "spatial-edits", "start_30k duration_30k", edits)
    sources = {"Apple-MVHEVC.mov": (0, 121615), **{f"trim-{t}.mov": (0, t) for t in ends}}
    for (start, length), r in trims.items():
        count = (start + length - 1) // 1001 - start // 1001 + 1
        missing = count - r["decoded_pairs"]
        first = (start // 1001 + missing) * 1001 - start
        check(r["source_pairs"] == count and 0 <= missing <= count
              and r["first_pts_30k"] == ("" if missing == count else max(0, first))
              and r["reverse_equal"] == (0 if missing else count)
              and r["source_equal"] == ("false" if missing else "true")
              and r["result"] == ("rejected_missing_first" if missing else "matched"), (start, length))
        if length == 8870 and not missing:
            sources[f"case-{start}.mov"] = (start, length)
    accepted = sum(r["result"] == "matched" for r in trims.values())
    check(accepted == 119, "Trim acceptance count")
    print(f'Pass-through cuts, {accepted}/{len(trims)} matched, {len(trims)-accepted} missing-prefix rejections, '
          f'{total(trims.values(), "reverse_equal")} reverse checks')

    times = {s: [max(0, t - start) / 30000 for t in apple if t + 1001 > start and t < start + length]
             for s, (start, length) in sources.items()}
    seeks = table(root, "native-clock", "source index", ((s, i) for s, ts in times.items() for i in range(len(ts))))
    for (s, i), r in seeks.items():
        check(r["count"] == len(times[s]) and r["clock_position_match"] == r["player_consistent"] == "true"
              and r["failed"] == "false" and r["error_us"] == 0, (s, i))
        close(r["actual"], times[s][i], (s, i), 1e-12)
        close(r["expected"], times[s][i], (s, i), 1e-12)
    starts = table(root, "native-start", "build source startIndex",
                   ((b, s, i) for b, s in product(("prior", "bounded"), times)
                    for i in (0, len(times[s]) // 2, len(times[s]) - 2, len(times[s]) - 1)))
    for (build, s, i), r in starts.items():
        check(r["waiting"] == r["failed"] == r["timeout"] == "false" and r["terminalIndex"] + 1 == r["count"] == len(times[s])
              and r["end"] == r["stopPosition"] and (build == "prior" or r["backsteps"] == 0), (build, s, i))
        close(r["end"], sources[s][1] / 30000, (build, s, i), 1e-12)
    print(f'Native clock, {len(seeks)} seeks. Backsteps across {len(starts)//2} starts per build, '
          f'{total(starts.values(), "backsteps")} → 0')


def pause_selection(root):
    """Recompute the image from both clocks with independent integer arithmetic."""
    methods = ("prior", "reorder", "current")
    expected = set()
    for trial, method, fmt, step, r in product(range(1, 4), methods, ("standard", "spatial"), range(70), range(3)):
        rate = (0.25, 1, 4)[(r + step) % 3]
        boundary = (27 if step % 2 else 3) + (r + 2 * step) % 3
        expected.add((trial, method, fmt, rate, boundary, step * 31 % 70 * 10))
    rows = table(root, "pause", "trial method format rate frameBoundary leadUs", expected,
                 "order input heldUs selectedIndex playerValue playerScale playerIndex extraSeeks readyUs")
    for key, row in rows.items():
        trial, method, fmt = key[:3]
        check(row["order"] == (methods.index(method) - trial + 1) % 3 + 1 and
              row["input"] == int(fmt == "spatial"), f"Pause run order {key}")
        check(all(type(v) is int and v >= 0 for col, v in row.items()
                  if col not in ("method", "format", "rate")), f"Pause counters {key}")
        check(row["playerScale"] > 0 and row["extraSeeks"] == int(method == "current"), f"Pause seeks {key}")
        selected = ((2 * row["heldUs"] + 1) * 30) // 2_000_000
        parked = row["playerValue"] * 30 // row["playerScale"]
        check((selected, parked) == (row["selectedIndex"], row["playerIndex"]), f"Pause image {key}")
    for method, errors, p50, p95 in zip(methods, (396, 245, 0), (93, 96, 2405), (307, 483, 3044)):
        selection = [r for r in rows.values() if r["method"] == method]
        waits = sorted(r["readyUs"] for r in selection)
        actual = sum(r["selectedIndex"] != r["playerIndex"] for r in selection)
        check(len(selection) == 1260 and actual == errors and median(waits) == p50 and
              waits[math.ceil(0.95 * len(waits)) - 1] == p95, f"Pause measurements {method}")
        print(f"Authored pause, {method}, {actual}/{len(selection)} disagreements, median {p50} µs, P95 {p95} µs")


def compare_tracking(root, rerun):
    """Compare every published CSV field in the decision-time regression, including counts and blank cells."""
    groups = [
        ("synthetic", "motion hz first_seed", "dense sparse attachment-dense attachment-sparse turns-dense "
         "turns-attachment adaptive-dense adaptive-attachment"),
        ("synthetic", "motion hz gap model", "adaptive-recovery"),
        ("synthetic", "gap_us hz rotation_deg truth", "turn-returns"),
        ("recorded", "sequence input delay_samples stride phase method", "mocap adaptive-mocap"),
        ("recorded", "room input condition method", "fusion"),
        ("recorded", "rooms input condition method", "fusion-tails"),
        ("recorded", "rooms input condition base_us gap_ms window method", "fusion-outages")
    ]
    counts = {"synthetic": 0, "recorded": 0}
    for domain, columns, names in groups:
        for name in names.split():
            filename = name + ".csv"
            check(not (root / filename).samefile(rerun / filename), f"Supply a separate rerun of {filename}")
            # Compare the saved decimal strings. Do not round-trip through float or use a tolerance.
            expected = table(root, name, columns, None, convert=str)
            actual = table(rerun, name, columns, expected, convert=str)
            for key, row in expected.items():
                if actual[key] != row:
                    fields = sorted(k for k in row.keys() | actual[key].keys() if row.get(k) != actual[key].get(k))
                    raise ValueError(f"{name} {key}: changed {', '.join(fields)}")
            counts[domain] += len(expected)
    check(counts == {"synthetic": 1794, "recorded": 9872}, "Tracking comparison coverage")
    print("Tracking comparison, 1,794 synthetic and 9,872 optical, fusion and outage rows identical at saved precision")


def authored_pictures(root):
    """Check the two clock domains independently on the four archived movies."""
    clips = (("hiddenStop", "standard"), ("phoneLift", "spatial"),
             ("hiddenStop", "spatial"), ("phoneLift", "standard"))
    counts = {"hiddenStop": 240, "phoneLift": 225}
    methods = ("default", "rounded", "rational")
    requests = table(root, "frame-requests", "take format policy index",
                     {(t, f, p, i) for t, f in clips for p in methods for i in range(counts[t])},
                     "requestValue requestScale actualValue actualScale actualIndex "
                     "matchesIntendedPixels matchesReportedPixels")
    errors = {p: [] for p in methods}
    differs_from_request = {p: 0 for p in methods}
    for key, row in requests.items():
        take, _, policy, i = key
        check(all(type(v) is int and v >= 0 for k, v in row.items()
                  if k not in ("take", "format", "policy")), f"Invalid frame value {key}")
        rounded = policy == "rounded"
        target = ((i * 1_000_000 + 15) // 30, 1_000_000) if rounded else (i, 30)
        check((row["requestValue"], row["requestScale"]) == target, f"Frame request {key}")
        n, d, j = row["actualValue"], row["actualScale"], row["actualIndex"]
        check(d > 0 and j < counts[take] and n * 30 == d * j, f"Returned picture time {key}")
        if rounded:
            check(j == i - int(i % 3 == 1), f"Wrong rounded frame {key}")
        # These specific movies have distinct content at every timestamp.
        check(row["matchesReportedPixels"] == 1 and row["matchesIntendedPixels"] == int(j == i),
              f"Returned picture pixels {key}")
        differs_from_request[policy] += int(n * target[1] != d * target[0])
        errors[policy].append(abs(i - j))
    for policy, misses, off_request, p95, peak in zip(methods, (895, 310, 0), (895, 620, 0),
                                                    (14, 1, 0), (21, 1, 0)):
        values = sorted(errors[policy])
        check((len(values), sum(map(bool, values)), differs_from_request[policy],
               values[math.ceil(.95 * len(values)) - 1], max(values)) ==
              (930, misses, off_request, p95, peak), f"Frame request controls {policy}")

    check(requests["phoneLift", "standard", "default", 224]["actualIndex"] == 203,
          "Expected the H.264 phone tail 21 frames early")

    runs = table(root, "frame-timing", "trial order take format",
                 {(r, k, *clips[(r + k - 2) % 4]) for r, k in product(range(1, 5), repeat=2)},
                 "sha256 codec width_px height_px frames distinct_frames measured_requests first_index "
                 "active_comparisons successor_comparisons terminal_checks first_ms median_ms p95_ms "
                 "max_ms read_peak_rss_bytes")
    digests = {}
    for key, row in runs.items():
        _, _, take, fmt = key
        n = counts[take]
        digest = row["sha256"]
        check(isinstance(digest, str) and len(digest) == 64 and all(c in "0123456789abcdef" for c in digest)
              and digests.setdefault((take, fmt), digest) == digest, f"Timing fixture {key}")
        check(row["codec"] == ("H.264" if fmt == "standard" else "MV-HEVC")
              and (row["width_px"], row["height_px"]) == (1280, 720), f"Timing movie {key}")
        check(row["frames"] == row["distinct_frames"] == row["measured_requests"] == n
              and row["first_index"] == (67 if n == 240 else 31), f"Timing requests {key}")
        check((row["active_comparisons"], row["successor_comparisons"], row["terminal_checks"]) ==
              (2 * n, 2 * (n - 1), 2), f"Timing comparisons {key}")
        check(all(type(row[k]) is int for k in ("trial", "order", "frames", "distinct_frames", "first_index",
                                                 "measured_requests", "active_comparisons", "successor_comparisons",
                                                 "terminal_checks", "read_peak_rss_bytes")), f"Timing counters {key}")
        check(0 < row["median_ms"] <= row["p95_ms"] <= row["max_ms"]
              and 0 < row["first_ms"] == row["max_ms"] and row["read_peak_rss_bytes"] > 0,
              f"Timing measurements {key}")
    check(len(set(digests.values())) == 4, "Expected four separate movie files")
    for metric, low, high in (("first_ms", 118.6, 144.8), ("median_ms", 17.0, 18.0),
                              ("p95_ms", 18.8, 20.8), ("read_peak_rss_bytes", 37.8, 44.0)):
        scale = 2**20 if metric == "read_peak_rss_bytes" else 1
        values = [row[metric] / scale for row in runs.values()]
        close(min(values), low, f"Minimum {metric}", .05001)
        close(max(values), high, f"Maximum {metric}", .05001)
    published = ((132.14, 17.63, 19.66, 38.73), (130.00, 17.28, 19.57, 40.85),
                 (129.62, 17.13, 19.10, 41.34), (125.26, 17.78, 20.05, 38.38))
    for clip, targets in zip(clips, published):
        group = [row for key, row in runs.items() if key[2:] == clip]
        for metric, target in zip(("first_ms", "median_ms", "p95_ms", "read_peak_rss_bytes"), targets):
            scale = 2**20 if metric == "read_peak_rss_bytes" else 1
            close(median(row[metric] for row in group) / scale, target, f"{clip} {metric}", .00501)
    print(f"Authored movies: {len(requests)} generator requests, "
          f"{total(runs.values(), 'active_comparisons') + total(runs.values(), 'successor_comparisons')} "
          f"indexed raster comparisons across {len(runs)} runs")

    sync_study(root, requests, digests)


def sync_study(root, original, hashes):
    """Evaluate the measured and nominal sync maps without using the study driver."""
    formats = ("standard", "spatial")
    design = {}
    for trial in (1, 2):
        for i, (k, fmt) in enumerate(product((1, 6, 15, 30), formats), 1):
            design[f"orbit-{trial}-{fmt}-{k}"] = trial, i if trial == 1 else 9 - i, "steadyOrbit", fmt, k, 96
        for i, (take, fmt) in enumerate(product(("hiddenStop", "phoneLift"), formats), 1):
            n = 240 if take == "hiddenStop" else 225
            design[f"control-{trial}-{take}-{fmt}"] = trial, i, take, fmt, 30, n
    movies = table(root, "sync-movies", "clip", {(c,) for c in design},
                   "trial order take format interval sha256 takeSHA256 bytes codec width_px height_px frames "
                   "distinct_frames measured_requests first_index active_comparisons successor_comparisons "
                   "terminal_checks first_ms median_ms p95_ms max_ms read_peak_rss_bytes")
    samples = table(root, "sync-samples", "clip index", {(c, i) for c, spec in design.items() for i in range(spec[-1])},
                    "fullSync default defaultIntended defaultReported rounded roundedIntended roundedReported "
                    "rational rationalIntended rationalReported")

    def digest(value):
        return isinstance(value, str) and len(value) == 64 and all(x in "0123456789abcdef" for x in value)

    takes = {}
    scores = {True: [0] * 7, False: [0] * 7}
    for clip, (trial, order, take, fmt, k, count) in design.items():
        movie = movies[clip,]
        orbit = take == "steadyOrbit"
        check(digest(movie["sha256"]) and digest(movie["takeSHA256"]) and
              takes.setdefault(take, movie["takeSHA256"]) == movie["takeSHA256"], f"Sync input {clip}")
        check(all(type(movie[f]) is int for f in movie if f not in
                  ("clip", "take", "format", "sha256", "takeSHA256", "codec") and not f.endswith("_ms")),
              f"Sync counters {clip}")
        check((movie["trial"], movie["order"], movie["take"], movie["format"], movie["interval"]) ==
              (trial, order, take, fmt, k) and movie["codec"] == ("H.264" if fmt == "standard" else "MV-HEVC")
              and (movie["width_px"], movie["height_px"]) == (1280, 720), f"Sync design {clip}")
        check(movie["frames"] == movie["measured_requests"] == movie["distinct_frames"] == count and
              movie["first_index"] == {96: 37, 225: 31, 240: 67}[count] and
              (movie["active_comparisons"], movie["successor_comparisons"], movie["terminal_checks"]) ==
              (2 * count, 2 * count - 2, 2), f"Sync timing coverage {clip}")
        check(0 < movie["median_ms"] <= movie["p95_ms"] <= movie["max_ms"] and
              0 < movie["first_ms"] <= movie["max_ms"] and movie["read_peak_rss_bytes"] > 0 and movie["bytes"] > 0,
              f"Sync timing {clip}")
        if not orbit and trial == 1:
            check(movie["sha256"] == hashes[take, fmt], f"Original movie digest {clip}")
        pins = [i for i in range(count) if samples[clip, i]["fullSync"]]
        check(pins and pins[0] == 0, f"First sync sample {clip}")
        if orbit:
            stride = {1: (1, 1), 6: (5, 4), 15: (13, 12), 30: (29, 28)}[k][formats.index(fmt)]
            check(pins == list(range(0, count, stride)), f"Observed sync map {clip}")
        for i in range(count):
            r = samples[clip, i]
            check(all(type(v) is int for key, v in r.items() if key != "clip") and r["fullSync"] in (0, 1),
                  f"Sync sample {clip} {i}")
            for policy in ("default", "rounded", "rational"):
                j = r[policy]
                check(0 <= j < count and r[policy + "Reported"] == 1 and r[policy + "Intended"] == int(i == j),
                      f"Sync pixels {clip} {i} {policy}")
                if not orbit and trial == 1:
                    check(j == original[take, fmt, policy, i]["actualIndex"], f"Replayed selection {clip} {i}")
            check(r["rational"] == i and r["rounded"] == i - int(i % 3 == 1), f"Exact requests {clip} {i}")
            # Minimize the distance first. Resolve ties by an independent forward scan.
            distance = min(abs(j - i) for j in pins)
            candidates = [j for j in pins if abs(j - i) == distance]
            actual = r["default"]
            check(actual == candidates[0], f"Archived nearest sync observation {clip} {i}")
            nominal = min(range(0, count, k), key=lambda j: abs(j - i))
            values = (1, actual != nominal, len(candidates) > 1, i > pins[-1], actual < i, actual > i, r["rounded"] != i)
            scores[orbit] = [a + b for a, b in zip(scores[orbit], values)]
    check(len(set(takes.values())) == 3 and len({m["sha256"] for m in movies.values()}) == 24, "Sync fixture IDs")
    check(scores[True] == [1536, 942, 66, 74, 578, 438, 512] and
          scores[False] == [1860, 1740, 32, 88, 955, 835, 620], "Sync map coverage and misses")
    a, b = (f"control-{trial}-hiddenStop-standard" for trial in (1, 2))
    shifts = [abs(samples[a, i]["default"] - samples[b, i]["default"]) for i in range(240)]
    check([shifts.count(d) for d in (0, 2, 27)] == [43, 184, 13] and
          (samples[a, 43]["default"], samples[b, 43]["default"]) == (56, 29), "Re-encode example")
    print("Sync map predicted 1,536/1,536 defaults on Steady orbit and 1,860/1,860 on the two control exports")

    views = {"standard": ("center",), "spatial": ("left", "right")}
    keys = {(clip, i, v) for clip, (_, _, take, fmt, _, n) in design.items() if take == "steadyOrbit"
            for i in range(n) for v in views[fmt]}
    quality = table(root, "sync-fidelity", "clip index view", keys, "referenceSHA256 squaredRGB peak swappedSquaredRGB")
    references = {}
    channels = 1280 * 720 * 3
    for (clip, i, view), r in quality.items():
        ref, err, peak, swapped = (r[f] for f in ("referenceSHA256", "squaredRGB", "peak", "swappedSquaredRGB"))
        check(type(i) is int and digest(ref) and references.setdefault((i, view), ref) == ref,
              f"Reference mismatch {clip} {i} {view}")
        check(type(err) is int and type(peak) is int and 0 < peak <= 255 and peak ** 2 <= err <= channels * peak ** 2,
              f"RGB score {clip} {i} {view}")
        check(swapped == "" if view == "center" else type(swapped) is int and err < swapped <= channels * 255 ** 2,
              f"Swapped control {clip} {i} {view}")
        if design[clip][0] == 2:
            prior = quality[clip.replace("orbit-2-", "orbit-1-"), i, view]
            check(all(r[key] == prior[key] for key in r if key != "clip"), f"Replicate {clip} {i} {view}")
    check(len(set(references.values())) == 288, "Orbit reference diversity")
    targets = {
        "standard": [(2444874, 35.46, 153, 10.950, 13.138), (2190770, 38.68, 120, 14.121, 13.965),
                     (1635532, 38.68, 123, 14.648, 15.803), (1490759, 38.71, 123, 15.705, 15.609)],
        "spatial": [(4035809, 41.21, 71, 10.772, 12.823), (2804099, 42.36, 64, 13.725, 14.171),
                    (2505339, 42.34, 66, 15.463, 14.552), (2471769, 42.29, 66, 15.333, 15.341)]}
    for fmt, conditions in targets.items():
        for k, (size, db, peak, first, second) in zip((1, 6, 15, 30), conditions):
            for trial, ms in enumerate((first, second), 1):
                name = f"orbit-{trial}-{fmt}-{k}"
                rows = [r for (c, _, _), r in quality.items() if c == name]
                mse = total(rows, "squaredRGB") / (channels * len(rows))
                close(10 * math.log10(255 ** 2 / mse), db, f"Orbit pooled RGB {name}", .00501)
                check(max(r["peak"] for r in rows) == peak and movies[name,]["bytes"] == size and
                      movies[name,]["median_ms"] == ms, f"Orbit cost {name}")
    print("Orbit fidelity, 2,304 view comparisons and 1,536 off-eye controls checked")


def reader_concurrency(root):
    # Balanced process order, validated independently of the Swift driver.
    cases = {4: (4, ("control", "slots", "queue", "bounded")),
             16: (6, ("slots", "queue", "bounded")),
             32: (6, ("slots", "queue", "bounded"))}
    design = {(width, t + 1, j + 1, methods[(t + j) % len(methods)])
              for width, (trials, methods) in cases.items()
              for t, j in product(range(trials), range(len(methods)))}
    metrics = "wall_ms median_ms p95_ms worst_ms peak_rss_bytes"
    rows = table(root, "reader-bursts", "width trial order variant", design,
                 "status deadline_s rounds requests pictures reference_sha256 " + metrics)
    digests = {4: "cfd89bd97b30f455f73b4587a96c4586871c0e095ab4ab077ef3e2da512ac4d9",
               16: "60ec1f964dc0e4310414e530d008ddd950d6384369b36f6021fdfc7d17bbe2a7",
               32: "1ef64bb1fb62d329cb1df7ad461c58c0eb709945b939e449e3cdffa0f1c2fcbf"}
    for key, r in rows.items():
        width = key[0]
        check(all(type(r[k]) is int for k in "width trial order rounds requests pictures peak_rss_bytes".split())
              and (r["status"], r["deadline_s"], r["rounds"], r["requests"], r["pictures"]) ==
              ("ok", 12, 6, 6 * width, 9 * width), f"Burst design {key}")
        check(r["reference_sha256"] == digests[width] and r["peak_rss_bytes"] > 0 and
              0 < r["median_ms"] <= r["p95_ms"] <= r["worst_ms"] <= r["wall_ms"] < 12_000,
              f"Burst evidence {key}")

    # Trials use the median of per-process statistics. Selections overlap
    # within a burst, so wall time does not equal the sum of request times.
    reported = {
        (4, "control"): (177.08, 23.77, 26.51, 75.49),
        (4, "slots"): (181.39, 24.16, 26.95, 77.61),
        (4, "queue"): (178.88, 23.95, 27.02, 76.83),
        (4, "bounded"): (177.95, 23.67, 26.98, 76.04),
        (16, "slots"): (569.74, 51.62, 90.34, 111.14),
        (16, "queue"): (526.67, 63.42, 83.57, 132.72),
        (16, "bounded"): (574.13, 53.04, 91.27, 111.87),
        (32, "slots"): (1051.73, 94.99, 166.94, 119.54),
        (32, "queue"): (1023.79, 135.17, 163.07, 192.64),
        (32, "bounded"): (1037.53, 95.36, 163.39, 120.01),
    }
    for (width, method), targets in reported.items():
        samples = [r for (w, _, _, m), r in rows.items() if (w, m) == (width, method)]
        for field, value in zip(("wall_ms", "median_ms", "p95_ms", "peak_rss_bytes"), targets):
            unit = 2**20 if field == "peak_rss_bytes" else 1
            close(median(r[field] for r in samples) / unit, value, f"{width} {method} {field}", .00501)

    methods = ("control", "bounded")
    scans = table(root, "reader-scans", "trial order variant",
                  {(t, j, methods[(t + j) % 2]) for t, j in product(range(1, 7), (1, 2))},
                  "method workers width_px duration_ticks_60000 events pairs elapsed_ms ms_per_pair "
                  "peak_rss_bytes summary_bytes attempted matched depth_labels rows_sha256")
    for key, r in scans.items():
        fields = "method workers width_px duration_ticks_60000 events pairs summary_bytes attempted matched depth_labels"
        check(tuple(r[f] for f in fields.split()) == ("scan", 3, 1280, 480_000, 241, 240, 32_640, 8566, 5603, 5560)
              and r["rows_sha256"] == "6629a2a26dcac54bb6789aa117eae77d8827375186e5a232d3f872b6410a7c71"
              and r["elapsed_ms"] > 0 and r["peak_rss_bytes"] > 0, f"Scan parity {key}")
        close(r["elapsed_ms"] / r["pairs"], r["ms_per_pair"], f"Per-pair time {key}")
    for method, elapsed, peak in [("control", 972.71, 97.77), ("bounded", 979.69, 97.05)]:
        samples = [r for (_, _, m), r in scans.items() if m == method]
        close(median(r["elapsed_ms"] for r in samples), elapsed, method + " scan time", .00501)
        close(median(r["peak_rss_bytes"] for r in samples) / 2**20, peak, method + " scan RSS", .00501)
    print(f"Shared readers: {len(rows)} processes, {total(rows.values(), 'requests')} requests, "
          f"{total(rows.values(), 'pictures')} comparisons, {len(scans)} scan controls")


def reader_intervals(root):
    # Preserve the four-clip rotation. Within each pair alternate which
    # implementation goes first. Also check input movie and control counts.
    source = table(root, "frame-timing", "trial order", set(product(range(1, 5), range(1, 5))))
    rows = table(root, "reader-intervals", "trial order", set(product(range(1, 5), range(1, 9))),
                 "variant take format sha256 codec width_px height_px frames distinct_frames "
                 "measured_requests first_index active_comparisons successor_comparisons terminal_checks "
                 "first_ms median_ms p95_ms max_ms read_peak_rss_bytes")
    for (trial, order), r in rows.items():
        selection, position = divmod(order - 1, 2)
        reference = source[trial, selection + 1]
        key = f"Reader interval {trial}/{order}"
        check(r["variant"] == ("control", "bounded")[(selection + position) % 2], key + " order")
        shared((reference, r), "take format sha256 codec width_px height_px frames distinct_frames "
               "measured_requests first_index active_comparisons successor_comparisons terminal_checks", key)
        check(0 < r["median_ms"] <= r["p95_ms"] <= r["max_ms"] and
              0 < r["first_ms"] <= r["max_ms"] and r["read_peak_rss_bytes"] > 0, key + " costs")
    for variant, expected in [("control", (17.45, 19.43, 131.41, 39.34)), ("bounded", (17.56, 19.96, 132.86, 39.56))]:
        samples = [r for r in rows.values() if r["variant"] == variant]
        for field, target in zip(("median_ms", "p95_ms", "first_ms", "read_peak_rss_bytes"), expected):
            unit = 2**20 if field == "read_peak_rss_bytes" else 1
            close(median(r[field] for r in samples) / unit, target, f"{variant} {field}", .00501)
    print(f"Reader intervals: {total(rows.values(), 'measured_requests')} selections, "
          f"{total(rows.values(), 'active_comparisons') + total(rows.values(), 'successor_comparisons')} comparisons")


def reader_trace(root):
    rows = table(root, "reader-trace", "sequence", {(i,) for i in range(1, 221)},
                 "operation start_ns duration_ns")
    events = {"hold": [], "wait": [], "interval": []}
    last = 0
    for (i,), r in sorted(rows.items()):
        start, duration = r["start_ns"], r["duration_ns"]
        check(type(i) is type(start) is type(duration) is int and duration > 0
              and start >= last and (i != 1 or start == 0), f"Trace time {i}")
        events[r["operation"]].extend(((start, 1), (start + duration, -1)))
        last = start
    for op, count, peak in [("hold", 120, 4), ("wait", 72, 12), ("interval", 28, 2)]:
        active = list(accumulate(change for _, change in sorted(events[op])))
        check(len(active) == count * 2 and min(active) >= 0 and max(active) == peak and active[-1] == 0,
              f"Unbalanced or unexpected {op} trace")
    print("Instruments: 220 paired intervals, four active readers and twelve waiting at peak")


def pose_timing(root):
    design = ("benchEvents benchSeconds warmups batches opensPerBatch readsPerBatch benchChecksum "
              "traces events ticks openings tiedSources futureReads preZeroReads auditChecksum")
    decisions = "acquired corrected reacquired yawRejected turnConfirmed missed removed ignored outlier"
    costs = "openReadMedianUs openReadP95Us readMedianNs readP95Ns"
    rows = table(root, "pose-timing", "process", product(range(1, 6)), f"{costs} {design} {decisions}")
    shared(rows.values(), f"{design} {decisions}", "Pose workload")
    expected = (8192, 60, 3, 31, 16, 16384, 1144510624568392, 240, 79462, 344484,
                4080, 2430, 138712, 580, 11325548396598627636)
    integers = set(("process " + design + " " + decisions).split()) - {"benchSeconds"}
    for key, r in rows.items():
        check(all(type(r[k]) is int and r[k] > 0 for k in integers)
              and tuple(r[k] for k in design.split()) == expected, f"Pose design {key}")
        counts = tuple(r[k] for k in decisions.split())
        check(counts == (256, 52758, 13420, 636, 4, 6468, 66, 2619, 3235)
              and sum(counts) == r["events"], f"Pose decisions {key}")
        check(0 < r["openReadMedianUs"] <= r["openReadP95Us"] and
              0 < r["readMedianNs"] <= r["readP95Ns"], f"Pose costs {key}")
    print(f"Pose timing, five processes, median open + read {median(r['openReadMedianUs'] for r in rows.values()):.2f} µs, "
          f"query {median(r['readMedianNs'] for r in rows.values()):.2f} ns")


def motion_inputs(root):
    integers = "index cursor_us width_px height_px pair_bytes peak_rss_bytes"
    shifts = "prediction_dx_mm event_dx_mm net_dx_mm"
    rows = table(root, "motion-inputs", "run step", product(range(1, 8), range(9)),
                 f"phase {integers} open_ms open_and_first_ms read_ms {shifts}")
    examples = [("Cruise", 45, (3.396, 1.604, 5.000)), ("Stop", 63, (0.985, -1.024, -0.039))]
    for (run, step), r in rows.items():
        key = f"Motion inputs {run}/{step}"
        check(all(type(r[k]) is int for k in ("run step " + integers).split()), key + " counters")
        phase, i, expected = examples[step % 2]
        check((r["phase"], r["index"], r["cursor_us"]) == (phase, i, ((2*i + 1) * 1_000_000 + 30) // 60), key)
        check((r["width_px"], r["height_px"]) == (1280, 720) and
              8 * r["width_px"] * r["height_px"] == r["pair_bytes"] <= r["peak_rss_bytes"], key + " memory")
        check(r["read_ms"] > 0, key + " read")
        if step:
            check(r["open_ms"] == r["open_and_first_ms"] == "" and
                  r["peak_rss_bytes"] >= rows[run, step - 1]["peak_rss_bytes"], key + " repeat")
        else:
            # The launch clock also covers setup between open and first read. Allow rounding of all three.
            check(r["open_ms"] > 0 and r["open_ms"] + r["read_ms"] <= r["open_and_first_ms"] + .00151, key + " launch")
        shared((r, rows[1, step % 2]), shifts, key)
        for k, reference in zip(shifts.split(), expected):
            close(r[k], reference, key + " " + k, .000501)
        close(r["prediction_dx_mm"] + r["event_dx_mm"], r["net_dx_mm"], key + " signed closure")
    launch = [r["open_and_first_ms"] for (_, step), r in rows.items() if step == 0]
    reads = [r["read_ms"] for (_, step), r in rows.items() if step > 0]
    print(f"Motion inputs, median of 7 launches {median(launch):.3f} ms, "
          f"56 switches, median/P95 {median(reads):.3f}/{p95(reads):.3f} ms")


def frame_motion(root):
    # For generated inputs, count coincidences with the 30 Hz picture starts.
    # Each final interval includes the endpoint. Earlier intervals stop one tick short.
    pictures = dict(hiddenStop=240, hiddenMotion=240, phoneLift=225, delayedSlide=180, steadyOrbit=360,
                    microJitter=330, yawFlipStress=165, temporaryLoss=180, hardLoss=210, reacquireOffset=225)
    coverage = {}
    for take, hz in product(pictures, (30, 60, 100)):
        n = pictures[take]
        reports = n * hz // 30 + 1
        later = reports - (n // 3 if hz == 100 else n)
        coverage[take, hz, "standard" if take == "phoneLift" else "upright"] = (
            n, reports, later, n - 1 if hz == 30 else 0, {30: 0, 60: 1, 100: n}[hz])
    # Recorded clocks are irregular. Both models must cover the same archived intervals.
    measured = {"xyz": (902, 2996, 2924, 3, 899), "rpy": (829, 2738, 2732, 4, 821),
                "desk": (701, 2331, 2325, 1, 700), "desk2": (745, 2424, 2379, 10, 732),
                "360": (860, 2866, 2853, 0, 860), "plant": (1245, 4120, 4119, 6, 1237)}
    for name, model in product(measured, ("standard", "adaptive")):
        coverage["fr1_" + name, "recorded", model] = measured[name]
    fields = "pictures reports after_start_reports no_report multi_report"
    counts = (fields + " checked_ticks net_visible split_visible no_report_split both_ge_1mm opposing "
              "net_lt_prediction net_lt_both net_le_half_sum")
    terms = ("prediction", "input", "net")
    lengths = [f"{term}_{q}_mm" for term, q in product(terms, ("p50", "p95", "max"))]
    plant = [f"plant_{t}_{k}" for t in (11462499, 11462500) for k in ("events", "prediction_mm", "input_mm", "net_mm")]
    rows = table(root, "frame-motion", "take input_hz model", coverage,
                 f"{counts} max_closure_mm " + " ".join(lengths + plant))
    for key, r in rows.items():
        take, hz, model = key
        n, _, later, empty, _ = coverage[key]
        check((hz == "recorded" or type(hz) is int) and all(type(r[k]) is int and r[k] >= 0 for k in counts.split())
              and tuple(r[k] for k in fields.split()) == coverage[key], f"Frame counts {key}")
        # Start, end, and two queries per later arrival. The final report coincides with the final query.
        check(r["checked_ticks"] == 2 * (n + later) - 1 and 0 <= r["max_closure_mm"] <= .002, f"Frame queries {key}")
        visible, zero, both = r["split_visible"], r["no_report_split"], r["both_ge_1mm"]
        missing = {"hiddenStop": 14, "hiddenMotion": 14, "hardLoss": 18, "reacquireOffset": 6}.get(take, 0)
        check(visible == r["net_visible"] == n - missing - int(hz == 30 and missing > 0)
              and zero == (visible - 1 if hz == 30 else empty), f"Frame visibility {key}")
        check(r["net_lt_both"] <= r["net_lt_prediction"] <= r["opposing"] <= both <= visible - zero and
              r["net_lt_both"] <= r["net_le_half_sum"] <= r["opposing"], f"Frame opposition {key}")
        # Raw vectors aren't archived. Check rank implications of exact zeros and the 1 mm gate.
        for term in terms:
            values = [r[f"{term}_{q}_mm"] for q in ("p50", "p95", "max")]
            check(0 <= values[0] <= values[1] <= values[2], f"Frame quantiles {key} {term}")
            for q, value in zip((50, 95, 100), values):
                rank = (q * visible + 99) // 100
                if term == "input" and rank <= zero:
                    check(value == 0, f"Expected zero input {key}")
                if term != "net" and rank > visible - both:
                    check(value >= 1, f"Expected substantial {term} {key}")
        peaks = [r[k + "_max_mm"] for k in terms]
        check(2 * max(peaks) <= sum(peaks) + .002, f"Peak triangle inequality {key}")
        if take == "fr1_plant":
            targets = ((12.72, 12.74), (100.73, 100.74)) if model == "adaptive" else ((12.53, 12.54), (100.87, 100.87))
            for offset, count in [(0, 2), (4, 3)]:
                events, p, u, net = (r[f] for f in plant[offset:offset + 4])
                check(type(events) is int and events == count and abs(u - p) <= net <= u + p, f"Plant update {key}")
                for value, target in zip((p, u, net), (.03, *targets[count - 2])):
                    close(value, target, f"Plant lengths {key}", .00501)
        else:
            check(all(r[k] == "" for k in plant), f"Unexpected Plant data {key}")
    outcomes = {30: (0, 0, 0, 0, 0), 60: (78, 0, 0, 0, 0), 100: (89, 10, 9, 3, 3),
                "standard": (4745, 182, 68, 39, 67), "adaptive": (4798, 204, 80, 44, 76)}
    for group, expected in outcomes.items():
        parts = [r for (_, hz, model), r in rows.items() if (model if hz == "recorded" else hz) == group]
        fields = "both_ge_1mm opposing net_lt_prediction net_lt_both net_le_half_sum"
        check(tuple(total(parts, k) for k in fields.split()) == expected, f"Opposition totals {group}")
    print(f"Frame motion, {len(rows)} cases, {total(rows.values(), 'checked_ticks')} checks, "
          f"{total(rows.values(), 'split_visible')} visible splits")


def slide_requests(root, rerun=None):
    """Separate shuffled requests from two consecutive calls on the motion example."""
    movie = "b14a79039cb3510f07614c6a4dc2e7bb783e5eec31a30707c4703fa9394f6f0c"
    take = "4d6b578556e7d8b2a490e45f01ead4da247818475cc5d08ec47a2d85f95e84e1"
    with (DEFAULT.parent / "Media/Slide-60.mov").open("rb") as f:
        check(hashlib.sha256(f.read(2_734_022)).hexdigest() == movie, "Slide-60.mov changed")
    indices = range(180)
    policies = ("default", "rounded", "rational")
    observed = "requestValue requestScale actualValue actualScale actualIndex matchesIntendedPixels matchesReportedPixels"
    # Reject values that only coincide after conversion to a float. Native
    # CMTime uses a signed 64-bit value and a positive signed 32-bit scale.
    def valid_fields(r, key):
        text = ("policy", "direction", "lifetime", "pixelSHA256", "movieSHA256", "takeSHA256")
        for name, value in r.items():
            if name in text:
                continue
            check(type(value) is int and 0 <= value < 2**63, f"Slide integer {key}, {name}")
            if name.endswith("Scale"):
                check(0 < value < 2**31, f"Slide timescale {key}, {name}")

    stamps = table(root, "slide-sync", "index", product(indices), "ptsValue ptsScale fullSync takeSHA256")
    sync = [i for i in indices if stamps[i,]["fullSync"]]
    check(sync == [0, 29, 58, 87, 116, 145, 174], "Motion example sync positions")
    for (i,), r in stamps.items():
        valid_fields(r, ("sync", i))
        check(r["takeSHA256"] == take and r["fullSync"] in (0, 1) and r["ptsScale"] == 60_000
              and r["ptsValue"] == 2_000 * i, f"Slide timestamp {i}")

    def check_request(r, key, tick=None):
        i, p, j = r["index"], r["policy"], r["actualIndex"]
        valid_fields(r, key)
        if tick is not None:
            target = (tick, 60_000)
        else:
            target = ((i * 1_000_000 + 15) // 30, 1_000_000) if p == "rounded" else (i, 30)
        check((r["requestValue"], r["requestScale"]) == target, f"Slide request {key}")
        check(j in indices and r["actualScale"] > 0 and r["actualValue"] * 30 == r["actualScale"] * j,
              f"Slide actual time {key}")
        check((r["matchesIntendedPixels"], r["matchesReportedPixels"]) == (int(j == i), 1),
              f"Slide image comparison {key}")
        return j

    shuffled = table(root, "slide-requests", "policy index", product(policies, indices), observed)
    # Call order matters when comparing shuffled selection with adjacent calls.
    order = list(indices)
    state = 0x4669656c64416e63
    for i in reversed(range(1, len(order))):
        state = (state * 6364136223846793005 + 1442695040888963407) % 2**64
        j = (state >> 32) % (i + 1)
        order[i], order[j] = order[j], order[i]
    check(list(shuffled) == list(product(policies, order)), "Slide shuffled call order")
    for key, r in shuffled.items():
        p, i = key
        j = check_request(r, key)
        expected = min(sync, key=lambda k: abs(k - i)) if p == "default" else i - int(p == "rounded" and i % 3 == 1)
        check(j == expected, f"Shuffled response {key}")
    if not rerun:
        for p in policies:
            shifts = [shuffled[p, i]["actualIndex"] - i for i in indices]
            print(f"Slide {p}: {sum(d < 0 for d in shifts)} early, {sum(d > 0 for d in shifts)} late, "
                  f"P95 {p95([abs(d) for d in shifts])} pictures.")

    folder = rerun or root
    refs = table(folder, "reference" if rerun else "slide-reference", "index", product(indices),
                 "ptsValue ptsScale pixelSHA256 movieSHA256")
    pixels = {}
    for (i,), r in refs.items():
        valid_fields(r, ("reference", i))
        digest = r["pixelSHA256"]
        check(r["movieSHA256"] == movie and isinstance(digest, str) and len(digest) == 64
              and set(digest) <= set("0123456789abcdef") and digest not in pixels, f"Slide reference digest {i}")
        check(type(r["ptsScale"]) is int and type(r["ptsValue"]) is int and r["ptsScale"] > 0
              and r["ptsValue"] * 30 == r["ptsScale"] * i, f"Slide reference time {i}")
        pixels[digest] = i

    if not rerun:
        # Check the entire archived mapping, even pictures never requested
        # in pairs. New decoders may legitimately produce other pixels.
        ordered = "".join(refs[i,]["pixelSHA256"] for i in indices)
        check(hashlib.sha256(ordered.encode("ascii")).hexdigest() ==
              "9084ca2b085ee09f78b3c760cd1a904bc605c3085b0ff253ffe17732d45e6ca2", "Slide reference map")

    def check_pairs(name, modes, ticks=False):
        # Rotate the first policy, alternate the lifetime order and balance the directions.
        design = []
        for t in range(3):
            for p in modes[t:] + modes[:t]:
                for life in (("shared", "fresh") if t == 1 else ("fresh", "shared")):
                    directions = ("forward", "reverse") if life == "fresh" else ("reverse", "forward")
                    design.extend((t + 1, p, life, direction) for direction in directions)
        layout = list(product(range(1, len(design) + 1), (1, 2)))
        pairs = table(folder, name, "pair step", layout,
                      "trial policy lifetime direction index pixelIndex pixelSHA256 movieSHA256 " + observed)
        check(list(pairs) == layout, f"{name} request sequence")
        collapsed = predicted = 0
        for n, condition in enumerate(design, 1):
            _, policy, _, direction = condition
            for step, side in enumerate((0, 1) if direction == "forward" else (1, 0), 1):
                r = pairs[n, step]
                key = name, n, step
                check(tuple(r[k] for k in ("trial", "policy", "lifetime", "direction")) == condition,
                      f"Slide pair history {key}")
                tick = 87_000 + side if ticks else None
                i = tick // 2000 if ticks else (45, 63)[side]
                j = check_request(r, key, tick)
                check(r["index"] == i and r["movieSHA256"] == movie and r["pixelIndex"] == j
                      and pixels.get(r["pixelSHA256"]) == j, f"Slide digest join {key}")
                if policy == "default":
                    # Resolve ties earlier. On a new run a different choice is evidence.
                    target = tick if ticks else i * 2000
                    expected = min(sync, key=lambda k: abs(k * 2000 - target))
                    predicted += int(j == expected)
                    check(rerun or j == expected, f"Slide default choice {key}")
                else:
                    check(j == i, f"Slide containing picture {key}")
            if policy == "default":
                collapsed += int(pairs[n, 1]["actualIndex"] == pairs[n, 2]["actualIndex"])
        return collapsed, predicted

    label = "rerun" if rerun else "archive"
    collapsed, _ = check_pairs("requests" if rerun else "slide-adjacent", policies)
    print(f"Slide {label}: 180 distinct references, 72/72 adjacent request timestamps and digests agree, "
          f"{collapsed}/12 default pairs returned one picture.")
    if rerun and not (folder / "ticks.csv").exists():
        print("Slide rerun skipped one-tick pairs because this folder has no ticks.csv.")
        return
    _, predicted = check_pairs("ticks" if rerun else "slide-ticks", ("default", "exact"), ticks=True)
    print(f"Slide {label}: 48/48 one-tick timestamps and digests agree, "
          f"{predicted}/24 default choices matched the prediction, 24/24 exact choices returned the containing picture.")


def chapters(root):
    starts = (5, 12, 18, 23, 30, 36, 41, 46, 52, 58, 63, 70, 75, 80, 87, 95, 101, 108, 114, 120)
    rows = table(root, "showcase-chapters", "run chapter", product(range(1, 4), range(1, len(starts))),
                 "cut_ms timeupdate_offset_ms label_offset_ms")
    for (_, i), r in rows.items():
        start = starts[i - 1]
        check(r["cut_ms"] == start * 1000 + 33, f"Wrong VP9 packet at cut {i}")
        for field in ("timeupdate_offset_ms", "label_offset_ms"):
            check(0 <= r[field] < 1000 * (starts[i] - start), f"Outside chapter {i} for {field}")
    for field in ("timeupdate_offset_ms", "label_offset_ms"):
        times = [r[field] for r in rows.values()]
        print(f"Showcase {field}, {len(times)} cuts, median {median(times):.3f}, P95 {p95(times):.3f}, "
              f"worst {max(times):.3f} ms on the playback clock.")


def captured_marks(root):
    cases = ("serial", "dot", "stroke")
    names = " ".join(f"{name}_{channel}" for name in cases for channel in "bgra")
    rows = table(root, "probe-pixels", "x y", product(range(305, 317), range(276, 288)), names)
    for key, row in rows.items():
        for k in names.split():
            check(type(row[k]) is int and row[k] <= 255, f"Invalid channel at {key}")
        check(all(row[name + "_a"] == 255 for name in cases), f"Unexpected alpha at {key}")
    masks = []
    for model, peak, point in [("dot", 170, (310, 283)), ("stroke", 194, (311, 279))]:
        delta = {p: [abs(r[model + "_" + c] - r["serial_" + c]) for c in "bgr"] for p, r in rows.items()}
        changed = {p for p, values in delta.items() if any(values)}
        masks.append(changed)
        count = sum(1 for values in delta.values() for v in values if v)
        check(len(changed) == 43 and count == 127, f"{model} pixel count")
        check(max(map(max, delta.values())) == max(delta[point]) == peak, f"{model} peak")
        xs, ys = zip(*changed)
        check((min(xs), max(xs), min(ys), max(ys)) == (307, 314, 278, 285), f"{model} bounds")
    check(masks[0] == masks[1], "Mismatches no longer cover the same glyph")
    print("Two captured 12 by 12 samples, same 43 pixels, peak 170 and 194 of 255.")


def text_contexts(root):
    cases = ("Opaque Global GlobalPin Pin Fixed HUD Blended Fade Opaque "
             "Reflect Rotate NoAA Smooth GroupAlpha Shadow Clip SolidPin GlobalPin "
             "SolidPin GlobalPin Global Opaque").split()
    data = table(root, "probe-context", "policy trial", product(("color", "writer"), range(1, 23)),
                 "condition shapes changed_shapes label_sheets changed_labels shape_peak")
    for (policy, i), r in data.items():
        design = 600 if i <= 9 else 520 if i <= 18 else 650
        check(r["condition"] == cases[i - 1] and r["shapes"] == design, f"Unexpected probe context in {i}")
        check(all(type(r[k]) is int for k in ("label_sheets", "changed_labels", "changed_shapes", "shape_peak")),
              f"Invalid count for {policy}, {i}")
        check(0 <= r["changed_shapes"] <= design and 0 <= r["changed_labels"] <= r["label_sheets"]
              and r["label_sheets"] > 0, f"Inconsistent counts for {policy}, {i}")
        check(0 <= r["shape_peak"] <= 255 and bool(r["changed_shapes"]) == bool(r["shape_peak"]),
              f"Peak channel value for {policy}, {i}")
        if policy == "writer":
            check(r["changed_shapes"] == r["changed_labels"] == 0, f"Writer mismatch for {i}")
    for policy in ("color", "writer"):
        rows = [r for r in data.values() if r["policy"] == policy]
        print(f"{policy} changed shape plates {total(rows, 'changed_shapes')}/{total(rows, 'shapes')}, "
              f"letter plates {total(rows, 'changed_labels')}/{total(rows, 'label_sheets')}.")


def probes(root):
    cases = ("pair", "captions", "opaque", "fading", "inherited")
    orders = (("paths", "shared", "scoped"), ("scoped", "shared", "paths"),
              ("shared", "scoped", "paths"), ("paths", "scoped", "shared"),
              ("scoped", "paths", "shared"), ("shared", "paths", "scoped"))
    batches = range(1, 7)
    positions = {}
    for case, i in product(cases, batches):
        pair = ("paths", "scoped") if i % 2 else ("scoped", "paths")
        for n, policy in enumerate(orders[i - 1] if case == "captions" else pair):
            positions[case, i, policy] = n + 1
    for study in ("probe-contention", "probe-contention-load"):
        rows = table(root, study, "case round renderer", positions,
                     "position contexts draws mismatches lane0_bad changed_bytes peak overlap_ms wall_ms")
        print(study)
        for key, r in rows.items():
            check(r["position"] == positions[key], f"Unexpected renderer order in {key}")
            check(r["contexts"] == 4 and r["draws"] == 800, f"Unexpected workload in {key}")
            check(0 < r["overlap_ms"] <= r["wall_ms"], f"No common drawing interval in {key}")
            n, lane, changed, peak = (r[k] for k in ("mismatches", "lane0_bad", "changed_bytes", "peak"))
            check(all(type(v) is int and v >= 0 for v in (n, lane, changed, peak)), f"Bad counts in {key}")
            check(lane <= min(200, n) and n - lane <= 600 and n <= changed <= n * 640 * 360 * 4,
                  f"Invalid pixel or drawing counts in {key}")
            check((peak == 0 if n == 0 else 0 < peak <= 255), f"Invalid channel delta in {key}")
            check(n == 0 or r["renderer"] == "paths", f"Unexpected mismatch in {key}")
        for case in cases:
            for model in (orders[0] if case == "captions" else ("paths", "scoped")):
                group = [rows[case, i, model] for i in batches]
                bad = total(group, "mismatches")
                effects = [100 * (rows[case, i, model]["wall_ms"] / rows[case, i, "paths"]["wall_ms"] - 1)
                           for i in batches]
                print(f"{case} {model}, {bad}/{total(group, 'draws')} different, {total(group, 'lane0_bad')} "
                      f"in first context, peak {max(r['peak'] for r in group)}, "
                      f"median batch {median(r['wall_ms'] for r in group):.3f} ms, "
                      f"paired wall change {median(effects):+.2f}% ({min(effects):+.2f} to {max(effects):+.2f}%).")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("directory", nargs="?", type=Path, default=DEFAULT, help="Measurements directory")
    parser.add_argument("--compare-tracking", type=Path, metavar="DIR",
                        help="Also compare all 15 tracking tables with separate same-name CSVs in DIR, field for field")
    parser.add_argument("--compare-slide", type=Path, metavar="DIR",
                        help="Check a fresh SlideProof run, allowing different default thumbnail choices")
    args = parser.parse_args()
    root = args.directory
    if args.compare_tracking:
        compare_tracking(root, args.compare_tracking)
    fusion(root)
    adaptive(root)
    returns(root)
    reference_drift(root)
    outages(root)
    stereo(root)
    for lab in ("solar-6", "solar-14"):
        dials(root, lab)
    playback(root)
    pause_selection(root)
    authored_pictures(root)
    reader_concurrency(root)
    reader_intervals(root)
    reader_trace(root)
    pose_timing(root)
    frame_motion(root)
    motion_inputs(root)
    slide_requests(root)
    if args.compare_slide:
        slide_requests(root, rerun=args.compare_slide)
    chapters(root)
    captured_marks(root)
    text_contexts(root)
    probes(root)
    print("PASS. Table consistency, derived metrics and Slide-60 file identity. No sensor replay, pixel decode or device run.")


if __name__ == "__main__":
    try:
        main()
    except (OSError, csv.Error, KeyError, ArithmeticError, ValueError, TypeError) as error:
        sys.exit(f"Audit failed: {error}")
