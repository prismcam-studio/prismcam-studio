import Foundation
import CoreImage
import CoreGraphics
import CoreVideo
import IOSurface
import Metal
import VideoToolbox
import PrismCamCore

/// Primary Apple Silicon Metal + Core Image live production compositor.
/// Orchestrates multi-layer compositing, virtual backgrounds, chroma keying,
/// face tracking/AR, color grading, whiteboards, transitions, overlays,
/// motion detection, and pooled BGRA `CVPixelBuffer` GPU output.
public final class StudioCompositor {
    private final class LazyCIContextHolder {
        private let lock = NSLock()
        private var context: CIContext?
        private let factory: () -> CIContext

        init(factory: @escaping () -> CIContext) {
            self.factory = factory
        }

        var isInitialized: Bool {
            lock.withLock { context != nil }
        }

        func get() -> CIContext {
            lock.withLock {
                if let existing = context {
                    return existing
                }
                let created = factory()
                context = created
                return created
            }
        }

        func clearCachesIfInitialized() {
            let existing = lock.withLock { context }
            existing?.clearCaches()
        }
    }

    public let metalDevice: MTLDevice?
    public let metalCommandQueue: MTLCommandQueue?
    private let ciContextHolder: LazyCIContextHolder
    public var isCIContextInitialized: Bool { ciContextHolder.isInitialized }
    public var ciContext: CIContext { ciContextHolder.get() }
    public let gpuName: String

    public let chromaKey: ChromaKeyProcessor
    public let virtualBG: VirtualBackgroundProcessor
    public let colorEffects: ColorAndEffectsProcessor
    public let faceTracking: FaceTrackingProcessor
    public let overlayRenderer: OverlayAndWhiteboardRenderer
    public let motionDetector: MotionDetector
    public let fastMetal: MetalFastCompositor

    private struct PoolKey: Hashable {
        let width: Int
        let height: Int
    }

    private let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
    private let poolLock = NSLock()
    private var pixelBufferPools: [PoolKey: CVPixelBufferPool] = [:]
    private var destTextureCache: CVMetalTextureCache?
    private var renderFrameCounter: UInt64 = 0
    /// Double-buffered async GPU submission semaphore for Tier 2 CoreImage rendering
    /// so `renderQueue` never stalls synchronously in `commandBuffer.waitUntilCompleted()`.
    private let tier2InFlightSemaphore = DispatchSemaphore(value: 2)

    public init(device: MTLDevice? = MTLCreateSystemDefaultDevice()) {
        self.metalDevice = device
        let cmdQueue = device?.makeCommandQueue()
        self.metalCommandQueue = cmdQueue
        self.gpuName = device?.name ?? "CPU CoreImage Renderer"

        let holder = LazyCIContextHolder {
            let sRGB = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
            // 8-bit SDR RGBA8 halves Apple Silicon Metal intermediate bandwidth & VRAM vs default RGBAh
            // while preserving identical 8-bit BGRA output quality.
            let options: [CIContextOption: Any] = [
                .workingColorSpace: sRGB,
                .outputColorSpace: sRGB,
                .workingFormat: CIFormat.RGBA8,
                .cacheIntermediates: false,
                .highQualityDownsample: true
            ]

            if let queue = cmdQueue {
                return CIContext(mtlCommandQueue: queue, options: options)
            } else if let dev = device {
                return CIContext(mtlDevice: dev, options: options)
            } else {
                var softOptions = options
                softOptions[.useSoftwareRenderer] = true
                return CIContext(options: softOptions)
            }
        }
        self.ciContextHolder = holder

        self.chromaKey = ChromaKeyProcessor(device: device)
        self.virtualBG = VirtualBackgroundProcessor(ciContextProvider: { holder.get() })
        self.colorEffects = ColorAndEffectsProcessor()
        self.faceTracking = FaceTrackingProcessor()
        self.overlayRenderer = OverlayAndWhiteboardRenderer()
        self.motionDetector = MotionDetector(ciContextProvider: { holder.get() })
        self.fastMetal = MetalFastCompositor(device: device, commandQueue: cmdQueue)

        if let dev = device {
            var cacheOpt: CVMetalTextureCache?
            CVMetalTextureCacheCreate(kCFAllocatorDefault, nil, dev, nil, &cacheOpt)
            self.destTextureCache = cacheOpt
        }
    }

    // MARK: - Scene Preset Compositing

    /// Composites preset background -> preset layers (in order) -> global layers into a single `CIImage`.
    public func composePreset(
        _ preset: ScenePreset,
        globalLayers: [SceneLayer],
        sourceLookup: (UUID) -> (VideoSourceConfig?, CIImage?),
        whiteboardStrokes: [UUID: [DrawingStroke]],
        canvasSize: CGSize,
        elapsedTime: Double
    ) -> CIImage {
        let canvasRect = CGRect(origin: .zero, size: canvasSize)
        var composite: CIImage?

        // Render preset layers first, then global layers on top
        let orderedLayers = preset.layers + globalLayers
        for layer in orderedLayers {
            guard layer.isVisible, layer.transform.opacity > 0.001 else { continue }

            let (sourceConfig, providedImage) = sourceLookup(layer.sourceID)
            guard let sourceImage = resolveSourceImage(
                config: sourceConfig,
                providedImage: providedImage,
                layerSourceID: layer.sourceID,
                whiteboardStrokes: whiteboardStrokes,
                canvasSize: canvasSize
            ) else {
                continue
            }

            if let renderedLayer = renderLayer(
                sourceImage: sourceImage,
                layer: layer,
                canvasSize: canvasSize
            ) {
                if let existing = composite {
                    composite = renderedLayer.composited(over: existing).cropped(to: canvasRect)
                } else if isOpaqueFullCanvasLayer(layer, sourceConfig: sourceConfig) {
                    // Fast path: full-screen opaque bottom layer skips background fill + alpha-blend pass.
                    composite = renderedLayer.cropped(to: canvasRect)
                } else {
                    let bg = CIImage(color: preset.backgroundColor.ciColor).cropped(to: canvasRect)
                    composite = renderedLayer.composited(over: bg).cropped(to: canvasRect)
                }
            }
        }

        if let finalComposite = composite {
            return finalComposite.cropped(to: canvasRect)
        }
        return CIImage(color: preset.backgroundColor.ciColor).cropped(to: canvasRect)
    }

    /// Convenience helper to composite an active `OverlayStack` directly on top of a composed scene frame.
    public func compositeOverlays(
        _ overlays: OverlayStack,
        over baseImage: CIImage,
        canvasSize: CGSize,
        elapsedTime: Double
    ) -> CIImage {
        let canvasRect = CGRect(origin: .zero, size: canvasSize)
        guard let overlayImage = overlayRenderer.renderOverlays(overlays, size: canvasSize, elapsedTime: elapsedTime) else {
            return baseImage.cropped(to: canvasRect)
        }
        return overlayImage.composited(over: baseImage).cropped(to: canvasRect)
    }

    // MARK: - Scene Transitions (All 7 TransitionKind Modes)

    /// Blends `from` and `to` scene frames across all 7 `TransitionKind` modes.
    public func applyTransition(
        from: CIImage,
        to: CIImage,
        kind: TransitionKind,
        progress: Double,
        canvasSize: CGSize
    ) -> CIImage {
        let canvasRect = CGRect(origin: .zero, size: canvasSize)
        let t = min(max(progress, 0.0), 1.0)
        let black = CIImage(color: .black).cropped(to: canvasRect)

        let fromCanvas = from.composited(over: black).cropped(to: canvasRect)
        let toCanvas = to.composited(over: black).cropped(to: canvasRect)

        if t <= 0.0 { return fromCanvas }
        if t >= 1.0 { return toCanvas }

        let eased = smoothstep(t)

        switch kind {
        case .cut:
            return t >= 0.5 ? toCanvas : fromCanvas

        case .fade:
            return dissolve(from: fromCanvas, to: toCanvas, time: eased, rect: canvasRect)

        case .dipToBlack:
            if eased < 0.5 {
                return dissolve(from: fromCanvas, to: black, time: eased * 2.0, rect: canvasRect)
            } else {
                return dissolve(from: black, to: toCanvas, time: (eased - 0.5) * 2.0, rect: canvasRect)
            }

        case .wipeLeft:
            // Incoming scene wipes in from right to left
            let splitX = canvasSize.width * CGFloat(1.0 - eased)
            let revealRect = CGRect(
                x: splitX,
                y: 0,
                width: max(0, canvasSize.width - splitX),
                height: canvasSize.height
            )
            let revealedTo = toCanvas.cropped(to: revealRect)
            return revealedTo.composited(over: fromCanvas).cropped(to: canvasRect)

        case .wipeRight:
            // Incoming scene wipes in from left to right
            let splitX = canvasSize.width * CGFloat(eased)
            let revealRect = CGRect(
                x: 0,
                y: 0,
                width: max(0, splitX),
                height: canvasSize.height
            )
            let revealedTo = toCanvas.cropped(to: revealRect)
            return revealedTo.composited(over: fromCanvas).cropped(to: canvasRect)

        case .slideLeft:
            let dxFrom = -CGFloat(eased) * canvasSize.width
            let dxTo = CGFloat(1.0 - eased) * canvasSize.width
            let shiftedFrom = fromCanvas.transformed(by: CGAffineTransform(translationX: dxFrom, y: 0))
            let shiftedTo = toCanvas.transformed(by: CGAffineTransform(translationX: dxTo, y: 0))
            return shiftedTo.composited(over: shiftedFrom).cropped(to: canvasRect)

        case .zoom:
            // Outgoing scene gently zooms in while incoming scene settles into 1.0x
            let fromScale = CGFloat(1.0 + 0.32 * eased)
            let toScale = CGFloat(0.86 + 0.14 * eased)
            let zoomedFrom = scaleCentered(fromCanvas, scale: fromScale, in: canvasRect)
            let zoomedTo = scaleCentered(toCanvas, scale: toScale, in: canvasRect)
            return dissolve(from: zoomedFrom, to: zoomedTo, time: eased, rect: canvasRect)
        }
    }

    // MARK: - Pooled Metal BGRA CVPixelBuffer Rendering & CGImage Export

    /// Flushes stale CoreImage pixel buffer pools on resolution changes while keeping pool allocation lazy
    /// so Tier 0/1 Metal rendering never pays CoreImage VRAM overhead when CoreImage is unused.
    public func configurePixelBufferPool(for resolution: OutputResolution) {
        let key = PoolKey(width: resolution.width, height: resolution.height)
        poolLock.lock()
        var evictedPools: [CVPixelBufferPool] = []
        if pixelBufferPools[key] == nil && !pixelBufferPools.isEmpty {
            evictedPools = Array(pixelBufferPools.values)
            pixelBufferPools.removeAll()
        }
        let texCache = destTextureCache
        poolLock.unlock()

        if let texCache {
            CVMetalTextureCacheFlush(texCache, 0)
        }
        for oldPool in evictedPools {
            CVPixelBufferPoolFlush(oldPool, .excessBuffers)
        }
    }

    /// Flushes Metal & CoreImage texture caches and excess pooled IOSurfaces (or drops all pools).
    public func trimMemory(clearAllPools: Bool = false) {
        fastMetal.trimMemory(clearAllPools: clearAllPools)

        poolLock.lock()
        let pools = Array(pixelBufferPools.values)
        if clearAllPools {
            pixelBufferPools.removeAll()
        }
        let texCache = destTextureCache
        poolLock.unlock()

        if let texCache {
            CVMetalTextureCacheFlush(texCache, 0)
        }
        for pool in pools {
            CVPixelBufferPoolFlush(pool, .excessBuffers)
        }
        ciContextHolder.clearCachesIfInitialized()
    }

    /// Renders a `CIImage` into a pooled BGRA `CVPixelBuffer` asynchronously on the Apple Silicon Metal GPU
    /// without blocking the caller in `waitUntilCompleted()`. Mirrors `MetalFastCompositor.renderAsyncDetailed`
    /// with a double-buffered in-flight semaphore so busy GPUs drop excess ticks cleanly.
    @discardableResult
    public func renderToPixelBufferAsync(
        _ image: CIImage,
        size: CGSize,
        completion: @escaping (CVPixelBuffer) -> Void
    ) -> MetalFastCompositor.RenderSubmissionResult {
        guard let cmdQueue = metalCommandQueue,
              let texCache = destTextureCache else {
            return .unavailable
        }

        guard tier2InFlightSemaphore.wait(timeout: .now()) == .success else {
            return .skippedBusy
        }

        let w = max(2, Int(size.width.rounded()))
        let h = max(2, Int(size.height.rounded()))
        guard let pool = ensurePixelBufferPool(width: w, height: h) else {
            tier2InFlightSemaphore.signal()
            return .unavailable
        }

        var pb: CVPixelBuffer?
        let status = CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &pb)
        guard status == kCVReturnSuccess, let pixelBuffer = pb else {
            tier2InFlightSemaphore.signal()
            return .unavailable
        }

        var cvTexOpt: CVMetalTexture?
        poolLock.lock()
        let texStatus = CVMetalTextureCacheCreateTextureFromImage(
            kCFAllocatorDefault,
            texCache,
            pixelBuffer,
            nil,
            .bgra8Unorm,
            w,
            h,
            0,
            &cvTexOpt
        )
        renderFrameCounter &+= 1
        let shouldFlush = (renderFrameCounter % 16 == 0)
        if shouldFlush {
            CVMetalTextureCacheFlush(texCache, 0)
        }
        poolLock.unlock()

        guard texStatus == kCVReturnSuccess,
              let cvTex = cvTexOpt,
              let texture = CVMetalTextureGetTexture(cvTex),
              let commandBuffer = cmdQueue.makeCommandBuffer() else {
            tier2InFlightSemaphore.signal()
            return .unavailable
        }

        let bounds = CGRect(x: 0, y: 0, width: w, height: h)
        let destination = CIRenderDestination(mtlTexture: texture, commandBuffer: commandBuffer)
        destination.isFlipped = true
        destination.colorSpace = colorSpace

        do {
            _ = try ciContext.startTask(toRender: image, from: bounds, to: destination, at: .zero)
        } catch {
            tier2InFlightSemaphore.signal()
            return .unavailable
        }

        let sem = tier2InFlightSemaphore
        commandBuffer.addCompletedHandler { _ in
            withExtendedLifetime(cvTex) {}
            sem.signal()
            completion(pixelBuffer)
        }
        commandBuffer.commit()
        return .submitted
    }

    /// Renders a `CIImage` into a pooled BGRA `CVPixelBuffer` on the Apple Silicon Metal GPU (synchronous).
    /// Uses `CVMetalTextureCache` to avoid pinning destination `IOSurface`s after completion.
    public func renderToPixelBuffer(_ image: CIImage, size: CGSize) -> CVPixelBuffer? {
        let w = max(2, Int(size.width.rounded()))
        let h = max(2, Int(size.height.rounded()))

        guard let pool = ensurePixelBufferPool(width: w, height: h) else {
            return nil
        }

        var pb: CVPixelBuffer?
        let status = CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &pb)
        guard status == kCVReturnSuccess, let pixelBuffer = pb else {
            return nil
        }

        let bounds = CGRect(x: 0, y: 0, width: w, height: h)

        // Zero-allocation Metal fast path: wrap pooled IOSurface via CVMetalTextureCache.
        if let cmdQueue = metalCommandQueue,
           let texCache = destTextureCache {
            var cvTexOpt: CVMetalTexture?
            poolLock.lock()
            let texStatus = CVMetalTextureCacheCreateTextureFromImage(
                kCFAllocatorDefault,
                texCache,
                pixelBuffer,
                nil,
                .bgra8Unorm,
                w,
                h,
                0,
                &cvTexOpt
            )
            poolLock.unlock()
            if texStatus == kCVReturnSuccess,
               let cvTex = cvTexOpt,
               let texture = CVMetalTextureGetTexture(cvTex),
               let commandBuffer = cmdQueue.makeCommandBuffer() {
                let destination = CIRenderDestination(mtlTexture: texture, commandBuffer: commandBuffer)
                destination.isFlipped = true
                destination.colorSpace = colorSpace
                do {
                    _ = try ciContext.startTask(toRender: image, from: bounds, to: destination, at: .zero)
                    commandBuffer.commit()
                    commandBuffer.waitUntilCompleted()
                    withExtendedLifetime(cvTex) {}

                    poolLock.lock()
                    renderFrameCounter &+= 1
                    let shouldFlush = (renderFrameCounter % 16 == 0)
                    if shouldFlush {
                        CVMetalTextureCacheFlush(texCache, 0)
                    }
                    poolLock.unlock()
                    return pixelBuffer
                } catch {
                    // Fall back to standard CIContext render if task fails
                }
            }
        }

        ciContext.render(image, to: pixelBuffer, bounds: bounds, colorSpace: colorSpace)
        return pixelBuffer
    }

    /// Renders a crisp `CGImage` for snapshots, preset thumbnails, and active LAN clients.
    public func createCGImage(from image: CIImage, size: CGSize) -> CGImage? {
        let w = max(1, Int(size.width.rounded()))
        let h = max(1, Int(size.height.rounded()))
        let rect = CGRect(x: 0, y: 0, width: w, height: h)
        return ciContext.createCGImage(image, from: rect, format: .BGRA8, colorSpace: colorSpace)
    }

    /// Creates a `CGImage` directly from an already-rendered BGRA `CVPixelBuffer` via VideoToolbox
    /// without re-running Metal/CoreImage shaders (ideal for snapshots & LAN JPEG encoding).
    public func createCGImage(from pixelBuffer: CVPixelBuffer) -> CGImage? {
        var cgImage: CGImage?
        let status = VTCreateCGImageFromCVPixelBuffer(pixelBuffer, options: nil, imageOut: &cgImage)
        if status == noErr, let img = cgImage {
            return img
        }
        let w = CVPixelBufferGetWidth(pixelBuffer)
        let h = CVPixelBufferGetHeight(pixelBuffer)
        return createCGImage(from: CIImage(cvPixelBuffer: pixelBuffer), size: CGSize(width: w, height: h))
    }

    private func isOpaqueFullCanvasLayer(_ layer: SceneLayer, sourceConfig: VideoSourceConfig?) -> Bool {
        let r = layer.transform.rect
        guard r.x >= -0.001 && r.x <= 0.001 && r.y >= -0.001 && r.y <= 0.001 && r.width >= 0.999 && r.height >= 0.999 else { return false }
        guard layer.transform.opacity >= 0.999 else { return false }
        guard layer.transform.cornerRadius <= 0.5 else { return false }
        guard abs(layer.transform.rotationDegrees) <= 0.01 else { return false }
        guard !layer.transform.dropShadow else { return false }
        guard layer.transform.scaleMode != .aspectFit else { return false }
        guard !layer.chromaKey.enabled else { return false }
        guard layer.virtualBackground.mode == .off else { return false }
        if let cfg = sourceConfig, cfg.kind == .whiteboard && cfg.whiteboardStyle == .transparent {
            return false
        }
        if let cfg = sourceConfig, cfg.kind == .solidColor && cfg.primaryColor.a < 0.999 {
            return false
        }
        return true
    }

    // MARK: - Per-Layer Rendering Pipeline

    private func resolveSourceImage(
        config: VideoSourceConfig?,
        providedImage: CIImage?,
        layerSourceID: UUID,
        whiteboardStrokes: [UUID: [DrawingStroke]],
        canvasSize: CGSize
    ) -> CIImage? {
        if let cfg = config, cfg.kind == .whiteboard {
            let strokes = whiteboardStrokes[layerSourceID] ?? []
            return overlayRenderer.renderWhiteboard(
                style: cfg.whiteboardStyle,
                strokes: strokes,
                size: canvasSize
            )
        }

        if let img = providedImage, !img.extent.isEmpty {
            return img
        }

        if let cfg = config, cfg.kind == .solidColor {
            return renderSolidOrGradientFallback(config: cfg, size: canvasSize)
        }

        return nil
    }

    private func renderLayer(
        sourceImage: CIImage,
        layer: SceneLayer,
        canvasSize: CGSize
    ) -> CIImage? {
        let destRect = layer.transform.rect.toCoreImageRect(canvasSize: canvasSize)
        guard destRect.width >= 1, destRect.height >= 1 else { return nil }

        // 0. Normalize source image origin to (0,0) and preserve raw un-blurred input for Vision
        let srcExtent = sourceImage.extent
        guard srcExtent.width >= 1, srcExtent.height >= 1 else { return nil }
        let rawPixelBuffer: CVPixelBuffer? = (srcExtent.origin == .zero) ? sourceImage.pixelBuffer : nil
        var img = srcExtent.origin == .zero
            ? sourceImage
            : sourceImage.transformed(by: CGAffineTransform(translationX: -srcExtent.origin.x, y: -srcExtent.origin.y))
        let rawSourceForVision = img

        // 1. Apply Virtual Background -> Chroma Key -> Face Tracking -> Color & Effects
        if layer.virtualBackground.mode != .off {
            img = virtualBG.apply(to: img, config: layer.virtualBackground, layerID: layer.id)
        } else {
            virtualBG.resetState(for: layer.id)
        }
        if layer.chromaKey.enabled {
            img = chromaKey.apply(to: img, config: layer.chromaKey)
        }
        if layer.faceTracking.autoFraming || layer.faceTracking.faceEffect != .none {
            img = faceTracking.apply(
                to: img,
                config: layer.faceTracking,
                layerID: layer.id,
                detectionSource: rawSourceForVision,
                detectionPixelBuffer: rawPixelBuffer
            )
        } else {
            faceTracking.resetState(for: layer.id)
        }
        if !layer.color.isIdentity {
            img = colorEffects.apply(to: img, config: layer.color)
        }

        img = normalizeOrigin(img)
        guard img.extent.width >= 1, img.extent.height >= 1 else { return nil }

        // 2. Apply edge crop insets (top/bottom in UI coords -> CoreImage bottom-left)
        let crop = layer.transform.crop
        if crop.top > 0.0005 || crop.bottom > 0.0005 || crop.left > 0.0005 || crop.right > 0.0005 {
            let w = img.extent.width
            let h = img.extent.height
            let leftPx = CGFloat(min(max(crop.left, 0), 0.49)) * w
            let rightPx = CGFloat(min(max(crop.right, 0), 0.49)) * w
            let topPx = CGFloat(min(max(crop.top, 0), 0.49)) * h
            let bottomPx = CGFloat(min(max(crop.bottom, 0), 0.49)) * h

            let cropRect = CGRect(
                x: leftPx,
                y: bottomPx,
                width: max(1, w - leftPx - rightPx),
                height: max(1, h - topPx - bottomPx)
            )
            img = normalizeOrigin(img.cropped(to: cropRect))
        }

        // 3. Apply Flip Horizontal / Flip Vertical
        if layer.transform.flipHorizontal {
            let w = img.extent.width
            let flipH = CGAffineTransform(scaleX: -1, y: 1)
                .concatenating(CGAffineTransform(translationX: w, y: 0))
            img = img.transformed(by: flipH)
        }
        if layer.transform.flipVertical {
            let h = img.extent.height
            let flipV = CGAffineTransform(scaleX: 1, y: -1)
                .concatenating(CGAffineTransform(translationX: 0, y: h))
            img = img.transformed(by: flipV)
        }
        img = normalizeOrigin(img)

        // 4. Apply Digital Zoom (1x - 8x) + PanX/PanY (-1...1)
        let zoom = CGFloat(min(max(layer.transform.zoom, 1.0), 8.0))
        if zoom > 1.001 {
            let w = img.extent.width
            let h = img.extent.height
            let visW = w / zoom
            let visH = h / zoom
            let maxPanX = (w - visW) * 0.5
            let maxPanY = (h - visH) * 0.5

            let panX = CGFloat(min(max(layer.transform.panX, -1.0), 1.0))
            let panY = CGFloat(min(max(layer.transform.panY, -1.0), 1.0))
            // Negative panY because UI positive panY pans downward (lower CoreImage Y)
            let centerX = w * 0.5 + panX * maxPanX
            let centerY = h * 0.5 - panY * maxPanY

            let zoomRect = CGRect(
                x: min(max(centerX - visW * 0.5, 0), w - visW),
                y: min(max(centerY - visH * 0.5, 0), h - visH),
                width: visW,
                height: visH
            )
            img = normalizeOrigin(img.cropped(to: zoomRect))
        }

        // 5. Scale Mode (`aspectFill`, `aspectFit`, `stretch`) into `destRect`
        let curW = img.extent.width
        let curH = img.extent.height
        guard curW >= 1, curH >= 1 else { return nil }

        let sx: CGFloat
        let sy: CGFloat
        switch layer.transform.scaleMode {
        case .aspectFill:
            let s = max(destRect.width / curW, destRect.height / curH)
            sx = s
            sy = s
        case .aspectFit:
            let s = min(destRect.width / curW, destRect.height / curH)
            sx = s
            sy = s
        case .stretch:
            sx = destRect.width / curW
            sy = destRect.height / curH
        }

        let scaledW = curW * sx
        let scaledH = curH * sy
        let offsetX = destRect.origin.x + (destRect.width - scaledW) * 0.5
        let offsetY = destRect.origin.y + (destRect.height - scaledH) * 0.5

        let isIdentityPlacement =
            abs(sx - 1.0) < 0.0005 &&
            abs(sy - 1.0) < 0.0005 &&
            abs(offsetX) < 0.25 &&
            abs(offsetY) < 0.25

        if !isIdentityPlacement {
            let placeTransform = CGAffineTransform(scaleX: sx, y: sy)
                .concatenating(CGAffineTransform(translationX: offsetX, y: offsetY))
            img = img.transformed(by: placeTransform)
        }
        if img.extent != destRect {
            img = img.cropped(to: destRect)
        }

        let frameRect: CGRect
        if layer.transform.scaleMode == .aspectFit {
            let fitted = img.extent.intersection(destRect)
            frameRect = fitted.isEmpty ? destRect : fitted
        } else {
            frameRect = destRect
        }

        let resScale = canvasSize.height / 1080.0

        // 6. Rounded Corners (`cornerRadius`)
        let rawRadius = CGFloat(max(0, layer.transform.cornerRadius)) * resScale
        let radius = min(rawRadius, min(frameRect.width, frameRect.height) * 0.5)
        if radius > 0.5, let mask = roundedRectMask(rect: frameRect, radius: radius, color: .white) {
            if let sourceIn = CIFilter(name: "CISourceInCompositing") {
                sourceIn.setValue(img, forKey: kCIInputImageKey)
                sourceIn.setValue(mask, forKey: kCIInputBackgroundImageKey)
                if let masked = sourceIn.outputImage?.cropped(to: frameRect) {
                    img = masked
                }
            }
        }

        // 7. Optional Border (`borderWidth` & `borderColor`)
        let borderW = CGFloat(max(0, layer.transform.borderWidth)) * resScale
        if borderW > 0.4, layer.transform.borderColor.a > 0.01 {
            if let borderOverlay = makeBorderRing(
                rect: frameRect,
                radius: radius,
                borderWidth: borderW,
                color: layer.transform.borderColor.ciColor
            ) {
                img = borderOverlay.composited(over: img)
            }
        }

        // 8. Optional Rotation around layer center (positive degrees = clockwise)
        if abs(layer.transform.rotationDegrees) > 0.01 {
            let radians = CGFloat(-layer.transform.rotationDegrees * .pi / 180.0)
            let cx = frameRect.midX
            let cy = frameRect.midY
            let rotate = CGAffineTransform(translationX: -cx, y: -cy)
                .concatenating(CGAffineTransform(rotationAngle: radians))
                .concatenating(CGAffineTransform(translationX: cx, y: cy))
            img = img.transformed(by: rotate)
        }

        // 9. Optional Drop Shadow
        if layer.transform.dropShadow {
            img = applyDropShadow(to: img, scale: resScale)
        }

        // 10. Opacity (note: CIColorMatrix operates on unpremultiplied pixels)
        let opacity = min(max(layer.transform.opacity, 0.0), 1.0)
        if opacity < 0.999, let alphaFilter = CIFilter(name: "CIColorMatrix") {
            alphaFilter.setValue(img, forKey: kCIInputImageKey)
            alphaFilter.setValue(CIVector(x: 1, y: 0, z: 0, w: 0), forKey: "inputRVector")
            alphaFilter.setValue(CIVector(x: 0, y: 1, z: 0, w: 0), forKey: "inputGVector")
            alphaFilter.setValue(CIVector(x: 0, y: 0, z: 1, w: 0), forKey: "inputBVector")
            alphaFilter.setValue(CIVector(x: 0, y: 0, z: 0, w: CGFloat(opacity)), forKey: "inputAVector")
            alphaFilter.setValue(CIVector(x: 0, y: 0, z: 0, w: 0), forKey: "inputBiasVector")
            if let faded = alphaFilter.outputImage {
                img = faded
            }
        }

        return img
    }

    // MARK: - GPU Geometry, Border, Shadow & Transition Helpers

    private func normalizeOrigin(_ image: CIImage) -> CIImage {
        let ext = image.extent
        guard ext.origin != .zero else { return image }
        return image.transformed(by: CGAffineTransform(translationX: -ext.origin.x, y: -ext.origin.y))
    }

    private func roundedRectMask(rect: CGRect, radius: CGFloat, color: CIColor) -> CIImage? {
        guard rect.width >= 1, rect.height >= 1 else { return nil }
        if let gen = CIFilter(name: "CIRoundedRectangleGenerator") {
            gen.setValue(CIVector(cgRect: rect), forKey: "inputExtent")
            gen.setValue(Float(radius), forKey: "inputRadius")
            gen.setValue(color, forKey: kCIInputColorKey)
            if let out = gen.outputImage {
                return out.cropped(to: rect)
            }
        }

        // CoreGraphics fallback if filter unavailable
        let w = max(2, Int(rect.width.rounded()))
        let h = max(2, Int(rect.height.rounded()))
        guard let ctx = CGContext(
            data: nil,
            width: w,
            height: h,
            bitsPerComponent: 8,
            bytesPerRow: w * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return nil
        }
        ctx.clear(CGRect(x: 0, y: 0, width: w, height: h))
        let path = CGPath(
            roundedRect: CGRect(x: 0, y: 0, width: w, height: h),
            cornerWidth: radius,
            cornerHeight: radius,
            transform: nil
        )
        ctx.addPath(path)
        ctx.setFillColor(CGColor(red: color.red, green: color.green, blue: color.blue, alpha: color.alpha))
        ctx.fillPath()
        guard let cg = ctx.makeImage() else { return nil }
        return CIImage(cgImage: cg)
            .transformed(by: CGAffineTransform(translationX: rect.origin.x, y: rect.origin.y))
    }

    private func makeBorderRing(
        rect: CGRect,
        radius: CGFloat,
        borderWidth: CGFloat,
        color: CIColor
    ) -> CIImage? {
        let bw = min(borderWidth, min(rect.width, rect.height) * 0.45)
        guard bw > 0.1 else { return nil }

        let innerRect = rect.insetBy(dx: bw, dy: bw)
        guard let outer = roundedRectMask(rect: rect, radius: radius, color: color) else { return nil }
        guard innerRect.width >= 1, innerRect.height >= 1,
              let inner = roundedRectMask(rect: innerRect, radius: max(0, radius - bw), color: .white),
              let sourceOut = CIFilter(name: "CISourceOutCompositing") else {
            return outer
        }

        sourceOut.setValue(outer, forKey: kCIInputImageKey)
        sourceOut.setValue(inner, forKey: kCIInputBackgroundImageKey)
        return sourceOut.outputImage?.cropped(to: rect)
    }

    private func applyDropShadow(to image: CIImage, scale: CGFloat) -> CIImage {
        guard let tint = CIFilter(name: "CIColorMatrix") else { return image }
        tint.setValue(image, forKey: kCIInputImageKey)
        tint.setValue(CIVector(x: 0, y: 0, z: 0, w: 0), forKey: "inputRVector")
        tint.setValue(CIVector(x: 0, y: 0, z: 0, w: 0), forKey: "inputGVector")
        tint.setValue(CIVector(x: 0, y: 0, z: 0, w: 0), forKey: "inputBVector")
        tint.setValue(CIVector(x: 0, y: 0, z: 0, w: 0.52), forKey: "inputAVector")
        tint.setValue(CIVector(x: 0, y: 0, z: 0, w: 0), forKey: "inputBiasVector")

        guard let shadowShape = tint.outputImage else { return image }
        let blurSigma = max(6.0, Double(14.0 * scale))
        let offsetY = -8.0 * scale
        let blurredShadow = shadowShape
            .transformed(by: CGAffineTransform(translationX: 0, y: offsetY))
            .applyingGaussianBlur(sigma: blurSigma)

        return image.composited(over: blurredShadow)
    }

    private func renderSolidOrGradientFallback(config: VideoSourceConfig, size: CGSize) -> CIImage {
        let rect = CGRect(origin: .zero, size: size)
        if config.useGradient, let grad = CIFilter(name: "CILinearGradient") {
            grad.setValue(CIVector(x: 0, y: size.height), forKey: "inputPoint0")
            grad.setValue(config.primaryColor.ciColor, forKey: "inputColor0")
            grad.setValue(CIVector(x: size.width, y: 0), forKey: "inputPoint1")
            grad.setValue(config.secondaryColor.ciColor, forKey: "inputColor1")
            if let out = grad.outputImage {
                return out.cropped(to: rect)
            }
        }
        return CIImage(color: config.primaryColor.ciColor).cropped(to: rect)
    }

    private func dissolve(from: CIImage, to: CIImage, time: Double, rect: CGRect) -> CIImage {
        guard let filter = CIFilter(name: "CIDissolveTransition") else {
            return time >= 0.5 ? to : from
        }
        filter.setValue(from, forKey: kCIInputImageKey)
        filter.setValue(to, forKey: kCIInputTargetImageKey)
        filter.setValue(Float(min(max(time, 0), 1)), forKey: kCIInputTimeKey)
        return filter.outputImage?.cropped(to: rect) ?? to
    }

    private func scaleCentered(_ image: CIImage, scale: CGFloat, in rect: CGRect) -> CIImage {
        let cx = rect.midX
        let cy = rect.midY
        let transform = CGAffineTransform(translationX: -cx, y: -cy)
            .concatenating(CGAffineTransform(scaleX: scale, y: scale))
            .concatenating(CGAffineTransform(translationX: cx, y: cy))
        return image.clampedToExtent().transformed(by: transform).cropped(to: rect)
    }

    private func smoothstep(_ t: Double) -> Double {
        let x = min(max(t, 0.0), 1.0)
        return x * x * (3.0 - 2.0 * x)
    }

    // MARK: - Pixel Buffer Pool Management

    private func ensurePixelBufferPool(width: Int, height: Int) -> CVPixelBufferPool? {
        let key = PoolKey(width: width, height: height)
        poolLock.lock()
        defer { poolLock.unlock() }

        if let existing = pixelBufferPools[key] {
            return existing
        }

        // Keep at most 2 concurrent pools (Program + Studio Preview) to bound IOSurface VRAM footprint.
        if pixelBufferPools.count >= 2 {
            for oldPool in pixelBufferPools.values {
                CVPixelBufferPoolFlush(oldPool, .excessBuffers)
            }
            pixelBufferPools.removeAll()
        }

        let poolAttributes: [String: Any] = [
            kCVPixelBufferPoolMinimumBufferCountKey as String: 3,
            kCVPixelBufferPoolMaximumBufferAgeKey as String: 1.5
        ]
        let pixelBufferAttributes: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: width,
            kCVPixelBufferHeightKey as String: height,
            kCVPixelBufferMetalCompatibilityKey as String: true,
            kCVPixelBufferCGImageCompatibilityKey as String: true,
            kCVPixelBufferCGBitmapContextCompatibilityKey as String: true,
            kCVPixelBufferIOSurfacePropertiesKey as String: [:]
        ]

        var newPool: CVPixelBufferPool?
        let status = CVPixelBufferPoolCreate(
            kCFAllocatorDefault,
            poolAttributes as CFDictionary,
            pixelBufferAttributes as CFDictionary,
            &newPool
        )
        guard status == kCVReturnSuccess, let pool = newPool else {
            return nil
        }

        pixelBufferPools[key] = pool
        return pool
    }
}
