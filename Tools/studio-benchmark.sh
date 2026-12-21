#!/bin/bash
# Compare the same paused studio operations in two optimized macOS binaries.
set -euo pipefail
unset CDPATH
cd "$(dirname "$0")/.."
base=da1d4d5814a3bacc51153d33ada74840fe1b39b2
archive=${base:0:7}
scratch=$(mktemp -d "${TMPDIR:-/tmp}/field-anchor-studio.XXXXXXXX")
trap 'rm -rf "$scratch"' EXIT

# Freeze both source trees before compiling either one.
mkdir -p "$scratch/$archive" "$scratch/current/BoxFieldLab"
git archive "$base" -- BoxFieldLab/App BoxFieldLab/Core | tar -xf - -C "$scratch/$archive"
cp -R BoxFieldLab/{App,Core} "$scratch/current/BoxFieldLab"
cp Tools/StudioBenchmark.swift "$scratch"

build() (
    local variant="$1"
    shift
    cd "$scratch/$variant/BoxFieldLab"
    xcrun swiftc -swift-version 6 -target "$(uname -m)-apple-macos15.0" -O -whole-module-optimization \
        -module-cache-path "$scratch/modules" "$@" \
        App/{AppModel,DisplayDriver,InspectorView,RootView,StageView,StudioFiles,StudioSheetView,TransportView}.swift App/Stereo*.swift \
        Core/Tracking/{LiveDiagnostics,LiveTracking,ManualTrackingDriver,Replay,ReplayAnalysis,Simulation,SpatialTake,TrackedObjectModels,TrackingStabilizer}.swift \
        Core/Rendering/{FieldArchive,FieldGeometry,MovieFrame,MovieFrameTime,MoviePlayback,SpatialPhoto,StagePainter,TakeMovie}.swift Core/Rendering/Stereo*.swift \
        Core/Utilities/*.swift "$scratch/StudioBenchmark.swift" -o "$scratch/$variant-bench"
)
build "$archive" -D BASELINE
build current

# Compare all non-timing columns before publishing any results. Seek
# percentiles are per-jump batch averages. Reverse the second pair for order.
run_studio() {
    "$scratch/$1-bench" > "$scratch/rows"
    test -s "$scratch/rows"
    cut -d, -f1-6,9 "$scratch/rows" > "$scratch/check"
    if [[ ! -f "$scratch/reference" ]]; then
        cp "$scratch/check" "$scratch/reference"
    elif ! cmp -s "$scratch/reference" "$scratch/check"; then
        echo "Studio output differs for $1 run $2" >&2
        exit 1
    fi
    sed "s/^/$1,$2,/" "$scratch/rows" >> "$scratch/results"
}
run_studio "$archive" 1
run_studio current 1
run_studio current 2
run_studio "$archive" 2
echo "implementation,run,take,events,operation,camera,trials,batch,median_us,p95_us,checksum"
cat "$scratch/results"
