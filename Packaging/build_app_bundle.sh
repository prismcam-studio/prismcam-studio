#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
APP_NAME="PrismCam Studio.app"
DIST_DIR="$ROOT_DIR/dist"
APP_DIR="$DIST_DIR/$APP_NAME"
BUILD_CONFIG="${1:-release}"

SDK_FLAGS=()
if [ -d "/Applications/Xcode.app/Contents/Developer" ]; then
    export DEVELOPER_DIR="/Applications/Xcode.app/Contents/Developer"
elif [ -d "/Library/Developer/CommandLineTools/SDKs/MacOSX26.5.sdk" ]; then
    export SDKROOT="/Library/Developer/CommandLineTools/SDKs/MacOSX26.5.sdk"
    SDK_FLAGS=(-Xswiftc -sdk -Xswiftc "$SDKROOT")
fi

echo "==> Building PrismCam Studio ($BUILD_CONFIG, native arm64)..."
CLANG_MODULE_CACHE_PATH=/tmp/prismcam_clang_cache \
SWIFT_MODULE_CACHE_PATH=/tmp/prismcam_swift_cache \
TMPDIR=/tmp \
swift build \
    --disable-sandbox \
    -c "$BUILD_CONFIG" \
    --package-path "$ROOT_DIR" \
    --scratch-path "$ROOT_DIR/.build" \
    ${SDK_FLAGS[@]+"${SDK_FLAGS[@]}"} \
    -Xswiftc -module-cache-path -Xswiftc /tmp/prismcam_swift_cache \
    -Xcc -fmodules-cache-path=/tmp/prismcam_clang_cache

CAP_CONFIG="$(echo "$BUILD_CONFIG" | awk '{print toupper(substr($0,1,1)) substr($0,2)}')"
BIN_PATH=""
for candidate in \
    "$ROOT_DIR/.build/arm64-apple-macosx/$BUILD_CONFIG/PrismCamStudio" \
    "$ROOT_DIR/.build/out/Products/$CAP_CONFIG/PrismCamStudio" \
    "$ROOT_DIR/.build/$BUILD_CONFIG/PrismCamStudio"; do
    if [ -f "$candidate" ]; then
        BIN_PATH="$candidate"
        break
    fi
done

if [ -z "$BIN_PATH" ]; then
    echo "ERROR: Could not locate compiled PrismCamStudio binary under $ROOT_DIR/.build"
    exit 1
fi

echo "==> Assembling app bundle from $BIN_PATH → $APP_DIR..."
rm -rf "$APP_DIR"
mkdir -p "$APP_DIR/Contents/MacOS" "$APP_DIR/Contents/Resources"

cp "$BIN_PATH" "$APP_DIR/Contents/MacOS/PrismCamStudio"
chmod +x "$APP_DIR/Contents/MacOS/PrismCamStudio"
cp "$ROOT_DIR/Packaging/Info.plist" "$APP_DIR/Contents/Info.plist"
printf "APPL????" > "$APP_DIR/Contents/PkgInfo"

if [ -f "$ROOT_DIR/Packaging/AppIcon.icns" ]; then
    cp "$ROOT_DIR/Packaging/AppIcon.icns" "$APP_DIR/Contents/Resources/AppIcon.icns"
fi

echo "==> Ad-hoc code signing app bundle for local Apple Silicon execution..."
codesign --force --deep --sign - "$APP_DIR" 2>/dev/null || true

echo "==> Built: $APP_DIR"
file "$APP_DIR/Contents/MacOS/PrismCamStudio"
ls -lh "$APP_DIR/Contents/MacOS/PrismCamStudio"
