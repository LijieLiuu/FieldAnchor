#!/bin/bash
# Compare direct and cached Core Graphics draws, checking every frame byte for byte.
set -euo pipefail
unset CDPATH
cd "$(dirname "$0")/.."
scratch=$(mktemp -d "${TMPDIR:-/tmp}/field-anchor-preview.XXXXXXXX")
trap 'rm -rf "$scratch"' EXIT
swiftc -swift-version 6 -target "$(uname -m)-apple-macos15.0" -O -whole-module-optimization \
    -module-cache-path "$scratch/modules" \
    BoxFieldLab/Core/Utilities/TransformMath.swift \
    BoxFieldLab/Core/Tracking/{TrackedObjectModels,TrackingStabilizer,SpatialTake,Replay,ReplayAnalysis,Simulation}.swift \
    BoxFieldLab/Core/Rendering/{MovieFrameTime,FieldGeometry,StagePainter}.swift \
    Tools/PreviewBenchmark.swift -o "$scratch/preview"
"$scratch/preview"
