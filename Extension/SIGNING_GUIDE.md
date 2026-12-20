# Native macOS CoreMediaIO Virtual Camera Signing Guide (Option 2)

This guide turns **PrismCam Studio** into a **system-wide native macOS virtual webcam** (`PrismCam Studio Virtual Camera`) that appears directly inside **Zoom, Google Meet, Microsoft Teams, Chrome, Safari, Firefox, Discord, OBS, and FaceTime** — with **no OBS bridge** and **no browser extension** required.

## Why Apple Signing Is Required
Starting with macOS Sonoma (14+), Apple requires virtual cameras to be **CoreMediaIO Camera System Extensions (`CMIOExtension`)** carrying the `com.apple.developer.system-extension.install` entitlement. macOS refuses to activate unsigned System Extensions.

## Prerequisites
1. **Apple Developer Program Membership** (**\$99 USD / £79 GBP per year**)
   - Enroll at: https://developer.apple.com/programs/enroll/
   - Once approved (usually minutes to 24 hours), find your **10-character Team ID** at:
     https://developer.apple.com/account → **Membership details** → **Team ID** (example: `AB12CD34EF`).
2. **Xcode** (Free)
   - Install from the Mac App Store.
   - Launch Xcode once, accept the license, and sign in under **Xcode → Settings → Accounts** with your Apple Developer Apple ID.
   - Switch active developer tools to Xcode:
     ```bash
     sudo xcode-select -s /Applications/Xcode.app/Contents/Developer
     ```

## One-Command Build, Sign & Install
Run the automated setup script with your 10-character Team ID:

```bash
cd path/to/prismcam-studio
./Extension/setup_and_sign_extension.sh YOUR_TEAM_ID
```

The script automatically:
1. Installs `xcodegen` via Homebrew if needed and generates `Extension/PrismCamStudio.xcodeproj`.
2. Configures both `PrismCam Studio` and `PrismCamExtension` with your Team ID and matching App Group (`<TEAM_ID>.group.com.prismcam.studio`) so `SharedFrameBridge` shares frames across the sandbox cleanly.
3. Builds and code-signs the Release Apple Silicon (`arm64`) app bundle with the embedded `.systemextension`.
4. Copies the signed app to `/Applications/PrismCam Studio.app` (required by macOS for System Extensions) and launches it.

## Activating the Virtual Camera in macOS
1. In **PrismCam Studio**, open the **Stream & Rec** tab → **Virtual Camera (CoreMediaIO)** section.
2. Click **Activate System Extension**.
3. Open **System Settings → General → Login Items & Extensions → Camera Extensions** (or **Privacy & Security**) and enable **PrismCam Studio**.
4. Quit and reopen Chrome, Firefox, Safari, Zoom, or Teams — **`PrismCam Studio Virtual Camera`** will now appear natively in every camera dropdown!

## Tip on Renewal
If you export and notarize a **Developer ID Application** build in Xcode (**Product → Archive → Distribute App → Direct Distribution**) while your Apple Developer membership is active, that notarized app + Camera Extension will continue running on your Mac even if you choose not to renew the membership the following year.
