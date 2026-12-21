#!/bin/bash
# Local RealityKit probe. Only the numeric CSV leaves this scratch directory.
set -euo pipefail
unset CDPATH
cd "$(dirname "$0")/.."
scratch=$(mktemp -d "${TMPDIR:-/tmp}/field-anchor-mask.XXXXXXXX")
trap 'rm -rf "$scratch"' EXIT
xcrun swiftc -swift-version 6 -warnings-as-errors -target "$(uname -m)-apple-macos15.0" -O \
    -whole-module-optimization -module-cache-path "$scratch/modules" \
    BoxFieldLab/Core/Utilities/{TransformMath,FieldTrace}.swift \
    BoxFieldLab/Core/Tracking/{TrackedObjectModels,TrackingStabilizer,SpatialTake,Replay,ReplayAnalysis,Simulation}.swift \
    BoxFieldLab/Core/Rendering/ReferenceOcclusion.swift Tools/OcclusionBenchmark.swift -o "$scratch/probe"

for name in Box Phone Keyboard; do
    folder="$scratch/$name"
    mkdir "$folder"
    /usr/bin/unzip -qq "BoxFieldLab/Resources/ReferenceObjects/$name.referenceObject" \
        object.usdz objectMetadata.json -d "$folder"
    kind=$(printf '%s' "$name" | tr '[:upper:]' '[:lower:]')
    for policy in discard reuse; do
        "$scratch/probe" "$folder" "$kind" "$policy"
    done
done
