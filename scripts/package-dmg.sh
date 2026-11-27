#!/bin/bash
# Builds dist/CamDeck-<version>.dmg: a universal (Apple silicon + Intel) CamDeck you can install
# on any Mac running macOS 14 or later.
#
# The app is signed ad hoc and leaves out CamDeck Camera: a camera extension only installs on
# other Macs when it's signed with Developer ID and notarized. On the other Mac, macOS asks once
# to confirm opening an app it couldn't verify (see "How to install.txt" in the DMG).
set -euo pipefail
cd "$(dirname "$0")/.."

if [[ -z "${DEVELOPER_DIR:-}" && -d /Applications/Xcode.app ]]; then
  export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
fi

ARCHS=(--arch arm64 --arch x86_64)
swift build -c release "${ARCHS[@]}" --product CamDeck
swift build -c release "${ARCHS[@]}" --product camdeckctl
BIN="$(swift build -c release "${ARCHS[@]}" --show-bin-path)"

VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' Resources/Info.plist)"
STAGE="build/dmg"
APP="$STAGE/CamDeck.app"
rm -rf "$STAGE"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN/CamDeck" "$BIN/camdeckctl" "$APP/Contents/MacOS/"
cp Resources/Info.plist "$APP/Contents/Info.plist"

if [[ ! -f build/AppIcon.icns ]]; then
  swift scripts/make-icon.swift build/AppIcon.iconset
  iconutil -c icns build/AppIcon.iconset -o build/AppIcon.icns
fi
cp build/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"

codesign --force --sign - "$APP/Contents/MacOS/camdeckctl"
codesign --force --sign - "$APP"
codesign --verify --strict "$APP"

ln -s /Applications "$STAGE/Applications"
cat > "$STAGE/How to install.txt" <<'EOF'
Installing CamDeck
==================

1. Drag CamDeck onto the Applications folder in this window.
2. Open CamDeck from Applications. macOS says it can't verify the app, because this
   copy isn't notarized by Apple. Click Done.
3. Open System Settings > Privacy & Security, scroll down to Security, and click
   "Open Anyway" next to CamDeck. Confirm with Open (you may need your password).
4. Allow camera access when CamDeck asks.

You only do steps 2-3 once. Requires macOS 14 Sonoma or later, on Apple silicon or Intel.

This copy doesn't include CamDeck Camera, the virtual camera. Hardware settings you
change in CamDeck (exposure, white balance, zoom on cameras that have it) still apply
in every app, because they're stored in the camera itself.

Terminal alternative to steps 2-3:
    xattr -dr com.apple.quarantine /Applications/CamDeck.app
EOF

mkdir -p dist
DMG="dist/CamDeck-$VERSION.dmg"
rm -f "$DMG"
hdiutil create -volname "CamDeck $VERSION" -srcfolder "$STAGE" -fs HFS+ -format UDZO -ov "$DMG" > /dev/null
echo "Built $DMG ($(du -h "$DMG" | cut -f1 | tr -d ' '))"
