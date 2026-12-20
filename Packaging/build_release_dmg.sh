#!/usr/bin/env bash
set -euo pipefail

# PrismCam Studio — Public Release Builder, Notarizer & DMG Packager
#
# Prerequisites:
#   1. "Developer ID Application: <Your Name> (<TEAM_ID>)" installed in login Keychain
#   2. Developer ID Distribution provisioning profiles for:
#        - dev.aimickyj.prismcam
#        - dev.aimickyj.prismcam.cameraextension
#   3. App-specific password stored in notarytool keychain profile:
#        xcrun notarytool store-credentials "prismcam-notary" \
#          --apple-id "you@example.com" --team-id "<TEAM_ID>" --password "<app-specific-password>"
#
# Usage:
#   ./Packaging/build_release_dmg.sh <VERSION> <TEAM_ID> <DEVELOPER_ID_IDENTITY> [NOTARY_PROFILE]
#
# Example:
#   ./Packaging/build_release_dmg.sh 1.0.0 YOUR_TEAM_ID "Developer ID Application: Your Name (YOUR_TEAM_ID)" prismcam-notary

VERSION="${1:-1.0.0}"
TEAM_ID="${2:-}"
SIGN_IDENTITY="${3:-}"
NOTARY_PROFILE="${4:-}"

if [[ -z "$TEAM_ID" || -z "$SIGN_IDENTITY" ]]; then
  echo "Usage: $0 <VERSION> <TEAM_ID> <DEVELOPER_ID_IDENTITY> [NOTARY_PROFILE]"
  echo ""
  echo "Available signing identities:"
  security find-identity -v -p codesigning || true
  exit 1
fi

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
EXT_DIR="$ROOT_DIR/Extension"
RELEASE_DIR="$ROOT_DIR/dist/release-$VERSION"
STAGE_DIR="$RELEASE_DIR/dmg-stage"
ARCHIVE_PATH="$RELEASE_DIR/PrismCamStudio.xcarchive"
APP_NAME="PrismCam Studio.app"
APP_PATH="$STAGE_DIR/$APP_NAME"
DMG_NAME="PrismCamStudio-${VERSION}-arm64.dmg"
DMG_PATH="$RELEASE_DIR/$DMG_NAME"
CHECKSUM_PATH="$RELEASE_DIR/SHA256SUMS.txt"

export DEVELOPER_DIR="/Applications/Xcode.app/Contents/Developer"

echo "==> Running mandatory pre-release unit & invariant test suite"
"$ROOT_DIR/Packaging/run_tests.sh"

echo "==> Cleaning release directory: $RELEASE_DIR"
rm -rf "$RELEASE_DIR"
mkdir -p "$STAGE_DIR"

echo "==> Generating Xcode project via XcodeGen"
(cd "$EXT_DIR" && xcodegen generate)

echo "==> Archiving Release build (arm64, Team: $TEAM_ID)"
xcodebuild archive \
  -project "$EXT_DIR/PrismCamStudio.xcodeproj" \
  -scheme PrismCamStudio \
  -configuration Release \
  -archivePath "$ARCHIVE_PATH" \
  DEVELOPMENT_TEAM="$TEAM_ID" \
  CODE_SIGN_STYLE=Manual \
  CODE_SIGN_IDENTITY="$SIGN_IDENTITY" \
  OTHER_CODE_SIGN_FLAGS="--timestamp --options=runtime" \
  MARKETING_VERSION="$VERSION"

echo "==> Staging app bundle"
cp -R "$ARCHIVE_PATH/Products/Applications/$APP_NAME" "$APP_PATH"

echo "==> Running mandatory Apple Silicon GPU & 4K memory soak gate"
"$ROOT_DIR/Packaging/benchmark_suite.sh" "$APP_PATH/Contents/MacOS/PrismCam Studio"

echo "==> Inside-out Hardened Runtime verification & re-sign"
SYSEXT_PATH="$APP_PATH/Contents/Library/SystemExtensions/dev.aimickyj.prismcam.cameraextension.systemextension"
if [[ -d "$SYSEXT_PATH" ]]; then
  codesign --force --options runtime --timestamp \
    --entitlements "$EXT_DIR/PrismCamExtension/PrismCamExtension.entitlements" \
    --sign "$SIGN_IDENTITY" "$SYSEXT_PATH"
fi

codesign --force --options runtime --timestamp \
  --entitlements "$EXT_DIR/PrismCamStudio.entitlements" \
  --sign "$SIGN_IDENTITY" "$APP_PATH"

echo "==> Verifying strict signature"
codesign --verify --deep --strict --verbose=2 "$APP_PATH"

echo "==> Creating macOS installer DMG: $DMG_NAME"
ln -s /Applications "$STAGE_DIR/Applications"

if command -v create-dmg >/dev/null 2>&1; then
  create-dmg \
    --volname "PrismCam Studio $VERSION" \
    --volicon "$ROOT_DIR/Packaging/AppIcon.icns" \
    --window-pos 200 120 \
    --window-size 660 400 \
    --icon-size 110 \
    --icon "$APP_NAME" 180 190 \
    --hide-extension "$APP_NAME" \
    --app-drop-link 480 190 \
    "$DMG_PATH" \
    "$STAGE_DIR"
else
  hdiutil create \
    -volname "PrismCam Studio $VERSION" \
    -srcfolder "$STAGE_DIR" \
    -ov -format UDZO \
    "$DMG_PATH"
fi

codesign --force --timestamp --sign "$SIGN_IDENTITY" "$DMG_PATH"

if [[ -n "$NOTARY_PROFILE" ]]; then
  echo "==> Submitting DMG to Apple Notary Service (profile: $NOTARY_PROFILE)"
  xcrun notarytool submit "$DMG_PATH" --keychain-profile "$NOTARY_PROFILE" --wait
  echo "==> Stapling notarization ticket to DMG"
  xcrun stapler staple "$DMG_PATH"
  echo "==> Gatekeeper assessment"
  spctl --assess --type open --context context:primary-signature --verbose=4 "$DMG_PATH"
else
  echo "==> Skipping notarization (no NOTARY_PROFILE provided)."
  echo "    To notarize manually:"
  echo "      xcrun notarytool submit \"$DMG_PATH\" --keychain-profile <profile> --wait"
  echo "      xcrun stapler staple \"$DMG_PATH\""
fi

echo "==> Writing SHA-256 checksums"
(cd "$RELEASE_DIR" && shasum -a 256 "$DMG_NAME" > "$(basename "$CHECKSUM_PATH")")
cat "$CHECKSUM_PATH"

echo "==> Cleaning temporary archive & staging folder (preventing duplicate LaunchServices bundles)"
rm -rf "$ARCHIVE_PATH" "$STAGE_DIR"

echo ""
echo "Release artifact ready:"
echo "  DMG:      $DMG_PATH"
echo "  Checksum: $CHECKSUM_PATH"
