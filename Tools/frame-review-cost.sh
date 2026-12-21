#!/bin/bash
# Separate processes and a balanced order keep the four high-water marks independent.
set -euo pipefail
unset CDPATH
if (( $# != 0 )); then
    echo 'Usage: bash Tools/frame-review-cost.sh > result.csv (macOS 26+, Xcode, stereo MV-HEVC and HEIC)' >&2
    exit 64
fi
cd "$(dirname "$0")/.."
scratch=$(mktemp -d "${TMPDIR:-/tmp}/field-anchor-review.XXXXXXXX")
trap 'rm -rf "$scratch"' EXIT
xcrun swiftc -swift-version 6 -target "$(uname -m)-apple-macos26.0" \
    -O -whole-module-optimization -warnings-as-errors -module-cache-path "$scratch/modules" \
    BoxFieldLab/Core/Utilities/{TransformMath,FieldTrace}.swift \
    BoxFieldLab/Core/Tracking/{TrackedObjectModels,TrackingStabilizer,SpatialTake,Replay,ReplayAnalysis,Simulation}.swift \
    BoxFieldLab/Core/Rendering/{MovieFrameTime,MoviePlayback,MovieFrame,FieldGeometry,StagePainter,TakeMovie,SpatialPhoto,StereoInspection,StereoExternalMovie,StereoStill}.swift \
    Tools/FrameReviewCost.swift -o "$scratch/review"
cd "$scratch"
export TMPDIR="$scratch"
for width in 1280 1920; do
    ./review prepare "$width"
done
policies=(ordinary-scalar ordinary-simd resolved-scalar resolved-simd)
# Each policy occupies each position once and follows every other policy once.
order=(0 1 3 2)
for ((round=0; round<4; round++)); do
    widths=(1280 1920)
    if (( round % 2 )); then widths=(1920 1280); fi
    for width in "${widths[@]}"; do
        for ((slot=0; slot<4; slot++)); do
            method=${policies[(order[slot]+round)%4]}
            ./review "$method" "$width" "$((round+1))" "$((slot+1))" >> results
        done
    done
done
# The fixture and every metric must also agree across the independent processes.
awk -F, '{
    id = $1
    values = $5
    for (i = 14; i <= NF; i++) values = values "," $i
    if (NF != 22 || (id in seen && seen[id] != values)) exit 1
    seen[id] = values
} END { if (NR != 32) exit 1 }' results
echo 'width_px,round,position,policy,heic_bytes,samples,before_peak_rss_bytes,peak_rss_bytes,analysis_ms,left_ms,right_ms,through_left_ms,through_both_ms,matches,left_rms,left_peak,left_x,left_y,right_rms,right_peak,right_x,right_y'
cat results
