---
name: prismcam-studio-director
description: Closed-loop AI cinematographer skill for PrismCam Studio's native Local MCP server. Lets Claude Desktop, Cursor, Antigravity, or any MCP client visually inspect your live camera, tune Metal color grading + UVC hardware focus/exposure + studio blur, and verify the updated result.
---

# PrismCam Studio — AI Studio Director Skill

Use this skill when the user asks you to optimize their camera picture, lighting, color balance, focus stability, background blur, or scene preset in **PrismCam Studio** on Apple Silicon macOS.

## Prerequisites
1. Enable **Local AI Bridge (MCP)** inside PrismCam Studio (**Layers & FX → AI Studio Director → Optimize → Enable Local AI Bridge**).
2. Connect the local stdio MCP server (zero secrets in config — authenticates strictly over PrismCam Studio's private `0600` Unix domain socket using macOS Keychain):
   ```json
   {
     "mcpServers": {
       "prismcam-studio": {
         "command": "/Applications/PrismCam Studio.app/Contents/MacOS/PrismCam Studio",
         "args": ["--mcp-bridge"]
       }
     }
   }
   ```

## Closed-Loop Optimization Workflow
1. **Inspect State & Capture Live Frame**:
   - Call `prismcam_get_picture_state` to inspect current exposure, contrast, white balance, sharpness, studio lighting, background blur, hardware settings, and scene presets.
   - Call `prismcam_capture_snapshot` to visually inspect the user's live camera frame.
2. **Diagnose Real Issues**:
   - Check face exposure vs. background (backlighting, dark shadows, clipped highlights).
   - Check color cast (warm yellow tungsten room vs. cool blue monitor cast vs. green fluorescent tint).
   - Check focus sharpness / hunting, contrast flatness, and framing height.
3. **Apply Subtle, Natural Studio Adjustments**:
   - Call `prismcam_apply_picture_look` with realistic, flattering adjustments (prefer natural studio looks over extreme filters; set `lockAutoFocus: true` only when focus looks soft or hunting).
4. **Visually Verify**:
   - Call `prismcam_capture_snapshot` again to inspect the rendered result.
   - If any residual tint, blown highlight, or underexposure remains, do one quick refinement call to `prismcam_apply_picture_look`.
5. **Coach the User**:
   - Give a brief summary of what changed plus 2–3 practical physical tips (desk lamp angle, backlight/blinds, or camera eye-level) that sliders alone can't fix.
