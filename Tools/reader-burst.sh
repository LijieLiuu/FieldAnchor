#!/bin/bash
# Concurrent app reads versus each request's own serial decode. The optional
# historical build is expected to stall on some systems, so bound the process.
set -euo pipefail
unset CDPATH
usage() {
    echo 'Usage: bash Tools/reader-burst.sh [--before|--slots-only|--allow-32|--trace new.trace] standard.mov spatial.mov [4|8|16|32] [rounds 1..100]' >&2
    exit 64
}
mode=app
trace=""
case "${1:-}" in
    --before|--slots-only|--allow-32) mode=$1; shift ;;
    --trace)
        (( $# == 4 )) || usage
        trace=$2; shift 2
        [[ "$trace" = /* ]] || trace="$PWD/$trace"
        [[ "$trace" == *.trace && ! -e "$trace" && ! -L "$trace" ]] || usage ;;
    --*) usage ;;
esac
(( $# >= 2 && $# <= 4 )) || usage
standard=$1
spatial=$2
width=${3:-16}
rounds=${4:-6}
[[ "$width" =~ ^(4|8|16|32)$ && "$rounds" =~ ^([1-9]|[1-9][0-9]|100)$ ]] || usage
[[ "$standard" = /* ]] || standard="$PWD/$standard"
[[ "$spatial" = /* ]] || spatial="$PWD/$spatial"
[[ -s "$standard" && -s "$spatial" ]] || usage
cd "$(dirname "$0")/.."
scratch=$(mktemp -d "${TMPDIR:-/tmp}/field-anchor-readers.XXXXXXXX")
trap 'rm -rf "$scratch"' EXIT
core=BoxFieldLab/Core
render="$core/Rendering"
readers=$render
if [[ $mode == --before ]]; then
    before_sha=fa89e69d62f8a55f21171b11b2243bbce89ad7d3
    readers=$scratch
    for name in MovieFrame StereoExternalMovie; do
        git show "$before_sha:$render/$name.swift" > "$readers/$name.swift"
    done
elif [[ $mode != app ]]; then
    # Keep switches and test-only concurrency policies out of the app.
    # Apply one checked change to temporary copies of the current readers.
    readers=$scratch
    python3 - "$render" "$readers" "$mode" <<'PY'
from pathlib import Path
import sys

for name, pulls in (("MovieFrame.swift", 4), ("StereoExternalMovie.swift", 3)):
    src = (Path(sys.argv[1]) / name).read_text(encoding="utf-8")
    if sys.argv[3] == "--slots-only":
        needle, replacement, count = "await provider.movieSample()", "await provider.next()", pulls
    else:
        needle, replacement = "MovieReaderPool(capacity: 4)", "MovieReaderPool(capacity: 32)"
        count = int(name == "MovieFrame.swift")
    if src.count(needle) != count:
        sys.exit(f"Reader layout changed in {name}. Check the experimental control.")
    (Path(sys.argv[2]) / name).write_text(src.replace(needle, replacement), encoding="utf-8")
PY
fi
xcrun swiftc -swift-version 6 -target "$(uname -m)-apple-macos15.0" -warnings-as-errors \
    -O -whole-module-optimization -module-cache-path "$scratch/modules" \
    "$core"/Utilities/{TransformMath,FieldTrace}.swift \
    "$core"/Tracking/{TrackedObjectModels,TrackingStabilizer,SpatialTake,Replay,ReplayAnalysis,Simulation}.swift \
    "$render"/{MovieFrameTime,MoviePlayback,FieldGeometry,StagePainter,TakeMovie,SpatialPhoto,StereoInspection}.swift \
    "$readers"/{MovieFrame,StereoExternalMovie}.swift Tools/ReaderBurst.swift -o "$scratch/run"
args=("$scratch/run" "$standard" "$spatial" "$PWD/BoxFieldLab/Docs/Media/Solar-Lunar.mov" "$width" "$rounds")
if [[ -n "$trace" ]]; then
    # A separate instrumented pass. Keep the trace for interactive inspection.
    xcrun xctrace record --template 'Time Profiler' --instrument os_signpost \
        --recording-options Tools/FieldAnchor.signposts.json --time-limit 30s \
        --output "$trace" --target-stdout "$scratch/result" --launch -- "${args[@]}" >&2
    xcrun xctrace export --input "$trace" --output "$scratch/events.xml" \
        --xpath '/trace-toc/run[@number="1"]/data/table[@schema="os-signpost"][@target-pid="SINGLE"][not(@category)][not(@subsystem)][1]' >&2
    python3 Tools/reader-trace.py "$scratch/events.xml" "$scratch/result"
    exit 0
fi
python3 - "${args[@]}" <<'PY'
import subprocess
import sys

# Include preparation and the serial references. Allow longer optional runs
# to finish without turning a Swift Task.sleep into the watchdog.
deadline = max(12, int(sys.argv[-1]))
try:
    result = subprocess.run(sys.argv[1:], timeout=deadline, stdout=subprocess.PIPE, text=True)
except subprocess.TimeoutExpired:
    sys.exit(f"No complete measurement in {deadline} seconds. Stopped the benchmark process.")
if result.returncode:
    sys.exit(f"Reader process failed with status {result.returncode}.")
print("width,rounds,requests,pictures,wall_ms,median_ms,p95_ms,worst_ms,peak_rss_bytes,reference_sha256")
print(result.stdout, end="")
PY
