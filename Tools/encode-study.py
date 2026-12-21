#!/usr/bin/env python3
"""Compare visible writer inputs, H.264 samples and two decodes per export."""
import argparse
import csv
import hashlib
import itertools
import platform
import re
import struct
import subprocess
import sys
import tempfile
from pathlib import Path

from writer_atoms import samples

ROOT = Path(__file__).resolve().parents[1]
TOOLS = ROOT / "Tools"
CORE = ROOT / "BoxFieldLab/Core"
SIZES = {"hiddenStop": 240, "phoneLift": 225, "delayedSlide": 180}
INPUT = "index,inputSHA256"
READ = "index,ptsValue,ptsScale,sync,bytes,sampleSHA256,pixelSHA256"
DETAIL = "scenario,round," + READ + ",inputSHA256,decodeIndex,slicesChanged,seiChanged"
MANIFEST = ("scenario,round,position,frames,movieBytes,movieSHA256,"
            "writerLogSHA256,readLogSHA256,repeatLogSHA256")


def check(ok, message):
    if not ok:
        raise ValueError(message)


def trials():
    # Six rounds put each scenario in each position twice.
    for r, order in enumerate(itertools.permutations(SIZES), 1):
        for position, name in enumerate(order, 1):
            yield name, str(r), str(position), SIZES[name]


def sha(data):
    return hashlib.sha256(data).hexdigest()


def compiler(work):
    return ["xcrun", "swiftc", "-swift-version", "6", "-O", "-whole-module-optimization",
            "-parse-as-library", "-warnings-as-errors", "-target", platform.machine() + "-apple-macos26.0",
            "-module-cache-path", work / "modules"]


def build_reader(work):
    subprocess.run([*compiler(work), TOOLS / "EncodedSamples.swift", "-o", work / "read"], check=True, timeout=300)


def compile_tools(work, *, reorder=True, fidelity=False):
    # Fail if the writer no longer has this single submission point. Do not
    # put the observation inside the retry closure or count backpressure twice.
    source = (CORE / "Rendering/TakeMovie.swift").read_text()
    point = "                try await Self.appendWhenReady { try mono.appendImmediately(pixels, with: pts) }"
    check(source.count(point) == 1, "Review the writer's submission site before rerunning")
    copy = work / "TakeMovie.swift"
    instrumented = source.replace(point, "                try WriterInputs.observe(pixels, index: i)\n" + point)
    if not reorder:
        key = "            AVVideoAverageBitRateKey: format == .spatial ? 10_000_000 : 6_000_000\n        ]"
        check(instrumented.count(key) == 1, "Review writer settings before comparing reordering")
        instrumented = instrumented.replace(key, key + "\n        if format == .standard { "
                                            "compression[AVVideoAllowFrameReorderingKey] = false }")
    copy.write_text(instrumented)
    tracking = ["TrackedObjectModels", "TrackingStabilizer", "SpatialTake", "Replay", "ReplayAnalysis", "Simulation"]
    sources = [CORE / "Utilities/TransformMath.swift", *(CORE / f"Tracking/{n}.swift" for n in tracking),
               *(CORE / f"Rendering/{n}.swift" for n in ("MovieFrameTime", "FieldGeometry", "StagePainter"))]
    subprocess.run([*compiler(work), *sources, copy, TOOLS / "WriterInputs.swift", "-o", work / "write"], check=True, timeout=300)
    build_reader(work)
    if fidelity:
        # The independent quality pass needs the writer’s private renderer.
        combined = work / "Fidelity.swift"
        combined.write_text(source + "\n" + (TOOLS / "WriterFidelity.swift").read_text())
        subprocess.run([*compiler(work), *sources, combined, "-o", work / "fidelity"], check=True, timeout=300)


def read_log(command, header, count):
    data = subprocess.check_output(command, timeout=120)
    rows = list(csv.reader(data.decode("ascii").splitlines(), strict=True))
    check(len(rows) == count + 1 and rows[0] == header.split(","), f"Unexpected log for {command}")
    for index, row in enumerate(rows[1:]):
        check(len(row) == len(rows[0]) and row[0] == str(index), f"Missing or reordered picture {index}")
    return rows[1:], sha(data)


def identity(movie):
    size = movie.stat().st_size
    check(movie.is_file() and 0 < size <= 180 * 1024**2, f"Invalid movie {movie}")
    with movie.open("rb") as stream:
        digest = hashlib.sha256()
        remaining = size
        while remaining:
            block = stream.read(min(remaining, 1 << 20))
            check(block, f"Truncated movie {movie}")
            digest.update(block)
            remaining -= len(block)
        check(not stream.read(1), f"Movie grew while reading {movie}")
    return str(size), digest.hexdigest()


def packets(movie, count, digest, reference, name):
    # A second path from the file itself. The native reader and the direct
    # sample-table walk have to agree on the payload, timing and sync flags.
    config, current = samples(movie, count, digest)
    original, first = reference.setdefault(name, (config, current))
    check(original == config, f"Decoder configuration changed for {name}")
    for index in range(count):
        order, fields, units = current[index]
        changes = [str(int(a != b)) for a, b in zip(units, first[index][2])]
        yield fields, [str(order), *changes]


def measure(dest):
    dest.mkdir()
    with tempfile.TemporaryDirectory() as tmp:
        work = Path(tmp)
        compile_tools(work)
        with (dest / "encode-movies.csv").open("x", newline="") as manifest, \
                (dest / "encode-frames.csv").open("x", newline="") as frames:
            manifest.write(MANIFEST + "\n")
            frames.write(DETAIL + "\n")
            rows = csv.writer(manifest, lineterminator="\n")
            detail = csv.writer(frames, lineterminator="\n")
            reference = {}
            for name, r, pos, count in trials():
                movie = dest / f"{name}-{r}.mov"
                writer, source_hash = read_log([work / "write", name, movie], INPUT, count)
                original = identity(movie)
                reader = [work / "read", movie, str(count)]
                decoded, first = read_log(reader, READ, count)
                check(identity(movie) == original, f"Changed file on first decode of {movie}")
                _, second = read_log(reader, READ, count)
                check(first == second and identity(movie) == original, f"Unstable second read of {movie}")
                rows.writerow([name, r, pos, count, *original, source_hash, first, second])
                table_rows = packets(movie, count, original[1], reference, name)
                for frame, pixel, (fields, extra) in zip(decoded, writer, table_rows):
                    check(tuple(frame[3:6]) == fields, f"Reader and file disagree at {movie}/{frame[0]}")
                    detail.writerow([name, r, *frame, pixel[1], *extra])
                print(f"Round {r}, {name}, {count} input and output pictures", file=sys.stderr)


def table(path, header, count):
    with path.open("r", encoding="ascii", newline="") as stream:
        rows = list(csv.reader(stream, strict=True))
    check(len(rows) == count + 1 and rows[0] == header.split(","), f"Wrong header or count in {path}")
    check(all(len(row) == len(rows[0]) for row in rows), f"Wrong column count in {path}")
    return iter(rows[1:])


def log_digest(header, rows):
    # Rebuild the exact Swift stdout for an independent join check.
    return sha((header + "\n" + "".join(",".join(row) + "\n" for row in rows)).encode("ascii"))


def positive(value):
    return bool(re.fullmatch(r"[1-9][0-9]{0,8}", value))


def valid_hashes(values):
    return all(re.fullmatch("[0-9a-f]{64}", value) for value in values)


def audit(folder, with_movies=False, reader=None):
    schedule = list(trials())
    manifest = table(folder / "encode-movies.csv", MANIFEST, len(schedule))
    frames = table(folder / "encode-frames.csv", DETAIL, sum(n for *_, n in schedule))
    reference = {}
    snapshots = {}
    seen = {}
    compressed = {}
    print("scenario,round,fileChanged,syncChanges,payloadChanges,decodedChanges,reordered,sliceChanges,seiChanges")
    for name, r, pos, count in schedule:
        label = f"{name}-{r}"
        record = next(manifest)
        check(record[:4] == [name, r, pos, str(count)], f"Wrong manifest order at {label}")
        size, movie_hash, inputs, first, second = record[4:]
        check(positive(size) and int(size) <= 180 * 1024**2 and valid_hashes(record[5:]), f"Invalid file for {label}")
        check(first == second, f"Decoder disagreement for {label}")
        if with_movies:
            movie = folder / f"{label}.mov"
            check(movie.is_file() and movie.stat().st_size == int(size), f"Wrong movie size for {label}")
            table_rows = packets(movie, count, movie_hash, compressed, name)
        key = (size, first)
        check(seen.setdefault(movie_hash, key) == key, f"Contradictory reads of the same file at {label}")
        rows = []
        total = 0
        for i in range(count):
            row = next(frames)
            check(row[:5] == [name, r, str(i), str(i * 2000), "60000"], f"Invalid picture {label}/{i}")
            check(row[5] in ("0", "1") and (i > 0 or row[5] == "1"), f"Invalid sync flag at {label}/{i}")
            check(positive(row[6]) and valid_hashes(row[7:10]), f"Invalid measurement at {label}/{i}")
            check(all(v in ("0", "1") for v in row[11:]), f"Invalid change flag at {label}/{i}")
            if with_movies:
                fields, extra = next(table_rows)
                check(tuple(row[5:8]) == fields and row[10:] == extra, f"Wrong movie sample at {label}/{i}")
            total += int(row[6])
            rows.append(row)
        check({s[10] for s in rows} == {str(i) for i in range(count)}, f"Invalid decode order at {label}")
        check(total < int(size), f"Impossible sample sizes at {label}")
        check(inputs == log_digest(INPUT, ([s[2], s[9]] for s in rows)), f"Input log mismatch at {label}")
        check(first == log_digest(READ, (s[2:9] for s in rows)), f"Reader log mismatch at {label}")
        if reader is not None:
            _, fresh = read_log([reader, movie, str(count)], READ, count)
            check(fresh == first, f"Decoded pixels or sample log changed for {label}")
            check(identity(movie) == (size, movie_hash), f"Movie changed during decode of {label}")
        original, baseline = reference.setdefault(name, (movie_hash, rows))
        check(all(a[9] == b[9] for a, b in zip(baseline, rows)), f"Writer input changed at {label}")
        changes = [sum(a[k] != b[k] for a, b in zip(baseline, rows)) for k in (5, 7, 8)]
        for a, b in zip(baseline, rows):
            check((a[7] != b[7]) == ("1" in b[11:]), f"Inconsistent NAL change at {label}/{b[2]}")
            check(a[7] != b[7] or a[6] == b[6], f"Inconsistent payload size at {label}/{b[2]}")
        reordered = sum(s[2] != s[10] for s in rows)
        counts = [sum(int(s[k]) for s in rows) for k in (11, 12)]
        snapshots[name, r] = rows
        print(name, r, int(movie_hash != original), *changes, reordered, *counts, sep=",")
    scope = "Archived logs only."
    if with_movies:
        scope = "Movie hashes and raw samples verified. "
        scope += "Fresh pixel decode matched." if reader else "No new pixel decode in the audit."
    print(f"Verified {len(schedule)} exports and {sum(n for *_, n in schedule)} input/output rows. {scope}",
          file=sys.stderr)


    return snapshots


def archived():
    # Only the archived data must reproduce a particular pattern of changes.
    # Other encoders can legitimately return a completely stable sequence.
    data = ROOT / "BoxFieldLab/Docs/Measurements"
    batches = [audit(data / name) for name in ("EncodeA", "EncodeB", "EncodeC")]
    expected = [((1, 2, 1), 2921), ((6, 5, 6), 2919), ((1, 1, 1), 2922)]
    for batch, (distinct, reordered) in zip(batches, expected):
        for key, rows in batch.items():
            check(all(a[9] == b[9] for a, b in zip(rows, batches[0][key])), f"Different writer input for {key}")
        check(sum(s[2] != s[10] for rows in batch.values() for s in rows) == reordered, "Storage order changed")
        for name, count in zip(SIZES, distinct):
            sequences = {tuple(row[8] for row in rows) for (clip, _), rows in batch.items() if name == clip}
            check(len(sequences) == count, f"Unexpected sequence count for {name}")
        for (name, _), rows in batch.items():
            for start, now in zip(batch[name, "1"], rows):
                check((start[8] != now[8]) == (now[11] == "1"), "Slice and pixel comparison changed")

    header = ("policy,index,requestValue,requestScale,actualValue,actualScale,actualIndex,"
              "matchesIntendedPixels,matchesReportedPixels")
    indices = [str(i) for i in range(240)]
    order = None
    for r, target in (("1", 56), ("6", 29)):
        rows = batches[1]["hiddenStop", r]
        sync = [i for i, row in enumerate(rows) if row[5] == "1"]
        calls = table(data / f"EncodeB/requests-{r}.csv", header, 720)
        for policy, misses in (("default", 231), ("rounded", 80), ("rational", 0)):
            group = [next(calls) for _ in indices]
            observed = [row[1] for row in group]
            if order is None:
                order = observed
            check(order == observed and set(order) == set(indices), "Unexpected request order")
            errors = 0
            for row in group:
                i = int(row[1])
                value, scale = ((i * 1_000_000 + 15) // 30, 1_000_000) if policy == "rounded" else (i, 30)
                j = min(sync, key=lambda x: abs(i - x)) if policy == "default" else value * 30 // scale
                if policy == "default" and i == 43:
                    check(j == target, "The two choices at index 43 changed")
                expected = [policy, i, value, scale, j * 2000, 60000, j, int(i == j), 1]
                check(row == list(map(str, expected)), f"Changed request for {r}/{policy}/{i}")
                errors += i != j
            check(errors == misses, "Changed miss count")
    print("All three batches agree on the render. All 1,440 saved requests checked.", file=sys.stderr)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    group = parser.add_mutually_exclusive_group()
    group.add_argument("--record", type=Path, help="Create a new directory with the movies and both logs (macOS 26+)")
    group.add_argument("--verify", type=Path, help="Verify file identity and compressed sample tables without decoding pixels")
    group.add_argument("--decode", type=Path, help="Also compare a fresh macOS 26+ decode with each recorded log")
    args = parser.parse_args()
    if args.decode is not None:
        with tempfile.TemporaryDirectory() as tmp:
            build_reader(Path(tmp))
            audit(args.decode, with_movies=True, reader=Path(tmp) / "read")
        return
    if args.record is not None:
        measure(args.record.resolve())
    folder = args.record or args.verify
    if folder is None:
        archived()
    else:
        audit(folder, with_movies=True)


if __name__ == "__main__":
    try:
        main()
    except (OSError, ValueError, struct.error, csv.Error, subprocess.SubprocessError) as exc:
        sys.exit(f"Encode study failed: {exc}")
