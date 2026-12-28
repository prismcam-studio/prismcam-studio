# PrismCam Studio — Real-Mac Pre-Release Verification Checklist

GitHub Actions CI verifies unit tests, Release Xcode compilation, Developer ID signing, Apple notarization, stapling, and SLSA build provenance — **but CI runners cannot activate a macOS CoreMediaIO Camera System Extension or run interactive desktop MCP pairing**.

Run this checklist on a real Apple Silicon Mac with the **exact CI-built, Apple-notarized `.dmg`** before declaring any release public-ready, and record the results in the GitHub Release notes.

---

## 1. Artifact & Provenance Verification
- [ ] Download `PrismCamStudio-<ver>-arm64.dmg` and `SHA256SUMS.txt` from the GitHub Release.
- [ ] Verify checksum: `shasum -a 256 -c SHA256SUMS.txt`.
- [ ] Verify SLSA provenance: `gh attestation verify PrismCamStudio-<ver>-arm64.dmg --repo prismcam-studio/prismcam-studio`.
- [ ] Install to `/Applications/PrismCam Studio.app` and verify Gatekeeper + signature:
  - `codesign --verify --deep --strict --verbose=2 "/Applications/PrismCam Studio.app"`
  - `spctl -a -vv "/Applications/PrismCam Studio.app"` (`source=Notarized Developer ID`)
- [ ] Verify both app and embedded `.systemextension` carry the matching monotonic `CFBundleShortVersionString` and `CFBundleVersion`.

## 2. CoreMediaIO Camera Extension Upgrade & Live Video
- [ ] **Upgrade check (from previous release and from legacy `1.0.0/5` installs)**:
  - Open PrismCam Studio, confirm the non-blocking **`Ext Update`** badge appears (never auto-submitted at launch).
  - Click **`Ext Update`** (or Pro → Output → **Update Extension**).
  - Run `systemextensionsctl list` and confirm `dev.aimickyj.prismcam.cameraextension (<ver>/<build>)` is `[activated enabled]` and replaced the previous version.
- [ ] **Live video streaming in a real app (Zoom, Meet, OBS, FaceTime, or `AVCaptureSession`)**:
  - Open **`PrismCam Studio Virtual Camera`** and confirm live changing video frames stream smoothly (not stuck on the static standby card).
- [ ] **Zero-idle `'prsc'` active-client property (`4cc_prsc_glob_0000`)**:
  - Confirm CMIO property `'prsc'` reports `"0"` when idle, `"1"` while a video app is open, and `"0"` after closing.
- [ ] **Extension sandbox log & mid-session kill-recovery**:
  - Stream live video from `PrismCam Studio Virtual Camera` while capturing `/usr/bin/log stream --level debug` for `dev.aimickyj.prismcam.cameraextension` and `dev.aimickyj.prismcam`.
  - Force-kill the extension mid-stream (`sudo pkill -9 -f prismcam.cameraextension`) without restarting PrismCam Studio.
  - Confirm `PrismCam Studio` automatically reconnects and live video resumes without app restart.
  - Note whether `_cmiodalassistants` logged `Verified CMIO sink client signature` or `CMIO sandbox restricted ...` so `CHANGELOG.md` and docs stay accurate.

## 3. Native Local MCP Bridge (`--mcp-bridge`) — Signed Binary & Pairing Flow
- [ ] Confirm **zero TCP listeners** on port `8901` (`lsof -nP -iTCP:8901 -sTCP:LISTEN` returns nothing) and `~/Library/Caches/dev.aimickyj.prismcam/mcp-8901.sock` has permissions `0600` in a `0700` directory.
- [ ] **Unauthorized peer rejection**: Connect a local `python3` Unix socket client to `mcp-8901.sock` and confirm `HTTP 403 {"error":"Unauthorized Unix socket peer"}`.
- [ ] **Claude Desktop end-to-end pairing**:
  - Confirm Claude Desktop connects cleanly (`initialize`, `tools/list`, `prompts/list`, `resources/list`) with **zero approval popups**.
  - Trigger a first tool call (e.g. `prismcam_get_picture_state`) and confirm:
    - Claude chat displays the **4-digit pairing code**.
    - PrismCam Studio displays the exact same **4-digit pairing code** with a calm **`Anthropic PBC`** Developer ID headline (not a script warning).
    - With macOS **Keyboard Navigation** enabled, pressing **Space** (or **Return**) presses **Deny** — never Allow.
  - Approve a fresh pairing code and confirm the retried tool call succeeds and the toolbar pill shows **`✦ AI: Anthropic PBC`**.
  - Pick an MCP prompt (`prompts/get`) while unapproved and confirm the pairing code displays clearly in chat via `GetPromptResult`.
- [ ] **Terminal.app script-hop check**:
  - Pipe a `tools/call` into `"/Applications/PrismCam Studio.app/Contents/MacOS/PrismCam Studio" --mcp-bridge` from a plain shell script in `Terminal.app`.
  - Confirm the walk resolves `sh → zsh → login → Terminal` and shows a `.critical` warning headline naming **`A script running in com.apple.Terminal`**.

## 4. Distribution Sync
- [ ] Update GitHub Release notes with the verified results from sections 1–3.
- [ ] Update `prismcam-studio/homebrew-tap` cask (`version` + `sha256`).
- [ ] Update `prismcam-studio/prismcam-studio.github.io` (`index.html`, `llms.txt`, `llms-full.txt`).
