#!/bin/bash
# Run an isolated, headless Godot project against a local FieldAnchor export.
set -euo pipefail
unset CDPATH
if [[ $# -ne 1 || ! -f "$1" ]]; then
    echo 'Usage: GODOT_BIN=/path/to/godot bash Tools/check-volume.sh /path/to/FieldAnchor.zip' >&2
    exit 64
fi
root=$(cd "$(dirname "$0")" && pwd)
folder=$(mktemp -d "${TMPDIR:-/tmp}/field-anchor-check.XXXXXXXX")
trap 'rm -rf "$folder"' EXIT
printf 'config_version=5\n[application]\nconfig/name="FieldAnchor Archive Check"\n' > "$folder/project.godot"
cp "$root/CheckVolume.gd" "$folder/"
"${GODOT_BIN:-godot}" --headless --path "$folder" --log-file "$folder/log.txt" \
    --script res://CheckVolume.gd -- "$(cd "$(dirname "$1")" && pwd)/$(basename "$1")"
