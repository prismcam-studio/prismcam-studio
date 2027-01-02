#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"

resolve_binary() {
    if [ "${1:-}" != "" ]; then
        if [ -x "$1" ]; then
            echo "$1"
            return 0
        fi
        echo "ERROR: Specified binary not found or not executable: $1" >&2
        return 1
    fi

    local candidates=(
        "/Applications/FocalBay.app/Contents/MacOS/FocalBay"
        "$ROOT_DIR/dist/FocalBay.app/Contents/MacOS/FocalBay"
        "/Applications/PrismCam Studio.app/Contents/MacOS/PrismCam Studio"
        "$ROOT_DIR/.build/release/PrismCamStudio"
        "$ROOT_DIR/.build/arm64-apple-macosx/release/PrismCamStudio"
        "$ROOT_DIR/.build/debug/PrismCamStudio"
        "$ROOT_DIR/.build/arm64-apple-macosx/debug/PrismCamStudio"
    )

    for candidate in "${candidates[@]}"; do
        if [ -x "$candidate" ]; then
            echo "$candidate"
            return 0
        fi
    done

    echo "ERROR: Could not locate FocalBay binary. Pass path as \$1 or build the app first." >&2
    return 1
}

BIN="$(resolve_binary "${1:-}")"

echo "================================================================"
echo " FocalBay — Pre-Release Smoke & Performance Gate"
echo " Binary: $BIN"
echo "================================================================"
echo ""
echo "[1/2] Running headless GPU smoke test (--smoke-test)..."
"$BIN" --smoke-test
echo ""
echo "[2/2] Running Apple Silicon performance & memory soak (--benchmark)..."
set +e
"$BIN" --benchmark
BENCH_EXIT=$?
set -e
echo ""
if [ "$BENCH_EXIT" -eq 0 ]; then
    echo "ALL GATES PASSED."
else
    echo "GATE FAILED (exit=$BENCH_EXIT)." >&2
fi
exit "$BENCH_EXIT"
