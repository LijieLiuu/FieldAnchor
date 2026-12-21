#!/bin/bash
# Numeric CSV files only. See BoxFieldLab/Docs/FUSION_PROTOCOL.md.
set -euo pipefail
unset CDPATH
if ! { [[ $# == 1 && "$1" == --check ]] ||
       [[ $# -ge 1 && $# -le 2 && -d "$1" &&
          ( $# == 1 || "${2:-}" == --development || "${2:-}" == --held-out ||
            "${2:-}" == --tails || "${2:-}" == --outages ) ]]; }; then
    echo 'Usage: bash Tools/fusion.sh --check | DATA_DIR [--development | --held-out | --tails | --outages]' >&2
    exit 64
fi
scratch=$(mktemp -d "${TMPDIR:-/tmp}/field-anchor-fusion.XXXXXXXX")
trap 'rm -rf "$scratch"' EXIT
(
    cd "$(dirname "$0")/.."
    xcrun swiftc -swift-version 6 -warnings-as-errors -O -whole-module-optimization \
        -module-cache-path "$scratch/modules" \
        BoxFieldLab/Core/Utilities/TransformMath.swift \
        BoxFieldLab/Core/Tracking/{TrackedObjectModels,TrackingStabilizer,SpatialTake,Simulation,Replay,ReplayAnalysis}.swift \
        Tools/{BenchmarkNoise,TUMVisualInertial,GyroAttitude,PositionCovariance,InertialPosition,GyroControls,FusionBenchmark,FusionOutages}.swift \
        -o "$scratch/fusion"
)
"$scratch/fusion" "$@"
