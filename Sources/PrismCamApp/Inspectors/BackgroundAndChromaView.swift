import SwiftUI
import AppKit
import UniformTypeIdentifiers
import PrismCamCore

public struct BackgroundAndChromaView: View {
    @ObservedObject private var engine: StudioEngine

    public init(engine: StudioEngine) {
        self.engine = engine
    }

    public var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                if let layerBinding = engine.selectedLayerBinding {
                    activeLayerContextBar(layerBinding.wrappedValue)
                    aiVirtualBackgroundCard(layerBinding)
                    proChromaKeyCard(layerBinding)
                } else {
                    noLayerSelectedCard
                }
            }
            .padding(12)
        }
        .onAppear {
            autoTargetCameraLayerIfAppropriate()
        }
    }

    private func preferredCameraLayer(in layers: [SceneLayer]) -> SceneLayer? {
        layers.first { layer in
            guard layer.isVisible,
                  let kind = engine.project.sources.first(where: { $0.id == layer.sourceID })?.kind else {
                return false
            }
            return kind == .webcam || kind == .mobileCompanion
        }
    }

    private func autoTargetCameraLayerIfAppropriate() {
        let allLayers = (engine.editingPreset?.layers ?? []) + engine.project.globalLayers
        if let selectedID = engine.selectedLayerID,
           let current = allLayers.first(where: { $0.id == selectedID }) {
            let currentKind = engine.project.sources.first(where: { $0.id == current.sourceID })?.kind
            if currentKind != .webcam && currentKind != .mobileCompanion,
               let camLayer = preferredCameraLayer(in: allLayers) {
                engine.selectedLayerID = camLayer.id
            }
            return
        }
        engine.selectedLayerID = preferredCameraLayer(in: allLayers)?.id
            ?? engine.editingPreset?.layers.first?.id
            ?? engine.project.globalLayers.first?.id
    }

    // MARK: - Active Layer Context Bar

    private func activeLayerContextBar(_ layer: SceneLayer) -> some View {
        let allLayers = (engine.editingPreset?.layers ?? []) + engine.project.globalLayers
        let sourceKind = engine.project.sources.first(where: { $0.id == layer.sourceID })?.kind
        let isNonCameraLayer = (sourceKind != nil && sourceKind != .webcam && sourceKind != .mobileCompanion)
        let alternateCameraLayer = isNonCameraLayer ? preferredCameraLayer(in: allLayers) : nil

        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Image(systemName: sourceKind?.systemImage ?? "person.and.background.dotted")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(Color.accentColor)

                VStack(alignment: .leading, spacing: 1) {
                    Text("Target Layer")
                        .font(.system(size: 9, weight: .bold))
                        .foregroundStyle(.secondary)
                        .textCase(.uppercase)
                    Text(layer.name)
                        .font(.system(size: 12, weight: .semibold))
                        .lineLimit(1)
                }

                Spacer()

                if allLayers.count > 1 {
                    Menu {
                        ForEach(allLayers) { candidate in
                            Button {
                                engine.selectedLayerID = candidate.id
                            } label: {
                                HStack {
                                    Text(candidate.name)
                                    if candidate.id == layer.id {
                                        Image(systemName: "checkmark")
                                    }
                                }
                            }
                        }
                    } label: {
                        Label("Switch", systemImage: "arrow.left.arrow.right")
                            .font(.system(size: 10, weight: .medium))
                    }
                    .menuStyle(.borderedButton)
                    .controlSize(.mini)
                    .fixedSize()
                }
            }

            if let camLayer = alternateCameraLayer {
                HStack(spacing: 6) {
                    Image(systemName: "info.circle.fill")
                        .font(.system(size: 10))
                        .foregroundStyle(.orange)
                    Text("Non-camera layer selected.")
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("Target \(camLayer.name)") {
                        engine.selectedLayerID = camLayer.id
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(cardBackground)
    }

    // MARK: - 1. AI Virtual Background (Apple Neural Engine)

    private func aiVirtualBackgroundCard(_ layer: Binding<SceneLayer>) -> some View {
        let bg = layer.wrappedValue.virtualBackground
        let isActive = bg.mode != .off

        return VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 6) {
                Label("AI Virtual Background", systemImage: "person.and.background.dotted")
                    .font(.system(size: 12, weight: .semibold))
                Spacer()
                Text(isActive ? "ANE ACTIVE" : "OFF")
                    .font(.system(size: 9, weight: .bold, design: .monospaced))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(
                        (isActive ? Color.green : Color.secondary).opacity(0.18),
                        in: Capsule()
                    )
                    .foregroundStyle(isActive ? Color.green : .secondary)
            }

            Text("Apple Neural Engine real-time person segmentation — no green screen required.")
                .font(.system(size: 10))
                .foregroundStyle(.secondary)

            // Virtual Background Mode Grid Selector
            let modeColumns = [
                GridItem(.flexible(), spacing: 6),
                GridItem(.flexible(), spacing: 6),
                GridItem(.flexible(), spacing: 6)
            ]

            LazyVGrid(columns: modeColumns, spacing: 6) {
                ForEach(VirtualBackgroundMode.allCases) { mode in
                    let selected = bg.mode == mode
                    Button {
                        layer.virtualBackground.mode.wrappedValue = mode
                    } label: {
                        VStack(spacing: 4) {
                            Image(systemName: modeIcon(for: mode))
                                .font(.system(size: 14, weight: .medium))
                            Text(modeShortLabel(for: mode))
                                .font(.system(size: 10, weight: selected ? .semibold : .medium))
                                .lineLimit(1)
                                .minimumScaleFactor(0.8)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 8)
                        .padding(.horizontal, 4)
                        .background(
                            RoundedRectangle(cornerRadius: 7, style: .continuous)
                                .fill(selected ? Color.accentColor.opacity(0.20) : Color.primary.opacity(0.05))
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 7, style: .continuous)
                                .stroke(selected ? Color.accentColor : Color.primary.opacity(0.08), lineWidth: 1)
                        )
                        .foregroundStyle(selected ? Color.accentColor : .primary)
                    }
                    .buttonStyle(.plain)
                    .help(mode.rawValue)
                }
            }

            // Segmentation Quality Picker
            VStack(alignment: .leading, spacing: 4) {
                Text("Segmentation Quality")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.secondary)
                Picker("Segmentation Quality", selection: layer.virtualBackground.quality) {
                    Text("Fast 60fps").tag(SegmentationQuality.fast)
                    Text("Balanced").tag(SegmentationQuality.balanced)
                    Text("Accurate").tag(SegmentationQuality.accurate)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .controlSize(.small)
            }

            // Mode-specific controls
            if bg.mode == .blur {
                compactSlider(
                    title: "Blur Radius",
                    value: layer.virtualBackground.blurRadius,
                    range: 2.0...40.0,
                    formatted: "\(Int(bg.blurRadius.rounded())) px"
                )
            }

            if bg.mode == .solidColor {
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("Backdrop Color")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(.secondary)
                        Spacer()
                        ColorPicker(
                            "",
                            selection: rgbaColorBinding(layer.virtualBackground.replacementColor),
                            supportsOpacity: true
                        )
                        .labelsHidden()
                    }

                    HStack(spacing: 6) {
                        quickBackdropColorSwatch(RGBA(r: 0.08, g: 0.11, b: 0.18, a: 1), label: "Slate", target: layer.virtualBackground.replacementColor)
                        quickBackdropColorSwatch(RGBA(r: 0.12, g: 0.24, b: 0.45, a: 1), label: "Studio Blue", target: layer.virtualBackground.replacementColor)
                        quickBackdropColorSwatch(RGBA(r: 0.15, g: 0.15, b: 0.17, a: 1), label: "Charcoal", target: layer.virtualBackground.replacementColor)
                        quickBackdropColorSwatch(RGBA(r: 0.94, g: 0.95, b: 0.97, a: 1), label: "Cyclorama", target: layer.virtualBackground.replacementColor)
                    }
                }
            }

            if bg.mode == .builtInStudio {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Built-in Studio Backdrops")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.secondary)

                    let backdropCols = [
                        GridItem(.flexible(), spacing: 6),
                        GridItem(.flexible(), spacing: 6)
                    ]

                    LazyVGrid(columns: backdropCols, spacing: 6) {
                        ForEach(BuiltInBackdropStyle.allCases) { style in
                            let selected = bg.builtInBackdrop == style
                            Button {
                                layer.virtualBackground.builtInBackdrop.wrappedValue = style
                            } label: {
                                HStack(spacing: 7) {
                                    RoundedRectangle(cornerRadius: 4, style: .continuous)
                                        .fill(backdropGradient(for: style))
                                        .frame(width: 24, height: 18)
                                        .overlay(
                                            RoundedRectangle(cornerRadius: 4, style: .continuous)
                                                .stroke(Color.white.opacity(0.25), lineWidth: 0.8)
                                        )
                                    Text(style.rawValue)
                                        .font(.system(size: 10, weight: selected ? .semibold : .medium))
                                        .lineLimit(1)
                                        .minimumScaleFactor(0.8)
                                    Spacer(minLength: 0)
                                }
                                .padding(.horizontal, 7)
                                .padding(.vertical, 6)
                                .background(
                                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                                        .fill(selected ? Color.accentColor.opacity(0.18) : Color.primary.opacity(0.05))
                                )
                                .overlay(
                                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                                        .stroke(selected ? Color.accentColor : Color.primary.opacity(0.08), lineWidth: 1)
                                )
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }

            if bg.mode == .customImage {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Custom Background Image")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.secondary)

                    if let path = bg.customImagePath, !path.isEmpty {
                        HStack(spacing: 8) {
                            if let nsImg = NSImage(contentsOfFile: path) {
                                Image(nsImage: nsImg)
                                    .resizable()
                                    .scaledToFill()
                                    .frame(width: 56, height: 34)
                                    .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 5, style: .continuous)
                                            .stroke(Color.primary.opacity(0.15), lineWidth: 1)
                                    )
                            }
                            VStack(alignment: .leading, spacing: 2) {
                                Text(URL(fileURLWithPath: path).lastPathComponent)
                                    .font(.system(size: 11, weight: .semibold))
                                    .lineLimit(1)
                                Text(path)
                                    .font(.system(size: 9, design: .monospaced))
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                            }
                            Spacer()
                            Button {
                                layer.virtualBackground.customImagePath.wrappedValue = nil
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .foregroundStyle(.secondary)
                            }
                            .buttonStyle(.borderless)
                            .help("Clear Custom Image")
                        }
                        .padding(6)
                        .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 7))
                    }

                    Button {
                        pickCustomBackgroundImage { path in
                            layer.virtualBackground.customImagePath.wrappedValue = path
                        }
                    } label: {
                        Label(
                            bg.customImagePath == nil ? "Choose Background Image…" : "Change Background Image…",
                            systemImage: "photo.badge.plus"
                        )
                        .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                }
            }

            if bg.mode == .customVideo {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Custom Video Loop Background")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.secondary)

                    if let path = bg.customVideoPath, !path.isEmpty {
                        HStack(spacing: 8) {
                            ZStack {
                                RoundedRectangle(cornerRadius: 5, style: .continuous)
                                    .fill(Color.accentColor.opacity(0.16))
                                    .frame(width: 44, height: 32)
                                Image(systemName: "film")
                                    .font(.system(size: 14, weight: .medium))
                                    .foregroundStyle(Color.accentColor)
                            }
                            VStack(alignment: .leading, spacing: 2) {
                                Text(URL(fileURLWithPath: path).lastPathComponent)
                                    .font(.system(size: 11, weight: .semibold))
                                    .lineLimit(1)
                                Text(path)
                                    .font(.system(size: 9, design: .monospaced))
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                            }
                            Spacer()
                        }
                        .padding(6)
                        .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 7))
                    } else {
                        Text("No video selected — dark gradient fallback active")
                            .font(.system(size: 10))
                            .foregroundStyle(.secondary)
                            .padding(8)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 6))
                    }

                    HStack(spacing: 6) {
                        Button {
                            pickCustomBackgroundVideo { path in
                                layer.virtualBackground.customVideoPath.wrappedValue = path
                            }
                        } label: {
                            Label("Choose MP4 / MOV Video Loop…", systemImage: "video.badge.plus")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)

                        if let path = bg.customVideoPath, !path.isEmpty {
                            Button("Clear") {
                                layer.virtualBackground.customVideoPath.wrappedValue = nil
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        }
                    }
                }
            }

            Divider()

            // Matte Refinement Sliders
            compactSlider(
                title: "Edge Feather",
                value: layer.virtualBackground.edgeFeather,
                range: 0.0...8.0,
                formatted: String(format: "%.1f px", bg.edgeFeather)
            )
            .disabled(!isActive)
            .opacity(isActive ? 1.0 : 0.45)

            compactSlider(
                title: "Temporal Smoothing",
                value: layer.virtualBackground.temporalSmoothing,
                range: 0.0...0.85,
                formatted: "\(Int((bg.temporalSmoothing * 100).rounded()))%"
            )
            .disabled(!isActive)
            .opacity(isActive ? 1.0 : 0.45)
        }
        .padding(10)
        .background(cardBackground)
    }

    // MARK: - 2. Pro Chroma Key (Green / Blue Screen)

    private func proChromaKeyCard(_ layer: Binding<SceneLayer>) -> some View {
        let chroma = layer.wrappedValue.chromaKey

        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label("Pro Chroma Key", systemImage: "checkerboard.rectangle")
                    .font(.system(size: 12, weight: .semibold))
                Spacer()
                Toggle("", isOn: layer.chromaKey.enabled)
                    .toggleStyle(.switch)
                    .controlSize(.mini)
                    .labelsHidden()
            }

            Text("GPU color-difference keyer with edge choke and spill suppression for physical green or blue screens.")
                .font(.system(size: 10))
                .foregroundStyle(.secondary)

            // Quick Presets
            HStack(spacing: 8) {
                Button {
                    var cfg = layer.chromaKey.wrappedValue
                    cfg.enabled = true
                    cfg.keyColor = RGBA(r: 0.0, g: 0.82, b: 0.18, a: 1.0)
                    cfg.similarity = 0.34
                    cfg.smoothness = 0.12
                    cfg.spillSuppression = 0.68
                    cfg.edgeChoke = 0.6
                    layer.chromaKey.wrappedValue = cfg
                } label: {
                    HStack(spacing: 5) {
                        Circle()
                            .fill(Color(red: 0.0, green: 0.82, blue: 0.18))
                            .frame(width: 9, height: 9)
                        Text("Auto Green Screen")
                            .font(.system(size: 11, weight: .medium))
                            .lineLimit(1)
                    }
                    .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)

                Button {
                    var cfg = layer.chromaKey.wrappedValue
                    cfg.enabled = true
                    cfg.keyColor = RGBA(r: 0.04, g: 0.28, b: 0.88, a: 1.0)
                    cfg.similarity = 0.34
                    cfg.smoothness = 0.14
                    cfg.spillSuppression = 0.65
                    cfg.edgeChoke = 0.6
                    layer.chromaKey.wrappedValue = cfg
                } label: {
                    HStack(spacing: 5) {
                        Circle()
                            .fill(Color(red: 0.04, green: 0.28, blue: 0.88))
                            .frame(width: 9, height: 9)
                        Text("Auto Blue Screen")
                            .font(.system(size: 11, weight: .medium))
                            .lineLimit(1)
                    }
                    .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }

            // Custom Key Color Picker
            HStack {
                Text("Custom Key Color")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.secondary)
                Spacer()
                Text(hexString(for: chroma.keyColor))
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(.secondary)
                ColorPicker(
                    "",
                    selection: rgbaColorBinding(layer.chromaKey.keyColor),
                    supportsOpacity: false
                )
                .labelsHidden()
            }

            Divider()

            VStack(alignment: .leading, spacing: 9) {
                compactSlider(
                    title: "Similarity",
                    value: layer.chromaKey.similarity,
                    range: 0.01...0.80,
                    formatted: "\(Int((chroma.similarity * 100).rounded()))%"
                )

                compactSlider(
                    title: "Smoothness",
                    value: layer.chromaKey.smoothness,
                    range: 0.01...0.50,
                    formatted: "\(Int((chroma.smoothness * 100).rounded()))%"
                )

                compactSlider(
                    title: "Spill Suppression",
                    value: layer.chromaKey.spillSuppression,
                    range: 0.0...1.0,
                    formatted: "\(Int((chroma.spillSuppression * 100).rounded()))%"
                )

                compactSlider(
                    title: "Edge Choke",
                    value: layer.chromaKey.edgeChoke,
                    range: 0.0...4.0,
                    formatted: String(format: "%.2f px", chroma.edgeChoke)
                )
            }
            .disabled(!chroma.enabled)
            .opacity(chroma.enabled ? 1.0 : 0.45)

            Button {
                layer.chromaKey.wrappedValue = ChromaKeyConfig()
            } label: {
                Label("Reset Chroma Key", systemImage: "arrow.counterclockwise")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
        }
        .padding(10)
        .background(cardBackground)
    }

    // MARK: - Empty State

    private var noLayerSelectedCard: some View {
        VStack(spacing: 10) {
            Image(systemName: "person.and.background.dotted")
                .font(.system(size: 28))
                .foregroundStyle(Color.accentColor.opacity(0.8))
            Text("Select a Video Layer")
                .font(.system(size: 13, weight: .semibold))
            Text("Choose a camera or video layer in the current scene to configure Apple Neural Engine Virtual Background and Pro Chroma Key.")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            if let firstID = engine.editingPreset?.layers.first?.id ?? engine.project.globalLayers.first?.id {
                Button("Select Primary Layer") {
                    engine.selectedLayerID = firstID
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
            } else {
                Button("Open Sources Tab") {
                    engine.selectedTab = .sources
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(20)
        .background(cardBackground)
    }

    // MARK: - Helpers

    private func quickBackdropColorSwatch(_ rgba: RGBA, label: String, target: Binding<RGBA>) -> some View {
        let isSelected = abs(target.wrappedValue.r - rgba.r) < 0.03
            && abs(target.wrappedValue.g - rgba.g) < 0.03
            && abs(target.wrappedValue.b - rgba.b) < 0.03
        return Button {
            target.wrappedValue = rgba
        } label: {
            RoundedRectangle(cornerRadius: 5, style: .continuous)
                .fill(Color(rgba: rgba))
                .frame(height: 20)
                .overlay(
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .stroke(isSelected ? Color.accentColor : Color.primary.opacity(0.18), lineWidth: isSelected ? 2 : 1)
                )
        }
        .buttonStyle(.plain)
        .help(label)
    }

    private func modeIcon(for mode: VirtualBackgroundMode) -> String {
        switch mode {
        case .off: return "nosign"
        case .blur: return "aqi.medium"
        case .remove: return "checkerboard.rectangle"
        case .solidColor: return "paintpalette"
        case .builtInStudio: return "sparkles.tv"
        case .customImage: return "photo"
        case .customVideo: return "film"
        }
    }

    private func modeShortLabel(for mode: VirtualBackgroundMode) -> String {
        switch mode {
        case .off: return "Off"
        case .blur: return "Blur"
        case .remove: return "Cutout"
        case .solidColor: return "Color"
        case .builtInStudio: return "Studio"
        case .customImage: return "Image"
        case .customVideo: return "Video Loop"
        }
    }

    private func backdropGradient(for style: BuiltInBackdropStyle) -> LinearGradient {
        switch style {
        case .modernOffice:
            return LinearGradient(colors: [Color(red: 0.72, green: 0.76, blue: 0.80), Color(red: 0.42, green: 0.48, blue: 0.56)], startPoint: .topLeading, endPoint: .bottomTrailing)
        case .warmBokeh:
            return LinearGradient(colors: [Color(red: 0.88, green: 0.56, blue: 0.24), Color(red: 0.34, green: 0.16, blue: 0.12)], startPoint: .topLeading, endPoint: .bottomTrailing)
        case .darkGradient:
            return LinearGradient(colors: [Color(red: 0.14, green: 0.18, blue: 0.28), Color(red: 0.04, green: 0.05, blue: 0.09)], startPoint: .topLeading, endPoint: .bottomTrailing)
        case .neonGrid:
            return LinearGradient(colors: [Color(red: 0.12, green: 0.08, blue: 0.34), Color(red: 0.82, green: 0.18, blue: 0.62)], startPoint: .topLeading, endPoint: .bottomTrailing)
        case .softSky:
            return LinearGradient(colors: [Color(red: 0.65, green: 0.84, blue: 0.98), Color(red: 0.92, green: 0.95, blue: 0.99)], startPoint: .top, endPoint: .bottom)
        }
    }

    private func hexString(for rgba: RGBA) -> String {
        let r = Int((max(0, min(1, rgba.r)) * 255).rounded())
        let g = Int((max(0, min(1, rgba.g)) * 255).rounded())
        let b = Int((max(0, min(1, rgba.b)) * 255).rounded())
        return String(format: "#%02X%02X%02X", r, g, b)
    }

    private func pickCustomBackgroundImage(onPicked: (String) -> Void) {
        let panel = NSOpenPanel()
        panel.title = "Select Virtual Background Image"
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.allowedContentTypes = [.png, .jpeg, .heic, .tiff, .gif, .image]
        if panel.runModal() == .OK, let url = panel.url {
            onPicked(url.path)
        }
    }

    private func pickCustomBackgroundVideo(onPicked: (String) -> Void) {
        let panel = NSOpenPanel()
        panel.title = "Select Virtual Background Video Loop"
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        var types: [UTType] = [.mpeg4Movie, .quickTimeMovie]
        if let m4v = UTType(filenameExtension: "m4v") {
            types.append(m4v)
        }
        panel.allowedContentTypes = types
        if panel.runModal() == .OK, let url = panel.url {
            onPicked(url.path)
        }
    }

    private func compactSlider(
        title: String,
        value: Binding<Double>,
        range: ClosedRange<Double>,
        formatted: String
    ) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text(title)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                Spacer()
                Text(formatted)
                    .font(.system(size: 10, weight: .medium, design: .monospaced))
                    .monospacedDigit()
            }
            Slider(value: value, in: range)
                .controlSize(.small)
        }
    }

    private var cardBackground: some View {
        RoundedRectangle(cornerRadius: 10, style: .continuous)
            .fill(Color(nsColor: .controlBackgroundColor).opacity(0.65))
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .stroke(Color.primary.opacity(0.08), lineWidth: 1)
            )
    }
}
