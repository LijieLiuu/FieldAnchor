#!/bin/bash
# Compare the actual archived source to this checkout with identical generated data.
set -euo pipefail
cd "$(dirname "$0")/.."
base=b50b556d32c99ab485a282a5cef1a252378887d3
scratch=$(mktemp -d "$TMPDIR/field-anchor-bench.XXXXXXXX")
trap 'rm -rf "$scratch"' EXIT
sources=(BoxFieldLab/Core/Utilities/TransformMath.swift BoxFieldLab/Core/Tracking/{TrackedObjectModels,TrackingStabilizer}.swift)
for source in "${sources[@]}"; do
    git show "$base:$source" > "$scratch/$(basename "$source")"
done
swiftc -O -whole-module-optimization -D BASELINE "$scratch"/*.swift Tools/TrackingBenchmark.swift -o "$scratch/baseline"
swiftc -O -whole-module-optimization "${sources[@]}" Tools/TrackingBenchmark.swift -o "$scratch/current"
echo "implementation,scenario,hz,result,units"
"$scratch/baseline"
"$scratch/current"
