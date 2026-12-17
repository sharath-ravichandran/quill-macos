#!/bin/bash
# Builds Quill.app (release) into ./build and optionally installs it to /Applications.
#   scripts/build_app.sh            # build only
#   scripts/build_app.sh --install  # build, copy to /Applications, relaunch
set -euo pipefail
cd "$(dirname "$0")/.."

# ARCH=arm64 (or x86_64) builds for that architecture only; default is this Mac's.
ARCH_FLAGS=""
if [[ -n "${ARCH:-}" ]]; then ARCH_FLAGS="--arch $ARCH"; fi
swift build -c release $ARCH_FLAGS
BIN="$(swift build -c release $ARCH_FLAGS --show-bin-path)/Quill"
APP="build/Quill.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/Quill"

# Icons: rendered from vector code in scripts/make_icon.swift.
swift scripts/make_icon.swift build/icon >/dev/null
iconutil -c icns build/icon/AppIcon.iconset -o "$APP/Contents/Resources/AppIcon.icns"
cp build/icon/MenuIcon.png build/icon/MenuIcon@2x.png "$APP/Contents/Resources/"
cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleIdentifier</key><string>com.local.quill</string>
  <key>CFBundleName</key><string>Quill</string>
  <key>CFBundleDisplayName</key><string>Quill</string>
  <key>CFBundleExecutable</key><string>Quill</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundleShortVersionString</key><string>0.1.1</string>
  <key>CFBundleVersion</key><string>2</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>LSUIElement</key><true/>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSMicrophoneUsageDescription</key><string>Quill transcribes your voice locally when you hold the dictation key.</string>
  <key>NSSpeechRecognitionUsageDescription</key><string>Quill can use Apple's on-device speech recognition for dictation.</string>
</dict>
</plist>
PLIST

# A stable signing identity keeps the Accessibility permission across rebuilds.
# Create one once with scripts/create_signing_cert.sh; otherwise we sign ad-hoc and macOS may
# ask you to re-approve Accessibility after each rebuild.
IDENTITY="Quill Local Signing"
if security find-identity -p codesigning 2>/dev/null | grep -q "$IDENTITY"; then
  codesign --force --deep --sign "$IDENTITY" "$APP"
else
  codesign --force --deep --sign - "$APP"
fi
echo "Built $APP"

if [[ "${1:-}" == "--install" ]]; then
  pkill -x Quill 2>/dev/null || true
  rm -rf /Applications/Quill.app
  # Move (not copy) so Spotlight and Launch Services only ever see one Quill.
  mv "$APP" /Applications/Quill.app
  touch /Applications/Quill.app  # refresh the Finder/Dock icon cache
  open /Applications/Quill.app
  echo "Installed and launched /Applications/Quill.app"
fi
