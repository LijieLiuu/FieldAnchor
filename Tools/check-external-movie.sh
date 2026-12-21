#!/bin/bash
# Compare direct and indexed reads with uninterrupted stereo decode.
# --timing alternates two-eye matching with single-picture conversion at the same PTS.
# --base compares untagged picture reads, with optional eye comparisons on stereo-capable systems.
# --apple-edits requires the MV-HEVC fixture from Apple's custom compositor sample.
# Its 135 temporary passthrough edits are removed after inspection.
set -euo pipefail
unset CDPATH
mode=""
if [[ "${1:-}" == "--apple-edits" || "${1:-}" == "--base" || "${1:-}" == "--timing" ]]; then
    mode=$1
    shift
fi
if [[ $# -ne 1 || "${1:-}" == --* ]]; then
    echo 'Usage: bash Tools/check-external-movie.sh [--apple-edits | --base | --timing] /path/to/spatial.mov' >&2
    exit 64
fi
movie=$1
[[ "$movie" = /* ]] || movie="$PWD/$movie"
cd "$(dirname "$0")/.."
scratch=$(mktemp -d "${TMPDIR:-/tmp}/field-anchor-check.XXXXXXXX")
trap 'rm -rf "$scratch"' EXIT
xcrun swiftc -swift-version 6 -target "$(uname -m)-apple-macos15.0" \
    -O -whole-module-optimization -warnings-as-errors -module-cache-path "$scratch/modules" \
    BoxFieldLab/Core/Utilities/{TransformMath,FieldTrace}.swift \
    BoxFieldLab/Core/Tracking/{TrackedObjectModels,TrackingStabilizer,SpatialTake,Replay,ReplayAnalysis,Simulation}.swift \
    BoxFieldLab/Core/Rendering/{MovieFrameTime,MoviePlayback,MovieFrame,FieldGeometry,StagePainter,TakeMovie,SpatialPhoto,StereoInspection,StereoExternalMovie}.swift \
    Tools/CheckExternalMovie.swift -o "$scratch/check"
if [[ -n "$mode" ]]; then
    TMPDIR="$scratch" "$scratch/check" "$mode" "$movie"
else
    "$scratch/check" "$movie"
fi
