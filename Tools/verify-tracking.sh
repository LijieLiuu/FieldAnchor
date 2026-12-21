#!/bin/bash
# Rebuild the 15 frozen tracking summaries from local files. No downloads or replay exports.
set -euo pipefail
unset CDPATH
export LC_ALL=C

if [[ $# != 3 && ( $# != 4 || ${4:-} != --trace ) ]] || [[ -z "$1" || -z "$2" || -z "$3" ]]; then
    echo 'Usage: bash Tools/verify-tracking.sh FR1_DIR TUM_VI_DIR NEW_OUTPUT_DIR [--trace]' >&2
    exit 64
fi
fr1=$1
vi=$2
out=$3
[[ $fr1 == /* ]] || fr1=$PWD/$fr1
[[ $vi == /* ]] || vi=$PWD/$vi
[[ $out == /* ]] || out=$PWD/$out
if [[ -e "$out" || -L "$out" ]]; then
    echo "Choose a new output directory. Already exists: $out" >&2
    exit 64
fi
# Check all 18 files before compiling. Both Swift loaders also verify their SHA-256 digests.
for file in "$fr1"/fr1_{xyz,rpy,desk,desk2,360,plant}.txt "$vi"/dataset-room{1..6}_512_16{,_gt}.csv; do
    if [[ ! -f "$file" || ! -r "$file" || ! -s "$file" ]]; then
        echo "Missing, empty or unreadable tracking input: $file" >&2
        exit 66
    fi
done

cd "$(dirname "$0")/.."
mkdir -m 700 "$out"
scratch=$(mktemp -d "$out/.build.XXXXXXXX")
trap 'rm -rf "$scratch"' EXIT
export TMPDIR="$scratch"

echo '[1/4] TUM RGB-D Freiburg 1' >&2
bash Tools/mocap.sh "$fr1" --adaptive > "$scratch/all.csv"
awk -F, 'NR == 1 || $6 !~ /Adaptive$/' "$scratch/all.csv" > "$out/mocap.csv"
awk -F, 'NR == 1 || $6 ~ /Adaptive$/' "$scratch/all.csv" > "$out/adaptive-mocap.csv"

# motion-stress.sh and fusion.sh compile on each invocation. Build each runner once here.
compile=(xcrun swiftc -swift-version 6 -O -whole-module-optimization -module-cache-path "$scratch/modules"
    BoxFieldLab/Core/Utilities/TransformMath.swift
    BoxFieldLab/Core/Tracking/{TrackedObjectModels,TrackingStabilizer,SpatialTake,Simulation}.swift)

echo '[2/4] Synthetic motion, attachments and returns' >&2
"${compile[@]}" Tools/{BenchmarkNoise,MotionStress}.swift -o "$scratch/stress"
"$scratch/stress" --returns > "$out/turn-returns.csv"
"$scratch/stress" 274001 --rotation-gaps > "$out/adaptive-recovery.csv"
"$scratch/stress" 29 --sparse > "$out/sparse.csv"
"$scratch/stress" 29 --sparse --attachment > "$out/attachment-sparse.csv"

# Keep a single header. Only the five tilt motions have a published rotation ablation.
sweep() {
    local motions=$1
    shift
    for seed in 71 517 9041 20021 34019 74131; do
        "$scratch/stress" "$seed" "$@" || exit 1
    done | awk -F, -v motions="$motions" 'NR == 1 || ($1 != "motion" && $1 ~ motions)'
}
sweep '.' > "$out/dense.csv"
sweep '.' --attachment > "$out/attachment-dense.csv"
for model in turns adaptive; do
    sweep '^tilt' "--$model" > "$out/$model-dense.csv"
    sweep '^tilt' "--$model" --attachment > "$out/$model-attachment.csv"
done

echo '[3/4] TUM VI rooms 1–6, tails and outages' >&2
"${compile[@]}" -warnings-as-errors BoxFieldLab/Core/Tracking/{Replay,ReplayAnalysis}.swift \
    Tools/{BenchmarkNoise,TUMVisualInertial,GyroAttitude,PositionCovariance,InertialPosition,GyroControls,FusionBenchmark,FusionOutages}.swift \
    -o "$scratch/fusion"
"$scratch/fusion" "$vi" > "$out/fusion.csv"
"$scratch/fusion" "$vi" --tails > "$out/fusion-tails.csv"
"$scratch/fusion" "$vi" --outages > "$out/fusion-outages.csv"

echo "[4/4] Comparing exact saved fields in $out" >&2
python3 -EBO -X utf8 Tools/audit-results.py --compare-tracking "$out"
if [[ ${4:-} == --trace ]]; then
    echo "Replaying nominal inputs with only the samples delivered so far" >&2
    "$scratch/fusion" "$vi" --trace > "$scratch/trace.csv"
    python3 -EBO -X utf8 Tools/audit-fusion-trace.py "$scratch/trace.csv" --source "$vi"
    mv "$scratch/trace.csv" "$out/trace.csv"
fi
