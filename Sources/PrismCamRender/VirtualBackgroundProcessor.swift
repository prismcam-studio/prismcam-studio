import Foundation
import AVFoundation
import CoreImage
import CoreGraphics
import CoreMedia
import CoreVideo
import ImageIO
import QuartzCore
import Vision
import PrismCamCore

/// Real-time Apple Neural Engine AI person segmentation and virtual background processor.
/// Supports temporal EMA mask smoothing, edge feathering, blur, transparent cutouts,
/// solid colors, cached procedural studio backdrops, custom image backdrops, and looping video backdrops.
public final class VirtualBackgroundProcessor {
    public static let defaultLayerID = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!

    /// Zero-CoreImage payload handed directly to `MetalFastCompositor` so all 6 active
    /// Virtual Background modes run inside the single-pass Tier 1 FP16 Metal pipeline.
    public struct FastMatteInput {
        public let mattePixelBuffer: CVPixelBuffer
        public let mode: VirtualBackgroundMode
        public let blurRadius: Float
        public let edgeFeather: Float
        public let solidColor: RGBA
        public let backdropCGImage: CGImage?
        public let backdropVideoBuffer: CVPixelBuffer?

        public init(
            mattePixelBuffer: CVPixelBuffer,
            mode: VirtualBackgroundMode,
            blurRadius: Float = 18.0,
            edgeFeather: Float = 1.5,
            solidColor: RGBA = .darkSlate,
            backdropCGImage: CGImage? = nil,
            backdropVideoBuffer: CVPixelBuffer? = nil
        ) {
            self.mattePixelBuffer = mattePixelBuffer
            self.mode = mode
            self.blurRadius = blurRadius
            self.edgeFeather = edgeFeather
            self.solidColor = solidColor
            self.backdropCGImage = backdropCGImage
            self.backdropVideoBuffer = backdropVideoBuffer
        }
    }

    private struct BackdropCacheKey: Hashable {
        let style: BuiltInBackdropStyle
        let width: Int
        let height: Int
    }

    private final class LoopingVideoBackdropReader {
        let path: String
        private let lock = NSLock()
        private var player: AVPlayer?
        private var playerItem: AVPlayerItem?
        private var videoOutput: AVPlayerItemVideoOutput?
        private var endObserver: NSObjectProtocol?
        private var cachedPixelBuffer: CVPixelBuffer?
        private var cachedFrame: CIImage?
        private var isStopped: Bool = false

        init?(path: String) {
            let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return nil }

            let url: URL
            if trimmed.hasPrefix("file://"), let parsed = URL(string: trimmed) {
                url = parsed
            } else {
                url = URL(fileURLWithPath: trimmed)
            }

            guard FileManager.default.fileExists(atPath: url.path) else {
                return nil
            }

            self.path = trimmed

            let asset = AVURLAsset(url: url)
            let item = AVPlayerItem(asset: asset)

            let outputAttrs: [String: Any] = [
                kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_32BGRA),
                kCVPixelBufferMetalCompatibilityKey as String: true,
                kCVPixelBufferIOSurfacePropertiesKey as String: [:]
            ]
            let output = AVPlayerItemVideoOutput(pixelBufferAttributes: outputAttrs)
            item.add(output)

            let avPlayer = AVPlayer(playerItem: item)
            avPlayer.actionAtItemEnd = .none
            avPlayer.isMuted = true
            avPlayer.volume = 0

            self.player = avPlayer
            self.playerItem = item
            self.videoOutput = output

            self.endObserver = NotificationCenter.default.addObserver(
                forName: .AVPlayerItemDidPlayToEndTime,
                object: item,
                queue: nil
            ) { [weak self] _ in
                self?.handleDidPlayToEnd()
            }

            avPlayer.play()
        }

        deinit {
            stop()
        }

        private func handleDidPlayToEnd() {
            lock.lock()
            guard !isStopped, let avPlayer = player else {
                lock.unlock()
                return
            }
            lock.unlock()

            avPlayer.seek(to: .zero, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] _ in
                guard let self else { return }
                self.lock.lock()
                let activePlayer = self.isStopped ? nil : self.player
                self.lock.unlock()
                activePlayer?.play()
            }
        }

        func latestPixelBuffer() -> CVPixelBuffer? {
            lock.lock()
            guard !isStopped,
                  let avPlayer = player,
                  let item = playerItem,
                  let output = videoOutput else {
                let fallback = cachedPixelBuffer
                lock.unlock()
                return fallback
            }
            let cached = cachedPixelBuffer
            lock.unlock()

            if item.status == .failed {
                return cached
            }

            if item.status == .readyToPlay && avPlayer.rate == 0 && avPlayer.timeControlStatus == .paused {
                avPlayer.play()
            }

            let hostTime = CACurrentMediaTime()
            let hostItemTime = output.itemTime(forHostTime: hostTime)
            let currentItemTime = avPlayer.currentTime()

            var candidateTime: CMTime?
            if hostItemTime.isValid && !hostItemTime.isIndefinite && output.hasNewPixelBuffer(forItemTime: hostItemTime) {
                candidateTime = hostItemTime
            } else if currentItemTime.isValid && !currentItemTime.isIndefinite && output.hasNewPixelBuffer(forItemTime: currentItemTime) {
                candidateTime = currentItemTime
            } else if cached == nil && item.status == .readyToPlay && currentItemTime.isValid && !currentItemTime.isIndefinite {
                candidateTime = currentItemTime
            }

            if let time = candidateTime,
               let pixelBuffer = output.copyPixelBuffer(forItemTime: time, itemTimeForDisplay: nil) {
                lock.lock()
                if !isStopped {
                    cachedPixelBuffer = pixelBuffer
                    cachedFrame = nil
                }
                lock.unlock()
                return pixelBuffer
            }

            return cached
        }

        func latestFrame() -> CIImage? {
            if let pb = latestPixelBuffer() {
                lock.lock()
                if let existing = cachedFrame {
                    lock.unlock()
                    return existing
                }
                lock.unlock()
                let img = CIImage(cvPixelBuffer: pb)
                lock.lock()
                if !isStopped {
                    cachedFrame = img
                }
                lock.unlock()
                return img
            }
            lock.lock()
            defer { lock.unlock() }
            return cachedFrame
        }

        func stop() {
            lock.lock()
            if isStopped {
                lock.unlock()
                return
            }
            isStopped = true
            let obs = endObserver
            let oldPlayer = player
            let oldItem = playerItem
            let oldOutput = videoOutput
            endObserver = nil
            player = nil
            playerItem = nil
            videoOutput = nil
            cachedPixelBuffer = nil
            cachedFrame = nil
            lock.unlock()

            if let obs {
                NotificationCenter.default.removeObserver(obs)
            }
            oldPlayer?.pause()
            oldPlayer?.replaceCurrentItem(with: nil)
            if let oldItem, let oldOutput {
                oldItem.remove(oldOutput)
            }
        }
    }

    private final class LayerMaskState {
        var buffers: [CVPixelBuffer] = []
        var activeIndex: Int = 0
        var width: Int = 0
        var height: Int = 0
        var hasValidMask: Bool = false
        var lastSegmentationTime: CFTimeInterval = 0
        var isSegmentingAsync: Bool = false
        var latestRawMask: CIImage?

        // Zero-CoreImage OneComponent8 (r8Unorm) ping-pong matte buffers for Tier 1 Metal Virtual Background
        var r8Buffers: [CVPixelBuffer] = []
        var r8ActiveIndex: Int = 0
        var r8Width: Int = 0
        var r8Height: Int = 0
        var hasValidR8Mask: Bool = false
        var latestRawR8Mask: CVPixelBuffer?

        func ensureR8PingPongBuffers(width: Int, height: Int) -> Bool {
            if self.r8Width == width && self.r8Height == height && r8Buffers.count == 2 {
                return true
            }
            let attrs: [String: Any] = [
                kCVPixelBufferMetalCompatibilityKey as String: true,
                kCVPixelBufferIOSurfacePropertiesKey as String: [:]
            ]
            var created: [CVPixelBuffer] = []
            for _ in 0..<2 {
                var pb: CVPixelBuffer?
                let status = CVPixelBufferCreate(
                    kCFAllocatorDefault,
                    width,
                    height,
                    kCVPixelFormatType_OneComponent8,
                    attrs as CFDictionary,
                    &pb
                )
                guard status == kCVReturnSuccess, let valid = pb else { return false }
                created.append(valid)
            }
            r8Buffers = created
            r8ActiveIndex = 0
            self.r8Width = width
            self.r8Height = height
            hasValidR8Mask = false
            return true
        }

        func ensurePingPongBuffers(width: Int, height: Int) -> Bool {
            if self.width == width && self.height == height && buffers.count == 2 {
                return true
            }
            let attrs: [String: Any] = [
                kCVPixelBufferMetalCompatibilityKey as String: true,
                kCVPixelBufferIOSurfacePropertiesKey as String: [:]
            ]
            var created: [CVPixelBuffer] = []
            for _ in 0..<2 {
                var pb: CVPixelBuffer?
                let status = CVPixelBufferCreate(
                    kCFAllocatorDefault,
                    width,
                    height,
                    kCVPixelFormatType_32BGRA,
                    attrs as CFDictionary,
                    &pb
                )
                guard status == kCVReturnSuccess, let valid = pb else { return false }
                created.append(valid)
            }
            buffers = created
            activeIndex = 0
            self.width = width
            self.height = height
            hasValidMask = false
            return true
        }
    }

    private let ciContextLock = NSLock()
    private let ciContextProvider: () -> CIContext
    private var _ciContext: CIContext?
    private var ciContext: CIContext {
        ciContextLock.lock()
        defer { ciContextLock.unlock() }
        if let existing = _ciContext {
            return existing
        }
        let created = ciContextProvider()
        _ciContext = created
        return created
    }

    private let sRGBColorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
    private let lock = NSLock()
    private let segmentationQueue = DispatchQueue(
        label: "com.prismcam.render.virtualbg.ane",
        qos: .userInitiated,
        autoreleaseFrequency: .workItem
    )
    private var reusableRequests: [SegmentationQuality: VNGeneratePersonSegmentationRequest] = [:]

    private var layerStates: [UUID: LayerMaskState] = [:]
    private var backdropCache: [BackdropCacheKey: CIImage] = [:]
    private var backdropCGImageCache: [BackdropCacheKey: CGImage] = [:]
    private var customImageCache: [String: CIImage] = [:]
    private var customCGImageCache: [String: CGImage] = [:]
    private var layerVideoPaths: [UUID: String] = [:]
    private var videoReaders: [String: LoopingVideoBackdropReader] = [:]

    public init(ciContext: CIContext? = nil) {
        if let ctx = ciContext {
            self._ciContext = ctx
            self.ciContextProvider = { ctx }
        } else {
            self.ciContextProvider = {
                if let device = MTLCreateSystemDefaultDevice() {
                    return CIContext(mtlDevice: device, options: [.cacheIntermediates: false])
                } else {
                    return CIContext(options: [.useSoftwareRenderer: true, .cacheIntermediates: false])
                }
            }
        }
    }

    public init(ciContextProvider: @escaping () -> CIContext) {
        self.ciContextProvider = ciContextProvider
    }

    deinit {
        let readers: [LoopingVideoBackdropReader]
        lock.lock()
        readers = Array(videoReaders.values)
        videoReaders.removeAll()
        layerVideoPaths.removeAll()
        lock.unlock()

        for reader in readers {
            reader.stop()
        }
    }

    /// Clears cached temporal smoothing masks and active custom video background readers (for a specific layer or all layers).
    public func resetState(for layerID: UUID? = nil) {
        var readersToStop: [LoopingVideoBackdropReader] = []
        lock.lock()
        if let id = layerID {
            layerStates.removeValue(forKey: id)
            if let oldPath = layerVideoPaths.removeValue(forKey: id),
               !layerVideoPaths.values.contains(oldPath),
               let oldReader = videoReaders.removeValue(forKey: oldPath) {
                readersToStop.append(oldReader)
            }
        } else {
            layerStates.removeAll()
            layerVideoPaths.removeAll()
            backdropCGImageCache.removeAll()
            customCGImageCache.removeAll()
            readersToStop = Array(videoReaders.values)
            videoReaders.removeAll()
        }
        lock.unlock()

        for reader in readersToStop {
            reader.stop()
        }
    }

    // MARK: - Zero-CoreImage Tier 1 Metal Fast Matte Path

    /// Generates (or returns the cached temporally-smoothed) `OneComponent8` Apple Neural Engine
    /// person segmentation matte + backdrop assets for direct Tier 1 FP16 Metal compositing.
    /// Never initializes `CIContext`!
    public func prepareFastMatte(
        for sourcePixelBuffer: CVPixelBuffer,
        config: VirtualBackgroundConfig,
        layerID: UUID = VirtualBackgroundProcessor.defaultLayerID,
        canvasSize: CGSize = CGSize(width: 1280, height: 720)
    ) -> FastMatteInput? {
        guard config.mode != .off else {
            releaseVideoReaderIfNeeded(for: layerID)
            return nil
        }
        if config.mode != .customVideo {
            releaseVideoReaderIfNeeded(for: layerID)
        }

        let now = CACurrentMediaTime()
        lock.lock()
        let state = layerStates[layerID] ?? {
            let s = LayerMaskState()
            layerStates[layerID] = s
            return s
        }()
        let hasSmoothed = state.hasValidR8Mask && !state.r8Buffers.isEmpty
        let useSmoothed = config.temporalSmoothing > 0.01 && hasSmoothed
        let existingMatte: CVPixelBuffer? = useSmoothed
            ? state.r8Buffers[state.r8ActiveIndex]
            : state.latestRawR8Mask
        let minSegInterval: CFTimeInterval = (config.quality == .accurate) ? 0.066 : 0.050
        let shouldDispatchAsync = !state.isSegmentingAsync && (existingMatte == nil || (now - state.lastSegmentationTime) >= minSegInterval)
        if shouldDispatchAsync {
            state.isSegmentingAsync = true
            state.lastSegmentationTime = now
        }
        lock.unlock()

        let activeMatte: CVPixelBuffer?
        if let cached = existingMatte {
            activeMatte = cached
            if shouldDispatchAsync {
                let quality = config.quality
                let smoothing = config.temporalSmoothing
                segmentationQueue.async { [weak self] in
                    guard let self else { return }
                    let freshMask = self.segmentPersonMaskPixelBuffer(from: sourcePixelBuffer, quality: quality)
                    if let freshMask {
                        _ = self.applyTemporalSmoothingR8(
                            currentMask: freshMask,
                            smoothing: smoothing,
                            layerID: layerID
                        )
                    }
                    self.lock.lock()
                    self.layerStates[layerID]?.isSegmentingAsync = false
                    if let freshMask {
                        self.layerStates[layerID]?.latestRawR8Mask = freshMask
                    }
                    self.lock.unlock()
                }
            }
        } else if shouldDispatchAsync {
            // Dispatch first ANE segmentation asynchronously so frame #1 never stalls the render thread!
            let quality = config.quality
            let smoothing = config.temporalSmoothing
            segmentationQueue.async { [weak self] in
                guard let self else { return }
                let freshMask = self.segmentPersonMaskPixelBuffer(from: sourcePixelBuffer, quality: quality)
                if let freshMask {
                    _ = self.applyTemporalSmoothingR8(
                        currentMask: freshMask,
                        smoothing: smoothing,
                        layerID: layerID
                    )
                }
                self.lock.lock()
                self.layerStates[layerID]?.isSegmentingAsync = false
                if let freshMask {
                    self.layerStates[layerID]?.latestRawR8Mask = freshMask
                }
                self.lock.unlock()
            }
            activeMatte = nil
        } else {
            activeMatte = nil
        }

        guard let mattePB = activeMatte else {
            return nil
        }

        var backdropCG: CGImage? = nil
        var backdropVideoPB: CVPixelBuffer? = nil
        var effectiveMode = config.mode

        switch config.mode {
        case .off, .blur, .remove, .solidColor:
            break
        case .builtInStudio:
            let capSize = CGSize(
                width: min(max(320, canvasSize.width), 1280),
                height: min(max(180, canvasSize.height), 720)
            )
            backdropCG = studioBackdropCGImage(style: config.builtInBackdrop, size: capSize)
        case .customImage:
            if let path = config.customImagePath, !path.isEmpty,
               let loaded = loadCustomBackdropCGImage(path: path) {
                backdropCG = loaded
            } else {
                effectiveMode = .solidColor
            }
        case .customVideo:
            if let path = config.customVideoPath, !path.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
               let videoPB = loadCustomVideoPixelBuffer(path: path, layerID: layerID) {
                backdropVideoPB = videoPB
            } else {
                if config.customVideoPath?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true {
                    releaseVideoReaderIfNeeded(for: layerID)
                }
                backdropCG = studioBackdropCGImage(style: .darkGradient, size: CGSize(width: 960, height: 540))
                effectiveMode = .builtInStudio
            }
        }

        return FastMatteInput(
            mattePixelBuffer: mattePB,
            mode: effectiveMode,
            blurRadius: Float(min(max(config.blurRadius, 1.0), 60.0)),
            edgeFeather: Float(min(max(config.edgeFeather, 0.0), 12.0)),
            solidColor: config.replacementColor,
            backdropCGImage: backdropCG,
            backdropVideoBuffer: backdropVideoPB
        )
    }

    private func segmentPersonMaskPixelBuffer(from pixelBuffer: CVPixelBuffer, quality: SegmentationQuality) -> CVPixelBuffer? {
        lock.lock()
        let request: VNGeneratePersonSegmentationRequest
        if let cached = reusableRequests[quality] {
            request = cached
        } else {
            let created = VNGeneratePersonSegmentationRequest()
            switch quality {
            case .fast: created.qualityLevel = .fast
            case .balanced: created.qualityLevel = .balanced
            case .accurate: created.qualityLevel = .accurate
            }
            created.outputPixelFormat = kCVPixelFormatType_OneComponent8
            reusableRequests[quality] = created
            request = created
        }
        lock.unlock()

        let handler = VNImageRequestHandler(cvPixelBuffer: pixelBuffer, options: [:])
        do {
            try handler.perform([request])
            guard let observation = request.results?.first as? VNPixelBufferObservation else {
                return nil
            }
            return observation.pixelBuffer
        } catch {
            return nil
        }
    }

    /// Zero-CoreImage fixed-point EMA temporal smoothing directly on Vision's tiny `OneComponent8`
    /// matte (`~512×384`, < 0.06 ms on Apple Silicon).
    private func applyTemporalSmoothingR8(
        currentMask: CVPixelBuffer,
        smoothing: Double,
        layerID: UUID
    ) -> CVPixelBuffer {
        let clampedSmoothing = min(max(smoothing, 0.0), 0.85)
        let w = CVPixelBufferGetWidth(currentMask)
        let h = CVPixelBufferGetHeight(currentMask)
        guard clampedSmoothing > 0.01, w > 0, h > 0,
              CVPixelBufferGetPixelFormatType(currentMask) == kCVPixelFormatType_OneComponent8 else {
            return currentMask
        }

        lock.lock()
        let state = layerStates[layerID] ?? {
            let s = LayerMaskState()
            layerStates[layerID] = s
            return s
        }()
        guard state.ensureR8PingPongBuffers(width: w, height: h) else {
            lock.unlock()
            return currentMask
        }
        let hasPrev = state.hasValidR8Mask
        let prevBuffer = state.r8Buffers[state.r8ActiveIndex]
        let nextIndex = (state.r8ActiveIndex + 1) % 2
        let dstBuffer = state.r8Buffers[nextIndex]
        lock.unlock()

        CVPixelBufferLockBaseAddress(currentMask, .readOnly)
        CVPixelBufferLockBaseAddress(dstBuffer, [])
        if hasPrev {
            CVPixelBufferLockBaseAddress(prevBuffer, .readOnly)
        }
        defer {
            if hasPrev {
                CVPixelBufferUnlockBaseAddress(prevBuffer, .readOnly)
            }
            CVPixelBufferUnlockBaseAddress(dstBuffer, [])
            CVPixelBufferUnlockBaseAddress(currentMask, .readOnly)
        }

        guard let curBase = CVPixelBufferGetBaseAddress(currentMask)?.assumingMemoryBound(to: UInt8.self),
              let dstBase = CVPixelBufferGetBaseAddress(dstBuffer)?.assumingMemoryBound(to: UInt8.self) else {
            return currentMask
        }
        let curStride = CVPixelBufferGetBytesPerRow(currentMask)
        let dstStride = CVPixelBufferGetBytesPerRow(dstBuffer)

        if hasPrev, let prevBase = CVPixelBufferGetBaseAddress(prevBuffer)?.assumingMemoryBound(to: UInt8.self) {
            let prevStride = CVPixelBufferGetBytesPerRow(prevBuffer)
            let wPrev = Int((clampedSmoothing * 256.0).rounded())
            let wCur = 256 - wPrev
            for y in 0..<h {
                let cRow = curBase.advanced(by: y * curStride)
                let pRow = prevBase.advanced(by: y * prevStride)
                let dRow = dstBase.advanced(by: y * dstStride)
                for x in 0..<w {
                    dRow[x] = UInt8((Int(cRow[x]) * wCur + Int(pRow[x]) * wPrev + 128) >> 8)
                }
            }
        } else {
            for y in 0..<h {
                memcpy(dstBase.advanced(by: y * dstStride), curBase.advanced(by: y * curStride), w)
            }
        }

        lock.lock()
        state.r8ActiveIndex = nextIndex
        state.hasValidR8Mask = true
        lock.unlock()
        return dstBuffer
    }

    public func studioBackdropCGImage(style: BuiltInBackdropStyle, size: CGSize) -> CGImage? {
        let w = max(64, Int(size.width.rounded()))
        let h = max(64, Int(size.height.rounded()))
        let key = BackdropCacheKey(style: style, width: w, height: h)

        lock.lock()
        if let cached = backdropCGImageCache[key] {
            lock.unlock()
            return cached
        }
        lock.unlock()

        guard let generated = generateStudioBackdropCGImage(style: style, width: w, height: h) else {
            return nil
        }

        lock.lock()
        if backdropCGImageCache.count > 12 {
            backdropCGImageCache.removeAll()
        }
        backdropCGImageCache[key] = generated
        lock.unlock()
        return generated
    }

    private func loadCustomBackdropCGImage(path: String) -> CGImage? {
        lock.lock()
        if let cached = customCGImageCache[path] {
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
        if customCGImageCache.count > 8 {
            customCGImageCache.removeAll()
        }
        customCGImageCache[path] = cgImage
        lock.unlock()
        return cgImage
    }

    private func loadCustomVideoPixelBuffer(path: String, layerID: UUID) -> CVPixelBuffer? {
        let normalizedPath = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalizedPath.isEmpty else {
            releaseVideoReaderIfNeeded(for: layerID)
            return nil
        }

        var readerToUse: LoopingVideoBackdropReader?
        var readersToStop: [LoopingVideoBackdropReader] = []

        lock.lock()
        let previousPath = layerVideoPaths[layerID]
        if previousPath != normalizedPath {
            if let oldPath = previousPath {
                layerVideoPaths.removeValue(forKey: layerID)
                if !layerVideoPaths.values.contains(oldPath),
                   let oldReader = videoReaders.removeValue(forKey: oldPath) {
                    readersToStop.append(oldReader)
                }
            }
        }
        if let existing = videoReaders[normalizedPath] {
            readerToUse = existing
            layerVideoPaths[layerID] = normalizedPath
        }
        lock.unlock()

        for old in readersToStop {
            old.stop()
        }

        if readerToUse == nil {
            if let created = LoopingVideoBackdropReader(path: normalizedPath) {
                lock.lock()
                if let raced = videoReaders[normalizedPath] {
                    readerToUse = raced
                    layerVideoPaths[layerID] = normalizedPath
                    lock.unlock()
                    created.stop()
                } else {
                    videoReaders[normalizedPath] = created
                    layerVideoPaths[layerID] = normalizedPath
                    readerToUse = created
                    lock.unlock()
                }
            }
        }

        return readerToUse?.latestPixelBuffer()
    }

    /// Applies AI person segmentation & background replacement for all 7 `VirtualBackgroundMode` options.
    public func apply(
        to image: CIImage,
        config: VirtualBackgroundConfig,
        layerID: UUID = VirtualBackgroundProcessor.defaultLayerID
    ) -> CIImage {
        guard config.mode != .off else {
            releaseVideoReaderIfNeeded(for: layerID)
            return image
        }
        if config.mode != .customVideo {
            releaseVideoReaderIfNeeded(for: layerID)
        }

        let extent = image.extent
        guard !extent.isEmpty,
              extent.width.isFinite,
              extent.height.isFinite,
              extent.width >= 8,
              extent.height >= 8 else {
            return image
        }

        // Normalize to origin (0,0) for Vision stability
        let normalizedInput: CIImage
        if extent.origin != .zero {
            normalizedInput = image.transformed(by: CGAffineTransform(translationX: -extent.origin.x, y: -extent.origin.y))
        } else {
            normalizedInput = image
        }

        // Half-rate async Apple Neural Engine segmentation:
        // - First frame for a layer runs synchronously so initial frames & tests always have a valid matte.
        // - Live subsequent frames reuse the temporally smoothed matte immediately (0ms render stall!)
        //   while dispatching fresh ANE segmentation asynchronously at ~18–20 Hz (half cadence -> 2x-3x lower ANE power).
        let now = CACurrentMediaTime()
        let smoothedMask: CIImage
        lock.lock()
        let state = layerStates[layerID] ?? {
            let s = LayerMaskState()
            layerStates[layerID] = s
            return s
        }()
        let hasSmoothed = state.hasValidMask && !state.buffers.isEmpty
        let useSmoothed = config.temporalSmoothing > 0.01 && hasSmoothed
        let existingCachedMask: CIImage? = useSmoothed
            ? CIImage(cvPixelBuffer: state.buffers[state.activeIndex])
            : state.latestRawMask
        let minSegInterval: CFTimeInterval = (config.quality == .accurate) ? 0.066 : 0.050
        let shouldDispatchAsync = (existingCachedMask != nil) && !state.isSegmentingAsync && (now - state.lastSegmentationTime) >= minSegInterval
        if shouldDispatchAsync {
            state.isSegmentingAsync = true
            state.lastSegmentationTime = now
        }
        lock.unlock()

        if let cachedMask = existingCachedMask {
            smoothedMask = cachedMask
            if shouldDispatchAsync {
                let quality = config.quality
                let smoothing = config.temporalSmoothing
                segmentationQueue.async { [weak self] in
                    guard let self else { return }
                    let freshMask = self.segmentPersonMask(from: normalizedInput, quality: quality)
                    if let freshMask {
                        _ = self.applyTemporalSmoothing(
                            currentMask: freshMask,
                            smoothing: smoothing,
                            layerID: layerID
                        )
                    }
                    self.lock.lock()
                    self.layerStates[layerID]?.isSegmentingAsync = false
                    if let freshMask {
                        self.layerStates[layerID]?.latestRawMask = freshMask
                    }
                    self.lock.unlock()
                }
            }
        } else {
            guard let rawMask = segmentPersonMask(from: normalizedInput, quality: config.quality) else {
                // Gracefully handle headless / synthetic / non-segmentable frames without crashing
                return image
            }
            lock.lock()
            state.lastSegmentationTime = now
            state.latestRawMask = rawMask
            lock.unlock()
            smoothedMask = applyTemporalSmoothing(
                currentMask: rawMask,
                smoothing: config.temporalSmoothing,
                layerID: layerID
            )
        }

        // Scale mask up to exact image extent and apply edge feathering
        let maskExtent = smoothedMask.extent
        guard maskExtent.width > 0, maskExtent.height > 0 else { return image }

        let scaleX = extent.width / maskExtent.width
        let scaleY = extent.height / maskExtent.height
        var fullMask = smoothedMask
            .transformed(by: CGAffineTransform(translationX: -maskExtent.origin.x, y: -maskExtent.origin.y))
            .transformed(by: CGAffineTransform(scaleX: scaleX, y: scaleY))
            .transformed(by: CGAffineTransform(translationX: extent.origin.x, y: extent.origin.y))
            .cropped(to: extent)

        let feather = min(max(config.edgeFeather, 0), 12)
        if feather > 0.05 {
            fullMask = fullMask
                .clampedToExtent()
                .applyingGaussianBlur(sigma: feather)
                .cropped(to: extent)
        }

        let background: CIImage
        switch config.mode {
        case .off:
            return image

        case .blur:
            let blurSigma = min(max(config.blurRadius, 1.0), 60.0)
            background = image
                .clampedToExtent()
                .applyingGaussianBlur(sigma: blurSigma)
                .cropped(to: extent)

        case .remove:
            background = CIImage.clear.cropped(to: extent)

        case .solidColor:
            background = CIImage(color: config.replacementColor.ciColor).cropped(to: extent)

        case .builtInStudio:
            let backdrop = studioBackdrop(style: config.builtInBackdrop, size: extent.size)
            background = backdrop
                .transformed(by: CGAffineTransform(translationX: extent.origin.x, y: extent.origin.y))
                .cropped(to: extent)

        case .customImage:
            if let path = config.customImagePath, !path.isEmpty,
               let custom = loadCustomBackdrop(path: path, targetSize: extent.size) {
                background = custom
                    .transformed(by: CGAffineTransform(translationX: extent.origin.x, y: extent.origin.y))
                    .cropped(to: extent)
            } else {
                background = CIImage(color: config.replacementColor.ciColor).cropped(to: extent)
            }

        case .customVideo:
            if let path = config.customVideoPath, !path.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
               let videoFrame = loadCustomVideoFrame(path: path, layerID: layerID, targetSize: extent.size) {
                background = videoFrame
                    .transformed(by: CGAffineTransform(translationX: extent.origin.x, y: extent.origin.y))
                    .cropped(to: extent)
            } else {
                if config.customVideoPath?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true {
                    releaseVideoReaderIfNeeded(for: layerID)
                }
                let fallback = studioBackdrop(style: .darkGradient, size: extent.size)
                background = fallback
                    .transformed(by: CGAffineTransform(translationX: extent.origin.x, y: extent.origin.y))
                    .cropped(to: extent)
            }
        }

        guard let blend = CIFilter(name: "CIBlendWithMask") else { return image }
        blend.setValue(image, forKey: kCIInputImageKey)
        blend.setValue(background, forKey: kCIInputBackgroundImageKey)
        blend.setValue(fullMask, forKey: kCIInputMaskImageKey)
        return blend.outputImage?.cropped(to: extent) ?? image
    }

    /// Procedurally generates and caches rich studio backdrops for all 5 `BuiltInBackdropStyle`s.
    public func studioBackdrop(style: BuiltInBackdropStyle, size: CGSize) -> CIImage {
        let w = max(64, Int(size.width.rounded()))
        let h = max(64, Int(size.height.rounded()))
        let key = BackdropCacheKey(style: style, width: w, height: h)

        lock.lock()
        if let cached = backdropCache[key] {
            lock.unlock()
            return cached
        }
        lock.unlock()

        let generated = generateStudioBackdrop(style: style, width: w, height: h)

        lock.lock()
        // Keep cache bounded
        if backdropCache.count > 24 {
            backdropCache.removeAll()
        }
        backdropCache[key] = generated
        lock.unlock()

        return generated
    }

    // MARK: - Vision Person Segmentation

    private func segmentPersonMask(from normalizedImage: CIImage, quality: SegmentationQuality) -> CIImage? {
        lock.lock()
        let request: VNGeneratePersonSegmentationRequest
        if let cached = reusableRequests[quality] {
            request = cached
        } else {
            let created = VNGeneratePersonSegmentationRequest()
            switch quality {
            case .fast: created.qualityLevel = .fast
            case .balanced: created.qualityLevel = .balanced
            case .accurate: created.qualityLevel = .accurate
            }
            created.outputPixelFormat = kCVPixelFormatType_OneComponent8
            reusableRequests[quality] = created
            request = created
        }
        lock.unlock()

        let handler = VNImageRequestHandler(ciImage: normalizedImage, options: [:])
        do {
            try handler.perform([request])
            guard let observation = request.results?.first as? VNPixelBufferObservation else {
                return nil
            }
            return CIImage(cvPixelBuffer: observation.pixelBuffer)
        } catch {
            return nil
        }
    }

    // MARK: - Temporal EMA Mask Smoothing

    private func applyTemporalSmoothing(
        currentMask: CIImage,
        smoothing: Double,
        layerID: UUID
    ) -> CIImage {
        let clampedSmoothing = min(max(smoothing, 0.0), 0.85)
        let extent = currentMask.extent
        let w = Int(extent.width.rounded())
        let h = Int(extent.height.rounded())
        guard clampedSmoothing > 0.01, w > 0, h > 0 else {
            return currentMask
        }

        lock.lock()
        let state = layerStates[layerID] ?? {
            let s = LayerMaskState()
            layerStates[layerID] = s
            return s
        }()

        guard state.ensurePingPongBuffers(width: w, height: h) else {
            lock.unlock()
            return currentMask
        }

        let targetRect = CGRect(x: 0, y: 0, width: w, height: h)
        let normalizedCurrent = currentMask.extent.origin == .zero
            ? currentMask
            : currentMask.transformed(by: CGAffineTransform(translationX: -extent.origin.x, y: -extent.origin.y))

        let blended: CIImage
        if state.hasValidMask {
            let prevBuffer = state.buffers[state.activeIndex]
            let prevImage = CIImage(cvPixelBuffer: prevBuffer)
            if let dissolve = CIFilter(name: "CIDissolveTransition") {
                // inputTime = smoothing => current * (1 - smoothing) + previous * smoothing
                dissolve.setValue(normalizedCurrent, forKey: kCIInputImageKey)
                dissolve.setValue(prevImage, forKey: kCIInputTargetImageKey)
                dissolve.setValue(Float(clampedSmoothing), forKey: kCIInputTimeKey)
                blended = dissolve.outputImage?.cropped(to: targetRect) ?? normalizedCurrent
            } else {
                blended = normalizedCurrent
            }
        } else {
            blended = normalizedCurrent
        }

        // Render into the alternate ping-pong buffer so CIImage graph never accumulates depth
        let nextIndex = (state.activeIndex + 1) % 2
        let dstBuffer = state.buffers[nextIndex]
        ciContext.render(blended, to: dstBuffer, bounds: targetRect, colorSpace: sRGBColorSpace)
        state.activeIndex = nextIndex
        state.hasValidMask = true
        lock.unlock()

        return CIImage(cvPixelBuffer: dstBuffer)
    }

    // MARK: - Custom Image & Looping Video Backdrop Cache / Scaling

    private func loadCustomVideoFrame(path: String, layerID: UUID, targetSize: CGSize) -> CIImage? {
        let normalizedPath = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalizedPath.isEmpty else {
            releaseVideoReaderIfNeeded(for: layerID)
            return nil
        }

        var readerToUse: LoopingVideoBackdropReader?
        var readersToStop: [LoopingVideoBackdropReader] = []

        lock.lock()
        let previousPath = layerVideoPaths[layerID]
        if previousPath != normalizedPath {
            if let oldPath = previousPath {
                layerVideoPaths.removeValue(forKey: layerID)
                if !layerVideoPaths.values.contains(oldPath),
                   let oldReader = videoReaders.removeValue(forKey: oldPath) {
                    readersToStop.append(oldReader)
                }
            }
        }

        if let existing = videoReaders[normalizedPath] {
            layerVideoPaths[layerID] = normalizedPath
            readerToUse = existing
        }
        lock.unlock()

        for oldReader in readersToStop {
            oldReader.stop()
        }

        if readerToUse == nil {
            if let created = LoopingVideoBackdropReader(path: normalizedPath) {
                var redundantReader: LoopingVideoBackdropReader?
                lock.lock()
                if let raced = videoReaders[normalizedPath] {
                    layerVideoPaths[layerID] = normalizedPath
                    readerToUse = raced
                    redundantReader = created
                } else {
                    videoReaders[normalizedPath] = created
                    layerVideoPaths[layerID] = normalizedPath
                    readerToUse = created
                }
                lock.unlock()
                redundantReader?.stop()
            }
        }

        guard let frame = readerToUse?.latestFrame() else {
            return nil
        }

        return aspectFillCrop(frame, to: targetSize)
    }

    private func releaseVideoReaderIfNeeded(for layerID: UUID) {
        var readerToStop: LoopingVideoBackdropReader?
        lock.lock()
        if let oldPath = layerVideoPaths.removeValue(forKey: layerID),
           !layerVideoPaths.values.contains(oldPath) {
            readerToStop = videoReaders.removeValue(forKey: oldPath)
        }
        lock.unlock()
        readerToStop?.stop()
    }

    private func loadCustomBackdrop(path: String, targetSize: CGSize) -> CIImage? {
        lock.lock()
        let cached = customImageCache[path]
        lock.unlock()

        let baseImage: CIImage
        if let existing = cached {
            baseImage = existing
        } else {
            let url = URL(fileURLWithPath: path)
            guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
                  let cgImage = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
                return nil
            }
            var loaded = CIImage(cgImage: cgImage)
            if let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
               let rawOrientation = props[kCGImagePropertyOrientation] as? UInt32,
               rawOrientation != 1 {
                loaded = loaded.oriented(forExifOrientation: Int32(rawOrientation))
                let o = loaded.extent.origin
                if o != .zero {
                    loaded = loaded.transformed(by: CGAffineTransform(translationX: -o.x, y: -o.y))
                }
            }
            lock.lock()
            if customImageCache.count > 12 {
                customImageCache.removeAll()
            }
            customImageCache[path] = loaded
            lock.unlock()
            baseImage = loaded
        }

        return aspectFillCrop(baseImage, to: targetSize)
    }

    private func aspectFillCrop(_ source: CIImage, to targetSize: CGSize) -> CIImage? {
        let srcExtent = source.extent
        guard srcExtent.width > 0, srcExtent.height > 0,
              targetSize.width > 0, targetSize.height > 0 else {
            return nil
        }

        // Aspect-fill and center-crop to targetSize
        let scale = max(targetSize.width / srcExtent.width, targetSize.height / srcExtent.height)
        let scaledW = srcExtent.width * scale
        let scaledH = srcExtent.height * scale
        let offsetX = (targetSize.width - scaledW) * 0.5
        let offsetY = (targetSize.height - scaledH) * 0.5

        return source
            .transformed(by: CGAffineTransform(translationX: -srcExtent.origin.x, y: -srcExtent.origin.y))
            .transformed(by: CGAffineTransform(scaleX: scale, y: scale))
            .transformed(by: CGAffineTransform(translationX: offsetX, y: offsetY))
            .cropped(to: CGRect(origin: .zero, size: targetSize))
    }

    // MARK: - Procedural Studio Backdrop Generator

    private func generateStudioBackdropCGImage(style: BuiltInBackdropStyle, width: Int, height: Int) -> CGImage? {
        let size = CGSize(width: width, height: height)
        guard let ctx = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: sRGBColorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return nil
        }

        switch style {
        case .modernOffice:
            drawModernOffice(in: ctx, size: size)
        case .warmBokeh:
            drawWarmBokeh(in: ctx, size: size)
        case .darkGradient:
            drawDarkGradient(in: ctx, size: size)
        case .neonGrid:
            drawNeonGrid(in: ctx, size: size)
        case .softSky:
            drawSoftSky(in: ctx, size: size)
        }

        return ctx.makeImage()
    }

    private func generateStudioBackdrop(style: BuiltInBackdropStyle, width: Int, height: Int) -> CIImage {
        let rect = CGRect(origin: .zero, size: CGSize(width: width, height: height))
        guard let cgImage = generateStudioBackdropCGImage(style: style, width: width, height: height) else {
            return CIImage(color: RGBA.darkSlate.ciColor).cropped(to: rect)
        }

        let base = CIImage(cgImage: cgImage)
        // Soft optical depth-of-field blur on architectural/bokeh styles
        let blurSigma: Double
        switch style {
        case .modernOffice: blurSigma = max(6.0, Double(height) * 0.012)
        case .warmBokeh:    blurSigma = max(8.0, Double(height) * 0.015)
        case .neonGrid:     blurSigma = max(1.5, Double(height) * 0.0025)
        case .darkGradient, .softSky: blurSigma = 0
        }

        if blurSigma > 0.1 {
            return base
                .clampedToExtent()
                .applyingGaussianBlur(sigma: blurSigma)
                .cropped(to: rect)
        }
        return base
    }

    private func drawGradient(
        in ctx: CGContext,
        colors: [CGColor],
        locations: [CGFloat],
        start: CGPoint,
        end: CGPoint
    ) {
        guard let gradient = CGGradient(
            colorsSpace: sRGBColorSpace,
            colors: colors as CFArray,
            locations: locations
        ) else { return }
        ctx.drawLinearGradient(gradient, start: start, end: end, options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
    }

    private func drawRadialGlow(
        in ctx: CGContext,
        center: CGPoint,
        radius: CGFloat,
        innerColor: CGColor,
        outerColor: CGColor
    ) {
        guard let gradient = CGGradient(
            colorsSpace: sRGBColorSpace,
            colors: [innerColor, outerColor] as CFArray,
            locations: [0.0, 1.0]
        ) else { return }
        ctx.drawRadialGradient(
            gradient,
            startCenter: center,
            startRadius: 0,
            endCenter: center,
            endRadius: radius,
            options: [.drawsAfterEndLocation]
        )
    }

    private func drawModernOffice(in ctx: CGContext, size: CGSize) {
        let w = size.width
        let h = size.height

        // Warm neutral architectural wall gradient
        drawGradient(
            in: ctx,
            colors: [
                CGColor(red: 0.78, green: 0.80, blue: 0.82, alpha: 1),
                CGColor(red: 0.89, green: 0.87, blue: 0.84, alpha: 1),
                CGColor(red: 0.72, green: 0.70, blue: 0.68, alpha: 1)
            ],
            locations: [0.0, 0.55, 1.0],
            start: CGPoint(x: 0, y: h),
            end: CGPoint(x: w, y: 0)
        )

        // Left sunlit glass window panel
        ctx.setFillColor(CGColor(red: 0.96, green: 0.97, blue: 0.99, alpha: 0.72))
        ctx.fill(CGRect(x: w * 0.04, y: h * 0.28, width: w * 0.24, height: h * 0.65))
        ctx.setStrokeColor(CGColor(red: 0.32, green: 0.35, blue: 0.40, alpha: 0.5))
        ctx.setLineWidth(w * 0.008)
        ctx.stroke(CGRect(x: w * 0.04, y: h * 0.28, width: w * 0.24, height: h * 0.65))

        // Architectural wood slat accent wall on right
        ctx.setFillColor(CGColor(red: 0.56, green: 0.43, blue: 0.31, alpha: 0.55))
        for i in 0..<12 {
            let x = w * 0.70 + CGFloat(i) * (w * 0.024)
            ctx.fill(CGRect(x: x, y: h * 0.12, width: w * 0.014, height: h * 0.82))
        }

        // Floating studio shelving + muted decorative silhouettes
        ctx.setFillColor(CGColor(red: 0.30, green: 0.25, blue: 0.22, alpha: 0.55))
        ctx.fill(CGRect(x: w * 0.34, y: h * 0.66, width: w * 0.30, height: h * 0.022))
        ctx.fill(CGRect(x: w * 0.36, y: h * 0.46, width: w * 0.26, height: h * 0.022))

        // Soft indoor greenery hint
        drawRadialGlow(
            in: ctx,
            center: CGPoint(x: w * 0.84, y: h * 0.34),
            radius: w * 0.14,
            innerColor: CGColor(red: 0.26, green: 0.45, blue: 0.30, alpha: 0.55),
            outerColor: CGColor(red: 0.26, green: 0.45, blue: 0.30, alpha: 0.0)
        )

        // Warm daylight key wash from window
        drawRadialGlow(
            in: ctx,
            center: CGPoint(x: w * 0.18, y: h * 0.72),
            radius: w * 0.48,
            innerColor: CGColor(red: 1.0, green: 0.96, blue: 0.88, alpha: 0.45),
            outerColor: CGColor(red: 1.0, green: 0.96, blue: 0.88, alpha: 0.0)
        )
    }

    private func drawWarmBokeh(in ctx: CGContext, size: CGSize) {
        let w = size.width
        let h = size.height

        drawGradient(
            in: ctx,
            colors: [
                CGColor(red: 0.12, green: 0.07, blue: 0.06, alpha: 1),
                CGColor(red: 0.24, green: 0.13, blue: 0.09, alpha: 1),
                CGColor(red: 0.09, green: 0.06, blue: 0.08, alpha: 1)
            ],
            locations: [0.0, 0.5, 1.0],
            start: CGPoint(x: 0, y: h),
            end: CGPoint(x: w, y: 0)
        )

        // Deterministic golden/amber/rose bokeh circles
        let orbs: [(CGFloat, CGFloat, CGFloat, CGColor)] = [
            (0.14, 0.78, 0.11, CGColor(red: 1.0, green: 0.76, blue: 0.36, alpha: 0.42)),
            (0.28, 0.62, 0.07, CGColor(red: 0.98, green: 0.54, blue: 0.28, alpha: 0.36)),
            (0.42, 0.84, 0.14, CGColor(red: 1.0, green: 0.84, blue: 0.52, alpha: 0.28)),
            (0.66, 0.74, 0.09, CGColor(red: 0.96, green: 0.64, blue: 0.30, alpha: 0.44)),
            (0.82, 0.66, 0.15, CGColor(red: 1.0, green: 0.78, blue: 0.40, alpha: 0.34)),
            (0.90, 0.38, 0.08, CGColor(red: 0.94, green: 0.46, blue: 0.38, alpha: 0.32)),
            (0.18, 0.34, 0.12, CGColor(red: 0.92, green: 0.58, blue: 0.26, alpha: 0.30)),
            (0.54, 0.42, 0.16, CGColor(red: 0.98, green: 0.70, blue: 0.38, alpha: 0.22)),
            (0.75, 0.25, 0.11, CGColor(red: 1.0, green: 0.80, blue: 0.44, alpha: 0.28)),
            (0.35, 0.22, 0.06, CGColor(red: 1.0, green: 0.90, blue: 0.65, alpha: 0.45)),
            (0.62, 0.88, 0.05, CGColor(red: 1.0, green: 0.92, blue: 0.72, alpha: 0.52)),
            (0.86, 0.82, 0.06, CGColor(red: 0.98, green: 0.60, blue: 0.42, alpha: 0.40))
        ]

        for (nx, ny, nr, color) in orbs {
            let center = CGPoint(x: nx * w, y: ny * h)
            let rad = nr * min(w, h)
            drawRadialGlow(
                in: ctx,
                center: center,
                radius: rad,
                innerColor: color,
                outerColor: CGColor(red: 1.0, green: 0.7, blue: 0.3, alpha: 0.0)
            )
        }
    }

    private func drawDarkGradient(in ctx: CGContext, size: CGSize) {
        let w = size.width
        let h = size.height

        drawGradient(
            in: ctx,
            colors: [
                CGColor(red: 0.06, green: 0.08, blue: 0.13, alpha: 1),
                CGColor(red: 0.09, green: 0.12, blue: 0.20, alpha: 1),
                CGColor(red: 0.04, green: 0.05, blue: 0.09, alpha: 1)
            ],
            locations: [0.0, 0.48, 1.0],
            start: CGPoint(x: 0, y: h),
            end: CGPoint(x: w, y: 0)
        )

        // Subtle executive top-center soft studio spotlight
        drawRadialGlow(
            in: ctx,
            center: CGPoint(x: w * 0.5, y: h * 0.68),
            radius: max(w, h) * 0.58,
            innerColor: CGColor(red: 0.24, green: 0.38, blue: 0.66, alpha: 0.30),
            outerColor: CGColor(red: 0.05, green: 0.07, blue: 0.12, alpha: 0.0)
        )

        // Secondary subtle cool rim glow
        drawRadialGlow(
            in: ctx,
            center: CGPoint(x: w * 0.82, y: h * 0.22),
            radius: max(w, h) * 0.35,
            innerColor: CGColor(red: 0.18, green: 0.45, blue: 0.62, alpha: 0.16),
            outerColor: CGColor(red: 0.0, green: 0.0, blue: 0.0, alpha: 0.0)
        )
    }

    private func drawNeonGrid(in ctx: CGContext, size: CGSize) {
        let w = size.width
        let h = size.height
        let horizonY = h * 0.42

        // Deep synthwave sky
        drawGradient(
            in: ctx,
            colors: [
                CGColor(red: 0.04, green: 0.03, blue: 0.11, alpha: 1),
                CGColor(red: 0.14, green: 0.05, blue: 0.25, alpha: 1),
                CGColor(red: 0.28, green: 0.07, blue: 0.34, alpha: 1)
            ],
            locations: [0.0, 0.65, 1.0],
            start: CGPoint(x: 0, y: h),
            end: CGPoint(x: 0, y: horizonY)
        )

        // Dark floor below horizon
        drawGradient(
            in: ctx,
            colors: [
                CGColor(red: 0.12, green: 0.04, blue: 0.22, alpha: 1),
                CGColor(red: 0.03, green: 0.03, blue: 0.09, alpha: 1)
            ],
            locations: [0.0, 1.0],
            start: CGPoint(x: 0, y: horizonY),
            end: CGPoint(x: 0, y: 0)
        )

        // Glowing horizon ambient aura
        drawRadialGlow(
            in: ctx,
            center: CGPoint(x: w * 0.5, y: horizonY),
            radius: w * 0.45,
            innerColor: CGColor(red: 0.96, green: 0.22, blue: 0.68, alpha: 0.48),
            outerColor: CGColor(red: 0.96, green: 0.22, blue: 0.68, alpha: 0.0)
        )

        // Perspective grid lines on floor
        ctx.saveGState()
        ctx.clip(to: CGRect(x: 0, y: 0, width: w, height: horizonY))

        let cyanLine = CGColor(red: 0.12, green: 0.88, blue: 1.0, alpha: 0.65)
        ctx.setStrokeColor(cyanLine)
        ctx.setLineWidth(max(1.5, h * 0.0022))

        // Horizontal perspective lines (exponentially spaced toward horizon)
        for i in 1...12 {
            let t = pow(CGFloat(i) / 12.0, 2.0)
            let y = horizonY * (1.0 - t)
            ctx.move(to: CGPoint(x: 0, y: y))
            ctx.addLine(to: CGPoint(x: w, y: y))
        }

        // Radial vanishing-point floor lines
        let vanish = CGPoint(x: w * 0.5, y: horizonY)
        for i in -10...10 {
            let bottomX = w * 0.5 + CGFloat(i) * (w * 0.14)
            ctx.move(to: vanish)
            ctx.addLine(to: CGPoint(x: bottomX, y: 0))
        }
        ctx.strokePath()
        ctx.restoreGState()

        // Crisp neon horizon line
        ctx.setStrokeColor(CGColor(red: 1.0, green: 0.42, blue: 0.82, alpha: 0.9))
        ctx.setLineWidth(max(2.0, h * 0.003))
        ctx.move(to: CGPoint(x: 0, y: horizonY))
        ctx.addLine(to: CGPoint(x: w, y: horizonY))
        ctx.strokePath()

        // Side studio LED accent washes
        drawRadialGlow(
            in: ctx,
            center: CGPoint(x: w * 0.10, y: h * 0.78),
            radius: w * 0.30,
            innerColor: CGColor(red: 0.08, green: 0.75, blue: 1.0, alpha: 0.28),
            outerColor: CGColor(red: 0.08, green: 0.75, blue: 1.0, alpha: 0.0)
        )
        drawRadialGlow(
            in: ctx,
            center: CGPoint(x: w * 0.90, y: h * 0.76),
            radius: w * 0.30,
            innerColor: CGColor(red: 0.92, green: 0.18, blue: 0.68, alpha: 0.28),
            outerColor: CGColor(red: 0.92, green: 0.18, blue: 0.68, alpha: 0.0)
        )
    }

    private func drawSoftSky(in ctx: CGContext, size: CGSize) {
        let w = size.width
        let h = size.height

        drawGradient(
            in: ctx,
            colors: [
                CGColor(red: 0.74, green: 0.86, blue: 0.96, alpha: 1),
                CGColor(red: 0.90, green: 0.94, blue: 0.98, alpha: 1),
                CGColor(red: 0.97, green: 0.95, blue: 0.92, alpha: 1)
            ],
            locations: [0.0, 0.55, 1.0],
            start: CGPoint(x: 0, y: h),
            end: CGPoint(x: 0, y: 0)
        )

        drawRadialGlow(
            in: ctx,
            center: CGPoint(x: w * 0.65, y: h * 0.78),
            radius: max(w, h) * 0.55,
            innerColor: CGColor(red: 1.0, green: 0.99, blue: 0.96, alpha: 0.75),
            outerColor: CGColor(red: 1.0, green: 0.99, blue: 0.96, alpha: 0.0)
        )
    }
}
