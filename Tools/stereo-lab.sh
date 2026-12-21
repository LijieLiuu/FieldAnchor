#!/bin/bash
# On a Mac with macOS 26+, Xcode, Metal and stereo MV-HEVC hardware:
#   bash Tools/stereo-lab.sh /tmp/solar-lunar
#   bash Tools/stereo-lab.sh --stress /tmp/solar-lunar-6
#   bash Tools/stereo-lab.sh --verify /tmp/solar-lunar/Solar-Lunar.mov /tmp/check
#   bash Tools/stereo-lab.sh --clock /tmp/picture-time
# --clock publishes tables only. Altered movies stay in private temporary storage.
# Use new output folders. The lower target bitrate tests compression sensitivity
# on the same motion. All content is generated locally without downloads.
set -euo pipefail
unset CDPATH
usage() {
    echo 'Usage: bash Tools/stereo-lab.sh [--stress | --verify MOVIE | --clock] NEW_OUTPUT_FOLDER' >&2
    exit 64
}
mode=make
profile='14 Mb/s target'
if [[ "${1:-}" == "--clock" ]]; then
    mode=clock
    shift
elif [[ "${1:-}" == "--stress" ]]; then
    mode=stress
    profile='6 Mb/s target'
    shift
elif [[ "${1:-}" == "--verify" ]]; then
    [[ $# -eq 3 ]] || usage
    mode=verify
    profile='existing file'
    movie=$2
    [[ "$movie" = /* ]] || movie="$PWD/$movie"
    if [[ ! -f "$movie" ]]; then
        echo 'Choose a local Solar-Lunar.mov file.' >&2
        exit 66
    fi
    shift 2
fi
[[ $# -eq 1 && -n "${1:-}" && "$1" != --* ]] || usage
output=$1
[[ "$output" = /* ]] || output="$PWD/$output"
if [[ -e "$output" || -L "$output" || ! -d "$(dirname "$output")" ]]; then
    echo 'Choose a new output folder inside an existing directory.' >&2
    exit 73
fi
cd "$(dirname "$0")/.."
scratch=$(mktemp -d "${TMPDIR:-/tmp}/field-anchor-lab.XXXXXXXX")
trap 'rm -rf "$scratch"' EXIT
xcrun swiftc -swift-version 6 -target "$(uname -m)-apple-macos26.0" \
    -O -whole-module-optimization -warnings-as-errors -module-cache-path "$scratch/modules" \
    BoxFieldLab/Core/Utilities/{TransformMath,FieldTrace}.swift \
    BoxFieldLab/Core/Tracking/{TrackedObjectModels,TrackingStabilizer,SpatialTake,Replay,ReplayAnalysis,Simulation}.swift \
    BoxFieldLab/Core/Rendering/{MovieFrameTime,MoviePlayback,MovieFrame,FieldGeometry,StagePainter,TakeMovie,SpatialPhoto,StereoInspection,StereoExternalMovie,StereoDialClock}.swift \
    Tools/{MakeStereoLab,StereoLabOracle,StereoPhase,StereoClockStudy}.swift -o "$scratch/lab"
results="$scratch/results"
mkdir "$results"
if [[ "$mode" == clock ]]; then
    "$scratch/lab" clock "$results"
    mkdir "$output"
    mv "$results"/{picture-time.csv,picture-time-cost.csv,summary.txt} "$output/"
    cat "$output/summary.txt"
    exit 0
fi
if [[ "$mode" != verify ]]; then
    "$scratch/lab" "$mode" "$results"
    movie="$results/Solar-Lunar.mov"
fi
echo "Solar & Lunar    1280 × 720 per eye    8 s    $profile" > "$results/summary.txt"
"$scratch/lab" measure "$results" "$movie" >> "$results/summary.txt"
bash Tools/check-external-movie.sh "$movie" > "$results/parity.csv"
awk -F, '
    NR > 1 && $4 == "equal" { direct++ }
    NR > 1 && $5 == "equal" { indexed++ }
    END {
        if (NR != 241 || indexed != 240) { print "Incomplete indexed parity check." > "/dev/stderr"; exit 1 }
        printf "Exact PTS and both eye images vs continuous decode   direct %d/240   indexed %d/240\n", direct, indexed
    }
' "$results/parity.csv" >> "$results/summary.txt"
# Publish only completed checks. mkdir also refuses a destination created
# by a second run while this one was verifying the output.
mkdir "$output"
mv "$results"/* "$output/"
cat "$output/summary.txt"
