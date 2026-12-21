#!/bin/bash
# Check every draw against direct rendering or the previous cache (--compare).
set -euo pipefail
unset CDPATH
cd "$(dirname "$0")/.."
scratch=$(mktemp -d "${TMPDIR:-/tmp}/field-anchor-preview.XXXXXXXX")
trap 'rm -rf "$scratch"' EXIT
driver=Tools/PreviewBenchmark.swift
painter=BoxFieldLab/Core/Rendering/StagePainter.swift
if (( $# )); then
    # Use one replay and camera implementation. Only the painter differs.
    if [[ $# == 1 && $1 == --compare ]]; then
        base=8a7893c1448ac48a382534ade1f0f9d5722b405d
    elif [[ $# == 1 && $1 == --probes ]]; then
        base=7248ea21090d9469f99c7c9272abfee302b88da7
        driver=Tools/ProbeContention.swift
    else
        echo "usage: $0 [--compare|--probes]" >&2
        exit 64
    fi
    if ! GIT_NO_LAZY_FETCH=1 git show "$base:BoxFieldLab/Core/Rendering/StagePainter.swift" |
        sed -e 's/StagePainter/OriginalPainter/g' -e 's/StageOptions/OriginalOptions/g' > "$scratch/OriginalPainter.swift"
    then
        echo "$1 requires local Git history at $base" >&2
        exit 1
    fi
    if [[ $1 == --probes ]]; then
        # Give just this driver access to the same private primitives in both builds.
        sed 's/StagePainter/OriginalPainter/g' Tools/ProbeMarks.swift >> "$scratch/OriginalPainter.swift"
        cat "$painter" Tools/ProbeMarks.swift > "$scratch/StagePainter.swift"
        painter="$scratch/StagePainter.swift"
    fi
    set -- -D COMPARE_PREVIEW "$scratch/OriginalPainter.swift"
fi
swiftc -swift-version 6 -target "$(uname -m)-apple-macos15.0" -O -whole-module-optimization \
    -warnings-as-errors -module-cache-path "$scratch/modules" \
    BoxFieldLab/Core/Utilities/TransformMath.swift \
    BoxFieldLab/Core/Tracking/{TrackedObjectModels,TrackingStabilizer,SpatialTake,Replay,ReplayAnalysis,Simulation}.swift \
    BoxFieldLab/Core/Rendering/{MovieFrameTime,FieldGeometry}.swift "$painter" \
    "$@" "$driver" -o "$scratch/preview"
"$scratch/preview"
