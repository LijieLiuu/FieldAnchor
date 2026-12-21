#!/bin/bash
# One row per built-in take and optional Freiburg 1 lag4 phone replay.
set -euo pipefail
unset CDPATH
if [[ $# -gt 1 || ( $# -eq 1 && ! -d "$1" ) ]]; then
    echo "Usage: bash Tools/frame-motion-check.sh [mocap.sh export directory]" >&2
    exit 64
fi
scratch=$(mktemp -d "${TMPDIR:-/tmp}/field-anchor-frame-motion.XXXXXXXX")
trap 'rm -rf "$scratch"' EXIT
(
    cd "$(dirname "$0")/.."
    xcrun swiftc -swift-version 6 -target "$(uname -m)-apple-macos15.0" -O -whole-module-optimization \
        -warnings-as-errors -module-cache-path "$scratch/modules" \
        BoxFieldLab/Core/Utilities/TransformMath.swift \
        BoxFieldLab/Core/Tracking/{TrackedObjectModels,TrackingStabilizer,SpatialTake,Simulation,Replay,ReplayAnalysis}.swift \
        BoxFieldLab/Core/Rendering/MovieFrameTime.swift Tools/FrameMotionCheck.swift -o "$scratch/check"
)
"$scratch/check" "$@"
