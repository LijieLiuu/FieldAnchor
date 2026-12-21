#!/bin/bash
# Re-encode selected tagged movie pairs in memory. No pictures or source paths in the CSV.
set -euo pipefail
unset CDPATH
usage() {
    cat <<'EOF'
Usage: bash Tools/frame-photo-benchmark.sh [--all] [--quality 0.8|0.95|1|sweep] FILE.mov
Requires macOS 26+, Xcode and stereo MV-HEVC decode and HEIC encode support.
Default: up to nine evenly spaced indices including both endpoints at quality 0.95.
--all selects every pair. The sweep rotates all three quality settings at each index.
Redirect stdout to a new CSV and check the exit code. A failed run may be incomplete.
Each row compares the reopened HEIC to the selected source pair, swapped eyes and
an adjacent source pair. MSE and signed bias (reopened minus movie) use sRGB
8-bit luma codes weighted by BT.709 coefficients. Higher PSNR is better. Zero MSE
leaves dB blank. Results label the lower pooled MSE as selected, control or tie.
Identical matches share all four pixel coordinates. Reopen time includes matching.
EOF
}
mode=sample
quality=0.95
while [[ $# -gt 0 ]]; do
    case "$1" in
        -h|--help) usage; exit 0 ;;
        --all) mode=all; shift ;;
        --quality)
            case "${2:-}" in
                0.8|0.95|1|sweep) quality=$2; shift 2 ;;
                *) usage >&2; exit 64 ;;
            esac ;;
        -*) usage >&2; exit 64 ;;
        *) break ;;
    esac
done
[[ $# -eq 1 && -f "$1" ]] || { usage >&2; exit 64; }
movie=$1
[[ "$movie" = /* ]] || movie="$PWD/$movie"
cd "$(dirname "$0")/.."
scratch=$(mktemp -d "${TMPDIR:-/tmp}/field-anchor-photo.XXXXXXXX")
trap 'rm -rf "$scratch"' EXIT
xcrun swiftc -swift-version 6 -target "$(uname -m)-apple-macos26.0" \
    -O -whole-module-optimization -warnings-as-errors -module-cache-path "$scratch/modules" \
    BoxFieldLab/Core/Utilities/{TransformMath,FieldTrace}.swift \
    BoxFieldLab/Core/Tracking/{TrackedObjectModels,TrackingStabilizer,SpatialTake,Replay,ReplayAnalysis,Simulation}.swift \
    BoxFieldLab/Core/Rendering/{MovieFrameTime,MoviePlayback,MovieFrame,FieldGeometry,StagePainter,TakeMovie,SpatialPhoto,StereoInspection,StereoExternalMovie,StereoStill}.swift \
    Tools/FramePhotoBenchmark.swift -o "$scratch/freeze"
TMPDIR="$scratch" "$scratch/freeze" "$mode" "$quality" "$movie"
