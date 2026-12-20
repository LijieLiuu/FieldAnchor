#!/bin/bash
# Paired, deterministic sensor and delivery perturbations. No external dependencies.
set -euo pipefail
cd "$(dirname "$0")/.."
scratch=$(mktemp -d "${TMPDIR:-/tmp}/field-anchor-stress.XXXXXXXX")
trap 'rm -rf "$scratch"' EXIT
swiftc -swift-version 6 -O -whole-module-optimization \
    -module-cache-path "$scratch/modules" \
    BoxFieldLab/Core/Utilities/TransformMath.swift \
    BoxFieldLab/Core/Tracking/{TrackedObjectModels,TrackingStabilizer,SpatialTake,Simulation}.swift \
    Tools/MotionStress.swift -o "$scratch/stress"
"$scratch/stress" "$@"
