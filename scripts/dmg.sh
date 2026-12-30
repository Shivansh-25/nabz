#!/bin/sh
# Wrap the existing dist/Nabz.app in dist/Nabz-<version>.dmg, with a SHA-256 file.
# Usage: scripts/dmg.sh   (run scripts/package.sh first)
set -eu
if [ "$#" -ne 0 ]; then
    echo "Usage: $0" >&2
    exit 2
fi
cd "$(dirname "$0")/.."

version=$(sed -n 's/^[[:space:]]*version:[[:space:]]*"\([0-9][0-9.]*\)"[[:space:]]*$/\1/p' package.blood)
if [ -z "$version" ]; then
    echo "No version in package.blood" >&2
    exit 1
fi

if [ ! -d dist/Nabz.app ]; then
    echo "No dist/Nabz.app. Run scripts/package.sh first." >&2
    exit 1
fi
codesign --verify --strict dist/Nabz.app
built=$(plutil -extract CFBundleShortVersionString raw dist/Nabz.app/Contents/Info.plist)
if [ "$built" != "$version" ]; then
    echo "dist/Nabz.app is version $built, package.blood says $version. Run scripts/package.sh first." >&2
    exit 1
fi

stage=$(mktemp -d "$PWD/dist/.nabz.XXXXXXXX")
trap 'rm -rf "$stage"' EXIT
trap 'exit 130' INT TERM HUP
name="Nabz-$version.dmg"
mkdir "$stage/root"
ditto dist/Nabz.app "$stage/root/Nabz.app"
ln -s /Applications "$stage/root/Applications"
hdiutil create -quiet -volname Nabz -srcfolder "$stage/root" -fs HFS+ -format UDZO "$stage/$name"
# A bare file name, so `shasum -a 256 -c` works wherever both files are downloaded.
(cd "$stage" && shasum -a 256 "$name" > "$name.sha256")

# A signature of an earlier image does not fit this one.
rm -f "dist/$name.sig"
mv -f "$stage/$name" "dist/$name"
mv -f "$stage/$name.sha256" "dist/$name.sha256"
echo "Created $PWD/dist/$name. For the updater to take it: scripts/sign.sh"
