#!/usr/bin/env python3
"""Exercise the visionOS coordinator using scripted single-provider inputs on macOS."""
import argparse
from hashlib import sha256
import os
from pathlib import Path
import subprocess
import tempfile

HERE = Path(__file__).resolve().parent
BEFORE = "86454d45fbdd9e310930345c403fa026b2114bd5"
INTERMEDIATE = "21fb0be16479e70998e0d74b54cc7b689d8cd10d"
FILES = ["Utilities/TransformMath", "Tracking/TrackedObjectModels",
         "Tracking/TrackingStabilizer", "Tracking/SpatialTake", "Tracking/Simulation",
         "Tracking/Replay", "Tracking/ReplayAnalysis",
         "Tracking/LiveTracking", "Tracking/TrackingCoordinator"]


def git(*args):
    return subprocess.check_output(["git", *args], cwd=repo, timeout=12)


def run(label, revision, folder):
    sources = []
    digests = []
    for stem in FILES:
        name = "BoxFieldLab/Core/" + stem + ".swift"
        original = git("show", revision + ":" + name) if revision else (repo / name).read_bytes()
        if stem.endswith(("LiveTracking", "TrackingCoordinator")):
            digests.append(Path(stem).name + "=" + sha256(original).hexdigest()[:16])
        if stem == "Tracking/TrackingCoordinator":
            # Replace the import surface and host clock. Keep the coordinator body,
            # its @Observable macro, tasks, guards and callbacks unchanged.
            for module in [b"ARKit", b"QuartzCore"]:
                line = b"import " + module + b"\n"
                if original.count(line) != 1:
                    raise ValueError(f"Review test doubles for changed {module.decode()} import")
                original = original.replace(line, b"")
            original += b"""
extension TrackingCoordinator {
    // Read-only join handles. Capture before stop() clears the coordinator's references.
    var joins: [Task<Void, Never>] { [startup, events, updates].compactMap { $0 } }
}
"""
        source = folder / Path(name).name
        source.write_bytes(original)
        sources.append(source)
    output = folder / label
    env = dict(os.environ, TMPDIR=str(folder), CLANG_MODULE_CACHE_PATH=str(folder / "modules"))
    cmd = [swift, "-sdk", sdk, "-j1", "-swift-version", "6", "-parse-as-library",
           "-warnings-as-errors", "-module-cache-path", folder / "modules", "-o", output,
           *sources, HERE / "SimulatedAR.swift", HERE / "Scenarios.swift"]
    subprocess.run(cmd, check=True, env=env, cwd=folder, timeout=120)
    print(label, revision[:12] if revision else "working-tree", *digests, flush=True)
    previous = None
    for _ in range(args.repeat):
        result = subprocess.check_output([output, label], env=env, cwd=folder, timeout=15)
        if previous is not None and result != previous:
            raise RuntimeError("Inconsistent trace")
        previous = result
    print(result.decode().strip(), flush=True)
    print(f"PASS {args.repeat} identical process traces matched {label} expectations", flush=True)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--compare", action="store_true", help="Reproduce the two earlier behaviors from Git history")
    parser.add_argument("--repeat", type=int, default=3)
    args = parser.parse_args()
    if args.repeat < 1:
        parser.error("--repeat must be positive")
    repo = HERE.parent.parent
    print("Simulated single-provider streams and host times. No headset or ARKit runtime.", flush=True)
    swift = subprocess.check_output(["xcrun", "--find", "swiftc"]).decode().strip()
    sdk = subprocess.check_output(["xcrun", "--sdk", "macosx", "--show-sdk-path"]).decode().strip()
    print(subprocess.check_output([swift, "--version"], stderr=subprocess.STDOUT).decode().strip(), flush=True)
    with tempfile.TemporaryDirectory(prefix="coordinator-") as tmp:
        if args.compare:
            run("baseline", BEFORE, Path(tmp))
            run("intermediate", INTERMEDIATE, Path(tmp))
        run("candidate", None, Path(tmp))
