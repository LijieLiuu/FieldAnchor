#!/bin/bash
# Compare the actual archived source to this checkout with identical generated data.
# With --ablation, run both implementations at both velocity correction gains.
set -euo pipefail
unset CDPATH
if [[ $# -gt 1 || ( $# -eq 1 && "${1:-}" != --ablation ) ]]; then
    echo "Usage: bash Tools/benchmark.sh [--ablation]" >&2
    exit 64
fi
cd "$(dirname "$0")/.."
base=b50b556d32c99ab485a282a5cef1a252378887d3
scratch=$(mktemp -d "${TMPDIR:-/tmp}/field-anchor-bench.XXXXXXXX")
trap 'rm -rf "$scratch"' EXIT
sources=(BoxFieldLab/Core/Utilities/TransformMath.swift BoxFieldLab/Core/Tracking/{TrackedObjectModels,TrackingStabilizer}.swift)
for source in "${sources[@]}"; do
    git show "$base:$source" > "$scratch/$(basename "$source")"
done
flags=(-swift-version 6 -O -whole-module-optimization -module-cache-path "$scratch/modules")
swiftc "${flags[@]}" -D BASELINE "$scratch"/*.swift Tools/TrackingBenchmark.swift -o "$scratch/baseline"
swiftc "${flags[@]}" "${sources[@]}" Tools/TrackingBenchmark.swift -o "$scratch/current"
echo "implementation,scenario,hz,result,units"
"$scratch/baseline" "$@"
"$scratch/current" "$@"
