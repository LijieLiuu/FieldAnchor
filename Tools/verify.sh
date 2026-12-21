#!/bin/bash
# A local release check. The temporary demo exercises both clocks by default.
set -euo pipefail
unset CDPATH
cd "$(dirname "$0")/.."
case "$*" in
    "") scenario=delayedSlide ;;
    --stress) scenario=--stress ;;
    --turns) scenario=--turns ;;
    --adaptive) scenario=--adaptive ;;
    --inputs) scenario=--inputs ;;
    *) echo 'Usage: bash Tools/verify.sh [--stress | --turns | --adaptive | --inputs]' >&2; exit 64 ;;
esac
folder=$(mktemp -d "${TMPDIR:-/tmp}/field-anchor-verify.XXXXXXXX")
trap 'rm -rf "$folder"' EXIT

xcrun swift test -c release
bash Tools/demo.sh "$folder/demo" "$scenario" --probes
xcrun swiftc -swift-version 6 -O -parse-as-library -module-cache-path "$folder/modules" \
    Tools/InspectMovie.swift -o "$folder/inspect"
for movie in "$folder"/demo/*.mov; do
    "$folder/inspect" "$movie" "$folder"/demo/*.json
done
if [[ -n "${GODOT_BIN:-}" ]] || command -v godot >/dev/null 2>&1; then
    bash Tools/check-volume.sh "$folder"/demo/*.zip
else
    echo "No Godot executable found. Skipped the independent ZIP check."
fi
echo "Local verification finished. Hardware tracking still requires a device."
