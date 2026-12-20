import SwiftUI
import AppKit
import PrismCamCore

/// Primary live broadcast monitor viewport supporting single-monitor Program mode
/// and dual-monitor Studio Mode (Preview | Cut/Auto | Program), complete with
/// interactive layer dragging, Option/handle zooming pan, corner resizing,
/// and live on-screen / whiteboard vector drawing.
public struct LiveViewportView: View {
    @ObservedObject var engine: StudioEngine
    @Environment(\.colorScheme) private var colorScheme

    public init(engine: StudioEngine) {
        self.engine = engine
    }

    public var body: some View {
        ZStack {
            // Subtle studio monitor bay backing
            (colorScheme == .dark
                ? Color(red: 0.055, green: 0.06, blue: 0.075)
                : Color(red: 0.90, green: 0.91, blue: 0.93))

            if engine.project.studioModeEnabled {
                HStack(spacing: 10) {
                    StudioMonitorPane(
                        engine: engine,
                        role: .preview,
                        isInteractive: true
                    )

                    StudioTransitionColumn(engine: engine)

                    StudioMonitorPane(
                        engine: engine,
                        role: .program,
                        isInteractive: false
                    )
                }
                .padding(12)
            } else {
                StudioMonitorPane(
                    engine: engine,
                    role: .program,
                    isInteractive: true
                )
                .padding(12)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

// MARK: - Studio Transition Column (Dual-View Center Strip)

private struct StudioTransitionColumn: View {
    @ObservedObject var engine: StudioEngine

    var body: some View {
        VStack(spacing: 10) {
            Spacer()

            Text("TRANSITION")
                .font(.system(size: 8.5, weight: .bold, design: .rounded))
                .tracking(0.8)
                .foregroundStyle(.secondary)

            Button {
                engine.triggerStudioTransition(instantCut: true)
            } label: {
                VStack(spacing: 2) {
                    Image(systemName: "scissors")
                        .font(.system(size: 11, weight: .bold))
                    Text("CUT")
                        .font(.system(size: 11, weight: .heavy, design: .rounded))
                        .tracking(0.6)
                }
                .foregroundStyle(.primary)
                .frame(width: 64, height: 42)
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(Color.primary.opacity(0.10))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(Color.primary.opacity(0.18), lineWidth: 1)
                )
            }
            .buttonStyle(.plain)
            .help("Instant Cut Preview to Program")

            Button {
                engine.triggerStudioTransition(instantCut: false)
            } label: {
                VStack(spacing: 2) {
                    Image(systemName: "wand.and.rays")
                        .font(.system(size: 11, weight: .bold))
                    Text("AUTO")
                        .font(.system(size: 11, weight: .heavy, design: .rounded))
                        .tracking(0.6)
                }
                .foregroundStyle(.white)
                .frame(width: 64, height: 44)
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(
                            LinearGradient(
                                colors: [Color.accentColor, Color.blue.opacity(0.85)],
                                startPoint: .top,
                                endPoint: .bottom
                            )
                        )
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(Color.white.opacity(0.24), lineWidth: 1)
                )
                .shadow(color: Color.accentColor.opacity(0.32), radius: 5, y: 2)
            }
            .buttonStyle(.plain)
            .help("Run \(engine.project.transitionKind.rawValue) Transition (⇧⌘T)")

            // Active transition descriptor + live progress indicator
            VStack(spacing: 4) {
                Text(engine.project.transitionKind.rawValue)
                    .font(.system(size: 9.5, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)

                Text(String(format: "%.2fs", engine.project.transitionDuration))
                    .font(.system(size: 9.5, weight: .medium, design: .monospaced))
                    .foregroundStyle(.tertiary)
                    .monospacedDigit()

                // Vertical T-bar progress readout
                GeometryReader { geo in
                    ZStack(alignment: .bottom) {
                        Capsule()
                            .fill(Color.primary.opacity(0.12))
                        Capsule()
                            .fill(engine.transitionState.isActive ? Color.accentColor : Color.secondary.opacity(0.35))
                            .frame(height: max(4, geo.size.height * CGFloat(engine.transitionState.isActive ? engine.transitionState.progress : 0)))
                    }
                }
                .frame(width: 6, height: 48)
                .padding(.top, 2)
            }
            .frame(width: 68)

            Spacer()
        }
        .frame(width: 72)
    }
}

// MARK: - Single Monitor Pane (Preview or Program)

private enum MonitorRole {
    case preview
    case program
}

private struct StudioMonitorPane: View {
    @ObservedObject var engine: StudioEngine
    let role: MonitorRole
    let isInteractive: Bool

    private var tallyColor: Color {
        role == .program ? .red : .green
    }

    private var tallyLabel: String {
        role == .program ? "PROGRAM" : "PREVIEW"
    }

    private var displayedPresetName: String {
        switch role {
        case .program:
            return engine.activePreset?.name ?? "No Active Scene"
        case .preview:
            return engine.editingPreset?.name ?? "No Preview Scene"
        }
    }

    private var outputAspectRatio: CGFloat {
        let size = engine.project.resolution.size
        return max(0.5, size.width / max(1, size.height))
    }

    var body: some View {
        VStack(spacing: 6) {
            // Monitor Tally Header Bar
            HStack(spacing: 8) {
                HStack(spacing: 5) {
                    Circle()
                        .fill(tallyColor)
                        .frame(width: 7, height: 7)
                        .shadow(color: tallyColor.opacity(0.7), radius: 3)
                    Text(tallyLabel)
                        .font(.system(size: 10, weight: .heavy, design: .rounded))
                        .tracking(0.9)
                        .foregroundStyle(tallyColor)
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(
                    Capsule()
                        .fill(tallyColor.opacity(0.14))
                )
                .overlay(
                    Capsule()
                        .strokeBorder(tallyColor.opacity(0.45), lineWidth: 1)
                )

                Text(displayedPresetName)
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)

                Spacer(minLength: 6)

                if role == .program && engine.isStreaming {
                    HStack(spacing: 4) {
                        Circle().fill(Color.orange).frame(width: 5, height: 5)
                        Text("ON AIR")
                            .font(.system(size: 9.5, weight: .heavy, design: .rounded))
                            .tracking(0.7)
                    }
                    .foregroundStyle(.orange)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Capsule().fill(Color.orange.opacity(0.16)))
                }

                if role == .program && engine.isRecording {
                    HStack(spacing: 4) {
                        Circle().fill(Color.red).frame(width: 5, height: 5)
                        Text(engine.isRecordingPaused ? "PAUSED" : "REC")
                            .font(.system(size: 9.5, weight: .heavy, design: .rounded))
                            .tracking(0.7)
                    }
                    .foregroundStyle(.red)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Capsule().fill(Color.red.opacity(0.16)))
                }

                if isInteractive && !engine.project.studioModeEnabled {
                    Text("INTERACTIVE")
                        .font(.system(size: 9, weight: .semibold, design: .rounded))
                        .tracking(0.6)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Capsule().fill(Color.primary.opacity(0.07)))
                }

                if !engine.project.studioModeEnabled {
                    Text("\(engine.project.resolution.width)×\(engine.project.resolution.height)")
                        .font(.system(size: 10, weight: .medium, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
            }
            .padding(.horizontal, 4)

            // 16:9 Letterboxed Video Monitor Frame
            GeometryReader { geo in
                let fittedSize = fitSize(in: geo.size, aspectRatio: outputAspectRatio)

                ZStack {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(Color.black)

                    ZStack {
                        Color.black

                        VStack(spacing: 8) {
                            Image(systemName: "camera.aperture")
                                .font(.system(size: 28, weight: .light))
                                .foregroundStyle(.white.opacity(0.45))
                            Text("Initializing Apple Silicon Metal Compositor…")
                                .font(.system(size: 11.5, weight: .medium))
                                .foregroundStyle(.white.opacity(0.5))
                        }

                        LiveVideoSurfaceView(
                            bus: engine.videoSurfaceBus,
                            channel: role == .program ? .program : .preview
                        )
                        .frame(width: fittedSize.width, height: fittedSize.height)

                        if isInteractive {
                            InteractiveCanvasOverlay(
                                engine: engine,
                                canvasSize: fittedSize
                            )
                        }
                    }
                    .frame(width: fittedSize.width, height: fittedSize.height)
                    .clipped()
                    .overlay(
                        Rectangle()
                            .strokeBorder(Color.white.opacity(0.08), lineWidth: 1)
                    )
                }
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(
                            tallyColor.opacity(role == .program && (engine.isStreaming || engine.isRecording) ? 0.85 : 0.40),
                            lineWidth: role == .program && (engine.isStreaming || engine.isRecording) ? 2.0 : 1.25
                        )
                )
                .shadow(color: Color.black.opacity(0.32), radius: 10, y: 4)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func fitSize(in container: CGSize, aspectRatio: CGFloat) -> CGSize {
        guard container.width > 1, container.height > 1 else {
            return CGSize(width: 16, height: 9)
        }
        let containerRatio = container.width / container.height
        if containerRatio > aspectRatio {
            let h = container.height
            return CGSize(width: h * aspectRatio, height: h)
        } else {
            let w = container.width
            return CGSize(width: w, height: w / aspectRatio)
        }
    }
}

// MARK: - Interactive Layer Transform & Live Drawing Canvas Overlay

private struct InteractiveCanvasOverlay: View {
    @ObservedObject var engine: StudioEngine
    let canvasSize: CGSize

    // Drag states
    @State private var dragStartRect: NormalizedRect?
    @State private var dragStartPan: CGPoint?
    @State private var isOptionPanning: Bool = false
    @State private var resizeStartRect: NormalizedRect?
    @State private var panHandleStartPan: CGPoint?
    @State private var activeHUDText: String?
    @State private var isDrawingStroke: Bool = false

    private let canvasCoordSpace = "PrismCamInteractiveCanvasSpace"

    private var isDrawModeActive: Bool {
        engine.isCanvasDrawModeActive
    }

    var body: some View {
        ZStack {
            if isDrawModeActive {
                drawModeCanvas
            } else {
                layerEditingCanvas
            }

            // Live transform HUD readout pill while dragging/resizing/panning
            if let hud = activeHUDText {
                VStack {
                    Spacer()
                    Text(hud)
                        .font(.system(size: 11, weight: .semibold, design: .monospaced))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(
                            Capsule()
                                .fill(Color.black.opacity(0.76))
                        )
                        .overlay(
                            Capsule()
                                .strokeBorder(Color.white.opacity(0.22), lineWidth: 1)
                        )
                        .padding(.bottom, 12)
                }
                .allowsHitTesting(false)
            }
        }
        .frame(width: canvasSize.width, height: canvasSize.height)
        .coordinateSpace(name: canvasCoordSpace)
    }

    // MARK: - Draw Mode Overlay

    private var drawModeCanvas: some View {
        ZStack(alignment: .top) {
            Color.clear
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 0, coordinateSpace: .named(canvasCoordSpace))
                        .onChanged { value in
                            let norm = normalizedPoint(from: value.location)
                            if !isDrawingStroke {
                                isDrawingStroke = true
                                engine.beginStroke(at: norm)
                            } else {
                                engine.appendStrokePoint(norm)
                            }
                        }
                        .onEnded { _ in
                            isDrawingStroke = false
                            engine.endStroke()
                        }
                )

            // Floating DRAW MODE ACTIVE badge with quick actions
            HStack(spacing: 8) {
                Circle()
                    .fill(Color(rgba: engine.activeDrawingColor))
                    .frame(width: 9, height: 9)
                    .overlay(Circle().strokeBorder(Color.white.opacity(0.8), lineWidth: 1))

                Text("DRAW MODE ACTIVE")
                    .font(.system(size: 10, weight: .heavy, design: .rounded))
                    .tracking(0.8)
                    .foregroundStyle(.white)

                Text("· \(engine.activeDrawingTool.rawValue)")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.82))

                Divider()
                    .frame(height: 12)
                    .overlay(Color.white.opacity(0.25))

                Button {
                    engine.undoStroke()
                } label: {
                    Image(systemName: "arrow.uturn.backward")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.9))
                }
                .buttonStyle(.plain)
                .help("Undo Last Stroke")

                Button {
                    engine.clearStrokes()
                } label: {
                    Image(systemName: "trash")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.9))
                }
                .buttonStyle(.plain)
                .help("Clear All Strokes")

                Button {
                    engine.isCanvasDrawModeActive = false
                } label: {
                    Text("Exit Draw")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(.black)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(Capsule().fill(Color.white))
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(
                Capsule()
                    .fill(Color.black.opacity(0.78))
            )
            .overlay(
                Capsule()
                    .strokeBorder(Color.accentColor.opacity(0.85), lineWidth: 1.2)
            )
            .shadow(color: Color.black.opacity(0.45), radius: 8, y: 3)
            .padding(.top, 10)
        }
    }

    // MARK: - Layer Selection, Move, Pan, Resize Overlay

    private var layerEditingCanvas: some View {
        ZStack(alignment: .topLeading) {
            // Background tap catcher to pick topmost visible layer under cursor
            Color.clear
                .contentShape(Rectangle())
                .onTapGesture(coordinateSpace: .named(canvasCoordSpace)) { location in
                    selectLayer(at: location)
                }

            if let layerBinding = engine.selectedLayerBinding {
                let layer = layerBinding.wrappedValue
                if layer.isVisible {
                    selectedLayerGizmo(layer: layer, binding: layerBinding)
                }
            }
        }
    }

    @ViewBuilder
    private func selectedLayerGizmo(layer: SceneLayer, binding: Binding<SceneLayer>) -> some View {
        let rect = layer.transform.rect
        let boxX = CGFloat(rect.x) * canvasSize.width
        let boxY = CGFloat(rect.y) * canvasSize.height
        let boxW = max(24, CGFloat(rect.width) * canvasSize.width)
        let boxH = max(24, CGFloat(rect.height) * canvasSize.height)
        let strokeColor: Color = layer.isLocked ? .orange : Color.accentColor
        let isZoomed = layer.transform.zoom > 1.05

        // Draggable Layer Bounding Box
        ZStack(alignment: .topLeading) {
            // Transparent interactive hit area + crisp selection outline
            Rectangle()
                .fill(Color.white.opacity(0.001))
                .overlay(
                    Rectangle()
                        .stroke(
                            strokeColor.opacity(0.88),
                            style: StrokeStyle(lineWidth: 1.5, dash: layer.isLocked ? [4, 4] : [7, 4])
                        )
                )
                .overlay(alignment: .topLeading) { cornerTick(color: strokeColor) }
                .overlay(alignment: .topTrailing) { cornerTick(color: strokeColor) }
                .overlay(alignment: .bottomLeading) { cornerTick(color: strokeColor) }
                .onTapGesture(coordinateSpace: .named(canvasCoordSpace)) { location in
                    selectLayer(at: location)
                }
                .gesture(
                    DragGesture(minimumDistance: 2, coordinateSpace: .named(canvasCoordSpace))
                        .onChanged { value in
                            guard !layer.isLocked else { return }
                            if dragStartRect == nil {
                                dragStartRect = binding.wrappedValue.transform.rect
                                dragStartPan = CGPoint(
                                    x: binding.wrappedValue.transform.panX,
                                    y: binding.wrappedValue.transform.panY
                                )
                                isOptionPanning = NSEvent.modifierFlags.contains(.option)
                            }

                            if isOptionPanning, let startPan = dragStartPan {
                                applyPanDelta(
                                    translation: value.translation,
                                    boxWidth: boxW,
                                    boxHeight: boxH,
                                    startPan: startPan,
                                    binding: binding
                                )
                            } else if let startRect = dragStartRect {
                                let dx = Double(value.translation.width / max(1, canvasSize.width))
                                let dy = Double(value.translation.height / max(1, canvasSize.height))
                                var newX = startRect.x + dx
                                var newY = startRect.y + dy

                                // Subtle magnetic snap to edges and center
                                newX = magneticSnap(newX, targets: [0.0, 0.5 - startRect.width * 0.5, 1.0 - startRect.width])
                                newY = magneticSnap(newY, targets: [0.0, 0.5 - startRect.height * 0.5, 1.0 - startRect.height])

                                let clampedX = min(max(newX, -startRect.width + 0.08), 0.92)
                                let clampedY = min(max(newY, -startRect.height + 0.08), 0.92)

                                binding.wrappedValue.transform.rect.x = clampedX
                                binding.wrappedValue.transform.rect.y = clampedY
                                activeHUDText = String(format: "Pos: %.0f%%, %.0f%%", clampedX * 100, clampedY * 100)
                            }
                        }
                        .onEnded { _ in
                            dragStartRect = nil
                            dragStartPan = nil
                            isOptionPanning = false
                            activeHUDText = nil
                        }
                )

            // Compact Layer Name + Status Pill
            HStack(spacing: 4) {
                if layer.isLocked {
                    Image(systemName: "lock.fill")
                        .font(.system(size: 8.5, weight: .bold))
                }
                Text(layer.name)
                    .font(.system(size: 9.5, weight: .bold))
                    .lineLimit(1)
                if isZoomed {
                    Text(String(format: "· %.1f×", layer.transform.zoom))
                        .font(.system(size: 9, weight: .semibold, design: .monospaced))
                        .opacity(0.85)
                }
            }
            .foregroundStyle(.white)
            .padding(.horizontal, 6)
            .padding(.vertical, 2.5)
            .background(
                RoundedRectangle(cornerRadius: 4, style: .continuous)
                    .fill(strokeColor.opacity(0.86))
            )
            .padding(5)
            .allowsHitTesting(false)

            // Inner Pan Handle when zoomed > 1.05x
            if isZoomed && !layer.isLocked && boxW >= 72 && boxH >= 56 {
                VStack {
                    Spacer()
                    HStack {
                        Spacer()
                        HStack(spacing: 4) {
                            Image(systemName: "arrow.up.and.down.and.arrow.left.and.right")
                                .font(.system(size: 10, weight: .bold))
                            Text("Pan")
                                .font(.system(size: 9.5, weight: .bold))
                        }
                        .foregroundStyle(.white)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 5)
                        .background(
                            Capsule()
                                .fill(Color.black.opacity(0.68))
                        )
                        .overlay(
                            Capsule()
                                .strokeBorder(Color.white.opacity(0.55), lineWidth: 1)
                        )
                        .shadow(color: .black.opacity(0.4), radius: 4)
                        .gesture(
                            DragGesture(minimumDistance: 1, coordinateSpace: .named(canvasCoordSpace))
                                .onChanged { value in
                                    if panHandleStartPan == nil {
                                        panHandleStartPan = CGPoint(
                                            x: binding.wrappedValue.transform.panX,
                                            y: binding.wrappedValue.transform.panY
                                        )
                                    }
                                    if let startPan = panHandleStartPan {
                                        applyPanDelta(
                                            translation: value.translation,
                                            boxWidth: boxW,
                                            boxHeight: boxH,
                                            startPan: startPan,
                                            binding: binding
                                        )
                                    }
                                }
                                .onEnded { _ in
                                    panHandleStartPan = nil
                                    activeHUDText = nil
                                }
                        )
                        .help("Drag to pan zoomed crop (or hold ⌥ Option anywhere in layer)")
                        Spacer()
                    }
                    Spacer()
                }
            }
        }
        .frame(width: boxW, height: boxH)
        .position(x: boxX + boxW * 0.5, y: boxY + boxH * 0.5)

        // Bottom-Right Corner Resize Handle
        if !layer.isLocked {
            ZStack {
                Circle()
                    .fill(Color.white)
                    .frame(width: 13, height: 13)
                    .overlay(
                        Circle()
                            .strokeBorder(strokeColor, lineWidth: 2.2)
                    )
                    .shadow(color: Color.black.opacity(0.45), radius: 3, y: 1)
            }
            .frame(width: 26, height: 26)
            .contentShape(Circle())
            .position(x: boxX + boxW, y: boxY + boxH)
            .gesture(
                DragGesture(minimumDistance: 1, coordinateSpace: .named(canvasCoordSpace))
                    .onChanged { value in
                        if resizeStartRect == nil {
                            resizeStartRect = binding.wrappedValue.transform.rect
                        }
                        guard let startRect = resizeStartRect else { return }

                        let dw = Double(value.translation.width / max(1, canvasSize.width))
                        let dh = Double(value.translation.height / max(1, canvasSize.height))
                        let newW = min(max(startRect.width + dw, 0.08), 1.0)
                        var newH = min(max(startRect.height + dh, 0.08), 1.0)

                        if NSEvent.modifierFlags.contains(.shift), startRect.width > 0.01 {
                            let ratio = startRect.height / startRect.width
                            newH = min(max(newW * ratio, 0.08), 1.0)
                        }

                        binding.wrappedValue.transform.rect.width = newW
                        binding.wrappedValue.transform.rect.height = newH
                        activeHUDText = String(format: "Size: %.0f%% × %.0f%%", newW * 100, newH * 100)
                    }
                    .onEnded { _ in
                        resizeStartRect = nil
                        activeHUDText = nil
                    }
            )
            .help("Drag to resize layer (hold ⇧ Shift to preserve aspect ratio)")
        }
    }

    private func cornerTick(color: Color) -> some View {
        RoundedRectangle(cornerRadius: 1.5)
            .fill(Color.white)
            .frame(width: 7, height: 7)
            .overlay(
                RoundedRectangle(cornerRadius: 1.5)
                    .strokeBorder(color, lineWidth: 1.4)
            )
            .offset(x: 0, y: 0)
            .allowsHitTesting(false)
    }

    private func applyPanDelta(
        translation: CGSize,
        boxWidth: CGFloat,
        boxHeight: CGFloat,
        startPan: CGPoint,
        binding: Binding<SceneLayer>
    ) {
        let dx = Double(translation.width / max(40, boxWidth)) * 2.0
        let dy = Double(translation.height / max(40, boxHeight)) * 2.0
        let newPanX = min(max(Double(startPan.x) - dx, -1.0), 1.0)
        let newPanY = min(max(Double(startPan.y) - dy, -1.0), 1.0)
        binding.wrappedValue.transform.panX = newPanX
        binding.wrappedValue.transform.panY = newPanY
        activeHUDText = String(format: "Pan: %+.2f, %+.2f", newPanX, newPanY)
    }

    private func normalizedPoint(from location: CGPoint) -> NormalizedPoint {
        let nx = min(max(Double(location.x / max(1, canvasSize.width)), 0.0), 1.0)
        let ny = min(max(Double(location.y / max(1, canvasSize.height)), 0.0), 1.0)
        return NormalizedPoint(x: nx, y: ny)
    }

    private func selectLayer(at location: CGPoint) {
        let pt = normalizedPoint(from: location)
        let candidates = engine.project.globalLayers.reversed() + (engine.editingPreset?.layers.reversed() ?? [])
        for layer in candidates where layer.isVisible {
            let r = layer.transform.rect
            if pt.x >= r.x && pt.x <= r.x + r.width && pt.y >= r.y && pt.y <= r.y + r.height {
                engine.selectedLayerID = layer.id
                return
            }
        }
    }

    private func magneticSnap(_ value: Double, targets: [Double], threshold: Double = 0.008) -> Double {
        for target in targets where abs(value - target) < threshold {
            return target
        }
        return value
    }
}

// MARK: - Clean Feed Popout View (Zero-Chrome Program Output)

/// Edge-to-edge black clean program feed window with zero UI chrome,
/// ideal for direct window capture in Zoom, Teams, OBS, or external monitors.
public struct CleanFeedPopoutView: View {
    @ObservedObject var engine: StudioEngine

    public init(engine: StudioEngine) {
        self.engine = engine
    }

    public var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            LiveVideoSurfaceView(
                bus: engine.videoSurfaceBus,
                channel: .program
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.black)
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.willCloseNotification)) { notification in
            guard let window = notification.object as? NSWindow,
                  window.title == "PrismCam Studio — Clean Program Feed" else { return }
            Task { @MainActor in
                if engine.isCleanFeedWindowOpen {
                    engine.toggleCleanFeedWindow { EmptyView() }
                }
            }
        }
    }
}
