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
        .sheet(item: $renamingPreset) { preset in
            renamePresetSheet(for: preset)
        }
    }

    // MARK: - Dock Header Bar

    private var headerBar: some View {
        HStack(spacing: 10) {
            // Left: PRESETS + count badge + New Preset button
            HStack(spacing: 7) {
                Text("PRESETS")
                    .font(.system(size: 10.5, weight: .heavy, design: .rounded))
                    .tracking(0.9)
                    .foregroundStyle(.secondary)

                Text("\(engine.project.presets.count)")
                    .font(.system(size: 10, weight: .bold, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(.primary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 1.5)
                    .background(Capsule().fill(Color.primary.opacity(0.10)))

                Button {
                    engine.addPreset()
                } label: {
                    Label("New Preset", systemImage: "plus")
                        .font(.system(size: 11, weight: .semibold))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .fill(Color.primary.opacity(0.08))
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .strokeBorder(Color.primary.opacity(0.12), lineWidth: 1)
                        )
                }
                .buttonStyle(.plain)
                .help("Add a new scene preset")
            }

            Spacer(minLength: 8)

            // Right: Transition Picker + Compact Duration Slider + Cut / Auto buttons
            HStack(spacing: 7) {
                HStack(spacing: 4) {
                    Image(systemName: "wand.and.rays")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.secondary)

                    Picker("Transition", selection: $engine.project.transitionKind) {
                        ForEach(TransitionKind.allCases) { kind in
                            Text(kind.rawValue).tag(kind)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.menu)
                    .controlSize(.small)
                    .frame(width: 96)
                }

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
                            .font(.system(size: 11, weight: .bold, design: .rounded))
                            .padding(.horizontal, 9)
                            .padding(.vertical, 4)
                            .background(
                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    .fill(Color.primary.opacity(0.10))
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    .strokeBorder(Color.primary.opacity(0.16), lineWidth: 1)
                            )
                    }
                    .buttonStyle(.plain)
                    .help("Instant Cut to Program")

                    Button {
                        engine.triggerStudioTransition(instantCut: false)
                    } label: {
                        HStack(spacing: 4) {
                            if engine.transitionState.isActive {
                                Circle()
                                    .fill(Color.white)
                                    .frame(width: 5, height: 5)
                            }
                            Text("Auto")
                                .font(.system(size: 11, weight: .bold, design: .rounded))
                        }
                        .foregroundStyle(.white)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 4)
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

    // MARK: - Rename Modal Sheet

    private func renamePresetSheet(for preset: ScenePreset) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Rename Preset")
                .font(.headline)

            TextField("Preset Name", text: $renameDraft)
                .textFieldStyle(.roundedBorder)
                .onSubmit {
                    commitRename(for: preset)
                }

            HStack {
                Spacer()
                Button("Cancel") {
                    renamingPreset = nil
                }
                .keyboardShortcut(.cancelAction)

                Button("Save") {
                    commitRename(for: preset)
                }
                .keyboardShortcut(.defaultAction)
                .disabled(renameDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(20)
        .frame(width: 320)
    }

    private func commitRename(for preset: ScenePreset) {
        let trimmed = renameDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        engine.renamePreset(preset.id, name: trimmed)
        renamingPreset = nil
    }
}

// MARK: - Individual 16:9 Preset Card

private struct PresetCardView: View {
    let preset: ScenePreset
    let thumbnail: CGImage?
    let videoSurfaceBus: VideoSurfaceBus
    let isLive: Bool
    let isPreview: Bool
    let canDelete: Bool

    let onSelect: () -> Void
    let onDoubleClickCut: () -> Void
    let onTransitionLive: () -> Void
    let onRename: () -> Void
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
                    LinearGradient(
                        colors: [
                            Color(rgba: preset.backgroundColor),
                            Color(rgba: preset.backgroundColor).opacity(0.65),
                            Color.black.opacity(0.85)
                        ],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                    .frame(width: 168, height: 94.5)
                    .overlay {
                        VStack(spacing: 4) {
                            Image(systemName: "rectangle.stack")
                                .font(.system(size: 18, weight: .light))
                                .foregroundStyle(.white.opacity(0.55))
                            Text("\(preset.layers.count) \(preset.layers.count == 1 ? "Layer" : "Layers")")
                                .font(.system(size: 9.5, weight: .medium))
                                .foregroundStyle(.white.opacity(0.45))
                        }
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
                } else {
                    Text("\(preset.layers.count)L")
                        .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                        .foregroundStyle(.tertiary)
                }
            }
            .padding(.horizontal, 8)
            .frame(width: 168, height: 24)
            .background(Color.primary.opacity(0.06))
        }
        .frame(width: 168)
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(borderColor, lineWidth: borderWidth)
        )
        .shadow(
            color: isLive ? Color.red.opacity(0.32) : (isPreview ? Color.green.opacity(0.28) : Color.black.opacity(0.18)),
            radius: isLive || isPreview ? 6 : 3,
            y: 2
        )
        .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        .onHover { hovering in
            withAnimation(.easeInOut(duration: 0.12)) {
                isHovered = hovering
            }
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
            Label("Transition Live", systemImage: "wand.and.rays")
        }

        Divider()

        Button {
            onRename()
        } label: {
            Label("Rename…", systemImage: "pencil")
        }

        Button {
            onDuplicate()
        } label: {
            Label("Duplicate", systemImage: "plus.square.on.square")
        }

        Divider()

        Button(role: .destructive) {
            onDelete()
        } label: {
            Label("Delete Preset", systemImage: "trash")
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
    let onSelect: () -> Void
    let onDoubleClickCut: () -> Void
    let onTransitionLive: () -> Void
    let onRename: () -> Void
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
            onSelect: onSelect,
            onDoubleClickCut: onDoubleClickCut,
            onTransitionLive: onTransitionLive,
            onRename: onRename,
            onDuplicate: onDuplicate,
            onDelete: onDelete
        )
    }
}
