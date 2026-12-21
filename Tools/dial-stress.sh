#!/bin/bash
# From the FieldAnchor root, run bash Tools/dial-stress.sh. No movie or hardware is required.
set -euo pipefail
unset CDPATH
driver=$(cd "$(dirname "$0")" && pwd)/DialStress.swift
base=c8394c39049d8efb2ba2daf294eaac1d68c7bcb5
source=BoxFieldLab/Core/Rendering/StereoDialClock.swift
work=$(mktemp -d "${TMPDIR:-/tmp}/field-anchor-dial.XXXXXXXX")
trap 'rm -rf "$work"' EXIT
GIT_NO_LAZY_FETCH=1 git show "$base:$source" |
    sed -e 's/StereoDialClock/FrozenClock/g' -e 's/StereoLab/FrozenLab/g' > "$work/Frozen.swift"
swiftc -swift-version 6 -target "$(uname -m)-apple-macos15.0" -O -whole-module-optimization \
    -warnings-as-errors -module-cache-path "$work/modules" \
    "$work/Frozen.swift" "$source" "$driver" -o "$work/check"
"$work/check"
