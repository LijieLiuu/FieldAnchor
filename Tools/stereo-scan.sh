#!/bin/bash
# Compare stereo scans or check authored single-view frame timing.
set -euo pipefail
unset CDPATH
usage() {
    echo 'Usage: bash Tools/stereo-scan.sh movie.mov [--scan-only | --workers] [rounds] or movie.mov (--rows | --frame-timing | --frame-requests | --frame-sync | --motion-inputs)' >&2
    exit 64
}
(( $# >= 1 )) && [[ "$1" != --frame-timing && "$1" != --frame-requests && "$1" != --frame-sync && "$1" != --motion-inputs ]] || usage
movie=$1
shift
[[ "$movie" = /* ]] || movie="$PWD/$movie"
mode=compare
report=
driver=Tools/StereoScanBenchmark.swift
case "${1:-}" in
    --frame-timing|--frame-requests|--frame-sync|--motion-inputs)
        (( $# == 1 )) || usage
        if [[ ! -f "$movie" || ! -r "$movie" || ! -s "$movie" ]]; then
            echo 'Choose a readable, nonempty FieldAnchor movie.' >&2
            exit 66
        fi
        mode=timing; report=$1; driver=Tools/FrameTimingStudy.swift; shift ;;
    --rows) mode=rows; shift; (( $# == 0 )) || usage ;;
    --scan-only) mode=scan; shift ;;
    --workers) mode=workers; shift ;;
esac
rounds=${1:-1}
(( $# <= 1 )) && [[ "$rounds" =~ ^([1-9]|1[0-9]|20)$ ]] || usage
cd "$(dirname "$0")/.."
scratch=$(mktemp -d "${TMPDIR:-/tmp}/field-anchor-scan.XXXXXXXX")
trap 'rm -rf "$scratch"' EXIT
# The default comparison alone needs the archived per-image decoder.
flags=(-O -whole-module-optimization)
if [[ "$mode" == compare ]]; then
    base=50f5f4ebb67b6eec8640cadd3f9c4121db67f4dd
    git show "$base:BoxFieldLab/Core/Rendering/MovieFrame.swift" |
        sed 's/^struct StereoMovieFrame:/struct ArchivedStereoMovieFrame:/' > "$scratch/Archived.swift"
    flags+=(-D COMPARE "$scratch/Archived.swift")
elif [[ "$report" == --motion-inputs ]]; then
    flags+=(-D MOTION_INPUTS BoxFieldLab/Core/Rendering/AuthoredInterval.swift)
fi
xcrun swiftc -swift-version 6 -target "$(uname -m)-apple-macos15.0" "${flags[@]}" \
    -module-cache-path "$scratch/modules" \
    BoxFieldLab/Core/Utilities/{TransformMath,FieldTrace}.swift \
    BoxFieldLab/Core/Tracking/{TrackedObjectModels,TrackingStabilizer,SpatialTake,Replay,ReplayAnalysis,Simulation}.swift \
    BoxFieldLab/Core/Rendering/{MovieFrameTime,MoviePlayback,MovieFrame,FieldGeometry,StagePainter,TakeMovie,SpatialPhoto,StereoInspection}.swift \
    "$driver" -o "$scratch/measure"
if [[ "$report" == --motion-inputs ]]; then
    # Keep stdout empty until every run and the independent decode agree.
    for run in {1..7}; do
        "$scratch/measure" "$movie" "$run" "$scratch/hashes" >> "$scratch/results"
        if (( run < 7 )); then sleep 0.35; fi
    done
    echo 'run,step,phase,index,cursor_us,width_px,height_px,pair_bytes,peak_rss_bytes,open_ms,open_and_first_ms,read_ms,prediction_dx_mm,event_dx_mm,net_dx_mm'
    cat "$scratch/results"
    exit 0
fi
if [[ "$mode" == timing ]]; then
    "$scratch/measure" "$movie" "$report"
    exit 0
fi
run_trial() {
    "$scratch/measure" "$movie" "$1" "$2" "$3" "$scratch/rows" >> "$scratch/results"
    if [[ ! -e "$scratch/reference" ]]; then
        cp "$scratch/rows" "$scratch/reference"
    elif ! cmp -s "$scratch/reference" "$scratch/rows"; then
        echo "Frame summaries differ in $1 trial $2" >&2
        diff -u "$scratch/reference" "$scratch/rows" >&2 || true
        exit 1
    fi
}
case "$mode" in
    compare) methods=(isolated serial scan) ;;
    workers) methods=(serial two scan) ;;
    *) methods=(scan) ;;
esac
# Rotate process order for repeated measurements.
for ((i=1; i<=rounds; i++)); do
    for ((j=0; j<${#methods[@]}; j++)); do
        index=$(( (i + j - 1) % ${#methods[@]} ))
        run_trial "${methods[$index]}" "$i" "$((j + 1))"
    done
done
if [[ "$mode" == rows ]]; then
    cat "$scratch/reference"
else
    echo 'method,trial,order,workers,width_px,duration_ticks_60000,events,pairs,elapsed_ms,ms_per_pair,peak_rss_bytes,summary_bytes,attempted,matched,depth_labels'
    cat "$scratch/results"
fi
