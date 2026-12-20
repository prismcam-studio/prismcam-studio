# Contributing to PrismCam Studio

Thank you for helping improve **PrismCam Studio**!

## Core Principles

1. **Free & Open Source Forever (GPLv3)** — All contributions are licensed under the [GNU General Public License v3.0](LICENSE). No paywalls, watermarks, or telemetry.
2. **Apple Silicon First** — Keep idle and live CPU low (~4–6% on M-series Macs). Avoid main-thread SwiftUI timers, per-frame CPU pixel copies, or polling loops when hidden/occluded.
3. **Zero Bloat** — Prefer native Apple frameworks (`Metal`, `CoreImage`, `Vision`, `ScreenCaptureKit`, `VideoToolbox`, `AVAudioEngine`, `CoreMediaIO`) over heavy third-party dependencies.

## Development Workflow

```bash
# Run the full Swift Testing suite
./Packaging/run_tests.sh

# Build a local release app bundle
./Packaging/build_app_bundle.sh release

# Verify GPU pipeline with the headless smoke test
"./dist/PrismCam Studio.app/Contents/MacOS/PrismCamStudio" --smoke-test
```

## Pull Request Checklist

- [ ] `./Packaging/run_tests.sh` passes all tests with zero regressions.
- [ ] New render or UI features keep idle/live CPU overhead near zero when inactive.
- [ ] Changes maintain macOS 14+ Apple Silicon (`arm64`) compatibility.
- [ ] No personal Apple Developer Team IDs, certificates, or secrets are committed (`Extension/Local.xcconfig` is gitignored).
