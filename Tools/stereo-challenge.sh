#!/bin/bash
# Render deterministic transients into private test media and report the
# production scanner's actual output. Never present these pairs in a headset.
set -euo pipefail
unset CDPATH
case "$*" in
    ""|--full) ;;
    *) echo 'Usage: bash Tools/stereo-challenge.sh [--full]' >&2; exit 64 ;;
esac
cd "$(dirname "$0")/.."
scratch=$(mktemp -d "${TMPDIR:-/tmp}/field-anchor-challenge.XXXXXXXX")
trap 'rm -rf "$scratch"' EXIT
xcrun swiftc -swift-version 6 -O -whole-module-optimization \
    -module-cache-path "$scratch/modules" \
    BoxFieldLab/Core/Utilities/{TransformMath,FieldTrace}.swift \
    BoxFieldLab/Core/Tracking/{TrackedObjectModels,TrackingStabilizer,SpatialTake,Replay,ReplayAnalysis,Simulation}.swift \
    BoxFieldLab/Core/Rendering/{MovieFrame,MoviePlayback,MovieFrameTime,FieldGeometry,StagePainter,TakeMovie,SpatialPhoto,StereoInspection,StereoTimeline}.swift \
    Tools/StereoChallenge.swift -o "$scratch/challenge"
"$scratch/challenge" "$scratch" "$@"
