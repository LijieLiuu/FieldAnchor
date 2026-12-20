#!/bin/bash
# CPU-only entity updates on a Metal-capable Mac. No scene or camera required.
set -euo pipefail
unset CDPATH
cd "$(dirname "$0")/.."
base=b50b556d32c99ab485a282a5cef1a252378887d3
scratch=$(mktemp -d "${TMPDIR:-/tmp}/field-anchor-renderer.XXXXXXXX")
trap 'rm -rf "$scratch"' EXIT

# Compile the archived renderer in the same process. Only rename the class
# to avoid a name collision. Both renderers share the same input state types.
git show "$base:BoxFieldLab/Core/Rendering/FieldRenderer.swift" |
    sed 's/final class FieldRenderer/final class ArchivedFieldRenderer/' > "$scratch/Archived.swift"

# A command-line executable resolves Bundle.main resources beside its binary.
ln -s "$PWD/BoxFieldLab/Resources/EffectAssets" "$scratch/EffectAssets"
xcrun swiftc -swift-version 6 -target "$(uname -m)-apple-macos15.0" -O -whole-module-optimization \
    -module-cache-path "$scratch/modules" \
    BoxFieldLab/Core/Utilities/{TransformMath,FieldTrace}.swift \
    BoxFieldLab/Core/Tracking/{TrackedObjectModels,TrackingStabilizer,SpatialTake,Replay,ReplayAnalysis,Simulation}.swift \
    BoxFieldLab/Core/Rendering/{MovieFrameTime,FieldGeometry,StagePainter,FieldRenderer,ReferenceOcclusion}.swift \
    "$scratch/Archived.swift" Tools/RendererBenchmark.swift -o "$scratch/compare"
"$scratch/compare"
