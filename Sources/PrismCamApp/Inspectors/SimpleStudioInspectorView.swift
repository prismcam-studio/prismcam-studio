import SwiftUI
import AppKit
import UniformTypeIdentifiers
import PrismCamCore
import PrismCamRender
import PrismCamVirtualCam

/// Focused Simple Mode inspector organized strictly around everyday video calls and presentations:
/// 1. Camera & Virtual Camera (device picker, honest status, Check Setup, Privacy Hold)
/// 2. Present (single primary Share Window/Screen or Return to Camera CTA, layouts, 1080p auto-size, pen)
/// 3. Look & Background (Virtual Background, Exposure/Warmth, inline Auto-Tune + Undo, .cube LUT)
public struct SimpleStudioInspectorView: View {
    @ObservedObject private var engine: StudioEngine
    @State private var lutErrorMessage: String?

    public init(engine: StudioEngine) {
        self.engine = engine
    }

    private var activeSceneScreenSourceIndex: Int? {
        guard let preset = engine.editingPreset else { return nil }
        let visibleIDs = Set(preset.layers.filter(\.isVisible).map(\.sourceID))
        return engine.project.sources.firstIndex(where: { src in
            visibleIDs.contains(src.id) &&
            (src.kind == .screenDisplay || src.kind == .appWindow || src.kind == .screenRegion)
        })
    }

    public var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                if !engine.lostSourceAlerts.isEmpty {
                    lostSourceAlertsSection
                }

                cameraAndVirtualCamCard
                presentationCard

                if let camLayer = engine.primaryCameraLayerBinding {
                    lookAndBackgroundCard(camLayer)
                }
            }
            .padding(12)
        }
    }

    // MARK: - Lost Source Privacy Recovery Banner (FIX-01)

    private var lostSourceAlertsSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(engine.lostSourceAlerts) { alert in
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 6) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                        Text("\(alert.sourceName) unavailable")
                            .font(.system(size: 11.5, weight: .semibold))
                        Spacer()
                        Button {
                            engine.dismissLostSourceAlert(sourceID: alert.sourceID)
                        } label: {
                            Image(systemName: "xmark")
                                .font(.system(size: 9.5, weight: .bold))
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                    }

                    Text("\(alert.missingTargetLabel) closed or disconnected. Output paused to protect privacy.")
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)

                    if !alert.candidates.isEmpty {
                        ForEach(alert.candidates.prefix(3)) { candidate in
                            Button {
                                engine.confirmSourceReplacement(sourceID: alert.sourceID, candidate: candidate)
                            } label: {
                                HStack {
                                    Text("Switch to \(candidate.label)")
                                        .font(.system(size: 10.5, weight: .medium))
                                        .lineLimit(1)
                                    Spacer()
                                }
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        }
                    }
                }
                .padding(10)
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(Color.orange.opacity(0.10))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(Color.orange.opacity(0.35), lineWidth: 1)
                )
            }
        }
    }

    // MARK: - 1. Camera & Virtual Camera

    private var cameraAndVirtualCamCard: some View {
        let activeCameraSourceID = engine.primaryCameraLayerBinding?.wrappedValue.sourceID
        let webcamIndex = activeCameraSourceID.flatMap { sid in
            engine.project.sources.firstIndex(where: { $0.id == sid && $0.kind == .webcam })
        } ?? engine.project.sources.firstIndex(where: { $0.kind == .webcam })
        let vcamStatus = engine.telemetry.virtualCameraViewerStatus

        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Camera & Virtual Camera")
                    .font(.system(size: 12, weight: .semibold))
                Spacer()
                HStack(spacing: 5) {
                    Circle()
                        .fill(vcamDotColor(vcamStatus))
                        .frame(width: 7, height: 7)
                    Text(engine.project.virtualCameraEnabled ? vcamStatus.shortLabel : "Camera Off")
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(.secondary)
                }
            }

            if let camIdx = webcamIndex, !engine.cameras.isEmpty {
                HStack(spacing: 8) {
                    Text("Camera")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.secondary)
                    Spacer()
                    Picker("Camera", selection: Binding(
                        get: { engine.project.sources[camIdx].deviceUniqueID ?? engine.cameras.first?.uniqueID ?? "" },
                        set: { newID in
                            engine.project.sources[camIdx].deviceUniqueID = newID
                            engine.applySavedDeviceLookPresetIfAvailable(for: engine.project.sources[camIdx].id)
                            engine.syncAllSources()
                        }
                    )) {
                        ForEach(engine.cameras) { cam in
                            Text(cam.name).tag(cam.uniqueID)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.menu)
                    .controlSize(.small)
                    .frame(maxWidth: 220)
                }
            }

            // Active Microphone & Virtual Audio Routing summary with missing-device warning (FIX-09)
            activeAudioCallSummaryRow

            HStack(spacing: 8) {
                Button {
                    Task { await engine.runSetupCheck() }
                } label: {
                    HStack(spacing: 5) {
                        if engine.isRunningSetupCheck {
                            ProgressView()
                                .controlSize(.mini)
                        }
                        Text(engine.isRunningSetupCheck ? "Checking…" : "Check Setup")
                            .font(.system(size: 11, weight: .medium))
                    }
                    .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(engine.isRunningSetupCheck)

                Button {
                    engine.togglePrivacyHold()
                } label: {
                    Label(
                        engine.isPrivacyHoldActive ? "Resume \(engine.currentHoldResumeDestinationLabel)" : "Privacy Hold",
                        systemImage: engine.isPrivacyHoldActive ? "play.fill" : "eye.slash"
                    )
                    .font(.system(size: 11, weight: .medium))
                    .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .tint(engine.isPrivacyHoldActive ? .orange : nil)
                .controlSize(.small)
            }

            if let readinessWarn = engine.cameraReadinessHoldWarning, engine.isPrivacyHoldActive {
                VStack(alignment: .leading, spacing: 6) {
                    Text(readinessWarn)
                        .font(.system(size: 10))
                        .foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                    Button("Resume Anyway (Audio & Output)") {
                        engine.togglePrivacyHold()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(Color.orange.opacity(0.10))
                )
            }

            if engine.telemetry.virtualCameraState == .needsApproval {
                VStack(alignment: .leading, spacing: 6) {
                    Text(engine.virtualCamStatusMessage.isEmpty
                         ? "Enable FocalBay Virtual Camera in System Settings → Camera Extensions, then relaunch FocalBay once if needed."
                         : engine.virtualCamStatusMessage)
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    HStack(spacing: 6) {
                        Button {
                            VirtualCameraController.openCameraExtensionsSettings()
                        } label: {
                            Label("Open Settings", systemImage: "gearshape")
                                .font(.system(size: 10.5, weight: .medium))
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)

                        Button {
                            Task { await engine.relaunchApplication() }
                        } label: {
                            Label("Relaunch", systemImage: "arrow.clockwise")
                                .font(.system(size: 10.5, weight: .medium))
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                }
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(Color.orange.opacity(0.10))
                )
            } else if engine.telemetry.virtualCameraState == .bridgeReady && engine.virtualCamera.isExtensionBundled {
                HStack(spacing: 8) {
                    Text(engine.virtualCamStatusMessage.isEmpty
                         ? "Virtual Camera disconnected — relaunch to reconnect."
                         : engine.virtualCamStatusMessage)
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Button("Relaunch") {
                        Task { await engine.relaunchApplication() }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(Color.orange.opacity(0.08))
                )
            }

            if let check = engine.lastSetupCheckResult {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 6) {
                        Image(systemName: check.passed ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                            .font(.system(size: 11))
                            .foregroundStyle(check.passed ? .green : .orange)
                        Text(check.summary)
                            .font(.system(size: 10.5, weight: .medium))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    ForEach(check.guidance, id: \.self) { tip in
                        Text("• \(tip)")
                            .font(.system(size: 10))
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if !check.passed && check.virtualCameraStatus == .disconnected && engine.telemetry.virtualCameraState != .needsApproval {
                        Button {
                            VirtualCameraController.openCameraExtensionsSettings()
                        } label: {
                            Label("Open Camera Extensions Settings", systemImage: "gearshape")
                                .font(.system(size: 10.5, weight: .medium))
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .padding(.top, 2)
                    }
                }
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill((check.passed ? Color.green : Color.orange).opacity(0.10))
                )
            }
        }
        .padding(12)
        .background(cardBackground)
    }

    /// Compact active microphone & virtual audio destination summary with missing-device warning (`FIX-09`).
    private var activeAudioCallSummaryRow: some View {
        let selectedMicUID = engine.project.activeMicrophoneDeviceUniqueID
        let matchedMic = selectedMicUID.flatMap { uid in engine.microphones.first(where: { $0.uniqueID == uid }) }
        let micMissing = (selectedMicUID != nil && !selectedMicUID!.isEmpty && matchedMic == nil && !engine.microphones.isEmpty)
        let micDisplayName = matchedMic?.name ?? (micMissing ? "Selected mic unavailable" : (engine.microphones.first?.name ?? "System Default"))

        let routingOn = engine.project.virtualAudioRoutingEnabled
        let selectedOutUID = engine.project.virtualAudioOutputUID
        let matchedOut = selectedOutUID.flatMap { uid in engine.audioOutputDevices.first(where: { $0.uid == uid }) }
        let outMissing = routingOn && (selectedOutUID != nil && !selectedOutUID!.isEmpty && matchedOut == nil && !engine.audioOutputDevices.isEmpty)

        return VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                Image(systemName: micMissing ? "exclamationmark.triangle.fill" : "mic.fill")
                    .font(.system(size: 10))
                    .foregroundStyle(micMissing ? .orange : .secondary)
                Text("Mic: \(micDisplayName)")
                    .font(.system(size: 10.5))
                    .foregroundStyle(micMissing ? .orange : .secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer()
                if routingOn, let outName = matchedOut?.name {
                    Text("→ \(outName)")
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
            }
            if outMissing {
                HStack(spacing: 5) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 9.5))
                        .foregroundStyle(.orange)
                    Text("Virtual audio destination disconnected — pick a device in Pro → Audio.")
                        .font(.system(size: 9.5))
                        .foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    // MARK: - 2. Present (Single Primary CTA Above the Fold)

    private var presentationCard: some View {
        let isPresenting = activeSceneScreenSourceIndex != nil

        return VStack(alignment: .leading, spacing: 10) {
            Text("Present")
                .font(.system(size: 12, weight: .semibold))

            if isPresenting {
                HStack(spacing: 8) {
                    Button {
                        engine.returnToCameraScene()
                    } label: {
                        Label("Return to Camera", systemImage: "video.fill")
                            .font(.system(size: 11.5, weight: .semibold))
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.regular)

                    shareSourceMenu(isPrimary: false)
                }
            } else {
                shareSourceMenu(isPrimary: true)
            }

            let layouts: [(title: String, icon: String, tpl: LayoutTemplate)] = [
                ("Single", "rectangle", .singleFull),
                ("PiP", "pip.fill", .pipBottomRight),
                ("Split", "rectangle.split.2x1", .splitHorizontal),
                ("Bubble", "person.crop.circle", .presenterBubble)
            ]
            HStack(spacing: 6) {
                ForEach(layouts, id: \.tpl) { item in
                    Button {
                        engine.applyLayoutTemplate(item.tpl)
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: item.icon)
                                .font(.system(size: 10.5))
                            Text(item.title)
                                .font(.system(size: 10.5, weight: .medium))
                        }
                        .frame(maxWidth: .infinity)
                        .frame(height: 28)
                        .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                    }
                    .buttonStyle(.plain)
                }
            }

            if let scrIdx = activeSceneScreenSourceIndex,
               engine.project.sources.indices.contains(scrIdx) {
                Toggle("Auto-size presentation to 1080p", isOn: Binding(
                    get: { engine.project.sources[scrIdx].autoFit1080p },
                    set: { newVal in
                        engine.project.sources[scrIdx].autoFit1080p = newVal
                        engine.syncAllSources()
                    }
                ))
                .toggleStyle(.switch)
                .controlSize(.mini)
                .font(.system(size: 11.5))
            }

            HStack {
                Toggle("Live Pen", isOn: Binding(
                    get: { engine.isCanvasDrawModeActive },
                    set: { enabled in
                        engine.isCanvasDrawModeActive = enabled
                        if enabled {
                            engine.project.overlays.annotationEnabled = true
                        }
                    }
                ))
                .toggleStyle(.switch)
                .controlSize(.mini)
                .font(.system(size: 11.5))

                Spacer()

                if !engine.project.overlays.annotations.isEmpty {
                    Button("Clear Drawing") {
                        engine.project.overlays.annotations.removeAll()
                    }
                    .buttonStyle(.borderless)
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(.secondary)
                }
            }
        }
        .padding(12)
        .background(cardBackground)
    }

    @ViewBuilder
    private func shareSourceMenu(isPrimary: Bool) -> some View {
        Menu {
            if !engine.displays.isEmpty {
                Section("Displays") {
                    ForEach(engine.displays) { display in
                        Button("\(display.name) (\(display.width)×\(display.height))") {
                            engine.shareScreenWithPresenterBubble(displayID: display.displayID)
                        }
                    }
                }
            } else {
                Button("Share Primary Display") {
                    engine.shareScreenWithPresenterBubble()
                }
            }

            if !engine.windows.isEmpty {
                Section("Open Windows") {
                    ForEach(engine.windows.prefix(12)) { win in
                        let title = win.title.isEmpty ? win.appName : "\(win.appName) — \(win.title)"
                        Button(title) {
                            engine.shareScreenWithPresenterBubble(window: win)
                        }
                    }
                }
            }

            Divider()

            Button("Refresh Windows & Displays") {
                Task { await engine.refreshDevicesAndScreens(allowScreenPermissionProbe: true) }
            }
        } label: {
            Label(
                isPrimary ? "Share Window or Screen" : "Switch…",
                systemImage: "rectangle.inset.filled.and.person.filled"
            )
            .font(.system(size: 11.5, weight: .semibold))
            .frame(maxWidth: isPrimary ? .infinity : nil)
        }
        .menuStyle(.borderedButton)
        .tint(isPrimary ? .accentColor : nil)
        .controlSize(.regular)
    }

    // MARK: - 3. Look & Background

    private func lookAndBackgroundCard(_ layer: Binding<SceneLayer>) -> some View {
        let mode = layer.wrappedValue.virtualBackground.mode
        let color = layer.wrappedValue.color
        let lutPath = color.customLUTPath?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let hasLUT = !lutPath.isEmpty
        let quickModes: [(label: String, mode: VirtualBackgroundMode)] = [
            ("Off", .off),
            ("Blur", .blur),
            ("Studio", .builtInStudio),
            ("Cutout", .remove)
        ]

        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Look & Background")
                    .font(.system(size: 12, weight: .semibold))
                Text("· \(layer.wrappedValue.name)")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer()
                if !color.isIdentity {
                    Button("Reset Look") {
                        layer.color.wrappedValue = ColorAdjustment()
                        lutErrorMessage = nil
                    }
                    .buttonStyle(.borderless)
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(Color.accentColor)
                }
            }

            // Virtual Background Mode Strip
            HStack(spacing: 6) {
                ForEach(quickModes, id: \.mode) { item in
                    let selected = mode == item.mode
                    Button {
                        layer.virtualBackground.mode.wrappedValue = item.mode
                    } label: {
                        Text(item.label)
                            .font(.system(size: 11, weight: selected ? .semibold : .medium))
                            .frame(maxWidth: .infinity)
                            .frame(height: 28)
                            .background(
                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    .fill(selected ? Color.accentColor : Color.primary.opacity(0.06))
                            )
                            .foregroundStyle(selected ? .white : .primary)
                    }
                    .buttonStyle(.plain)
                }
            }

            if mode == .blur {
                simpleSlider(
                    title: "Blur Strength",
                    value: layer.virtualBackground.blurRadius,
                    range: 2.0...36.0,
                    formatted: "\(Int(layer.wrappedValue.virtualBackground.blurRadius.rounded())) px"
                )
            } else if mode == .builtInStudio {
                HStack(spacing: 8) {
                    Text("Backdrop")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                    Spacer()
                    Picker("Studio Backdrop", selection: layer.virtualBackground.builtInBackdrop) {
                        ForEach(BuiltInBackdropStyle.allCases) { style in
                            Text(style.rawValue).tag(style)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.menu)
                    .controlSize(.small)
                }
            }

            Divider()

            // Inline 1-Click On-Device Auto-Tune + Live Before/After + Undo (no modal, no JSON copy/paste!)
            let boundLayerID = layer.wrappedValue.id
            HStack(spacing: 6) {
                Button {
                    _ = engine.runOnDeviceFaceAwareAutoTune(goal: .naturalStudio, targetLayerID: boundLayerID)
                } label: {
                    Label("Auto-Tune", systemImage: "slider.horizontal.below.square.and.square.filled")
                        .font(.system(size: 11, weight: .medium))
                }
                .buttonStyle(.bordered)
                .controlSize(.small)

                if engine.canRevertAILook {
                    Toggle("Before", isOn: Binding(
                        get: { engine.isComparingOriginalLook },
                        set: { engine.setCompareOriginalLook($0, targetLayerID: boundLayerID) }
                    ))
                    .toggleStyle(.button)
                    .controlSize(.small)
                    .font(.system(size: 10.5, weight: .medium))

                    Button {
                        engine.revertAILookRecipe(targetLayerID: boundLayerID)
                    } label: {
                        Image(systemName: "arrow.uturn.backward")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .help("Undo Auto-Tune")
                }

                Spacer()

                Button("Save for Camera") {
                    engine.saveDeviceLookPresetForActiveCamera(targetLayerID: boundLayerID)
                }
                .buttonStyle(.borderless)
                .font(.system(size: 10.5, weight: .medium))
                .foregroundStyle(.secondary)
            }

            HStack(spacing: 8) {
                Text("Preset")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                Spacer()
                Picker("Studio Look", selection: layer.color.filterPreset) {
                    ForEach(VideoFilterPreset.allCases) { preset in
                        Text(preset.rawValue).tag(preset)
                    }
                }
                .labelsHidden()
                .pickerStyle(.menu)
                .controlSize(.small)
            }

            simpleSlider(
                title: "Exposure",
                value: layer.color.exposure,
                range: -1.5...1.5,
                formatted: String(format: "%+.2f", color.exposure)
            )

            simpleSlider(
                title: "Warmth",
                value: layer.color.temperature,
                range: -1.0...1.0,
                formatted: String(format: "%+.2f", color.temperature)
            )

            if hasLUT {
                HStack(spacing: 6) {
                    Image(systemName: "cube.transparent")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                    Text(URL(fileURLWithPath: lutPath).lastPathComponent)
                        .font(.system(size: 11, weight: .medium, design: .monospaced))
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer()
                    Button("Change…") { pickCubeLUT(into: layer) }
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                    Button {
                        layer.color.customLUTPath.wrappedValue = nil
                        lutErrorMessage = nil
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                }

                simpleSlider(
                    title: "LUT Intensity",
                    value: layer.color.customLUTIntensity,
                    range: 0.0...1.0,
                    formatted: "\(Int((color.customLUTIntensity * 100).rounded()))%"
                )
            } else {
                HStack {
                    Text("3D LUT (.cube)")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("Import .cube…") {
                        pickCubeLUT(into: layer)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
            }

            if let lutErrorMessage {
                Text(lutErrorMessage)
                    .font(.system(size: 10))
                    .foregroundStyle(.red)
            }

            Button {
                engine.openProTab(.background)
            } label: {
                HStack(spacing: 4) {
                    Text("Custom Image, Video & Chroma Key")
                        .font(.system(size: 10.5, weight: .medium))
                    Image(systemName: "chevron.right")
                        .font(.system(size: 9, weight: .semibold))
                }
                .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
        }
        .padding(12)
        .background(cardBackground)
    }

    // MARK: - Helpers

    private func vcamDotColor(_ status: VirtualCameraViewerStatus) -> Color {
        guard engine.project.virtualCameraEnabled else { return .secondary }
        switch status {
        case .inUse: return .green
        case .ready, .viewerStatusUnknown: return .blue
        case .stalled: return .orange
        case .disconnected: return .red
        case .off: return .secondary
        }
    }

    private func simpleSlider(title: String, value: Binding<Double>, range: ClosedRange<Double>, formatted: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack {
                Text(title)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                Spacer()
                Text(formatted)
                    .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                    .monospacedDigit()
            }
            Slider(value: value, in: range)
                .controlSize(.small)
        }
    }

    private func pickCubeLUT(into layer: Binding<SceneLayer>) {
        let panel = NSOpenPanel()
        panel.title = "Import Custom 3D LUT (.cube)"
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [UTType(filenameExtension: "cube") ?? .data]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let contents = (try? String(contentsOf: url, encoding: .utf8))
            ?? (try? String(contentsOf: url, encoding: .isoLatin1))
        guard let text = contents, ColorAndEffectsProcessor.parseCubeLUT(contents: text) != nil else {
            lutErrorMessage = "Could not load \"\(url.lastPathComponent)\". Requires a valid 3D .cube LUT (size 2–65)."
            return
        }
        layer.color.customLUTPath.wrappedValue = url.path
        if layer.wrappedValue.color.customLUTIntensity <= 0.01 {
            layer.color.customLUTIntensity.wrappedValue = 0.85
        }
        lutErrorMessage = nil
        engine.notify("Loaded 3D LUT: \(url.lastPathComponent)")
    }

    private var cardBackground: some View {
        RoundedRectangle(cornerRadius: 8, style: .continuous)
            .fill(Color.primary.opacity(0.04))
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.08), lineWidth: 1)
            )
    }
}
