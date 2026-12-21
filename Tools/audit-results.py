#!/usr/bin/env python3
"""Cross-check frozen measurement tables offline with Python 3.8+.

Recompute derived results, join comparable cells by ID and check coverage.
Only the recorded summaries are available here. No raw sensor or pixel data is replayed.
"""
import argparse
import csv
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


def table(root, name, columns, expected, measures=None):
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
            row = {k: number(v) for k, v in raw.items()}
            key = tuple(row[k] for k in columns.split())
            check(key not in rows, f"{name}: duplicate {key}")
            rows[key] = row
    if isinstance(expected, int):
        check(len(rows) == expected, f"{name}: expected {expected} IDs, found {len(rows)}")
    else:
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
        shared(group, "paired queries", (room, signal, trial))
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
        adaptive, cv, fused = [ref[signal, m]["point_rms"] for m in ("adaptive", "kalmanCV", "kalman")]
        check(fused <= .8 * min(adaptive, cv), f"Frozen 20% criterion {signal}")
        print(f"Held-out {signal}, 44,953/44,958 paired. Adaptive / CV / fused point RMS (mm) "
              f'{adaptive:.3f} / {cv:.3f} / {fused:.3f}, fused P95 {ref[signal, "kalman"]["point_p95"]:.3f}')
    controls = "matched halfPositionNoise doublePositionNoise tenfoldProcessDensity correlatedMeasurements"
    for key, r in table(root, "fusion-calibration", "condition", product(controls.split())).items():
        for num, ratio in [("nis_sum", "mean_nis"), ("above95", "fraction_above95"), ("above99", "fraction_above99")]:
            close(r[num] / r["updates"], r[ratio], key, 1e-12)
        close(r["lag_xy"] / math.sqrt(r["lag_xx"] * r["lag_yy"]), r["lag1"], key, 1e-12)


def adaptive(root):
    motions = "tiltStill tiltNoisy tiltCarry tiltTurn tiltSpike".split()
    ids = list(product(motions, (15, 30, 60, 90), (71, 517, 9041, 20021, 34019, 74131)))
    for study, error, weight, label in [("dense", "display_angle_rms_deg", "scored", "Dense angle (°)"),
                                        ("attachment", "balanced_rms_mm", "paired", "Attachment (mm)")]:
        before, after = [table(root, model + "-" + study, "motion hz first_seed", ids)
                         for model in ("turns", "adaptive")]
        for k in ids:
            a, b = before[k], after[k]
            check(a["turn_model"] == "sustained" and b["turn_model"] == "adaptive"
                  and a[weight] == b[weight] == 8640, f"{study} {k}")
            shared([a, b], "held_rms_mm held_peak_mm held_p95_mm", k)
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
    wins = {p: 0 for p in presets}
    for k, r in new.items():
        p = k[-1].replace("Adaptive", "")
        prior = base[(*k[:-1], p + "Turns")]
        shared([prior, r], "paired visible queries mean_age_ms max_age_ms translation_mm_rms", k)
        wins[p] += r["rotation_deg_rms"] < prior["rotation_deg_rms"]
    print("Freiburg angular RMS lower than sustained,", ", ".join(f"{p} {n}/{len(cases)}" for p, n in wins.items()))
    for signal in signals:
        groups = [[dataset[s, signal, 4, 1, 0, name] for s in sequences] for dataset, name in
                  [(base, "balancedTurns"), (new, "balancedAdaptive")]]
        check(all(total(g, "paired") == 16902 for g in groups), f"Freiburg coverage {signal}")
        print(f"Freiburg {signal}, four-sample delay, Balanced angular RMS (°)",
              " → ".join(f"{pooled(g, 'rotation_deg_rms'):.3f}" for g in groups))

    cases = list(product(motions, (5, 8, 15, 30, 60, 90), ("false", "true")))
    models = ("hold", "balanced", "balancedTurns", "balancedAdaptive")
    data = table(root, "adaptive-recovery", "motion hz gap model", ((*c, m) for c in cases for m in models))
    for c in cases:
        group = [data[(*c, m)] for m in models]
        shared(group, "first_seed trials total paired", c)
        check(all(0 < r["paired"] <= r["visible"] <= r["total"] == 29700 for r in group), c)
    wins = sum(data[(*c, models[-1])]["angle_rms_deg"] < data[(*c, models[-2])]["angle_rms_deg"] for c in cases)
    print(f"Recovery angular RMS lower than sustained in {wins}/{len(cases)} paired cells")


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
              and 0 <= carry["bright_onsets"] <= carry["bright"] <= carry["adjacent"] <= carry["paired"], c)
        for r in group:
            used = r["held"] + r["secant"]
            check(r["held"] == (n if r is cache else 0) and r["secant"] == (n if r is coast else 0)
                  and (r["relock_rms_mps"] != "") == bool(r["linked"]), c)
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


def returns(root):
    cases = list(product((250000, 250001, 275000, 300000, 350000, 400000, 750000, 750001), (5, 30, 90), (90, 120, 150, 180)))
    for name in ("turn-returns-prior", "turn-returns"):
        data = table(root, name, "gap_us hz rotation_deg truth", ((*c, t) for c in cases for t in ("spike", "genuine")))
        for c in cases:
            spike, genuine = data[(*c, "spike")], data[(*c, "genuine")]
            shared([spike, genuine], "axes deferred", c)
            n = spike["axes"]
            # The same first report is either accepted or deferred. Its two possible truths
            # partition the squared chord error for a +Y pin over Fibonacci-sphere axes.
            y2 = sum((1 - (2 * i + 1) / n) ** 2 for i in range(n)) / n
            chord = 2 * 81 * math.sin(math.radians(c[-1]) / 2) * math.sqrt(1 - y2)
            close(math.hypot(spike["first_rms_mm"], genuine["first_rms_mm"]), chord, (name, c), .001)
            check(0 <= spike["deferred"] <= n and spike["third_peak_mm"] == genuine["third_peak_mm"] == 0, c)
        print(f"{name}, first-report spike / genuine RMS at 300 ms, 30 Hz, 180° (mm)",
              " / ".join(f'{data[300000, 30, 180, t]["first_rms_mm"]:.3f}' for t in ("spike", "genuine")))

    data = table(root, "occlusion-relock", "kind policy", product(("box", "phone", "keyboard"), ("discard", "reuse")))
    for (kind, policy), r in data.items():
        shared([r, data[kind, "discard"]], "changes lookups", kind)
        check(r["changes"] + 1 == r["lookups"] and r["loads"] == (1 if policy == "reuse" else r["lookups"])
              and 0 < r["ready_p50_ns"] <= r["ready_p95_ns"] <= r["ready_peak_ns"], (kind, policy))
    print("Occlusion loads across three meshes, discard → reuse",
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
            check(0 <= r["flagged"] <= r["scored"] <= min(r["known"], r["accepted"]) <= r["attempted"]
                  and (r["max_abs_dx_px"] != "") == (r["scored"] > 0), c)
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
        shared([before[k], r], "sample outcome attempted_patches matches unmatched_patches", k)
    eligible = {k: r["depth_labels"] for k, r in decoded.items() if r["outcome"] in ("matched", "no_matches")}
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


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("directory", nargs="?", type=Path, default=DEFAULT, help="Measurements directory")
    root = parser.parse_args().directory
    fusion(root)
    adaptive(root)
    returns(root)
    reference_drift(root)
    outages(root)
    stereo(root)
    for lab in ("solar-6", "solar-14"):
        dials(root, lab)
    playback(root)
    print("PASS. CSV consistency and derived metrics only. No sensor replay, pixel decode or device run.")


if __name__ == "__main__":
    try:
        main()
    except (OSError, csv.Error, KeyError, ArithmeticError, ValueError, TypeError) as error:
        sys.exit(f"Audit failed: {error}")
