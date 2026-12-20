# PrismCam Studio Virtual Camera — Browser Extension

Stream live video from **PrismCam Studio** directly into **Zoom Web, Google Meet, Microsoft Teams Web, Discord Web, StreamYard**, and any WebRTC website in **Chrome, Brave, Edge, Arc, and Firefox** — with **zero OBS** and **zero CORS / CSP / Mixed-Content errors**.

## How It Works

1. PrismCam Studio serves live frames locally on `http://127.0.0.1:8900/frame.jpg` and `/status` (port configurable).
2. `background.js` fetches frames only while a browser tab has an active virtual camera stream (checking `X-Frame-Seq` to skip duplicates).
3. `bridge.js` (`ISOLATED` world) relays frames to `inject.js` (`MAIN` world), which registers **`PrismCam Studio Virtual Camera`** in `navigator.mediaDevices.enumerateDevices()` and renders incoming frames via CSP-safe `createImageBitmap(blob)` onto a `canvas.captureStream()` track.

---

## Build the Extension Packages

```bash
./BrowserExtension/build_extensions.sh
```

This builds:
- `BrowserExtension/dist/chrome/` — unpacked Chromium extension (Chrome, Brave, Edge, Arc)
- `BrowserExtension/dist/firefox/` — unpacked Firefox extension (Firefox 128+)
- `BrowserExtension/dist/prismcam-firefox.zip` — packaged archive ready for Mozilla unlisted self-signing

---

## Install on Chrome / Brave / Edge / Arc

1. Open your browser's Extensions page:
   - **Chrome / Arc:** `chrome://extensions`
   - **Brave:** `brave://extensions`
   - **Edge:** `edge://extensions`
2. Enable **Developer mode** (top-right toggle).
3. Click **Load unpacked** and select:
   ```
   PrismCamStudio/BrowserExtension/dist/chrome
   ```
4. Pin **PrismCam Studio Virtual Camera** to your toolbar and click **Open Virtual Camera Test Page** to verify!

---

## Install on Firefox (128+)

### Option A — Quick Test Install (Temporary Add-on)
1. Open `about:debugging#/runtime/this-firefox` in Firefox.
2. Click **Load Temporary Add-on…**.
3. Select `PrismCamStudio/BrowserExtension/dist/firefox/manifest.json`.
4. Open the extension popup and click **Open Virtual Camera Test Page**.

*(Note: Temporary add-ons remain loaded until Firefox restarts.)*

### Option B — Permanent Install (Free 2-Minute Mozilla Unlisted Self-Signing)
Firefox Release requires permanently installed add-ons to be signed by Mozilla. Mozilla provides **free automated unlisted signing** (private to you, not published on the store):

1. Run `./BrowserExtension/build_extensions.sh` to generate `BrowserExtension/dist/prismcam-firefox.zip`.
2. Sign in to [Mozilla Add-on Developer Hub](https://addons.mozilla.org/developers/) (free Mozilla account).
3. Click **Submit a New Add-on** → choose **On your own** *(unlisted / self-distributed)*.
4. Upload `BrowserExtension/dist/prismcam-firefox.zip`.
   - Automated checks typically finish in ~1–2 minutes and generate a signed `.xpi` file.
5. Download the signed `.xpi` file and drag-and-drop it into Firefox (or install via `about:addons` → gear icon → **Install Add-on From File…**).
6. In `about:addons` → **PrismCam Studio Virtual Camera** → **Permissions**, ensure access to `127.0.0.1` / `localhost` is enabled.

---

## Using in Video Calls

1. Open **PrismCam Studio** on macOS and confirm its local broadcast server is active on port `8900` (the extension popup shows a green **Connected · Port 8900** badge with a live preview).
2. Reload your meeting tab (Google Meet, Zoom Web, Microsoft Teams, Discord, StreamYard).
3. Open **Camera Settings** and choose **`PrismCam Studio Virtual Camera`** (or enable **Use as Default Browser Camera** in the popup).
4. Note: When a site requests both camera and microphone, your real microphone audio is automatically combined with PrismCam Studio's video stream.
