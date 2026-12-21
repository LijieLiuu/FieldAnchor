#!/bin/bash
# Use precisely the original production estimator as the base of a temporary experiment.
# Takes local, unmodified TUM RGB-D poses. See ROTATION_RETURNS.md for names and hashes.
set -euo pipefail
unset CDPATH GAP_POLICY
if [[ $# -ne 3 || ! -d "$1" || ! -d "$2" || -z "$3" || -L "$3" || -e "$3" ]]; then
    echo "Usage: bash Tools/rotation-return.sh <FR1 poses> <FR2+3 poses> <new output folder>" >&2
    exit 64
fi
root=$(cd "$(dirname "$0")/.." && pwd)
expected="$root/BoxFieldLab/Docs/Measurements"
scratch=$(mktemp -d "${TMPDIR:-/tmp}/field-anchor-rotation.XXXXXXXX")
trap 'rm -rf "$scratch"' EXIT
(
    cd "$root"
    tracking=BoxFieldLab/Core/Tracking
    base="$tracking/TrackingStabilizer.swift"
    trial="$scratch/TrackingStabilizer.swift"
    verify() {
        if [[ "$(shasum -a 256 "$1" | cut -d' ' -f1)" != "$2" ]]; then
            echo "The estimator changed. Use the revision documented in ROTATION_RETURNS.md." >&2
            exit 1
        fi
    }
    verify "$base" 087b2286d822262a778d863331e5ec6dbd030cf9129744945477770665f60f59
    patch -s -F 0 -o "$trial" "$base" < Tools/rotation-return.patch
    verify "$trial" 1bf79cea97fd0bf12962616cafd37b4676b16df595bae7a6a535c3a466376d1e
    build=(xcrun swiftc -swift-version 6 -O -whole-module-optimization -warnings-as-errors
        -module-cache-path "$scratch/modules" BoxFieldLab/Core/Utilities/TransformMath.swift
        "$tracking"/{TrackedObjectModels,SpatialTake,Simulation}.swift "$trial" Tools/BenchmarkNoise.swift)
    "${build[@]}" Tools/MotionStress.swift -o "$scratch/stress"
    build+=("$tracking"/{Replay,ReplayAnalysis}.swift Tools/TUMTrajectory.swift)
    "${build[@]}" Tools/MotionBenchmark.swift -o "$scratch/mocap"
    "${build[@]}" Tools/RotationReturn.swift -o "$scratch/return"
)
results="$scratch/results"
mkdir "$results"
echo 'policy,timeUs,latestSourceUs,latestEventUs,decision,angleDegrees,pointMM' > "$results/plant.csv"
for policy in original capped skipped reset memory supported; do
    echo "Running development controls for $policy" >&2
    motion="$results/mocap-$policy.csv"
    stress="$results/stress-$policy.csv"
    if [[ "$policy" == original ]]; then
        "$scratch/mocap" "$1" "$scratch/demos" --adaptive > "$motion"
    else
        GAP_POLICY="$policy" "$scratch/mocap" "$1" --adaptive > "$motion"
    fi
    GAP_POLICY="$policy" "$scratch/return" --plant "$scratch/demos/TUM-fr1-plant-lag4.json" >> "$results/plant.csv"
    GAP_POLICY="$policy" "$scratch/stress" 274001 --rotation-gaps > "$stress"
    if [[ "$policy" == original ]]; then
        awk -F, 'NR == 1 || $6 ~ /Adaptive$/' "$motion" | cmp - "$expected/adaptive-mocap.csv"
        cmp "$stress" "$expected/adaptive-recovery.csv"
        awk -F, 'NR == 1 || $4 !~ /Adaptive$/' "$stress" > "$scratch/controls.csv"
    fi
    awk -F, 'NR == 1 || $6 !~ /Adaptive$/' "$motion" | cmp - "$expected/mocap.csv"
    awk -F, 'NR == 1 || $4 !~ /Adaptive$/' "$stress" | cmp - "$scratch/controls.csv"
done
"$scratch/return" --synthetic > "$results/turns.csv"
"$scratch/return" --challenge > "$results/challenge.csv"
for rule in first last; do
    echo "Running the fresh recordings with $rule at duplicate timestamps" >&2
    "$scratch/return" "$2" "$rule" > "$results/$rule.csv"
done
mkdir -- "$3"
cp "$results/"*.csv "$3/"
