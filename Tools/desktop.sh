#!/bin/bash
# Assemble a local, ad hoc signed Mac app without launching or registering it.
set -euo pipefail
unset CDPATH
root=$(cd "$(dirname "$0")/.." && pwd)
destination=${1-"$root/.local/FieldAnchor.app"}
if [[ $# -gt 1 || "$destination" != *.app || "$(basename "$destination")" == .app ]]; then
    echo "Usage: bash Tools/desktop.sh [new-destination.app]" >&2
    exit 64
fi
if [[ "$destination" != /* ]]; then destination="$PWD/$destination"; fi
if [[ -e "$destination" || -L "$destination" ]]; then
    echo "Already exists. Choose a new destination: $destination" >&2
    exit 1
fi

cd "$root"
# A synced Desktop can add Finder metadata to .app folders during signing.
# Stage outside the synced tree so strict verification is reproducible.
scratch=$(mktemp -d /private/tmp/field-anchor-desktop.XXXXXXXX)
trap 'rm -rf "$scratch"' EXIT
export CLANG_MODULE_CACHE_PATH="$scratch/modules"
export SWIFTPM_MODULECACHE_OVERRIDE="$scratch/modules"
build=(xcrun swift build -c release --scratch-path "$scratch/build"
       --cache-path "$scratch/cache" --manifest-cache local
       --config-path "$scratch/config" --security-path "$scratch/security")
"${build[@]}" --product FieldAnchor
bin=$("${build[@]}" --show-bin-path)

app="$scratch/FieldAnchor.app"
contents="$app/Contents"
mkdir -p "$contents/MacOS" "$contents/Resources" "$scratch/FieldAnchor.iconset"
cp -X "$bin/FieldAnchor" "$contents/MacOS/FieldAnchor"
xcrun swift Tools/MakeIcon.swift "$scratch/FieldAnchor.iconset"
iconutil -c icns -o "$contents/Resources/FieldAnchor.icns" "$scratch/FieldAnchor.iconset"

cat > "$contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "https://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleName</key><string>FieldAnchor</string>
    <key>CFBundleDisplayName</key><string>FieldAnchor</string>
    <key>CFBundleExecutable</key><string>FieldAnchor</string>
    <key>CFBundleIconFile</key><string>FieldAnchor.icns</string>
    <key>CFBundleIdentifier</key><string>io.github.lijieliuu.FieldAnchor.desktop</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleInfoDictionaryVersion</key><string>6.0</string>
    <key>CFBundleVersion</key><string>1</string>
    <key>CFBundleShortVersionString</key><string>1.0</string>
    <key>LSMinimumSystemVersion</key><string>15.0</string>
    <key>CFBundleDocumentTypes</key>
    <array>
        <dict>
            <key>CFBundleTypeName</key><string>FieldAnchor Take</string>
            <key>CFBundleTypeRole</key><string>Viewer</string>
            <key>LSHandlerRank</key><string>Alternate</string>
            <key>LSItemContentTypes</key><array><string>public.json</string></array>
        </dict>
        <dict>
            <key>CFBundleTypeName</key><string>FieldAnchor Stereo Photo</string>
            <key>CFBundleTypeRole</key><string>Viewer</string>
            <key>LSHandlerRank</key><string>Alternate</string>
            <key>LSItemContentTypes</key><array><string>public.heic</string></array>
        </dict>
        <dict>
            <key>CFBundleTypeName</key><string>FieldAnchor Movie</string>
            <key>CFBundleTypeRole</key><string>Viewer</string>
            <key>LSHandlerRank</key><string>Alternate</string>
            <key>LSItemContentTypes</key><array><string>com.apple.quicktime-movie</string></array>
        </dict>
    </array>
</dict>
</plist>
PLIST

plutil -lint "$contents/Info.plist"
codesign --force --sign - --timestamp=none "$app"
codesign --verify --strict "$app"

# Reserve the destination only when the complete app is ready. mkdir also
# fails if a file or symlink appeared here during the build.
mkdir -p "$(dirname "$destination")"
mkdir "$destination"
mv "$contents" "$destination/"
codesign --verify "$destination"
printf '%s\n' "$destination"
