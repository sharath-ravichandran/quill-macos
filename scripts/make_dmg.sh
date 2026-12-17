#!/bin/bash
# Builds Quill.app for Apple Silicon and packages it as a drag-to-install DMG in ./build.
#   scripts/make_dmg.sh
set -euo pipefail
cd "$(dirname "$0")/.."

ARCH=arm64 scripts/build_app.sh
APP="build/Quill.app"
VERSION="$(/usr/libexec/PlistBuddy -c 'Print CFBundleShortVersionString' "$APP/Contents/Info.plist")"
DMG="build/Quill-$VERSION-arm64.dmg"

STAGE="$(mktemp -d)"
trap 'rm -rf "$STAGE"' EXIT
cp -R "$APP" "$STAGE/"
ln -s /Applications "$STAGE/Applications"
cp INSTALL.txt "$STAGE/Read Me First.txt"

rm -f "$DMG"
hdiutil create -volname "Quill $VERSION" -srcfolder "$STAGE" -fs HFS+ -format UDZO -ov "$DMG" >/dev/null
echo "Created $DMG"
