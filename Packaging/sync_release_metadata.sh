#!/usr/bin/env bash
set -euo pipefail

# Synchronizes website docs (`docs/index.html`, `docs/llms.txt`, `docs/llms-full.txt`) and prints
# the matching Homebrew Cask update directly from a verified GitHub Release asset + SHA256SUMS.txt (REL-01).
#
# Usage:
#   ./Packaging/sync_release_metadata.sh v1.7.0 [path/to/PrismCamStudio-1.7.0-arm64.dmg]

if [ "$#" -lt 1 ]; then
    echo "Usage: $0 <tag-e.g.-v1.7.0> [optional-local-dmg-path]" >&2
    exit 1
fi

TAG="$1"
VERSION="${TAG#v}"
ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
REPO="prismcam-studio/prismcam-studio"
DMG_NAME="PrismCamStudio-${VERSION}-arm64.dmg"
LOCAL_DMG="${2:-}"

if [ -n "$LOCAL_DMG" ]; then
    if [ ! -f "$LOCAL_DMG" ]; then
        echo "ERROR: Local DMG not found at $LOCAL_DMG" >&2
        exit 1
    fi
    SHA256="$(shasum -a 256 "$LOCAL_DMG" | awk '{print $1}')"
    SIZE_BYTES="$(stat -f%z "$LOCAL_DMG")"
else
    TMP_DIR="$(mktemp -d)"
    trap 'rm -rf "$TMP_DIR"' EXIT
    gh release download "$TAG" --repo "$REPO" -p "SHA256SUMS.txt" -D "$TMP_DIR"
    SHA256="$(grep -F "$DMG_NAME" "$TMP_DIR/SHA256SUMS.txt" | awk '{print $1}')"
    SIZE_BYTES="$(gh release view "$TAG" --repo "$REPO" --json assets --jq ".assets[] | select(.name == \"$DMG_NAME\") | .size")"
fi

if [ -z "$SHA256" ] || [ -z "$SIZE_BYTES" ]; then
    echo "ERROR: Could not resolve SHA256 or byte size for $DMG_NAME ($TAG)" >&2
    exit 1
fi

SIZE_MB="$(python3 -c 'import sys; print(f"{int(sys.argv[1]) / (1024 * 1024):.1f}")' "$SIZE_BYTES")"
echo "==> Syncing metadata for ${TAG} (version ${VERSION}, ${SIZE_MB} MB, sha256=${SHA256})"

python3 - "$ROOT_DIR" "$TAG" "$VERSION" "$SIZE_MB" <<'PY'
import re, sys, pathlib

root, tag, ver, size_mb = sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4]
root_path = pathlib.Path(root)

for rel in ["docs/index.html", "docs/llms.txt", "docs/llms-full.txt"]:
    p = root_path / rel
    if not p.exists():
        continue
    text = p.read_text(encoding="utf-8")
    # Anchor version substitutions strictly to PrismCam release URLs and release-version labels
    text = re.sub(r'(releases/(?:tag|download)/)v\d+\.\d+\.\d+', rf'\g<1>{tag}', text)
    text = re.sub(r'(PrismCamStudio-)\d+\.\d+\.\d+(-arm64\.dmg)', rf'\g<1>{ver}\g<2>', text)
    text = re.sub(r'("softwareVersion":\s*")\d+\.\d+\.\d+(")', rf'\g<1>{ver}\g<2>', text)
    text = re.sub(r'(Latest (?:Version|Release)(?:\*\*)?:\s*)v\d+\.\d+\.\d+', rf'\g<1>{tag}', text)
    text = re.sub(r'(Latest Release \()v\d+\.\d+\.\d+(\))', rf'\g<1>{tag}\g<2>', text)
    text = re.sub(r'(PrismCam Studio\s+)v\d+\.\d+\.\d+', rf'\g<1>{tag}', text)
    text = re.sub(r'(<dd>)v\d+\.\d+\.\d+(</dd>)', rf'\g<1>{tag}\g<2>', text)
    text = re.sub(r'(Download for Apple Silicon</span>\s*<span class="btn-sub">)v\d+\.\d+\.\d+', rf'\g<1>{tag}', text)
    text = re.sub(r'("fileSize":\s*")[\d.]+MB(")', rf'\g<1>{size_mb}MB\g<2>', text)
    text = re.sub(r'~?[\d.]+\s*MB\s+notarized DMG', f'{size_mb} MB notarized DMG', text)
    text = re.sub(r'~?[\d.]+\s*MB\s+Apple-notarized DMG', f'{size_mb} MB Apple-notarized DMG', text)
    text = re.sub(r'\*\*[\d.]+\s*MB\*\*\s+Apple-notarized `\.dmg`', f'**{size_mb} MB** Apple-notarized `.dmg`', text)
    text = re.sub(r'(Direct Notarized DMG \()[\d.]+\s*MB(\))', rf'\g<1>{size_mb} MB\g<2>', text)
    text = re.sub(r'~?[\d.]+\s*MB\s+DMG', f'{size_mb} MB DMG', text)
    p.write_text(text, encoding="utf-8")
    print(f"  updated {rel}")
PY

cat <<CASK

==> Homebrew Tap Cask stanza (prismcam-studio/homebrew-tap -> Casks/prismcam-studio.rb):
cask "prismcam-studio" do
  arch arm: "arm64"
  version "${VERSION}"
  sha256 "${SHA256}"
  url "https://github.com/prismcam-studio/prismcam-studio/releases/download/v#{version}/PrismCamStudio-#{version}-#{arch}.dmg"
  ...
end
CASK
