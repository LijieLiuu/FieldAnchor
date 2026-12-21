#!/usr/bin/env python3
"""Recheck FieldAnchor's published measurements offline using Python 3.9+.

Runs the eight standalone audits with their default archive inputs. No network,
user media, app build or Apple-specific runtime is required.
"""
import argparse
import csv
from itertools import permutations
from statistics import median
from math import isfinite
from pathlib import Path
import re
import subprocess
import sys

TOOLS = Path(__file__).resolve().parent
TABLE = TOOLS.parent / "BoxFieldLab/Docs/Measurements/release-processes.csv"
STUDIES = (
    ("audit-results.py", "Tracking, fusion, playback and rendering"),
    ("imu-order.py", "IMU cutoff sensitivity"),
    ("audit-picture-time.py", "Stereo clock identification"),
    ("audit-returns.py", "Rotation after loss"),
    ("encode-study.py", "Writer inputs and repeated decodes"),
    ("reordering-study.py", "Encoder reordering comparison"),
    ("window-study.py", "Movie identity, sample windows and offline viewer"),
    ("slide-color.py", "Thumbnail color conversion"),
)


def release(path):
    """Check coverage of the recorded release matrix, independently of row order."""
    expected = {("release-build", 1): 1}
    expected.update({("release-skip-build", i): int(i % 5 == 1) for i in range(1, 31)})
    expected.update({("verify-" + mode, 1): 0 for mode in ("inputs", "standard", "adaptive", "turns", "stress")})
    expected.update({(name, 1): 0 for name in ("thread", "thread-skip-build", "address", "debug")})
    identities = set()
    seconds = []
    with path.open(encoding="utf-8", newline="") as stream:
        rows = csv.reader(stream, strict=True)
        columns = "appRevision command trial extendedGrid tests suites testSeconds processSeconds exit"
        if next(rows, None) != columns.split():
            raise ValueError("Unexpected release columns")
        for sha, name, trial, sweep, tests, suites, duration, elapsed, code in rows:
            want = expected.pop((name, int(trial)), None)
            count, groups = int(tests), int(suites)
            run, wall = float(duration), float(elapsed)
            if (want is None or sweep != str(want) or code != "0"
                    or not re.fullmatch("[0-9a-f]{40}", sha) or not 0 < groups <= count
                    or not isfinite(wall) or not 0 < run <= wall):
                raise ValueError(f"Invalid command, sweep, status, identity or time at line {rows.line_num}")
            identities.add((sha, count, groups))
            if name == "release-skip-build":
                seconds.append(wall)
    if expected or len(identities) != 1:
        raise ValueError("Missing results or different suites/revisions in one release")
    if max(seconds) > 90:
        raise ValueError("A repeated Release run exceeded the 90 s deadline")
    sha, count, groups = identities.pop()
    # Match the release reported in REVIEW.md even if the entire table
    # changed together. Row order does not affect these checks.
    headline = ("21fb0be16479e70998e0d74b54cc7b689d8cd10d", 482, 68, 7.692, 38.189)
    if (sha, count, groups, min(seconds), max(seconds)) != headline:
        raise ValueError("Release revision, test counts or timing range differ from the published run")
    return (f"{sha[:7]} / {count} tests in {groups} suites, 40 processes, "
            f"30 repeat runs in {min(seconds):.3f}-{max(seconds):.3f} s each")


def comparison(path):
    """Check all balanced blocks, including outliers, before printing the medians."""
    variants = ("baseline", "compact", "columns")
    order = list(permutations(variants))
    expected = {(version, block, trial): name
                for version in ("3.9.6", "3.11.9")
                for block, group in enumerate(order + order[::-1], 1)
                for trial, name in enumerate(group, 1)}
    groups = {}
    with path.open(encoding="ascii", newline="") as stream:
        rows = csv.reader(stream, strict=True)
        if next(rows, None) != "block order variant wall_ns peak_rss_bytes version".split():
            raise ValueError("Unexpected comparison headers")
        for block, trial, variant, ns, peak, version in rows:
            if expected.pop((version, int(block), int(trial)), None) != variant or min(int(ns), int(peak)) <= 0:
                raise ValueError(f"Invalid timing block at line {rows.line_num}")
            groups.setdefault((version, variant), []).append((int(ns), int(peak)))
    if expected:
        raise ValueError("Missing process results")
    for version in ("3.9.6", "3.11.9"):
        parts = []
        for variant in variants:
            ns, rss = zip(*groups[version, variant])
            parts.append(f"{variant} {median(ns)/1e6:.3f} ms / {median(rss)/1048576:.3f} MiB")
        print(f"PASS  Python {version} offline join medians, " + ", ".join(parts))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("-v", "--verbose", action="store_true", help="Print the underlying reports")
    args = parser.parse_args()
    if sys.version_info < (3, 9):
        parser.error("Use Python 3.9 or later")
    if args.verbose:
        sys.stdout.reconfigure(errors="backslashreplace")
    for name, title in STUDIES:
        # Always decode UTF-8, even if PYTHONIOENCODING changes the parent stream.
        # Disable asserts to ensure the studies have explicit acceptance checks.
        process = subprocess.run([sys.executable, "-EBO", "-X", "utf8", TOOLS / name],
                                 cwd=TOOLS.parent, capture_output=True, encoding="utf-8")
        if process.returncode or args.verbose:
            print(process.stderr, file=sys.stderr, end="")
        if process.returncode:
            sys.exit(f"FAILED  {name}. Run python3 -BO Tools/{name} for the full report.")
        if args.verbose:
            print(process.stdout, end="")
        print(f"PASS  {title}", flush=True)
    try:
        comparison(TABLE.with_name("imu-comparison.csv"))
        print("PASS  " + release(TABLE))
    except (OSError, csv.Error, ValueError, OverflowError) as error:
        sys.exit(f"FAILED  Archived process records. {error}")
    print("Checked archived evidence only. No app tests, sensor trials or media decodes ran.")


if __name__ == "__main__":
    main()
