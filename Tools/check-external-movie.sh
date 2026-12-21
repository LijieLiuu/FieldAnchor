#!/bin/bash
# Compare direct, indexed and uninterrupted stereo decode without writing pixels.
set -euo pipefail
unset CDPATH
if [[ $# -ne 1 ]]; then
    echo 'Usage: bash Tools/check-external-movie.sh /path/to/spatial.mov' >&2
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
"$scratch/check" "$movie"
