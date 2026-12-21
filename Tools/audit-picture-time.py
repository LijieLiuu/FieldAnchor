#!/usr/bin/env python3
"""Independently score Solar & Lunar picture-time CSVs (Python 3.9+, offline).

With no arguments, also verify the published outcomes and original pin tables.
Pass a new stereo-lab.sh --clock directory to audit its own results and timings.
Neither mode decodes pixels or measures when a picture reached the display.
"""
import argparse
import csv
import math
import re
import sys
from collections import Counter
from itertools import accumulate, product
from pathlib import Path
from statistics import median

ARCHIVE = Path(__file__).resolve().parents[1] / "BoxFieldLab/Docs/Measurements"
RATES = {"native14": 14, "native6": 6, "native3": 3, "faults14": 14, "uniform14": 14}
EYES = ("left", "right")
TICKS = list(accumulate([60000 // hz for hz in (30, 24, 40, 30) for _ in range(60)], initial=0))[:-1]
INDEX = {t: i for i, t in enumerate(TICKS)}
KEY = "fixture index eye"
PINS = "lunar_x lunar_y solar_x solar_y"
VERDICTS = "metadata_vs_render pins_vs_render read_vs_render pins_vs_pts read_vs_pts"
FIELDS = (f"{KEY} target_mbps pts_60000 control render_60000 render_eye turn_deg {PINS} ray_deg ray_strength "
          f"pin_count pin_index pin_eye pin_60000 read_index read_eye read_60000 {VERDICTS}")


def check(ok, context):
    if not ok:
        raise ValueError(context)


def table(path, keys, expected, columns=None):
    rows = {}
    with path.open(encoding="utf-8", newline="") as source:
        data = csv.DictReader(source, strict=True)
        header = data.fieldnames
        check(header and len(header) == len(set(header)) and
              (not columns or set(columns.split()) == set(header)), f"{path.name}: bad header")
        for row in data:
            check(None not in row and None not in row.values(), f"{path.name}:{data.line_num}: row width")
            key = tuple(row[k] for k in keys.split())
            check(key in expected and key not in rows, f"{path.name}: unexpected or duplicate {key}")
            rows[key] = row
    missing = expected - rows.keys()
    check(not missing, f"{path.name}: missing {next(iter(missing), '')}")
    return rows


def exposure(fixture, i, eye):
    """Rebuild the injection plan independently. Indices are zero based."""
    if fixture == "uniform14":
        return "uniform", (i * 2000, eye), 0
    if fixture == "faults14":
        paired = {24: ("duplicate", 23), 50: ("distant", 170), 120: ("meanRate", 135),
                  169: ("exchange", 170), 170: ("exchange", 169)}
        single = {(65, "right"): ("alias", 135), (135, "left"): ("alias", 65), (150, "right"): ("oneEye", 151)}
        if i in paired or (i, eye) in single:
            name, j = single.get((i, eye), paired.get(i))
            return name, (TICKS[j], eye), 0
        if i == 96:
            return "swapEyes", (TICKS[i], "left" if eye == "right" else "right"), 0
        if i in (210, 220, 230):
            return "engraving", (TICKS[i], eye), {210: 30, 220: 90, 230: 2}[i]
    return "native", (TICKS[i], eye), 0


def project(ticks, eye):
    """Two pendulums viewed by parallel 50° cameras 11 mm apart. Y increases downwards."""
    phase = math.pi * ticks / 240000
    lunar = .42 * math.sin(3 * phase + .42)
    solar = .50 * math.cos(2 * phase + .72)
    camera = -.0055 if eye == "left" else .0055

    def pin(x, y, z, radius, azimuth, angle):
        travel = radius * math.sin(angle)
        scale = 640 / math.tan(math.radians(25)) / (z + travel * math.sin(azimuth))
        return (640 + scale * (x + travel * math.cos(azimuth) - camera),
                360 + scale * (y + radius * math.cos(angle)))

    points = pin(-.189, -.190, .984, .225, .91, lunar) + pin(.268, -.250, 1.400, .305, -.88, solar)
    return points, math.degrees(phase + lunar)


POSES = {slot: project(*slot) for slot in product(TICKS, EYES)}


def angle_error(ray, spin):
    return abs(math.remainder(ray[0] - spin, 90))


def identify(points, ray):
    """Search both eyes and all times. No declared or rendered slot is supplied."""
    if not points:
        return set(), None
    fits = {slot for slot, (p, _) in POSES.items()
            if math.dist(points[:2], p[:2]) <= .5 and math.dist(points[2:], p[2:]) <= .5}
    supported = [s for s in fits if ray and ray[1] >= .35 and
                 angle_error(ray, POSES[s][1]) <= 10 + math.degrees(1e-12)]
    return fits, supported[0] if len(supported) == 1 else None


def published(key, truth, turn, points, ray, fits, answer, calibration):
    """Verify the archived control splits, including the three off-grid errors."""
    fixture, index, eye = key
    model, spin = project(*truth)
    check(points and max(math.dist(points[:2], model[:2]), math.dist(points[2:], model[2:])) <= .5,
          f"{key}: projection at rendered time")
    check(ray and ray[1] >= .35 and angle_error(ray, spin + turn) <= 10, f"{key}: rendered engraving")
    if fixture in calibration:
        for j, dial in enumerate(("lunar", "solar")):
            ref = calibration[fixture][index, dial]
            check(int(ref["pts_60000"]) == truth[0] and
                  all(abs(float(ref[f"pin_{eye}_{axis}"]) - points[2 * j + k]) <= .500001e-6
                      for k, axis in enumerate("xy")), f"{key}: original {dial} calibration")
    if truth in POSES:
        aliases = {(TICKS[i], truth[1]) for i in (65, 135)}
        expected = aliases if truth in aliases else {truth}
        result = None if turn == 30 else truth
    else:
        # These confident errors are part of the evidence, not correct identifications.
        guessed = {(172, "left"): 169, (172, "right"): 169, (173, "right"): 171}.get((int(index), eye))
        result = None if guessed is None else (TICKS[guessed], eye)
        expected = {result} if result else set()
    check(fits == expected and answer == result, f"{key}: archived outcome changed")


def audit(row, key, calibration, counts):
    def fields(**values):
        for k, v in values.items():
            check(row[k] == str(v), f"{key}: {k} got {row[k]!r}, expected {v!r}")

    def numbers(names):
        cells = [row[k] for k in names.split()]
        if not any(cells):
            return ()
        check(all(cells), f"{key}: partial {names}")
        values = tuple(map(float, cells))
        check(all(map(math.isfinite, values)), f"{key}: nonfinite {names}")
        return values

    fixture, index, eye = key
    declared = TICKS[int(index)], eye
    control, truth, turn = exposure(fixture, int(index), eye)
    fields(target_mbps=RATES[fixture], pts_60000=declared[0], control=control, render_60000=truth[0],
           render_eye=truth[1], turn_deg=turn)
    points, ray = numbers(PINS), numbers("ray_deg ray_strength")
    check(not points or (.5 <= points[0] <= 639.5 and 640.5 <= points[2] <= 1279.5 and
          all(.5 <= y <= 719.5 for y in points[1::2])), f"{key}: impossible pixel center")
    check(not ray or (points and abs(ray[0]) <= 45 and 0 <= ray[1] <= 1.000001), f"{key}: invalid harmonic")
    fits, answer = identify(points, ray)
    if calibration:
        published(key, truth, turn, points, ray, fits, answer, calibration)
    pin = next(iter(fits)) if len(fits) == 1 else None
    fields(pin_count=len(fits))
    for prefix, guess in (("pin", pin), ("read", answer)):
        fields(**{prefix + "_index": INDEX[guess[0]] if guess else "",
                  prefix + "_eye": guess[1] if guess else "", prefix + "_60000": guess[0] if guess else ""})
    for name, guess in zip(VERDICTS.split(), (declared, pin, answer, pin, answer)):
        outcome = "unresolved"
        if guess is not None:
            if name.endswith("_pts"):
                outcome = "match" if guess == declared else "conflict"
            else:
                outcome = "correct" if guess == truth else "wrong"
        fields(**{name: outcome})
        counts[name, outcome] += 1
    counts["ambiguous"] += len(fits) > 1
    if fixture.startswith("native") and points:
        nearest = min(POSES, key=lambda s: math.dist(points, POSES[s][0]))
        counts["measured"] += 1
        counts["nearest_wrong"] += nearest != truth


def report(fixture, counts, ns, summary):
    splits = []
    for name in VERDICTS.split():
        labels = ("match", "conflict") if name.endswith("_pts") else ("correct", "wrong")
        splits.append("/".join(str(counts[name, label]) for label in (*labels, "unresolved")))
    p50, p95 = median(ns) / 1e6, sorted(ns)[(95 * len(ns) - 1) // 100] / 1e6
    if summary is not None:
        lines = [line for line in summary if line.split()[:1] == [fixture]]
        check(len(lines) == 1 and re.findall(r"\d+/\d+/\d+", lines[0]) == splits[:3] and
              f"({counts['ambiguous']} ambiguous)" in lines[0], f"{fixture}: inconsistent summary counts")
        for label, value in (("P50", p50), ("P95", p95)):
            found = re.search(label + r" ([0-9.]+) ms", lines[0])
            check(found and abs(float(found[1]) - value) <= .000500001, f"{fixture}: inconsistent {label}")
    extra = ""
    if fixture.startswith("native"):
        extra = f", forced nearest wrong {counts['nearest_wrong']}/{counts['measured']}"
    print(f"{fixture:9} {'  '.join(splits)}  ambiguous {counts['ambiguous']}{extra}, P50/P95 {p50:.3f}/{p95:.3f} ms")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("directory", type=Path, nargs="?", default=ARCHIVE, help="new --clock output directory")
    root = parser.parse_args().directory
    indices = list(map(str, range(len(TICKS))))
    expected = set(product(RATES, indices, EYES))
    data = table(root / "picture-time.csv", KEY, expected, FIELDS)
    costs = table(root / "picture-time-cost.csv", KEY, expected, KEY + " read_ns")
    calibration = {}
    if root.resolve() == ARCHIVE.resolve():
        dials = set(product(indices, ("lunar", "solar")))
        for rate in (6, 14):
            calibration[f"native{rate}"] = table(root / f"solar-{rate}-calibration.csv", "index dial", dials)
    path = root / "summary.txt"
    summary = path.read_text(encoding="utf-8").splitlines() if path.is_file() else None
    print("The first three columns show metadata, pins and full vs rendered input (correct/wrong/unresolved).")
    print("The next two show pins and full vs declared PTS and eye (match/conflict/unresolved).")
    for fixture in RATES:
        counts, ns = Counter(), []
        for key in product([fixture], indices, EYES):
            audit(data[key], key, calibration, counts)
            elapsed = costs[key]["read_ns"]
            check(elapsed.isdecimal() and 0 < int(elapsed) < 2**64, f"{key}: invalid elapsed time")
            ns.append(int(elapsed))
        if calibration and fixture.startswith("native"):
            check(counts["nearest_wrong"] == (1 if fixture == "native3" else 2), f"{fixture}: nearest baseline")
        report(fixture, counts, ns, summary)
    scope = "published outcomes and calibration" if calibration else "fresh internal consistency"
    print(f"PASS. {len(data)} views, {scope}. CSV evidence only. No pixel or timing replay.")


if __name__ == "__main__":
    try:
        main()
    except (OSError, csv.Error, ArithmeticError, KeyError, ValueError) as error:
        sys.exit(f"Audit failed: {error}")
