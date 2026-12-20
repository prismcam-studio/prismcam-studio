import SwiftUI
import AppKit
import UniformTypeIdentifiers
import PrismCamCore
import PrismCamVirtualCam

/// Sleek native macOS studio top toolbar housing project branding, output format controls,
/// live recording / multi-RTMP / snapshot / clean-feed / virtual camera controls,
/// real-time GPU telemetry, appearance switching, and project persistence.
public struct TopToolbarView: View {
    @ObservedObject var engine: StudioEngine

    @State private var showRenameSheet: Bool = false
    @State private var projectNameDraft: String = ""
    @State private var snapshotFlash: Bool = false
    @State private var copiedBrewUpgrade: Bool = false

    public init(engine: StudioEngine) {
        self.engine = engine
    }

    public var body: some View {
        HStack(spacing: 8) {
            leftSection
            Spacer(minLength: 4)
            centerActionSection
            Spacer(minLength: 4)
            rightSection
        }
        .padding(.horizontal, 10)
        .frame(height: 52)
        .background(.ultraThinMaterial)
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(Color.primary.opacity(0.10))
                .frame(height: 1)
        }
        .sheet(isPresented: $showRenameSheet) {
            renameProjectSheet
        }
        .sheet(isPresented: $engine.showingUpdateSheet) {
            if let release = engine.availableUpdate {
                updateAvailableSheet(for: release)
            }
        }
    }

    // MARK: - Left: Logo, Project Name, Resolution, FPS, Studio Dual-View

    private var leftSection: some View {
        HStack(spacing: 6) {
            // PrismCam Studio Emblem + Project Name
            Button {
                projectNameDraft = engine.project.name
                showRenameSheet = true
            } label: {
                HStack(spacing: 8) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .fill(
                                LinearGradient(
                                    colors: [
                                        Color(red: 0.16, green: 0.62, blue: 1.0),
                                        Color(red: 0.42, green: 0.34, blue: 0.96)
                                    ],
                                    startPoint: .topLeading,
                                    endPoint: .bottomTrailing
                                )
                            )
                            .frame(width: 28, height: 28)
                            .overlay(
                                RoundedRectangle(cornerRadius: 7, style: .continuous)
                                    .strokeBorder(Color.white.opacity(0.28), lineWidth: 1)
                            )
                            .shadow(color: Color.blue.opacity(0.32), radius: 4, y: 1)

                        Image(systemName: "camera.aperture")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(.white)
                    }

                    VStack(alignment: .leading, spacing: 0) {
                        Text("PRISMCAM STUDIO")
                            .font(.system(size: 8.5, weight: .bold, design: .rounded))
                            .tracking(0.8)
                            .foregroundStyle(.secondary)
                        Text(engine.project.name)
                            .font(.system(size: 12.5, weight: .semibold))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                            .frame(maxWidth: 112, alignment: .leading)
                    }
                }
            }
            .buttonStyle(.plain)
            .help("Click to rename workspace project")

            toolbarDivider

            // Resolution Picker
            Menu {
                ForEach(OutputResolution.allCases) { resolution in
                    Button {
                        engine.applyResolution(resolution)
                    } label: {
                        HStack {
                            Text(resolution.label)
                            if engine.project.resolution == resolution {
                                Image(systemName: "checkmark")
                            }
                        }
                    }
                }
            } label: {
                HStack(spacing: 4) {
                    Text(shortResolutionLabel(engine.project.resolution))
                        .font(.system(size: 11.5, weight: .semibold, design: .rounded))
                        .monospacedDigit()
                    Image(systemName: "chevron.down")
                        .font(.system(size: 8.5, weight: .bold))
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .background(pillBackground(active: false))
                .overlay(pillBorder(active: false))
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .help("Output Resolution (\(engine.project.resolution.label))")

            // FPS Picker
            Menu {
                ForEach(FrameRateOption.allCases) { fps in
                    Button {
                        engine.applyFrameRate(fps)
                    } label: {
                        HStack {
                            Text(fps.label)
                            if engine.project.frameRate == fps {
                                Image(systemName: "checkmark")
                            }
                        }
                    }
                }
            } label: {
                HStack(spacing: 4) {
                    Text("\(engine.project.frameRate.rawValue) fps")
                        .font(.system(size: 11.5, weight: .semibold, design: .rounded))
                        .monospacedDigit()
                    Image(systemName: "chevron.down")
                        .font(.system(size: 8.5, weight: .bold))
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .background(pillBackground(active: false))
                .overlay(pillBorder(active: false))
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .help("Target Frame Rate (\(engine.project.frameRate.label))")

            // Studio Dual-View Toggle
            Button {
                withAnimation(.easeInOut(duration: 0.18)) {
                    engine.project.studioModeEnabled.toggle()
                }
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: "rectangle.split.2x1")
                        .font(.system(size: 11.5, weight: .semibold))
                    Text("Studio")
                        .font(.system(size: 11.5, weight: .semibold))
                }
                .foregroundStyle(engine.project.studioModeEnabled ? .white : .primary)
                .padding(.horizontal, 9)
                .padding(.vertical, 5)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(engine.project.studioModeEnabled ? Color.accentColor : Color.primary.opacity(0.07))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .strokeBorder(
                            engine.project.studioModeEnabled ? Color.accentColor.opacity(0.9) : Color.primary.opacity(0.12),
                            lineWidth: 1
                        )
                )
            }
            .buttonStyle(.plain)
            .help("Toggle Studio Dual-View (Preview + Program)")
        }
    }

    // MARK: - Center: Record, Pause, Go Live, Snapshot, Clean Feed, Virtual Cam

    private var centerActionSection: some View {
        HStack(spacing: 6) {
            // Record + Pause Group
            HStack(spacing: 4) {
                Button {
                    engine.toggleRecording()
                } label: {
                    HStack(spacing: 6) {
                        if engine.isRecording {
                            Circle()
                                .fill(engine.isRecordingPaused ? Color.orange : Color.red)
                                .frame(width: 8, height: 8)
                            ToolbarRecordingDurationText(store: engine.telemetryStore)
                        } else {
                            Image(systemName: "record.circle")
                                .font(.system(size: 12.5, weight: .semibold))
                                .foregroundStyle(Color.red)
                            Text("Record")
                                .font(.system(size: 11.5, weight: .semibold))
                        }
                    }
                    .foregroundStyle(engine.isRecording ? Color.red : Color.primary)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .fill(engine.isRecording ? Color.red.opacity(0.16) : Color.primary.opacity(0.07))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .strokeBorder(engine.isRecording ? Color.red.opacity(0.65) : Color.primary.opacity(0.12), lineWidth: 1)
                    )
                }
                .buttonStyle(.plain)
                .help(engine.isRecording ? "Stop Recording (⇧⌘R)" : "Start Hardware Recording (⇧⌘R)")

                if engine.isRecording {
                    Button {
                        engine.toggleRecordingPause()
                    } label: {
                        Image(systemName: engine.isRecordingPaused ? "play.fill" : "pause.fill")
                            .font(.system(size: 10.5, weight: .bold))
                            .foregroundStyle(engine.isRecordingPaused ? .orange : .primary)
                            .frame(width: 26, height: 26)
                            .background(
                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    .fill(engine.isRecordingPaused ? Color.orange.opacity(0.18) : Color.primary.opacity(0.08))
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    .strokeBorder(engine.isRecordingPaused ? Color.orange.opacity(0.55) : Color.primary.opacity(0.14), lineWidth: 1)
                            )
                    }
                    .buttonStyle(.plain)
                    .help(engine.isRecordingPaused ? "Resume Recording" : "Pause Recording")
                }
            }

            // Go Live RTMP Button
            Button {
                engine.toggleStreaming()
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "dot.radiowaves.left.and.right")
                        .font(.system(size: 11.5, weight: .bold))
                        .foregroundStyle(engine.isStreaming ? .white : Color.orange)

                    Text(engine.isStreaming ? "LIVE" : "Go Live")
                        .font(.system(size: 11.5, weight: .bold))

                    ToolbarStreamCountBadge(
                        store: engine.telemetryStore,
                        isStreaming: engine.isStreaming,
                        enabledRTMPCount: enabledRTMPCount
                    )
                }
                .foregroundStyle(engine.isStreaming ? .white : .primary)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(
                            engine.isStreaming
                                ? LinearGradient(colors: [Color.red, Color.orange], startPoint: .leading, endPoint: .trailing)
                                : LinearGradient(colors: [Color.primary.opacity(0.07), Color.primary.opacity(0.07)], startPoint: .leading, endPoint: .trailing)
                        )
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .strokeBorder(engine.isStreaming ? Color.red.opacity(0.8) : Color.primary.opacity(0.12), lineWidth: 1)
                )
            }
            .buttonStyle(.plain)
            .help(engine.isStreaming ? "Stop RTMP Multi-Stream (⇧⌘L)" : "Start Live RTMP Broadcast (⇧⌘L)")

            // Snapshot Button
            Button {
                snapshotFlash = true
                engine.takeSnapshot()
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.18) {
                    snapshotFlash = false
                }
            } label: {
                Image(systemName: "camera.fill")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(snapshotFlash ? Color.accentColor : Color.primary)
                    .frame(width: 30, height: 26)
                    .background(pillBackground(active: snapshotFlash))
                    .overlay(pillBorder(active: snapshotFlash))
            }
            .buttonStyle(.plain)
            .help("Save Instant Snapshot (⇧⌘P)")

            // Clean Feed Popout Window Toggle
            Button {
                engine.toggleCleanFeedWindow {
                    CleanFeedPopoutView(engine: engine)
                }
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: "macwindow.on.rectangle")
                        .font(.system(size: 11.5, weight: .semibold))
                    Text("Clean Feed")
                        .font(.system(size: 11.5, weight: .semibold))
                }
                .foregroundStyle(engine.isCleanFeedWindowOpen ? Color.cyan : Color.primary)
                .padding(.horizontal, 9)
                .padding(.vertical, 5)
                .background(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(engine.isCleanFeedWindowOpen ? Color.cyan.opacity(0.16) : Color.primary.opacity(0.07))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .strokeBorder(engine.isCleanFeedWindowOpen ? Color.cyan.opacity(0.6) : Color.primary.opacity(0.12), lineWidth: 1)
                )
            }
            .buttonStyle(.plain)
            .help(engine.isCleanFeedWindowOpen ? "Close Clean Program Feed Popout" : "Open Clean Program Feed Popout for Zoom / OBS / Teams")

            // Virtual Camera Status Pill (isolated telemetry observer)
            ToolbarVirtualCamMenu(engine: engine, store: engine.telemetryStore)
        }
    }

    // MARK: - Right: Live Telemetry Pill, Appearance Button, Project Menu

    private var rightSection: some View {
        HStack(spacing: 6) {
            // Persistent AI Client Connected Indicator (always visible while an MCP client session is active)
            if engine.isMCPServerRunning, let aiClient = engine.activeMCPClientName {
                Menu {
                    Text("Connected AI: \(aiClient)")
                    Text("Can view program snapshots, adjust picture settings & switch scenes")
                    Divider()
                    Button(role: .destructive) {
                        engine.disconnectActiveMCPSessions()
                    } label: {
                        Label("Disconnect AI Session", systemImage: "xmark.circle")
                    }
                    Button(role: .destructive) {
                        engine.setMCPServerEnabled(false)
                    } label: {
                        Label("Turn Off Local AI Bridge (MCP)", systemImage: "power")
                    }
                } label: {
                    HStack(spacing: 4) {
                        Circle()
                            .fill(engine.mcpSnapshotPulseActive ? Color.orange : Color.cyan)
                            .frame(width: 6.5, height: 6.5)
                        Image(systemName: "sparkles")
                            .font(.system(size: 10, weight: .bold))
                        Text("AI: \(aiClient)")
                            .font(.system(size: 10.5, weight: .bold, design: .rounded))
                            .lineLimit(1)
                    }
                    .foregroundStyle(.white)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(
                        Capsule().fill(
                            engine.mcpSnapshotPulseActive
                                ? Color.orange.opacity(0.92)
                                : Color.indigo.opacity(0.88)
                        )
                    )
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .help("\(aiClient) is connected via Local AI Bridge (MCP). Click to disconnect.")
            }

            // Non-blocking Camera Extension update pill (shown only if installed extension is older than bundled build)
            if engine.hasCameraExtensionUpdateAvailable {
                Button {
                    engine.openProTab(.broadcast)
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "arrow.triangle.2.circlepath.camera.fill")
                            .font(.system(size: 10, weight: .bold))
                        Text("Ext Update")
                            .font(.system(size: 10, weight: .bold, design: .rounded))
                    }
                    .foregroundStyle(.black)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(Capsule().fill(Color.orange.opacity(0.92)))
                }
                .buttonStyle(.plain)
                .help("Camera extension update available — install when you're not in a video call")
            }

            // Subtle update pill (shown ONLY when a newer GitHub Release exists and isn't dismissed)
            if let update = engine.availableUpdate, engine.dismissedUpdateTag != update.tagName {
                Button {
                    engine.showingUpdateSheet = true
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "arrow.down.circle.fill")
                            .font(.system(size: 10.5, weight: .bold))
                        Text("v\(update.version)")
                            .font(.system(size: 10.5, weight: .bold, design: .rounded))
                    }
                    .foregroundStyle(.white)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(Capsule().fill(Color.green.opacity(0.88)))
                }
                .buttonStyle(.plain)
                .help("PrismCam Studio \(update.tagName) is available — click to view & download")
            }

            // Live Telemetry Pill (isolated 2 Hz observer — never re-layouts toolbar)
            ToolbarTelemetryPillView(store: engine.telemetryStore)

            // Appearance Quick Toggle
            Button {
                cycleAppearanceMode()
            } label: {
                Image(systemName: appearanceIcon)
                    .font(.system(size: 12, weight: .semibold))
                    .frame(width: 28, height: 26)
                    .background(pillBackground(active: false))
                    .overlay(pillBorder(active: false))
            }
            .buttonStyle(.plain)
            .help("Appearance: \(engine.project.appearance.rawValue) (Click to cycle)")

            // Project Menu
            Menu {
                Button {
                    engine.saveProjectQuietly()
                    engine.notify("Workspace saved.")
                } label: {
                    Label("Save Workspace", systemImage: "square.and.arrow.down")
                }

                Button {
                    projectNameDraft = engine.project.name
                    showRenameSheet = true
                } label: {
                    Label("Rename Project…", systemImage: "pencil")
                }

                Divider()

                Button {
                    Task { await engine.checkForUpdates(userInitiated: true) }
                } label: {
                    Label("Check for Updates…", systemImage: "arrow.down.circle")
                }

                Divider()

                Button {
                    exportProjectPanel()
                } label: {
                    Label("Export Project (.prismcam.json)…", systemImage: "square.and.arrow.up")
                }

                Button {
                    importProjectPanel()
                } label: {
                    Label("Import Project (.prismcam.json)…", systemImage: "folder")
                }

                Divider()

                Button {
                    Task {
                        await engine.refreshDevicesAndScreens()
                        engine.notify("Refreshed cameras, microphones & displays.")
                    }
                } label: {
                    Label("Refresh Hardware Devices", systemImage: "arrow.clockwise")
                }
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "folder")
                        .font(.system(size: 11.5, weight: .semibold))
                    Image(systemName: "chevron.down")
                        .font(.system(size: 8.5, weight: .bold))
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .background(pillBackground(active: false))
                .overlay(pillBorder(active: false))
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .help("Project Save, Export & Import")
        }
    }

    // MARK: - Rename Project Sheet

    private var renameProjectSheet: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Rename Workspace Project")
                .font(.headline)

            TextField("Project Name", text: $projectNameDraft)
                .textFieldStyle(.roundedBorder)
                .onSubmit {
                    commitProjectRename()
                }

            HStack {
                Spacer()
                Button("Cancel") {
                    showRenameSheet = false
                }
                .keyboardShortcut(.cancelAction)

                Button("Save") {
                    commitProjectRename()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(projectNameDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(20)
        .frame(width: 340)
    }

    private func commitProjectRename() {
        let trimmed = projectNameDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        engine.project.name = trimmed
        engine.saveProjectQuietly()
        showRenameSheet = false
        engine.notify("Renamed project to \(trimmed)")
    }

    // MARK: - File Import / Export Panels

    private func exportProjectPanel() {
        let panel = NSSavePanel()
        panel.title = "Export PrismCam Studio Project"
        panel.prompt = "Export"
        panel.allowedContentTypes = [.json]
        panel.canCreateDirectories = true
        let safeName = engine.project.name
            .replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: ":", with: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        panel.nameFieldStringValue = "\(safeName.isEmpty ? "PrismCamStudio" : safeName).prismcam.json"

        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try engine.exportProject(to: url)
        } catch {
            engine.notify("Export failed: \(error.localizedDescription)")
        }
    }

    private func importProjectPanel() {
        let panel = NSOpenPanel()
        panel.title = "Import PrismCam Studio Project"
        panel.prompt = "Import"
        panel.allowedContentTypes = [.json]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false

        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try engine.importProject(from: url)
        } catch {
            engine.notify("Import failed: \(error.localizedDescription)")
        }
    }

    // MARK: - Update Available Sheet

    private func updateAvailableSheet(for release: AppReleaseInfo) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                Image(systemName: "arrow.down.circle.fill")
                    .font(.system(size: 26))
                    .foregroundStyle(Color.green)
                VStack(alignment: .leading, spacing: 2) {
                    Text("PrismCam Studio \(release.tagName) Available")
                        .font(.headline)
                    Text("You are currently running v\(AppUpdateChecker.currentAppVersion()). Free & open source forever (GPLv3).")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
            }

            if !release.releaseNotes.isEmpty {
                ScrollView {
                    Text(release.releaseNotes)
                        .font(.system(size: 11.5))
                        .foregroundStyle(.primary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .textSelection(.enabled)
                        .padding(10)
                }
                .frame(maxHeight: 190)
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(Color.primary.opacity(0.05))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(Color.primary.opacity(0.10), lineWidth: 1)
                )
            }

            HStack(spacing: 8) {
                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(AppUpdateChecker.homebrewUpgradeCommand, forType: .string)
                    copiedBrewUpgrade = true
                    DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) {
                        copiedBrewUpgrade = false
                    }
                } label: {
                    Label(
                        copiedBrewUpgrade ? "Copied brew command" : "Copy Homebrew Upgrade",
                        systemImage: copiedBrewUpgrade ? "checkmark" : "terminal"
                    )
                }
                .buttonStyle(.bordered)
                .controlSize(.small)

                Button {
                    NSWorkspace.shared.open(release.releasePageURL)
                } label: {
                    Label("Release Notes", systemImage: "safari")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)

                Spacer()

                Button("Later") {
                    engine.dismissedUpdateTag = release.tagName
                    engine.showingUpdateSheet = false
                }
                .keyboardShortcut(.cancelAction)

                Button {
                    NSWorkspace.shared.open(release.preferredDownloadURL)
                    engine.showingUpdateSheet = false
                } label: {
                    Label("Download DMG", systemImage: "arrow.down.circle.fill")
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 490)
    }

    // MARK: - Helpers & Styling

    private var toolbarDivider: some View {
        Rectangle()
            .fill(Color.primary.opacity(0.12))
            .frame(width: 1, height: 22)
    }

    private func pillBackground(active: Bool) -> some View {
        RoundedRectangle(cornerRadius: 6, style: .continuous)
            .fill(active ? Color.accentColor.opacity(0.18) : Color.primary.opacity(0.07))
    }

    private func pillBorder(active: Bool) -> some View {
        RoundedRectangle(cornerRadius: 6, style: .continuous)
            .strokeBorder(active ? Color.accentColor.opacity(0.6) : Color.primary.opacity(0.12), lineWidth: 1)
    }

    private var enabledRTMPCount: Int {
        engine.project.rtmpDestinations.filter { $0.enabled && !$0.fullRTMPURL.isEmpty }.count
    }

    private var appearanceIcon: String {
        switch engine.project.appearance {
        case .dark: return "moon.stars.fill"
        case .light: return "sun.max.fill"
        case .system: return "circle.lefthalf.filled"
        }
    }
}

// MARK: - Isolated Toolbar Telemetry Leaf Views

private struct ToolbarRecordingDurationText: View {
    @ObservedObject var store: StudioTelemetryStore

    var body: some View {
        let total = max(0, Int(store.telemetry.recordingDurationSeconds))
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        let text = h > 0 ? String(format: "%d:%02d:%02d", h, m, s) : String(format: "%02d:%02d", m, s)
        Text(text)
            .font(.system(size: 11.5, weight: .bold, design: .monospaced))
            .monospacedDigit()
    }
}

private struct ToolbarStreamCountBadge: View {
    @ObservedObject var store: StudioTelemetryStore
    let isStreaming: Bool
    let enabledRTMPCount: Int

    var body: some View {
        let badgeCount = isStreaming ? max(store.telemetry.activeStreamCount, enabledRTMPCount) : enabledRTMPCount
        if badgeCount > 0 {
            Text("\(badgeCount)")
                .font(.system(size: 10, weight: .heavy, design: .rounded))
                .monospacedDigit()
                .foregroundStyle(isStreaming ? Color.red : Color.primary)
                .padding(.horizontal, 5)
                .padding(.vertical, 1)
                .background(
                    Capsule()
                        .fill(isStreaming ? Color.white : Color.primary.opacity(0.14))
                )
        }
    }
}

private struct ToolbarVirtualCamMenu: View {
    @ObservedObject var engine: StudioEngine
    @ObservedObject var store: StudioTelemetryStore

    private var dotColor: Color {
        if !engine.project.virtualCameraEnabled { return .secondary }
        switch store.telemetry.virtualCameraState {
        case .active: return .green
        case .bridgeReady: return .cyan
        case .activating: return .orange
        case .needsApproval: return .yellow
        case .error: return .red
        case .inactive: return .secondary
        }
    }

    private var shortLabel: String {
        if !engine.project.virtualCameraEnabled { return "VCam Off" }
        switch store.telemetry.virtualCameraState {
        case .active: return "VCam Live"
        case .bridgeReady: return "VCam Ready"
        case .activating: return "VCam..."
        case .needsApproval: return "Approve VCam"
        case .error: return "VCam Error"
        case .inactive: return "VCam Off"
        }
    }

    var body: some View {
        Menu {
            Section("Virtual Camera") {
                Text(store.telemetry.virtualCameraState.rawValue)
                if !engine.virtualCamStatusMessage.isEmpty {
                    Text(engine.virtualCamStatusMessage)
                }
                if store.telemetry.virtualCameraState == .active || store.telemetry.virtualCameraState == .bridgeReady {
                    Text("Select \"PrismCam Studio Virtual Camera\" in Zoom, Meet, Teams, or Chrome.")
                } else if store.telemetry.virtualCameraState == .needsApproval {
                    Text("Approve in System Settings → Login Items & Extensions → Camera Extensions.")
                }
            }
            Divider()
            Button {
                engine.toggleVirtualCameraBridge()
            } label: {
                Label(
                    engine.project.virtualCameraEnabled ? "Disable Frame Bridge" : "Enable Frame Bridge",
                    systemImage: engine.project.virtualCameraEnabled ? "video.slash" : "video"
                )
            }
            Button {
                engine.installVirtualCameraExtension()
            } label: {
                Label("Activate System Extension", systemImage: "arrow.down.app")
            }
            Button {
                VirtualCameraController.openCameraExtensionsSettings()
            } label: {
                Label("Open Camera Extensions Settings…", systemImage: "gearshape")
            }
            Button {
                engine.openProTab(.broadcast)
            } label: {
                Label("Virtual Camera Settings…", systemImage: "slider.horizontal.3")
            }
        } label: {
            HStack(spacing: 6) {
                Circle()
                    .fill(dotColor)
                    .frame(width: 7, height: 7)
                    .shadow(color: dotColor.opacity(0.6), radius: 3)
                Text(shortLabel)
                    .font(.system(size: 11, weight: .semibold))
                    .lineLimit(1)
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 5)
            .background(Capsule().fill(dotColor.opacity(0.12)))
            .overlay(Capsule().strokeBorder(dotColor.opacity(0.35), lineWidth: 1))
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .help("Virtual Camera: \(store.telemetry.virtualCameraState.rawValue)\(engine.virtualCamStatusMessage.isEmpty ? "" : "\n\(engine.virtualCamStatusMessage)")")
    }
}

private struct ToolbarTelemetryPillView: View {
    @ObservedObject var store: StudioTelemetryStore

    private var fpsHealthColor: Color {
        let target = Double(max(1, store.telemetry.targetFPS))
        let ratio = store.telemetry.actualFPS / target
        if ratio >= 0.88 { return .green }
        if ratio >= 0.60 { return .orange }
        return .red
    }

    private var compactGPUName: String {
        let raw = store.telemetry.gpuName
        if raw.hasPrefix("Apple ") { return raw }
        return raw.replacingOccurrences(of: " Renderer", with: "")
    }

    var body: some View {
        HStack(spacing: 5) {
            Circle()
                .fill(fpsHealthColor)
                .frame(width: 6, height: 6)

            Text(String(format: "%.0f FPS", store.telemetry.actualFPS))
                .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                .monospacedDigit()

            Text("·")
                .foregroundStyle(.tertiary)

            Text(String(format: "%.1fms", store.telemetry.renderTimeMs))
                .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                .monospacedDigit()
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(Capsule().fill(Color.primary.opacity(0.06)))
        .overlay(Capsule().strokeBorder(Color.primary.opacity(0.10), lineWidth: 1))
        .help(
            "Output: \(store.telemetry.outputWidth)×\(store.telemetry.outputHeight) @ \(store.telemetry.targetFPS) fps\n" +
            "Actual: \(String(format: "%.1f", store.telemetry.actualFPS)) FPS · Render: \(String(format: "%.2f", store.telemetry.renderTimeMs)) ms\n" +
            "GPU: \(store.telemetry.gpuName)"
        )
    }
}

private extension TopToolbarView {
    private func cycleAppearanceMode() {
        switch engine.project.appearance {
        case .dark: engine.project.appearance = .light
        case .light: engine.project.appearance = .system
        case .system: engine.project.appearance = .dark
        }
    }

    private func shortResolutionLabel(_ resolution: OutputResolution) -> String {
        switch resolution {
        case .hd720: return "720p"
        case .fullHD1080: return "1080p"
        case .qhd1440: return "1440p"
        case .uhd4K: return "4K"
        }
    }

    private func formattedDuration(_ seconds: Double) -> String {
        let total = max(0, Int(seconds))
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        if h > 0 {
            return String(format: "%02d:%02d:%02d", h, m, s)
        }
        return String(format: "%02d:%02d", m, s)
    }
}
