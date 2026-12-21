#!/usr/bin/env python3
"""Verify the two Frame 43 movies and the frozen tolerance study. Python 3.8+.

With --record DIR, run a fresh native experiment and produce an offline HTML
viewer using the original recorded choices and freshly decoded thumbnails.
Only a fresh run needs macOS 26 and Xcode. No path imports the app.
"""
import argparse
import csv
import hashlib
import platform
import re
import struct
import subprocess
import sys
import tempfile
from fractions import Fraction
from pathlib import Path

from Frame43 import viewer
from writer_atoms import box, samples

TOOLS = Path(__file__).resolve().parent
DOCS = TOOLS.parent / "BoxFieldLab/Docs"
MEDIA = DOCS / "Media/Frame43"
TABLES = DOCS / "Measurements"
ARCHIVE = TABLES / "Frame43"
ORDER = ("Original", "Fresh", "Fresh", "Original")
SCALE, STEP, COUNT = 60_000, 2_000, 240
WINDOWS = [(-1, -1), (0, 0), (26000, 0), (26001, 0), (27999, 0), (28000, 0), (28001, 0),
           (0, 25999), (0, 26000), (0, 26001), (0, 29999), (0, 30000), (0, 30001),
           (28000, 26000), (28000, 30000)]


# Pin the same inputs as Probe.swift independently of the discovery CSV.
FIXTURES = {
    "Original": (3_798_235, "89d3c08ee9b6145890bedb0b233acee8d6b1bed024746dfa5125a815530ec9fc"),
    "Fresh": (3_814_721, "9a7409bf4fb9dfc2bec34ae6719f7598adb0ae3a6396bce5111b3a8bf4fc80c4"),
}
# These receipts identify the reviewed native results and their JPEGs.
# Comparing selections alone would miss coordinated changes to both pixel tables.
REFERENCE_HASHES = {
    "original": "689a8db714840c4eddb2dcf386d4f247b25c6cab1e70e7665fdfc129abc8db6a",
    "fresh": "ee9a8e2d4a00c78a5e8e6b8f989af8aabaf637389ba8bdda09fabe3b50924b6b",
}
RESULT_HASHES = {
    "original": "697b242729b74a526cf30091cdc9b66ff11e0a49803a94eaac1816f8f5735375",
    "fresh": "08f38de15c2274a6ebccc492bd0fbb4813b0fa761ff6cb706cbfbd72e54228e7",
}
PREVIEW_HASH = "b2d6416560ea3f9004cf4e5855e7a36fe25a66922af92019c9e76a98b1f86b5e"


def digest(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def check(ok, message):
    if not ok:
        raise ValueError(message)


def rows(file, fields=None):
    with file.open(newline="", encoding="utf8") as stream:
        reader = csv.DictReader(stream, strict=True)
        if fields:
            check(reader.fieldnames == fields.split(), f"Unexpected columns in {file.name}")
        for r in reader:
            check(None not in r and None not in r.values(), f"Malformed row in {file.name}")
            yield r


def embedded_take(movie):
    """Read the single UTF-8 take entry in these two pinned QuickTime files."""
    metadata = box(box(movie, b"moov")[0], b"meta")[0]
    key = b"com.fieldanchor.spatial-take.v1"
    check(box(metadata, b"keys")[0] == struct.pack(">III4s", 0, 1, len(key) + 8, b"mdta") + key,
          "Expected exactly one FieldAnchor v1 metadata key")
    item = box(box(metadata, b"ilst")[0], struct.pack(">I", 1))[0]
    data = box(item, b"data")[0]
    check(len(data) > 8 and data[:8] == struct.pack(">II", 1, 0), "Expected a UTF-8 take")
    # For these exports the stored JSON is already the sorted encoding hashed
    # by FrameTimingStudy. Avoid parsing and reserializing floating-point values.
    return hashlib.sha256(data[8:]).hexdigest()


def sources():
    """Reconstruct both presentations from sample tables independently of AVFoundation."""
    movies = list(rows(TABLES / "sync-movies.csv"))
    points = list(rows(TABLES / "sync-samples.csv"))
    clips = {}
    for n, name in enumerate(ORDER[:2], 1):
        clip = f"control-{n}-hiddenStop-standard"
        meta, = [m for m in movies if m["clip"] == clip]
        path = MEDIA / f"{name}.mov"
        size, expected = FIXTURES[name]
        check(path.is_file() and not path.is_symlink() and path.stat().st_size == size
              and (meta["bytes"], meta["sha256"]) == (str(size), expected),
              f"Missing or unexpected {name} movie")
        check((meta["codec"], meta["frames"], meta["trial"], meta["take"], meta["format"]) ==
              ("H.264", str(COUNT), str(n), "hiddenStop", "standard"), f"Unexpected profile for {name}")
        with path.open("rb") as stream:
            movie = memoryview(stream.read(size + 1))
        check(hashlib.sha256(movie).hexdigest() == expected, f"Unexpected movie digest for {name}")
        take = embedded_take(movie)
        check(take == meta["takeSHA256"], f"Embedded take digest differs in {name}")
        _, marks = samples(path, COUNT, expected)
        keys = [i for i in range(COUNT) if marks[i][1][0] == "1"]
        data = sorted((r for r in points if r["clip"] == clip), key=lambda r: int(r["index"]))
        check([int(r["index"]) for r in data] == list(range(COUNT)), f"Study coverage for {name}")
        check([r["fullSync"] for r in data] == [marks[i][1][0] for i in range(COUNT)],
              f"Sync table differs from sample bytes in {name}")
        default = [int(r["default"]) for r in data]
        exact = [int(r["rational"]) for r in data]
        check(exact == list(range(COUNT)) and default == [min(keys, key=lambda j: abs(j-i)) for i in exact]
              and all(r["defaultReported"] == r["rationalReported"] == r["rationalIntended"] == "1"
                      and r["defaultIntended"] == str(int(default[i] == i)) for i, r in enumerate(data)),
              f"Changed discovery controls for {name}")
        clips[name.lower()] = dict(default=default, rational=exact, fullSync=keys, digest=expected, take=take)
    a, b = clips.values()
    shifts = [abs(i - j) for i, j in zip(a["default"], b["default"])]
    check(a["take"] == b["take"] and (a["default"][43], b["default"][43]) == (56, 29)
          and [shifts.count(n) for n in (0, 2, 27)] == [43, 184, 13], "Unexpected comparison pair")
    return clips


def permutation():
    """Independent reproduction of FrameTimingStudy's fixed request order."""
    ids = list(range(COUNT))
    seed = 0x4669656C64416E63
    for i in range(COUNT - 1, 0, -1):
        seed = (6364136223846793005 * seed + 1442695040888963407) % 2**64
        j = (seed >> 32) % (i + 1)
        ids[i], ids[j] = ids[j], ids[i]
    return ids


def design(keys):
    mid = [(i + j) * STEP // 2 + d for i, j in zip(keys, keys[1:]) for d in (-1, 0, 1)]
    controls = (("default", (-1, -1)), ("exact", (0, 0)))
    for policy, limits in controls:
        yield "grid", policy, "shuffled", limits, [i * STEP for i in permutation()]
    for i, limits in enumerate(WINDOWS):
        for history, ticks in (("forward", [84000, 86000, 88000]),
                               ("reverse", [88000, 86000, 84000]), ("fresh", [86000])):
            yield "window", f"w{i:02}", history, limits, ticks
    for policy, limits in controls:
        for history in ("forward", "reverse", "fresh"):
            yield "midpoint", policy, history, limits, (mid[::-1] if history == "reverse" else mid)


def read_run(directory, clip):
    """Use only pixels to look up the selected picture, then examine the returned timestamp."""
    keys = clip["fullSync"]
    images = {}
    for i, r in enumerate(rows(directory / "reference.csv", "index ptsValue ptsScale fullSync sha256")):
        check(r["index"] == str(i) and (r["ptsValue"], r["ptsScale"]) == (str(i * STEP), str(SCALE))
              and r["fullSync"] == str(int(i in keys)), f"Reference time/sync mismatch at {directory.name} {i}")
        digest = r["sha256"]
        check(re.fullmatch(r"[0-9a-f]{64}", digest) and digest not in images, f"Ambiguous reference {i}")
        images[digest] = i
    check(len(images) == COUNT, "Incomplete reference")
    expected = {(group, policy, history, q): (*limits, t)
                for group, policy, history, limits, ticks in design(keys) for q, t in enumerate(ticks)}
    check(len(expected) == 729, "Unexpected design")
    order = iter(list(expected))
    records = {}
    fields = "family policy history sequence before after request actualValue actualScale sha256"
    for r in rows(directory / "measurements.csv", fields):
        ident = r["family"], r["policy"], r["history"], int(r["sequence"])
        check(ident == next(order, None), f"Repeated, reordered or unexpected request {ident}")
        check(r["sequence"] == str(ident[3]) and all(re.fullmatch(r"0|[1-9][0-9]*", r[k])
              for k in ("actualValue", "actualScale")), f"Malformed response clock or sequence at {ident}")
        before, after, t = expected.pop(ident)
        check([r[k] for k in ("before", "after", "request")] == list(map(str, (before, after, t))),
              f"Wrong request or tolerance {ident}")
        check(r["sha256"] in images, f"Unknown image at {ident}")
        index = images[r["sha256"]]
        value, scale = int(r["actualValue"]), int(r["actualScale"])
        check(0 <= value < 2**63 and 0 < scale < 2**31, f"Invalid response clock at {ident}")
        actual = Fraction(value * SCALE, scale)
        check(index * STEP <= actual < (index + 1) * STEP, f"Image and response time disagree at {ident}")
        records[ident[:3] + (t,)] = (index, actual)
    check(not expected, f"Missing {len(expected)} requests in {directory.name}")
    return records


def runs(folder):
    for n, name in enumerate(ORDER, 1):
        yield name.lower(), folder / f"{n}-{name}"


def record(output):
    output.mkdir()
    with tempfile.TemporaryDirectory() as temp:
        build = Path(temp)
        binary = build / "probe"
        subprocess.run(["xcrun", "swiftc", "-swift-version", "6", "-warnings-as-errors",
                        "-parse-as-library", "-O", "-whole-module-optimization",
                        "-target", platform.machine() + "-apple-macos26.0",
                        "-module-cache-path", build / "modules", TOOLS / "Frame43/Probe.swift",
                        "-o", binary], check=True, timeout=180)
        for name, directory in runs(output):
            subprocess.run([binary, MEDIA / (name.capitalize() + ".mov"), directory],
                           check=True, timeout=180)


def midpoints(keys, replies):
    result = []
    for left, right in zip(keys, keys[1:]):
        tick = (left + right) * STEP // 2
        row = dict(tick=tick)
        for policy in ("default", "exact"):
            row[policy] = [replies["midpoint", policy, "fresh", t][0]
                           for t in (tick - 1, tick, tick + 1)]
        result.append(row)
    return result


def analyse(folder, clips, frozen=False):
    """Whole-frame control and midpoint models use different units on purpose."""
    events = {}
    outcomes = {}
    grid, midpoint, window = [], [], []
    off_grid = []
    for name, directory in runs(folder):
        clip = clips[name]
        keys = [i * STEP for i in clip["fullSync"]]
        replies = read_run(directory, clip)
        if frozen:
            check(digest(directory / "reference.csv") == REFERENCE_HASHES[name] and
                  digest(directory / "measurements.csv") == RESULT_HASHES[name],
                  f"Archived native receipts changed in {directory.name}")
            clip["midpoints"] = midpoints(clip["fullSync"], replies)
        for (family, policy, _, tick), (i, actual) in replies.items():
            label = name, family, policy, tick
            image = i * STEP
            current = tick // STEP * STEP
            if actual != image:
                off_grid.append((label, actual / SCALE, i))
            limits = (-1, -1) if policy == "default" else (0, 0)
            if family == "window":
                limits = WINDOWS[int(policy[1:])]
                low, high = (0, COUNT * STEP) if limits == (-1, -1) else (tick - limits[0], tick + limits[1])
                nearest = min(keys, key=lambda p: abs(tick - p))

                def pick(start):
                    return min((p for p in keys if start <= p <= high), default=current, key=lambda p: abs(tick - p))

                # Does eligibility use the start, or overlap with the half-open sample interval?
                window.append((label, image, pick(low), nearest if low <= nearest <= high else current,
                               pick(low - STEP + 1)))
            elif family == "midpoint":
                early = min(keys, key=lambda p: abs(tick - p))
                late = min(keys[::-1], key=lambda p: abs(tick - p))
                floor = min(keys, key=lambda p: abs(current - p))
                midpoint.append((policy, image, early, late, floor, current, actual == tick))
            else:
                archived = clip["default" if policy == "default" else "rational"][tick // STEP]
                grid.append((i != archived, image != tick))
            events.setdefault((name, tick, limits), set()).add((i, actual))
            outcomes.setdefault(label, set()).add(i)

    def misses(rows, column):
        failed = [r for r in rows if r[1] != r[column]]
        return len(failed), len({r[0] for r in failed})

    defaults = [r for r in midpoint if r[0] == "default"]
    exact = [r for r in midpoint if r[0] == "exact"]
    grid_diff = sum(r[0] for r in grid)
    problems = sum(len(replies) > 1 for replies in events.values())
    model = [misses(defaults, i)[0] for i in (2, 3, 4)]
    exact_miss = misses(exact, 5)[0]
    wins = [misses(window, i) for i in (2, 3, 4)]
    print(f"{folder.name}: {len(grid) + len(midpoint) + len(window)} responses, {len(events)} distinct settings, "
          f"{problems} conflicts on repeated settings.")
    print(f"Grid: {grid_diff} of {len(grid)} changes from discovery, {sum(r[1] for r in grid)} wrong pictures.")
    print(f"Midpoint: {len(defaults)} defaults, misses for earlier ties / later ties / floor first = {model}.")
    print(f"Zero tolerances: {len(exact) - exact_miss}/{len(exact)} containing pictures, "
          f"{sum(r[-1] for r in exact)} exact timestamp matches inside samples.")
    print(f"Window: {len(window)} responses. Misses (all, distinct) for eligibility first, global first, overlap = {wins}.")
    if off_grid:
        case, time, slot = off_grid[0]
        print(f"{len(off_grid)} replies reported a time inside the picture after its start. "
              f"First: {case}, {time} s for index {slot}.")
    if frozen:
        check(not off_grid, "Archived times do not match their sample starts")
        check((len(events), len(outcomes), problems) == (1134, 1146, 0), "Archived design or history changed")
        check(grid_diff == 0 and model == [0, 96, 96] and exact_miss == 0,
              "Archived grid or midpoint result changed")
        check(wins == [(0, 0), (36, 7), (32, 6)], "Archived tolerance controls changed")
    return outcomes


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    group = parser.add_mutually_exclusive_group()
    group.add_argument("--record", type=Path, metavar="NEW_DIR", help="Record a fresh native run and rebuild the page")
    group.add_argument("--compare", type=Path, metavar="DIR", help="Check a previous run against the archive")
    args = parser.parse_args()
    clips = sources()
    archived = analyse(ARCHIVE, clips, frozen=True)
    check(digest(ARCHIVE / "previews.csv") == PREVIEW_HASH, "Changed archived JPEG ordering or bytes")
    viewer.verify(clips, MEDIA.parent / "Frame-43.html", ARCHIVE / "previews.csv")
    folder = args.record or args.compare
    if folder:
        if args.record:
            record(folder)
        current = analyse(folder, clips)
        changes = [case for case, result in current.items() if result != archived[case]]
        print(f"{len(changes)}/{len(archived)} distinct study cases changed selection.")
        for case in changes[:8]:
            print(" ", *case, "was", sorted(archived[case]), "now", sorted(current[case]))
        if args.record:
            viewer.build(clips, dict(list(runs(folder))[:2]), folder)
        viewer.verify(clips, folder / "Frame-43.html", folder / "previews.csv")
        same = sum(digest(d / "reference.csv") == REFERENCE_HASHES[n] for n, d in runs(folder))
        previews = digest(folder / "previews.csv") == PREVIEW_HASH
        dirs = dict(list(runs(folder))[:2])
        _, fresh = viewer.edition(clips, lambda n, i: (dirs[n] / f"{i}.jpg").read_bytes())
        check(fresh == (folder / "previews.csv").read_bytes(), "Rebuilt viewer differs from extracted thumbnails")
        print(f"{same}/4 reference tables matched the recorded bytes. Preview receipt identical: {previews}.")
        print("The rebuilt viewer always shows the archived decisions.")
    print("PASS. Sample maps, reference joins, coverage and offline presentation checked.")


if __name__ == "__main__":
    try:
        main()
    except (OSError, csv.Error, IndexError, KeyError, ArithmeticError, ValueError, TypeError, struct.error,
            subprocess.SubprocessError) as error:
        sys.exit(f"Frame 43 check failed: {error}")
