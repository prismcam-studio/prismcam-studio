# FocalBay — Real-Mac Pre-Release Verification Checklist

GitHub Actions CI verifies unit tests, Release Xcode compilation, Developer ID signing, Apple notarization, stapling, and SLSA build provenance — **but CI runners cannot activate a macOS CoreMediaIO Camera System Extension or run interactive desktop MCP pairing**.

Run this checklist on a real Apple Silicon Mac with the **exact CI-built, Apple-notarized `.dmg`** before declaring any release public-ready, and record the results in the GitHub Release notes.

> **Extension Versioning Policy**: `EXTENSION_SHORT_VERSION` / `EXTENSION_BUILD_VERSION` in `Extension/project.yml` are intentionally decoupled from routine app releases. **Only bump them when `Extension/` or `CMIOCameraProvider.swift` actually changes** so routine app updates never force `sysextd` swaps or System Settings toggles.

---

## 1. Artifact, Provenance & Live Profile Verification
- [ ] Download `FocalBay-<ver>-arm64.dmg` and `SHA256SUMS.txt` from the GitHub Release.
- [ ] Verify checksum: `shasum -a 256 -c SHA256SUMS.txt`.
- [ ] Verify SLSA provenance: `gh attestation verify FocalBay-<ver>-arm64.dmg --repo focalbay/focalbay`.
- [ ] Install to `/Applications/FocalBay.app` and verify Gatekeeper + signature:
  - `codesign --verify --deep --strict --verbose=2 "/Applications/FocalBay.app"`
  - `spctl -a -vv "/Applications/FocalBay.app"` (`source=Notarized Developer ID`)
- [ ] Verify app `CFBundleShortVersionString`/`CFBundleVersion` match the release tag, and confirm embedded `.systemextension` version only bumped if extension code changed.
- [ ] **Live Default-Stack Profile Gate**: Launch signed `FocalBay.app` with a live webcam + **Auto-Tune + Virtual Background Blur** enabled, run a 5–10 s CPU/RSS check (`ps` / `sample`), and confirm Tier 1 Metal stays active (low CPU, zero `CIContext` stall, locked 30/60 fps).

## 2. CoreMediaIO Camera Extension Upgrade & Live Video
- [ ] **Upgrade check (from previous release and from legacy `1.0.0/5` installs)**:
  - Open FocalBay, confirm the non-blocking **`Ext Update`** badge appears (never auto-submitted at launch).
  - Click **`Ext Update`** (or Pro → Output → **Update Extension**).
  - Run `systemextensionsctl list` and confirm `dev.aimickyj.prismcam.cameraextension (<ver>/<build>)` is `[activated enabled]` and replaced the previous version.
- [ ] **Live video streaming in a real app (Zoom, Meet, OBS, FaceTime, or `AVCaptureSession`)**:
  - Open **`FocalBay Virtual Camera`** and confirm live changing video frames stream smoothly (not stuck on the static standby card).
- [ ] **Zero-idle `'prsc'` active-client property (`4cc_prsc_glob_0000`)**:
  - Confirm CMIO property `'prsc'` reports `"0"` when idle, `"1"` while a video app is open, and `"0"` after closing.
- [ ] **Extension sandbox log & forced-kill (`SIGKILL`) honesty check**:
  - Stream live video from `FocalBay Virtual Camera` while capturing `/usr/bin/log stream --level debug` for `dev.aimickyj.prismcam.cameraextension` and `dev.aimickyj.prismcam`.
  - Force-kill the extension mid-stream (`sudo pkill -9 -f prismcam.cameraextension`).
  - Confirm `FocalBay`'s toolbar status honestly switches to **`Disconnected`** with clear relaunch guidance (on macOS 27, already-running apps lose the respawned CoreMediaIO DAL device until relaunched, while newly launched apps see live video immediately; normal queue-stall reconnects without restart).
  - Note whether `_cmiodalassistants` logged `Verified CMIO sink client signature` or `CMIO sandbox restricted ...` so `CHANGELOG.md` and docs stay accurate.
- [ ] **10-Second Check Setup, Privacy Hold & Menu Bar Quick Control**:
  - Run **Check Setup** in Simple Mode and confirm it reports live non-frozen motion, first-frame latency, negotiated resolution, and active microphone.
  - Toggle **Privacy Hold** (toolbar & Menu Bar Quick Control) and confirm the virtual camera switches to `"Back Shortly"` and pauses FocalBay audio, then restores cleanly on resume.
- [ ] **Recording Pause/Resume & Safe Quit Finalization**:
  - Record for 5 s, Pause for 3 s, Resume for 5 s, and either Stop or press `⌘Q` directly while recording.
  - Open the resulting `.mp4` in QuickTime Player / `ffprobe` and verify smooth video + locked A/V sync across the pause and clean finalization with zero corruption.

## 3. Native Local MCP Bridge (`--mcp-bridge`) — Signed Binary & Pairing Flow
- [ ] Confirm **zero TCP listeners** on port `8901` (`lsof -nP -iTCP:8901 -sTCP:LISTEN` returns nothing) and `~/Library/Caches/dev.aimickyj.prismcam/mcp-8901.sock` has permissions `0600` in a `0700` directory.
- [ ] **Unauthorized peer rejection**: Connect a local `python3` Unix socket client to `mcp-8901.sock` and confirm `HTTP 403 {"error":"Unauthorized Unix socket peer"}`.
- [ ] **Claude Desktop end-to-end pairing**:
  - Confirm Claude Desktop connects cleanly (`initialize`, `tools/list`, `prompts/list`, `resources/list`) with **zero approval popups**.
  - Trigger a first tool call (e.g. `prismcam_get_picture_state`) and confirm:
    - Claude chat displays the **4-digit pairing code**.
    - FocalBay displays the exact same **4-digit pairing code** with a calm **`Anthropic PBC`** Developer ID headline (not a script warning).
    - With macOS **Keyboard Navigation** enabled, pressing **Space** (or **Return**) presses **Deny** — never Allow.
  - Approve a fresh pairing code and confirm the retried tool call succeeds and the toolbar pill shows **`✦ AI: Anthropic PBC`**.
  - Pick an MCP prompt (`prompts/get`) while unapproved and confirm the pairing code displays clearly in chat via `GetPromptResult`.
- [ ] **Terminal.app script-hop check**:
  - Pipe a `tools/call` into `"/Applications/FocalBay.app/Contents/MacOS/FocalBay" --mcp-bridge` from a plain shell script in `Terminal.app`.
  - Confirm the walk resolves `sh → zsh → login → Terminal` and shows a `.critical` warning headline naming **`A script running in com.apple.Terminal`**.

## 4. Distribution Sync (Only After Promoting Draft Release)
- [ ] Promote the verified Draft GitHub Release to published (`gh release edit <tag> --draft=false`) with sections 1–3 recorded in the release notes.
- [ ] Run `./Packaging/sync_release_metadata.sh <tag>` to derive exact version, size, and SHA-256 directly from the published release.
- [ ] Update `focalbay/homebrew-tap` cask (`version` + `sha256`).
- [ ] Update `focalbay/focalbay.github.io` (`index.html`, `llms.txt`, `llms-full.txt`).
