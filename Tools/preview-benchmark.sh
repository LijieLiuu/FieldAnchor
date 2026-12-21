#!/bin/bash
# Check every draw against direct rendering or the previous cache (--compare).
set -euo pipefail
unset CDPATH
cd "$(dirname "$0")/.."
scratch=$(mktemp -d "${TMPDIR:-/tmp}/field-anchor-preview.XXXXXXXX")
trap 'rm -rf "$scratch"' EXIT
if (( $# )); then
    if [[ $# != 1 || $1 != --compare ]]; then
        echo "usage: $0 [--compare]" >&2
        exit 64
    fi
    # Use one replay and camera implementation. Only the painter differs.
    base=8a7893c1448ac48a382534ade1f0f9d5722b405d
    if ! GIT_NO_LAZY_FETCH=1 git show "$base:BoxFieldLab/Core/Rendering/StagePainter.swift" |
        sed -e 's/StagePainter/OriginalPainter/g' -e 's/StageOptions/OriginalOptions/g' > "$scratch/OriginalPainter.swift"
    then
        echo "--compare requires local Git history at $base" >&2
        exit 1
    fi
    set -- -D COMPARE_PREVIEW "$scratch/OriginalPainter.swift"
fi
swiftc -swift-version 6 -target "$(uname -m)-apple-macos15.0" -O -whole-module-optimization \
    -warnings-as-errors -module-cache-path "$scratch/modules" \
    BoxFieldLab/Core/Utilities/TransformMath.swift \
    BoxFieldLab/Core/Tracking/{TrackedObjectModels,TrackingStabilizer,SpatialTake,Replay,ReplayAnalysis,Simulation}.swift \
    BoxFieldLab/Core/Rendering/{MovieFrameTime,FieldGeometry,StagePainter}.swift \
    "$@" Tools/PreviewBenchmark.swift -o "$scratch/preview"
"$scratch/preview"
