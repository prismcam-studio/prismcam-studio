import SwiftUI
import AppKit
import UniformTypeIdentifiers
import PrismCamCore
import PrismCamMedia

public struct AutomationAndSettingsView: View {
    @ObservedObject var engine: StudioEngine

    private enum Section: String, CaseIterable, Identifiable {
        case motion = "Motion Detection"
        case hotkeys = "Hotkeys"
        case settings = "Studio Settings"
        var id: String { rawValue }
    }

    @State private var selectedSection: Section = .motion
    @State private var showingResetConfirmation = false

    private static let eventTimeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f
    }()

    public init(engine: StudioEngine) {
        self.engine = engine
    }

    public var body: some View {
        VStack(spacing: 0) {
            Picker("Section", selection: $selectedSection) {
                ForEach(Section.allCases) { section in
                    Text(section.rawValue).tag(section)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .padding(.horizontal, 12)
            .padding(.vertical, 10)

            Divider()

            ScrollView {
                VStack(spacing: 12) {
                    switch selectedSection {
                    case .motion:
                        motionDetectionSection
                    case .hotkeys:
                        hotkeysSection
                    case .settings:
                        studioSettingsSection
                    }
                }
                .padding(12)
            }
        }
        .alert("Reset to Starter Studio?", isPresented: $showingResetConfirmation) {
            Button("Reset Workspace", role: .destructive) {
                resetToStarterStudio()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This replaces your current scenes, sources, overlays, audio mixer channels, and RTMP destinations with the default starter studio.")
        }
    }

    // MARK: - Motion Detection Section

    private var motionDetectionSection: some View {
        VStack(spacing: 12) {
            AutomationSectionCard(title: "Motion Detector", systemImage: "figure.walk.motion") {
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Toggle("Enable Motion Detection", isOn: $engine.project.motionDetection.enabled)
                            .font(.subheadline.weight(.semibold))
                            .onChange(of: engine.project.motionDetection.enabled) { _, enabled in
                                if !enabled {
                                    engine.compositor.motionDetector.reset()
                                    engine.motionHistory = []
                                    engine.telemetry.motionIntensityPercent = 0
                                }
                            }
                        Spacer()
                        motionIntensityBadge
                    }

                    // Live Sparkline Graph with Dashed Threshold Line (isolated observer)
                    MotionSparklineLiveView(
                        store: engine.telemetryStore,
                        thresholdPercent: engine.project.motionDetection.thresholdPercent,
                        isEnabled: engine.project.motionDetection.enabled
                    )
                    .frame(height: 92)

                    AutomationSliderRow(
                        label: "Sensitivity",
                        valueText: "\(Int((engine.project.motionDetection.sensitivity * 100).rounded()))%",
                        value: $engine.project.motionDetection.sensitivity,
                        range: 0.05...1.0,
                        step: 0.05
                    )

                    AutomationSliderRow(
                        label: "Trigger Threshold",
                        valueText: String(format: "%.1f%%", engine.project.motionDetection.thresholdPercent),
                        value: $engine.project.motionDetection.thresholdPercent,
                        range: 1.0...50.0,
                        step: 0.5
                    )

                    AutomationSliderRow(
                        label: "Cooldown",
                        valueText: "\(Int(engine.project.motionDetection.cooldownSeconds.rounded())) s",
                        value: $engine.project.motionDetection.cooldownSeconds,
                        range: 1.0...60.0,
                        step: 1.0
                    )
                }
            }

            AutomationSectionCard(title: "Automated Actions", systemImage: "bolt.fill") {
                VStack(alignment: .leading, spacing: 9) {
                    Toggle("Play Alert Sound", isOn: $engine.project.motionDetection.playSoundAlert)
                        .font(.caption)

                    Toggle("Save Snapshot Automatically", isOn: $engine.project.motionDetection.saveSnapshot)
                        .font(.caption)

                    Toggle("Send macOS Desktop Notification", isOn: $engine.project.motionDetection.sendDesktopNotification)
                        .font(.caption)

                    Divider()

                    VStack(alignment: .leading, spacing: 4) {
                        Text("Auto-Switch to Preset")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Picker(
                            "Auto-Switch Preset",
                            selection: $engine.project.motionDetection.switchToPresetID
                        ) {
                            Text("None (Stay on Current Scene)").tag(UUID?.none)
                            ForEach(engine.project.presets) { preset in
                                Text(preset.name).tag(Optional(preset.id))
                            }
                        }
                        .labelsHidden()
                        .controlSize(.small)
                    }

                    VStack(alignment: .leading, spacing: 4) {
                        Text("Optional Webhook URL (HTTP POST JSON)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        TextField(
                            "https://hooks.example.com/prismcam-motion",
                            text: Binding<String>(
                                get: { engine.project.motionDetection.webhookURL ?? "" },
                                set: { newVal in
                                    let trimmed = newVal.trimmingCharacters(in: .whitespacesAndNewlines)
                                    engine.project.motionDetection.webhookURL = trimmed.isEmpty ? nil : trimmed
                                }
                            )
                        )
                        .textFieldStyle(.roundedBorder)
                        .controlSize(.small)
                        .font(.caption.monospaced())
                    }
                }
            }

            AutomationSectionCard(
                title: "Recent Motion Events (\(engine.motionEvents.count))",
                systemImage: "clock.arrow.circlepath",
                headerAccessory: {
                    if !engine.motionEvents.isEmpty {
                        Button("Clear") {
                            engine.motionEvents.removeAll()
                        }
                        .font(.caption)
                        .buttonStyle(.borderless)
                    }
                }
            ) {
                if engine.motionEvents.isEmpty {
                    Text(
                        engine.project.motionDetection.enabled
                            ? "Monitoring live feed. Triggered events will appear here."
                            : "Enable Motion Detection above to log activity and trigger automated studio actions."
                    )
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                } else {
                    VStack(spacing: 6) {
                        ForEach(engine.motionEvents) { event in
                            HStack(spacing: 8) {
                                Text(Self.eventTimeFormatter.string(from: event.timestamp))
                                    .font(.caption2.monospacedDigit())
                                    .foregroundStyle(.secondary)

                                Text(String(format: "%.1f%%", event.intensityPercent))
                                    .font(.caption2.monospacedDigit().weight(.bold))
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                                    .background(Color.orange.opacity(0.18), in: Capsule())
                                    .foregroundStyle(.orange)

                                Text(event.actionSummary)
                                    .font(.caption2)
                                    .lineLimit(1)
                                    .truncationMode(.tail)

                                Spacer(minLength: 4)

                                if let snapPath = event.snapshotPath {
                                    Button {
                                        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: snapPath)])
                                    } label: {
                                        Image(systemName: "photo")
                                            .font(.caption2)
                                    }
                                    .buttonStyle(.borderless)
                                    .help("Reveal motion snapshot in Finder")
                                }
                            }
                            .padding(.horizontal, 8)
                            .padding(.vertical, 6)
                            .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 6))
                        }
                    }
                }
            }
        }
    }

    private var motionIntensityBadge: some View {
        MotionIntensityLiveBadgeView(
            store: engine.telemetryStore,
            isEnabled: engine.project.motionDetection.enabled,
            thresholdPercent: engine.project.motionDetection.thresholdPercent
        )
    }

    // MARK: - Global Hotkeys Section

    private var hotkeysSection: some View {
        AutomationSectionCard(
            title: "Global Hotkeys",
            systemImage: "command.square.fill",
            headerAccessory: {
                Button("Reset Default Hotkeys") {
                    engine.project.hotkeys = HotkeyBinding.defaults
                    engine.hotkeyManager.updateBindings(engine.project.hotkeys)
                    engine.notify("Restored default keyboard shortcuts.")
                }
                .font(.caption.weight(.medium))
                .buttonStyle(.borderless)
            }
        ) {
            VStack(alignment: .leading, spacing: 8) {
                Text("Configure modifier combinations and key characters. App shortcuts work immediately; background global hotkeys require macOS Accessibility permission.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                ForEach(engine.project.hotkeys) { binding in
                    hotkeyRow(for: binding)
                }
            }
        }
    }

    private func hotkeyRow(for binding: HotkeyBinding) -> some View {
        let itemBinding = hotkeyBinding(for: binding.id, fallback: binding)

        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Text(binding.action.rawValue)
                    .font(.caption.weight(.semibold))
                    .lineLimit(1)

                Spacer()

                Text(binding.displayShortcut)
                    .font(.caption.monospaced().weight(.bold))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(
                        RoundedRectangle(cornerRadius: 5)
                            .fill(Color.accentColor.opacity(0.18))
                            .overlay(
                                RoundedRectangle(cornerRadius: 5)
                                    .stroke(Color.accentColor.opacity(0.45), lineWidth: 1)
                            )
                    )
                    .foregroundStyle(Color.accentColor)
            }

            HStack(spacing: 5) {
                modifierPill(
                    "⌃",
                    isOn: Binding(
                        get: { itemBinding.wrappedValue.control },
                        set: { newVal in
                            guard newVal || itemBinding.wrappedValue.command else { return }
                            itemBinding.control.wrappedValue = newVal
                        }
                    ),
                    help: itemBinding.wrappedValue.command ? "Control" : "Control (required unless ⌘ is enabled)"
                )
                modifierPill("⌥", isOn: itemBinding.option, help: "Option")
                modifierPill("⇧", isOn: itemBinding.shift, help: "Shift")
                modifierPill(
                    "⌘",
                    isOn: Binding(
                        get: { itemBinding.wrappedValue.command },
                        set: { newVal in
                            guard newVal || itemBinding.wrappedValue.control else { return }
                            itemBinding.command.wrappedValue = newVal
                        }
                    ),
                    help: itemBinding.wrappedValue.control ? "Command" : "Command (required unless ⌃ is enabled)"
                )

                Spacer()

                Text("Key")
                    .font(.caption2)
                    .foregroundStyle(.secondary)

                TextField(
                    "K",
                    text: Binding<String>(
                        get: { itemBinding.wrappedValue.keyEquivalent.uppercased() },
                        set: { newValue in
                            let filtered = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
                            guard let lastChar = filtered.last else { return }
                            var updated = itemBinding.wrappedValue
                            updated.keyEquivalent = String(lastChar).lowercased()
                            itemBinding.wrappedValue = updated
                        }
                    )
                )
                .textFieldStyle(.roundedBorder)
                .controlSize(.small)
                .font(.caption.monospaced().weight(.bold))
                .multilineTextAlignment(.center)
                .frame(width: 38)
            }

            if !itemBinding.wrappedValue.command && !itemBinding.wrappedValue.control {
                Label("Enable ⌘ or ⌃ — Shift/Option-only global hotkeys are blocked for safety.", systemImage: "exclamationmark.triangle.fill")
                    .font(.caption2)
                    .foregroundStyle(.orange)
            }
        }
        .padding(8)
        .background(
            RoundedRectangle(cornerRadius: 8)
                .fill(Color.primary.opacity(0.04))
                .overlay(
                    RoundedRectangle(cornerRadius: 8)
                        .stroke(Color.primary.opacity(0.08), lineWidth: 1)
                )
        )
    }

    private func modifierPill(_ symbol: String, isOn: Binding<Bool>, help: String) -> some View {
        Button {
            isOn.wrappedValue.toggle()
        } label: {
            Text(symbol)
                .font(.caption.weight(.bold))
                .frame(width: 26, height: 22)
                .background(
                    RoundedRectangle(cornerRadius: 5)
                        .fill(isOn.wrappedValue ? Color.accentColor : Color.primary.opacity(0.07))
                )
                .foregroundStyle(isOn.wrappedValue ? .white : .secondary)
        }
        .buttonStyle(.plain)
        .help(help)
    }

    private func hotkeyBinding(for id: UUID, fallback: HotkeyBinding) -> Binding<HotkeyBinding> {
        Binding(
            get: {
                engine.project.hotkeys.first(where: { $0.id == id }) ?? fallback
            },
            set: { updated in
                if let idx = engine.project.hotkeys.firstIndex(where: { $0.id == id }) {
                    engine.project.hotkeys[idx] = updated
                    engine.hotkeyManager.updateBindings(engine.project.hotkeys)
                }
            }
        )
    }

    // MARK: - Studio Settings & Project Section

    private var studioSettingsSection: some View {
        VStack(spacing: 12) {
            AutomationSectionCard(title: "Studio Profile & Output", systemImage: "gearshape.2.fill") {
                VStack(alignment: .leading, spacing: 10) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Project Name")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        TextField("Studio Project Name", text: $engine.project.name)
                            .textFieldStyle(.roundedBorder)
                            .controlSize(.small)
                    }

                    VStack(alignment: .leading, spacing: 4) {
                        Text("Appearance")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Picker("Appearance", selection: $engine.project.appearance) {
                            ForEach(AppAppearanceMode.allCases) { mode in
                                Text(mode.rawValue).tag(mode)
                            }
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        .controlSize(.small)
                    }

                    Divider()

                    Picker(
                        "Output Resolution",
                        selection: Binding<OutputResolution>(
                            get: { engine.project.resolution },
                            set: { engine.applyResolution($0) }
                        )
                    ) {
                        ForEach(OutputResolution.allCases) { res in
                            Text("\(res.label) (\(res.rawValue))").tag(res)
                        }
                    }
                    .controlSize(.small)
                    .disabled(engine.isRecording || engine.isStreaming)

                    Picker(
                        "Frame Rate",
                        selection: Binding<FrameRateOption>(
                            get: { engine.project.frameRate },
                            set: { engine.applyFrameRate($0) }
                        )
                    ) {
                        ForEach(FrameRateOption.allCases) { fps in
                            Text(fps.label).tag(fps)
                        }
                    }
                    .controlSize(.small)
                    .disabled(engine.isRecording || engine.isStreaming)

                    if engine.isRecording || engine.isStreaming {
                        Text("Stop recording and live streaming to change canvas resolution or frame rate.")
                            .font(.caption2)
                            .foregroundStyle(.orange)
                    }

                    Divider()

                    VStack(alignment: .leading, spacing: 3) {
                        Toggle("Auto-Match Output Resolution", isOn: $engine.project.autoMatchOutputResolution)
                            .font(.caption.weight(.medium))
                        Text("Steps 4K canvases down to 1080p during preview & 1080p calls (~4× less memory), jumping to full 4K automatically for recording, Clean Feed, or 4K apps.")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }

            AutomationSectionCard(title: "Software Updates", systemImage: "arrow.down.circle.fill") {
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("PrismCam Studio v\(AppUpdateChecker.currentAppVersion())")
                                .font(.caption.weight(.semibold))
                            Text(engine.updateStatusText)
                                .font(.caption2)
                                .foregroundStyle(engine.availableUpdate != nil ? .green : .secondary)
                        }
                        Spacer()
                        Button {
                            Task { await engine.checkForUpdates(userInitiated: true) }
                        } label: {
                            if engine.isCheckingForUpdates {
                                ProgressView()
                                    .controlSize(.small)
                            } else {
                                Text("Check for Updates")
                            }
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .disabled(engine.isCheckingForUpdates)
                    }

                    if let update = engine.availableUpdate {
                        Button {
                            engine.showingUpdateSheet = true
                        } label: {
                            Label("View & Download \(update.tagName)", systemImage: "arrow.down.circle.fill")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(.green)
                        .controlSize(.small)
                    }
                }
            }

            AutomationSectionCard(title: "Workspace Persistence", systemImage: "externaldrive.fill") {
                VStack(spacing: 8) {
                    Button {
                        engine.saveProjectQuietly()
                        engine.notify("Workspace saved.")
                    } label: {
                        Label("Save Workspace Now", systemImage: "square.and.arrow.down.fill")
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 5)
                    }
                    .buttonStyle(.borderedProminent)

                    HStack(spacing: 8) {
                        Button {
                            exportProjectPanel()
                        } label: {
                            Label("Export Project…", systemImage: "square.and.arrow.up")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.bordered)

                        Button {
                            importProjectPanel()
                        } label: {
                            Label("Import Project…", systemImage: "tray.and.arrow.down")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.bordered)
                    }
                    .controlSize(.small)

                    Divider()

                    Button(role: .destructive) {
                        showingResetConfirmation = true
                    } label: {
                        Label("Reset to Starter Studio", systemImage: "arrow.counterclockwise")
                            .frame(maxWidth: .infinity)
                    }
                    .controlSize(.small)
                    .buttonStyle(.bordered)
                    .tint(.red)
                }
            }

            AutomationSectionCard(title: "Local AI Bridge (MCP)", systemImage: "cpu") {
                VStack(alignment: .leading, spacing: 8) {
                    Toggle(
                        "Enable Private Local MCP Socket",
                        isOn: Binding(
                            get: { engine.project.mcpServerEnabled },
                            set: { engine.setMCPServerEnabled($0) }
                        )
                    )
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    .font(.caption.weight(.semibold))

                    Text("Lets Claude Desktop, Cursor, or Antigravity tune camera settings and switch scenes over a private local Unix socket with Keychain auth and one-time pairing approval. Off by default.")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)

                    if let connected = engine.activeMCPClientName {
                        HStack {
                            Text("Connected: \(connected)")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.green)
                            Spacer()
                            Button("Disconnect") {
                                engine.disconnectActiveMCPSessions()
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.mini)
                        }
                    }

                    HStack(spacing: 6) {
                        Button("Connect Claude Desktop") {
                            engine.installIntoClaudeDesktopConfig()
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)

                        Button("Copy MCP Config") {
                            let execPath = Bundle.main.executableURL?.path ?? "/Applications/PrismCam Studio.app/Contents/MacOS/PrismCam Studio"
                            let snippet = LocalMCPServer.claudeDesktopConfigSnippet(
                                executablePath: execPath,
                                port: engine.project.mcpServerPort
                            )
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(snippet, forType: .string)
                            engine.notify("Copied MCP config (Keychain-authenticated, zero plaintext secrets).")
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                }
            }

            AutomationSectionCard(title: "Engine Telemetry", systemImage: "cpu") {
                EngineTelemetryLiveRowsView(
                    store: engine.telemetryStore,
                    sourceCount: engine.project.sources.count,
                    presetCount: engine.project.presets.count
                )
            }
        }
    }

    private func telemetryRow(_ label: String, value: String) -> some View {
        HStack {
            Text(label)
                .font(.caption2)
                .foregroundStyle(.secondary)
            Spacer()
            Text(value)
                .font(.caption2.monospacedDigit().weight(.medium))
                .lineLimit(1)
                .truncationMode(.middle)
        }
    }

    // MARK: - Project File Actions

    private func exportProjectPanel() {
        let panel = NSSavePanel()
        panel.title = "Export PrismCam Studio Project"
        panel.allowedContentTypes = [.json]
        let safeName = engine.project.name
            .replacingOccurrences(of: "/", with: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        panel.nameFieldStringValue = "\(safeName.isEmpty ? "PrismCamStudio" : safeName).prismcam.json"

        if panel.runModal() == .OK, let url = panel.url {
            do {
                try engine.exportProject(to: url)
            } catch {
                engine.notify("Export failed: \(error.localizedDescription)")
            }
        }
    }

    private func importProjectPanel() {
        let panel = NSOpenPanel()
        panel.title = "Import PrismCam Studio Project"
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [.json]

        if panel.runModal() == .OK, let url = panel.url {
            do {
                try engine.importProject(from: url)
                engine.selectedSourceID = engine.project.sources.first?.id
                engine.selectedLayerID = engine.activePreset?.layers.first?.id
            } catch {
                engine.notify("Import failed: \(error.localizedDescription)")
            }
        }
    }

    private func resetToStarterStudio() {
        let firstCam = engine.cameras.first
        let starter = StudioProject.makeStarterProject(
            defaultCameraID: firstCam?.uniqueID,
            defaultCameraName: firstCam?.name ?? "FaceTime / Default Webcam"
        )
        engine.project = starter
        engine.applyResolution(starter.resolution)
        engine.applyFrameRate(starter.frameRate)
        engine.syncAllSources()
        engine.syncAudioChannels()
        engine.hotkeyManager.updateBindings(starter.hotkeys)
        engine.selectedSourceID = starter.sources.first?.id
        engine.selectedLayerID = starter.presets.first?.layers.first?.id
        engine.motionEvents = []
        engine.motionHistory = []
        engine.compositor.motionDetector.reset()
        engine.saveProjectQuietly()
        engine.notify("Reset workspace to Starter Studio.")
    }
}

// MARK: - Motion Sparkline Canvas

private struct MotionSparklineView: View {
    let history: [Double]
    let thresholdPercent: Double
    let isEnabled: Bool

    var body: some View {
        ZStack(alignment: .topLeading) {
            RoundedRectangle(cornerRadius: 8)
                .fill(Color.black.opacity(0.32))
                .overlay(
                    RoundedRectangle(cornerRadius: 8)
                        .stroke(Color.primary.opacity(0.10), lineWidth: 1)
                )

            Canvas { context, size in
                let padTop: CGFloat = 8
                let padBottom: CGFloat = 8
                let padLeft: CGFloat = 6
                let padRight: CGFloat = 6
                let plotW = max(1, size.width - padLeft - padRight)
                let plotH = max(1, size.height - padTop - padBottom)

                let maxSample = history.max() ?? 0
                let yMax = min(100.0, max(25.0, max(thresholdPercent * 1.45, maxSample * 1.15)))

                func yPos(for percent: Double) -> CGFloat {
                    let clamped = min(max(percent, 0.0), yMax)
                    let frac = clamped / yMax
                    return padTop + plotH * CGFloat(1.0 - frac)
                }

                // Subtle horizontal reference grid lines (25%, 50%, 75%)
                for fraction in [0.25, 0.5, 0.75] {
                    let y = padTop + plotH * CGFloat(fraction)
                    var gridPath = Path()
                    gridPath.move(to: CGPoint(x: padLeft, y: y))
                    gridPath.addLine(to: CGPoint(x: size.width - padRight, y: y))
                    context.stroke(
                        gridPath,
                        with: .color(Color.white.opacity(0.06)),
                        lineWidth: 1
                    )
                }

                // Motion history polyline & gradient fill
                if history.count >= 2 {
                    let count = history.count
                    let stepX = plotW / CGFloat(max(1, count - 1))
                    var linePath = Path()
                    for (idx, val) in history.enumerated() {
                        let pt = CGPoint(x: padLeft + CGFloat(idx) * stepX, y: yPos(for: val))
                        if idx == 0 {
                            linePath.move(to: pt)
                        } else {
                            linePath.addLine(to: pt)
                        }
                    }

                    var fillPath = linePath
                    fillPath.addLine(to: CGPoint(x: padLeft + CGFloat(count - 1) * stepX, y: padTop + plotH))
                    fillPath.addLine(to: CGPoint(x: padLeft, y: padTop + plotH))
                    fillPath.closeSubpath()

                    let latestExceeded = (history.last ?? 0) >= thresholdPercent
                    let strokeColor: Color = isEnabled ? (latestExceeded ? .red : .cyan) : .gray
                    let fillGradient = Gradient(colors: [
                        strokeColor.opacity(0.35),
                        strokeColor.opacity(0.03)
                    ])
                    context.fill(
                        fillPath,
                        with: .linearGradient(
                            fillGradient,
                            startPoint: CGPoint(x: 0, y: padTop),
                            endPoint: CGPoint(x: 0, y: padTop + plotH)
                        )
                    )
                    context.stroke(
                        linePath,
                        with: .color(strokeColor),
                        style: StrokeStyle(lineWidth: 2.0, lineCap: .round, lineJoin: .round)
                    )
                } else if let single = history.first {
                    let y = yPos(for: single)
                    let dotRect = CGRect(x: size.width - padRight - 4, y: y - 3, width: 6, height: 6)
                    context.fill(Path(ellipseIn: dotRect), with: .color(.cyan))
                }

                // Horizontal dashed threshold line
                let threshY = yPos(for: thresholdPercent)
                var threshPath = Path()
                threshPath.move(to: CGPoint(x: padLeft, y: threshY))
                threshPath.addLine(to: CGPoint(x: size.width - padRight, y: threshY))
                context.stroke(
                    threshPath,
                    with: .color(Color.orange.opacity(0.9)),
                    style: StrokeStyle(lineWidth: 1.4, dash: [5, 4])
                )
            }

            HStack {
                Text(isEnabled ? "LIVE MOTION" : "PAUSED")
                    .font(.system(size: 9, weight: .bold, design: .monospaced))
                    .foregroundStyle(isEnabled ? .cyan : .secondary)
                Spacer()
                Text(String(format: "THRESH %.1f%%", thresholdPercent))
                    .font(.system(size: 9, weight: .bold, design: .monospaced))
                    .foregroundStyle(.orange)
            }
            .padding(.horizontal, 8)
            .padding(.top, 5)
        }
    }
}

// MARK: - Private Reusable Components

private struct AutomationSectionCard<HeaderAccessory: View, Content: View>: View {
    let title: String
    let systemImage: String
    let headerAccessory: () -> HeaderAccessory
    let content: () -> Content

    init(
        title: String,
        systemImage: String,
        @ViewBuilder headerAccessory: @escaping () -> HeaderAccessory = { EmptyView() },
        @ViewBuilder content: @escaping () -> Content
    ) {
        self.title = title
        self.systemImage = systemImage
        self.headerAccessory = headerAccessory
        self.content = content
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Image(systemName: systemImage)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.tint)
                Text(title)
                    .font(.caption.weight(.bold))
                    .textCase(.uppercase)
                    .foregroundStyle(.secondary)
                Spacer()
                headerAccessory()
            }
            content()
        }
        .padding(11)
        .background(
            RoundedRectangle(cornerRadius: 10)
                .fill(Color(nsColor: .controlBackgroundColor).opacity(0.65))
                .overlay(
                    RoundedRectangle(cornerRadius: 10)
                        .stroke(Color.primary.opacity(0.09), lineWidth: 1)
                )
        )
    }
}

private struct AutomationSliderRow: View {
    let label: String
    let valueText: String
    @Binding var value: Double
    let range: ClosedRange<Double>
    let step: Double

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text(label)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                Spacer()
                Text(valueText)
                    .font(.caption2.monospacedDigit().weight(.medium))
            }
            Slider(value: $value, in: range, step: step)
                .controlSize(.small)
        }
    }
}

// MARK: - Isolated Motion & Telemetry Live Leaf Views

private struct MotionIntensityLiveBadgeView: View {
    @ObservedObject var store: StudioTelemetryStore
    let isEnabled: Bool
    let thresholdPercent: Double

    var body: some View {
        let intensity = store.telemetry.motionIntensityPercent
        let exceeded = isEnabled && intensity >= thresholdPercent
        HStack(spacing: 4) {
            Circle()
                .fill(isEnabled ? (exceeded ? Color.red : Color.green) : Color.secondary.opacity(0.4))
                .frame(width: 7, height: 7)
            Text(String(format: "%.1f%%", intensity))
                .font(.caption.monospacedDigit().weight(.semibold))
                .foregroundStyle(exceeded ? .red : .secondary)
        }
        .padding(.horizontal, 7)
        .padding(.vertical, 3)
        .background(Color.primary.opacity(0.06), in: Capsule())
    }
}

private struct MotionSparklineLiveView: View {
    @ObservedObject var store: StudioTelemetryStore
    let thresholdPercent: Double
    let isEnabled: Bool

    var body: some View {
        MotionSparklineView(
            history: store.motionHistory,
            thresholdPercent: thresholdPercent,
            isEnabled: isEnabled
        )
    }
}

private struct EngineTelemetryLiveRowsView: View {
    @ObservedObject var store: StudioTelemetryStore
    let sourceCount: Int
    let presetCount: Int

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            row("GPU Renderer", value: store.telemetry.gpuName)
            row("Canvas", value: "\(store.telemetry.outputWidth)×\(store.telemetry.outputHeight) @ \(store.telemetry.targetFPS) fps")
            row("Completed FPS", value: String(format: "%.1f fps · %.1f ms", store.telemetry.actualFPS, store.telemetry.renderTimeMs))
            row("Virtual Camera", value: store.telemetry.virtualCameraViewerStatus.shortLabel)
            row("GPU Busy Skips / Tier 2", value: "\(store.telemetry.skippedBusyFrameCount) / \(store.telemetry.fallbackTier2FrameCount)")
            row("Sources / Scenes", value: "\(sourceCount) sources · \(presetCount) scenes")
        }
    }

    private func row(_ label: String, value: String) -> some View {
        HStack {
            Text(label)
                .font(.caption2)
                .foregroundStyle(.secondary)
            Spacer()
            Text(value)
                .font(.caption2.monospacedDigit().weight(.medium))
                .lineLimit(1)
                .truncationMode(.middle)
        }
    }
}
