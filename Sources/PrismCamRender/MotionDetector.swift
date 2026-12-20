import Foundation
import CoreImage
import CoreGraphics
import Metal
import PrismCamCore

/// Result returned from a single frame of `MotionDetector.analyze`.
public struct MotionDetectionResult: Equatable {
    public let intensityPercent: Double
    public let shouldTrigger: Bool

    public init(intensityPercent: Double, shouldTrigger: Bool) {
        self.intensityPercent = intensityPercent
        self.shouldTrigger = shouldTrigger
    }
}

/// Low-overhead GPU-assisted motion detector that downsamples incoming frames to a 64x36
/// grayscale bitmap, computes frame-to-frame absolute luminance deltas against `sensitivity`,
/// tracks a rolling 60-point intensity history, and fires triggers respecting threshold & cooldown.
public final class MotionDetector {
    public static let sampleWidth = 64
    public static let sampleHeight = 36
    public static let maxHistoryCount = 60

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

    private let grayColorSpace = CGColorSpaceCreateDeviceGray()
    private let lock = NSLock()

    private var currentLuma: [UInt8]
    private var previousLuma: [UInt8]
    private var hasPreviousFrame = false
    private var lastTriggerDate: Date?

    /// Rolling 60-point motion intensity history (values 0...100%).
    public private(set) var history: [Double] = []

    public init(ciContext: CIContext? = nil) {
        let count = Self.sampleWidth * Self.sampleHeight
        self.currentLuma = [UInt8](repeating: 0, count: count)
        self.previousLuma = [UInt8](repeating: 0, count: count)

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
        let count = Self.sampleWidth * Self.sampleHeight
        self.currentLuma = [UInt8](repeating: 0, count: count)
        self.previousLuma = [UInt8](repeating: 0, count: count)
        self.ciContextProvider = ciContextProvider
    }

    /// Resets previous frame reference, history, and trigger cooldown.
    public func reset() {
        lock.lock()
        defer { lock.unlock() }
        hasPreviousFrame = false
        lastTriggerDate = nil
        history.removeAll(keepingCapacity: true)
    }

    /// Analyzes a single video frame and returns `(intensityPercent, shouldTrigger)`.
    public func analyze(
        image: CIImage,
        config: MotionDetectionConfig,
        now: Date = Date()
    ) -> MotionDetectionResult {
        guard config.enabled else {
            return MotionDetectionResult(intensityPercent: 0.0, shouldTrigger: false)
        }

        let extent = image.extent
        guard !extent.isEmpty,
              extent.width.isFinite,
              extent.height.isFinite,
              extent.width > 0,
              extent.height > 0 else {
            return MotionDetectionResult(intensityPercent: 0.0, shouldTrigger: false)
        }

        let targetW = CGFloat(Self.sampleWidth)
        let targetH = CGFloat(Self.sampleHeight)
        let targetBounds = CGRect(x: 0, y: 0, width: targetW, height: targetH)

        let scaled = image
            .transformed(by: CGAffineTransform(translationX: -extent.origin.x, y: -extent.origin.y))
            .transformed(by: CGAffineTransform(scaleX: targetW / extent.width, y: targetH / extent.height))
            .cropped(to: targetBounds)

        lock.lock()
        defer { lock.unlock() }

        currentLuma.withUnsafeMutableBytes { rawBuf in
            guard let ptr = rawBuf.baseAddress else { return }
            ciContext.render(
                scaled,
                toBitmap: ptr,
                rowBytes: Self.sampleWidth,
                bounds: targetBounds,
                format: .L8,
                colorSpace: grayColorSpace
            )
        }

        let pixelCount = Self.sampleWidth * Self.sampleHeight
        guard hasPreviousFrame else {
            swap(&previousLuma, &currentLuma)
            hasPreviousFrame = true
            appendHistoryLocked(0.0)
            return MotionDetectionResult(intensityPercent: 0.0, shouldTrigger: false)
        }

        // Map sensitivity (0.05...1.0) to per-pixel luminance delta threshold (60 down to 5)
        let clampedSensitivity = min(max(config.sensitivity, 0.05), 1.0)
        let pixelThreshold = Int(((1.0 - clampedSensitivity) * 58.0 + 5.0).rounded())

        var changedPixels = 0
        for i in 0..<pixelCount {
            let diff = abs(Int(currentLuma[i]) - Int(previousLuma[i]))
            if diff > pixelThreshold {
                changedPixels += 1
            }
        }

        swap(&previousLuma, &currentLuma)

        let intensityPercent = min(100.0, (Double(changedPixels) / Double(pixelCount)) * 100.0)
        appendHistoryLocked(intensityPercent)

        let cooldown = max(0.0, config.cooldownSeconds)
        let cooldownElapsed: Bool
        if let lastTrigger = lastTriggerDate {
            cooldownElapsed = now.timeIntervalSince(lastTrigger) >= cooldown
        } else {
            cooldownElapsed = true
        }

        let shouldTrigger = (intensityPercent >= config.thresholdPercent) && cooldownElapsed
        if shouldTrigger {
            lastTriggerDate = now
        }

        return MotionDetectionResult(
            intensityPercent: intensityPercent,
            shouldTrigger: shouldTrigger
        )
    }

    private func appendHistoryLocked(_ value: Double) {
        history.append(value)
        if history.count > Self.maxHistoryCount {
            history.removeFirst(history.count - Self.maxHistoryCount)
        }
    }
}
