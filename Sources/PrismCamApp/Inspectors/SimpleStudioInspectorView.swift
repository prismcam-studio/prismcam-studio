import SwiftUI
import AppKit
import UniformTypeIdentifiers
import PrismCamCore
import PrismCamRender

/// Calm, Apple-native Simple Mode studio inspector putting the 4 everyday webcam &
/// presentation controls upfront (AI Auto-Tune, Neural Engine Virtual BG, Color & .cube LUTs,
/// Camera/Screen/1080p Auto-Size/Live Drawing) while Pro Mode remains 1 click away.
public struct SimpleStudioInspectorView: View {
    @ObservedObject private var engine: StudioEngine
    @State private var showingAIDirectorSheet: Bool = false
    @State private var lutErrorMessage: String?

    public init(engine: StudioEngine) {
        self.engine = engine
    }

    public var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                aiDirectorCard

                if let camLayer = engine.primaryCameraLayerBinding {
                    virtualBackgroundCard(camLayer)
                    colorAndLUTCard(camLayer)
                }

                cameraAndPresentationCard
                proUpgradeFooterCard
            }
            .padding(12)
        }
        .sheet(isPresented: $showingAIDirectorSheet) {
            AIStudioDirectorSheet(engine: engine)
        }
    }

    // MARK: - 1. AI Picture & Studio Director

    private var aiDirectorCard: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 8) {
                Image(systemName: "sparkles.tv")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(Color.accentColor)
                Text("AI Picture & Studio Director")
                    .font(.system(size: 12.5, weight: .bold))
                Spacer()
                if engine.isMCPServerRunning {
                    HStack(spacing: 4) {
                        Circle()
                            .fill(engine.activeMCPClientName != nil ? Color.cyan : Color.green)
                            .frame(width: 6, height: 6)
                        Text(engine.activeMCPClientName != nil ? "AI ACTIVE" : "MCP LIVE")
                            .font(.system(size: 9, weight: .bold, design: .monospaced))
                    }
                    .foregroundStyle(engine.activeMCPClientName != nil ? Color.cyan : Color.green)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background((engine.activeMCPClientName != nil ? Color.cyan : Color.green).opacity(0.16), in: Capsule())
                    .help(
                        engine.activeMCPClientName.map { "\($0) is connected on 127.0.0.1:\(engine.project.mcpServerPort)" }
                            ?? "Local MCP server listening on 127.0.0.1:\(engine.project.mcpServerPort)"
                    )
                } else if engine.project.mcpServerEnabled {
                    Text("MCP ERROR")
                        .font(.system(size: 9, weight: .bold, design: .monospaced))
                        .foregroundStyle(Color.orange)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.orange.opacity(0.16), in: Capsule())
                        .help(engine.mcpServer.lastError ?? "Local MCP server failed to bind port \(engine.project.mcpServerPort)")
                } else {
                    Text("ON-DEVICE")
                        .font(.system(size: 9, weight: .bold, design: .monospaced))
                        .foregroundStyle(Color.accentColor)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.accentColor.opacity(0.14), in: Capsule())
                        .help("1-Click Auto-Tune runs locally on Apple Silicon (no cloud required). Click AI Director… to enable MCP.")
                }
            }

            Text("Instant Apple Vision Auto-Tune · Local MCP (Claude / Cursor / Antigravity) · Ollama")
                .font(.system(size: 10.5))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            HStack(spacing: 8) {
                Button {
                    _ = engine.runOnDeviceFaceAwareAutoTune(goal: .naturalStudio)
                } label: {
                    Label("Auto-Tune", systemImage: "wand.and.stars")
                        .font(.system(size: 11.5, weight: .semibold))
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.regular)

                Button("AI Director…") {
                    showingAIDirectorSheet = true
                }
                .buttonStyle(.bordered)
                .controlSize(.regular)

                if engine.canRevertAILook {
                    Button {
                        engine.revertAILookRecipe()
                    } label: {
                        Image(systemName: "arrow.uturn.backward")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.regular)
                    .help("Revert last Auto-Tune / AI Director look")
                }
            }
        }
        .padding(12)
        .background(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .fill(Color.accentColor.opacity(0.07))
                .overlay(
                    RoundedRectangle(cornerRadius: 11, style: .continuous)
                        .stroke(Color.accentColor.opacity(0.28), lineWidth: 1)
                )
        )
    }

    // MARK: - 2. Neural Engine Virtual Background

    private func virtualBackgroundCard(_ layer: Binding<SceneLayer>) -> some View {
        let mode = layer.wrappedValue.virtualBackground.mode
        let isActive = mode != .off
        let quickModes: [(label: String, mode: VirtualBackgroundMode)] = [
            ("Off", .off),
            ("Blur", .blur),
            ("Studio", .builtInStudio),
            ("Cutout", .remove)
        ]

        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label("Neural Engine Virtual BG", systemImage: "person.and.background.dotted")
                    .font(.system(size: 12.5, weight: .bold))
                Spacer()
                Text(isActive ? mode.rawValue.uppercased() : "OFF")
                    .font(.system(size: 9, weight: .bold, design: .monospaced))
                    .foregroundStyle(isActive ? Color.green : .secondary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background((isActive ? Color.green : Color.secondary).opacity(0.16), in: Capsule())
            }

            HStack(spacing: 6) {
                ForEach(quickModes, id: \.mode) { item in
                    let selected = mode == item.mode
                    Button {
                        layer.virtualBackground.mode.wrappedValue = item.mode
                    } label: {
                        Text(item.label)
                            .font(.system(size: 11, weight: selected ? .bold : .medium))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 6)
                            .background(
                                RoundedRectangle(cornerRadius: 7, style: .continuous)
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
                        .font(.system(size: 11, weight: .medium))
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

            Button {
                engine.openProTab(.background)
            } label: {
                HStack(spacing: 4) {
                    Text("Custom Image, Video & Green Screen")
                        .font(.system(size: 10.5, weight: .medium))
                    Image(systemName: "chevron.right")
                        .font(.system(size: 9, weight: .bold))
                }
                .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
        }
        .padding(12)
        .background(cardBackground)
    }

    // MARK: - 3. Color Look & Custom .cube 3D LUT

    private func colorAndLUTCard(_ layer: Binding<SceneLayer>) -> some View {
        let color = layer.wrappedValue.color
        let lutPath = color.customLUTPath?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let hasLUT = !lutPath.isEmpty

        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label("Color & .cube 3D LUT", systemImage: "camera.filters")
                    .font(.system(size: 12.5, weight: .bold))
                Spacer()
                if !color.isIdentity {
                    Button("Reset") {
                        layer.color.wrappedValue = ColorAdjustment()
                        lutErrorMessage = nil
                    }
                    .buttonStyle(.borderless)
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(Color.accentColor)
                }
            }

            HStack(spacing: 8) {
                Text("Studio Look")
                    .font(.system(size: 11, weight: .medium))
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

            Divider()

            if hasLUT {
                HStack(spacing: 6) {
                    Image(systemName: "cube.transparent")
                        .font(.system(size: 11))
                        .foregroundStyle(Color.accentColor)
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
                    Text("Custom 3D LUT")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button {
                        pickCubeLUT(into: layer)
                    } label: {
                        Label("Import .cube…", systemImage: "square.and.arrow.down")
                            .font(.system(size: 11, weight: .medium))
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
        }
        .padding(12)
        .background(cardBackground)
    }

    // MARK: - 4. Camera, Screen Presentation & Whiteboard

    private var cameraAndPresentationCard: some View {
        let webcamIndex = engine.project.sources.firstIndex(where: { $0.kind == .webcam })
        let screenIndex = engine.project.sources.firstIndex(where: {
            $0.kind == .screenDisplay || $0.kind == .appWindow || $0.kind == .screenRegion
        })

        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label("Camera & Presentation", systemImage: "display")
                    .font(.system(size: 12.5, weight: .bold))
                Spacer()
                Text("1080p Smart Fit")
                    .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                    .foregroundStyle(.secondary)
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
                    .frame(maxWidth: 210)
                }
            }

            // Compact 1-click Layout Templates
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
                                .font(.system(size: 10.5, weight: .semibold))
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 6)
                        .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                    }
                    .buttonStyle(.plain)
                }
            }

            Divider()

            if let scrIdx = screenIndex {
                Toggle("Auto-size presentation to 1080p", isOn: Binding(
                    get: { engine.project.sources[scrIdx].autoFit1080p },
                    set: { newVal in
                        engine.project.sources[scrIdx].autoFit1080p = newVal
                        engine.syncAllSources()
                    }
                ))
                .toggleStyle(.switch)
                .controlSize(.mini)
                .font(.system(size: 11.5, weight: .medium))
            } else {
                Button {
                    engine.shareScreenWithPresenterBubble()
                } label: {
                    Label("Share Screen (Auto-Fit 1080p + PiP)", systemImage: "rectangle.inset.filled.and.person.filled")
                        .font(.system(size: 11, weight: .semibold))
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }

            HStack {
                Toggle("Live Whiteboard Pen", isOn: Binding(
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
                .font(.system(size: 11.5, weight: .medium))

                if !engine.project.overlays.annotations.isEmpty {
                    Button("Clear") {
                        engine.project.overlays.annotations.removeAll()
                    }
                    .buttonStyle(.borderless)
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(.secondary)
                }
            }
        }
        .padding(12)
        .background(cardBackground)
    }

    // MARK: - Pro Mode Discovery Footer

    private var proUpgradeFooterCard: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Need full studio controls?")
                    .font(.system(size: 11.5, weight: .semibold))
                Text("UVC hardware, Chroma Key, Audio Mixer, Multi-RTMP, Slides, NDI & Hotkeys.")
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 4)
            Button("Open Pro") {
                withAnimation(.easeInOut(duration: 0.16)) {
                    engine.project.interfaceMode = .pro
                }
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
        }
        .padding(11)
        .background(cardBackground)
    }

    // MARK: - Helpers

    private func simpleSlider(title: String, value: Binding<Double>, range: ClosedRange<Double>, formatted: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack {
                Text(title)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.secondary)
                Spacer()
                Text(formatted)
                    .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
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
        RoundedRectangle(cornerRadius: 11, style: .continuous)
            .fill(Color.primary.opacity(0.045))
            .overlay(
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .stroke(Color.primary.opacity(0.085), lineWidth: 1)
            )
    }
}
