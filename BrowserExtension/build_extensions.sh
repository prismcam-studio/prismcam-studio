#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
SHARED_DIR="$SCRIPT_DIR/shared"
CHROME_SRC="$SCRIPT_DIR/chrome"
FIREFOX_SRC="$SCRIPT_DIR/firefox"
DIST_DIR="$SCRIPT_DIR/dist"
CHROME_DIST="$DIST_DIR/chrome"
FIREFOX_DIST="$DIST_DIR/firefox"
FIREFOX_ZIP="$DIST_DIR/prismcam-firefox.zip"
ICNS_PATH="$SCRIPT_DIR/../Packaging/AppIcon.icns"

echo "Building PrismCam Studio Browser Extensions..."

rm -rf "$CHROME_DIST" "$FIREFOX_DIST" "$FIREFOX_ZIP"
mkdir -p "$CHROME_DIST" "$FIREFOX_DIST"

SHARED_FILES=(
  "background.js"
  "bridge.js"
  "inject.js"
  "popup.html"
  "popup.css"
  "popup.js"
  "test.html"
  "test.js"
)

for file in "${SHARED_FILES[@]}"; do
  cp "$SHARED_DIR/$file" "$CHROME_DIST/$file"
  cp "$SHARED_DIR/$file" "$FIREFOX_DIST/$file"
done

cp "$CHROME_SRC/manifest.json" "$CHROME_DIST/manifest.json"
cp "$FIREFOX_SRC/manifest.json" "$FIREFOX_DIST/manifest.json"

generate_fallback_icons() {
  local target_dir="$1"
  python3 - "$target_dir" <<'PYEOF'
import math
import os
import struct
import sys
import zlib

out_dir = sys.argv[1]

def write_png(path, width, height, rgba_bytes):
    def chunk(tag, data):
        return (
            struct.pack(">I", len(data))
            + tag
            + data
            + struct.pack(">I", zlib.crc32(tag + data) & 0xFFFFFFFF)
        )
    raw = bytearray()
    stride = width * 4
    for y in range(height):
        raw.append(0)
        raw.extend(rgba_bytes[y * stride : (y + 1) * stride])
    png = bytearray(b"\x89PNG\r\n\x1a\n")
    ihdr = struct.pack(">IIBBBBB", width, height, 8, 6, 0, 0, 0)
    png.extend(chunk(b"IHDR", ihdr))
    png.extend(chunk(b"IDAT", zlib.compress(bytes(raw), 9)))
    png.extend(chunk(b"IEND", b""))
    with open(path, "wb") as f:
        f.write(png)

def render_icon(size):
    buf = bytearray(size * size * 4)
    radius = size * 0.22
    cx = (size - 1) / 2.0
    cy = (size - 1) / 2.0

    for y in range(size):
        for x in range(size):
            # Rounded square mask
            dx = max(abs(x - cx) - (size / 2.0 - radius), 0.0)
            dy = max(abs(y - cy) - (size / 2.0 - radius), 0.0)
            dist = math.hypot(dx, dy) - radius
            alpha = max(0.0, min(1.0, 0.5 - dist))

            # Background dark indigo gradient
            t = (x + y) / (2.0 * size)
            r = int(15 + 32 * t)
            g = int(20 + 28 * t)
            b = int(42 + 64 * t)

            # Prism triangle centered inside
            nx = (x - cx) / (size * 0.34)
            ny = (y - (cy + size * 0.04)) / (size * 0.34)
            in_tri = (ny <= 0.72) and (ny >= -0.95 + abs(nx) * 1.75)
            if in_tri:
                edge = min(0.72 - ny, ny - (-0.95 + abs(nx) * 1.75))
                if edge < 0.22:
                    # Prism neon indigo -> cyan -> emerald rim
                    u = (nx + 1.0) * 0.5
                    r = int(129 * (1 - u) + 52 * u)
                    g = int(140 * (1 - u) + 211 * u)
                    b = int(248 * (1 - u) + 153 * u)
                else:
                    r, g, b = 30, 41, 78

            idx = (y * size + x) * 4
            buf[idx] = max(0, min(255, r))
            buf[idx + 1] = max(0, min(255, g))
            buf[idx + 2] = max(0, min(255, b))
            buf[idx + 3] = int(alpha * 255)
    return buf

for sz in (48, 128):
    write_png(os.path.join(out_dir, f"icon{sz}.png"), sz, sz, render_icon(sz))
PYEOF
}

if [[ -f "$ICNS_PATH" ]] && command -v sips >/dev/null 2>&1; then
  echo "Generating icon48.png and icon128.png from Packaging/AppIcon.icns..."
  sips -s format png -z 128 128 "$ICNS_PATH" --out "$CHROME_DIST/icon128.png" >/dev/null
  sips -s format png -z 48 48 "$ICNS_PATH" --out "$CHROME_DIST/icon48.png" >/dev/null
else
  echo "AppIcon.icns or sips not found; generating fallback PNG icons..."
  generate_fallback_icons "$CHROME_DIST"
fi

cp "$CHROME_DIST/icon48.png" "$FIREFOX_DIST/icon48.png"
cp "$CHROME_DIST/icon128.png" "$FIREFOX_DIST/icon128.png"

echo "Packaging Firefox add-on archive..."
(
  cd "$FIREFOX_DIST"
  zip -qrX "$FIREFOX_ZIP" . -x "*.DS_Store" "__MACOSX/*"
)

echo ""
echo "Build complete:"
echo "  Chrome / Brave / Edge / Arc: $CHROME_DIST"
echo "  Firefox (unpacked):          $FIREFOX_DIST"
echo "  Firefox (AMO upload zip):    $FIREFOX_ZIP"
