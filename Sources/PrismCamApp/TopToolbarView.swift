import SwiftUI
import AppKit
import UniformTypeIdentifiers
import PrismCamCore
import PrismCamVirtualCam

/// Native macOS studio top toolbar housing workspace identity, output format pickers,
/// pinned live controls (Privacy Hold, Record, Go Live, Virtual Camera), and adaptive
/// overflow for secondary controls below 1260 px so critical controls never clip or wrap.
public struct TopToolbarView: View {
    @ObservedObject var engine: StudioEngine

    @State private var showRenamePopover: Bool = false
    @State private var projectNameDraft: String = ""
    @State private var snapshotFlash: Bool = false
    @State private var copiedBrewUpgrade: Bool = false

    public init(engine: StudioEngine) {
        self.engine = engine
    }

    public var body: some View {
        GeometryReader { geo in
            let isCompact = geo.size.width < 1260

            HStack(spacing: 8) {
                leftSection(isCompact: isCompact)
                Spacer(minLength: 4)
                centerActionSection(isCompact: isCompact)
                Spacer(minLength: 4)
                rightSection(isCompact: isCompact)
            }
            .padding(.horizontal, 10)
            .frame(width: geo.size.width, height: 52)
        }
        .frame(height: 52)
        .background(.ultraThinMaterial)
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(Color.primary.opacity(0.10))
                .frame(height: 1)
        }
        .sheet(isPresented: $engine.showingUpdateSheet) {
            if let release = engine.availableUpdate {
                updateAvailableSheet(for: release)
            }
        }
    }

    // MARK: - Left: Workspace Identity, Resolution, FPS, Studio Dual-View

    private func leftSection(isCompact: Bool) -> some View {
        HStack(spacing: 6) {
            Button {
                projectNameDraft = engine.project.name
                showRenamePopover = true
            } label: {
                HStack(spacing: 7) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(Color.accentColor)
                            .frame(width: 26, height: 26)

                        Image(systemName: "camera.aperture")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(.white)
                    }

                    Text(engine.project.name)
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .frame(maxWidth: isCompact ? 92 : 124, alignment: .leading)
                }
            }
            .buttonStyle(.plain)
            .help("Rename workspace")
            .accessibilityLabel("Workspace \(engine.project.name)")
            .popover(isPresented: $showRenamePopover, arrowEdge: .bottom) {
                renameProjectPopover
            }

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
                .frame(height: 28)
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
                .frame(height: 28)
                .background(pillBackground(active: false))
                .overlay(pillBorder(active: false))
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .help("Target Frame Rate (\(engine.project.frameRate.label))")

            // Studio Dual-View Toggle
            Button {
                withAnimation(.easeInOut(duration: 0.16)) {
                    engine.project.studioModeEnabled.toggle()
                }
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: "rectangle.split.2x1")
                        .font(.system(size: 11, weight: .semibold))
                    Text("Studio")
                        .font(.system(size: 11.5, weight: .semibold))
                }
                .foregroundStyle(engine.project.studioModeEnabled ? .white : .primary)
                .padding(.horizontal, 9)
                .frame(height: 28)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(engine.project.studioModeEnabled ? Color.accentColor : Color.primary.opacity(0.07))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .strokeBorder(
                            engine.project.studioModeEnabled ? Color.accentColor : Color.primary.opacity(0.12),
                            lineWidth: 1
                        )
                )
            }
            .buttonStyle(.plain)
            .help("Toggle Studio Dual-View (Preview + Program)")
        }
    }

    // MARK: - Center: Pinned Live Output Controls (Hold, Record, Go Live, Virtual Camera)

    private func centerActionSection(isCompact: Bool) -> some View {
        HStack(spacing: 6) {
            // Instant Privacy Hold (NEW-03)
            Button {
                engine.togglePrivacyHold()
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: engine.isPrivacyHoldActive ? "eye.slash.fill" : "eye.slash")
                        .font(.system(size: 11, weight: .semibold))
                    Text(engine.isPrivacyHoldActive ? "On Hold" : "Hold")
                        .font(.system(size: 11.5, weight: .semibold))
                }
                .foregroundStyle(engine.isPrivacyHoldActive ? .white : .primary)
                .padding(.horizontal, 9)
                .frame(height: 28)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(engine.isPrivacyHoldActive ? Color.orange : Color.primary.opacity(0.07))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .strokeBorder(engine.isPrivacyHoldActive ? Color.orange : Color.primary.opacity(0.12), lineWidth: 1)
                )
            }
            .buttonStyle(.plain)
            .help(engine.isPrivacyHoldActive ? "Resume camera & FocalBay audio (⇧⌘H)" : "Pause camera & show Back Shortly card (⇧⌘H)")

            // Record + Pause Group
            HStack(spacing: 4) {
                Button {
                    engine.toggleRecording()
                } label: {
                    HStack(spacing: 6) {
                        if engine.isFinalizingRecording {
                            ProgressView()
                                .controlSize(.mini)
                            Text("Saving…")
                                .font(.system(size: 11.5, weight: .semibold))
                        } else if engine.isRecording {
                            Circle()
                                .fill(engine.isRecordingPaused ? Color.orange : Color.red)
                                .frame(width: 7, height: 7)
                            ToolbarRecordingDurationText(store: engine.telemetryStore)
                        } else {
                            Image(systemName: "record.circle")
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(Color.red)
                            Text("Record")
                                .font(.system(size: 11.5, weight: .semibold))
                        }
                    }
                    .foregroundStyle(engine.isRecording ? Color.red : Color.primary)
                    .padding(.horizontal, 10)
                    .frame(height: 28)
                    .background(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(engine.isRecording ? Color.red.opacity(0.14) : Color.primary.opacity(0.07))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .strokeBorder(engine.isRecording ? Color.red.opacity(0.6) : Color.primary.opacity(0.12), lineWidth: 1)
                    )
                }
                .buttonStyle(.plain)
                .disabled(engine.isFinalizingRecording)
                .help(engine.isRecording ? "Stop Recording (⇧⌘R)" : "Start Hardware Recording (⇧⌘R)")

                if engine.isRecording && !engine.isFinalizingRecording {
                    Button {
                        engine.toggleRecordingPause()
                    } label: {
                        Image(systemName: engine.isRecordingPaused ? "play.fill" : "pause.fill")
                            .font(.system(size: 10.5, weight: .bold))
                            .foregroundStyle(engine.isRecordingPaused ? .orange : .primary)
                            .frame(width: 28, height: 28)
                            .background(
                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    .fill(engine.isRecordingPaused ? Color.orange.opacity(0.16) : Color.primary.opacity(0.07))
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    .strokeBorder(engine.isRecordingPaused ? Color.orange.opacity(0.55) : Color.primary.opacity(0.12), lineWidth: 1)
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
                HStack(spacing: 5) {
                    Image(systemName: "dot.radiowaves.left.and.right")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(engine.isStreaming ? .white : Color.orange)

                    Text(engine.isStreaming ? "Live" : "Go Live")
                        .font(.system(size: 11.5, weight: .semibold))

                    ToolbarStreamCountBadge(
                        store: engine.telemetryStore,
                        isStreaming: engine.isStreaming,
                        enabledRTMPCount: enabledRTMPCount
                    )
                }
                .foregroundStyle(engine.isStreaming ? .white : .primary)
                .padding(.horizontal, 10)
                .frame(height: 28)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(engine.isStreaming ? Color.red : Color.primary.opacity(0.07))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .strokeBorder(engine.isStreaming ? Color.red : Color.primary.opacity(0.12), lineWidth: 1)
                )
            }
            .buttonStyle(.plain)
            .help(engine.isStreaming ? "Stop RTMP Multi-Stream (⇧⌘L)" : "Start Live RTMP Broadcast (⇧⌘L)")

            if !isCompact {
                // Snapshot Button
                Button {
                    snapshotFlash = true
                    engine.takeSnapshot()
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.18) {
                        snapshotFlash = false
                    }
                } label: {
                    Image(systemName: "camera.fill")
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(snapshotFlash ? Color.accentColor : Color.primary)
                        .frame(width: 28, height: 28)
                        .background(pillBackground(active: snapshotFlash))
                        .overlay(pillBorder(active: snapshotFlash))
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Save Snapshot")
                .help("Save Instant Snapshot (⇧⌘P)")

                // Clean Feed Popout Window Toggle
                Button {
                    engine.toggleCleanFeedWindow {
                        CleanFeedPopoutView(engine: engine)
                    }
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "macwindow.on.rectangle")
                            .font(.system(size: 11, weight: .semibold))
                        Text("Clean Feed")
                            .font(.system(size: 11.5, weight: .semibold))
                    }
                    .foregroundStyle(engine.isCleanFeedWindowOpen ? Color.accentColor : Color.primary)
                    .padding(.horizontal, 9)
                    .frame(height: 28)
                    .background(pillBackground(active: engine.isCleanFeedWindowOpen))
                    .overlay(pillBorder(active: engine.isCleanFeedWindowOpen))
                }
                .buttonStyle(.plain)
                .help(engine.isCleanFeedWindowOpen ? "Close Clean Program Feed Popout" : "Open Clean Program Feed Popout")
            }

            // Virtual Camera Status Menu (unified terminology + honest viewer state)
            ToolbarVirtualCamMenu(engine: engine, store: engine.telemetryStore)
        }
    }

    // MARK: - Right: Active Exceptions, Telemetry, Overflow / Project Menu

    private func rightSection(isCompact: Bool) -> some View {
        HStack(spacing: 6) {
            // Active MCP Session Indicator (shown ONLY while an external AI client is connected)
            if engine.isMCPServerRunning, let aiClient = engine.activeMCPClientName {
                Menu {
                    Text("Connected AI: \(aiClient)")
                    Text("Can capture program snapshots, tune camera look & switch scenes")
                    Divider()
                    Button(role: .destructive) {
                        engine.disconnectActiveMCPSessions()
                    } label: {
                        Label("Disconnect AI Session", systemImage: "xmark.circle")
                    }
                    Button(role: .destructive) {
                        engine.setMCPServerEnabled(false)
                    } label: {
                        Label("Turn Off Local AI Bridge", systemImage: "power")
                    }
                } label: {
                    HStack(spacing: 4) {
                        Circle()
                            .fill(engine.mcpSnapshotPulseActive ? Color.orange : Color.green)
                            .frame(width: 6, height: 6)
                        Image(systemName: "cpu")
                            .font(.system(size: 10, weight: .semibold))
                        Text(aiClient)
                            .font(.system(size: 10.5, weight: .semibold))
                            .lineLimit(1)
                    }
                    .foregroundStyle(.white)
                    .padding(.horizontal, 8)
                    .frame(height: 24)
                    .background(
                        Capsule().fill(engine.mcpSnapshotPulseActive ? Color.orange : Color.accentColor)
                    )
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .help("\(aiClient) is connected via Local AI Bridge (MCP). Click to disconnect.")
            }

            // Non-blocking Camera Extension update badge (shown only on real mismatch)
            if engine.hasCameraExtensionUpdateAvailable {
                Button {
                    engine.openProTab(.broadcast)
                } label: {
                    Text("Camera Update")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.black)
                        .padding(.horizontal, 8)
                        .frame(height: 24)
                        .background(Capsule().fill(Color.orange))
                }
                .buttonStyle(.plain)
                .help("Virtual Camera extension update available — install when not in a call")
            }

            // App update badge (shown only when a newer GitHub Release exists)
            if let update = engine.availableUpdate, engine.dismissedUpdateTag != update.tagName {
                Button {
                    engine.showingUpdateSheet = true
                } label: {
                    Text("v\(update.version)")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 8)
                        .frame(height: 24)
                        .background(Capsule().fill(Color.green))
                }
                .buttonStyle(.plain)
                .help("FocalBay \(update.tagName) is available")
            }

            if !isCompact {
                ToolbarTelemetryPillView(store: engine.telemetryStore)

                Button {
                    cycleAppearanceMode()
                } label: {
                    Image(systemName: appearanceIcon)
                        .font(.system(size: 11.5, weight: .semibold))
                        .frame(width: 28, height: 28)
                        .background(pillBackground(active: false))
                        .overlay(pillBorder(active: false))
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Appearance: \(engine.project.appearance.rawValue)")
                .help("Appearance: \(engine.project.appearance.rawValue)")
            } else {
                // Compact overflow menu below 1260 px
                Menu {
                    Button {
                        engine.takeSnapshot()
                    } label: {
                        Label("Save Snapshot", systemImage: "camera.fill")
                    }
                    Button {
                        engine.toggleCleanFeedWindow {
                            CleanFeedPopoutView(engine: engine)
                        }
                    } label: {
                        Label(
                            engine.isCleanFeedWindowOpen ? "Close Clean Feed" : "Open Clean Feed",
                            systemImage: "macwindow.on.rectangle"
                        )
                    }
                    Button {
                        cycleAppearanceMode()
                    } label: {
                        Label("Appearance: \(engine.project.appearance.rawValue)", systemImage: appearanceIcon)
                    }
                    Divider()
                    Text(
                        String(
                            format: "%.0f FPS · %.1f ms · %@",
                            engine.telemetry.actualFPS,
                            engine.telemetry.renderTimeMs,
                            engine.telemetry.gpuName
                        )
                    )
                } label: {
                    Image(systemName: "ellipsis.circle")
                        .font(.system(size: 13, weight: .semibold))
                        .frame(width: 28, height: 28)
                        .background(pillBackground(active: false))
                        .overlay(pillBorder(active: false))
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .accessibilityLabel("More Tools")
                .help("Snapshot, Clean Feed, Appearance & Telemetry")
            }

            // Project Menu (visible label + VoiceOver accessibility)
            Menu {
                Button {
                    engine.saveProjectQuietly()
                    engine.notify("Workspace saved.")
                } label: {
                    Label("Save Workspace", systemImage: "square.and.arrow.down")
                }

                Button {
                    projectNameDraft = engine.project.name
                    showRenamePopover = true
                } label: {
                    Label("Rename Workspace…", systemImage: "pencil")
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
                    Label("Export Project…", systemImage: "square.and.arrow.up")
                }

                Button {
                    importProjectPanel()
                } label: {
                    Label("Import Project…", systemImage: "folder")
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
                        .font(.system(size: 11, weight: .semibold))
                    if !isCompact {
                        Text("Project")
                            .font(.system(size: 11.5, weight: .medium))
                    }
                    Image(systemName: "chevron.down")
                        .font(.system(size: 8.5, weight: .bold))
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 8)
                .frame(height: 28)
                .background(pillBackground(active: false))
                .overlay(pillBorder(active: false))
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .accessibilityLabel("Project")
            .help("Save, Export, Import & Refresh Devices")
        }
    }

    // MARK: - Inline Rename Popover (replaces modal sheet)

    private var renameProjectPopover: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Rename Workspace")
                .font(.system(size: 12, weight: .semibold))

            TextField("Workspace Name", text: $projectNameDraft)
                .textFieldStyle(.roundedBorder)
                .onSubmit { commitProjectRename() }

            HStack {
                Spacer()
                Button("Cancel") {
                    showRenamePopover = false
                }
                .controlSize(.small)

                Button("Rename Workspace") {
                    commitProjectRename()
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(projectNameDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(14)
        .frame(width: 280)
    }

    private func commitProjectRename() {
        let trimmed = projectNameDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        engine.project.name = trimmed
        engine.saveProjectQuietly()
        showRenamePopover = false
        engine.notify("Renamed workspace to \(trimmed).")
    }

    // MARK: - File Import / Export Panels

    private func exportProjectPanel() {
        let panel = NSSavePanel()
        panel.title = "Export FocalBay Project"
        panel.prompt = "Export"
        panel.allowedContentTypes = [.json]
        panel.canCreateDirectories = true
        let safeName = engine.project.name
            .replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: ":", with: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        panel.nameFieldStringValue = "\(safeName.isEmpty ? "FocalBay" : safeName).focalbay.json"

        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try engine.exportProject(to: url)
        } catch {
            engine.notify("Export failed: \(error.localizedDescription)")
        }
    }

    private func importProjectPanel() {
        let panel = NSOpenPanel()
        panel.title = "Import FocalBay Project"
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
                    .font(.system(size: 24))
                    .foregroundStyle(Color.accentColor)
                VStack(alignment: .leading, spacing: 2) {
                    Text("FocalBay \(release.tagName) Available")
                        .font(.headline)
                    HStack(spacing: 6) {
                        Text("Installed: v\(AppUpdateChecker.currentAppVersion())")
                        if let bytes = release.dmgByteSize, bytes > 0 {
                            Text("· \(ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file))")
                        }
                    }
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
            }

            // Live native download / SHA-256 & signature verification / ready-to-relaunch status
            switch engine.updateInstallState {
            case .idle:
                EmptyView()
            case .downloading(let progress, let written, let total):
                VStack(alignment: .leading, spacing: 5) {
                    ProgressView(value: total > 0 ? progress : nil)
                        .progressViewStyle(.linear)
                    HStack {
                        Text("Downloading notarized installer…")
                        Spacer()
                        if total > 0 {
                            Text("\(ByteCountFormatter.string(fromByteCount: written, countStyle: .file)) / \(ByteCountFormatter.string(fromByteCount: total, countStyle: .file))")
                                .monospacedDigit()
                        }
                    }
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                }
            case .verifying(let stage):
                HStack(spacing: 8) {
                    ProgressView()
                        .controlSize(.small)
                    Text(stage)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            case .readyToRelaunch(_, _, _, let ver):
                HStack(spacing: 8) {
                    Image(systemName: "checkmark.shield.fill")
                        .foregroundStyle(.green)
                    Text("FocalBay v\(ver) verified (SHA-256, Apple Developer ID & Notarization). Ready to restart and update.")
                        .font(.caption)
                        .foregroundStyle(.primary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.green.opacity(0.10), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
            case .installing:
                HStack(spacing: 8) {
                    ProgressView()
                        .controlSize(.small)
                    Text("Finishing active tasks and restarting FocalBay…")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            case .failed(let message):
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                    Text(message)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.orange.opacity(0.10), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
            }

            let isLiveSessionActive = engine.isRecording || engine.isStreaming || engine.virtualCamera.externalViewerStatus.count > 0
            if isLiveSessionActive {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                    Text("Live output or recording is active. Install after this session ends so you don't interrupt your call or take.")
                        .font(.caption2)
                        .foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.orange.opacity(0.10), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
            }

            HStack(spacing: 8) {
                Menu("More") {
                    Button("Download DMG in Browser") {
                        NSWorkspace.shared.open(release.preferredDownloadURL)
                    }
                    Button("View Release Notes on GitHub") {
                        NSWorkspace.shared.open(release.releasePageURL)
                    }
                    Divider()
                    Button(copiedBrewUpgrade ? "Copied brew command" : "Copy Homebrew Upgrade Command") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(AppUpdateChecker.homebrewUpgradeCommand, forType: .string)
                        copiedBrewUpgrade = true
                        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) {
                            copiedBrewUpgrade = false
                        }
                    }
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .controlSize(.small)

                Spacer()

                Button("Later") {
                    engine.dismissedUpdateTag = release.tagName
                    engine.installUpdateWhenSessionEnds = false
                    engine.discardStagedUpdateIfNeeded()
                    engine.showingUpdateSheet = false
                }
                .keyboardShortcut(.cancelAction)
                .disabled(engine.updateInstallState.isBusy)

                switch engine.updateInstallState {
                case .readyToRelaunch:
                    if isLiveSessionActive {
                        Button("Restart Now", role: .destructive) {
                            Task { await engine.installStagedUpdateAndRelaunch() }
                        }
                        .buttonStyle(.bordered)
                        Button("Install After Session") {
                            engine.installUpdateWhenSessionEnds = true
                            engine.showingUpdateSheet = false
                            engine.notify("Update verified and queued — FocalBay will install once your recording/stream ends.")
                        }
                        .buttonStyle(.borderedProminent)
                        .keyboardShortcut(.defaultAction)
                    } else {
                        Button("Restart & Install") {
                            Task { await engine.installStagedUpdateAndRelaunch() }
                        }
                        .buttonStyle(.borderedProminent)
                        .keyboardShortcut(.defaultAction)
                    }
                case .downloading, .verifying, .installing:
                    Button("Installing…") {}
                        .buttonStyle(.borderedProminent)
                        .disabled(true)
                default:
                    Button("Install Update") {
                        Task { await engine.startInAppUpdateDownload() }
                    }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                }
            }
        }
        .padding(20)
        .frame(width: 500)
    }

    // MARK: - Helpers & Styling

    private var toolbarDivider: some View {
        Rectangle()
            .fill(Color.primary.opacity(0.12))
            .frame(width: 1, height: 20)
    }

    private func pillBackground(active: Bool) -> some View {
        RoundedRectangle(cornerRadius: 6, style: .continuous)
            .fill(active ? Color.accentColor.opacity(0.16) : Color.primary.opacity(0.07))
    }

    private func pillBorder(active: Bool) -> some View {
        RoundedRectangle(cornerRadius: 6, style: .continuous)
            .strokeBorder(active ? Color.accentColor.opacity(0.55) : Color.primary.opacity(0.12), lineWidth: 1)
    }

    private var enabledRTMPCount: Int {
        engine.project.rtmpDestinations.filter { $0.enabled && !$0.fullRTMPURL.isEmpty }.count
    }

    private var appearanceIcon: String {
        switch engine.project.appearance {
        case .dark: return "moon.fill"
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
        // Truthful sending count (`FIX-05`): never mask a failed destination with max(active, enabled)!
        let total = max(store.telemetry.enabledStreamCount, enabledRTMPCount)
        if isStreaming && total > 0 {
            Text("\(store.telemetry.activeStreamCount)/\(total)")
                .font(.system(size: 10, weight: .bold, design: .rounded))
                .monospacedDigit()
                .foregroundStyle(store.telemetry.activeStreamCount == total ? Color.red : Color.orange)
                .padding(.horizontal, 5)
                .padding(.vertical, 1)
                .background(Capsule().fill(Color.white))
        } else if !isStreaming && enabledRTMPCount > 0 {
            Text("\(enabledRTMPCount)")
                .font(.system(size: 10, weight: .bold, design: .rounded))
                .monospacedDigit()
                .foregroundStyle(Color.primary)
                .padding(.horizontal, 5)
                .padding(.vertical, 1)
                .background(Capsule().fill(Color.primary.opacity(0.14)))
        }
    }
}

private struct ToolbarVirtualCamMenu: View {
    @ObservedObject var engine: StudioEngine
    @ObservedObject var store: StudioTelemetryStore

    private var status: VirtualCameraViewerStatus {
        store.telemetry.virtualCameraViewerStatus
    }

    private var dotColor: Color {
        if !engine.project.virtualCameraEnabled { return .secondary }
        switch store.telemetry.virtualCameraState {
        case .activating, .needsApproval: return .orange
        case .error: return .red
        default: break
        }
        switch status {
        case .inUse: return .green
        case .ready, .viewerStatusUnknown: return .blue
        case .stalled: return .orange
        case .disconnected: return .red
        case .off: return .secondary
        }
    }

    private var labelText: String {
        if !engine.project.virtualCameraEnabled { return "Camera Off" }
        switch store.telemetry.virtualCameraState {
        case .activating: return "Activating…"
        case .needsApproval: return "Approve Camera"
        case .error: return "Camera Disconnected"
        default: return status.shortLabel
        }
    }

    var body: some View {
        Menu {
            Section("Virtual Camera") {
                Text("Status: \(labelText)")
                if store.telemetry.virtualCameraNegotiatedWidth > 0 && store.telemetry.virtualCameraNegotiatedHeight > 0 {
                    Text("Negotiated: \(store.telemetry.virtualCameraNegotiatedWidth)×\(store.telemetry.virtualCameraNegotiatedHeight)")
                }
                if store.telemetry.virtualCameraLastFrameAgeSeconds > 0 && store.telemetry.virtualCameraLastFrameAgeSeconds < 600 {
                    Text(String(format: "Last frame sent: %.1fs ago", store.telemetry.virtualCameraLastFrameAgeSeconds))
                }
                if !engine.virtualCamStatusMessage.isEmpty {
                    Text(engine.virtualCamStatusMessage)
                }
            }
            Divider()
            Button {
                engine.toggleVirtualCameraBridge()
            } label: {
                Label(
                    engine.project.virtualCameraEnabled ? "Turn Off Virtual Camera" : "Turn On Virtual Camera",
                    systemImage: engine.project.virtualCameraEnabled ? "video.slash" : "video"
                )
            }
            Button {
                Task { await engine.runSetupCheck() }
            } label: {
                Label("Check Setup", systemImage: "checkmark.shield")
            }
            Button {
                engine.installVirtualCameraExtension()
            } label: {
                Label("Install / Update Virtual Camera", systemImage: "arrow.down.app")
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
                Text(labelText)
                    .font(.system(size: 11.5, weight: .semibold))
                    .lineLimit(1)
            }
            .padding(.horizontal, 9)
            .frame(height: 28)
            .background(Capsule().fill(dotColor.opacity(0.12)))
            .overlay(Capsule().strokeBorder(dotColor.opacity(0.32), lineWidth: 1))
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .help("Virtual Camera: \(labelText)")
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
        .frame(height: 28)
        .background(Capsule().fill(Color.primary.opacity(0.06)))
        .overlay(Capsule().strokeBorder(Color.primary.opacity(0.10), lineWidth: 1))
        .help(
            "Output: \(store.telemetry.outputWidth)×\(store.telemetry.outputHeight) @ \(store.telemetry.targetFPS) fps\n" +
            "Completed: \(String(format: "%.1f", store.telemetry.actualFPS)) FPS · Render: \(String(format: "%.2f", store.telemetry.renderTimeMs)) ms\n" +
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
}
