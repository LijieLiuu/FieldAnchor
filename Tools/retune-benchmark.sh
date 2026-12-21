#!/bin/bash
# Benchmark the actual synchronous reference and queued UI paths in one binary.
set -euo pipefail
unset CDPATH
cd "$(dirname "$0")/../BoxFieldLab"
scratch=$(mktemp -d "${TMPDIR:-/tmp}/field-anchor-retune.XXXXXXXX")
trap 'rm -rf "$scratch"' EXIT
xcrun swiftc -swift-version 6 -target "$(uname -m)-apple-macos15.0" -O -whole-module-optimization \
    -warnings-as-errors -module-cache-path "$scratch/modules" -D RETUNE_BENCHMARK \
    App/{AppModel,DisplayDriver,InspectorView,RootView,StageView,StudioFiles,StudioSheetView,TransportView}.swift \
    App/Stereo*.swift \
    Core/Tracking/{LiveDiagnostics,LiveTracking,ManualTrackingDriver,Replay,ReplayAnalysis,Simulation,SpatialTake,TrackedObjectModels,TrackingStabilizer}.swift \
    Core/Rendering/{FieldArchive,FieldGeometry,MovieFrame,MovieFrameTime,MoviePlayback,SpatialPhoto,StagePainter,TakeMovie}.swift \
    Core/Rendering/Stereo*.swift Core/Utilities/*.swift \
    ../Tools/{StudioBenchmark,RetuneBenchmark}.swift -o "$scratch/benchmark"
"$scratch/benchmark"
