<div align="center">
  <img src="docs/assets/social-banner.png" alt="FocalBay — Free, Open-Source Virtual Camera for Apple Silicon" width="100%" />
  <br /><br />
  <p><strong>Free, Open-Source, Apple Silicon–Native Virtual Camera &amp; Live Production Studio for macOS</strong></p>
  <p>
    <a href="https://focalbay.github.io"><strong>Website &amp; Download</strong></a> ·
    <a href="https://focalbay.github.io/#demo"><strong>Watch Demo</strong></a> ·
    <a href="#why-focalbay-exists">Why It Exists</a> ·
    <a href="#optimized-for-apple-silicon">Apple Silicon Performance</a> ·
    <a href="#features">Features</a> ·
    <a href="#installation">Installation</a> ·
    <a href="#building-from-source">Build From Source</a> ·
    <a href="LICENSE">GPLv3 License</a>
  </p>
  <p>
    <a href="https://github.com/focalbay/focalbay/actions/workflows/ci.yml"><img src="https://github.com/focalbay/focalbay/actions/workflows/ci.yml/badge.svg" alt="CI Status" /></a>
    <img src="https://img.shields.io/badge/License-GPLv3%20(Free%20Forever)-16a34a?style=flat-square" alt="GPLv3 Free Forever" />
    <img src="https://img.shields.io/badge/Platform-macOS%2014%2B%20Apple%20Silicon%20(arm64)-111827?style=flat-square&logo=apple" alt="Apple Silicon Native" />
    <img src="https://img.shields.io/badge/Engine-Native%20Metal%20%26%20Neural%20Engine-2563eb?style=flat-square" alt="Native Metal and Neural Engine" />
    <img src="https://img.shields.io/badge/Price-%240%20Forever-0ea5e9?style=flat-square" alt="Free Forever" />
  </p>
</div>

---

## What Is FocalBay?

**FocalBay** *(formerly PrismCam Studio)* is a clean-room, 100% native macOS virtual webcam controller, scene switcher, and live video production studio built from the ground up exclusively for **Apple Silicon (`arm64`)**.

Plug in your webcam, screen, slides, mobile phone, or browser source, polish your look with Neural Engine virtual backgrounds, green screen chroma key, custom `.cube` 3D LUTs, lower thirds, and live drawing—and send a crisp, watermark-free virtual camera directly into **Zoom, Microsoft Teams, Google Meet, Slack, FaceTime, Discord, Safari, Chrome, and Firefox**, while recording locally in up to **4K60** or multistreaming to **YouTube, Twitch, Kick, and custom RTMP**.

<p align="center">
  <a href="https://focalbay.github.io/#demo">
    <img src="https://focalbay.github.io/assets/focalbay-launch-poster.jpg" alt="Watch FocalBay in action" width="100%" />
  </a>
</p>

---

## Why FocalBay Exists

Most Mac users trying to upgrade their webcam setup hit the same frustrating choice:

1. **Paid subscription webcam apps (like ManyCam Studio & Camo Pro)** charge recurring annual subscriptions, stamp watermarks on free tiers, lock basic capabilities behind "Studio" paywalls, or carry legacy cross-platform code that runs hot and drains MacBook batteries.
2. **Heavyweight broadcast tools (like OBS Studio)** are extraordinary for complex multi-PC Twitch production, but rely on non-native cross-platform UI toolkits and require stitching together multiple third-party plugins just to get native AI virtual backgrounds, UVC webcam controls, mobile companion cameras, slide controllers, or whiteboard annotations.

**FocalBay was built to solve both problems at once:**
- **100% Free & Open Source — Forever.** Licensed under the **[GNU General Public License v3.0 (GPLv3)](LICENSE)**. There are **no subscriptions, no "Pro" unlock tiers, no watermarks, no accounts, and no telemetry**. Because GPLv3 is a strong copyleft license, FocalBay—and any derivative built from it—can **never** be closed-sourced or locked behind a paywall.
- **Purpose-Built for Apple Silicon.** Not an Electron app. Not a Qt port. Not an Intel Rosetta translation. Every stage of FocalBay is written natively in **Swift, SwiftUI, Metal, CoreImage, Apple Vision (Neural Engine), ScreenCaptureKit, VideoToolbox, AVAudioEngine, and CoreMediaIO**.

---

## Optimized for Apple Silicon

FocalBay's compositor was engineered specifically around the **Apple Silicon Unified Memory Architecture (UMA)** and **Tile-Based Deferred Rendering (TBDR)** GPU pipeline:

| Stage | How FocalBay Runs on M-Series Macs |
| :--- | :--- |
| **Zero-Copy Capture** | Native `AVCaptureSession` (`videoSettings = nil`) and `ScreenCaptureKit` deliver hardware-backed `IOSurface` / `CVPixelBuffer` frames directly to the GPU without CPU pixel format conversions. |
| **Demand-Driven Resource Engine** | [StudioDemandController.swift](Sources/PrismCamCore/StudioDemandController.swift) activates only sources needed for the active scene (plus transitions, Studio Preview, and explicitly pinned audio) with cue-paused offstage preloading (frame 0 ready at `t = 0.0 s` without advancing clip timelines) and a 10 s warm-grace pool, keeps audio mixing and LAN discovery idle until needed, matches capture FPS/resolution to active viewers, and cuts hidden windows to 1 Hz standby. |
| **Single-Pass Precompiled Metal Uber-Shader** | [MetalFastCompositor.swift](Sources/PrismCamRender/MetalFastCompositor.swift) loads a precompiled `default.metallib` shader library and fuses YUV→RGB conversion, zoom/pan/flip/crop, color grading, FP16 luminance sharpening, analytical face-masked Studio Skin Smooth, `.cube` 3D LUTs, AI virtual backgrounds, rounded corners, borders, and **analytical SDF drop shadows** into **one single TBDR Metal fragment pass**—keeping all Auto-Tune goals 100% on Tier 1 Metal with zero `CIContext` fallback. |
| **Apple Neural Engine AI** | Person segmentation (`VNGeneratePersonSegmentationRequest`) and Vision face landmarks (`VNDetectFaceLandmarksRequest`) run asynchronously off the render thread with temporal EMA smoothing, keeping video smooth even with AI virtual backgrounds and face effects enabled. |
| **Hardware Media Engine** | Recording (`AVAssetWriter` H.264, HEVC, ProRes 422) and RTMP streaming (`VTCompressionSession` → native FLV AVCC muxer with FFmpeg `-c:v copy`) run directly on Apple's dedicated Media Engine. |
| **Idle-Aware Virtual Camera & Render Loop** | Our `CoreMediaIO` Camera System Extension (`CMIOExtensionProvider`) streams over zero-copy XPC/IOSurface buffers and stops frame publishing when no meeting app is watching; when the window is hidden with no active outputs, the render timer drops to a 1 Hz standby poll. |
| **Occlusion-Aware UI** | When FocalBay is minimized or hidden behind Zoom/Teams, SwiftUI preview work pauses automatically while the virtual camera continues feeding active video calls. |

### Built to Stay Cool, Quiet & Lightweight
Because FocalBay skips cross-platform wrappers (no Electron, no Qt, no Rosetta) and keeps every frame inside Apple's native hardware blocks, it is **noticeably lighter and less resource-intensive** than legacy cross-platform and paid competitors like ManyCam Studio—with a compact **~4 MB notarized DMG**, dynamic consumer-matched canvas sizing, and minimal idle overhead when no meeting app is active.

---

## Security, Privacy & Verifiable Builds

- **Zero Telemetry & Zero Third-Party Dependencies**: Pure native Apple frameworks (`Swift`, `SwiftUI`, `Metal`, `Vision`, `ScreenCaptureKit`, `VideoToolbox`, `AVAudioEngine`, `CoreMediaIO`). No analytics, no accounts, no tracking, and no third-party Swift/npm packages. The only automatic network check is an optional read-only GitHub Releases version check.
- **No Open Ports by Default**: The Local/LAN HTTP feed is **off by default**, binds strictly to loopback (`127.0.0.1`) unless you explicitly opt into LAN sharing, enforces a random per-session access token and strict `Host` header validation, and sends zero `Access-Control-Allow-Origin: *` headers.
- **Authenticated Wi-Fi Mobile Camera & Ephemeral TLS**: Mobile companion pairing requires a random per-session token embedded in the QR code, validates incoming image formats, enforces connection/body/idle limits, and loads its self-signed TLS identity into memory with zero private keys left on disk.
- **macOS Keychain & Safe Project Sharing**: RTMP stream keys and IP camera passwords are stored in your **macOS Keychain** rather than plaintext JSON, and `Export Project` automatically redacts all secrets, URL credentials, webhooks, and broadcast flags. Importing external projects pauses network sources until you explicitly approve them.
- **Private Unix-Socket Local AI Bridge (Off by Default)**: The optional MCP bridge (`--mcp-bridge`) opens **zero TCP ports**, runs over a private `0600` per-user Unix domain socket with Keychain Bearer + channel-bound HMAC authentication, verifies peer binaries via Apple `SecRequirement` (`LOCAL_PEERTOKEN`), inspects launcher code-signing OIDs (Developer ID / Mac App Store vs `.critical` warnings for Development certs, unsigned apps, and shell/script hops), and requires one-time two-phase **4-digit pairing-code approval** (with **Deny** as the default Return/Spacebar button) on privileged `tools/call` and `prompts/get` requests. This blocks exec-swap, `ELECTRON_RUN_AS_NODE`, and dev-cert spoofing in desktop AI apps and raises the bar on config-file tampering (for terminal-based CLI clients where same-user processes share a tty, the `.critical` script-hop dialog is the primary safeguard).
- **Best-Effort CoreMediaIO Sink Verification**: The Camera System Extension applies its signing-ID allowlist whenever macOS reports a concrete client identifier and runs an Apple-anchored `SecRequirement` check on a best-effort basis when macOS’s `_cmiodalassistants` sandbox permits cross-process `SecCode` lookup (falling back safely when blocked by the OS sandbox, matching standard macOS virtual cameras).
- **Hardened Runtime & Verifiable CI-Signed Releases**: Built on GitHub Actions with macOS Hardened Runtime and full library validation, Developer ID signed, Apple-notarized, and published with **SLSA Build Provenance Attestations** (`gh attestation verify`), `SHA256SUMS.txt` checksums, and a real-Mac [`PRE_RELEASE_CHECKLIST.md`](PRE_RELEASE_CHECKLIST.md).
- **Persistent Untrusted-Import Safety & HTTPS-Only Extension**: External `.focalbay.json` (and legacy `.prismcam.json`) imports persist a safety pause on network sources across restarts, disable RTMP destinations and Local MCP, and strip modifier-less hotkeys; the optional Browser Extension (`v1.2.0`) enforces `https://`-only allowlisting and isolated-world camera permission checks.

---

## How FocalBay Compares

| Feature | FocalBay | ManyCam Studio | OBS Studio |
| :--- | :---: | :---: | :---: |
| **Price** | **$0 Forever (GPLv3)** | Paid annual subscription | Free (GPLv2) |
| **Watermarks on Free Version** | **None, ever** | Yes (watermark + limits) | None |
| **Native Apple Silicon Metal & SwiftUI** | **Yes (100% Native)** | Cross-platform | Cross-platform (Qt) |
| **Native macOS CoreMediaIO Virtual Camera** | **Yes** | Yes | Yes |
| **Built-In Neural Engine Virtual Background** | **Yes (Zero plugins)** | Paid tier | Requires 3rd-party plugin |
| **Built-In UVC Hardware Camera Controls** | **Yes** | Paid tier | Requires 3rd-party plugin |
| **Built-In Wi-Fi Phone Camera (QR Code, No App)** | **Yes (Local HTTPS)** | Requires mobile app | Requires 3rd-party plugin/app |
| **Built-In Slide Presenter (`.pptx`/`.key`/`.pdf`)** | **Yes** | Paid tier | Requires workaround |
| **Built-In Whiteboard & Live On-Screen Drawing** | **Yes** | Yes | Requires 3rd-party plugin |
| **Custom `.cube` 3D LUTs & Crash-Safe Recording** | **Yes** | Partial | Yes |

---

## Features

### Multi-Scene Video Switcher & Layouts
- **Simple & Pro Interface Modes (`Simple | Pro`) & Menu Bar Quick Control**: Opens in a focused **Simple Mode** putting Camera & Virtual Camera (with 10-second **Check Setup** and instant **Privacy Hold**), **Share Window or Screen / Return to Camera**, and **Look & Background** (with inline Auto-Tune + `.cube` LUTs) up front — or flip to **Pro Mode** anytime for the full 8-tab broadcast studio, while keeping Camera / Present / Hold / Record accessible from the macOS Menu Bar.
- Unlimited scenes & presets, Studio Mode (**Preview → Program**), and **7 GPU transitions** (Cut, Crossfade, Dip to Black, Wipe Left/Right, Slide, Zoom)
- Interactive canvas with drag, resize, snapping, Picture-in-Picture (PiP), persistent **Global Layers**, and 1-click **Layout Templates** (Single, PiP, Side-by-Side Split, Presenter Bubble, 2×2 Quad)
- Clean Program Feed popout window and portable `.focalbay.json` project save/import/export (with seamless automatic migration from legacy `.prismcam.json` workspaces)

### Video & Audio Input Sources
- **Webcams & Continuity Camera**: Up to 4K60 plus raw `IOKit` USB **UVC hardware controls** (Exposure, White Balance, Focus, Pan/Tilt/Zoom, Anti-Flicker)
- **Screen, Window & Interactive Region Capture (1080p Auto-Size)**: Native `ScreenCaptureKit` with System Audio capture, **Smart 1080p Presentation Auto-Size** (automatically scales 4K/5K/Retina/ultrawide displays proportionally to `1920×1080` in hardware, toggleable for native 4K capture), and an **interactive draggable desktop capture frame** (invisible to viewers)
- **Media, Playlists & Slide Decks**: Videos, images, animated GIFs, `.pdf`, `.pptx`, `.key`, and `.odp` decks with Fit/Fill/Stretch framing, Prev/Hold/Next slide controls, clickable slide jump bar, and **native media audio mixed directly into recordings & streams**
- **Wireless Mobile Companion**: Scan a QR code on iPhone or Android to stream your phone's camera over local HTTPS Wi-Fi with zero mobile app install
- **Network & Creative Sources**: RTSP/MJPEG IP Cameras, Web Page / Browser Source (`WKWebView` with transparent CSS), dynamic **NDI®** input & output, LAN Bonjour discovery, Interactive Whiteboard, and Solid/Gradient/SMPTE patterns

### GPU & Apple Neural Engine Effects
- **AI Virtual Backgrounds**: Background Blur, Transparent Cutout, Color, Studio Backdrops, Custom Images, and Looping Video Backgrounds with temporal smoothing
- **Metal Compute Chroma Key**: Green/Blue/Custom screen with spill suppression and edge choke
- **Inline Face-Aware Auto-Tune & Opt-In Local MCP Bridge**: 1-click **On-Device Face-Aware Auto-Tune** (Apple Vision exposure, backlighting, white balance, and framing analysis—100% offline, zero accounts) directly alongside Look controls with live Before/After preview, per-layer Undo, and per-camera remembered looks; plus an optional **Native Local MCP Bridge** in Pro → Studio Settings (`--mcp-bridge`, off by default, private `0600` Unix domain socket with zero open TCP ports + macOS Keychain auth, 4 built-in Director skills & [`MCP/SKILL.md`](MCP/SKILL.md)) for Claude Desktop, Cursor, and Antigravity.
- **Color Grading & Custom `.cube` 3D LUTs**: 9 real-time color sliders, 11 studio presets, and full support for importing custom **`.cube` 3D LUTs** (including 65-point DaVinci Resolve LUTs) with adjustable intensity
- **Face Tracking & Polish**: Center Stage Auto-Framing, Skin Smooth Beauty, custom PNG stickers, and AR overlays
- **Overlays & Live Drawing**: 6 animated Lower Thirds, scrolling text tickers, Clock/Countdown/Stopwatch widgets, custom logo watermark, and a 7-tool live annotation pen/arrow/shape toolbar

### Audio Mixer, Recording & Multistreaming
- **Pro `AVAudioEngine` Mixer with Mix-Minus**: Single truthful Active Microphone selector, System Audio, Media/Playlist audio, and Polyphonic Soundboard with VU meters, Gain (0–200%), Pan, Mute/Solo, Noise Gate, 3-band Voice Clarity EQ, Lip-Sync Delay (0–500ms), Master Limiter, and **Mix-Minus** Virtual Audio output routing (excluding call/desktop audio from Zoom/Meet while keeping it in recordings)
- **Fragmented 4K60 Recording & Non-Destructive Verified Copies**: Hardware VideoToolbox **H.264, HEVC, and Apple ProRes 422** with audio-on/off toggle, A/V-locked Pause/Resume, **1-second initial / 5-second Fragmented MP4/MOV** flushing, safe quit finalization, automatic post-stop & startup take verification, and non-destructive verified copy exports that never overwrite existing recordings
- **Isolated Hardware RTMP/RTMPS Multistreaming**: Simultaneous multi-destination streaming (YouTube & Twitch default to encrypted `rtmps://`, plus Facebook, Kick, LinkedIn, Custom) sharing one hardware `VTCompressionSession` encode fed into isolated per-destination `-c:v copy` FFmpeg muxers with 48 kHz mixed audio, macOS Keychain stream key storage, independent exponential-backoff reconnect, and per-destination Restart
- **Motion Detection & Hotkeys**: Real-time motion detection with auto-snapshot, auto-preset switching, macOS notifications, and webhook triggers

---

## Installation

### Requirements
- **Apple Silicon Mac** (M1, M2, M3, M4, M5 or newer)
- **macOS 14.0 (Sonoma)** or later
- *(Optional, only for RTMP/RTSP streaming)* `brew install ffmpeg`

### Install via Homebrew (1 Command)
```bash
brew install --cask focalbay/tap/focalbay
```

### Or Manual 3-Step Setup (Notarized DMG)
1. **Download** the latest notarized `FocalBay-*-arm64.dmg` (~4 MB) from the **[Releases](../../releases)** page (see [`CHANGELOG.md`](CHANGELOG.md) for full release notes).
2. **Drag `FocalBay.app` into `/Applications`** and launch it. *(macOS requires apps hosting a Camera System Extension to live inside `/Applications`, not Downloads or a mounted DMG.)*
3. **Approve the Virtual Camera Extension (one-time)**:
   - Open the **Output** tab in FocalBay and click **Install / Activate Virtual Camera**.
   - **macOS 15 Sequoia & newer**: Open **System Settings → General → Login Items & Extensions → Camera Extensions (`ⓘ`)** and toggle **FocalBay** **ON**.
   - **macOS 14 Sonoma**: Open **System Settings → Privacy & Security**, scroll to Security, and click **Allow**.
   - Quit (`⌘Q`) and reopen **Zoom, Chrome, Teams, Safari, or FaceTime** once—**`FocalBay Virtual Camera`** will now appear alongside your built-in Mac webcam everywhere! *(Camera Extension versioning is decoupled from routine app releases, so future updates leave your approved virtual camera untouched without re-toggling System Settings.)*

### macOS Privacy Permissions (`System Settings → Privacy & Security`)
| Permission | Needed? | What It Enables |
| :--- | :---: | :--- |
| **Camera** | Required | Capture your built-in Mac webcam, Continuity Camera, or USB webcams. |
| **Microphone** | Required for audio | Live audio mixer, noise gate, voice EQ, local recordings, and RTMP audio. |
| **Screen & System Audio Recording** | Optional | Desktop, Window, Custom Region, and System Audio capture. |
| **Local Network** | Optional | Wi-Fi Mobile Companion phone camera, NDI®, and LAN discovery. |

> **Troubleshooting tip**: If a browser or Zoom shows `READY` instead of live video, keep FocalBay open with a source selected. If it doesn't appear in the camera dropdown yet, confirm FocalBay is running from `/Applications` and quit (`⌘Q`) + reopen the meeting app once after enabling the Camera Extension.

> **Optional Browser-Only Mode**: If you build an unsigned dev copy without an Apple Developer ID, a ready-to-load Chrome/Brave/Edge/Firefox companion extension is also included in [`BrowserExtension/`](BrowserExtension/README.md).

---

## Building From Source

FocalBay builds cleanly with Swift Package Manager and XcodeGen:

```bash
# 1. Clone the repository
git clone https://github.com/focalbay/focalbay.git
cd focalbay

# 2. Run the full automated test suite
./Packaging/run_tests.sh

# 3. Build a local app bundle (no Apple Developer account needed for local testing)
./Packaging/build_app_bundle.sh release
open "dist/FocalBay.app"
```

### Building With the Signed CoreMediaIO Camera System Extension
To sign the system-wide macOS Camera System Extension yourself, copy `Extension/Local.xcconfig.example` to `Extension/Local.xcconfig`, enter your Apple Developer Team ID, and build with XcodeGen + Xcode:

```bash
cp Extension/Local.xcconfig.example Extension/Local.xcconfig
# Edit Extension/Local.xcconfig with your DEVELOPMENT_TEAM
cd Extension && xcodegen generate
open PrismCamStudio.xcodeproj
```

For signed & notarized `.dmg` distribution releases, see [`Packaging/build_release_dmg.sh`](Packaging/build_release_dmg.sh).

---

## Contributing & License

Contributions, bug reports, and feature PRs are warmly welcomed!

FocalBay is licensed under the **[GNU General Public License v3.0 (GPLv3)](LICENSE)**.
**It is free today, and it will remain free and open source forever.**

*Created by [AI-MickyJ](https://github.com/AI-MickyJ) and the FocalBay community.*
