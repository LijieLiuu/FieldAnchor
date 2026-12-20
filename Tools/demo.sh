#!/bin/bash
set -euo pipefail
unset CDPATH
root=$(cd "$(dirname "$0")/.." && pwd)
scratch=$(mktemp -d "${TMPDIR:-/tmp}/field-anchor-demo.XXXXXXXX")
trap 'rm -rf "$scratch"' EXIT
core="$root/BoxFieldLab/Core"
xcrun swiftc -swift-version 6 -O -whole-module-optimization \
    -module-cache-path "$scratch/modules" \
    "$core/Utilities/TransformMath.swift" \
    "$core/Tracking/"{TrackedObjectModels,TrackingStabilizer,SpatialTake,Replay,ReplayAnalysis,Simulation}.swift \
    "$core/Rendering/"{MovieFrameTime,FieldGeometry,StagePainter,TakeMovie,SpatialPhoto,StereoInspection,FieldArchive}.swift \
    "$root/Tools/MakeDemo.swift" -o "$scratch/make-demo"
"$scratch/make-demo" "$@"
