#!/bin/bash
# Check replay timing, then report five fresh optimized macOS processes as CSV.
set -euo pipefail
unset CDPATH
cd "$(dirname "$0")/.."
scratch=$(mktemp -d "${TMPDIR:-/tmp}/field-anchor-pose.XXXXXXXX")
trap 'rm -rf "$scratch"' EXIT
xcrun swiftc -swift-version 6 -target "$(uname -m)-apple-macos15.0" -O -whole-module-optimization \
    -warnings-as-errors -module-cache-path "$scratch/modules" \
    BoxFieldLab/Core/Utilities/TransformMath.swift \
    BoxFieldLab/Core/Tracking/{TrackedObjectModels,TrackingStabilizer,SpatialTake,Simulation,Replay,ReplayAnalysis}.swift \
    BoxFieldLab/App/PoseTimeline.swift Tools/PoseTimingCheck.swift -o "$scratch/check"

# Withhold the report until all checks pass. Only the first four fields are timings.
for run in {1..5}; do
    csv=$("$scratch/check")
    row=${csv#*$'\n'}
    stable=${row#*,*,*,*,}
    header=${csv%%$'\n'*}
    if [[ -z "$header" || "$row" == "$csv" || "$row" == *$'\n'* || "$stable" == "$row" || -z "$stable" ]]; then
        echo "Malformed CSV in process $run." >&2
        exit 1
    fi
    if [[ $run -eq 1 ]]; then
        expected="$header,$stable"
        printf 'process,%s\n' "$header" > "$scratch/report.csv"
    elif [[ "$header,$stable" != "$expected" ]]; then
        echo "Non-timing results changed in process $run." >&2
        exit 1
    fi
    printf '%d,%s\n' "$run" "$row" >> "$scratch/report.csv"
done
cat "$scratch/report.csv"
