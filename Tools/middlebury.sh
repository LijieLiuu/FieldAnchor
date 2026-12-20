#!/bin/bash
# Local inputs only. See Tools/Middlebury.swift for the file list and source.
set -euo pipefail
unset CDPATH
if [[ $# -ne 1 || ! -d "$1" ]]; then
    echo "Usage: bash Tools/middlebury.sh <directory containing sawtooth and venus>" >&2
    exit 64
fi
dataset=$(cd -- "$1" && pwd -P)
cd "$(dirname "$0")/.."
scratch=$(mktemp -d "${TMPDIR:-/tmp}/field-anchor-middlebury.XXXXXXXX")
trap 'rm -rf "$scratch"' EXIT
xcrun swiftc -swift-version 6 -target "$(uname -m)-apple-macos15.0" -O -whole-module-optimization \
    -module-cache-path "$scratch/modules" \
    BoxFieldLab/Core/Utilities/TransformMath.swift \
    BoxFieldLab/Core/Tracking/{TrackedObjectModels,TrackingStabilizer,SpatialTake,Replay,ReplayAnalysis,Simulation}.swift \
    BoxFieldLab/Core/Rendering/{MovieFrameTime,FieldGeometry,StagePainter,SpatialPhoto,StereoInspection}.swift \
    Tools/Middlebury.swift -o "$scratch/middlebury"
"$scratch/middlebury" "$dataset"
