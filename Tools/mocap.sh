#!/bin/bash
# Local TUM RGB-D ground truth only. See TUMTrajectory.swift for the expected filenames.
set -euo pipefail
unset CDPATH
paths=$#
if [[ $# -gt 0 && "${!#}" == "--adaptive" ]]; then paths=$((paths - 1)); fi
if [[ $paths -lt 1 || $paths -gt 2 || ! -d "$1" || ( $paths -eq 2 && "$2" == --* ) ]]; then
    echo "Usage: bash Tools/mocap.sh <pose directory> [new output directory] [--adaptive]" >&2
    exit 64
fi
if [[ $paths -eq 2 && ( -z "$2" || -e "$2" || -L "$2" ) ]]; then
    echo "Choose a new output directory." >&2
    exit 64
fi
scratch=$(mktemp -d "${TMPDIR:-/tmp}/field-anchor-mocap.XXXXXXXX")
trap 'rm -rf "$scratch"' EXIT
# Build in a subshell so both input and output stay relative to the caller.
(
    cd "$(dirname "$0")/.."
    xcrun swiftc -swift-version 6 -O -whole-module-optimization \
        -module-cache-path "$scratch/modules" \
        BoxFieldLab/Core/Utilities/TransformMath.swift \
        BoxFieldLab/Core/Tracking/{TrackedObjectModels,TrackingStabilizer,SpatialTake,Simulation,Replay,ReplayAnalysis}.swift \
        Tools/{BenchmarkNoise,TUMTrajectory,MotionBenchmark}.swift -o "$scratch/mocap"
)
"$scratch/mocap" "$@"
