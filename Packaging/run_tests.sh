#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
SDK_FLAGS=()
PLUGIN_FLAGS=()

if [ -d "/Applications/Xcode.app/Contents/Developer" ]; then
    export DEVELOPER_DIR="/Applications/Xcode.app/Contents/Developer"
else
    if [ -d "/Library/Developer/CommandLineTools/SDKs/MacOSX26.5.sdk" ]; then
        export SDKROOT="/Library/Developer/CommandLineTools/SDKs/MacOSX26.5.sdk"
        SDK_FLAGS=(-Xswiftc -sdk -Xswiftc "$SDKROOT")
    fi

    TESTING_PLUGIN="/Library/Developer/CommandLineTools/usr/lib/swift/host/plugins/testing/libTestingMacros.dylib"
    if [ -f "$TESTING_PLUGIN" ]; then
        PLUGIN_FLAGS=(-Xswiftc -load-plugin-library -Xswiftc "$TESTING_PLUGIN")
    fi
fi

CLANG_MODULE_CACHE_PATH=/tmp/prismcam_clang_cache \
SWIFT_MODULE_CACHE_PATH=/tmp/prismcam_swift_cache \
TMPDIR=/tmp \
swift test \
    --disable-sandbox \
    --package-path "$ROOT_DIR" \
    --scratch-path "$ROOT_DIR/.build" \
    ${SDK_FLAGS[@]+"${SDK_FLAGS[@]}"} \
    ${PLUGIN_FLAGS[@]+"${PLUGIN_FLAGS[@]}"} \
    -Xswiftc -module-cache-path -Xswiftc /tmp/prismcam_swift_cache \
    -Xcc -fmodules-cache-path=/tmp/prismcam_clang_cache
