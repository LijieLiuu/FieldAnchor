#!/bin/bash
# Local inputs only. See BoxFieldLab/Docs/PHASE_VALIDATION.md for the file list and source.
set -euo pipefail
unset CDPATH
mode=${2:---full}
if [[ $# -lt 1 || $# -gt 2 || ! -d "$1" || ( "$mode" != --quick && "$mode" != --full && "$mode" != --photometric ) ]]; then
    echo "Usage: bash Tools/phase-challenge.sh <data directory> [--quick|--full|--photometric]" >&2
    exit 64
fi
dataset=$(cd -- "$1" && pwd -P)
cd "$(dirname "$0")/.."
scratch=$(mktemp -d "${TMPDIR:-/tmp}/field-anchor-phase.XXXXXXXX")
trap 'rm -rf "$scratch"' EXIT
xcrun swiftc -swift-version 6 -target "$(uname -m)-apple-macos15.0" -warnings-as-errors -O -whole-module-optimization \
    -module-cache-path "$scratch/modules" \
    BoxFieldLab/Core/Utilities/TransformMath.swift \
    BoxFieldLab/Core/Tracking/{TrackedObjectModels,TrackingStabilizer,SpatialTake,Replay,ReplayAnalysis,Simulation}.swift \
    BoxFieldLab/Core/Rendering/{MovieFrameTime,FieldGeometry,StagePainter,SpatialPhoto,StereoInspection}.swift \
    Tools/{StereoPhase,PhaseChallenge,StereoPhotometric}.swift -o "$scratch/phase"
"$scratch/phase" "$dataset" "$mode"
