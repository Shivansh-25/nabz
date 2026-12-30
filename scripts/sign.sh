#!/bin/sh
# Sign the existing dist/Nabz-<version>.dmg for the updater, making dist/Nabz-<version>.dmg.sig, and check it
# against the public key that is compiled into Nabz. macOS asks before the key is used.
# Usage: scripts/sign.sh   (run scripts/dmg.sh first). Upload the .dmg, .sha256 and .sig together.
set -eu
if [ "$#" -ne 0 ]; then
    echo "Usage: $0" >&2
    exit 2
fi
repo=$(cd "$(dirname "$0")/.." && pwd -P)
dist=${NABZ_DIST:-$repo/dist}

version=$(sed -n 's/^[[:space:]]*version:[[:space:]]*"\([0-9][0-9.]*\)"[[:space:]]*$/\1/p' "$repo/package.blood")
if [ -z "$version" ]; then
    echo "No version in package.blood" >&2
    exit 1
fi
dmg="$dist/Nabz-$version.dmg"
if [ ! -f "$dmg" ]; then
    echo "No $dmg. Run scripts/package.sh and scripts/dmg.sh first." >&2
    exit 1
fi
if [ "${NABZ_KEY_TEST:-}" != 1 ] && grep -q '^#define NABZ_RELEASE_KEY "PASTE-' "$repo/native/release.h"; then
    echo "native/release.h still has the placeholder instead of a public key. Run scripts/release-key.sh first." >&2
    exit 1
fi
rm -f "$dmg.sig"

. "$repo/scripts/release-tool.sh"

# What the updater will ask of the app inside, before anyone's Mac does.
mkdir "$work/mnt"
trap 'hdiutil detach -quiet "$work/mnt" 2>/dev/null || true; rm -rf "$work"' EXIT
hdiutil attach -quiet -readonly -nobrowse -noautoopen -mountpoint "$work/mnt" "$dmg"
app="$work/mnt/Nabz.app"
[ -d "$app" ] && [ ! -L "$app" ] || { echo "No Nabz.app in $dmg" >&2; exit 1; }
codesign --verify --strict --deep --all-architectures "$app"
[ "$(plutil -extract CFBundleIdentifier raw "$app/Contents/Info.plist")" = local.nabz.monitor ] || { echo "Wrong bundle id in $dmg" >&2; exit 1; }
inside=$(plutil -extract CFBundleShortVersionString raw "$app/Contents/Info.plist")
[ "$inside" = "$version" ] || { echo "$dmg holds version $inside, package.blood says $version" >&2; exit 1; }
hdiutil detach -quiet "$work/mnt"

"$tool" "$keychain" sign "$dmg" "$version" "$work/sig"
"$tool" - verify "$dmg" "$version" "$work/sig"
mv -f "$work/sig" "$dmg.sig"
echo "Created $dmg.sig and checked it against the public key in native/release.h"
