import Foundation
import CoreImage
import CoreGraphics
import CoreText
import CoreVideo
import ImageIO
import PrismCamCore

/// Renders interactive whiteboards (5 background styles + 7 vector drawing tools)
/// and live broadcast overlays (annotations, 6 lower-third styles with enter/exit animation,
/// static text boxes & horizontal marquee tickers, clocks/timers, and watermarks).
public final class OverlayAndWhiteboardRenderer {
    private struct WhiteboardBgCacheKey: Hashable {
        let style: WhiteboardBackgroundStyle
        let width: Int
        let height: Int
    }

    private struct ClockFormatterKey: Hashable {
        let mode: ClockOverlayMode
        let use24Hour: Bool
        let showSeconds: Bool
    }

    private struct StaticOverlayCacheKey: Equatable {
        let width: Int
        let height: Int
        let annotationEnabled: Bool
        let annotations: [DrawingStroke]
        let activeLowerThird: LowerThirdConfig?
        let lowerThirdProgressStep: Int
        let activeTexts: [TextOverlayItem]
        let clockEnabled: Bool
        let clockFormattedText: String
        let clockAlertBucket: Int
        let clockStylePosition: NormalizedPoint
        let clockFontSize: Double
        let clockTextColor: RGBA
        let clockBackgroundColor: RGBA
        let watermark: WatermarkConfig
    }

    private let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
    private let lock = NSLock()

    // Caches
    private var whiteboardBgCache: [WhiteboardBgCacheKey: CIImage] = [:]
    private var cachedWhiteboardKey: (style: WhiteboardBackgroundStyle, strokes: [DrawingStroke], width: Int, height: Int)?
    private var cachedWhiteboardImage: CIImage?
    private struct OverlaySurfaceSizeKey: Hashable {
        let width: Int
        let height: Int
    }

    /// GPU-completion-fenced lease for a pooled IOSurface overlay `CVPixelBuffer`.
    /// Call `release()` from the Metal command buffer completion handler (or let `deinit` release it).
    public final class OverlayBufferLease: @unchecked Sendable {
        public let pixelBuffer: CVPixelBuffer
        private let releaseLock = NSLock()
        private var onRelease: (() -> Void)?

        init(pixelBuffer: CVPixelBuffer, onRelease: @escaping () -> Void) {
            self.pixelBuffer = pixelBuffer
            self.onRelease = onRelease
        }

        public func release() {
            releaseLock.lock()
            let cb = onRelease
            onRelease = nil
            releaseLock.unlock()
            cb?()
        }

        deinit {
            release()
        }
    }

    private final class OverlaySurfaceRing {
        let buffers: [CVPixelBuffer]
        var inUseCounts: [Int]
        var staticCacheKey: StaticOverlayCacheKey?
        var staticBufferIndex: Int?
        var nextSearchIndex: Int = 0
        init(buffers: [CVPixelBuffer]) {
            self.buffers = buffers
            self.inUseCounts = Array(repeating: 0, count: buffers.count)
        }
    }

    private var cachedOverlayKey: StaticOverlayCacheKey?
    private var cachedOverlayImage: CIImage?
    private var cachedOverlayCGImage: CGImage?
    private var overlaySurfaceRings: [OverlaySurfaceSizeKey: OverlaySurfaceRing] = [:]
    private var overlaySurfaceRingOrder: [OverlaySurfaceSizeKey] = []
    private static let maxOverlaySurfaceSizes = 2
    private var watermarkImageCache: [String: CGImage] = [:]
    private var clockFormatters: [ClockFormatterKey: DateFormatter] = [:]

    // Smooth enter/exit animation state for Lower Thirds
    private var hasObservedLowerThird = false
    private var lowerThirdProgress: Double = 0.0
    private var lastElapsedTime: Double?
    private var lastVisibleLowerThird: LowerThirdConfig?

    public init() {}

    /// Resets animation state & image caches.
    public func resetState() {
        lock.lock()
        defer { lock.unlock() }
        hasObservedLowerThird = false
        lowerThirdProgress = 0
        lastElapsedTime = nil
        lastVisibleLowerThird = nil
        cachedWhiteboardKey = nil
        cachedWhiteboardImage = nil
        cachedOverlayKey = nil
        cachedOverlayImage = nil
        cachedOverlayCGImage = nil
        overlaySurfaceRings.removeAll()
        overlaySurfaceRingOrder.removeAll()
    }

    // MARK: - Interactive Whiteboard Rendering

    /// Renders a whiteboard background (clean white, dark slate, engineering grid, dot grid,
    /// or transparent) composited with all vector strokes (including clear-blend eraser).
    public func renderWhiteboard(
        style: WhiteboardBackgroundStyle,
        strokes: [DrawingStroke],
        size: CGSize
    ) -> CIImage {
        let w = max(2, Int(size.width.rounded()))
        let h = max(2, Int(size.height.rounded()))
        let rect = CGRect(x: 0, y: 0, width: w, height: h)

        lock.lock()
        if let key = cachedWhiteboardKey,
           key.style == style && key.width == w && key.height == h && key.strokes == strokes,
           let cached = cachedWhiteboardImage {
            lock.unlock()
            return cached
        }
        lock.unlock()

        let bg = whiteboardBackground(style: style, width: w, height: h)

        let result: CIImage
        if strokes.isEmpty {
            result = bg
        } else if let inkCG = renderStrokeLayer(strokes: strokes, width: w, height: h) {
            let inkCI = CIImage(cgImage: inkCG)
            if style == .transparent {
                result = inkCI.cropped(to: rect)
            } else {
                result = inkCI.composited(over: bg).cropped(to: rect)
            }
        } else {
            result = bg
        }

        lock.lock()
        cachedWhiteboardKey = (style: style, strokes: strokes, width: w, height: h)
        cachedWhiteboardImage = result
        lock.unlock()

        return result
    }

    // MARK: - Full Broadcast Overlay Stack Rendering

    /// Lightweight O(1) check returning whether any overlay element (annotations, active lower third,
    /// enabled text/ticker, clock, or watermark) would draw on this frame — avoids CPU rasterization
    /// and enables Tier-0 direct passthrough without touching IOSurface pools.
    public func hasActiveOverlay(_ overlays: OverlayStack, elapsedTime: Double) -> Bool {
        if overlays.annotationEnabled && !overlays.annotations.isEmpty { return true }
        if overlays.clock.enabled { return true }
        if overlays.watermark.enabled && (!(overlays.watermark.imagePath?.isEmpty ?? true) || !overlays.watermark.textFallback.isEmpty) {
            return true
        }
        if overlays.textItems.contains(where: { $0.enabled && !$0.text.isEmpty }) { return true }
        if overlays.lowerThird.enabled { return true }
        lock.lock()
        let ltStillAnimating = lowerThirdProgress > 0.001 && lastVisibleLowerThird != nil
        lock.unlock()
        return ltStillAnimating
    }

    /// Renders active broadcast overlays directly into a GPU-fenced 3-buffer IOSurface `CVPixelBuffer`
    /// (`32BGRA`, Metal-compatible) for zero-copy GPU compositing in `MetalFastCompositor`.
    /// Convenience wrapper returning the `CVPixelBuffer` directly (for synchronous callers/tests).
    public func renderOverlaysPixelBuffer(
        _ overlays: OverlayStack,
        size: CGSize,
        elapsedTime: Double
    ) -> CVPixelBuffer? {
        guard let lease = renderOverlaysPixelBufferWithLease(overlays, size: size, elapsedTime: elapsedTime) else {
            return nil
        }
        let pb = lease.pixelBuffer
        lease.release()
        return pb
    }

    /// Renders active broadcast overlays directly into a GPU-fenced 3-buffer IOSurface `CVPixelBuffer`
    /// keyed per canvas size (so Program and Studio Preview never thrash a single slot), returning an
    /// `OverlayBufferLease` whose `release()` MUST be invoked once the GPU command buffer finishes reading.
    public func renderOverlaysPixelBufferWithLease(
        _ overlays: OverlayStack,
        size: CGSize,
        elapsedTime: Double
    ) -> OverlayBufferLease? {
        let w = max(2, Int(size.width.rounded()))
        let h = max(2, Int(size.height.rounded()))
        let canvasSize = CGSize(width: w, height: h)
        let sizeKey = OverlaySurfaceSizeKey(width: w, height: h)

        let (ltProgress, activeLowerThird) = advanceLowerThirdAnimation(
            config: overlays.lowerThird,
            elapsedTime: elapsedTime
        )

        let hasAnnotations = overlays.annotationEnabled && !overlays.annotations.isEmpty
        let hasLowerThird = ltProgress > 0.001 && activeLowerThird != nil
        let activeTexts = overlays.textItems.filter { $0.enabled && !$0.text.isEmpty }
        let hasClock = overlays.clock.enabled
        let hasWatermark = overlays.watermark.enabled && (
            !(overlays.watermark.imagePath?.isEmpty ?? true) || !overlays.watermark.textFallback.isEmpty
        )

        guard hasAnnotations || hasLowerThird || !activeTexts.isEmpty || hasClock || hasWatermark else {
            return nil
        }

        let hasAnimatedTicker = activeTexts.contains(where: { $0.isScrollingTicker })
        var staticKey: StaticOverlayCacheKey?
        if !hasAnimatedTicker {
            let clockText = hasClock ? formatClockString(overlays.clock) : ""
            let clockAlertBucket: Int
            if hasClock && overlays.clock.mode == .countdown {
                if overlays.clock.countdownRemainingSeconds <= 0.001 {
                    clockAlertBucket = 2
                } else if overlays.clock.countdownRemainingSeconds <= 10.0 {
                    clockAlertBucket = 1
                } else {
                    clockAlertBucket = 0
                }
            } else {
                clockAlertBucket = 0
            }

            let candidateKey = StaticOverlayCacheKey(
                width: w,
                height: h,
                annotationEnabled: hasAnnotations,
                annotations: hasAnnotations ? overlays.annotations : [],
                activeLowerThird: hasLowerThird ? activeLowerThird : nil,
                lowerThirdProgressStep: hasLowerThird ? Int((ltProgress * 1000.0).rounded()) : 0,
                activeTexts: activeTexts,
                clockEnabled: hasClock,
                clockFormattedText: clockText,
                clockAlertBucket: clockAlertBucket,
                clockStylePosition: overlays.clock.position,
                clockFontSize: overlays.clock.fontSize,
                clockTextColor: overlays.clock.textColor,
                clockBackgroundColor: overlays.clock.backgroundColor,
                watermark: hasWatermark ? overlays.watermark : WatermarkConfig(enabled: false)
            )
            staticKey = candidateKey

            lock.lock()
            if let ring = overlaySurfaceRings[sizeKey],
               ring.staticCacheKey == candidateKey,
               let idx = ring.staticBufferIndex,
               ring.buffers.indices.contains(idx) {
                ring.inUseCounts[idx] += 1
                let cachedPB = ring.buffers[idx]
                lock.unlock()
                return OverlayBufferLease(pixelBuffer: cachedPB) { [weak self, weak ring] in
                    guard let self, let ring else { return }
                    self.lock.lock()
                    if ring.inUseCounts.indices.contains(idx) {
                        ring.inUseCounts[idx] = max(0, ring.inUseCounts[idx] - 1)
                    }
                    self.lock.unlock()
                }
            }
            lock.unlock()
        }

        guard let acquired = acquireOverlayIOSurfaceSlot(width: w, height: h) else {
            return nil
        }
        let pixelBuffer = acquired.pixelBuffer
        var drawingSucceeded = false
        defer {
            if !drawingSucceeded {
                acquired.releaseSlot()
            }
        }

        guard CVPixelBufferLockBaseAddress(pixelBuffer, []) == kCVReturnSuccess else {
            return nil
        }
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, []) }

        guard let baseAddr = CVPixelBufferGetBaseAddress(pixelBuffer) else {
            return nil
        }
        let bytesPerRow = CVPixelBufferGetBytesPerRow(pixelBuffer)
        let bitmapInfo = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue

        guard let ctx = CGContext(
            data: baseAddr,
            width: w,
            height: h,
            bitsPerComponent: 8,
            bytesPerRow: bytesPerRow,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ) else {
            return nil
        }

        ctx.clear(CGRect(x: 0, y: 0, width: w, height: h))
        ctx.setAllowsAntialiasing(true)
        ctx.setShouldAntialias(true)
        ctx.setAllowsFontSmoothing(true)
        ctx.setShouldSmoothFonts(true)
        ctx.translateBy(x: 0, y: CGFloat(h))
        ctx.scaleBy(x: 1, y: -1)

        if hasAnnotations, let inkCG = renderStrokeLayer(strokes: overlays.annotations, width: w, height: h) {
            drawCGImage(inkCG, in: ctx, rect: CGRect(origin: .zero, size: canvasSize))
        }
        if hasLowerThird, let lt = activeLowerThird {
            drawLowerThird(lt, progress: ltProgress, in: ctx, canvasSize: canvasSize)
        }
        for item in activeTexts {
            drawTextOverlay(item, elapsedTime: elapsedTime, in: ctx, canvasSize: canvasSize)
        }
        if hasClock {
            drawClockOverlay(overlays.clock, in: ctx, canvasSize: canvasSize)
        }
        if hasWatermark {
            drawWatermark(overlays.watermark, in: ctx, canvasSize: canvasSize)
        }

        lock.lock()
        if let ring = acquired.ring, let slotIndex = acquired.slotIndex {
            if let staticKey {
                ring.staticCacheKey = staticKey
                ring.staticBufferIndex = slotIndex
            } else {
                ring.staticCacheKey = nil
                ring.staticBufferIndex = nil
            }
        }
        lock.unlock()
        drawingSucceeded = true
        return OverlayBufferLease(pixelBuffer: pixelBuffer, onRelease: acquired.releaseSlot)
    }

    private func makeSingleOverlayIOSurface(width: Int, height: Int) -> CVPixelBuffer? {
        let attrs: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: width,
            kCVPixelBufferHeightKey as String: height,
            kCVPixelBufferCGImageCompatibilityKey as String: true,
            kCVPixelBufferCGBitmapContextCompatibilityKey as String: true,
            kCVPixelBufferMetalCompatibilityKey as String: true,
            kCVPixelBufferIOSurfacePropertiesKey as String: [:]
        ]
        var pbOpt: CVPixelBuffer?
        guard CVPixelBufferCreate(kCFAllocatorDefault, width, height, kCVPixelFormatType_32BGRA, attrs as CFDictionary, &pbOpt) == kCVReturnSuccess else {
            return nil
        }
        return pbOpt
    }

    private func acquireOverlayIOSurfaceSlot(
        width: Int,
        height: Int
    ) -> (pixelBuffer: CVPixelBuffer, ring: OverlaySurfaceRing?, slotIndex: Int?, releaseSlot: () -> Void)? {
        let key = OverlaySurfaceSizeKey(width: width, height: height)
        lock.lock()
        if let ring = overlaySurfaceRings[key], !ring.buffers.isEmpty {
            let count = ring.buffers.count
            var chosenIndex: Int?
            for offset in 0..<count {
                let candidate = (ring.nextSearchIndex + offset) % count
                if ring.inUseCounts[candidate] == 0 {
                    chosenIndex = candidate
                    break
                }
            }
            if overlaySurfaceRingOrder.last != key {
                overlaySurfaceRingOrder.removeAll { $0 == key }
                overlaySurfaceRingOrder.append(key)
            }
            if let idx = chosenIndex {
                ring.inUseCounts[idx] = 1
                ring.nextSearchIndex = (idx + 1) % count
                if ring.staticBufferIndex == idx {
                    ring.staticCacheKey = nil
                    ring.staticBufferIndex = nil
                }
                let pb = ring.buffers[idx]
                lock.unlock()
                return (pb, ring, idx, { [weak self, weak ring] in
                    guard let self, let ring else { return }
                    self.lock.lock()
                    if ring.inUseCounts.indices.contains(idx) {
                        ring.inUseCounts[idx] = max(0, ring.inUseCounts[idx] - 1)
                    }
                    self.lock.unlock()
                })
            }
            lock.unlock()
            // All 3 ring buffers are actively being read by the GPU — allocate a clean transient buffer instead of tearing!
            if let overflowPB = makeSingleOverlayIOSurface(width: width, height: height) {
                return (overflowPB, nil, nil, {})
            }
            return nil
        }
        lock.unlock()

        var created: [CVPixelBuffer] = []
        created.reserveCapacity(3)
        for _ in 0..<3 {
            if let pb = makeSingleOverlayIOSurface(width: width, height: height) {
                created.append(pb)
            }
        }
        guard !created.isEmpty else { return nil }

        let ring = OverlaySurfaceRing(buffers: created)
        ring.inUseCounts[0] = 1
        ring.nextSearchIndex = created.count > 1 ? 1 : 0

        lock.lock()
        overlaySurfaceRings[key] = ring
        overlaySurfaceRingOrder.removeAll { $0 == key }
        overlaySurfaceRingOrder.append(key)
        while overlaySurfaceRingOrder.count > Self.maxOverlaySurfaceSizes, let oldest = overlaySurfaceRingOrder.first {
            overlaySurfaceRingOrder.removeFirst()
            overlaySurfaceRings.removeValue(forKey: oldest)
        }
        lock.unlock()
        return (created[0], ring, 0, { [weak self, weak ring] in
            guard let self, let ring else { return }
            self.lock.lock()
            if !ring.inUseCounts.isEmpty {
                ring.inUseCounts[0] = max(0, ring.inUseCounts[0] - 1)
            }
            self.lock.unlock()
        })
    }

    /// Returns the rendered overlay stack as a `CGImage` (reusing the static cache when unchanged)
    /// for zero-CoreImage upload into `MetalFastCompositor`.
    public func renderOverlaysCGImage(
        _ overlays: OverlayStack,
        size: CGSize,
        elapsedTime: Double
    ) -> CGImage? {
        guard renderOverlays(overlays, size: size, elapsedTime: elapsedTime) != nil else {
            return nil
        }
        lock.lock()
        let cg = cachedOverlayCGImage
        lock.unlock()
        return cg
    }

    /// Renders the active `OverlayStack` in broadcast z-order:
    /// 1. Live on-screen annotations, 2. Lower third (with enter/exit animation),
    /// 3. Static text & marquee tickers, 4. Clock / countdown / stopwatch, 5. Watermark.
    /// Returns `nil` when nothing in the overlay stack is visible.
    public func renderOverlays(
        _ overlays: OverlayStack,
        size: CGSize,
        elapsedTime: Double
    ) -> CIImage? {
        let w = max(2, Int(size.width.rounded()))
        let h = max(2, Int(size.height.rounded()))
        let canvasSize = CGSize(width: w, height: h)

        // Update lower third enter/exit animation progress
        let (ltProgress, activeLowerThird) = advanceLowerThirdAnimation(
            config: overlays.lowerThird,
            elapsedTime: elapsedTime
        )

        let hasAnnotations = overlays.annotationEnabled && !overlays.annotations.isEmpty
        let hasLowerThird = ltProgress > 0.001 && activeLowerThird != nil
        let activeTexts = overlays.textItems.filter { $0.enabled && !$0.text.isEmpty }
        let hasClock = overlays.clock.enabled
        let hasWatermark = overlays.watermark.enabled && (
            !(overlays.watermark.imagePath?.isEmpty ?? true) || !overlays.watermark.textFallback.isEmpty
        )

        guard hasAnnotations || hasLowerThird || !activeTexts.isEmpty || hasClock || hasWatermark else {
            return nil
        }

        // Fast static overlay cache: skips 8–33 MB CGContext bitmap rasterization per frame whenever
        // no scrolling marquee ticker is active and static overlays / clock display text haven't changed.
        let hasAnimatedTicker = activeTexts.contains(where: { $0.isScrollingTicker })
        var staticKey: StaticOverlayCacheKey?
        if !hasAnimatedTicker {
            let clockText = hasClock ? formatClockString(overlays.clock) : ""
            let clockAlertBucket: Int
            if hasClock && overlays.clock.mode == .countdown {
                if overlays.clock.countdownRemainingSeconds <= 0.001 {
                    clockAlertBucket = 2
                } else if overlays.clock.countdownRemainingSeconds <= 10.0 {
                    clockAlertBucket = 1
                } else {
                    clockAlertBucket = 0
                }
            } else {
                clockAlertBucket = 0
            }

            let candidateKey = StaticOverlayCacheKey(
                width: w,
                height: h,
                annotationEnabled: hasAnnotations,
                annotations: hasAnnotations ? overlays.annotations : [],
                activeLowerThird: hasLowerThird ? activeLowerThird : nil,
                lowerThirdProgressStep: hasLowerThird ? Int((ltProgress * 1000.0).rounded()) : 0,
                activeTexts: activeTexts,
                clockEnabled: hasClock,
                clockFormattedText: clockText,
                clockAlertBucket: clockAlertBucket,
                clockStylePosition: overlays.clock.position,
                clockFontSize: overlays.clock.fontSize,
                clockTextColor: overlays.clock.textColor,
                clockBackgroundColor: overlays.clock.backgroundColor,
                watermark: hasWatermark ? overlays.watermark : WatermarkConfig(enabled: false)
            )
            staticKey = candidateKey

            lock.lock()
            if cachedOverlayKey == candidateKey, let cached = cachedOverlayImage {
                lock.unlock()
                return cached
            }
            lock.unlock()
        }

        guard let ctx = makeFlippedContext(width: w, height: h) else {
            return nil
        }

        // 1. On-screen annotations (drawn on isolated ink layer so eraser never erases other overlays)
        if hasAnnotations, let inkCG = renderStrokeLayer(strokes: overlays.annotations, width: w, height: h) {
            drawCGImage(inkCG, in: ctx, rect: CGRect(origin: .zero, size: canvasSize))
        }

        // 2. Lower Third Broadcast Graphics (all 6 styles)
        if hasLowerThird, let lt = activeLowerThird {
            drawLowerThird(lt, progress: ltProgress, in: ctx, canvasSize: canvasSize)
        }

        // 3. Text Overlay Items (static & scrolling marquee tickers)
        for item in activeTexts {
            drawTextOverlay(item, elapsedTime: elapsedTime, in: ctx, canvasSize: canvasSize)
        }

        // 4. Clock / Date / Countdown / Stopwatch
        if hasClock {
            drawClockOverlay(overlays.clock, in: ctx, canvasSize: canvasSize)
        }

        // 5. Watermark (cached custom image or optional fallback text)
        if hasWatermark {
            drawWatermark(overlays.watermark, in: ctx, canvasSize: canvasSize)
        }

        guard let cgImage = ctx.makeImage() else { return nil }
        let resultCI = CIImage(cgImage: cgImage)
        lock.lock()
        cachedOverlayCGImage = cgImage
        if let staticKey {
            cachedOverlayKey = staticKey
            cachedOverlayImage = resultCI
        } else {
            cachedOverlayKey = nil
            cachedOverlayImage = nil
        }
        lock.unlock()
        return resultCI
    }

    // MARK: - Whiteboard Backgrounds

    private func whiteboardBackground(style: WhiteboardBackgroundStyle, width: Int, height: Int) -> CIImage {
        let rect = CGRect(x: 0, y: 0, width: width, height: height)
        if style == .transparent {
            return CIImage.clear.cropped(to: rect)
        }

        let key = WhiteboardBgCacheKey(style: style, width: width, height: height)
        lock.lock()
        if let cached = whiteboardBgCache[key] {
            lock.unlock()
            return cached
        }
        lock.unlock()

        guard let ctx = makeFlippedContext(width: width, height: height) else {
            return CIImage(color: .white).cropped(to: rect)
        }

        let size = CGSize(width: width, height: height)
        let scale = size.height / 1080.0

        switch style {
        case .cleanWhite:
            ctx.setFillColor(CGColor(red: 0.985, green: 0.988, blue: 0.992, alpha: 1))
            ctx.fill(rect)

        case .darkChalk:
            ctx.setFillColor(CGColor(red: 0.10, green: 0.12, blue: 0.15, alpha: 1))
            ctx.fill(rect)
            if let grad = CGGradient(
                colorsSpace: colorSpace,
                colors: [
                    CGColor(red: 0.16, green: 0.19, blue: 0.24, alpha: 0.55),
                    CGColor(red: 0.06, green: 0.07, blue: 0.10, alpha: 0.45)
                ] as CFArray,
                locations: [0, 1]
            ) {
                let center = CGPoint(x: size.width * 0.5, y: size.height * 0.5)
                ctx.drawRadialGradient(
                    grad,
                    startCenter: center,
                    startRadius: 0,
                    endCenter: center,
                    endRadius: max(size.width, size.height) * 0.65,
                    options: [.drawsAfterEndLocation]
                )
            }

        case .gridPaper:
            ctx.setFillColor(CGColor(red: 0.968, green: 0.978, blue: 0.988, alpha: 1))
            ctx.fill(rect)

            let minorStep = max(12.0, 32.0 * scale)
            let majorEvery = 5

            ctx.setLineWidth(max(0.75, 1.0 * scale))
            ctx.setStrokeColor(CGColor(red: 0.78, green: 0.85, blue: 0.92, alpha: 0.55))
            var x: CGFloat = 0
            var col = 0
            while x <= size.width {
                if col % majorEvery != 0 {
                    ctx.move(to: CGPoint(x: x, y: 0))
                    ctx.addLine(to: CGPoint(x: x, y: size.height))
                }
                x += minorStep
                col += 1
            }
            var y: CGFloat = 0
            var row = 0
            while y <= size.height {
                if row % majorEvery != 0 {
                    ctx.move(to: CGPoint(x: 0, y: y))
                    ctx.addLine(to: CGPoint(x: size.width, y: y))
                }
                y += minorStep
                row += 1
            }
            ctx.strokePath()

            // Major grid lines
            ctx.setLineWidth(max(1.0, 1.5 * scale))
            ctx.setStrokeColor(CGColor(red: 0.60, green: 0.72, blue: 0.85, alpha: 0.72))
            x = 0
            col = 0
            while x <= size.width {
                if col % majorEvery == 0 {
                    ctx.move(to: CGPoint(x: x, y: 0))
                    ctx.addLine(to: CGPoint(x: x, y: size.height))
                }
                x += minorStep
                col += 1
            }
            y = 0
            row = 0
            while y <= size.height {
                if row % majorEvery == 0 {
                    ctx.move(to: CGPoint(x: 0, y: y))
                    ctx.addLine(to: CGPoint(x: size.width, y: y))
                }
                y += minorStep
                row += 1
            }
            ctx.strokePath()

        case .dotGrid:
            ctx.setFillColor(CGColor(red: 0.976, green: 0.975, blue: 0.968, alpha: 1))
            ctx.fill(rect)

            let step = max(14.0, 36.0 * scale)
            let dotR = max(1.2, 2.0 * scale)
            ctx.setFillColor(CGColor(red: 0.58, green: 0.62, blue: 0.68, alpha: 0.62))

            var y = step * 0.5
            while y < size.height {
                var x = step * 0.5
                while x < size.width {
                    ctx.fillEllipse(in: CGRect(x: x - dotR, y: y - dotR, width: dotR * 2, height: dotR * 2))
                    x += step
                }
                y += step
            }

        case .transparent:
            break
        }

        let image = ctx.makeImage().map { CIImage(cgImage: $0) } ?? CIImage(color: .white).cropped(to: rect)
        lock.lock()
        if whiteboardBgCache.count > 16 {
            whiteboardBgCache.removeAll()
        }
        whiteboardBgCache[key] = image
        lock.unlock()
        return image
    }

    // MARK: - Vector Drawing Engine (All 7 DrawingToolKind Tools)

    private func renderStrokeLayer(strokes: [DrawingStroke], width: Int, height: Int) -> CGImage? {
        guard let ctx = makeFlippedContext(width: width, height: height) else { return nil }
        let size = CGSize(width: width, height: height)
        let scale = size.height / 1080.0

        for stroke in strokes {
            guard !stroke.points.isEmpty else { continue }
            let pts = stroke.points.map { CGPoint(x: $0.x * size.width, y: $0.y * size.height) }
            let lineWidth = max(1.5, CGFloat(stroke.lineWidth) * scale)

            ctx.saveGState()
            ctx.setLineCap(.round)
            ctx.setLineJoin(.round)

            switch stroke.tool {
            case .pen:
                ctx.setStrokeColor(stroke.color.cgColor)
                ctx.setFillColor(stroke.color.cgColor)
                ctx.setLineWidth(lineWidth)
                drawSmoothFreehand(pts, lineWidth: lineWidth, in: ctx)

            case .highlighter:
                let hiWidth = lineWidth * 2.6
                let hiAlpha = min(max(stroke.color.a, 0.15), 0.36)
                // Transparency layer prevents self-overlap darkening within a single highlight stroke
                ctx.setAlpha(CGFloat(hiAlpha))
                ctx.beginTransparencyLayer(auxiliaryInfo: nil)
                let opaqueColor = CGColor(red: stroke.color.r, green: stroke.color.g, blue: stroke.color.b, alpha: 1.0)
                ctx.setStrokeColor(opaqueColor)
                ctx.setFillColor(opaqueColor)
                ctx.setLineWidth(hiWidth)
                ctx.setLineCap(.round)
                drawSmoothFreehand(pts, lineWidth: hiWidth, in: ctx)
                ctx.endTransparencyLayer()

            case .line:
                if let start = pts.first, let end = pts.last {
                    ctx.setStrokeColor(stroke.color.cgColor)
                    ctx.setLineWidth(lineWidth)
                    ctx.beginPath()
                    ctx.move(to: start)
                    ctx.addLine(to: end)
                    ctx.strokePath()
                }

            case .arrow:
                if let start = pts.first, let end = pts.last {
                    drawArrow(from: start, to: end, color: stroke.color.cgColor, lineWidth: lineWidth, scale: scale, in: ctx)
                }

            case .rectangle:
                if let start = pts.first, let end = pts.last {
                    let shapeRect = CGRect(
                        x: min(start.x, end.x),
                        y: min(start.y, end.y),
                        width: abs(end.x - start.x),
                        height: abs(end.y - start.y)
                    )
                    ctx.setStrokeColor(stroke.color.cgColor)
                    ctx.setLineWidth(lineWidth)
                    ctx.setLineJoin(.miter)
                    ctx.stroke(shapeRect)
                }

            case .ellipse:
                if let start = pts.first, let end = pts.last {
                    let shapeRect = CGRect(
                        x: min(start.x, end.x),
                        y: min(start.y, end.y),
                        width: abs(end.x - start.x),
                        height: abs(end.y - start.y)
                    )
                    ctx.setStrokeColor(stroke.color.cgColor)
                    ctx.setLineWidth(lineWidth)
                    ctx.strokeEllipse(in: shapeRect)
                }

            case .eraser:
                let eraserWidth = lineWidth * 2.2
                ctx.setBlendMode(.clear)
                ctx.setStrokeColor(CGColor(red: 0, green: 0, blue: 0, alpha: 1))
                ctx.setFillColor(CGColor(red: 0, green: 0, blue: 0, alpha: 1))
                ctx.setLineWidth(eraserWidth)
                drawSmoothFreehand(pts, lineWidth: eraserWidth, in: ctx)
            }

            ctx.restoreGState()
        }

        return ctx.makeImage()
    }

    private func drawSmoothFreehand(_ pts: [CGPoint], lineWidth: CGFloat, in ctx: CGContext) {
        if pts.count == 1 {
            let p = pts[0]
            let r = lineWidth * 0.5
            ctx.fillEllipse(in: CGRect(x: p.x - r, y: p.y - r, width: lineWidth, height: lineWidth))
            return
        }
        if pts.count == 2 {
            ctx.beginPath()
            ctx.move(to: pts[0])
            ctx.addLine(to: pts[1])
            ctx.strokePath()
            return
        }

        ctx.beginPath()
        ctx.move(to: pts[0])
        for i in 1..<(pts.count - 1) {
            let mid = CGPoint(
                x: (pts[i].x + pts[i + 1].x) * 0.5,
                y: (pts[i].y + pts[i + 1].y) * 0.5
            )
            ctx.addQuadCurve(to: mid, control: pts[i])
        }
        if let last = pts.last {
            ctx.addLine(to: last)
        }
        ctx.strokePath()
    }

    private func drawArrow(
        from start: CGPoint,
        to end: CGPoint,
        color: CGColor,
        lineWidth: CGFloat,
        scale: CGFloat,
        in ctx: CGContext
    ) {
        let dx = end.x - start.x
        let dy = end.y - start.y
        let length = hypot(dx, dy)
        guard length > 1.0 else {
            let r = lineWidth * 0.5
            ctx.setFillColor(color)
            ctx.fillEllipse(in: CGRect(x: start.x - r, y: start.y - r, width: lineWidth, height: lineWidth))
            return
        }

        let angle = atan2(dy, dx)
        let headLength = min(length * 0.55, max(lineWidth * 3.6, 20.0 * scale))
        let headHalfAngle: CGFloat = .pi / 6.2 // ~29 degrees

        // Shorten shaft slightly so rounded shaft end tucks cleanly inside the arrowhead
        let shaftEnd = CGPoint(
            x: end.x - cos(angle) * (headLength * 0.62),
            y: end.y - sin(angle) * (headLength * 0.62)
        )

        ctx.setStrokeColor(color)
        ctx.setLineWidth(lineWidth)
        ctx.beginPath()
        ctx.move(to: start)
        ctx.addLine(to: shaftEnd)
        ctx.strokePath()

        // Crisp filled angled arrowhead
        let wing1 = CGPoint(
            x: end.x - headLength * cos(angle - headHalfAngle),
            y: end.y - headLength * sin(angle - headHalfAngle)
        )
        let wing2 = CGPoint(
            x: end.x - headLength * cos(angle + headHalfAngle),
            y: end.y - headLength * sin(angle + headHalfAngle)
        )
        let notch = CGPoint(
            x: end.x - headLength * 0.72 * cos(angle),
            y: end.y - headLength * 0.72 * sin(angle)
        )

        ctx.setFillColor(color)
        ctx.beginPath()
        ctx.move(to: end)
        ctx.addLine(to: wing1)
        ctx.addLine(to: notch)
        ctx.addLine(to: wing2)
        ctx.closePath()
        ctx.fillPath()
    }

    // MARK: - Lower Third Broadcast Graphics (All 6 Styles + Enter/Exit Animation)

    private func advanceLowerThirdAnimation(
        config: LowerThirdConfig,
        elapsedTime: Double
    ) -> (Double, LowerThirdConfig?) {
        lock.lock()
        defer { lock.unlock() }

        if !hasObservedLowerThird {
            hasObservedLowerThird = true
            lastElapsedTime = elapsedTime
            if config.enabled {
                lowerThirdProgress = 1.0
                lastVisibleLowerThird = config
            } else {
                lowerThirdProgress = 0.0
            }
            return (lowerThirdProgress, config.enabled ? config : nil)
        }

        let rawDt = elapsedTime - (lastElapsedTime ?? elapsedTime)
        lastElapsedTime = elapsedTime
        // Clamp dt safely across pauses or initial ticks
        let dt = (rawDt > 0 && rawDt < 0.5) ? rawDt : (1.0 / 30.0)

        if config.enabled {
            lastVisibleLowerThird = config
            lowerThirdProgress = min(1.0, lowerThirdProgress + dt / 0.40)
            return (lowerThirdProgress, config)
        } else {
            lowerThirdProgress = max(0.0, lowerThirdProgress - dt / 0.30)
            return (lowerThirdProgress, lowerThirdProgress > 0.001 ? lastVisibleLowerThird : nil)
        }
    }

    private func drawLowerThird(
        _ config: LowerThirdConfig,
        progress: Double,
        in ctx: CGContext,
        canvasSize: CGSize
    ) {
        let clampedP = min(max(progress, 0.0), 1.0)
        let eased = 1.0 - pow(1.0 - clampedP, 3.0) // smooth cubic ease-out

        let uiScale = CGFloat(min(max(config.scale, 0.5), 2.0)) * (canvasSize.height / 1080.0)
        let titleFontSize = 36.0 * uiScale
        let subFontSize = 21.0 * uiScale

        let titleFont = makeCTFont(name: "HelveticaNeue-Bold", size: titleFontSize)
        let subFont = makeCTFont(name: "HelveticaNeue-Medium", size: subFontSize)

        let titleText = config.title.isEmpty ? " " : config.title
        let subText = config.subtitle

        let titleColor = config.textColor.cgColor
        let subColor = CGColor(
            red: config.textColor.r,
            green: config.textColor.g,
            blue: config.textColor.b,
            alpha: config.textColor.a * 0.82
        )

        let titleLine = makeCTLine(text: titleText, font: titleFont, color: titleColor)
        let titleMetrics = measureCTLine(titleLine)

        let subLine: CTLine? = subText.isEmpty ? nil : makeCTLine(text: subText, font: subFont, color: subColor)
        let subMetrics = subLine.map(measureCTLine) ?? (width: 0, ascent: 0, descent: 0)

        let padH = 26.0 * uiScale
        let padV = 16.0 * uiScale
        let accentBarW = 8.0 * uiScale
        let gapY = subLine != nil ? 6.0 * uiScale : 0.0

        let contentW = max(titleMetrics.width, subMetrics.width)
        let titleH = titleMetrics.ascent + titleMetrics.descent
        let subH = subLine != nil ? (subMetrics.ascent + subMetrics.descent) : 0.0
        let totalW = max(240.0 * uiScale, contentW + padH * 2 + accentBarW + 18.0 * uiScale)
        let totalH = padV * 2 + titleH + gapY + subH

        let slideOffset = CGFloat(-44.0 * (1.0 - eased)) * uiScale
        let originX = CGFloat(config.positionX) * canvasSize.width + slideOffset
        let originY = CGFloat(config.positionY) * canvasSize.height
        let cardRect = CGRect(x: originX, y: originY, width: totalW, height: totalH)

        ctx.saveGState()
        ctx.setAlpha(CGFloat(eased))
        ctx.beginTransparencyLayer(auxiliaryInfo: nil)

        switch config.style {
        case .newsBar:
            let titleBarH = titleH + padV * 1.4
            let subBarH = subLine != nil ? (subH + padV * 1.05) : 0
            let barW = max(260 * uiScale, contentW + padH * 2 + 24 * uiScale)
            let topBar = CGRect(x: originX, y: originY, width: barW, height: titleBarH)

            ctx.saveGState()
            ctx.setShadow(offset: CGSize(width: 0, height: -5 * uiScale), blur: 16 * uiScale, color: CGColor(red: 0, green: 0, blue: 0, alpha: 0.45))
            ctx.setFillColor(config.backgroundColor.cgColor)
            ctx.fill(topBar)
            ctx.restoreGState()

            // Left bold broadcast accent flag
            let flagW = 14.0 * uiScale
            ctx.setFillColor(config.accentColor.cgColor)
            ctx.fill(CGRect(x: originX, y: originY, width: flagW, height: titleBarH + subBarH))

            // Top crisp highlight rule
            ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 0.22))
            ctx.fill(CGRect(x: originX + flagW, y: originY, width: barW - flagW, height: 2 * uiScale))

            drawCTLine(
                titleLine,
                metrics: titleMetrics,
                in: CGRect(x: originX + flagW + padH * 0.85, y: originY, width: barW, height: titleBarH),
                ctx: ctx
            )

            if let sLine = subLine {
                let subBarW = max(subMetrics.width + padH * 1.7 + flagW, barW * 0.78)
                let subRect = CGRect(x: originX + flagW, y: originY + titleBarH, width: subBarW - flagW, height: subBarH)
                ctx.setFillColor(CGColor(
                    red: config.accentColor.r * 0.88,
                    green: config.accentColor.g * 0.88,
                    blue: config.accentColor.b * 0.88,
                    alpha: 0.94
                ))
                ctx.fill(subRect)
                drawCTLine(
                    sLine,
                    metrics: subMetrics,
                    in: CGRect(x: subRect.minX + padH * 0.85, y: subRect.minY, width: subRect.width, height: subBarH),
                    ctx: ctx
                )
            }

        case .minimalGlass:
            let radius = 16.0 * uiScale
            let cardPath = CGPath(roundedRect: cardRect, cornerWidth: radius, cornerHeight: radius, transform: nil)

            ctx.saveGState()
            ctx.setShadow(offset: CGSize(width: 0, height: -8 * uiScale), blur: 22 * uiScale, color: CGColor(red: 0, green: 0, blue: 0, alpha: 0.38))
            ctx.addPath(cardPath)
            ctx.setFillColor(CGColor(
                red: config.backgroundColor.r,
                green: config.backgroundColor.g,
                blue: config.backgroundColor.b,
                alpha: min(config.backgroundColor.a, 0.76)
            ))
            ctx.fillPath()
            ctx.restoreGState()

            // Frosted top sheen gradient
            ctx.saveGState()
            ctx.addPath(cardPath)
            ctx.clip()
            if let grad = CGGradient(
                colorsSpace: colorSpace,
                colors: [
                    CGColor(red: 1, green: 1, blue: 1, alpha: 0.16),
                    CGColor(red: 1, green: 1, blue: 1, alpha: 0.02)
                ] as CFArray,
                locations: [0, 1]
            ) {
                ctx.drawLinearGradient(
                    grad,
                    start: CGPoint(x: cardRect.minX, y: cardRect.minY),
                    end: CGPoint(x: cardRect.minX, y: cardRect.maxY),
                    options: []
                )
            }
            ctx.restoreGState()

            // Subtle glass rim border
            ctx.addPath(cardPath)
            ctx.setStrokeColor(CGColor(red: 1, green: 1, blue: 1, alpha: 0.24))
            ctx.setLineWidth(1.5 * uiScale)
            ctx.strokePath()

            // Left vertical accent pill
            let pillH = totalH - padV * 1.4
            let pillRect = CGRect(x: originX + 14 * uiScale, y: originY + padV * 0.7, width: accentBarW, height: pillH)
            let pillPath = CGPath(roundedRect: pillRect, cornerWidth: accentBarW * 0.5, cornerHeight: accentBarW * 0.5, transform: nil)
            ctx.addPath(pillPath)
            ctx.setFillColor(config.accentColor.cgColor)
            ctx.fillPath()

            let textX = pillRect.maxX + 18 * uiScale
            drawCTLine(titleLine, metrics: titleMetrics, atTopLeft: CGPoint(x: textX, y: originY + padV), ctx: ctx)
            if let sLine = subLine {
                drawCTLine(sLine, metrics: subMetrics, atTopLeft: CGPoint(x: textX, y: originY + padV + titleH + gapY), ctx: ctx)
            }

        case .accentPill:
            let pillRect = CGRect(x: originX, y: originY, width: totalW + 18 * uiScale, height: totalH + 4 * uiScale)
            let radius = pillRect.height * 0.5
            let pillPath = CGPath(roundedRect: pillRect, cornerWidth: radius, cornerHeight: radius, transform: nil)

            ctx.saveGState()
            ctx.setShadow(offset: CGSize(width: 0, height: -6 * uiScale), blur: 18 * uiScale, color: CGColor(red: 0, green: 0, blue: 0, alpha: 0.42))
            ctx.addPath(pillPath)
            ctx.setFillColor(config.backgroundColor.cgColor)
            ctx.fillPath()
            ctx.restoreGState()

            // Accent ring border
            ctx.addPath(pillPath)
            ctx.setStrokeColor(config.accentColor.cgColor)
            ctx.setLineWidth(3.0 * uiScale)
            ctx.strokePath()

            // Glowing live accent badge circle on left
            let dotSize = min(pillRect.height * 0.48, 36 * uiScale)
            let dotRect = CGRect(
                x: pillRect.minX + 18 * uiScale,
                y: pillRect.midY - dotSize * 0.5,
                width: dotSize,
                height: dotSize
            )
            ctx.setFillColor(config.accentColor.cgColor)
            ctx.fillEllipse(in: dotRect)

            let innerDot = dotRect.insetBy(dx: dotSize * 0.30, dy: dotSize * 0.30)
            ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 0.92))
            ctx.fillEllipse(in: innerDot)

            let textX = dotRect.maxX + 16 * uiScale
            let blockTop = pillRect.midY - (titleH + gapY + subH) * 0.5
            drawCTLine(titleLine, metrics: titleMetrics, atTopLeft: CGPoint(x: textX, y: blockTop), ctx: ctx)
            if let sLine = subLine {
                drawCTLine(sLine, metrics: subMetrics, atTopLeft: CGPoint(x: textX, y: blockTop + titleH + gapY), ctx: ctx)
            }

        case .splitReveal:
            let spineW = 10.0 * uiScale
            let titlePlateH = titleH + padV * 1.35
            let subPlateH = subLine != nil ? (subH + padV * 1.0) : 0
            let gapPlates = 6.0 * uiScale
            let revealFraction = CGFloat(eased)

            // Vertical accent spine
            ctx.setFillColor(config.accentColor.cgColor)
            ctx.fill(CGRect(x: originX, y: originY, width: spineW, height: titlePlateH + gapPlates + subPlateH))

            // Clip animated reveal to the right of the spine
            ctx.saveGState()
            let maxPlateW = max(titleMetrics.width, subMetrics.width) + padH * 2.2
            ctx.clip(to: CGRect(
                x: originX + spineW,
                y: originY - 12 * uiScale,
                width: maxPlateW * revealFraction + 24 * uiScale,
                height: titlePlateH + gapPlates + subPlateH + 24 * uiScale
            ))

            let titlePlate = CGRect(
                x: originX + spineW + 6 * uiScale,
                y: originY,
                width: titleMetrics.width + padH * 1.8,
                height: titlePlateH
            )
            ctx.saveGState()
            ctx.setShadow(offset: CGSize(width: 0, height: -4 * uiScale), blur: 12 * uiScale, color: CGColor(red: 0, green: 0, blue: 0, alpha: 0.4))
            ctx.setFillColor(config.backgroundColor.cgColor)
            ctx.fill(titlePlate)
            ctx.restoreGState()
            drawCTLine(titleLine, metrics: titleMetrics, in: CGRect(x: titlePlate.minX + padH * 0.85, y: titlePlate.minY, width: titlePlate.width, height: titlePlateH), ctx: ctx)

            if let sLine = subLine {
                let subPlate = CGRect(
                    x: originX + spineW + 16 * uiScale,
                    y: originY + titlePlateH + gapPlates,
                    width: subMetrics.width + padH * 1.6,
                    height: subPlateH
                )
                ctx.setFillColor(CGColor(
                    red: config.backgroundColor.r * 0.75 + config.accentColor.r * 0.25,
                    green: config.backgroundColor.g * 0.75 + config.accentColor.g * 0.25,
                    blue: config.backgroundColor.b * 0.75 + config.accentColor.b * 0.25,
                    alpha: 0.90
                ))
                ctx.fill(subPlate)
                drawCTLine(sLine, metrics: subMetrics, in: CGRect(x: subPlate.minX + padH * 0.8, y: subPlate.minY, width: subPlate.width, height: subPlateH), ctx: ctx)
            }
            ctx.restoreGState()

        case .corporateClean:
            let radius = 6.0 * uiScale
            let cardPath = CGPath(roundedRect: cardRect, cornerWidth: radius, cornerHeight: radius, transform: nil)

            ctx.saveGState()
            ctx.setShadow(offset: CGSize(width: 0, height: -6 * uiScale), blur: 18 * uiScale, color: CGColor(red: 0, green: 0, blue: 0, alpha: 0.30))
            ctx.addPath(cardPath)
            ctx.setFillColor(config.backgroundColor.cgColor)
            ctx.fillPath()
            ctx.restoreGState()

            // Crisp sharp left rule
            ctx.saveGState()
            ctx.addPath(cardPath)
            ctx.clip()
            ctx.setFillColor(config.accentColor.cgColor)
            ctx.fill(CGRect(x: cardRect.minX, y: cardRect.minY, width: 6 * uiScale, height: cardRect.height))
            ctx.restoreGState()

            let textX = cardRect.minX + 24 * uiScale
            drawCTLine(titleLine, metrics: titleMetrics, atTopLeft: CGPoint(x: textX, y: originY + padV), ctx: ctx)

            if let sLine = subLine {
                // Subtle executive hairline divider
                let dividerY = originY + padV + titleH + gapY * 0.45
                ctx.setFillColor(CGColor(red: config.textColor.r, green: config.textColor.g, blue: config.textColor.b, alpha: 0.20))
                ctx.fill(CGRect(x: textX, y: dividerY, width: max(titleMetrics.width, subMetrics.width), height: 1.2 * uiScale))
                drawCTLine(sLine, metrics: subMetrics, atTopLeft: CGPoint(x: textX, y: originY + padV + titleH + gapY + 3 * uiScale), ctx: ctx)
            }

        case .neonEdge:
            let cut = 18.0 * uiScale
            let path = CGMutablePath()
            path.move(to: CGPoint(x: cardRect.minX + cut, y: cardRect.minY))
            path.addLine(to: CGPoint(x: cardRect.maxX, y: cardRect.minY))
            path.addLine(to: CGPoint(x: cardRect.maxX, y: cardRect.maxY - cut))
            path.addLine(to: CGPoint(x: cardRect.maxX - cut, y: cardRect.maxY))
            path.addLine(to: CGPoint(x: cardRect.minX, y: cardRect.maxY))
            path.addLine(to: CGPoint(x: cardRect.minX, y: cardRect.minY + cut))
            path.closeSubpath()

            ctx.addPath(path)
            ctx.setFillColor(CGColor(
                red: config.backgroundColor.r * 0.65,
                green: config.backgroundColor.g * 0.65,
                blue: config.backgroundColor.b * 0.75,
                alpha: 0.88
            ))
            ctx.fillPath()

            // Outer neon bloom border
            ctx.saveGState()
            ctx.setShadow(offset: .zero, blur: 14 * uiScale, color: config.accentColor.cgColor)
            ctx.addPath(path)
            ctx.setStrokeColor(config.accentColor.cgColor)
            ctx.setLineWidth(3.0 * uiScale)
            ctx.strokePath()
            ctx.restoreGState()

            // Bright crisp inner edge
            ctx.addPath(path)
            ctx.setStrokeColor(CGColor(red: 1, green: 1, blue: 1, alpha: 0.72))
            ctx.setLineWidth(1.0 * uiScale)
            ctx.strokePath()

            let textX = cardRect.minX + 26 * uiScale
            ctx.saveGState()
            ctx.setShadow(offset: .zero, blur: 8 * uiScale, color: config.accentColor.cgColor)
            drawCTLine(titleLine, metrics: titleMetrics, atTopLeft: CGPoint(x: textX, y: originY + padV), ctx: ctx)
            ctx.restoreGState()
            if let sLine = subLine {
                drawCTLine(sLine, metrics: subMetrics, atTopLeft: CGPoint(x: textX, y: originY + padV + titleH + gapY), ctx: ctx)
            }
        }

        ctx.endTransparencyLayer()
        ctx.restoreGState()
    }

    // MARK: - Text Overlays & Smooth Marquee Tickers

    private func drawTextOverlay(
        _ item: TextOverlayItem,
        elapsedTime: Double,
        in ctx: CGContext,
        canvasSize: CGSize
    ) {
        let scale = canvasSize.height / 1080.0
        let fontSize = max(10.0, CGFloat(item.fontSize) * scale)
        let font = makeCTFont(name: item.fontName, size: fontSize)
        let line = makeCTLine(text: item.text, font: font, color: item.textColor.cgColor)
        let metrics = measureCTLine(line)

        let padH = max(12.0, fontSize * 0.55)
        let padV = max(8.0, fontSize * 0.32)
        let textH = metrics.ascent + metrics.descent

        if item.isScrollingTicker {
            // Full-width horizontal broadcast ticker strip
            let ribbonH = textH + padV * 2
            let ribbonY = min(max(CGFloat(item.position.y) * canvasSize.height, 0), canvasSize.height - ribbonH)
            let ribbonRect = CGRect(x: 0, y: ribbonY, width: canvasSize.width, height: ribbonH)

            ctx.saveGState()
            if item.backgroundColor.a > 0.01 {
                ctx.setFillColor(item.backgroundColor.cgColor)
                ctx.fill(ribbonRect)
                // Crisp subtle top/bottom broadcast hairlines
                ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 0.16))
                ctx.fill(CGRect(x: 0, y: ribbonRect.minY, width: canvasSize.width, height: max(1, 1.5 * scale)))
                ctx.fill(CGRect(x: 0, y: ribbonRect.maxY - max(1, 1.5 * scale), width: canvasSize.width, height: max(1, 1.5 * scale)))
            }

            ctx.clip(to: ribbonRect)
            let spacing = max(96.0 * scale, fontSize * 2.8)
            let cycleW = max(1.0, metrics.width + spacing)
            let speedPx = max(10.0, item.scrollSpeed) * Double(scale)
            let rawOffset = (elapsedTime * speedPx).truncatingRemainder(dividingBy: Double(cycleW))
            let positiveOffset = rawOffset < 0 ? rawOffset + Double(cycleW) : rawOffset

            // Tile seamlessly across the entire ribbon width
            var cursorX = canvasSize.width - CGFloat(positiveOffset)
            while cursorX > 0 {
                cursorX -= cycleW
            }
            while cursorX < canvasSize.width + cycleW {
                drawCTLine(
                    line,
                    metrics: metrics,
                    in: CGRect(x: cursorX, y: ribbonRect.minY, width: metrics.width, height: ribbonH),
                    ctx: ctx
                )
                cursorX += cycleW
            }
            ctx.restoreGState()
        } else {
            // Static text overlay pill/card
            let boxW = metrics.width + padH * 2
            let boxH = textH + padV * 2
            let boxX = CGFloat(item.position.x) * canvasSize.width
            let boxY = CGFloat(item.position.y) * canvasSize.height
            let boxRect = CGRect(x: boxX, y: boxY, width: boxW, height: boxH)

            ctx.saveGState()
            if item.backgroundColor.a > 0.01 {
                let radius = min(10.0 * scale, boxH * 0.35)
                let path = CGPath(roundedRect: boxRect, cornerWidth: radius, cornerHeight: radius, transform: nil)
                ctx.setShadow(offset: CGSize(width: 0, height: -4 * scale), blur: 12 * scale, color: CGColor(red: 0, green: 0, blue: 0, alpha: 0.35))
                ctx.addPath(path)
                ctx.setFillColor(item.backgroundColor.cgColor)
                ctx.fillPath()
            }

            ctx.setShadow(offset: CGSize(width: 0, height: -2 * scale), blur: 4 * scale, color: CGColor(red: 0, green: 0, blue: 0, alpha: 0.50))
            drawCTLine(
                line,
                metrics: metrics,
                in: CGRect(x: boxX + padH, y: boxY, width: metrics.width, height: boxH),
                ctx: ctx
            )
            ctx.restoreGState()
        }
    }

    // MARK: - Clock / Date / Countdown / Stopwatch Overlay

    private func drawClockOverlay(
        _ config: ClockOverlayConfig,
        in ctx: CGContext,
        canvasSize: CGSize
    ) {
        let formatted = formatClockString(config)
        let scale = canvasSize.height / 1080.0
        let fontSize = max(12.0, CGFloat(config.fontSize) * scale)
        let font = makeMonospacedDigitCTFont(size: fontSize)

        let textColor: CGColor
        if config.mode == .countdown && config.countdownRemainingSeconds <= 10.0 && config.countdownRemainingSeconds > 0 {
            textColor = RGBA.amber.cgColor
        } else if config.mode == .countdown && config.countdownRemainingSeconds <= 0.001 {
            textColor = RGBA.red.cgColor
        } else {
            textColor = config.textColor.cgColor
        }

        let line = makeCTLine(text: formatted, font: font, color: textColor)
        let metrics = measureCTLine(line)

        let padH = max(14.0, fontSize * 0.55)
        let padV = max(8.0, fontSize * 0.30)
        let boxW = metrics.width + padH * 2
        let boxH = (metrics.ascent + metrics.descent) + padV * 2
        let boxX = CGFloat(config.position.x) * canvasSize.width
        let boxY = CGFloat(config.position.y) * canvasSize.height
        let boxRect = CGRect(x: boxX, y: boxY, width: boxW, height: boxH)

        ctx.saveGState()
        if config.backgroundColor.a > 0.01 {
            let radius = min(12.0 * scale, boxH * 0.4)
            let path = CGPath(roundedRect: boxRect, cornerWidth: radius, cornerHeight: radius, transform: nil)
            ctx.setShadow(offset: CGSize(width: 0, height: -4 * scale), blur: 12 * scale, color: CGColor(red: 0, green: 0, blue: 0, alpha: 0.40))
            ctx.addPath(path)
            ctx.setFillColor(config.backgroundColor.cgColor)
            ctx.fillPath()

            ctx.addPath(path)
            ctx.setStrokeColor(CGColor(red: 1, green: 1, blue: 1, alpha: 0.16))
            ctx.setLineWidth(1.2 * scale)
            ctx.strokePath()
        }

        drawCTLine(
            line,
            metrics: metrics,
            in: CGRect(x: boxX + padH, y: boxY, width: metrics.width, height: boxH),
            ctx: ctx
        )
        ctx.restoreGState()
    }

    public func formatClockString(_ config: ClockOverlayConfig, now: Date = Date()) -> String {
        switch config.mode {
        case .localTime:
            return cachedFormatter(mode: .localTime, use24Hour: config.use24Hour, showSeconds: config.showSeconds)
                .string(from: now)

        case .dateAndTime:
            return cachedFormatter(mode: .dateAndTime, use24Hour: config.use24Hour, showSeconds: config.showSeconds)
                .string(from: now)

        case .countdown:
            let remaining = max(0.0, config.countdownRemainingSeconds)
            let totalSeconds = Int(ceil(remaining - 0.0001))
            let clamped = max(0, totalSeconds)
            let hours = clamped / 3600
            let mins = (clamped % 3600) / 60
            let secs = clamped % 60
            if hours > 0 {
                return String(format: "%02d:%02d:%02d", hours, mins, secs)
            }
            return String(format: "%02d:%02d", mins, secs)

        case .stopwatch:
            let elapsed = max(0.0, config.stopwatchElapsedSeconds)
            let totalTenths = Int(floor(elapsed * 10.0))
            let tenths = totalTenths % 10
            let totalSecs = totalTenths / 10
            let hours = totalSecs / 3600
            let mins = (totalSecs % 3600) / 60
            let secs = totalSecs % 60
            if hours > 0 {
                return String(format: "%02d:%02d:%02d.%d", hours, mins, secs, tenths)
            }
            return String(format: "%02d:%02d.%d", mins, secs, tenths)
        }
    }

    private func cachedFormatter(mode: ClockOverlayMode, use24Hour: Bool, showSeconds: Bool) -> DateFormatter {
        let key = ClockFormatterKey(mode: mode, use24Hour: use24Hour, showSeconds: showSeconds)
        lock.lock()
        defer { lock.unlock() }
        if let existing = clockFormatters[key] {
            return existing
        }
        let fmt = DateFormatter()
        fmt.locale = Locale.current
        switch mode {
        case .localTime:
            if use24Hour {
                fmt.dateFormat = showSeconds ? "HH:mm:ss" : "HH:mm"
            } else {
                fmt.dateFormat = showSeconds ? "h:mm:ss a" : "h:mm a"
            }
        case .dateAndTime:
            if use24Hour {
                fmt.dateFormat = showSeconds ? "EEE, MMM d · HH:mm:ss" : "EEE, MMM d · HH:mm"
            } else {
                fmt.dateFormat = showSeconds ? "EEE, MMM d · h:mm:ss a" : "EEE, MMM d · h:mm a"
            }
        case .countdown, .stopwatch:
            fmt.dateFormat = "HH:mm:ss"
        }
        clockFormatters[key] = fmt
        return fmt
    }

    // MARK: - Watermark Rendering

    private func drawWatermark(
        _ config: WatermarkConfig,
        in ctx: CGContext,
        canvasSize: CGSize
    ) {
        guard config.enabled else { return }
        let alpha = CGFloat(min(max(config.opacity, 0.0), 1.0))
        guard alpha > 0.005 else { return }

        let targetW = CGFloat(min(max(config.scale, 0.05), 0.5)) * canvasSize.width
        let originX = CGFloat(config.position.x) * canvasSize.width
        let originY = CGFloat(config.position.y) * canvasSize.height

        ctx.saveGState()
        ctx.setAlpha(alpha)

        if let path = config.imagePath, !path.isEmpty, let cgImage = loadWatermarkImage(path: path) {
            let aspect = CGFloat(cgImage.height) / max(1.0, CGFloat(cgImage.width))
            let targetH = targetW * aspect
            let rect = CGRect(x: originX, y: originY, width: targetW, height: targetH)
            drawCGImage(cgImage, in: ctx, rect: rect)
        } else if !config.textFallback.isEmpty {
            let fontSize = max(14.0, targetW * 0.22)
            let font = makeCTFont(name: "HelveticaNeue-Bold", size: fontSize)
            let line = makeCTLine(
                text: config.textFallback,
                font: font,
                color: CGColor(red: 1, green: 1, blue: 1, alpha: 0.92)
            )
            let metrics = measureCTLine(line)
            ctx.setShadow(offset: CGSize(width: 0, height: -2), blur: 6, color: CGColor(red: 0, green: 0, blue: 0, alpha: 0.55))
            drawCTLine(line, metrics: metrics, atTopLeft: CGPoint(x: originX, y: originY), ctx: ctx)
        }

        ctx.restoreGState()
    }

    private func loadWatermarkImage(path: String) -> CGImage? {
        lock.lock()
        if let cached = watermarkImageCache[path] {
            lock.unlock()
            return cached
        }
        lock.unlock()

        let url = URL(fileURLWithPath: path)
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let cgImage = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
            return nil
        }

        lock.lock()
        if watermarkImageCache.count > 16 {
            watermarkImageCache.removeAll()
        }
        watermarkImageCache[path] = cgImage
        lock.unlock()
        return cgImage
    }

    // MARK: - CoreGraphics & Thread-Safe CoreText Utilities

    private func makeFlippedContext(width: Int, height: Int) -> CGContext? {
        guard let ctx = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return nil
        }
        ctx.clear(CGRect(x: 0, y: 0, width: width, height: height))
        ctx.setAllowsAntialiasing(true)
        ctx.setShouldAntialias(true)
        ctx.setAllowsFontSmoothing(true)
        ctx.setShouldSmoothFonts(true)
        // Flip coordinate system to match top-left UI normalized coordinates
        ctx.translateBy(x: 0, y: CGFloat(height))
        ctx.scaleBy(x: 1, y: -1)
        return ctx
    }

    /// Draws a CGImage right-side-up inside a vertically flipped CGContext.
    private func drawCGImage(_ image: CGImage, in ctx: CGContext, rect: CGRect) {
        ctx.saveGState()
        ctx.translateBy(x: rect.origin.x, y: rect.origin.y + rect.height)
        ctx.scaleBy(x: 1, y: -1)
        ctx.draw(image, in: CGRect(origin: .zero, size: rect.size))
        ctx.restoreGState()
    }

    private func makeCTFont(name: String, size: CGFloat) -> CTFont {
        let cfName = name as CFString
        return CTFontCreateWithName(cfName, size, nil)
    }

    private func makeMonospacedDigitCTFont(size: CGFloat) -> CTFont {
        let base = CTFontCreateUIFontForLanguage(.system, size, nil)
            ?? CTFontCreateWithName("HelveticaNeue-Bold" as CFString, size, nil)
        let boldDesc = CTFontCopyFontDescriptor(base)
        let monoFeature: [[CFString: Any]] = [
            [
                kCTFontFeatureTypeIdentifierKey: kNumberSpacingType,
                kCTFontFeatureSelectorIdentifierKey: kMonospacedNumbersSelector
            ]
        ]
        let traits: [CFString: Any] = [
            kCTFontWeightTrait: 0.4 // semibold/bold broadcast clarity
        ]
        let attrs: [CFString: Any] = [
            kCTFontFeatureSettingsAttribute: monoFeature,
            kCTFontTraitsAttribute: traits
        ]
        let updatedDesc = CTFontDescriptorCreateCopyWithAttributes(boldDesc, attrs as CFDictionary)
        return CTFontCreateWithFontDescriptor(updatedDesc, size, nil)
    }

    private func makeCTLine(text: String, font: CTFont, color: CGColor) -> CTLine {
        let attrs: [NSAttributedString.Key: Any] = [
            NSAttributedString.Key(kCTFontAttributeName as String): font,
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): color
        ]
        let attrString = NSAttributedString(string: text, attributes: attrs)
        return CTLineCreateWithAttributedString(attrString)
    }

    private func measureCTLine(_ line: CTLine) -> (width: CGFloat, ascent: CGFloat, descent: CGFloat) {
        var ascent: CGFloat = 0
        var descent: CGFloat = 0
        var leading: CGFloat = 0
        let width = CGFloat(CTLineGetTypographicBounds(line, &ascent, &descent, &leading))
        return (width: width, ascent: ascent, descent: descent)
    }

    /// Draws a CoreText line vertically centered inside `rect` in a flipped CGContext.
    private func drawCTLine(
        _ line: CTLine,
        metrics: (width: CGFloat, ascent: CGFloat, descent: CGFloat),
        in rect: CGRect,
        ctx: CGContext
    ) {
        let textH = metrics.ascent + metrics.descent
        let topY = rect.minY + (rect.height - textH) * 0.5
        drawCTLine(line, metrics: metrics, atTopLeft: CGPoint(x: rect.minX, y: topY), ctx: ctx)
    }

    /// Draws a CoreText line right-side-up at top-left UI coordinate `topLeft` in a flipped CGContext.
    private func drawCTLine(
        _ line: CTLine,
        metrics: (width: CGFloat, ascent: CGFloat, descent: CGFloat),
        atTopLeft topLeft: CGPoint,
        ctx: CGContext
    ) {
        ctx.saveGState()
        // Counteract flipped CTM so glyphs render upright with baseline at topLeft.y + ascent
        ctx.textMatrix = CGAffineTransform(scaleX: 1.0, y: -1.0)
        ctx.textPosition = CGPoint(x: topLeft.x, y: topLeft.y + metrics.ascent)
        CTLineDraw(line, ctx)
        ctx.restoreGState()
    }
}
