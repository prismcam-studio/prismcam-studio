import SwiftUI
import AppKit
import UniformTypeIdentifiers
import PrismCamCore
import PrismCamRender

public struct LayersAndEffectsView: View {
    @ObservedObject private var engine: StudioEngine

    @State private var showTransformSection: Bool = true
    @State private var showColorSection: Bool = false
    @State private var showFaceTrackingSection: Bool = false
    @State private var lutErrorMessage: String?
    @State private var showingAIDirectorSheet: Bool = false

    public init(engine: StudioEngine) {
        self.engine = engine
    }

    public var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                aiDirectorLaunchBanner
                layoutTemplatesCard
                layerStackCard

                if let layerBinding = engine.selectedLayerBinding {
                    selectedLayerHeader(layerBinding)
                    transformDisclosureCard(layerBinding)
                    colorGradingDisclosureCard(layerBinding)
                    faceTrackingDisclosureCard(layerBinding)
                } else {
                    noLayerSelectedCard
                }
            }
            .padding(12)
        }
        .onAppear {
            if engine.selectedLayerID == nil {
                engine.selectedLayerID = engine.editingPreset?.layers.first?.id
                    ?? engine.project.globalLayers.first?.id
            }
        }
        .onChange(of: engine.selectedLayerID) { _, _ in
            lutErrorMessage = nil
        }
        .sheet(isPresented: $showingAIDirectorSheet) {
            AIStudioDirectorSheet(engine: engine)
        }
    }

    private var aiDirectorLaunchBanner: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: "sparkles.tv")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(Color.accentColor)
                VStack(alignment: .leading, spacing: 2) {
                    Text("AI Picture & Studio Director")
                        .font(.system(size: 12, weight: .semibold))
                    Text("Instant on-device face Auto-Tune · MCP · Vision AI")
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 4)
            }
            HStack(spacing: 6) {
                Button {
                    _ = engine.runOnDeviceFaceAwareAutoTune(goal: .naturalStudio)
                } label: {
                    Label("Auto-Tune", systemImage: "wand.and.stars")
                        .font(.system(size: 11, weight: .semibold))
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)

                Button("AI Director…") {
                    showingAIDirectorSheet = true
                }
                .buttonStyle(.bordered)
                .controlSize(.small)

                if engine.canRevertAILook {
                    Button {
                        engine.revertAILookRecipe()
                    } label: {
                        Image(systemName: "arrow.uturn.backward")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .help("Revert last Auto-Tune / AI Director look")
                }

                Spacer(minLength: 0)
            }
        }
        .padding(10)
        .background(cardBackground)
    }

    // MARK: - 1. Quick Layout Templates (2-Column Grid)

    private var layoutTemplatesCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Label("Quick Layout Templates", systemImage: "rectangle.3.group")
                    .font(.system(size: 12, weight: .semibold))
                Spacer()
                if let preset = engine.editingPreset {
                    Text("\(preset.layers.count) layer\(preset.layers.count == 1 ? "" : "s")")
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(.secondary)
                }
            }

            let columns = [
                GridItem(.flexible(), spacing: 8),
                GridItem(.flexible(), spacing: 8)
            ]

            LazyVGrid(columns: columns, spacing: 8) {
                ForEach(LayoutTemplate.allCases) { template in
                    Button {
                        engine.applyLayoutTemplate(template)
                    } label: {
                        HStack(spacing: 7) {
                            Image(systemName: iconName(for: template))
                                .font(.system(size: 13, weight: .medium))
                                .foregroundStyle(Color.accentColor)
                                .frame(width: 18)
                            Text(shortLabel(for: template))
                                .font(.system(size: 11, weight: .medium))
                                .lineLimit(1)
                                .minimumScaleFactor(0.85)
                            Spacer(minLength: 0)
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 7)
                        .frame(maxWidth: .infinity)
                        .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 7, style: .continuous)
                                .stroke(Color.primary.opacity(0.09), lineWidth: 1)
                        )
                    }
                    .buttonStyle(.plain)
                    .help(template.rawValue)
                }
            }
        }
        .padding(10)
        .background(cardBackground)
    }

    // MARK: - 2. Layer Stack (Scene + Global Layers)

    private var layerStackCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Label("Layer Stack", systemImage: "square.3.layers.3d")
                    .font(.system(size: 12, weight: .semibold))

                Spacer()

                if let selectedID = engine.selectedLayerID {
                    let isCurrentlyGlobal = engine.project.globalLayers.contains(where: { $0.id == selectedID })
                    Button {
                        togglePinGlobal(layerID: selectedID)
                    } label: {
                        Label(isCurrentlyGlobal ? "Unpin" : "Pin Global", systemImage: isCurrentlyGlobal ? "pin.slash" : "pin")
                            .font(.system(size: 10, weight: .medium))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                    .help(isCurrentlyGlobal ? "Move layer back to current scene" : "Pin selected layer across all scenes")
                }

                Menu {
                    if engine.project.sources.isEmpty {
                        Text("No sources available")
                    } else {
                        Section("Add to Current Scene") {
                            ForEach(engine.project.sources) { source in
                                Button {
                                    engine.addLayer(using: source.id, asGlobal: false)
                                } label: {
                                    Label(source.name, systemImage: source.kind.systemImage)
                                }
                            }
                        }
                        Section("Add Global Layer (All Scenes)") {
                            ForEach(engine.project.sources) { source in
                                Button {
                                    engine.addLayer(using: source.id, asGlobal: true)
                                } label: {
                                    Label("Global: \(source.name)", systemImage: "pin.fill")
                                }
                            }
                        }
                    }
                } label: {
                    Label("Add Global Layer", systemImage: "plus")
                        .font(.system(size: 10, weight: .medium))
                }
                .menuStyle(.borderedButton)
                .controlSize(.mini)
                .fixedSize()
            }

            // Global Layers (rendered on top of every scene)
            if !engine.project.globalLayers.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 4) {
                        Image(systemName: "pin.fill")
                            .font(.system(size: 9))
                            .foregroundStyle(.orange)
                        Text("GLOBAL LAYERS (ALWAYS ON TOP)")
                            .font(.system(size: 9, weight: .bold))
                            .foregroundStyle(.secondary)
                    }
                    .padding(.top, 2)

                    let globalIndices = Array(engine.project.globalLayers.indices.reversed())
                    ForEach(globalIndices, id: \.self) { idx in
                        if engine.project.globalLayers.indices.contains(idx) {
                            let layer = engine.project.globalLayers[idx]
                            layerRow(
                                layer: layer,
                                isGlobal: true,
                                canMoveForward: idx < engine.project.globalLayers.count - 1,
                                canMoveBackward: idx > 0,
                                onToggleVisible: {
                                    engine.project.globalLayers[idx].isVisible.toggle()
                                },
                                onToggleLock: {
                                    engine.project.globalLayers[idx].isLocked.toggle()
                                },
                                onMoveUp: {
                                    moveGlobalLayer(at: idx, direction: 1)
                                },
                                onMoveDown: {
                                    moveGlobalLayer(at: idx, direction: -1)
                                }
                            )
                        }
                    }
                }
            }

            // Active / Editing Scene Layers
            VStack(alignment: .leading, spacing: 4) {
                if let preset = engine.editingPreset {
                    HStack(spacing: 4) {
                        Text("SCENE · \(preset.name.uppercased())")
                            .font(.system(size: 9, weight: .bold))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                        Spacer()
                        Text("Front → Back")
                            .font(.system(size: 9))
                            .foregroundStyle(.tertiary)
                    }
                    .padding(.top, 2)

                    if preset.layers.isEmpty {
                        Text("No layers in this scene. Add a source from the Sources tab or + menu above.")
                            .font(.system(size: 11))
                            .foregroundStyle(.tertiary)
                            .padding(.vertical, 8)
                    } else {
                        // Display highest z-order (foreground) at top so Up = Bring Forward, Down = Send Backward
                        let reversedIndices = Array(preset.layers.indices.reversed())
                        ForEach(reversedIndices, id: \.self) { idx in
                            if let pIdx = engine.editingPresetIndex,
                               engine.project.presets[pIdx].layers.indices.contains(idx) {
                                let layer = engine.project.presets[pIdx].layers[idx]
                                layerRow(
                                    layer: layer,
                                    isGlobal: false,
                                    canMoveForward: idx < engine.project.presets[pIdx].layers.count - 1,
                                    canMoveBackward: idx > 0,
                                    onToggleVisible: {
                                        engine.project.presets[pIdx].layers[idx].isVisible.toggle()
                                    },
                                    onToggleLock: {
                                        engine.project.presets[pIdx].layers[idx].isLocked.toggle()
                                    },
                                    onMoveUp: {
                                        engine.moveLayer(layer.id, direction: 1)
                                    },
                                    onMoveDown: {
                                        engine.moveLayer(layer.id, direction: -1)
                                    }
                                )
                            }
                        }
                    }
                }
            }
        }
        .padding(10)
        .background(cardBackground)
    }

    private func layerRow(
        layer: SceneLayer,
        isGlobal: Bool,
        canMoveForward: Bool,
        canMoveBackward: Bool,
        onToggleVisible: @escaping () -> Void,
        onToggleLock: @escaping () -> Void,
        onMoveUp: @escaping () -> Void,
        onMoveDown: @escaping () -> Void
    ) -> some View {
        let isSelected = engine.selectedLayerID == layer.id
        let source = engine.project.sources.first(where: { $0.id == layer.sourceID })

        return HStack(spacing: 6) {
            Image(systemName: source?.kind.systemImage ?? "square.on.square")
                .font(.system(size: 11))
                .foregroundStyle(isSelected ? Color.accentColor : .secondary)
                .frame(width: 16)

            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 4) {
                    Text(layer.name)
                        .font(.system(size: 11, weight: isSelected ? .semibold : .medium))
                        .foregroundStyle(layer.isVisible ? .primary : .secondary)
                        .lineLimit(1)
                    if isGlobal {
                        Text("GLOBAL")
                            .font(.system(size: 8, weight: .bold))
                            .padding(.horizontal, 4)
                            .padding(.vertical, 1)
                            .background(Color.orange.opacity(0.22), in: Capsule())
                            .foregroundStyle(.orange)
                    }
                }
                if let sourceName = source?.name, sourceName != layer.name {
                    Text(sourceName)
                        .font(.system(size: 9))
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                }
            }

            Spacer(minLength: 2)

            Button(action: onToggleVisible) {
                Image(systemName: layer.isVisible ? "eye.fill" : "eye.slash")
                    .font(.system(size: 10))
                    .foregroundStyle(layer.isVisible ? .primary : .tertiary)
            }
            .buttonStyle(.borderless)
            .help(layer.isVisible ? "Hide Layer" : "Show Layer")

            Button(action: onToggleLock) {
                Image(systemName: layer.isLocked ? "lock.fill" : "lock.open")
                    .font(.system(size: 10))
                    .foregroundStyle(layer.isLocked ? .orange : .secondary)
            }
            .buttonStyle(.borderless)
            .help(layer.isLocked ? "Unlock Layer" : "Lock Layer")

            Button(action: onMoveUp) {
                Image(systemName: "chevron.up")
                    .font(.system(size: 10, weight: .semibold))
            }
            .buttonStyle(.borderless)
            .disabled(!canMoveForward)
            .help("Bring Forward")

            Button(action: onMoveDown) {
                Image(systemName: "chevron.down")
                    .font(.system(size: 10, weight: .semibold))
            }
            .buttonStyle(.borderless)
            .disabled(!canMoveBackward)
            .help("Send Backward")

            Button(role: .destructive) {
                engine.removeLayer(layer.id)
            } label: {
                Image(systemName: "trash")
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.borderless)
            .help("Delete Layer")
        }
        .padding(.horizontal, 7)
        .padding(.vertical, 6)
        .background(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(isSelected ? Color.accentColor.opacity(0.15) : Color.primary.opacity(0.035))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .stroke(isSelected ? Color.accentColor.opacity(0.55) : Color.clear, lineWidth: 1)
        )
        .contentShape(Rectangle())
        .onTapGesture {
            engine.selectedLayerID = layer.id
        }
    }

    private func selectedLayerHeader(_ layer: Binding<SceneLayer>) -> some View {
        HStack(spacing: 8) {
            TextField("Layer Name", text: layer.name)
                .textFieldStyle(.roundedBorder)
                .controlSize(.small)

            if !engine.project.sources.isEmpty {
                Picker("Source", selection: layer.sourceID) {
                    ForEach(engine.project.sources) { src in
                        Text(src.name).tag(src.id)
                    }
                }
                .labelsHidden()
                .controlSize(.small)
                .frame(maxWidth: 140)
            }
        }
        .padding(.horizontal, 2)
    }

    // MARK: - 3. Transform & Framing

    private func transformDisclosureCard(_ layer: Binding<SceneLayer>) -> some View {
        DisclosureGroup(isExpanded: $showTransformSection) {
            VStack(alignment: .leading, spacing: 10) {
                // Position & Size
                HStack(spacing: 10) {
                    compactSlider(
                        title: "Pos X",
                        value: layer.transform.rect.x,
                        range: -0.5...1.0,
                        formatted: "\(Int((layer.wrappedValue.transform.rect.x * 100).rounded()))%"
                    )
                    compactSlider(
                        title: "Pos Y",
                        value: layer.transform.rect.y,
                        range: -0.5...1.0,
                        formatted: "\(Int((layer.wrappedValue.transform.rect.y * 100).rounded()))%"
                    )
                }

                HStack(spacing: 10) {
                    compactSlider(
                        title: "Width",
                        value: layer.transform.rect.width,
                        range: 0.05...1.5,
                        formatted: "\(Int((layer.wrappedValue.transform.rect.width * 100).rounded()))%"
                    )
                    compactSlider(
                        title: "Height",
                        value: layer.transform.rect.height,
                        range: 0.05...1.5,
                        formatted: "\(Int((layer.wrappedValue.transform.rect.height * 100).rounded()))%"
                    )
                }

                Divider()

                customLUTSection(layer)

                Divider()

                // Zoom, Pan, Rotation
                compactSlider(
                    title: "Digital Zoom",
                    value: layer.transform.zoom,
                    range: 1.0...8.0,
                    formatted: String(format: "%.2f×", layer.wrappedValue.transform.zoom)
                )

                HStack(spacing: 10) {
                    compactSlider(
                        title: "Pan X",
                        value: layer.transform.panX,
                        range: -1.0...1.0,
                        formatted: String(format: "%+.2f", layer.wrappedValue.transform.panX)
                    )
                    compactSlider(
                        title: "Pan Y",
                        value: layer.transform.panY,
                        range: -1.0...1.0,
                        formatted: String(format: "%+.2f", layer.wrappedValue.transform.panY)
                    )
                }

                compactSlider(
                    title: "Rotation",
                    value: layer.transform.rotationDegrees,
                    range: -180.0...180.0,
                    formatted: "\(Int(layer.wrappedValue.transform.rotationDegrees.rounded()))°"
                )

                HStack(spacing: 12) {
                    Toggle("Flip H", isOn: layer.transform.flipHorizontal)
                        .toggleStyle(.switch)
                        .controlSize(.mini)
                        .font(.system(size: 11))
                    Spacer()
                    Toggle("Flip V", isOn: layer.transform.flipVertical)
                        .toggleStyle(.switch)
                        .controlSize(.mini)
                        .font(.system(size: 11))
                }

                VStack(alignment: .leading, spacing: 4) {
                    Text("Scale Mode")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                    Picker("Scale Mode", selection: layer.transform.scaleMode) {
                        ForEach(ContentScaleMode.allCases) { mode in
                            Text(mode.rawValue).tag(mode)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .controlSize(.small)
                }

                Divider()

                customLUTSection(layer)

                Divider()

                // Crop Insets
                Text("Edge Crop")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.secondary)

                HStack(spacing: 10) {
                    compactSlider(
                        title: "Top",
                        value: layer.transform.crop.top,
                        range: 0.0...0.45,
                        formatted: "\(Int((layer.wrappedValue.transform.crop.top * 100).rounded()))%"
                    )
                    compactSlider(
                        title: "Bottom",
                        value: layer.transform.crop.bottom,
                        range: 0.0...0.45,
                        formatted: "\(Int((layer.wrappedValue.transform.crop.bottom * 100).rounded()))%"
                    )
                }

                HStack(spacing: 10) {
                    compactSlider(
                        title: "Left",
                        value: layer.transform.crop.left,
                        range: 0.0...0.45,
                        formatted: "\(Int((layer.wrappedValue.transform.crop.left * 100).rounded()))%"
                    )
                    compactSlider(
                        title: "Right",
                        value: layer.transform.crop.right,
                        range: 0.0...0.45,
                        formatted: "\(Int((layer.wrappedValue.transform.crop.right * 100).rounded()))%"
                    )
                }

                Divider()

                customLUTSection(layer)

                Divider()

                // Styling: Opacity, Corner Radius, Border, Shadow
                compactSlider(
                    title: "Opacity",
                    value: layer.transform.opacity,
                    range: 0.0...1.0,
                    formatted: "\(Int((layer.wrappedValue.transform.opacity * 100).rounded()))%"
                )

                compactSlider(
                    title: "Corner Radius",
                    value: layer.transform.cornerRadius,
                    range: 0.0...200.0,
                    formatted: "\(Int(layer.wrappedValue.transform.cornerRadius.rounded())) px"
                )

                HStack(alignment: .center, spacing: 10) {
                    compactSlider(
                        title: "Border Width",
                        value: layer.transform.borderWidth,
                        range: 0.0...24.0,
                        formatted: "\(Int(layer.wrappedValue.transform.borderWidth.rounded())) px"
                    )
                    ColorPicker(
                        "",
                        selection: rgbaColorBinding(layer.transform.borderColor),
                        supportsOpacity: true
                    )
                    .labelsHidden()
                    .help("Border Color")
                }

                Toggle("Drop Shadow", isOn: layer.transform.dropShadow)
                    .toggleStyle(.switch)
                    .controlSize(.mini)
                    .font(.system(size: 11))

                Button {
                    layer.transform.wrappedValue = LayerTransform()
                } label: {
                    Label("Reset Transform", systemImage: "arrow.counterclockwise")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
            .padding(.top, 8)
            .disabled(layer.wrappedValue.isLocked)
            .opacity(layer.wrappedValue.isLocked ? 0.55 : 1.0)
        } label: {
            Label("Transform & Framing", systemImage: "crop.rotate")
                .font(.system(size: 12, weight: .semibold))
        }
        .padding(10)
        .background(cardBackground)
    }

    // MARK: - 4. Color Grading & Studio Filters

    private func colorGradingDisclosureCard(_ layer: Binding<SceneLayer>) -> some View {
        DisclosureGroup(isExpanded: $showColorSection) {
            VStack(alignment: .leading, spacing: 10) {
                Text("Studio Filter Presets")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.secondary)

                let filterColumns = [
                    GridItem(.adaptive(minimum: 94), spacing: 6)
                ]

                LazyVGrid(columns: filterColumns, spacing: 6) {
                    ForEach(VideoFilterPreset.allCases) { preset in
                        let isSelected = layer.wrappedValue.color.filterPreset == preset
                        Button {
                            layer.color.filterPreset.wrappedValue = preset
                        } label: {
                            Text(preset.rawValue)
                                .font(.system(size: 10, weight: isSelected ? .semibold : .medium))
                                .lineLimit(1)
                                .minimumScaleFactor(0.8)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 5)
                                .frame(maxWidth: .infinity)
                                .background(
                                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                                        .fill(isSelected ? Color.accentColor.opacity(0.22) : Color.primary.opacity(0.05))
                                )
                                .overlay(
                                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                                        .stroke(isSelected ? Color.accentColor : Color.primary.opacity(0.08), lineWidth: 1)
                                )
                                .foregroundStyle(isSelected ? Color.accentColor : .primary)
                        }
                        .buttonStyle(.plain)
                    }
                }

                Divider()

                customLUTSection(layer)

                Divider()

                compactSlider(
                    title: "Brightness",
                    value: layer.color.brightness,
                    range: -0.5...0.5,
                    formatted: String(format: "%+.2f", layer.wrappedValue.color.brightness)
                )
                compactSlider(
                    title: "Contrast",
                    value: layer.color.contrast,
                    range: 0.2...2.5,
                    formatted: String(format: "%.2f", layer.wrappedValue.color.contrast)
                )
                compactSlider(
                    title: "Saturation",
                    value: layer.color.saturation,
                    range: 0.0...2.5,
                    formatted: String(format: "%.2f", layer.wrappedValue.color.saturation)
                )
                compactSlider(
                    title: "Gamma",
                    value: layer.color.gamma,
                    range: 0.3...2.5,
                    formatted: String(format: "%.2f", layer.wrappedValue.color.gamma)
                )
                compactSlider(
                    title: "Exposure",
                    value: layer.color.exposure,
                    range: -2.0...2.0,
                    formatted: String(format: "%+.2f EV", layer.wrappedValue.color.exposure)
                )
                compactSlider(
                    title: "Temperature",
                    value: layer.color.temperature,
                    range: -1.0...1.0,
                    formatted: String(format: "%+.2f", layer.wrappedValue.color.temperature)
                )
                compactSlider(
                    title: "Tint",
                    value: layer.color.tint,
                    range: -1.0...1.0,
                    formatted: String(format: "%+.2f", layer.wrappedValue.color.tint)
                )
                compactSlider(
                    title: "Sharpness",
                    value: layer.color.sharpness,
                    range: 0.0...2.0,
                    formatted: String(format: "%.2f", layer.wrappedValue.color.sharpness)
                )
                compactSlider(
                    title: "Vignette",
                    value: layer.color.vignette,
                    range: 0.0...2.0,
                    formatted: String(format: "%.2f", layer.wrappedValue.color.vignette)
                )

                Button {
                    layer.color.wrappedValue = ColorAdjustment()
                    lutErrorMessage = nil
                } label: {
                    Label("Reset Color", systemImage: "arrow.counterclockwise")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
            .padding(.top, 8)
        } label: {
            Label("Color Grading & Studio Filters", systemImage: "camera.filters")
                .font(.system(size: 12, weight: .semibold))
        }
        .padding(10)
        .background(cardBackground)
    }

    // MARK: - 5. Face Tracking & AR

    private func faceTrackingDisclosureCard(_ layer: Binding<SceneLayer>) -> some View {
        DisclosureGroup(isExpanded: $showFaceTrackingSection) {
            VStack(alignment: .leading, spacing: 10) {
                Toggle("Auto-Framing (Center Stage)", isOn: layer.faceTracking.autoFraming)
                    .toggleStyle(.switch)
                    .controlSize(.mini)
                    .font(.system(size: 11, weight: .medium))

                compactSlider(
                    title: "Tracking Strength",
                    value: layer.faceTracking.autoFramingStrength,
                    range: 0.2...1.0,
                    formatted: "\(Int((layer.wrappedValue.faceTracking.autoFramingStrength * 100).rounded()))%"
                )
                .disabled(!layer.wrappedValue.faceTracking.autoFraming)
                .opacity(layer.wrappedValue.faceTracking.autoFraming ? 1.0 : 0.45)

                compactSlider(
                    title: "Max Auto-Zoom",
                    value: layer.faceTracking.autoFramingZoom,
                    range: 1.1...2.5,
                    formatted: String(format: "%.2f×", layer.wrappedValue.faceTracking.autoFramingZoom)
                )
                .disabled(!layer.wrappedValue.faceTracking.autoFraming)
                .opacity(layer.wrappedValue.faceTracking.autoFraming ? 1.0 : 0.45)

                Divider()

                customLUTSection(layer)

                Divider()

                VStack(alignment: .leading, spacing: 6) {
                    Text("Face AR & Privacy Effects")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.secondary)

                    let columns = [GridItem(.adaptive(minimum: 102), spacing: 6)]
                    LazyVGrid(columns: columns, spacing: 6) {
                        ForEach(FaceEffectKind.allCases) { effect in
                            let selected = layer.wrappedValue.faceTracking.faceEffect == effect
                            Button {
                                layer.faceTracking.faceEffect.wrappedValue = effect
                            } label: {
                                HStack(spacing: 5) {
                                    Image(systemName: faceEffectIcon(effect))
                                        .font(.system(size: 10))
                                    Text(effect.rawValue)
                                        .font(.system(size: 10, weight: selected ? .semibold : .medium))
                                        .lineLimit(1)
                                        .minimumScaleFactor(0.8)
                                }
                                .padding(.horizontal, 7)
                                .padding(.vertical, 5)
                                .frame(maxWidth: .infinity)
                                .background(
                                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                                        .fill(selected ? Color.accentColor.opacity(0.20) : Color.primary.opacity(0.05))
                                )
                                .overlay(
                                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                                        .stroke(selected ? Color.accentColor : Color.primary.opacity(0.08), lineWidth: 1)
                                )
                                .foregroundStyle(selected ? Color.accentColor : .primary)
                            }
                            .buttonStyle(.plain)
                        }
                    }

                    if layer.wrappedValue.faceTracking.faceEffect == .studioBeauty {
                        Divider()

                customLUTSection(layer)

                Divider()
                            .padding(.top, 2)

                        compactSlider(
                            title: "Skin Smooth Strength",
                            value: layer.faceTracking.beautyStrength,
                            range: 0.0...1.0,
                            formatted: "\(Int((layer.wrappedValue.faceTracking.beautyStrength * 100).rounded()))%"
                        )
                    }

                    if layer.wrappedValue.faceTracking.faceEffect == .customSticker {
                        Divider()

                customLUTSection(layer)

                Divider()
                            .padding(.top, 2)

                        VStack(alignment: .leading, spacing: 6) {
                            Text("Custom AR Sticker Overlay")
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(.secondary)

                            if let path = layer.wrappedValue.faceTracking.customStickerPath, !path.isEmpty {
                                HStack(spacing: 8) {
                                    if let nsImg = NSImage(contentsOfFile: path) {
                                        Image(nsImage: nsImg)
                                            .resizable()
                                            .scaledToFit()
                                            .frame(width: 34, height: 34)
                                            .padding(2)
                                            .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                                    }

                                    VStack(alignment: .leading, spacing: 1) {
                                        Text(URL(fileURLWithPath: path).lastPathComponent)
                                            .font(.system(size: 11, weight: .semibold))
                                            .lineLimit(1)
                                        Text(path)
                                            .font(.system(size: 9, design: .monospaced))
                                            .foregroundStyle(.secondary)
                                            .lineLimit(1)
                                            .truncationMode(.middle)
                                    }

                                    Spacer(minLength: 4)
                                }
                                .padding(6)
                                .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 7))
                            } else {
                                Text("No sticker selected — choose a transparent PNG or WebP image.")
                                    .font(.system(size: 10))
                                    .foregroundStyle(.secondary)
                                    .padding(8)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 6))
                            }

                            HStack(spacing: 6) {
                                Button {
                                    pickCustomFaceSticker { path in
                                        layer.faceTracking.customStickerPath.wrappedValue = path
                                    }
                                } label: {
                                    Label("Choose PNG / WebP Sticker…", systemImage: "photo.badge.plus")
                                        .frame(maxWidth: .infinity)
                                }
                                .buttonStyle(.borderedProminent)
                                .controlSize(.small)

                                if let path = layer.wrappedValue.faceTracking.customStickerPath, !path.isEmpty {
                                    Button("Clear") {
                                        layer.faceTracking.customStickerPath.wrappedValue = nil
                                    }
                                    .buttonStyle(.bordered)
                                    .controlSize(.small)
                                }
                            }
                        }
                    }
                }
            }
            .padding(.top, 8)
        } label: {
            Label("Face Tracking & AR", systemImage: "faceid")
                .font(.system(size: 12, weight: .semibold))
        }
        .padding(10)
        .background(cardBackground)
    }

    private var noLayerSelectedCard: some View {
        VStack(spacing: 8) {
            Image(systemName: "square.dashed")
                .font(.system(size: 22))
                .foregroundStyle(.secondary)
            Text("No Layer Selected")
                .font(.system(size: 12, weight: .semibold))
            Text("Select a layer in the Layer Stack above to adjust transform, color grading, and Vision face tracking.")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            if let firstID = engine.editingPreset?.layers.first?.id ?? engine.project.globalLayers.first?.id {
                Button("Select Primary Layer") {
                    engine.selectedLayerID = firstID
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(16)
        .background(cardBackground)
    }

    // MARK: - Helpers

    private func togglePinGlobal(layerID: UUID) {
        if let gIdx = engine.project.globalLayers.firstIndex(where: { $0.id == layerID }) {
            var layer = engine.project.globalLayers.remove(at: gIdx)
            layer.isGlobal = false
            if let pIdx = engine.editingPresetIndex {
                engine.project.presets[pIdx].layers.append(layer)
            }
            engine.selectedLayerID = layer.id
        } else if let pIdx = engine.editingPresetIndex,
                  let lIdx = engine.project.presets[pIdx].layers.firstIndex(where: { $0.id == layerID }) {
            var layer = engine.project.presets[pIdx].layers.remove(at: lIdx)
            layer.isGlobal = true
            engine.project.globalLayers.append(layer)
            engine.selectedLayerID = layer.id
        }
    }

    private func moveGlobalLayer(at index: Int, direction: Int) {
        let target = index + direction
        guard engine.project.globalLayers.indices.contains(index),
              engine.project.globalLayers.indices.contains(target) else { return }
        engine.project.globalLayers.swapAt(index, target)
    }

    private func iconName(for template: LayoutTemplate) -> String {
        switch template {
        case .singleFull: return "rectangle.fill"
        case .pipBottomRight: return "pip.fill"
        case .pipTopRight: return "rectangle.inset.topright.filled"
        case .splitHorizontal: return "rectangle.split.2x1"
        case .presenterBubble: return "person.crop.circle.badge.checkmark"
        case .quadGrid: return "square.grid.2x2"
        }
    }

    private func shortLabel(for template: LayoutTemplate) -> String {
        switch template {
        case .singleFull: return "Full Screen"
        case .pipBottomRight: return "PiP Bottom-Right"
        case .pipTopRight: return "PiP Top-Right"
        case .splitHorizontal: return "50/50 Split"
        case .presenterBubble: return "Presenter Bubble"
        case .quadGrid: return "2×2 Quad Grid"
        }
    }

    private func faceEffectIcon(_ effect: FaceEffectKind) -> String {
        switch effect {
        case .none: return "nosign"
        case .studioGlasses: return "eyeglasses"
        case .sunglasses: return "sunglasses.fill"
        case .broadcastHalo: return "sun.max.fill"
        case .privacyBlur: return "eye.slash.circle"
        case .pixelFace: return "squareshape.split.3x3"
        case .neonVisor: return "visionpro"
        case .studioBeauty: return "sparkles"
        case .customSticker: return "photo.on.rectangle.angled"
        }
    }

    private func pickCustomFaceSticker(onPicked: (String) -> Void) {
        let panel = NSOpenPanel()
        panel.title = "Select Face AR Sticker (PNG / WebP)"
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        var types: [UTType] = [.png, .tiff, .gif, .heic]
        if let webp = UTType(filenameExtension: "webp") {
            types.insert(webp, at: 1)
        }
        panel.allowedContentTypes = types
        if panel.runModal() == .OK, let url = panel.url {
            onPicked(url.path)
        }
    }

    private func customLUTSection(_ layer: Binding<SceneLayer>) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Custom 3D LUT (.cube)")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.secondary)

            if let path = layer.wrappedValue.color.customLUTPath?.trimmingCharacters(in: .whitespacesAndNewlines),
               !path.isEmpty {
                HStack(spacing: 6) {
                    HStack(spacing: 4) {
                        Image(systemName: "cube.transparent")
                            .font(.system(size: 10))
                            .foregroundStyle(Color.accentColor)
                        Text(URL(fileURLWithPath: path).lastPathComponent)
                            .font(.system(size: 10, weight: .medium))
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(
                        Capsule(style: .continuous)
                            .fill(Color.accentColor.opacity(0.14))
                    )
                    .overlay(
                        Capsule(style: .continuous)
                            .stroke(Color.accentColor.opacity(0.35), lineWidth: 1)
                    )

                    Spacer(minLength: 4)

                    Button("Change…") {
                        pickCustomCubeLUT { pickedPath in
                            layer.color.customLUTPath.wrappedValue = pickedPath
                        }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)

                    Button {
                        layer.color.customLUTPath.wrappedValue = nil
                        lutErrorMessage = nil
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .help("Remove Custom LUT")
                }

                compactSlider(
                    title: "LUT Strength",
                    value: layer.color.customLUTIntensity,
                    range: 0.0...1.0,
                    formatted: "\(Int((layer.wrappedValue.color.customLUTIntensity * 100).rounded()))%"
                )
            } else {
                Button {
                    pickCustomCubeLUT { pickedPath in
                        layer.color.customLUTPath.wrappedValue = pickedPath
                    }
                } label: {
                    Label("Import .cube LUT…", systemImage: "cube.transparent")
                        .font(.system(size: 11, weight: .medium))
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }

            if let error = lutErrorMessage {
                Text(error)
                    .font(.system(size: 10))
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func pickCustomCubeLUT(onPicked: (String) -> Void) {
        let panel = NSOpenPanel()
        panel.title = "Import 3D LUT (.cube)"
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        if let cubeType = UTType(filenameExtension: "cube") {
            panel.allowedContentTypes = [cubeType]
        }
        guard panel.runModal() == .OK, let url = panel.url else { return }

        let contents = (try? String(contentsOf: url, encoding: .utf8))
            ?? (try? String(contentsOf: url, encoding: .isoLatin1))

        guard let text = contents, ColorAndEffectsProcessor.parseCubeLUT(contents: text) != nil else {
            lutErrorMessage = "Could not load \"\(url.lastPathComponent)\". Requires a valid 3D .cube LUT (size 2–65)."
            return
        }

        lutErrorMessage = nil
        onPicked(url.path)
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
