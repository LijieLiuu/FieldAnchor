"""Compare Python joins in fresh processes. No downloads or code changes.

Run from a checkout root, passing the source-order output directory and
a new output CSV. See FUSION_TRACE.md for extracting the three trusted revisions.
The join and file writing are timed. A recovered cursor map avoids differing
schedule work in the children. Both tables must reproduce exactly.
"""
from pathlib import Path
import argparse, csv, itertools, runpy, time, statistics
import contextlib, io, tempfile, resource, sys, subprocess

checks = Path("BoxFieldLab/Docs/Measurements")
modes = ("baseline", "compact", "columns")


def child(root, directory, name):
    compare = runpy.run_path(str(root / (name + ".py")))["compare"]
    with (checks / "fusion-cutoffs.csv").open() as stream:
        cuts = {(r["room"], r["query_us"]): r for r in csv.DictReader(stream)}
    # Each run gets the same dictionary that follows eligibility reconstruction.
    # This fixture does not independently validate the eligibility calculation.
    edits = {}
    with (directory / "grid-trace.csv").open() as f:
        for row in csv.reader(f):
            key = row[0], row[2]
            if key in cuts:
                change = cuts[key]
                edits[key] = (str(int(row[5])-1), str(int(row[2])-int(change["decimal_age_us"])),
                              int(change["late_ns"]))
                if len(edits) == 9:
                    break
    if len(edits) != 9:
        raise ValueError("Expected nine times")
    with tempfile.TemporaryDirectory() as tmp:
        path = Path(tmp)
        for prefix in ("grid", "decimal"):
            filename = prefix + "-trace.csv"
            (path / filename).symlink_to((directory / filename).resolve())
        with contextlib.redirect_stdout(io.StringIO()):
            start = time.perf_counter_ns()
            compare(path, edits)
            elapsed = time.perf_counter_ns() - start
        peak = resource.getrusage(resource.RUSAGE_SELF).ru_maxrss
        for out, saved in (("sensitivity.csv", "fusion-precision.csv"), ("cutoffs.csv", "fusion-cutoffs.csv")):
            if (path / out).read_bytes() != (checks / saved).read_bytes():
                raise ValueError(f"{name} changed {saved}")
    print(elapsed, peak if sys.platform == "darwin" else peak * 1024)


def main():
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("folder", type=Path)
    ap.add_argument("output", type=Path)
    ap.add_argument("versions", type=Path, help="Directory containing the three Python scripts from Git")
    ap.add_argument("--child", choices=modes, help=argparse.SUPPRESS)
    args = ap.parse_args()
    if args.child:
        return child(args.versions, args.folder, args.child)
    results = {k: [] for k in modes}
    with args.output.open("x", newline="") as f:
        write = csv.writer(f, lineterminator="\n").writerow
        write("block order variant wall_ns peak_rss_bytes version".split())
        orders = list(itertools.permutations(modes))
        for block, group in enumerate(orders+orders[::-1], 1):
            for index, mode in enumerate(group, 1):
                cmd = [sys.executable, "-EBO", __file__, args.folder, args.output, args.versions, "--child", mode]
                row = tuple(map(int, subprocess.check_output(cmd, timeout=50).split()))
                write([block, index, mode, *row, sys.version.split()[0]])
                f.flush()
                results[mode].append(row)
    for mode, rows in results.items():
        s, memory = zip(*rows)
        print(mode, len(rows), "Wall ms median, min, max",
              *(round(fn(s)/1e6, 3) for fn in (statistics.median, min, max)),
              "RSS MiB median, min, max", *(round(fn(memory)/1048576, 3)
                                          for fn in (statistics.median, min, max)))


if __name__ == "__main__":
    main()
