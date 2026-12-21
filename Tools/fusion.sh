#!/bin/bash
# Numeric CSV files only. See BoxFieldLab/Docs/FUSION_PROTOCOL.md.
set -euo pipefail
unset CDPATH
order=false
if [[ $# == 4 && -d "$1" && "$2" == --source-order && -f "$3" && -n "$4" ]]; then
    order=true
elif ! { [[ $# == 1 && "$1" == --check ]] ||
       [[ $# -ge 1 && $# -le 2 && -d "$1" &&
          ( $# == 1 || "${2:-}" == --development || "${2:-}" == --held-out ||
            "${2:-}" == --trace || "${2:-}" == --tails || "${2:-}" == --outages ) ]]; }; then
    echo 'Usage: bash Tools/fusion.sh --check | DATA_DIR [--development | --held-out | --trace | --tails | --outages]' >&2
    echo '       bash Tools/fusion.sh DATA_DIR --source-order TRACE.csv NEW_OUTPUT_DIR' >&2
    exit 64
fi
scratch=$(mktemp -d "${TMPDIR:-/tmp}/field-anchor-fusion.XXXXXXXX")
trap 'rm -rf "$scratch"' EXIT
(
    cd "$(dirname "$0")/.."
    set --
    if "$order"; then set -- -D SOURCE_ORDER Tools/SourceOrder.swift; fi
    xcrun swiftc "$@" -swift-version 6 -warnings-as-errors -O -whole-module-optimization \
        -module-cache-path "$scratch/modules" \
        BoxFieldLab/Core/Utilities/TransformMath.swift \
        BoxFieldLab/Core/Tracking/{TrackedObjectModels,TrackingStabilizer,SpatialTake,Simulation,Replay,ReplayAnalysis}.swift \
        Tools/{BenchmarkNoise,TUMVisualInertial,GyroAttitude,PositionCovariance,InertialPosition,GyroControls,FusionBenchmark,FusionOutages}.swift \
        -o "$scratch/fusion"
)
if "$order"; then
    python3 -EBO -X utf8 "$(dirname "$0")/imu-order.py" "$1" "$3" "$4" "$scratch/fusion"
else
    "$scratch/fusion" "$@"
fi
