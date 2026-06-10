#!/bin/bash
# Build, sign, notarise, and package Pinnacle for distribution.
#
# One-time setup (see README):
#   1. Install your "Developer ID Application" certificate (Xcode > Settings > Accounts).
#   2. Store a notary profile:
#        xcrun notarytool store-credentials pinnacle \
#          --apple-id "you@example.com" --team-id "YOURTEAMID" --password "app-specific-pw"
#   3. Set TEAM_ID below (or pass it as the first argument).
set -euo pipefail

TEAM_ID="${1:-${PINNACLE_TEAM_ID:-}}"
NOTARY_PROFILE="${NOTARY_PROFILE:-pinnacle}"
SIGN_ID="Developer ID Application"
SCHEME="Pinnacle"
APP_NAME="Pinnacle"

if [[ -z "$TEAM_ID" ]]; then
  echo "error: pass your Team ID as the first argument or set PINNACLE_TEAM_ID" >&2
  exit 1
fi

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
BUILD="$ROOT/build/release"
APP="$BUILD/Build/Products/Release/$APP_NAME.app"
DMG="$ROOT/dist/$APP_NAME.dmg"
VERSION="$(/usr/libexec/PlistBuddy -c 'Print CFBundleShortVersionString' "$ROOT/Pinnacle/Resources/Info.plist" 2>/dev/null || echo 1.0)"

echo "==> Building $APP_NAME $VERSION (Developer ID, hardened runtime)"
rm -rf "$BUILD"
xcodebuild -project "$ROOT/Pinnacle.xcodeproj" -scheme "$SCHEME" -configuration Release \
  -derivedDataPath "$BUILD" \
  CODE_SIGN_STYLE=Manual \
  "CODE_SIGN_IDENTITY=$SIGN_ID" \
  DEVELOPMENT_TEAM="$TEAM_ID" \
  OTHER_CODE_SIGN_FLAGS="--timestamp" \
  build | tail -1

echo "==> Verifying signature"
codesign --verify --deep --strict --verbose=2 "$APP"
codesign -dvv "$APP" 2>&1 | grep -E "Authority|flags|TeamIdentifier"

echo "==> Notarising the app (so its ticket is stapled and works offline)"
APP_ZIP="$BUILD/$APP_NAME.zip"
ditto -c -k --keepParent "$APP" "$APP_ZIP"
xcrun notarytool submit "$APP_ZIP" --keychain-profile "$NOTARY_PROFILE" --wait
xcrun stapler staple "$APP"
rm -f "$APP_ZIP"

echo "==> Building DMG from the stapled app"
mkdir -p "$ROOT/dist"
rm -f "$DMG"
STAGING="$(mktemp -d)"
ditto "$APP" "$STAGING/$APP_NAME.app" # ditto preserves the stapled ticket; cp -R drops it
ln -s /Applications "$STAGING/Applications"
hdiutil create -volname "$APP_NAME" -srcfolder "$STAGING" -ov -format UDZO "$DMG" >/dev/null
rm -rf "$STAGING"

echo "==> Signing, notarising, and stapling the DMG"
codesign --force --sign "$SIGN_ID" --timestamp "$DMG"
xcrun notarytool submit "$DMG" --keychain-profile "$NOTARY_PROFILE" --wait
xcrun stapler staple "$DMG"
xcrun stapler validate "$DMG"

echo "==> Gatekeeper assessment (app + DMG)"
spctl --assess --type open --context context:primary-signature -v "$DMG"

echo "==> Done: $DMG"
