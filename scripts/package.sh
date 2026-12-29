#!/bin/sh
# Build dist/Pulse.app for local use. Optionally wrap an existing release binary.
# Usage: scripts/package.sh [release-binary]
set -eu
if [ "$#" -gt 1 ]; then
    echo "Usage: $0 [release-binary]" >&2
    exit 2
fi
if [ "$#" = 1 ]; then case "$1" in /*) ;; *) set -- "$PWD/$1" ;; esac; fi
cd "$(dirname "$0")/.."

version=$(sed -n 's/^[[:space:]]*version:[[:space:]]*"\([0-9][0-9.]*\)"[[:space:]]*$/\1/p' package.blood)
if [ -z "$version" ]; then
    echo "No version in package.blood" >&2
    exit 1
fi

mkdir -p dist
stage=$(mktemp -d "$PWD/dist/.pulse.XXXXXXXX")
trap 'rm -rf "$stage"' EXIT
trap 'exit 130' INT TERM HUP
app="$stage/Pulse.app"
exe="$app/Contents/MacOS/Pulse"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"

if [ "$#" = 1 ]; then
    install -m 755 "$1" "$exe"
else
    export BLOOD_CPU=generic MACOSX_DEPLOYMENT_TARGET=15.0
    blood pkg fetch --frozen
    blood build pulse.main --release -o "$stage/binary"
    install -m 755 "$stage/binary" "$exe"
fi

icons="$stage/Pulse.iconset"
mkdir "$icons"
sips -s format png packaging/Pulse.svg --out "$stage/master.png" >/dev/null
for size in 16 32 128 256 512; do
    for scale in 1 2; do
        pixels=$((size * scale))
        suffix=""
        if [ "$scale" = 2 ]; then suffix="@2x"; fi
        sips -z "$pixels" "$pixels" "$stage/master.png" \
            --out "$icons/icon_${size}x${size}${suffix}.png" >/dev/null
    done
done
iconutil -c icns "$icons" -o "$app/Contents/Resources/Pulse.icns"

cat > "$app/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleIdentifier</key><string>local.pulse.monitor</string>
    <key>CFBundleName</key><string>Pulse</string>
    <key>CFBundleDisplayName</key><string>Pulse</string>
    <key>CFBundleExecutable</key><string>Pulse</string>
    <key>CFBundleIconFile</key><string>Pulse.icns</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleInfoDictionaryVersion</key><string>6.0</string>
    <key>CFBundleShortVersionString</key><string>$version</string>
    <key>CFBundleVersion</key><string>$version</string>
    <key>LSMinimumSystemVersion</key><string>15.0</string>
    <key>LSApplicationCategoryType</key><string>public.app-category.utilities</string>
    <key>NSHighResolutionCapable</key><true/>
    <key>NSSupportsAutomaticGraphicsSwitching</key><true/>
</dict>
</plist>
PLIST
plutil -lint "$app/Contents/Info.plist" >/dev/null
codesign --force --sign - "$app"
codesign --verify --strict "$app"

# Two renames: the old app is only removed once the new one is in place.
if [ -e dist/Pulse.app ]; then mv dist/Pulse.app "$stage/previous.app"; fi
if ! mv "$app" dist/Pulse.app; then
    if [ -e "$stage/previous.app" ]; then mv "$stage/previous.app" dist/Pulse.app; fi
    exit 1
fi
echo "Created $PWD/dist/Pulse.app"
