#!/bin/sh
# Build dist/Nabz.app for local use. Optionally wrap an existing release binary.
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
stage=$(mktemp -d "$PWD/dist/.nabz.XXXXXXXX")
trap 'rm -rf "$stage"' EXIT
trap 'exit 130' INT TERM HUP
app="$stage/Nabz.app"
exe="$app/Contents/MacOS/Nabz"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"

if [ "$#" = 1 ]; then
    install -m 755 "$1" "$exe"
else
    export BLOOD_CPU=generic MACOSX_DEPLOYMENT_TARGET=15.0
    blood pkg fetch --frozen
    blood build nabz.main --release -o "$stage/binary"
    install -m 755 "$stage/binary" "$exe"
fi

icons="$stage/Nabz.iconset"
mkdir "$icons"
sips -s format png packaging/Nabz.svg --out "$stage/master.png" >/dev/null
for size in 16 32 128 256 512; do
    for scale in 1 2; do
        pixels=$((size * scale))
        suffix=""
        if [ "$scale" = 2 ]; then suffix="@2x"; fi
        sips -z "$pixels" "$pixels" "$stage/master.png" \
            --out "$icons/icon_${size}x${size}${suffix}.png" >/dev/null
    done
done
iconutil -c icns "$icons" -o "$app/Contents/Resources/Nabz.icns"

cat > "$app/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleIdentifier</key><string>local.nabz.monitor</string>
    <key>CFBundleName</key><string>Nabz</string>
    <key>CFBundleDisplayName</key><string>Nabz</string>
    <key>CFBundleExecutable</key><string>Nabz</string>
    <key>CFBundleIconFile</key><string>Nabz.icns</string>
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

# A test build of the updater may be pointed at another server. It never leaves this folder as Nabz.app.
if grep -qa 'NABZ-TEST-BUILD' "$exe"; then
    echo "This binary was built with NABZ_UPDATE_TEST. Not packaged." >&2
    exit 1
fi
if grep -q '^#define NABZ_RELEASE_KEY "PASTE-' native/release.h; then
    echo "Note: no release key in native/release.h, so this build will not update itself. See scripts/release-key.sh." >&2
fi
codesign --force --sign - "$app"
codesign --verify --strict "$app"

# Two renames: the old app is only removed once the new one is in place.
if [ -e dist/Nabz.app ]; then mv dist/Nabz.app "$stage/previous.app"; fi
if ! mv "$app" dist/Nabz.app; then
    if [ -e "$stage/previous.app" ]; then mv "$stage/previous.app" dist/Nabz.app; fi
    exit 1
fi
echo "Created $PWD/dist/Nabz.app"
