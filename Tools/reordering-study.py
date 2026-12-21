#!/usr/bin/env python3
"""Phone lift, 6 paired H.264 exports per policy. Read the archive or record a new Mac experiment."""
import argparse
import csv
import math
import os
import runpy
import struct
import subprocess
import sys
import time
from collections import namedtuple
from pathlib import Path
from statistics import median

sys.dont_write_bytecode = True
tools = Path(__file__).resolve().parent
sys.path.insert(0, str(tools))
try:
    base = runpy.run_path(str(tools / "encode-study.py"))
finally:
    sys.path.pop(0)
check, sha, identity = (base[k] for k in ("check", "sha", "identity"))
archive = tools.parent / "BoxFieldLab/Docs/Measurements"
name = "encode-reordering.csv"
schedule = [(r, i, p) for r in range(1, 7)
            for i, p in enumerate(("stock", "off") if r % 2 else ("off", "stock"), 1)]
quality = "index,sourceSHA256,pixelSHA256,squaredBGR,peak,alphaDifferences"
logs = dict(input=base["INPUT"], read=base["READ"], read2=base["READ"], quality=quality)
Trial = namedtuple("Trial", "trial position policy movieBytes writerUs payloadBytes syncIndices reordered "
                   "sampleChanges sliceChanges seiChanges pixelChanges squaredBGR peak movieSHA256 avcCSHA256 "
                   "inputLogSHA256 readLogSHA256 repeatLogSHA256 qualityLogSHA256 sampleSHA256 slicesSHA256 "
                   "seiSHA256 pixelsSHA256")
header = ",".join(Trial._fields)


def record(folder):
    folder.mkdir()
    os.environ["TMPDIR"] = str(folder)
    for policy in ("stock", "off"):
        (folder / policy).mkdir()
        base["compile_tools"](folder / policy, reorder=policy == "stock", fidelity=policy == "stock")
    receipts = {}
    for r, _, policy in schedule:
        label = f"{policy}-{r}"
        movie = folder / (label + ".mov")
        start = time.perf_counter_ns()
        data = subprocess.check_output([folder / policy / "write", "phoneLift", movie], timeout=120)
        elapsed = round((time.perf_counter_ns() - start) / 1000)
        (folder / f"{label}-input.csv").write_bytes(data)
        receipts[label] = identity(movie), elapsed
        for phase in ("read", "read2"):
            out = subprocess.check_output([folder / "stock/read", movie, "225"], timeout=120)
            (folder / f"{label}-{phase}.csv").write_bytes(out)
            check(identity(movie) == receipts[label][0], f"Movie changed at {label}/{phase}")
        print(f"Recorded {label}", file=sys.stderr)
    # Keep rerendering entirely outside the paired trials.
    for label in receipts:
        data = subprocess.check_output([folder / "stock/fidelity", folder / f"{label}.mov"], timeout=120)
        (folder / f"{label}-quality.csv").write_bytes(data)
    summarize(folder, receipts)


def summarize(folder, receipts):
    first, trials = {}, []
    for r, pos, policy in schedule:
        label = f"{policy}-{r}"
        (size, digest), elapsed = receipts[label]
        movie = folder / f"{label}.mov"
        check(identity(movie) == (size, digest), f"Movie changed at {label}")
        config, samples = base["samples"](movie, 225, digest, allow_no_ctts=policy == "off")
        records, hashes = [], []
        for phase, fields in logs.items():
            file = folder / f"{label}-{phase}.csv"
            rows = list(base["table"](file, fields, 225))
            records.append(rows)
            hashes.append(sha(file.read_bytes()))
        given, decoded, repeat, scores = records
        check(decoded == repeat and hashes[1] == hashes[2], f"Repeat read changed at {label}")
        bits, series = [], []
        payload = reordered = squared = peak = 0
        for i, (a, b, c) in enumerate(zip(given, decoded, scores)):
            order, fields, (slices, sei) = samples[i]
            check(a[0] == b[0] == c[0] == str(i) and b[1:3] == [str(i * 2000), "60000"]
                  and tuple(b[3:6]) == fields, f"Sample or timestamp mismatch at {label}/{i}")
            check(c[1:3] == [a[1], b[6]] and base["valid_hashes"](c[1:3]) and c[5] == "0",
                  f"Rerender, decode or alpha mismatch at {label}/{i}")
            error, maximum = int(c[3]), int(c[4])
            check(0 <= maximum <= 255 and maximum**2 <= error <= 1280 * 720 * 3 * maximum**2, label)
            squared += error
            peak = max(peak, maximum)
            payload += int(b[4])
            reordered += int(order != i)
            if b[3] == "1":
                bits.append(str(i))
            series.append((b[5], slices.hex(), sei.hex(), b[6]))
        original = first.setdefault(policy, series)
        changes = [sum(a[j] != b[j] for a, b in zip(original, series)) for j in range(4)]
        sequences = [sha("".join(column).encode("ascii")) for column in zip(*series)]
        trials.append(Trial(r, pos, policy, size, elapsed, payload, " ".join(bits), reordered, *changes,
                            squared, peak, digest, sha(config), *hashes, *sequences))
    with (folder / name).open("x", newline="") as out:
        writer = csv.writer(out, lineterminator="\n")
        writer.writerows([Trial._fields, *trials])


def audit(folder, *, frozen=True, run="A"):
    rows = [Trial(*row) for row in base["table"](folder / name, header, len(schedule))]
    first = {}
    for t, (r, pos, p) in zip(rows, schedule):
        check(t[:3] == (str(r), str(pos), p) and base["valid_hashes"](t[14:]), f"Invalid trial {r}/{p}")
        check(all(v.isdecimal() and len(v) <= 15 for v in t[3:6] + t[7:14]), "Expected integer counts")
        check(t.inputLogSHA256 == rows[0].inputLogSHA256 and t.readLogSHA256 == t.repeatLogSHA256, "Read logs")
        ref = first.setdefault(p, t)
        sync = list(map(int, t.syncIndices.split()))
        check(t.avcCSHA256 == ref.avcCSHA256 and sync and sync == sorted(set(sync)) and sync[0] == 0 and sync[-1] < 225, p)
        check(0 < int(t.payloadBytes) < int(t.movieBytes) <= 180 * 1024**2 and int(t.writerUs) > 0, p)
        check(0 <= int(t.reordered) <= (0 if p == "off" else 225), p)
        for diff, now, original in zip(t[8:12], t[-4:], ref[-4:]):
            check(0 <= int(diff) <= 225 and (int(diff) == 0) == (now == original), f"Changes {p}-{r}")
        packets, vcl, sei = map(int, t[8:11])
        check(max(vcl, sei) <= packets <= vcl + sei, f"Inconsistent NAL counts at {p}-{r}")
        check((t.qualityLogSHA256 == ref.qualityLogSHA256) == (t.pixelsSHA256 == ref.pixelsSHA256), p)
        check(0 < int(t.peak) <= 255 and int(t.peak)**2 <= int(t.squaredBGR) <= 225*720*1280*3*int(t.peak)**2, p)
    if frozen:
        recorded = {"A": "224aac1435d7fe3e32900cd723f4a83d10013af70d29f0a75b2dd3071e5e29db",
                    "B": "1650d6ebe0e2a00607bb89bdecae549e3d05b228abc3bdc4ede6f12f2d8af8c3"}
        check(base["log_digest"](header, rows) == recorded[run], "Archived trial receipts changed")
    print(f"Phone lift archive {run} (summary only)" if frozen else "Phone lift fresh recording")
    for policy in first:
        group = [t for t in rows if t.policy == policy]
        rms = [math.sqrt(int(t.squaredBGR) / (225 * 720 * 1280 * 3)) for t in group]
        print(policy, "changed pictures vs first", [int(t.pixelChanges) for t in group],
              "unique decoded sequences", len({t.pixelsSHA256 for t in group}))
        moved = [int(t.reordered) for t in group]
        print(f"Reordered {min(moved)} to {max(moved)}, "
              f"median payload {median(int(t.payloadBytes) for t in group)} bytes")
        print(f"Median movie bytes {median(int(t.movieBytes) for t in group):.0f}, "
              f"writer {median(int(t.writerUs) for t in group)/1000:.2f} ms, RMSE {median(rms):.6f}, "
              f"PSNR {median(20*math.log10(255/x) for x in rms):.5f} dB, peak {max(int(t.peak) for t in group)}")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--record", type=Path, metavar="NEW_DIRECTORY")
    args = parser.parse_args()
    try:
        if args.record:
            record(args.record.resolve())
            audit(args.record, frozen=False)
        else:
            audit(archive)
            audit(archive / "EncodeB", run="B")
    except (ValueError, OSError, csv.Error, struct.error, subprocess.SubprocessError) as exc:
        sys.exit(f"Reordering study failed: {exc}")
