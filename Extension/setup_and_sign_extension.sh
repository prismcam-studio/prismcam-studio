#!/usr/bin/env bash
set -euo pipefail

EXT_DIR="$(cd "$(dirname "$0")" && pwd)"
ROOT_DIR="$(cd "$EXT_DIR/.." && pwd)"
TEAM_ID="${1:-${DEVELOPMENT_TEAM:-}}"

echo "================================================================"
echo "  PrismCam Studio — Native CoreMediaIO Virtual Camera Builder"
echo "================================================================"

# 1. Verify full Xcode.app is installed (use DEVELOPER_DIR locally so global xcode-select stays untouched)
if [ -d "/Applications/Xcode.app/Contents/Developer" ]; then
    export DEVELOPER_DIR="/Applications/Xcode.app/Contents/Developer"
fi

if ! xcodebuild -version >/dev/null 2>&1; then
    echo ""
    echo "ERROR: Full Xcode is required to compile and sign a macOS System Extension."
    echo "1. Install Xcode (free) from the Mac App Store."
    echo "2. Re-run this script with your 10-character Apple Developer Team ID."
    exit 1
fi

# 2. Verify or auto-detect Apple Developer Team ID
if [ -z "$TEAM_ID" ]; then
    echo "No Team ID argument passed — checking installed Apple signing certificates..."
    DETECTED=$(security find-identity -v -p codesigning 2>/dev/null | grep -E "Apple Development|Developer ID Application" | head -n 1 | sed -n 's/.*(\([A-Z0-9]\{10\}\)).*/\1/p' || true)
    if [ -n "$DETECTED" ]; then
        TEAM_ID="$DETECTED"
        echo "Detected Team ID: $TEAM_ID"
    else
        echo ""
        echo "ERROR: Please pass your 10-character Apple Developer Team ID:"
        echo "  ./Extension/setup_and_sign_extension.sh ABCDE12345"
        echo ""
        echo "Find your Team ID at: https://developer.apple.com/account -> Membership details"
        exit 1
    fi
fi

# 3. Verify xcodegen is available (install via Homebrew if missing)
if ! command -v xcodegen >/dev/null 2>&1; then
    echo "==> Installing xcodegen via Homebrew..."
    brew install xcodegen
fi

# 4. Generate Xcode project with Team ID
echo "==> Generating PrismCamStudio.xcodeproj for Team ID: $TEAM_ID..."
cd "$EXT_DIR"
DEVELOPMENT_TEAM="$TEAM_ID" xcodegen generate

# 5. Build signed Release app with embedded CoreMediaIO Camera System Extension
BUILD_DIR="$EXT_DIR/build"
echo "==> Building & code-signing PrismCam Studio + CoreMediaIO Camera Extension..."
xcodebuild \
    -project "$EXT_DIR/PrismCamStudio.xcodeproj" \
    -scheme PrismCamStudio \
    -configuration Release \
    -derivedDataPath "$BUILD_DIR" \
    DEVELOPMENT_TEAM="$TEAM_ID" \
    -allowProvisioningUpdates \
    -allowProvisioningDeviceRegistration \
    build

BUILT_APP="$BUILD_DIR/Build/Products/Release/PrismCam Studio.app"
if [ ! -d "$BUILT_APP" ]; then
    echo "ERROR: Expected signed app at $BUILT_APP"
    exit 1
fi

# 6. Install to /Applications (macOS requires System Extension host apps to live in /Applications)
echo "==> Installing signed PrismCam Studio.app to /Applications..."
LSREG="/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"
rm -rf "/Applications/PrismCam Studio.app"
cp -R "$BUILT_APP" "/Applications/PrismCam Studio.app"
"$LSREG" -u "$BUILT_APP" 2>/dev/null || true
rm -rf "$BUILD_DIR"
"$LSREG" -f "/Applications/PrismCam Studio.app"

# 7. Verify code signature and embedded .systemextension
echo "==> Verifying signature & embedded Camera System Extension..."
codesign --verify --deep --strict --verbose=2 "/Applications/PrismCam Studio.app"
ls -la "/Applications/PrismCam Studio.app/Contents/Library/SystemExtensions/"

echo ""
echo "================================================================"
echo "  SUCCESS! Installed /Applications/PrismCam Studio.app"
echo "================================================================"
echo "Next steps:"
echo "  1. Launching /Applications/PrismCam Studio.app now..."
echo "  2. Open 'Stream & Rec' -> 'Virtual Camera' -> click 'Activate System Extension'."
echo "  3. Approve PrismCam Studio in System Settings -> Privacy & Security -> Camera Extensions."
echo "  4. Restart Zoom / Chrome / Firefox / Safari — 'PrismCam Studio Virtual Camera' will appear natively!"
open "/Applications/PrismCam Studio.app"
