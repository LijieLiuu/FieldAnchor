#!/bin/bash
# Produce a CSV of decoded HEIC fidelity, stereo matches and calibration checks.
set -euo pipefail
unset CDPATH
cd "$(dirname "$0")/.."
scratch=$(mktemp -d "${TMPDIR:-/tmp}/field-anchor-stereo.XXXXXXXX")
trap 'rm -rf "$scratch"' EXIT
xcrun swiftc -swift-version 6 -target "$(uname -m)-apple-macos15.0" -O -whole-module-optimization \
    -module-cache-path "$scratch/modules" \
    BoxFieldLab/Core/Utilities/TransformMath.swift \
    BoxFieldLab/Core/Tracking/{TrackedObjectModels,TrackingStabilizer,SpatialTake,Replay,ReplayAnalysis,Simulation}.swift \
    BoxFieldLab/Core/Rendering/{MovieFrameTime,FieldGeometry,StagePainter,TakeMovie,SpatialPhoto,StereoInspection}.swift \
    Tools/{StereoBenchmark,StereoTruth,StereoPhotometric}.swift -o "$scratch/stereo"
"$scratch/stereo" "$@"
