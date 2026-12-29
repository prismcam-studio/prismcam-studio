import SwiftUI
import PrismCamCore

/// Bottom studio preset switcher dock with live 16:9 scene thumbnails, hotkey badges,
/// red LIVE / green PVW tally borders, transition selector & duration control,
/// quick Cut/Auto buttons, and rename/duplicate/delete management.
public struct PresetDockView: View {
    @ObservedObject var engine: StudioEngine

    @State private var renamingPreset: ScenePreset?
    @State private var renameDraft: String = ""

    public init(engine: StudioEngine) {
        self.engine = engine
    }

    public var body: some View {
        VStack(spacing: 0) {
            headerBar
            Divider()
            presetsStrip
        }
        .background(.ultraThinMaterial)
    }

    // MARK: - Dock Header Bar

    private var headerBar: some View {
        HStack(spacing: 10) {
            // Left: SCENES + count + New Scene button
            HStack(spacing: 7) {
                Text("SCENES")
                    .font(.system(size: 10.5, weight: .bold, design: .rounded))
                    .tracking(0.8)
                    .foregroundStyle(.secondary)

                Text("\(engine.project.presets.count)")
                    .font(.system(size: 10, weight: .semibold, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)

                Button {
                    engine.addPreset()
                } label: {
                    Label("New Scene", systemImage: "plus")
                        .font(.system(size: 11, weight: .medium))
                        .padding(.horizontal, 8)
                        .frame(height: 24)
                        .background(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .fill(Color.primary.opacity(0.07))
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .strokeBorder(Color.primary.opacity(0.12), lineWidth: 1)
                        )
                }
                .buttonStyle(.plain)
                .help("Add a new scene")
            }

            Spacer(minLength: 8)

            // Right: Broadcast Transition + Cut/Auto controls (hidden in Simple Mode unless Studio Dual-View is active)
            if engine.project.interfaceMode == .pro || engine.project.studioModeEnabled {
                HStack(spacing: 7) {
                    Picker("Transition", selection: $engine.project.transitionKind) {
                        ForEach(TransitionKind.allCases) { kind in
                            Text(kind.rawValue).tag(kind)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.menu)
                    .controlSize(.small)
                    .frame(width: 96)

                    HStack(spacing: 4) {
                        Slider(value: $engine.project.transitionDuration, in: 0.1...2.0, step: 0.05)
                            .controlSize(.small)
                            .frame(width: 68)
                            .help("Transition Duration (0.1s – 2.0s)")

                        Text(String(format: "%.1fs", engine.project.transitionDuration))
                            .font(.system(size: 10, weight: .medium, design: .monospaced))
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                            .frame(width: 28, alignment: .trailing)
                    }

                    Divider()
                        .frame(height: 15)

                    HStack(spacing: 5) {
                        Button {
                            engine.triggerStudioTransition(instantCut: true)
                        } label: {
                            Text("Cut")
                                .font(.system(size: 11, weight: .semibold, design: .rounded))
                                .padding(.horizontal, 9)
                                .frame(height: 24)
                                .background(
                                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                                        .fill(Color.primary.opacity(0.08))
                                )
                                .overlay(
                                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                                        .strokeBorder(Color.primary.opacity(0.14), lineWidth: 1)
                                )
                        }
                        .buttonStyle(.plain)
                        .help("Instant Cut to Program")

                        Button {
                            engine.triggerStudioTransition(instantCut: false)
                        } label: {
                            Text("Auto")
                                .font(.system(size: 11, weight: .semibold, design: .rounded))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 10)
                                .frame(height: 24)
                                .background(
                                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                                        .fill(Color.accentColor)
                                )
                        }
                        .buttonStyle(.plain)
                        .help("Auto Transition (\(engine.project.transitionKind.rawValue))")
                    }
                }
            }
        }
        .padding(.horizontal, 12)
        .frame(height: 36)
    }

    // MARK: - Horizontal Preset Cards ScrollView

    private var presetsStrip: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            LazyHStack(spacing: 10) {
                ForEach(engine.project.presets) { preset in
                    let isLive = engine.project.activePresetID == preset.id
                    let isPreview = engine.project.studioModeEnabled && engine.project.previewPresetID == preset.id

                    PresetCardThumbnailBridge(
                        thumbnailStore: engine.thumbnailStore,
                        videoSurfaceBus: engine.videoSurfaceBus,
                        preset: preset,
                        isLive: isLive,
                        isPreview: isPreview,
                        canDelete: engine.project.presets.count > 1,
                        isRenaming: Binding(
                            get: { renamingPreset?.id == preset.id },
                            set: { active in
                                if !active && renamingPreset?.id == preset.id {
                                    renamingPreset = nil
                                }
                            }
                        ),
                        renameDraft: $renameDraft,
                        onHoverChanged: { hovering in
                            engine.setHoveredPresetForPreload(hovering ? preset.id : nil)
                        },
                        onSelect: {
                            engine.selectPreset(preset.id)
                        },
                        onDoubleClickCut: {
                            engine.selectPreset(preset.id, instantCut: true)
                        },
                        onTransitionLive: {
                            engine.switchProgram(to: preset.id, kind: engine.project.transitionKind)
                        },
                        onRename: {
                            renameDraft = preset.name
                            renamingPreset = preset
                        },
                        onCommitRename: {
                            commitRename(for: preset)
                        },
                        onDuplicate: {
                            engine.duplicatePreset(preset.id)
                        },
                        onDelete: {
                            engine.deletePreset(preset.id)
                        }
                    )
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func commitRename(for preset: ScenePreset) {
        let trimmed = renameDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        engine.renamePreset(preset.id, name: trimmed)
        renamingPreset = nil
    }
}

// MARK: - Individual 16:9 Scene Card

private struct PresetCardView: View {
    let preset: ScenePreset
    let thumbnail: CGImage?
    let videoSurfaceBus: VideoSurfaceBus
    let isLive: Bool
    let isPreview: Bool
    let canDelete: Bool
    @Binding var isRenaming: Bool
    @Binding var renameDraft: String

    let onHoverChanged: (Bool) -> Void
    let onSelect: () -> Void
    let onDoubleClickCut: () -> Void
    let onTransitionLive: () -> Void
    let onRename: () -> Void
    let onCommitRename: () -> Void
    let onDuplicate: () -> Void
    let onDelete: () -> Void

    @State private var isHovered: Bool = false

    private var borderColor: Color {
        if isLive { return .red }
        if isPreview { return .green }
        return isHovered ? Color.primary.opacity(0.32) : Color.primary.opacity(0.14)
    }

    private var borderWidth: CGFloat {
        (isLive || isPreview) ? 2.0 : 1.0
    }

    var body: some View {
        VStack(spacing: 0) {
            // 16:9 Thumbnail Area (Zero-Copy Hardware Live Surface for active LIVE/PVW cards)
            ZStack {
                if let cgImage = thumbnail {
                    Image(decorative: cgImage, scale: 1.0)
                        .resizable()
                        .interpolation(.medium)
                        .aspectRatio(contentMode: .fill)
                        .frame(width: 168, height: 94.5)
                        .clipped()
                } else {
                    Color(rgba: preset.backgroundColor)
                        .frame(width: 168, height: 94.5)
                        .overlay {
                            Image(systemName: "rectangle.stack")
                                .font(.system(size: 16, weight: .light))
                                .foregroundStyle(.white.opacity(0.45))
                        }
                }

                if let liveChannel: VideoSurfaceChannel = isLive ? .program : (isPreview ? .preview : nil) {
                    LiveVideoSurfaceView(
                        bus: videoSurfaceBus,
                        channel: liveChannel,
                        videoGravity: .resizeAspectFill,
                        passThroughClicks: true
                    )
                    .frame(width: 168, height: 94.5)
                    .clipped()
                }

                // Top-left hotkey badge + Top-right LIVE / PVW badges
                VStack {
                    HStack(alignment: .top, spacing: 4) {
                        if let digit = preset.hotkeyDigit, (1...9).contains(digit) {
                            Text("\(digit)")
                                .font(.system(size: 9.5, weight: .heavy, design: .monospaced))
                                .foregroundStyle(.white)
                                .frame(width: 18, height: 18)
                                .background(
                                    RoundedRectangle(cornerRadius: 4, style: .continuous)
                                        .fill(Color.black.opacity(0.72))
                                )
                                .overlay(
                                    RoundedRectangle(cornerRadius: 4, style: .continuous)
                                        .strokeBorder(Color.white.opacity(0.28), lineWidth: 0.75)
                                )
                        }

                        Spacer()

                        HStack(spacing: 3) {
                            if isPreview {
                                Text("PVW")
                                    .font(.system(size: 8.5, weight: .heavy, design: .rounded))
                                    .tracking(0.6)
                                    .foregroundStyle(.white)
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 2)
                                    .background(Capsule().fill(Color.green))
                            }
                            if isLive {
                                Text("LIVE")
                                    .font(.system(size: 8.5, weight: .heavy, design: .rounded))
                                    .tracking(0.6)
                                    .foregroundStyle(.white)
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 2)
                                    .background(Capsule().fill(Color.red))
                            }
                        }
                    }
                    .padding(6)

                    Spacer()
                }
            }
            .frame(width: 168, height: 94.5)
            .clipped()

            // Footer Bar with Name + Hover Actions Menu
            HStack(spacing: 6) {
                Text(preset.name)
                    .font(.system(size: 11, weight: isLive || isPreview ? .bold : .medium))
                    .foregroundStyle(.primary)
                    .lineLimit(1)

                Spacer(minLength: 2)

                if isHovered {
                    Menu {
                        presetMenuContent
                    } label: {
                        Image(systemName: "ellipsis.circle.fill")
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                    }
                    .menuStyle(.borderlessButton)
                    .fixedSize()
                }
            }
            .padding(.horizontal, 8)
            .frame(width: 168, height: 24)
            .background(Color.primary.opacity(0.05))
        }
        .frame(width: 168)
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(borderColor, lineWidth: borderWidth)
        )
        .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        .onHover { hovering in
            withAnimation(.easeInOut(duration: 0.12)) {
                isHovered = hovering
            }
            onHoverChanged(hovering)
        }
        .popover(isPresented: $isRenaming, arrowEdge: .top) {
            VStack(alignment: .leading, spacing: 10) {
                Text("Rename Scene")
                    .font(.system(size: 12, weight: .semibold))
                TextField("Scene Name", text: $renameDraft)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit { onCommitRename() }
                HStack {
                    Spacer()
                    Button("Cancel") { isRenaming = false }
                        .controlSize(.small)
                    Button("Rename Scene") { onCommitRename() }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        .disabled(renameDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .padding(12)
            .frame(width: 240)
        }
        .onTapGesture(count: 2) {
            onDoubleClickCut()
        }
        .onTapGesture(count: 1) {
            onSelect()
        }
        .contextMenu {
            presetMenuContent
        }
        .help("\(preset.name) — Click to select, double-click to cut live")
    }

    @ViewBuilder
    private var presetMenuContent: some View {
        Button {
            onDoubleClickCut()
        } label: {
            Label("Cut Live Now", systemImage: "scissors")
        }

        Button {
            onTransitionLive()
        } label: {
            Label("Transition Live", systemImage: "arrow.left.arrow.right")
        }

        Divider()

        Button {
            onRename()
        } label: {
            Label("Rename Scene…", systemImage: "pencil")
        }

        Button {
            onDuplicate()
        } label: {
            Label("Duplicate Scene", systemImage: "plus.square.on.square")
        }

        Divider()

        Button(role: .destructive) {
            onDelete()
        } label: {
            Label("Delete Scene", systemImage: "trash")
        }
        .disabled(!canDelete)
    }
}

private struct PresetCardThumbnailBridge: View {
    @ObservedObject var thumbnailStore: PresetThumbnailStore
    let videoSurfaceBus: VideoSurfaceBus
    let preset: ScenePreset
    let isLive: Bool
    let isPreview: Bool
    let canDelete: Bool
    @Binding var isRenaming: Bool
    @Binding var renameDraft: String
    let onHoverChanged: (Bool) -> Void
    let onSelect: () -> Void
    let onDoubleClickCut: () -> Void
    let onTransitionLive: () -> Void
    let onRename: () -> Void
    let onCommitRename: () -> Void
    let onDuplicate: () -> Void
    let onDelete: () -> Void

    var body: some View {
        PresetCardView(
            preset: preset,
            thumbnail: thumbnailStore.thumbnails[preset.id],
            videoSurfaceBus: videoSurfaceBus,
            isLive: isLive,
            isPreview: isPreview,
            canDelete: canDelete,
            isRenaming: $isRenaming,
            renameDraft: $renameDraft,
            onHoverChanged: onHoverChanged,
            onSelect: onSelect,
            onDoubleClickCut: onDoubleClickCut,
            onTransitionLive: onTransitionLive,
            onRename: onRename,
            onCommitRename: onCommitRename,
            onDuplicate: onDuplicate,
            onDelete: onDelete
        )
    }
}
