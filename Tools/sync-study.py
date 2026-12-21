#!/usr/bin/env python3
"""Measure the effect of changing the keyframe interval on an authored movie.

The writer is built once in a scratch directory. Timing runs use the unmodified
implementation. Full-sync flags, generator choices and pixel checks are independent.
"""
import argparse
import csv
import hashlib
import io
import math
import platform
import subprocess
import sys
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
CORE = ROOT / "BoxFieldLab/Core"
POLICIES = ("default", "rounded", "rational")
INTERVALS = (1, 6, 15, 30)


def require(condition, message):
    if not condition:
        raise ValueError(message)


def execute(*args):
    return subprocess.run(args, check=True, timeout=180, stdout=subprocess.PIPE, text=True).stdout


def build(folder):
    def sources(group, names):
        return [CORE / group / (name + ".swift") for name in names.split()]

    common = ["xcrun", "swiftc", "-swift-version", "6", "-O", "-whole-module-optimization", "-warnings-as-errors",
              "-target", platform.machine() + "-apple-macos15.0", "-module-cache-path", folder / "modules",
              *sources("Utilities", "TransformMath FieldTrace"),
              *sources("Tracking", "TrackedObjectModels TrackingStabilizer SpatialTake Replay ReplayAnalysis Simulation"),
              *sources("Rendering", "MovieFrameTime FieldGeometry StagePainter SpatialPhoto StereoInspection")]
    movie = CORE / "Rendering/TakeMovie.swift"
    original = movie.read_text(encoding="utf-8")
    key = "AVVideoMaxKeyFrameIntervalKey: "
    require(original.count(key) == original.count(key + "MovieFrameTime.fps,") == 1,
            "Writer changed. Review the single experimental setting before running.")
    changed = folder / "TakeMovie.swift"
    fixture = (ROOT / "Tools/SyncFixture.swift").read_text(encoding="utf-8")
    # Compile the fixture extension in the same file to reuse private render().
    changed.write_text(original.replace(key + "MovieFrameTime.fps,",
                                        key + "SyncFixture.interval ?? MovieFrameTime.fps,")
                       + "\n" + fixture, encoding="utf-8")
    common.extend(sources("Rendering", "MoviePlayback MovieFrame"))
    writer, probe = folder / "writer", folder / "probe"
    execute(*common, changed, *sources("Rendering", "StereoExternalMovie StereoStill"), "-o", writer)
    execute(*common, movie, ROOT / "Tools/FrameTimingStudy.swift", "-o", probe)
    return writer, probe


def sha256(path):
    digest = hashlib.sha256()
    with path.open("rb") as source:
        for chunk in iter(lambda: source.read(1048576), b""):
            digest.update(chunk)
    return digest.hexdigest()


def observe(probe, file, target, clip, trial, order, take, kind, interval):
    """Keep all original outputs. Only collapse rational times after checking them."""
    digest = sha256(file)

    def collect(mode):
        raw = execute(probe, file, "--frame-" + mode)
        (target / (clip + "-" + mode + ".csv")).write_text(raw, encoding="utf-8")
        return list(csv.DictReader(io.StringIO(raw), strict=True))

    timing, = collect("timing")
    marks = collect("sync")
    requests = collect("requests")
    count = int(timing["frames"])
    require(count == {"hiddenStop": 240, "phoneLift": 225, "steadyOrbit": 96}[take]
            and len(marks) == count and len(requests) == count * len(POLICIES)
            and timing["codec"] == {"standard": "H.264", "spatial": "MV-HEVC"}[kind]
            and (timing["width_px"], timing["height_px"]) == ("1280", "720"), "Unexpected movie profile")
    take_hash, = {m["takeSHA256"] for m in marks}
    summary = dict(clip=clip, trial=trial, order=order, take=take, format=kind, interval=interval,
                   sha256=digest, takeSHA256=take_hash, bytes=file.stat().st_size, **timing)
    observations = []
    for i, mark in enumerate(marks):
        scale = int(mark["ptsScale"])
        require(int(mark["index"]) == i and scale > 0 and int(mark["ptsValue"]) * 30 == i * scale
                and mark["fullSync"] in {"0", "1"}, "Off-grid presentation sample")
        observations.append(dict(clip=clip, index=i, fullSync=int(mark["fullSync"])))
    for r in requests:
        p, i, j = r["policy"], int(r["index"]), int(r["actualIndex"])
        require(p in POLICIES and 0 <= i < count and 0 <= j < count and p not in observations[i],
                "Unexpected or duplicate request")
        start = ((i * 1000000 + 15) // 30, 1000000) if p == "rounded" else (i, 30)
        require((int(r["requestValue"]), int(r["requestScale"])) == start
                and int(r["actualScale"]) > 0 and int(r["actualValue"]) * 30 == j * int(r["actualScale"]),
                "Request or result does not match the integer timeline")
        observations[i][p] = j
        for field in ("Intended", "Reported"):
            flag = r["matches" + field + "Pixels"]
            require(flag in {"0", "1"}, "Invalid pixel check")
            observations[i][p + field] = int(flag)
    require(sha256(file) == digest, "Movie changed while reading")
    return summary, observations


def save(path, rows):
    with path.open("x", encoding="utf-8", newline="") as out:
        writer = csv.DictWriter(out, fieldnames=list(rows[0]), lineterminator="\n")
        writer.writeheader()
        writer.writerows(rows)


def fidelity(writer, target, movies):
    refs, results = {}, []
    for movie in movies:
        if movie["take"] != "steadyOrbit":
            continue
        clip = movie["clip"]
        file = target / (clip + ".mov")
        print("Re-rendering references for", clip, flush=True)
        require(sha256(file) == movie["sha256"], "Input changed before fidelity measurement")
        raw = execute(writer, "--fidelity", file)
        (target / (clip + "-fidelity.csv")).write_text(raw, encoding="utf-8")
        require(sha256(file) == movie["sha256"], "Input changed during fidelity measurement")
        rows = list(csv.DictReader(io.StringIO(raw), strict=True))
        views = ["center"] if movie["format"] == "standard" else ["left", "right"]
        require([(int(r["index"]), r["view"]) for r in rows] ==
                [(i, v) for i in range(int(movie["frames"])) for v in views], "Missing source comparisons")
        for row in rows:
            ref, key = row["referenceSHA256"], (row["index"], row["view"])
            require(refs.setdefault(key, ref) == ref, "Reference pixels changed between encodes")
            results.append(dict(clip=clip, **row))
        error = sum(int(r["squaredRGB"]) for r in rows)
        count = len(rows) * int(movie["width_px"]) * int(movie["height_px"]) * 3
        psnr = 10 * math.log10(255 ** 2 * count / error) if error else math.inf
        peak = max(int(r["peak"]) for r in rows)
        print(f"{clip}  pooled RGB PSNR {psnr:.2f} dB, peak {peak}, {movie['bytes']} bytes, "
              f"median {movie['median_ms']} ms")
    save(target / "sync-fidelity.csv", results)


def report(movies, samples):
    """Test a prediction against observations. Counterexamples are valid results."""
    failed = []
    for movie in movies:
        name, interval = movie["clip"], int(movie["interval"])
        data = [r for r in samples if r["clip"] == name]
        n = len(data)
        checks = ("measured_requests", "active_comparisons", "successor_comparisons", "terminal_checks")
        if tuple(int(movie[k]) for k in checks) != (n, 2 * n, 2 * (n - 1), 2):
            failed.append(name + " reader checks")
        points = [r["index"] for r in data if r["fullSync"]]
        require(points, f"{name} has no full-sync samples")
        nominal = list(range(0, n, interval))
        misses = ties = earlier = non_sync = naive = tail = 0
        for r in data:
            i, j = r["index"], r["default"]
            closest = sorted(points, key=lambda x: (abs(x - i), x))
            tie = len(points) > 1 and abs(closest[0] - i) == abs(closest[1] - i)
            misses += int(j != closest[0])
            naive += int(j != min(nominal, key=lambda x: (abs(x - i), x)))
            ties += int(tie)
            earlier += int(tie and j == closest[0])
            non_sync += int(j not in points)
            tail += int(i > points[-1])
        if any(r["rational"] != r["index"] or not r["rationalIntended"] or
               not all(r[p + "Reported"] for p in POLICIES) for r in data):
            failed.append(name + " rational or reported pixel checks")
        errors = [sum(r[p] != r["index"] for r in data) for p in POLICIES]
        pixels = [sum(not r[p + "Intended"] for r in data) for p in POLICIES]
        midpoints = f"{earlier}/{ties}" if ties else "n/a"
        basis = "assumed" if name.startswith("control-") else "requested"
        print(f"{name} ({n}, {basis} {interval})  nearest misses {misses}, nominal misses {naive}, "
              f"earlier ties {midpoints}, "
              f"non-sync {non_sync}, tail {tail}, index misses {errors}, pixel misses {pixels}")
    require(not failed, "Check saved measurements for " + ", ".join(failed))


def run(args):
    target = args.output.resolve()
    if args.compare:
        for take in ("hiddenStop", "phoneLift"):
            for kind in ("standard", "spatial"):
                a, b = [folder / take / f"FieldAnchor-{take}-{kind}.mov" for folder in args.compare]
                require(a.is_file() and b.is_file() and not a.samefile(b),
                        f"Supply two separate {take} {kind} exports")
    target.mkdir()
    print(f"Writing measurements in {target}", flush=True)
    movies, samples = [], []
    with tempfile.TemporaryDirectory(prefix="fieldanchor-sync-") as tmp:
        writer, probe = build(Path(tmp))
        formats = execute(writer, "--formats").split()
        require(formats in (["standard"], ["standard", "spatial"]), "Unexpected encoder capability")
        if len(formats) == 1:
            print("Steady orbit needs stereo encoding and decoding for the MV-HEVC comparison. "
                  "Testing H.264 only for this scene.", flush=True)
        conditions = [(k, f) for k in INTERVALS for f in formats]
        design = []
        for trial, sequence in enumerate((conditions, conditions[::-1]), 1):
            for order, (k, f) in enumerate(sequence, 1):
                name = f"orbit-{trial}-{f}-{k}"
                design.append((target / (name + ".mov"), name, trial, order, "steadyOrbit", f, k))
        if args.compare:
            for trial, folder in enumerate(args.compare, 1):
                controls = [(t, f) for t in ("hiddenStop", "phoneLift") for f in ("standard", "spatial")]
                for order, (t, f) in enumerate(controls, 1):
                    file = folder.resolve() / t / f"FieldAnchor-{t}-{f}.mov"
                    # The comparison files assume the release writer setting. It is not MOV metadata.
                    design.append((file, f"control-{trial}-{t}-{f}", trial, order, t, f, 30))
        hashes = {}
        for file, name, trial, order, t, f, k in design:
            print(name, flush=True)
            if t == "steadyOrbit":
                execute(writer, file, f, str(k))
            summary, rows = observe(probe, file, target, name, trial, order, t, f, k)
            require(hashes.setdefault(t, summary["takeSHA256"]) == summary["takeSHA256"],
                    "Different takes in the same comparison")
            movies.append(summary)
            samples.extend(rows)
        save(target / "sync-movies.csv", movies)
        save(target / "sync-samples.csv", samples)
        if len({r["sha256"] for r in movies}) < len(movies):
            print("Some movies have identical bytes. Repeat runs can share content.")
        print("Index and pixel misses use default, rounded, rational order.")
        report(movies, samples)
        fidelity(writer, target, movies)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("output", type=Path, help="New folder for movies and CSVs")
    parser.add_argument("--compare", nargs=2, type=Path, metavar=("A", "B"),
                        help="Also examine hiddenStop and phoneLift in each of two demo folders")
    try:
        run(parser.parse_args())
    except (OSError, ValueError, KeyError, csv.Error, subprocess.SubprocessError) as error:
        sys.exit(f"Sync study failed. {error}")
