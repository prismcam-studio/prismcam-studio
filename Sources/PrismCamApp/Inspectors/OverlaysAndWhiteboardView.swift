import SwiftUI
import AppKit
import UniformTypeIdentifiers
import PrismCamCore

public struct OverlaysAndWhiteboardView: View {
    private enum OverlaySubTab: String, CaseIterable, Identifiable {
        case lowerThirds = "Lower Thirds"
        case textAndClock = "Text & Clock"
        case branding = "Branding"
        case drawBoard = "Draw / Board"

        var id: String { rawValue }
    }

    @ObservedObject private var engine: StudioEngine
    @State private var selectedSubTab: OverlaySubTab = .lowerThirds

    public init(engine: StudioEngine) {
        self.engine = engine
    }

    public var body: some View {
        VStack(spacing: 0) {
            Picker("Overlay Category", selection: $selectedSubTab) {
                ForEach(OverlaySubTab.allCases) { tab in
                    Text(tab.rawValue).tag(tab)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .controlSize(.small)
            .padding(.horizontal, 12)
            .padding(.top, 10)
            .padding(.bottom, 8)

            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    switch selectedSubTab {
                    case .lowerThirds:
                        lowerThirdsSection
                    case .textAndClock:
                        textAndTickersSection
                        clockAndTimerSection
                    case .branding:
                        brandingWatermarkSection
                    case .drawBoard:
                        whiteboardAndDrawingSection
                    }
                }
                .padding(12)
            }
        }
        .onAppear {
            if engine.selectedTab == .whiteboard {
                selectedSubTab = .drawBoard
            }
        }
        .onChange(of: engine.selectedTab) { _, newTab in
            if newTab == .whiteboard {
                selectedSubTab = .drawBoard
            } else if newTab == .overlays && selectedSubTab == .drawBoard {
                selectedSubTab = .lowerThirds
            }
        }
        .onChange(of: selectedSubTab) { _, newSub in
            if newSub == .drawBoard && engine.selectedTab != .whiteboard {
                engine.selectedTab = .whiteboard
            } else if newSub != .drawBoard && engine.selectedTab == .whiteboard {
                engine.selectedTab = .overlays
            }
        }
    }

    // MARK: - 1. Lower Thirds

    private var lowerThirdsSection: some View {
        let lt = engine.project.overlays.lowerThird

        return VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("Broadcast Lower Third", systemImage: "rectangle.bottomthird.inset.filled")
                    .font(.system(size: 12, weight: .semibold))
                Spacer()
                if lt.enabled {
                    Text("ON AIR")
                        .font(.system(size: 9, weight: .bold, design: .monospaced))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.red.opacity(0.22), in: Capsule())
                        .foregroundStyle(.red)
                }
                Toggle("", isOn: $engine.project.overlays.lowerThird.enabled)
                    .toggleStyle(.switch)
                    .controlSize(.mini)
                    .labelsHidden()
            }

            VStack(alignment: .leading, spacing: 6) {
                Text("Title")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(.secondary)
                TextField("Speaker / Headline", text: $engine.project.overlays.lowerThird.title)
                    .textFieldStyle(.roundedBorder)
                    .controlSize(.small)

                Text("Subtitle")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(.secondary)
                TextField("Role / Show Name", text: $engine.project.overlays.lowerThird.subtitle)
                    .textFieldStyle(.roundedBorder)
                    .controlSize(.small)
            }

            Divider()

            // 6 LowerThirdStyle Selector Cards
            VStack(alignment: .leading, spacing: 6) {
                Text("Graphic Style")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.secondary)

                let columns = [
                    GridItem(.flexible(), spacing: 8),
                    GridItem(.flexible(), spacing: 8)
                ]

                LazyVGrid(columns: columns, spacing: 8) {
                    ForEach(LowerThirdStyle.allCases) { style in
                        let isSelected = lt.style == style
                        Button {
                            engine.project.overlays.lowerThird.style = style
                        } label: {
                            VStack(alignment: .leading, spacing: 5) {
                                lowerThirdStylePreview(style, accent: Color(rgba: lt.accentColor), bg: Color(rgba: lt.backgroundColor))
                                Text(style.rawValue)
                                    .font(.system(size: 10, weight: isSelected ? .semibold : .medium))
                                    .lineLimit(1)
                                    .minimumScaleFactor(0.8)
                                    .foregroundStyle(isSelected ? Color.accentColor : .primary)
                            }
                            .padding(7)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(
                                RoundedRectangle(cornerRadius: 7, style: .continuous)
                                    .fill(isSelected ? Color.accentColor.opacity(0.16) : Color.primary.opacity(0.04))
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 7, style: .continuous)
                                    .stroke(isSelected ? Color.accentColor : Color.primary.opacity(0.09), lineWidth: 1)
                            )
                        }
                        .buttonStyle(.plain)
                    }
                }
            }

            Divider()

            // Colors
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Accent")
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                    ColorPicker(
                        "",
                        selection: rgbaColorBinding($engine.project.overlays.lowerThird.accentColor),
                        supportsOpacity: true
                    )
                    .labelsHidden()
                }
                Spacer()
                VStack(alignment: .leading, spacing: 3) {
                    Text("Background")
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                    ColorPicker(
                        "",
                        selection: rgbaColorBinding($engine.project.overlays.lowerThird.backgroundColor),
                        supportsOpacity: true
                    )
                    .labelsHidden()
                }
                Spacer()
                VStack(alignment: .leading, spacing: 3) {
                    Text("Text")
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                    ColorPicker(
                        "",
                        selection: rgbaColorBinding($engine.project.overlays.lowerThird.textColor),
                        supportsOpacity: true
                    )
                    .labelsHidden()
                }
            }

            Divider()

            // Position & Scale
            HStack(spacing: 10) {
                compactSlider(
                    title: "Position X",
                    value: $engine.project.overlays.lowerThird.positionX,
                    range: 0.0...0.85,
                    formatted: "\(Int((lt.positionX * 100).rounded()))%"
                )
                compactSlider(
                    title: "Position Y",
                    value: $engine.project.overlays.lowerThird.positionY,
                    range: 0.0...0.92,
                    formatted: "\(Int((lt.positionY * 100).rounded()))%"
                )
            }

            compactSlider(
                title: "Scale",
                value: $engine.project.overlays.lowerThird.scale,
                range: 0.5...2.0,
                formatted: String(format: "%.2f×", lt.scale)
            )

            Button {
                let wasEnabled = engine.project.overlays.lowerThird.enabled
                var defaults = LowerThirdConfig()
                defaults.enabled = wasEnabled
                engine.project.overlays.lowerThird = defaults
            } label: {
                Label("Reset Lower Third", systemImage: "arrow.counterclockwise")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
        }
        .padding(10)
        .background(cardBackground)
    }

    private func lowerThirdStylePreview(_ style: LowerThirdStyle, accent: Color, bg: Color) -> some View {
        ZStack(alignment: .leading) {
            RoundedRectangle(cornerRadius: style == .accentPill ? 10 : 4, style: .continuous)
                .fill(bg.opacity(style == .minimalGlass ? 0.55 : 0.9))
                .frame(height: 24)
                .overlay(
                    RoundedRectangle(cornerRadius: style == .accentPill ? 10 : 4, style: .continuous)
                        .stroke(style == .neonEdge ? accent : Color.white.opacity(0.12), lineWidth: style == .neonEdge ? 1.5 : 0.7)
                )

            HStack(spacing: 5) {
                if style == .newsBar || style == .splitReveal || style == .corporateClean {
                    Rectangle()
                        .fill(accent)
                        .frame(width: style == .splitReveal ? 6 : 3, height: 18)
                        .clipShape(Capsule())
                }
                VStack(alignment: .leading, spacing: 2) {
                    RoundedRectangle(cornerRadius: 1)
                        .fill(Color.white.opacity(0.9))
                        .frame(width: 44, height: 4)
                    RoundedRectangle(cornerRadius: 1)
                        .fill(style == .accentPill ? accent : Color.white.opacity(0.5))
                        .frame(width: 30, height: 3)
                }
            }
            .padding(.horizontal, 6)
        }
    }

    // MARK: - 2A. Text & Scrolling Tickers

    private var textAndTickersSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label("Text & Marquee Tickers", systemImage: "text.bubble")
                    .font(.system(size: 12, weight: .semibold))
                Spacer()
                Button {
                    let item = TextOverlayItem(
                        enabled: true,
                        text: "LIVE BROADCAST · PRISMCAM STUDIO",
                        fontSize: 36,
                        position: NormalizedPoint(x: 0.05, y: 0.08 + Double(engine.project.overlays.textItems.count) * 0.06)
                    )
                    engine.project.overlays.textItems.append(item)
                } label: {
                    Label("Add Text / Ticker", systemImage: "plus")
                        .font(.system(size: 10, weight: .medium))
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.mini)
            }

            if engine.project.overlays.textItems.isEmpty {
                Text("No custom text labels or news tickers yet. Click + Add Text / Ticker to create static banners or scrolling marquees.")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .padding(.vertical, 6)
            } else {
                ForEach($engine.project.overlays.textItems) { $item in
                    VStack(alignment: .leading, spacing: 8) {
                        HStack(spacing: 6) {
                            Toggle("", isOn: $item.enabled)
                                .toggleStyle(.switch)
                                .controlSize(.mini)
                                .labelsHidden()

                            TextField("Overlay Text", text: $item.text)
                                .textFieldStyle(.roundedBorder)
                                .controlSize(.small)

                            Button(role: .destructive) {
                                let targetID = item.id
                                engine.project.overlays.textItems.removeAll { $0.id == targetID }
                            } label: {
                                Image(systemName: "trash")
                                    .font(.system(size: 11))
                                    .foregroundStyle(.secondary)
                            }
                            .buttonStyle(.borderless)
                            .help("Delete Text Overlay")
                        }

                        compactSlider(
                            title: "Font Size",
                            value: $item.fontSize,
                            range: 14.0...120.0,
                            formatted: "\(Int(item.fontSize.rounded())) pt"
                        )

                        HStack(spacing: 12) {
                            HStack(spacing: 6) {
                                Text("Text")
                                    .font(.system(size: 10))
                                    .foregroundStyle(.secondary)
                                ColorPicker("", selection: rgbaColorBinding($item.textColor), supportsOpacity: true)
                                    .labelsHidden()
                            }
                            Spacer()
                            HStack(spacing: 6) {
                                Text("Backdrop")
                                    .font(.system(size: 10))
                                    .foregroundStyle(.secondary)
                                ColorPicker("", selection: rgbaColorBinding($item.backgroundColor), supportsOpacity: true)
                                    .labelsHidden()
                            }
                        }

                        HStack(spacing: 10) {
                            compactSlider(
                                title: "Pos X",
                                value: $item.position.x,
                                range: 0.0...1.0,
                                formatted: "\(Int((item.position.x * 100).rounded()))%"
                            )
                            compactSlider(
                                title: "Pos Y",
                                value: $item.position.y,
                                range: 0.0...1.0,
                                formatted: "\(Int((item.position.y * 100).rounded()))%"
                            )
                        }

                        Toggle("Scrolling Marquee Ticker", isOn: $item.isScrollingTicker)
                            .toggleStyle(.switch)
                            .controlSize(.mini)
                            .font(.system(size: 11))

                        if item.isScrollingTicker {
                            compactSlider(
                                title: "Scroll Speed",
                                value: $item.scrollSpeed,
                                range: 20.0...400.0,
                                formatted: "\(Int(item.scrollSpeed.rounded())) px/s"
                            )
                        }
                    }
                    .padding(8)
                    .background(Color.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .stroke(Color.primary.opacity(0.08), lineWidth: 1)
                    )
                }
            }
        }
        .padding(10)
        .background(cardBackground)
    }

    // MARK: - 2B. Clock / Timer / Stopwatch

    private var clockAndTimerSection: some View {
        let clock = engine.project.overlays.clock

        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label("Clock / Timer / Stopwatch", systemImage: "clock.badge")
                    .font(.system(size: 12, weight: .semibold))
                Spacer()
                Toggle("", isOn: $engine.project.overlays.clock.enabled)
                    .toggleStyle(.switch)
                    .controlSize(.mini)
                    .labelsHidden()
            }

            Picker("Clock Mode", selection: $engine.project.overlays.clock.mode) {
                ForEach(ClockOverlayMode.allCases) { mode in
                    Text(mode.rawValue).tag(mode)
                }
            }
            .labelsHidden()
            .controlSize(.small)

            if clock.mode == .localTime || clock.mode == .dateAndTime {
                HStack(spacing: 12) {
                    Toggle("24-Hour Format", isOn: $engine.project.overlays.clock.use24Hour)
                        .toggleStyle(.switch)
                        .controlSize(.mini)
                        .font(.system(size: 11))
                    Spacer()
                    Toggle("Show Seconds", isOn: $engine.project.overlays.clock.showSeconds)
                        .toggleStyle(.switch)
                        .controlSize(.mini)
                        .font(.system(size: 11))
                }
            }

            if clock.mode == .countdown || clock.mode == .stopwatch {
                // Live readout
                HStack {
                    Text(clock.mode == .countdown ? "Remaining" : "Elapsed")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                    Spacer()
                    Text(formatDuration(clock.mode == .countdown ? clock.countdownRemainingSeconds : clock.stopwatchElapsedSeconds))
                        .font(.system(size: 16, weight: .bold, design: .monospaced))
                        .monospacedDigit()
                        .foregroundStyle(clock.isTimerRunning ? Color.accentColor : .primary)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 7))

                if clock.mode == .countdown {
                    HStack(spacing: 8) {
                        Text("Duration (sec)")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                        Spacer()
                        TextField(
                            "300",
                            value: Binding(
                                get: { Int(engine.project.overlays.clock.countdownDurationSeconds.rounded()) },
                                set: { newSec in
                                    let clamped = Double(max(5, min(86400, newSec)))
                                    engine.project.overlays.clock.countdownDurationSeconds = clamped
                                    if !engine.project.overlays.clock.isTimerRunning {
                                        engine.project.overlays.clock.countdownRemainingSeconds = clamped
                                    }
                                }
                            ),
                            format: .number.grouping(.never)
                        )
                        .textFieldStyle(.roundedBorder)
                        .controlSize(.small)
                        .frame(width: 64)
                        .multilineTextAlignment(.trailing)
                        .font(.system(size: 11, design: .monospaced))

                        Stepper(
                            "",
                            value: Binding(
                                get: { engine.project.overlays.clock.countdownDurationSeconds },
                                set: { newSec in
                                    let clamped = max(5, min(86400, newSec))
                                    engine.project.overlays.clock.countdownDurationSeconds = clamped
                                    if !engine.project.overlays.clock.isTimerRunning {
                                        engine.project.overlays.clock.countdownRemainingSeconds = clamped
                                    }
                                }
                            ),
                            in: 5...86400,
                            step: 30
                        )
                        .labelsHidden()
                        .controlSize(.small)
                    }
                }

                HStack(spacing: 8) {
                    Button {
                        if engine.project.overlays.clock.mode == .countdown &&
                           engine.project.overlays.clock.countdownRemainingSeconds <= 0 {
                            engine.project.overlays.clock.countdownRemainingSeconds =
                                engine.project.overlays.clock.countdownDurationSeconds
                        }
                        engine.project.overlays.clock.isTimerRunning.toggle()
                    } label: {
                        Label(
                            clock.isTimerRunning ? "Pause" : "Start",
                            systemImage: clock.isTimerRunning ? "pause.fill" : "play.fill"
                        )
                        .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)

                    Button {
                        engine.project.overlays.clock.isTimerRunning = false
                        engine.project.overlays.clock.countdownRemainingSeconds =
                            engine.project.overlays.clock.countdownDurationSeconds
                        engine.project.overlays.clock.stopwatchElapsedSeconds = 0
                    } label: {
                        Label("Reset", systemImage: "arrow.counterclockwise")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
            }

            Divider()

            HStack(spacing: 10) {
                compactSlider(
                    title: "Pos X",
                    value: $engine.project.overlays.clock.position.x,
                    range: 0.0...1.0,
                    formatted: "\(Int((clock.position.x * 100).rounded()))%"
                )
                compactSlider(
                    title: "Pos Y",
                    value: $engine.project.overlays.clock.position.y,
                    range: 0.0...1.0,
                    formatted: "\(Int((clock.position.y * 100).rounded()))%"
                )
            }

            compactSlider(
                title: "Font Size",
                value: $engine.project.overlays.clock.fontSize,
                range: 16.0...96.0,
                formatted: "\(Int(clock.fontSize.rounded())) pt"
            )

            HStack(spacing: 12) {
                HStack(spacing: 6) {
                    Text("Text")
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                    ColorPicker("", selection: rgbaColorBinding($engine.project.overlays.clock.textColor), supportsOpacity: true)
                        .labelsHidden()
                }
                Spacer()
                HStack(spacing: 6) {
                    Text("Backdrop")
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                    ColorPicker("", selection: rgbaColorBinding($engine.project.overlays.clock.backgroundColor), supportsOpacity: true)
                        .labelsHidden()
                }
            }
        }
        .padding(10)
        .background(cardBackground)
    }

    // MARK: - 3. Custom Watermark / Branding

    private var brandingWatermarkSection: some View {
        let wm = engine.project.overlays.watermark

        return VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("Custom Watermark / Branding", systemImage: "seal")
                    .font(.system(size: 12, weight: .semibold))
                Spacer()
                Toggle("", isOn: $engine.project.overlays.watermark.enabled)
                    .toggleStyle(.switch)
                    .controlSize(.mini)
                    .labelsHidden()
            }

            if !wm.enabled {
                HStack(spacing: 8) {
                    Image(systemName: "checkmark.shield.fill")
                        .font(.system(size: 14))
                        .foregroundStyle(.green)
                    Text("Clean Output — Zero Forced Watermarks")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.green)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.green.opacity(0.14), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .stroke(Color.green.opacity(0.35), lineWidth: 1)
                )
            }

            VStack(alignment: .leading, spacing: 6) {
                Text("Brand Logo Image (PNG / JPEG)")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.secondary)

                if let path = wm.imagePath, !path.isEmpty {
                    HStack(spacing: 8) {
                        if let nsImg = NSImage(contentsOfFile: path) {
                            Image(nsImage: nsImg)
                                .resizable()
                                .scaledToFit()
                                .frame(width: 48, height: 32)
                                .padding(3)
                                .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 5))
                        }
                        Text(URL(fileURLWithPath: path).lastPathComponent)
                            .font(.system(size: 11, weight: .medium))
                            .lineLimit(1)
                        Spacer()
                        Button {
                            engine.project.overlays.watermark.imagePath = nil
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.borderless)
                        .help("Remove Logo Image")
                    }
                    .padding(6)
                    .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 7))
                }

                Button {
                    pickWatermarkImage()
                } label: {
                    Label(
                        wm.imagePath == nil ? "Choose Logo Image…" : "Replace Logo Image…",
                        systemImage: "photo.on.rectangle"
                    )
                    .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
            }

            VStack(alignment: .leading, spacing: 4) {
                Text("Fallback Text Watermark")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.secondary)
                TextField("e.g. @YourChannel (used when no logo is set)", text: $engine.project.overlays.watermark.textFallback)
                    .textFieldStyle(.roundedBorder)
                    .controlSize(.small)
            }

            Divider()

            compactSlider(
                title: "Opacity",
                value: $engine.project.overlays.watermark.opacity,
                range: 0.1...1.0,
                formatted: "\(Int((wm.opacity * 100).rounded()))%"
            )

            compactSlider(
                title: "Scale",
                value: $engine.project.overlays.watermark.scale,
                range: 0.05...0.50,
                formatted: "\(Int((wm.scale * 100).rounded()))%"
            )

            HStack(spacing: 10) {
                compactSlider(
                    title: "Pos X",
                    value: $engine.project.overlays.watermark.position.x,
                    range: 0.0...1.0,
                    formatted: "\(Int((wm.position.x * 100).rounded()))%"
                )
                compactSlider(
                    title: "Pos Y",
                    value: $engine.project.overlays.watermark.position.y,
                    range: 0.0...1.0,
                    formatted: "\(Int((wm.position.y * 100).rounded()))%"
                )
            }

            // Quick Corner Presets
            HStack(spacing: 6) {
                cornerPresetButton("TL", x: 0.04, y: 0.05)
                cornerPresetButton("TR", x: 0.84, y: 0.05)
                cornerPresetButton("BL", x: 0.04, y: 0.88)
                cornerPresetButton("BR", x: 0.84, y: 0.88)
            }
        }
        .padding(10)
        .background(cardBackground)
    }

    private func cornerPresetButton(_ title: String, x: Double, y: Double) -> some View {
        Button(title) {
            engine.project.overlays.watermark.position = NormalizedPoint(x: x, y: y)
        }
        .buttonStyle(.bordered)
        .controlSize(.mini)
        .frame(maxWidth: .infinity)
    }

    // MARK: - 4. Whiteboard & Live On-Screen Drawing

    private var whiteboardAndDrawingSection: some View {
        let strokeCount: Int = {
            if engine.drawTargetWhiteboard, let wbID = engine.activeWhiteboardSourceID {
                return engine.project.whiteboardStrokes[wbID]?.count ?? 0
            }
            return engine.project.overlays.annotations.count
        }()

        return VStack(alignment: .leading, spacing: 12) {
            // Target & Enable Card
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Label("Drawing Target", systemImage: "pencil.and.outline")
                        .font(.system(size: 12, weight: .semibold))
                    Spacer()
                    Text("\(strokeCount) stroke\(strokeCount == 1 ? "" : "s")")
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(.secondary)
                }

                Picker("Drawing Target", selection: $engine.drawTargetWhiteboard) {
                    Text("Live On-Screen Annotations").tag(false)
                    Text("Whiteboard Canvas").tag(true)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .controlSize(.small)

                Button {
                    engine.isCanvasDrawModeActive.toggle()
                } label: {
                    Label(
                        engine.isCanvasDrawModeActive ? "Drawing on Canvas (Click to Stop)" : "Start Drawing on Canvas",
                        systemImage: engine.isCanvasDrawModeActive ? "pencil.slash" : "pencil.tip.crop.circle.badge.plus"
                    )
                    .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .tint(engine.isCanvasDrawModeActive ? .orange : .accentColor)
                .controlSize(.small)

                Toggle("Show Annotations On-Air", isOn: $engine.project.overlays.annotationEnabled)
                    .toggleStyle(.switch)
                    .controlSize(.mini)
                    .font(.system(size: 11))

                Text("Toggle \"Start Drawing on Canvas\" to sketch with your mouse or trackpad; turn it off anytime to drag layers while keeping annotations visible on-air.")
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(10)
            .background(cardBackground)

            // Tools, Colors & Width Card
            VStack(alignment: .leading, spacing: 12) {
                Text("Drawing Tools")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.secondary)

                let toolColumns = [
                    GridItem(.flexible(), spacing: 6),
                    GridItem(.flexible(), spacing: 6),
                    GridItem(.flexible(), spacing: 6),
                    GridItem(.flexible(), spacing: 6)
                ]

                LazyVGrid(columns: toolColumns, spacing: 6) {
                    ForEach(DrawingToolKind.allCases) { tool in
                        let selected = engine.activeDrawingTool == tool
                        Button {
                            engine.activeDrawingTool = tool
                            engine.isCanvasDrawModeActive = true
                        } label: {
                            VStack(spacing: 3) {
                                Image(systemName: toolIcon(for: tool))
                                    .font(.system(size: 13, weight: .medium))
                                Text(tool.rawValue)
                                    .font(.system(size: 9, weight: selected ? .semibold : .medium))
                                    .lineLimit(1)
                                    .minimumScaleFactor(0.75)
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 7)
                            .background(
                                RoundedRectangle(cornerRadius: 7, style: .continuous)
                                    .fill(selected ? Color.accentColor.opacity(0.22) : Color.primary.opacity(0.05))
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 7, style: .continuous)
                                    .stroke(selected ? Color.accentColor : Color.primary.opacity(0.08), lineWidth: 1)
                            )
                            .foregroundStyle(selected ? Color.accentColor : .primary)
                        }
                        .buttonStyle(.plain)
                        .help(tool.rawValue)
                    }
                }

                Divider()

                // Studio Color Swatches + Custom Picker
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("Ink Color")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(.secondary)
                        Spacer()
                        ColorPicker(
                            "",
                            selection: rgbaColorBinding($engine.activeDrawingColor),
                            supportsOpacity: true
                        )
                        .labelsHidden()
                        .help("Custom Ink Color")
                    }

                    HStack(spacing: 8) {
                        drawingSwatch(.red, name: "Red")
                        drawingSwatch(.blue, name: "Blue")
                        drawingSwatch(.green, name: "Green")
                        drawingSwatch(.amber, name: "Amber")
                        drawingSwatch(.white, name: "White")
                        drawingSwatch(.black, name: "Black")
                    }
                }

                Divider()

                // Stroke Width Slider + Preview
                VStack(alignment: .leading, spacing: 6) {
                    compactSlider(
                        title: "Stroke Width",
                        value: $engine.activeDrawingWidth,
                        range: 2.0...36.0,
                        formatted: "\(Int(engine.activeDrawingWidth.rounded())) pt"
                    )

                    ZStack {
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(Color.primary.opacity(0.05))
                            .frame(height: 28)
                        Capsule()
                            .fill(Color(rgba: engine.activeDrawingColor))
                            .frame(width: 110, height: max(2, min(20, engine.activeDrawingWidth * 0.6)))
                    }
                }

                Divider()

                // Undo / Redo / Clear All
                HStack(spacing: 8) {
                    Button {
                        engine.undoStroke()
                    } label: {
                        Label("Undo", systemImage: "arrow.uturn.backward")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)

                    Button {
                        engine.redoStroke()
                    } label: {
                        Label("Redo", systemImage: "arrow.uturn.forward")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)

                    Button(role: .destructive) {
                        engine.clearStrokes()
                    } label: {
                        Label("Clear All", systemImage: "trash")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
            }
            .padding(10)
            .background(cardBackground)

            // Whiteboard Background Style Card (when targeting Whiteboard Canvas)
            if engine.drawTargetWhiteboard {
                whiteboardSurfaceCard
            }
        }
    }

    @ViewBuilder
    private var whiteboardSurfaceCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("Whiteboard Surface", systemImage: "rectangle.on.rectangle.angled")
                .font(.system(size: 12, weight: .semibold))

            if let wbID = engine.activeWhiteboardSourceID,
               let wbSource = engine.project.sources.first(where: { $0.id == wbID }) {
                Text("Active Board: \(wbSource.name)")
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)

                Picker(
                    "Whiteboard Background",
                    selection: Binding<WhiteboardBackgroundStyle>(
                        get: { wbSource.whiteboardStyle },
                        set: { newStyle in
                            var updated = wbSource
                            updated.whiteboardStyle = newStyle
                            engine.updateSource(updated)
                        }
                    )
                ) {
                    ForEach(WhiteboardBackgroundStyle.allCases) { style in
                        Text(style.rawValue).tag(style)
                    }
                }
                .labelsHidden()
                .controlSize(.small)
            } else {
                Text("No Interactive Whiteboard source in your project yet.")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)

                Button {
                    engine.addSource(kind: .whiteboard, name: "Studio Whiteboard")
                } label: {
                    Label("Add Whiteboard Source", systemImage: "plus.rectangle")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
            }
        }
        .padding(10)
        .background(cardBackground)
    }

    private func drawingSwatch(_ rgba: RGBA, name: String) -> some View {
        let isSelected = abs(engine.activeDrawingColor.r - rgba.r) < 0.04
            && abs(engine.activeDrawingColor.g - rgba.g) < 0.04
            && abs(engine.activeDrawingColor.b - rgba.b) < 0.04

        return Button {
            engine.activeDrawingColor = rgba
        } label: {
            Circle()
                .fill(Color(rgba: rgba))
                .frame(width: 22, height: 22)
                .overlay(
                    Circle()
                        .stroke(Color.primary.opacity(0.22), lineWidth: 1)
                )
                .overlay(
                    Circle()
                        .stroke(Color.accentColor, lineWidth: isSelected ? 2.5 : 0)
                        .padding(-3)
                )
        }
        .buttonStyle(.plain)
        .help(name)
        .frame(maxWidth: .infinity)
    }

    // MARK: - Helpers

    private func toolIcon(for tool: DrawingToolKind) -> String {
        switch tool {
        case .pen: return "pencil.tip"
        case .highlighter: return "highlighter"
        case .line: return "line.diagonal"
        case .arrow: return "arrow.up.right"
        case .rectangle: return "rectangle"
        case .ellipse: return "circle"
        case .eraser: return "eraser.fill"
        }
    }

    private func formatDuration(_ seconds: Double) -> String {
        let total = max(0, Int(seconds.rounded(.down)))
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        if h > 0 {
            return String(format: "%02d:%02d:%02d", h, m, s)
        }
        return String(format: "%02d:%02d", m, s)
    }

    private func pickWatermarkImage() {
        let panel = NSOpenPanel()
        panel.title = "Select Watermark Logo Image"
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.allowedContentTypes = [.png, .jpeg, .heic, .tiff]
        if panel.runModal() == .OK, let url = panel.url {
            engine.project.overlays.watermark.imagePath = url.path
            engine.project.overlays.watermark.enabled = true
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
