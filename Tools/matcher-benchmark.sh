#!/bin/bash
# Compare both matchers in one optimized binary with identical in-memory inputs.
set -euo pipefail
unset CDPATH
cd "$(dirname "$0")/.."
base=a960b7fb01d76411d06102b86aca7fe38f9e69cc
scratch=$(mktemp -d "${TMPDIR:-/tmp}/field-anchor-matcher.XXXXXXXX")
trap 'rm -rf "$scratch"' EXIT
if ! git cat-file -e "$base^{commit}" 2>/dev/null; then
    echo "The matcher benchmark needs commit $base in local Git history." >&2
    exit 1
fi
# Only the type name changes. Both versions share the current HEIC writer and validator.
git show "$base:BoxFieldLab/Core/Rendering/StereoInspection.swift" |
    sed 's/^struct StereoInspection:/struct ScalarStereoInspection:/' > "$scratch/ScalarStereoInspection.swift"
xcrun swiftc -swift-version 6 -target "$(uname -m)-apple-macos15.0" -O -whole-module-optimization \
    -module-cache-path "$scratch/modules" \
    BoxFieldLab/Core/Utilities/TransformMath.swift \
    BoxFieldLab/Core/Tracking/{TrackedObjectModels,TrackingStabilizer,SpatialTake,Replay,ReplayAnalysis,Simulation}.swift \
    BoxFieldLab/Core/Rendering/{MovieFrameTime,FieldGeometry,StagePainter,SpatialPhoto,StereoInspection}.swift \
    "$scratch/ScalarStereoInspection.swift" Tools/MatcherBenchmark.swift -o "$scratch/matcher"
"$scratch/matcher" "$@"
