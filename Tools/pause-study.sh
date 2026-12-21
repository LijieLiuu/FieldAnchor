#!/bin/bash
# Compare the current movie transport with the same trial against its pinned predecessor.
set -euo pipefail
unset CDPATH
base=""
mode=${1:-}
if [[ $mode == --baseline || $mode == --pause-first ]]; then
    base=5bcb66eba8a8fc88f166d6ee35a75948b31f6c21
    shift
fi
if [[ $# -eq 0 ]]; then
    echo "Usage: bash Tools/pause-study.sh [--baseline | --pause-first] authored.mov [another.mov ...]" >&2
    exit 64
fi
inputs=()
for movie in "$@"; do
    [[ "$movie" = /* ]] || movie="$PWD/$movie"
    if [[ ! -f "$movie" ]]; then echo "Missing movie: $movie" >&2; exit 66; fi
    inputs+=("$movie")
done
cd "$(dirname "$0")/.."
scratch=$(mktemp -d "${TMPDIR:-/tmp}/field-anchor-pause.XXXXXXXX")
trap 'rm -rf "$scratch"' EXIT
files=()
for name in MoviePlayback MovieFrameTime; do
    path="BoxFieldLab/Core/Rendering/$name.swift"
    if [[ -n "$base" ]]; then
        if ! GIT_NO_LAZY_FETCH=1 git show "$base:$path" > "$scratch/$name.swift"; then
            echo "--baseline requires local Git history at $base" >&2
            exit 1
        fi
        path="$scratch/$name.swift"
    fi
    files+=("$path")
done
if [[ $mode == --pause-first ]]; then
    # Test the simpler ordering change alone, in an isolated historical source.
    python3 - "$scratch/MoviePlayback.swift" <<'PY'
from pathlib import Path
import sys

path = Path(sys.argv[1])
source = path.read_text()
freeze = "        if playing { heldTime = time }\n        playing = false\n"
stop = "        player.pause()\n"
if source.count(freeze + stop) != 1:
    sys.exit("The pinned pause method does not match")
path.write_text(source.replace(freeze + stop, stop + freeze))
PY
fi
xcrun swiftc -swift-version 6 -target "$(uname -m)-apple-macos15.0" \
    -O -whole-module-optimization -warnings-as-errors -module-cache-path "$scratch/modules" \
    BoxFieldLab/Core/Utilities/{TransformMath,FieldTrace}.swift \
    BoxFieldLab/Core/Tracking/{TrackedObjectModels,TrackingStabilizer,SpatialTake,Replay,ReplayAnalysis,Simulation}.swift \
    BoxFieldLab/Core/Rendering/{FieldGeometry,StagePainter,TakeMovie}.swift \
    "${files[@]}" Tools/PauseStudy.swift -o "$scratch/study"
"$scratch/study" "${inputs[@]}"
