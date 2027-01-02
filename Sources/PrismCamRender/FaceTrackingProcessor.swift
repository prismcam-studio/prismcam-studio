import Foundation
import CoreImage
import CoreGraphics
import CoreVideo
import ImageIO
import Vision
import PrismCamCore

/// Vision-powered face landmark tracker providing smooth Center Stage auto-framing
/// and landmark-anchored AR face effects.
public final class FaceTrackingProcessor {
    public static let defaultLayerID = UUID(uuidString: "00000000-0000-0000-0000-000000000002")!

    /// Analytical face & eye ellipse geometry (top-left source pixel coordinates)
    /// handed directly to Tier 1 `MetalFastCompositor` so `Studio Skin Smooth` runs
    /// in a single FP16 Metal pass with zero CoreImage or per-frame CPU mask allocations.
    public struct FastBeautyFace: Sendable, Equatable {
        public let centerX: Float
        public let centerY: Float
        public let halfWidth: Float
        public let halfHeight: Float
        public let angleRadians: Float
        public let leftEyeX: Float
        public let leftEyeY: Float
        public let rightEyeX: Float
        public let rightEyeY: Float
        public let eyeHalfWidth: Float
        public let eyeHalfHeight: Float

        public init(
            centerX: Float,
            centerY: Float,
            halfWidth: Float,
            halfHeight: Float,
            angleRadians: Float = 0,
            leftEyeX: Float,
            leftEyeY: Float,
            rightEyeX: Float,
            rightEyeY: Float,
            eyeHalfWidth: Float,
            eyeHalfHeight: Float
        ) {
            self.centerX = centerX
            self.centerY = centerY
            self.halfWidth = halfWidth
            self.halfHeight = halfHeight
            self.angleRadians = angleRadians
            self.leftEyeX = leftEyeX
            self.leftEyeY = leftEyeY
            self.rightEyeX = rightEyeX
            self.rightEyeY = rightEyeY
            self.eyeHalfWidth = eyeHalfWidth
            self.eyeHalfHeight = eyeHalfHeight
        }
    }

    public struct FastBeautyInput: Sendable, Equatable {
        public let strength: Float
        public let faces: [FastBeautyFace]

        public init(strength: Float, faces: [FastBeautyFace] = []) {
            self.strength = strength
            self.faces = faces
        }
    }

    private struct TrackedFace {
        var boundingBox: CGRect // normalized 0...1, bottom-left origin (Vision/CI coords)
        var leftEyeCenter: CGPoint? // normalized 0...1 in full image space
        var rightEyeCenter: CGPoint?
        var rollAngle: CGFloat // radians, counter-clockwise in CI bottom-left coords
    }

    private final class LayerFaceState {
        var lastDetectionTime: CFAbsoluteTime = 0
        var lastFaceSeenTime: CFAbsoluteTime = 0
        var isDetecting: Bool = false
        var trackedFaces: [TrackedFace] = []
        var faceGeneration: UInt64 = 0
        var cachedBeautyMask: CIImage?
        var cachedBeautyMaskWidth: Int = 0
        var cachedBeautyMaskHeight: Int = 0
        var cachedBeautyMaskGeneration: UInt64 = 0
        var smoothedCenter: CGPoint = CGPoint(x: 0.5, y: 0.5)
        var smoothedZoom: CGFloat = 1.0
    }

    private let detectionInterval: CFAbsoluteTime = 1.0 / 15.0 // 15 Hz async Vision landmarks, 60fps smooth render
    private let effectHoldDuration: CFAbsoluteTime = 0.35
    private let autoFrameResetDelay: CFAbsoluteTime = 1.5
    private let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()

    private let visionQueue = DispatchQueue(label: "com.prismcam.render.facetracking.vision", qos: .userInitiated)
    private let lock = NSLock()
    private var states: [UUID: LayerFaceState] = [:]
    private var customStickerCache: [String: CIImage] = [:]

    public init() {}

    /// Resets smoothed auto-framing & face landmark state for a layer or all layers.
    public func resetState(for layerID: UUID? = nil) {
        lock.lock()
        defer { lock.unlock() }
        if let id = layerID {
            states.removeValue(forKey: id)
        } else {
            states.removeAll()
            customStickerCache.removeAll()
        }
    }

    /// Prepares zero-CoreImage face geometry uniforms for Tier 1 `MetalFastCompositor` Studio Skin Smooth.
    /// Runs Vision face landmark detection asynchronously at 15 Hz directly on the raw `CVPixelBuffer`
    /// without ever initializing `CIContext`.
    public func prepareFastBeautyInput(
        for sourcePixelBuffer: CVPixelBuffer,
        config: FaceTrackingConfig,
        layerID: UUID = FaceTrackingProcessor.defaultLayerID
    ) -> FastBeautyInput? {
        guard config.faceEffect == .studioBeauty else { return nil }
        let strength = min(max(config.beautyStrength, 0.0), 1.0)
        guard strength > 0.005 else { return nil }

        let srcW = CGFloat(CVPixelBufferGetWidth(sourcePixelBuffer))
        let srcH = CGFloat(CVPixelBufferGetHeight(sourcePixelBuffer))
        guard srcW >= 16, srcH >= 16 else { return nil }

        let now = CFAbsoluteTimeGetCurrent()
        let shouldDispatchAsync: Bool
        lock.lock()
        let state = states[layerID] ?? {
            let s = LayerFaceState()
            states[layerID] = s
            return s
        }()
        let due = (state.lastDetectionTime == 0) || ((now - state.lastDetectionTime) >= detectionInterval)
        if due && !state.isDetecting {
            state.lastDetectionTime = now
            state.isDetecting = true
            shouldDispatchAsync = true
        } else {
            shouldDispatchAsync = false
        }
        let activeFaces = state.trackedFaces
        lock.unlock()

        if shouldDispatchAsync {
            visionQueue.async { [weak self] in
                guard let self else { return }
                let detected = self.detectFaces(inPixelBuffer: sourcePixelBuffer)
                self.recordDetectionResult(detected, for: layerID)
            }
        }

        let fastFaces = buildFastBeautyFaces(from: activeFaces, srcW: srcW, srcH: srcH)
        return FastBeautyInput(strength: Float(strength), faces: fastFaces)
    }

    private func buildFastBeautyFaces(from faces: [TrackedFace], srcW: CGFloat, srcH: CGFloat) -> [FastBeautyFace] {
        guard !faces.isEmpty else { return [] }
        let topFaces = faces
            .sorted { ($0.boundingBox.width * $0.boundingBox.height) > ($1.boundingBox.width * $1.boundingBox.height) }
            .prefix(2)
        return topFaces.map { face in
            let fx = face.boundingBox.origin.x * srcW
            let fyVision = face.boundingBox.origin.y * srcH
            let fw = face.boundingBox.width * srcW
            let fh = face.boundingBox.height * srcH

            // Convert Vision bottom-left origin to Metal top-left pixel coordinates
            let centerX = fx + fw * 0.5
            let centerY = srcH - (fyVision + fh * 0.47)
            let halfW = max(4.0, fw * 0.96 * 0.5)
            let halfH = max(4.0, fh * 1.04 * 0.5)

            let leftEye: CGPoint
            let rightEye: CGPoint
            let angle: CGFloat
            let eyeDist: CGFloat

            if let le = face.leftEyeCenter, let re = face.rightEyeCenter {
                let p1 = CGPoint(x: le.x * srcW, y: (1.0 - le.y) * srcH)
                let p2 = CGPoint(x: re.x * srcW, y: (1.0 - re.y) * srcH)
                if p1.x <= p2.x {
                    leftEye = p1
                    rightEye = p2
                } else {
                    leftEye = p2
                    rightEye = p1
                }
                angle = atan2(rightEye.y - leftEye.y, rightEye.x - leftEye.x)
                eyeDist = max(hypot(rightEye.x - leftEye.x, rightEye.y - leftEye.y), fw * 0.28)
            } else {
                leftEye = CGPoint(x: fx + fw * 0.32, y: srcH - (fyVision + fh * 0.62))
                rightEye = CGPoint(x: fx + fw * 0.68, y: srcH - (fyVision + fh * 0.62))
                angle = -face.rollAngle
                eyeDist = fw * 0.36
            }

            let eyeHalfW = max(2.0, eyeDist * 0.42 * 0.5)
            let eyeHalfH = max(2.0, eyeDist * 0.24 * 0.5)

            return FastBeautyFace(
                centerX: Float(centerX),
                centerY: Float(centerY),
                halfWidth: Float(halfW),
                halfHeight: Float(halfH),
                angleRadians: Float(angle),
                leftEyeX: Float(leftEye.x),
                leftEyeY: Float(leftEye.y),
                rightEyeX: Float(rightEye.x),
                rightEyeY: Float(rightEye.y),
                eyeHalfWidth: Float(eyeHalfW),
                eyeHalfHeight: Float(eyeHalfH)
            )
        }
    }

    private func recordDetectionResult(_ detected: [TrackedFace], for layerID: UUID) {
        let finishedAt = CFAbsoluteTimeGetCurrent()
        lock.lock()
        if let currentState = states[layerID] {
            if !detected.isEmpty {
                currentState.trackedFaces = detected
                currentState.lastFaceSeenTime = finishedAt
                currentState.faceGeneration &+= 1
            } else if (finishedAt - currentState.lastFaceSeenTime) > effectHoldDuration {
                if !currentState.trackedFaces.isEmpty {
                    currentState.trackedFaces = []
                    currentState.faceGeneration &+= 1
                }
            }
            currentState.isDetecting = false
        }
        lock.unlock()
    }

    /// Applies landmark-anchored AR face effects and/or smooth Center Stage auto-framing.
    /// Pass `detectionSource` / `detectionPixelBuffer` (the raw un-blurred source frame) so Vision
    /// never triggers `CIContext.render` over upstream Virtual Background blur graphs.
    public func apply(
        to image: CIImage,
        config: FaceTrackingConfig,
        layerID: UUID = FaceTrackingProcessor.defaultLayerID,
        detectionSource: CIImage? = nil,
        detectionPixelBuffer: CVPixelBuffer? = nil
    ) -> CIImage {
        guard config.autoFraming || config.faceEffect != .none else { return image }

        let extent = image.extent
        guard !extent.isEmpty,
              extent.width.isFinite,
              extent.height.isFinite,
              extent.width >= 16,
              extent.height >= 16 else {
            return image
        }

        let now = CFAbsoluteTimeGetCurrent()
        let shouldDispatchAsync: Bool
        lock.lock()
        let state = states[layerID] ?? {
            let s = LayerFaceState()
            states[layerID] = s
            return s
        }()
        let due = (state.lastDetectionTime == 0) || ((now - state.lastDetectionTime) >= detectionInterval)
        if due && !state.isDetecting {
            state.lastDetectionTime = now
            state.isDetecting = true
            shouldDispatchAsync = true
        } else {
            shouldDispatchAsync = false
        }
        lock.unlock()

        // Run Vision landmark detection asynchronously off the render thread (single-flight per layer)
        // so Face Tracking / Studio Beauty / AR Effects never stall the 30/60fps studio render loop.
        if shouldDispatchAsync {
            let rawPB: CVPixelBuffer? = detectionPixelBuffer
                ?? ((detectionSource?.extent.origin == .zero) ? detectionSource?.pixelBuffer : nil)
                ?? ((extent.origin == .zero) ? image.pixelBuffer : nil)
            if let rawPB {
                visionQueue.async { [weak self] in
                    guard let self else { return }
                    let detected = self.detectFaces(inPixelBuffer: rawPB)
                    self.recordDetectionResult(detected, for: layerID)
                }
            } else {
                let visionSource = detectionSource ?? image
                let visionExtent = visionSource.extent
                let normalized = visionExtent.origin == .zero
                    ? visionSource
                    : visionSource.transformed(by: CGAffineTransform(translationX: -visionExtent.origin.x, y: -visionExtent.origin.y))
                visionQueue.async { [weak self] in
                    guard let self else { return }
                    let detected = self.detectFaces(in: normalized)
                    self.recordDetectionResult(detected, for: layerID)
                }
            }
        }

        lock.lock()
        let activeFaces = state.trackedFaces
        let faceGeneration = state.faceGeneration
        let timeSinceFace = now - state.lastFaceSeenTime
        lock.unlock()

        var output = image

        // 1. Apply AR Face Effects in native frame coordinates before auto-framing zoom
        if config.faceEffect != .none && (!activeFaces.isEmpty || config.faceEffect == .studioBeauty) {
            output = applyFaceEffect(
                config,
                to: output,
                faces: activeFaces,
                faceGeneration: faceGeneration,
                state: state,
                extent: extent
            )
        }

        // 2. Apply Center Stage smooth auto-framing crop & zoom
        if config.autoFraming {
            output = applyAutoFraming(
                to: output,
                config: config,
                faces: activeFaces,
                timeSinceFace: timeSinceFace,
                state: state,
                extent: extent
            )
        }

        return output
    }

    // MARK: - Vision Landmark Detection

    private func detectFaces(inPixelBuffer pixelBuffer: CVPixelBuffer) -> [TrackedFace] {
        let handler = VNImageRequestHandler(cvPixelBuffer: pixelBuffer, options: [:])
        return performFaceLandmarksDetection(with: handler)
    }

    private func detectFaces(in normalizedImage: CIImage) -> [TrackedFace] {
        let handler = VNImageRequestHandler(ciImage: normalizedImage, options: [:])
        return performFaceLandmarksDetection(with: handler)
    }

    private func performFaceLandmarksDetection(with handler: VNImageRequestHandler) -> [TrackedFace] {
        let request = VNDetectFaceLandmarksRequest()
        do {
            try handler.perform([request])
            guard let observations = request.results, !observations.isEmpty else {
                return []
            }

            return observations.map { obs in
                let box = obs.boundingBox
                let leftEye = centroid(of: obs.landmarks?.leftEye, in: box)
                let rightEye = centroid(of: obs.landmarks?.rightEye, in: box)

                let angle: CGFloat
                if let le = leftEye, let re = rightEye {
                    let p1 = le.x <= re.x ? le : re
                    let p2 = le.x <= re.x ? re : le
                    angle = atan2(p2.y - p1.y, p2.x - p1.x)
                } else if let roll = obs.roll?.doubleValue {
                    angle = CGFloat(roll)
                } else {
                    angle = 0
                }

                return TrackedFace(
                    boundingBox: box,
                    leftEyeCenter: leftEye,
                    rightEyeCenter: rightEye,
                    rollAngle: angle
                )
            }
        } catch {
            return []
        }
    }

    private func centroid(of region: VNFaceLandmarkRegion2D?, in box: CGRect) -> CGPoint? {
        guard let region = region, region.pointCount > 0 else { return nil }
        let pts = region.normalizedPoints
        var sumX: CGFloat = 0
        var sumY: CGFloat = 0
        for p in pts {
            sumX += box.origin.x + p.x * box.width
            sumY += box.origin.y + p.y * box.height
        }
        let count = CGFloat(pts.count)
        return CGPoint(x: sumX / count, y: sumY / count)
    }

    // MARK: - Auto-Framing (Center Stage)

    private func applyAutoFraming(
        to image: CIImage,
        config: FaceTrackingConfig,
        faces: [TrackedFace],
        timeSinceFace: CFAbsoluteTime,
        state: LayerFaceState,
        extent: CGRect
    ) -> CIImage {
        let strength = CGFloat(min(max(config.autoFramingStrength, 0.2), 1.0))
        let maxZoom = CGFloat(min(max(config.autoFramingZoom, 1.1), 2.5))
        let lerpRate = 0.04 + 0.16 * strength

        var targetCenter = CGPoint(x: 0.5, y: 0.5)
        var targetZoom: CGFloat = 1.0

        if let primary = faces.max(by: { ($0.boundingBox.width * $0.boundingBox.height) < ($1.boundingBox.width * $1.boundingBox.height) }) {
            let box = primary.boundingBox
            // Keep safe zoom so presenter head/shoulders aren't aggressively clipped
            let safeZoom = min(maxZoom, 0.72 / max(box.height, 0.16))
            targetZoom = max(1.05, safeZoom)

            // Center horizontally on face, slightly below face vertically for natural studio headroom
            targetCenter = CGPoint(
                x: box.midX,
                y: max(0.15, min(0.85, box.midY - box.height * 0.12))
            )
        } else if timeSinceFace < autoFrameResetDelay {
            // Hold current framing briefly while face momentarily turns away
            lock.lock()
            targetCenter = state.smoothedCenter
            targetZoom = state.smoothedZoom
            lock.unlock()
        }

        lock.lock()
        state.smoothedCenter.x += (targetCenter.x - state.smoothedCenter.x) * lerpRate
        state.smoothedCenter.y += (targetCenter.y - state.smoothedCenter.y) * lerpRate
        state.smoothedZoom += (targetZoom - state.smoothedZoom) * (lerpRate * 0.75)
        let curCenter = state.smoothedCenter
        let curZoom = max(1.0, state.smoothedZoom)
        lock.unlock()

        guard curZoom > 1.005 else { return image }

        let cropW = extent.width / curZoom
        let cropH = extent.height / curZoom
        let desiredX = extent.origin.x + curCenter.x * extent.width - cropW * 0.5
        let desiredY = extent.origin.y + curCenter.y * extent.height - cropH * 0.5

        let clampedX = min(max(desiredX, extent.minX), extent.maxX - cropW)
        let clampedY = min(max(desiredY, extent.minY), extent.maxY - cropH)
        let cropRect = CGRect(x: clampedX, y: clampedY, width: cropW, height: cropH)

        return image
            .cropped(to: cropRect)
            .transformed(by: CGAffineTransform(translationX: -cropRect.origin.x, y: -cropRect.origin.y))
            .transformed(by: CGAffineTransform(scaleX: extent.width / cropW, y: extent.height / cropH))
            .transformed(by: CGAffineTransform(translationX: extent.origin.x, y: extent.origin.y))
            .cropped(to: extent)
    }

    // MARK: - AR Face Effects

    private func applyFaceEffect(
        _ config: FaceTrackingConfig,
        to image: CIImage,
        faces: [TrackedFace],
        faceGeneration: UInt64,
        state: LayerFaceState,
        extent: CGRect
    ) -> CIImage {
        switch config.faceEffect {
        case .none:
            return image

        case .privacyBlur:
            return applyPrivacyEffect(to: image, faces: faces, extent: extent, pixelated: false)

        case .pixelFace:
            return applyPrivacyEffect(to: image, faces: faces, extent: extent, pixelated: true)

        case .studioBeauty:
            return applyStudioBeauty(
                to: image,
                faces: faces,
                faceGeneration: faceGeneration,
                state: state,
                beautyStrength: config.beautyStrength,
                extent: extent
            )

        case .customSticker:
            return applyCustomSticker(
                to: image,
                faces: faces,
                stickerPath: config.customStickerPath,
                extent: extent
            )

        case .studioGlasses, .sunglasses, .broadcastHalo, .neonVisor:
            guard let overlay = renderVectorOverlay(effect: config.faceEffect, faces: faces, size: extent.size) else {
                return image
            }
            let positioned = overlay.transformed(by: CGAffineTransform(translationX: extent.origin.x, y: extent.origin.y))
            return positioned.composited(over: image).cropped(to: extent)
        }
    }

    private func pixelEyeAxisAngle(for face: TrackedFace, size: CGSize) -> CGFloat {
        if let le = face.leftEyeCenter, let re = face.rightEyeCenter {
            let p1 = le.x <= re.x ? le : re
            let p2 = le.x <= re.x ? re : le
            let dx = (p2.x - p1.x) * size.width
            let dy = (p2.y - p1.y) * size.height
            return atan2(dy, dx)
        }
        return face.rollAngle
    }

    private func applyStudioBeauty(
        to image: CIImage,
        faces: [TrackedFace],
        faceGeneration: UInt64,
        state: LayerFaceState,
        beautyStrength: Double,
        extent: CGRect
    ) -> CIImage {
        let strength = min(max(beautyStrength, 0.0), 1.0)
        guard strength > 0.005 else { return image }

        var maxFaceWidth: CGFloat = min(extent.width, extent.height) * 0.35
        if !faces.isEmpty {
            maxFaceWidth = 60
            for face in faces {
                maxFaceWidth = max(maxFaceWidth, face.boundingBox.width * extent.width)
            }
        }

        // 1. Edge-preserving noise reduction (smooths skin texture while preserving crisp facial structure)
        var denoised = image
        if let nr = CIFilter(name: "CINoiseReduction") {
            nr.setValue(image.clampedToExtent(), forKey: kCIInputImageKey)
            nr.setValue(Float(0.02 + strength * 0.065), forKey: "inputNoiseLevel")
            nr.setValue(Float(max(0.25, 0.55 - strength * 0.25)), forKey: "inputSharpness")
            if let out = nr.outputImage {
                denoised = out.cropped(to: extent)
            }
        }

        // 2. Light Gaussian skin softening blended at config.beautyStrength * 0.55
        let blurSigma = max(1.2, min(7.5, Double(maxFaceWidth) * (0.008 + strength * 0.012)))
        let blurred = denoised
            .clampedToExtent()
            .applyingGaussianBlur(sigma: blurSigma)
            .cropped(to: extent)

        var beautyImage = denoised
        if let dissolve = CIFilter(name: "CIDissolveTransition") {
            dissolve.setValue(denoised, forKey: kCIInputImageKey)
            dissolve.setValue(blurred, forKey: kCIInputTargetImageKey)
            dissolve.setValue(Float(strength * 0.55), forKey: kCIInputTimeKey)
            if let out = dissolve.outputImage {
                beautyImage = out.cropped(to: extent)
            }
        }

        // 3. Subtle warm highlight clarity
        if let temp = CIFilter(name: "CITemperatureAndTint") {
            temp.setValue(beautyImage, forKey: kCIInputImageKey)
            temp.setValue(CIVector(x: CGFloat(6500.0 + strength * 260.0), y: CGFloat(-strength * 3.0)), forKey: "inputNeutral")
            temp.setValue(CIVector(x: 6500.0, y: 0.0), forKey: "inputTargetNeutral")
            if let out = temp.outputImage {
                beautyImage = out.cropped(to: extent)
            }
        }

        if let colorControls = CIFilter(name: "CIColorControls") {
            colorControls.setValue(beautyImage, forKey: kCIInputImageKey)
            colorControls.setValue(Float(strength * 0.025), forKey: kCIInputBrightnessKey)
            colorControls.setValue(Float(1.0 + strength * 0.035), forKey: kCIInputContrastKey)
            colorControls.setValue(Float(1.0 + strength * 0.035), forKey: kCIInputSaturationKey)
            if let out = colorControls.outputImage {
                beautyImage = out.cropped(to: extent)
            }
        }

        if let highlights = CIFilter(name: "CIHighlightShadowAdjust") {
            highlights.setValue(beautyImage, forKey: kCIInputImageKey)
            highlights.setValue(Float(strength * 0.12), forKey: "inputShadowAmount")
            highlights.setValue(Float(1.0), forKey: "inputHighlightAmount")
            if let out = highlights.outputImage {
                beautyImage = out.cropped(to: extent)
            }
        }

        // 4. Gentle full-frame fallback when face hasn't locked yet
        guard !faces.isEmpty else {
            if let dissolve = CIFilter(name: "CIDissolveTransition") {
                dissolve.setValue(image, forKey: kCIInputImageKey)
                dissolve.setValue(beautyImage, forKey: kCIInputTargetImageKey)
                dissolve.setValue(Float(0.45), forKey: kCIInputTimeKey)
                return dissolve.outputImage?.cropped(to: extent) ?? image
            }
            return image
        }

        // 5. Soft elliptical feather mask covering each face while keeping hair, eyes, and background sharp.
        // Rasterized at 1/4 resolution and cached across frames between 15 Hz Vision updates so CoreImage
        // never allocates/uploads/AGX-compresses a 2 MB full-resolution CGImage every frame.
        let w = max(32, Int((extent.width * 0.25).rounded()))
        let h = max(32, Int((extent.height * 0.25).rounded()))
        let maskRect = CGRect(x: 0, y: 0, width: w, height: h)

        lock.lock()
        let cachedQuarterMask: CIImage? = (
            state.cachedBeautyMaskWidth == w &&
            state.cachedBeautyMaskHeight == h &&
            state.cachedBeautyMaskGeneration == faceGeneration
        ) ? state.cachedBeautyMask : nil
        lock.unlock()

        let quarterSoftMask: CIImage
        if let cachedQuarterMask {
            quarterSoftMask = cachedQuarterMask
        } else {
            guard let maskCtx = CGContext(
                data: nil,
                width: w,
                height: h,
                bitsPerComponent: 8,
                bytesPerRow: w,
                space: CGColorSpaceCreateDeviceGray(),
                bitmapInfo: CGImageAlphaInfo.none.rawValue
            ) else {
                if let dissolve = CIFilter(name: "CIDissolveTransition") {
                    dissolve.setValue(image, forKey: kCIInputImageKey)
                    dissolve.setValue(beautyImage, forKey: kCIInputTargetImageKey)
                    dissolve.setValue(Float(0.45), forKey: kCIInputTimeKey)
                    return dissolve.outputImage?.cropped(to: extent) ?? image
                }
                return image
            }

            let maskW = CGFloat(w)
            let maskH = CGFloat(h)
            maskCtx.setFillColor(gray: 0, alpha: 1)
            maskCtx.fill(maskRect)

            for face in faces {
                let fx = face.boundingBox.origin.x * maskW
                let fy = face.boundingBox.origin.y * maskH
                let fw = face.boundingBox.width * maskW
                let fh = face.boundingBox.height * maskH

                let angle = pixelEyeAxisAngle(for: face, size: CGSize(width: maskW, height: maskH))
                let faceCenter = CGPoint(x: fx + fw * 0.5, y: fy + fh * 0.47)

                // Skin ellipse covers cheeks, forehead, nose, and chin while leaving hairline & outer hair crisp
                maskCtx.saveGState()
                maskCtx.translateBy(x: faceCenter.x, y: faceCenter.y)
                maskCtx.rotate(by: angle)
                maskCtx.setFillColor(gray: 1.0, alpha: 1.0)
                let ellipseW = fw * 0.96
                let ellipseH = fh * 1.04
                maskCtx.fillEllipse(in: CGRect(x: -ellipseW * 0.5, y: -ellipseH * 0.5, width: ellipseW, height: ellipseH))
                maskCtx.restoreGState()

                // Softly exclude eye regions so eyes, lashes, and irises remain razor-sharp
                let eyeCenters: [CGPoint]
                let eyeDist: CGFloat
                if let le = face.leftEyeCenter, let re = face.rightEyeCenter {
                    let p1 = CGPoint(x: le.x * maskW, y: le.y * maskH)
                    let p2 = CGPoint(x: re.x * maskW, y: re.y * maskH)
                    eyeCenters = [p1, p2]
                    eyeDist = max(hypot(p2.x - p1.x, p2.y - p1.y), fw * 0.28)
                } else {
                    eyeCenters = [
                        CGPoint(x: fx + fw * 0.32, y: fy + fh * 0.62),
                        CGPoint(x: fx + fw * 0.68, y: fy + fh * 0.62)
                    ]
                    eyeDist = fw * 0.36
                }

                let eyeCutW = eyeDist * 0.42
                let eyeCutH = eyeDist * 0.24
                maskCtx.setFillColor(gray: 0.0, alpha: 1.0)
                for eyeCenter in eyeCenters {
                    maskCtx.saveGState()
                    maskCtx.translateBy(x: eyeCenter.x, y: eyeCenter.y)
                    maskCtx.rotate(by: angle)
                    maskCtx.fillEllipse(in: CGRect(x: -eyeCutW * 0.5, y: -eyeCutH * 0.5, width: eyeCutW, height: eyeCutH))
                    maskCtx.restoreGState()
                }
            }

            guard let maskCG = maskCtx.makeImage() else { return image }
            let maskFeather = max(1.5, Double(maxFaceWidth) * 0.055 * 0.25)
            quarterSoftMask = CIImage(cgImage: maskCG)
                .clampedToExtent()
                .applyingGaussianBlur(sigma: maskFeather)
                .cropped(to: maskRect)

            lock.lock()
            state.cachedBeautyMask = quarterSoftMask
            state.cachedBeautyMaskWidth = w
            state.cachedBeautyMaskHeight = h
            state.cachedBeautyMaskGeneration = faceGeneration
            lock.unlock()
        }

        let softMask = quarterSoftMask
            .transformed(by: CGAffineTransform(scaleX: extent.width / CGFloat(w), y: extent.height / CGFloat(h)))
            .transformed(by: CGAffineTransform(translationX: extent.origin.x, y: extent.origin.y))
            .cropped(to: extent)

        guard let blend = CIFilter(name: "CIBlendWithMask") else { return image }
        blend.setValue(beautyImage, forKey: kCIInputImageKey)
        blend.setValue(image, forKey: kCIInputBackgroundImageKey)
        blend.setValue(softMask, forKey: kCIInputMaskImageKey)
        return blend.outputImage?.cropped(to: extent) ?? image
    }

    private func applyCustomSticker(
        to image: CIImage,
        faces: [TrackedFace],
        stickerPath: String?,
        extent: CGRect
    ) -> CIImage {
        guard !faces.isEmpty,
              let path = stickerPath,
              !path.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let sticker = loadCustomSticker(path: path) else {
            return image
        }

        let stickerExtent = sticker.extent
        guard stickerExtent.width > 0, stickerExtent.height > 0 else { return image }

        var result = image
        for face in faces {
            let boxPx = CGRect(
                x: extent.origin.x + face.boundingBox.origin.x * extent.width,
                y: extent.origin.y + face.boundingBox.origin.y * extent.height,
                width: face.boundingBox.width * extent.width,
                height: face.boundingBox.height * extent.height
            )
            guard boxPx.width > 1, boxPx.height > 1 else { continue }

            // Scale proportionally to tracked face bounding box while preserving sticker aspect ratio
            let targetW = boxPx.width * 1.28
            let targetH = boxPx.height * 1.28
            let scale = min(targetW / stickerExtent.width, targetH / stickerExtent.height)
            guard scale.isFinite, scale > 0 else { continue }

            let faceCenter = CGPoint(x: boxPx.midX, y: boxPx.midY)
            let angle = pixelEyeAxisAngle(for: face, size: extent.size)

            let transform = CGAffineTransform(
                translationX: -stickerExtent.midX,
                y: -stickerExtent.midY
            )
            .concatenating(CGAffineTransform(scaleX: scale, y: scale))
            .concatenating(CGAffineTransform(rotationAngle: angle))
            .concatenating(CGAffineTransform(translationX: faceCenter.x, y: faceCenter.y))

            let placedSticker = sticker.transformed(by: transform)
            result = placedSticker.composited(over: result).cropped(to: extent)
        }

        return result
    }

    private func loadCustomSticker(path: String) -> CIImage? {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        lock.lock()
        if let cached = customStickerCache[trimmed] {
            lock.unlock()
            return cached
        }
        lock.unlock()

        let url: URL
        if trimmed.hasPrefix("file://"), let parsed = URL(string: trimmed) {
            url = parsed
        } else {
            url = URL(fileURLWithPath: trimmed)
        }

        guard FileManager.default.fileExists(atPath: url.path),
              let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let cgImage = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
            return nil
        }

        var loaded = CIImage(cgImage: cgImage)
        if let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
           let orientation = props[kCGImagePropertyOrientation] as? Int32,
           orientation != 1 {
            loaded = loaded.oriented(forExifOrientation: orientation)
        }

        let ext = loaded.extent
        guard ext.width > 0, ext.height > 0 else { return nil }
        if ext.origin != .zero {
            loaded = loaded.transformed(by: CGAffineTransform(translationX: -ext.origin.x, y: -ext.origin.y))
        }

        lock.lock()
        if customStickerCache.count > 16 {
            customStickerCache.removeAll()
        }
        customStickerCache[trimmed] = loaded
        lock.unlock()

        return loaded
    }

    private func applyPrivacyEffect(
        to image: CIImage,
        faces: [TrackedFace],
        extent: CGRect,
        pixelated: Bool
    ) -> CIImage {
        let w = max(16, Int(extent.width.rounded()))
        let h = max(16, Int(extent.height.rounded()))

        // Render soft elliptical face mask in bottom-left CG coordinates (matching CIImage)
        guard let maskCtx = CGContext(
            data: nil,
            width: w,
            height: h,
            bitsPerComponent: 8,
            bytesPerRow: w,
            space: CGColorSpaceCreateDeviceGray(),
            bitmapInfo: CGImageAlphaInfo.none.rawValue
        ) else {
            return image
        }

        maskCtx.setFillColor(gray: 0, alpha: 1)
        maskCtx.fill(CGRect(x: 0, y: 0, width: w, height: h))
        maskCtx.setFillColor(gray: 1, alpha: 1)

        var maxFaceWidth: CGFloat = 60
        for face in faces {
            let fx = face.boundingBox.origin.x * extent.width
            let fy = face.boundingBox.origin.y * extent.height
            let fw = face.boundingBox.width * extent.width
            let fh = face.boundingBox.height * extent.height
            maxFaceWidth = max(maxFaceWidth, fw)
            let expanded = CGRect(
                x: fx - fw * 0.14,
                y: fy - fh * 0.12,
                width: fw * 1.28,
                height: fh * 1.32
            )
            maskCtx.fillEllipse(in: expanded)
        }

        guard let maskCG = maskCtx.makeImage() else { return image }
        let maskFeather = max(6.0, Double(maxFaceWidth) * 0.06)
        let softMask = CIImage(cgImage: maskCG)
            .transformed(by: CGAffineTransform(translationX: extent.origin.x, y: extent.origin.y))
            .clampedToExtent()
            .applyingGaussianBlur(sigma: maskFeather)
            .cropped(to: extent)

        let stylized: CIImage
        if pixelated {
            let pixelScale = max(10.0, Double(maxFaceWidth) / 8.0)
            if let pix = CIFilter(name: "CIPixellate") {
                pix.setValue(image.clampedToExtent(), forKey: kCIInputImageKey)
                pix.setValue(Float(pixelScale), forKey: kCIInputScaleKey)
                pix.setValue(CIVector(x: extent.midX, y: extent.midY), forKey: kCIInputCenterKey)
                stylized = pix.outputImage?.cropped(to: extent) ?? image
            } else {
                stylized = image
            }
        } else {
            let blurSigma = max(14.0, Double(maxFaceWidth) * 0.13)
            stylized = image
                .clampedToExtent()
                .applyingGaussianBlur(sigma: blurSigma)
                .cropped(to: extent)
        }

        guard let blend = CIFilter(name: "CIBlendWithMask") else { return image }
        blend.setValue(stylized, forKey: kCIInputImageKey)
        blend.setValue(image, forKey: kCIInputBackgroundImageKey)
        blend.setValue(softMask, forKey: kCIInputMaskImageKey)
        return blend.outputImage?.cropped(to: extent) ?? image
    }

    private func renderVectorOverlay(
        effect: FaceEffectKind,
        faces: [TrackedFace],
        size: CGSize
    ) -> CIImage? {
        let w = max(16, Int(size.width.rounded()))
        let h = max(16, Int(size.height.rounded()))

        // Bottom-left CGContext matches Vision & CoreImage coordinate spaces natively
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
        ctx.setAllowsAntialiasing(true)
        ctx.setShouldAntialias(true)

        for face in faces {
            let boxPx = CGRect(
                x: face.boundingBox.origin.x * size.width,
                y: face.boundingBox.origin.y * size.height,
                width: face.boundingBox.width * size.width,
                height: face.boundingBox.height * size.height
            )

            // Eye anchor geometry (fallback to anatomical proportions if eyes occluded)
            let leftEyePx: CGPoint
            let rightEyePx: CGPoint
            if let le = face.leftEyeCenter, let re = face.rightEyeCenter {
                let p1 = le.x <= re.x ? le : re
                let p2 = le.x <= re.x ? re : le
                leftEyePx = CGPoint(x: p1.x * size.width, y: p1.y * size.height)
                rightEyePx = CGPoint(x: p2.x * size.width, y: p2.y * size.height)
            } else {
                leftEyePx = CGPoint(x: boxPx.minX + boxPx.width * 0.32, y: boxPx.minY + boxPx.height * 0.62)
                rightEyePx = CGPoint(x: boxPx.minX + boxPx.width * 0.68, y: boxPx.minY + boxPx.height * 0.62)
            }

            let eyeMid = CGPoint(x: (leftEyePx.x + rightEyePx.x) * 0.5, y: (leftEyePx.y + rightEyePx.y) * 0.5)
            let dx = rightEyePx.x - leftEyePx.x
            let dy = rightEyePx.y - leftEyePx.y
            let eyeDist = max(hypot(dx, dy), boxPx.width * 0.30)
            let angle = atan2(dy, dx)

            switch effect {
            case .studioGlasses:
                drawGlasses(in: ctx, center: eyeMid, eyeDist: eyeDist, angle: angle, isSunglasses: false)
            case .sunglasses:
                drawGlasses(in: ctx, center: eyeMid, eyeDist: eyeDist, angle: angle, isSunglasses: true)
            case .broadcastHalo:
                drawBroadcastHalo(in: ctx, faceBox: boxPx, angle: angle)
            case .neonVisor:
                drawNeonVisor(in: ctx, center: eyeMid, eyeDist: eyeDist, angle: angle)
            case .none, .privacyBlur, .pixelFace, .studioBeauty, .customSticker:
                break
            }
        }

        guard let cg = ctx.makeImage() else { return nil }
        return CIImage(cgImage: cg)
    }

    private func drawGlasses(
        in ctx: CGContext,
        center: CGPoint,
        eyeDist: CGFloat,
        angle: CGFloat,
        isSunglasses: Bool
    ) {
        ctx.saveGState()
        ctx.translateBy(x: center.x, y: center.y)
        ctx.rotate(by: angle)

        let lensW = eyeDist * 0.88
        let lensH = eyeDist * (isSunglasses ? 0.62 : 0.58)
        let gap = eyeDist * 0.16
        let cornerR = lensH * (isSunglasses ? 0.28 : 0.32)

        let leftRect = CGRect(x: -(gap * 0.5 + lensW), y: -lensH * 0.5, width: lensW, height: lensH)
        let rightRect = CGRect(x: gap * 0.5, y: -lensH * 0.5, width: lensW, height: lensH)

        let leftPath = CGPath(roundedRect: leftRect, cornerWidth: cornerR, cornerHeight: cornerR, transform: nil)
        let rightPath = CGPath(roundedRect: rightRect, cornerWidth: cornerR, cornerHeight: cornerR, transform: nil)

        // Subtle drop shadow for physical realism
        ctx.setShadow(
            offset: CGSize(width: 0, height: -eyeDist * 0.04),
            blur: eyeDist * 0.08,
            color: CGColor(red: 0, green: 0, blue: 0, alpha: 0.45)
        )

        // Lens fill
        for (rect, path) in [(leftRect, leftPath), (rightRect, rightPath)] {
            ctx.saveGState()
            ctx.addPath(path)
            ctx.clip()

            let colors: [CGColor] = isSunglasses
                ? [
                    CGColor(red: 0.04, green: 0.05, blue: 0.09, alpha: 0.94),
                    CGColor(red: 0.14, green: 0.18, blue: 0.26, alpha: 0.84)
                  ]
                : [
                    CGColor(red: 0.72, green: 0.88, blue: 1.0, alpha: 0.16),
                    CGColor(red: 0.95, green: 0.98, blue: 1.0, alpha: 0.06)
                  ]
            if let grad = CGGradient(colorsSpace: colorSpace, colors: colors as CFArray, locations: [0, 1]) {
                ctx.drawLinearGradient(
                    grad,
                    start: CGPoint(x: rect.minX, y: rect.maxY),
                    end: CGPoint(x: rect.maxX, y: rect.minY),
                    options: []
                )
            }

            // Diagonal specular reflection glint across lens
            ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: isSunglasses ? 0.24 : 0.30))
            ctx.beginPath()
            ctx.move(to: CGPoint(x: rect.minX + rect.width * 0.14, y: rect.maxY))
            ctx.addLine(to: CGPoint(x: rect.minX + rect.width * 0.34, y: rect.maxY))
            ctx.addLine(to: CGPoint(x: rect.minX + rect.width * 0.18, y: rect.minY))
            ctx.addLine(to: CGPoint(x: rect.minX + rect.width * 0.02, y: rect.minY))
            ctx.closePath()
            ctx.fillPath()
            ctx.restoreGState()
        }

        // Frame rim strokes
        let strokeColor = isSunglasses
            ? CGColor(red: 0.08, green: 0.09, blue: 0.11, alpha: 0.98)
            : CGColor(red: 0.14, green: 0.17, blue: 0.22, alpha: 0.96)
        let strokeWidth = max(2.0, eyeDist * (isSunglasses ? 0.075 : 0.055))

        ctx.setStrokeColor(strokeColor)
        ctx.setLineWidth(strokeWidth)
        ctx.setLineCap(.round)
        ctx.addPath(leftPath)
        ctx.addPath(rightPath)
        ctx.strokePath()

        // Nose bridge arch
        ctx.beginPath()
        ctx.move(to: CGPoint(x: -gap * 0.5, y: lensH * 0.08))
        ctx.addQuadCurve(to: CGPoint(x: gap * 0.5, y: lensH * 0.08), control: CGPoint(x: 0, y: lensH * 0.26))
        ctx.strokePath()

        // Aviator top brow bar for sunglasses
        if isSunglasses {
            ctx.setLineWidth(strokeWidth * 0.7)
            ctx.beginPath()
            ctx.move(to: CGPoint(x: -gap * 0.5 - lensW * 0.15, y: lensH * 0.44))
            ctx.addLine(to: CGPoint(x: gap * 0.5 + lensW * 0.15, y: lensH * 0.44))
            ctx.strokePath()
        }

        // Outer temple hinge stubs
        ctx.setLineWidth(strokeWidth * 0.85)
        ctx.beginPath()
        ctx.move(to: CGPoint(x: leftRect.minX, y: lensH * 0.24))
        ctx.addLine(to: CGPoint(x: leftRect.minX - eyeDist * 0.16, y: lensH * 0.20))
        ctx.move(to: CGPoint(x: rightRect.maxX, y: lensH * 0.24))
        ctx.addLine(to: CGPoint(x: rightRect.maxX + eyeDist * 0.16, y: lensH * 0.20))
        ctx.strokePath()

        ctx.restoreGState()
    }

    private func drawBroadcastHalo(in ctx: CGContext, faceBox: CGRect, angle: CGFloat) {
        ctx.saveGState()
        let haloCenter = CGPoint(x: faceBox.midX, y: faceBox.maxY + faceBox.height * 0.18)
        ctx.translateBy(x: haloCenter.x, y: haloCenter.y)
        ctx.rotate(by: angle)

        let haloW = faceBox.width * 1.18
        let haloH = faceBox.height * 0.28
        let haloRect = CGRect(x: -haloW * 0.5, y: -haloH * 0.5, width: haloW, height: haloH)

        // Outer golden ambient bloom
        ctx.setShadow(
            offset: .zero,
            blur: max(12, faceBox.width * 0.14),
            color: CGColor(red: 1.0, green: 0.82, blue: 0.30, alpha: 0.95)
        )
        ctx.setStrokeColor(CGColor(red: 1.0, green: 0.86, blue: 0.42, alpha: 0.88))
        ctx.setLineWidth(max(4.0, faceBox.width * 0.055))
        ctx.strokeEllipse(in: haloRect)

        // Crisp luminous inner core
        ctx.setShadow(offset: .zero, blur: max(4, faceBox.width * 0.04), color: CGColor(red: 1, green: 1, blue: 1, alpha: 0.9))
        ctx.setStrokeColor(CGColor(red: 1.0, green: 0.98, blue: 0.88, alpha: 0.95))
        ctx.setLineWidth(max(2.0, faceBox.width * 0.022))
        ctx.strokeEllipse(in: haloRect)

        ctx.restoreGState()
    }

    private func drawNeonVisor(in ctx: CGContext, center: CGPoint, eyeDist: CGFloat, angle: CGFloat) {
        ctx.saveGState()
        ctx.translateBy(x: center.x, y: center.y)
        ctx.rotate(by: angle)

        let visorW = eyeDist * 2.38
        let visorH = eyeDist * 0.72
        let halfW = visorW * 0.5
        let halfH = visorH * 0.5

        // Sleek chamfered cyber visor silhouette
        let path = CGMutablePath()
        path.move(to: CGPoint(x: -halfW * 0.92, y: halfH))
        path.addLine(to: CGPoint(x: halfW * 0.92, y: halfH))
        path.addLine(to: CGPoint(x: halfW, y: halfH * 0.42))
        path.addLine(to: CGPoint(x: halfW * 0.84, y: -halfH))
        path.addLine(to: CGPoint(x: halfW * 0.18, y: -halfH * 0.65))
        path.addLine(to: CGPoint(x: 0, y: -halfH * 0.38))
        path.addLine(to: CGPoint(x: -halfW * 0.18, y: -halfH * 0.65))
        path.addLine(to: CGPoint(x: -halfW * 0.84, y: -halfH))
        path.addLine(to: CGPoint(x: -halfW, y: halfH * 0.42))
        path.closeSubpath()

        // Translucent cyber gradient fill
        ctx.saveGState()
        ctx.addPath(path)
        ctx.clip()
        if let grad = CGGradient(
            colorsSpace: colorSpace,
            colors: [
                CGColor(red: 0.0, green: 0.92, blue: 1.0, alpha: 0.68),
                CGColor(red: 0.45, green: 0.20, blue: 0.98, alpha: 0.65),
                CGColor(red: 1.0, green: 0.16, blue: 0.72, alpha: 0.72)
            ] as CFArray,
            locations: [0.0, 0.5, 1.0]
        ) {
            ctx.drawLinearGradient(
                grad,
                start: CGPoint(x: -halfW, y: halfH),
                end: CGPoint(x: halfW, y: -halfH),
                options: []
            )
        }

        // Subtle horizontal HUD scanline bar
        ctx.setStrokeColor(CGColor(red: 0.85, green: 1.0, blue: 1.0, alpha: 0.45))
        ctx.setLineWidth(max(1.2, eyeDist * 0.018))
        ctx.move(to: CGPoint(x: -halfW * 0.8, y: halfH * 0.12))
        ctx.addLine(to: CGPoint(x: halfW * 0.8, y: halfH * 0.12))
        ctx.strokePath()
        ctx.restoreGState()

        // Outer neon cyan glow rim
        ctx.setShadow(
            offset: .zero,
            blur: max(8, eyeDist * 0.15),
            color: CGColor(red: 0.05, green: 0.95, blue: 1.0, alpha: 0.95)
        )
        ctx.setStrokeColor(CGColor(red: 0.40, green: 0.98, blue: 1.0, alpha: 0.98))
        ctx.setLineWidth(max(2.5, eyeDist * 0.05))
        ctx.addPath(path)
        ctx.strokePath()

        ctx.restoreGState()
    }
}
