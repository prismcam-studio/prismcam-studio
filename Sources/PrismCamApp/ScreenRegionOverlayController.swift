import AppKit
import CoreGraphics
import Foundation
import PrismCamCore

/// Native macOS fullscreen transparent overlay that lets the user visually drag, move,
/// and resize a capture rectangle directly on top of their live desktop (ManyCam-style).
@MainActor
public final class ScreenRegionOverlayController {
    public static let shared = ScreenRegionOverlayController()

    private var overlayWindow: ScreenRegionOverlayWindow?
    private var activeSourceID: UUID?

    private init() {}

    public var isShowing: Bool {
        overlayWindow != nil
    }

    public func toggle(
        for sourceID: UUID,
        displayID: CGDirectDisplayID?,
        initialRect: NormalizedRect,
        onChange: @escaping (NormalizedRect) -> Void,
        onDismiss: (() -> Void)? = nil
    ) {
        if overlayWindow != nil && activeSourceID == sourceID {
            dismiss()
            return
        }
        show(
            for: sourceID,
            displayID: displayID,
            initialRect: initialRect,
            onChange: onChange,
            onDismiss: onDismiss
        )
    }

    public func show(
        for sourceID: UUID,
        displayID: CGDirectDisplayID?,
        initialRect: NormalizedRect,
        onChange: @escaping (NormalizedRect) -> Void,
        onDismiss: (() -> Void)? = nil
    ) {
        dismiss()

        let screen = Self.resolveScreen(for: displayID) ?? NSScreen.main ?? NSScreen.screens.first
        guard let targetScreen = screen else { return }

        let window = ScreenRegionOverlayWindow(
            contentRect: targetScreen.frame,
            styleMask: [.borderless],
            backing: .buffered,
            defer: false,
            screen: targetScreen
        )
        window.setFrame(targetScreen.frame, display: true)
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = false
        window.level = .screenSaver
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        window.ignoresMouseEvents = false
        window.sharingType = .none

        let canvas = ScreenRegionOverlayView(
            frame: NSRect(origin: .zero, size: targetScreen.frame.size),
            initialRect: initialRect,
            backingScale: targetScreen.backingScaleFactor,
            onChange: onChange,
            onDone: { [weak self] in
                self?.dismiss()
                onDismiss?()
            }
        )
        window.contentView = canvas
        window.makeKeyAndOrderFront(nil)
        window.makeFirstResponder(canvas)

        self.overlayWindow = window
        self.activeSourceID = sourceID
    }

    public func dismiss() {
        overlayWindow?.orderOut(nil)
        overlayWindow = nil
        activeSourceID = nil
    }

    private static func resolveScreen(for displayID: CGDirectDisplayID?) -> NSScreen? {
        let desiredID = displayID ?? CGMainDisplayID()
        for screen in NSScreen.screens {
            if let num = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber,
               CGDirectDisplayID(num.uint32Value) == desiredID {
                return screen
            }
        }
        return NSScreen.screens.first ?? NSScreen.main
    }
}

private final class ScreenRegionOverlayWindow: NSWindow {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

private final class ScreenRegionOverlayView: NSView {
    private enum DragMode {
        case none
        case move
        case drawNew
        case topLeft, top, topRight, right, bottomRight, bottom, bottomLeft, left
    }

    private var normRect: NormalizedRect
    private let backingScale: CGFloat
    private let onChange: (NormalizedRect) -> Void
    private let onDone: () -> Void

    private var dragMode: DragMode = .none
    private var dragStartPoint: NSPoint = .zero
    private var dragStartNormRect: NormalizedRect = .full
    private let handleSize: CGFloat = 12.0
    private let hitTolerance: CGFloat = 14.0

    private let doneButton: NSButton = {
        let btn = NSButton(title: "Done Selecting Region", target: nil, action: nil)
        btn.bezelStyle = .rounded
        btn.controlSize = .large
        btn.keyEquivalent = "\r"
        return btn
    }()

    init(
        frame: NSRect,
        initialRect: NormalizedRect,
        backingScale: CGFloat,
        onChange: @escaping (NormalizedRect) -> Void,
        onDone: @escaping () -> Void
    ) {
        self.normRect = Self.clamped(initialRect)
        self.backingScale = max(1.0, backingScale)
        self.onChange = onChange
        self.onDone = onDone
        super.init(frame: frame)

        doneButton.target = self
        doneButton.action = #selector(handleDoneClicked)
        addSubview(doneButton)
        layoutControls()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) not supported")
    }

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }

    override func layout() {
        super.layout()
        layoutControls()
    }

    @objc private func handleDoneClicked() {
        onDone()
    }

    override func keyDown(with event: NSEvent) {
        // Escape (53) or Return (36) finishes selection cleanly
        if event.keyCode == 53 || event.keyCode == 36 || event.keyCode == 76 {
            onDone()
        } else {
            super.keyDown(with: event)
        }
    }

    private var selectionFrame: NSRect {
        let w = bounds.width
        let h = bounds.height
        return NSRect(
            x: normRect.x * w,
            y: normRect.y * h,
            width: max(30, normRect.width * w),
            height: max(30, normRect.height * h)
        )
    }

    private func layoutControls() {
        doneButton.sizeToFit()
        let btnW = max(180, doneButton.frame.width + 18)
        let btnH = max(32, doneButton.frame.height)
        let sel = selectionFrame
        var x = sel.midX - btnW * 0.5
        var y = sel.maxY + 14
        if y + btnH > bounds.height - 16 {
            y = max(16, sel.minY - btnH - 14)
        }
        x = max(16, min(bounds.width - btnW - 16, x))
        doneButton.frame = NSRect(x: x, y: y, width: btnW, height: btnH)
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }

        let sel = selectionFrame

        // 1. Dark translucent mask OUTSIDE the capture box so the live desktop shines cleanly inside
        let outerPath = CGMutablePath()
        outerPath.addRect(bounds)
        outerPath.addRect(sel)
        ctx.setFillColor(NSColor.black.withAlphaComponent(0.42).cgColor)
        ctx.addPath(outerPath)
        ctx.fillPath(using: .evenOdd)

        // 2. Crisp glowing border + subtle rule-of-thirds guides
        ctx.setStrokeColor(NSColor.systemCyan.cgColor)
        ctx.setLineWidth(2.5)
        ctx.stroke(sel)

        ctx.saveGState()
        ctx.setStrokeColor(NSColor.white.withAlphaComponent(0.28).cgColor)
        ctx.setLineWidth(1.0)
        ctx.setLineDash(phase: 0, lengths: [5, 5])
        ctx.move(to: CGPoint(x: sel.minX + sel.width / 3, y: sel.minY))
        ctx.addLine(to: CGPoint(x: sel.minX + sel.width / 3, y: sel.maxY))
        ctx.move(to: CGPoint(x: sel.minX + sel.width * 2 / 3, y: sel.minY))
        ctx.addLine(to: CGPoint(x: sel.minX + sel.width * 2 / 3, y: sel.maxY))
        ctx.move(to: CGPoint(x: sel.minX, y: sel.minY + sel.height / 3))
        ctx.addLine(to: CGPoint(x: sel.maxX, y: sel.minY + sel.height / 3))
        ctx.move(to: CGPoint(x: sel.minX, y: sel.minY + sel.height * 2 / 3))
        ctx.addLine(to: CGPoint(x: sel.maxX, y: sel.minY + sel.height * 2 / 3))
        ctx.strokePath()
        ctx.restoreGState()

        // 3. 8 interactive corner & edge resize handles
        for pt in handleCenters(for: sel) {
            let rect = NSRect(
                x: pt.x - handleSize * 0.5,
                y: pt.y - handleSize * 0.5,
                width: handleSize,
                height: handleSize
            )
            let path = CGPath(roundedRect: rect, cornerWidth: 3, cornerHeight: 3, transform: nil)
            ctx.setFillColor(NSColor.white.cgColor)
            ctx.addPath(path)
            ctx.fillPath()
            ctx.setStrokeColor(NSColor.systemCyan.cgColor)
            ctx.setLineWidth(2.0)
            ctx.addPath(path)
            ctx.strokePath()
        }

        // 4. Live HUD badge showing pixel size & instructions
        let pxW = Int((sel.width * backingScale).rounded())
        let pxH = Int((sel.height * backingScale).rounded())
        let hudText = "Capture Region: \(pxW) × \(pxH) px  ·  Drag box or corners to crop  ·  Enter / Esc when done" as NSString
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedSystemFont(ofSize: 12, weight: .semibold),
            .foregroundColor: NSColor.white
        ]
        let textSize = hudText.size(withAttributes: attrs)
        let padX: CGFloat = 12
        let padY: CGFloat = 6
        let pillW = textSize.width + padX * 2
        let pillH = textSize.height + padY * 2
        var pillX = sel.midX - pillW * 0.5
        var pillY = sel.minY - pillH - 12
        if pillY < 16 {
            pillY = sel.minY + 12
        }
        pillX = max(16, min(bounds.width - pillW - 16, pillX))
        let pillRect = NSRect(x: pillX, y: pillY, width: pillW, height: pillH)
        let pillPath = CGPath(roundedRect: pillRect, cornerWidth: 8, cornerHeight: 8, transform: nil)
        ctx.setFillColor(NSColor.black.withAlphaComponent(0.78).cgColor)
        ctx.addPath(pillPath)
        ctx.fillPath()
        hudText.draw(at: NSPoint(x: pillX + padX, y: pillY + padY), withAttributes: attrs)
    }

    private func handleCenters(for sel: NSRect) -> [NSPoint] {
        [
            NSPoint(x: sel.minX, y: sel.minY),
            NSPoint(x: sel.midX, y: sel.minY),
            NSPoint(x: sel.maxX, y: sel.minY),
            NSPoint(x: sel.maxX, y: sel.midY),
            NSPoint(x: sel.maxX, y: sel.maxY),
            NSPoint(x: sel.midX, y: sel.maxY),
            NSPoint(x: sel.minX, y: sel.maxY),
            NSPoint(x: sel.minX, y: sel.midY)
        ]
    }

    private func hitTestDragMode(at pt: NSPoint) -> DragMode {
        let sel = selectionFrame
        let tol = hitTolerance

        let nearL = abs(pt.x - sel.minX) <= tol
        let nearR = abs(pt.x - sel.maxX) <= tol
        let nearT = abs(pt.y - sel.minY) <= tol
        let nearB = abs(pt.y - sel.maxY) <= tol
        let inX = pt.x >= sel.minX - tol && pt.x <= sel.maxX + tol
        let inY = pt.y >= sel.minY - tol && pt.y <= sel.maxY + tol

        if nearL && nearT { return .topLeft }
        if nearR && nearT { return .topRight }
        if nearR && nearB { return .bottomRight }
        if nearL && nearB { return .bottomLeft }
        if nearT && inX { return .top }
        if nearB && inX { return .bottom }
        if nearL && inY { return .left }
        if nearR && inY { return .right }
        if sel.contains(pt) { return .move }
        return .drawNew
    }

    override func mouseDown(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        if doneButton.frame.contains(pt) {
            super.mouseDown(with: event)
            return
        }
        dragStartPoint = pt
        dragStartNormRect = normRect
        dragMode = hitTestDragMode(at: pt)
    }

    override func mouseDragged(with event: NSEvent) {
        guard dragMode != .none, bounds.width > 1, bounds.height > 1 else { return }
        let pt = convert(event.locationInWindow, from: nil)
        let dx = Double((pt.x - dragStartPoint.x) / bounds.width)
        let dy = Double((pt.y - dragStartPoint.y) / bounds.height)

        var x = dragStartNormRect.x
        var y = dragStartNormRect.y
        var w = dragStartNormRect.width
        var h = dragStartNormRect.height
        let minSpan = 0.05

        switch dragMode {
        case .move:
            x = max(0, min(1.0 - w, x + dx))
            y = max(0, min(1.0 - h, y + dy))

        case .drawNew:
            let x0 = Double(max(0, min(bounds.width, dragStartPoint.x)) / bounds.width)
            let y0 = Double(max(0, min(bounds.height, dragStartPoint.y)) / bounds.height)
            let x1 = Double(max(0, min(bounds.width, pt.x)) / bounds.width)
            let y1 = Double(max(0, min(bounds.height, pt.y)) / bounds.height)
            x = min(x0, x1)
            y = min(y0, y1)
            w = max(minSpan, abs(x1 - x0))
            h = max(minSpan, abs(y1 - y0))

        case .topLeft:
            let newX = max(0, min(x + w - minSpan, x + dx))
            let newY = max(0, min(y + h - minSpan, y + dy))
            w = (x + w) - newX
            h = (y + h) - newY
            x = newX
            y = newY

        case .top:
            let newY = max(0, min(y + h - minSpan, y + dy))
            h = (y + h) - newY
            y = newY

        case .topRight:
            let newY = max(0, min(y + h - minSpan, y + dy))
            h = (y + h) - newY
            y = newY
            w = max(minSpan, min(1.0 - x, w + dx))

        case .right:
            w = max(minSpan, min(1.0 - x, w + dx))

        case .bottomRight:
            w = max(minSpan, min(1.0 - x, w + dx))
            h = max(minSpan, min(1.0 - y, h + dy))

        case .bottom:
            h = max(minSpan, min(1.0 - y, h + dy))

        case .bottomLeft:
            let newX = max(0, min(x + w - minSpan, x + dx))
            w = (x + w) - newX
            x = newX
            h = max(minSpan, min(1.0 - y, h + dy))

        case .left:
            let newX = max(0, min(x + w - minSpan, x + dx))
            w = (x + w) - newX
            x = newX

        case .none:
            break
        }

        let updated = Self.clamped(NormalizedRect(x: x, y: y, width: w, height: h))
        normRect = updated
        layoutControls()
        needsDisplay = true
        onChange(updated)
    }

    override func mouseUp(with event: NSEvent) {
        dragMode = .none
    }

    private static func clamped(_ r: NormalizedRect) -> NormalizedRect {
        let w = max(0.05, min(1.0, r.width))
        let h = max(0.05, min(1.0, r.height))
        let x = max(0.0, min(1.0 - w, r.x))
        let y = max(0.0, min(1.0 - h, r.y))
        return NormalizedRect(x: x, y: y, width: w, height: h)
    }
}
