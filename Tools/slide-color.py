#!/usr/bin/env python3
"""Compare a direct sRGB draw (A) with prior Core Image normalization (B).

Python 3.8+ checks the frozen results offline. --record NEW_DIR requires macOS 26
and Xcode. --compare DIR rechecks a three-process recording without rebuilding.
"""
import argparse
import hashlib
import math
import platform
import re
import statistics
import subprocess
import sys
import tempfile
from pathlib import Path

TOOLS = Path(__file__).resolve().parent
DOCS = TOOLS.parent / "BoxFieldLab/Docs"
MOVIE = DOCS / "Media/Slide-60.mov"
ARCHIVE = DOCS / "Measurements/SlideColor"
FIXTURE = "b14a79039cb3510f07614c6a4dc2e7bb783e5eec31a30707c4703fa9394f6f0c"
COUNT, AREA = 180, 1280 * 720
RUNS = (1, 2, 3)
# Only the pixel and digest tables were byte-identical across all three runs.
FROZEN = {
    "slide-reference.csv": "e895665240778a868908459dcbe67a31c5d3162e463f2b294153cc4c8ba9526e",
    "hashes.csv": "cf7d829d4551f635a8e60aba2ebf39f6b24bacd3d774791c9c8c8a3cf63e9a72",
    "pixels.csv": "d6411eef74d5ef39e7a85efba1488c3bf6bac20907c913fe882c29cbdbae216a",
    "timing-1.csv": "782aeb200c31d0a448995de2a7ba56a6debb3e6854cc01a2e2989ac579068cee",
    "timing-2.csv": "c0fb3ff35056b9aad5805a00ccdfc0917ae36ca4ad3807a269d340daf9b96c33",
    "timing-3.csv": "850a4ada759de760c2c5e0d20b3a6dbb93eeae3e4c4dab07c7294720ea902ca7",
}


def check(ok, message):
    if not ok:
        raise ValueError(message)


def read(file, limit):
    check(file.is_file() and not file.is_symlink(), f"Missing regular file {file}")
    with file.open("rb") as stream:
        data = stream.read(limit + 1)
    check(len(data) <= limit, f"Oversize input {file}")
    return data


def table(file, header, n, frozen):
    # Native output has no quoting, free text or optional fields. Ignore Git's
    # newline conversion but check all other bytes of each frozen table.
    raw = read(file, 256 * 1024).replace(b"\r\n", b"\n")
    if frozen:
        check(hashlib.sha256(raw).hexdigest() == FROZEN[file.name], f"Archive changed at {file}")
    lines = raw.decode("ascii").split("\n")
    check(len(lines) == n + 2 and lines[0] == header and lines[-1] == "", f"Header or length of {file}")
    rows = [line.split(",") for line in lines[1:-1]]
    check(all(len(row) == header.count(",") + 1 for row in rows), f"Column count in {file}")
    return rows


def number(s):
    check(re.fullmatch(r"0|[1-9][0-9]{0,14}", s), f"Invalid unsigned integer {s[:30]!r}")
    return int(s)


def reference():
    check(hashlib.sha256(read(MOVIE, 2_734_021)).hexdigest() == FIXTURE, "Changed Slide-60.mov")
    rows = table(ARCHIVE.parent / "slide-reference.csv", "index,ptsValue,ptsScale,pixelSHA256,movieSHA256",
                 COUNT, True)
    for i, row in enumerate(rows):
        check(row[:3] == [str(i), str(i * 2000), "60000"] and row[4] == FIXTURE, f"Slide reference {i}")
    return [row[3] for row in rows]


def comparisons():
    # Emit the exact order in the native log. Each comparison has A then B.
    for i in range(COUNT):
        yield "grid", "exact", i * 2000, i, ["reported", "reversed"] + (["previous"] if i else [])
    for name, ticks in [("starts", (90000, 126000)), ("tick", (87000, 87001))]:
        for policy in ("default", "exact"):
            for request in ticks:
                yield name, policy, request, request // 2000, ["reported", "intended"]


def pixels(folder, baseline, frozen):
    hashes = table(folder / "hashes.csv", "index,refRGBA,ARGBA,BRGBA", COUNT, frozen)
    for i, row in enumerate(hashes):
        check(row[0] == str(i) and all(re.fullmatch("[a-f0-9]{64}", h) for h in row[1:]), f"Hash row {i}")
    check(len({r[1] for r in hashes}) == COUNT, "Repeated reference image")
    matches = [sum(row[j] == baseline[i] for i, row in enumerate(hashes)) for j in (1, 2, 3)]
    print(f"Opaque RGB matches to slide-reference.csv out of {COUNT} (reader / A / B): {matches}")
    if frozen:
        check(matches == [COUNT, 0, COUNT], "Changed archive digest matches")

    fields = "caseName,policy,request,actual,reference,comparison,path,peak,sse,pixels,r,g,b,positive,negative"
    rows = table(folder / "pixels.csv", fields, COUNT * 6 - 2 + 32, frozen)
    pos = 0
    groups = {}
    selected = []
    for family, policy, tick, target, kinds in comparisons():
        grid = family == "grid"
        actual = number(rows[pos][3])
        check(actual == target if grid else actual < COUNT, f"Unknown response at {tick}")
        if not grid:
            selected.append(actual)
        reported_metrics = {}
        for kind in kinds:
            ref = target if kind == "intended" else actual - int(kind == "previous")
            for column, path in enumerate("AB", 2):
                row = rows[pos]
                pos += 1
                label = f"{folder.name}/pixels.csv line {pos + 1}"
                check(row[:7] == [family, policy, str(tick), str(actual), str(ref), kind, path],
                      f"Unexpected comparison at {label}")
                peak, sse, changed, r, g, b, plus, minus = map(number, row[7:])
                total = r + g + b
                check(max(r, g, b) <= changed <= min(AREA, total) and total == plus + minus
                      and peak <= 255 and bool(total) == bool(peak)
                      and peak**2 + max(0, total - 1) <= sse <= total * peak**2, f"Impossible error at {label}")
                if grid and kind != "reversed":
                    check((peak == 0) == (hashes[actual][column] == hashes[ref][1]), f"Digest conflict at {label}")
                if kind == "reported":
                    reported_metrics[path] = row[7:]
                elif kind == "intended":
                    # Both comparisons draw from the same two immutable rasters.
                    # Distinct reference frames cannot both match either raster.
                    if actual == target:
                        check(row[7:] == reported_metrics[path], f"Repeated comparison changed at {label}")
                    else:
                        check(peak or reported_metrics[path][0] != "0", f"Two distinct references matched at {label}")
                groups.setdefault((grid, kind, path), []).append((peak, sse, total))
    for path in "AB":
        main = groups[True, "reported", path]
        adjacent = [p for p, _, _ in groups[True, "previous", path]]
        repeats = sum(x != y for x, y in zip(main, groups[True, "reversed", path]))
        reported = [p for p, _, _ in groups[False, "reported", path]]
        intended = [p for p, _, _ in groups[False, "intended", path]]
        channels = AREA * COUNT * 3
        rms = math.sqrt(sum(s for _, s, _ in main) / channels)
        print(f"{path}: {sum(n for _, _, n in main)}/{channels} changed RGB values, "
              f"peak {max(p for p, _, _ in main)}, RMS {rms:.6f}. "
              f"Reverse-order metric changes {repeats}, adjacent peaks {min(adjacent)}–{max(adjacent)}.")
        print(f"  Example peaks vs reported: {reported}, vs intended: {intended}")
    print(f"Example order (starts then tick, default pair then exact). Returned indices: {selected}")
    return hashes, rows


def timing(file, frozen):
    fields = "index,phase,order,makeA_ns,drawA_ns,makeB_ns,drawB_ns,witness"
    rows = table(file, fields, COUNT * 2 + 16, frozen)
    schedule = [(0, j) for j in range(-16, 0)] + [(i, j) for i in range(COUNT) for j in (0, 1)]
    samples = []
    for (index, phase), row in zip(schedule, rows):
        order = "BA" if (index + phase) % 2 else "AB"
        label = f"{file} index {index}, phase {phase}"
        check(row[:3] == [str(index), str(phase), order], f"Wrong paired order at {label}")
        a, draw_a, b, draw_b = map(number, row[3:7])
        witness = row[7].split("^")
        check(draw_a > 0 and b > 0 and draw_b > 0 and len(witness) == 2 and max(map(number, witness)) <= 255,
              f"Invalid duration or witness at {label}")
        if phase >= 0:
            samples.append((phase, order, a, b, a + draw_a, b + draw_b, b + draw_b - a - draw_a))
    return samples


def summarize(trials):
    check(len(set(map(tuple, trials))) == len(RUNS), "Repeated timing log")
    print("Generator color work only. Median / nearest-rank p95 in ms, 16 warm-up pairs excluded per process.")
    for phase, name in enumerate(("First pair", "Immediate repeat")):
        pairs = [r for trial in trials for r in trial if r[0] == phase]
        print(f"{name}, {len(pairs)} pairs")
        labels = ("A handoff", "B normalize", "A with draw", "B with draw", "paired B−A with draw")
        for j, label in enumerate(labels, 2):
            xs = sorted(r[j] for r in pairs)
            print(f"  {label}: {statistics.median(xs)/1e6:.6f} / {xs[math.ceil(len(xs)*.95)-1]/1e6:.6f}")
        for order in ("AB", "BA"):
            values = [r[-1] for r in pairs if r[1] == order]
            print(f"  {order} order, {len(values)} pairs, median B−A with draw: {statistics.median(values)/1e6:.3f}")


def record(folder):
    check(sys.platform == "darwin", "Recording needs macOS 26 and Xcode.")
    folder.mkdir()
    with tempfile.TemporaryDirectory(dir=folder) as temp:
        build = Path(temp)
        binary = build / "SlideColor"
        subprocess.run(["xcrun", "swiftc", "-swift-version", "6", "-warnings-as-errors",
                        "-parse-as-library", "-O", "-whole-module-optimization",
                        "-target", platform.machine() + "-apple-macos26.0",
                        "-module-cache-path", build / "modules", TOOLS / "SlideColor.swift", "-o", binary],
                       check=True, timeout=180)
        for run in RUNS:
            print(f"Recording process {run}", flush=True)
            subprocess.run([binary, MOVIE, folder / str(run)], check=True, timeout=180)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    options = parser.add_mutually_exclusive_group()
    options.add_argument("--record", type=Path, metavar="NEW_DIR")
    options.add_argument("--compare", type=Path, metavar="DIR")
    args = parser.parse_args()

    baseline = reference()
    print("Archive. Three timing logs, one shared copy of the identical pixel and hash results.")
    archived = pixels(ARCHIVE, baseline, True)
    summarize([timing(ARCHIVE / f"timing-{run}.csv", True) for run in RUNS])
    folder = args.record or args.compare
    if folder:
        if args.record:
            record(folder.absolute())
        trials = []
        for run in RUNS:
            directory = folder / str(run)
            print(f"Local measurement {run} against the frozen archive")
            local = pixels(directory, baseline, False)
            for name, old, new in zip(("hash", "comparison"), archived, local):
                changes = [i for i, (x, y) in enumerate(zip(old, new), 2) if x != y]
                details = f". First changed lines: {changes[:5]}" if changes else ""
                print(f"  Changed {name} rows: {len(changes)}{details}")
            trials.append(timing(directory / "timing.csv", False))
        print("Local measurements only")
        summarize(trials)


if __name__ == "__main__":
    try:
        main()
    except (OSError, ValueError, subprocess.SubprocessError) as error:
        sys.exit(f"Slide color study failed: {error}")
