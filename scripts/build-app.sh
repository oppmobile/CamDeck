#!/bin/bash
# Builds build/CamDeck.app with camdeckctl inside it and, when your Apple Developer team can
# sign system extensions, the CamDeck Camera virtual camera.
#
#   scripts/build-app.sh              build
#   scripts/build-app.sh --install    build, then copy to /Applications (the virtual camera
#                                     only installs from there)
#
# Environment:
#   DEVELOPMENT_TEAM=ABCDE12345   team to sign with (default: from your Apple Development certificate)
#   NO_VIRTUAL_CAMERA=1           skip the camera extension and sign ad hoc
set -euo pipefail
cd "$(dirname "$0")/.."

# The macOS SDK's SwiftUI macros ship with Xcode, not with the Command Line Tools alone.
if [[ -z "${DEVELOPER_DIR:-}" && -d /Applications/Xcode.app ]]; then
  export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
fi

CONFIG="${CONFIG:-release}"
swift build -c "$CONFIG" --product CamDeck
swift build -c "$CONFIG" --product camdeckctl
BIN="$(swift build -c "$CONFIG" --show-bin-path)"

APP="build/CamDeck.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN/CamDeck" "$APP/Contents/MacOS/CamDeck"
cp "$BIN/camdeckctl" "$APP/Contents/MacOS/camdeckctl"
cp Resources/Info.plist "$APP/Contents/Info.plist"

if [[ ! -f build/AppIcon.icns ]]; then
  swift scripts/make-icon.swift build/AppIcon.iconset
  iconutil -c icns build/AppIcon.iconset -o build/AppIcon.icns
fi
cp build/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"

# --- CamDeck Camera (system extension) --------------------------------------------------
# Xcode's automatic signing builds the extension and creates the provisioning profile that
# allows CamDeck to install it. The SwiftPM-built app is then signed with that profile.
VIRTUAL_CAMERA=0
if [[ -z "${NO_VIRTUAL_CAMERA:-}" ]]; then
  if [[ -z "${DEVELOPMENT_TEAM:-}" ]]; then
    DEVELOPMENT_TEAM="$(security find-certificate -c "Apple Development" -p 2>/dev/null \
      | openssl x509 -noout -subject -nameopt multiline 2>/dev/null \
      | sed -n 's/.*organizationalUnitName *= *//p' | head -1 || true)"
  fi
  if [[ -n "$DEVELOPMENT_TEAM" ]]; then
    echo "Building CamDeck Camera for team $DEVELOPMENT_TEAM…"
    if xcodebuild -project CameraExtension.xcodeproj -scheme SigningHost -configuration Release \
         -destination "platform=macOS,arch=$(uname -m)" -derivedDataPath build/DerivedData -allowProvisioningUpdates -allowProvisioningDeviceRegistration \
         DEVELOPMENT_TEAM="$DEVELOPMENT_TEAM" CURRENT_PROJECT_VERSION="$(date +%Y%m%d%H%M)" -quiet build; then
      HOST="build/DerivedData/Build/Products/Release/CamDeck.app"
      mkdir -p "$APP/Contents/Library"
      ditto "$HOST/Contents/Library/SystemExtensions" "$APP/Contents/Library/SystemExtensions"
      cp "$HOST/Contents/embedded.provisionprofile" "$APP/Contents/embedded.provisionprofile"

      # Same entitlements Xcode gave the placeholder host, plus camera and microphone access.
      codesign -d --entitlements - --xml "$HOST" > build/CamDeck.entitlements 2>/dev/null \
        || codesign -d --entitlements :- "$HOST" > build/CamDeck.entitlements
      /usr/libexec/PlistBuddy -c "Add :com.apple.security.device.camera bool true" build/CamDeck.entitlements
      /usr/libexec/PlistBuddy -c "Add :com.apple.security.device.audio-input bool true" build/CamDeck.entitlements
      SIGN_IDENTITY="$(codesign -dvv "$HOST" 2>&1 | sed -n 's/^Authority=//p' | head -1)"
      VIRTUAL_CAMERA=1
    else
      echo "warning: Xcode couldn't sign the camera extension (see above). Building CamDeck without CamDeck Camera." >&2
    fi
  else
    echo "note: no Apple Development certificate found; building without CamDeck Camera." >&2
  fi
fi

if [[ "$VIRTUAL_CAMERA" == 1 ]]; then
  SIGN=(codesign --force --options runtime --timestamp=none --sign "$SIGN_IDENTITY")
  "${SIGN[@]}" "$APP/Contents/MacOS/camdeckctl"
  "${SIGN[@]}" --entitlements build/CamDeck.entitlements "$APP"
  codesign --verify --strict "$APP"
  echo "Built $APP with CamDeck Camera (signed as $SIGN_IDENTITY)"
else
  codesign --force --sign - "$APP/Contents/MacOS/camdeckctl"
  codesign --force --sign - "$APP"
  echo "Built $APP (ad hoc, without CamDeck Camera)"
fi

if [[ "${1:-}" == "--install" ]]; then
  pkill -x CamDeck 2>/dev/null && sleep 1 || true
  rm -rf /Applications/CamDeck.app
  ditto "$APP" /Applications/CamDeck.app
  echo "Installed /Applications/CamDeck.app"
fi
