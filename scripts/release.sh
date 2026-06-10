#!/bin/bash
# Build, sign, notarize, and package Pinnacle for distribution.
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
SCHEME="AlwaysOnTop"
APP_NAME="Pinnacle"

if [[ -z "$TEAM_ID" ]]; then
  echo "error: pass your Team ID as the first argument or set PINNACLE_TEAM_ID" >&2
  exit 1
fi

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
BUILD="$ROOT/build/release"
APP="$BUILD/Build/Products/Release/$APP_NAME.app"
DMG="$ROOT/dist/$APP_NAME.dmg"
VERSION="$(/usr/libexec/PlistBuddy -c 'Print CFBundleShortVersionString' "$ROOT/AlwaysOnTop/Info.plist" 2>/dev/null || echo 1.0)"

echo "==> Building $APP_NAME $VERSION (Developer ID, hardened runtime)"
rm -rf "$BUILD"
xcodebuild -project "$ROOT/AlwaysOnTop.xcodeproj" -scheme "$SCHEME" -configuration Release \
  -derivedDataPath "$BUILD" \
  CODE_SIGN_STYLE=Manual \
  "CODE_SIGN_IDENTITY=$SIGN_ID" \
  DEVELOPMENT_TEAM="$TEAM_ID" \
  --timestamp build | tail -1

echo "==> Verifying signature"
codesign --verify --deep --strict --verbose=2 "$APP"
codesign -dvv "$APP" 2>&1 | grep -E "Authority|flags|TeamIdentifier"

echo "==> Building DMG"
mkdir -p "$ROOT/dist"
rm -f "$DMG"
STAGING="$(mktemp -d)"
cp -R "$APP" "$STAGING/"
ln -s /Applications "$STAGING/Applications"
hdiutil create -volname "$APP_NAME" -srcfolder "$STAGING" -ov -format UDZO "$DMG" >/dev/null
rm -rf "$STAGING"

echo "==> Notarizing (this can take a few minutes)"
xcrun notarytool submit "$DMG" --keychain-profile "$NOTARY_PROFILE" --wait

echo "==> Stapling"
xcrun stapler staple "$DMG"
xcrun stapler validate "$DMG"

echo "==> Gatekeeper assessment"
spctl --assess --type open --context context:primary-signature -v "$DMG" || true

echo "==> Done: $DMG"
