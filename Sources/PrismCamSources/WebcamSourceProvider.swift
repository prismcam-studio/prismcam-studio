import Foundation
import AppKit
import AVFoundation
import CoreImage
import CoreVideo
import CoreMedia
import PrismCamCore

public final class WebcamSourceProvider: NSObject, VideoFrameProvider, AVCaptureVideoDataOutputSampleBufferDelegate {
    public let sourceID: UUID

    private let stateLock = NSLock()
    private var _config: VideoSourceConfig
    private var _isRunning: Bool = false
    private var _statusText: String = "Idle"
    private var _latestPixelBuffer: CVPixelBuffer?
    private var _latestImage: CIImage?
    private var _latestImageSequence: UInt64 = 0
    private var _frameSequence: UInt64 = 0
    private var _hardwareSettings: CameraHardwareSettings
    private var _onNewFrame: (() -> Void)?
    private var _onTargetLost: ((SourceTargetLossInfo) -> Void)?
    private var _isTargetMissing: Bool = false

    public var onTargetLost: ((SourceTargetLossInfo) -> Void)? {
        get {
            stateLock.lock()
            defer { stateLock.unlock() }
            return _onTargetLost
        }
        set {
            stateLock.lock()
            _onTargetLost = newValue
            stateLock.unlock()
        }
    }

    public var isTargetMissing: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _isTargetMissing
    }

    public var onNewFrame: (() -> Void)? {
        get {
            stateLock.lock()
            defer { stateLock.unlock() }
            return _onNewFrame
        }
        set {
            stateLock.lock()
            _onNewFrame = newValue
            stateLock.unlock()
        }
    }

    public var latestFrameSequence: UInt64 {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _frameSequence
    }

    private let sessionQueue = DispatchQueue(label: "com.prismcam.sources.webcam.session", qos: .userInitiated)
    private let videoOutputQueue = DispatchQueue(
        label: "com.prismcam.sources.webcam.video",
        qos: .userInteractive,
        autoreleaseFrequency: .workItem
    )

    private var captureSession: AVCaptureSession?
    private var activeDevice: AVCaptureDevice?
    private var activeInput: AVCaptureDeviceInput?
    private var videoOutput: AVCaptureVideoDataOutput?
    private var desiredRunning: Bool = false
    private var observers: [NSObjectProtocol] = []
    private var workspaceObservers: [NSObjectProtocol] = []
    private var isReconnectPending: Bool = false
    private var consecutiveReconnectAttempts: Int = 0
    private var sessionGeneration: UInt64 = 0
    private var healthyStreamStartTime: CFAbsoluteTime = 0
    private static let maxReconnectAttempts: Int = 5
    private static let healthyResetSeconds: CFAbsoluteTime = 5.0
    private var preferredMaxWidth: Int32 = 1920
    private var preferredMaxHeight: Int32 = 1080
    private var preferredMaxFPS: Double = 60.0

    public var config: VideoSourceConfig {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _config
    }

    public var isRunning: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _isRunning
    }

    public var statusText: String {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _statusText
    }

    public init(config: VideoSourceConfig) {
        self.sourceID = config.id
        self._config = config
        self._hardwareSettings = config.cameraHardware
        super.init()
    }

    deinit {
        removeObservers()
        let session = captureSession
        session?.stopRunning()
    }

    // MARK: - Discovery

    public static func isLikelyVirtualCamera(name: String, manufacturer: String, uniqueID: String) -> Bool {
        let combined = "\(name) \(manufacturer) \(uniqueID)".lowercased()
        let virtualMarkers = [
            "virtual",
            "manycam",
            "visicom",
            "obs ",
            "obs-",
            "obs project",
            "focalbay",
            "prismcam",
            "samplevideo",
            "snap camera",
            "mmhmm",
            "camtwist",
            "ndi video",
            "ndi webcam",
            "epoccam",
            "camo ",
            "reincubate"
        ]
        return virtualMarkers.contains { combined.contains($0) }
    }

    public static func sortDiscoveredCameras(
        _ cameras: [DiscoveredCameraDevice],
        systemDefaultID: String? = nil
    ) -> [DiscoveredCameraDevice] {
        cameras.sorted { lhs, rhs in
            // 1. Always put real physical cameras ahead of virtual webcams
            if lhs.isVirtual != rhs.isVirtual {
                return !lhs.isVirtual
            }
            // 2. Prefer macOS's default physical camera next
            if let defID = systemDefaultID {
                let lhsDef = lhs.uniqueID == defID
                let rhsDef = rhs.uniqueID == defID
                if lhsDef != rhsDef {
                    return lhsDef
                }
            }
            // 3. Built-in cameras before external if both are physical, then alphabetical
            if lhs.isExternal != rhs.isExternal {
                return !lhs.isExternal
            }
            return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
        }
    }

    public static func discoverCameras() -> [DiscoveredCameraDevice] {
        var deviceTypes: [AVCaptureDevice.DeviceType] = [
            .builtInWideAngleCamera,
            .external,
            .continuityCamera
        ]
        if #available(macOS 13.0, *) {
            deviceTypes.append(.deskViewCamera)
        }

        let discovery = AVCaptureDevice.DiscoverySession(
            deviceTypes: deviceTypes,
            mediaType: .video,
            position: .unspecified
        )

        var seenIDs = Set<String>()
        var devices: [AVCaptureDevice] = []
        for device in discovery.devices where seenIDs.insert(device.uniqueID).inserted {
            devices.append(device)
        }
        if let defaultVideo = AVCaptureDevice.default(for: .video),
           seenIDs.insert(defaultVideo.uniqueID).inserted {
            devices.append(defaultVideo)
        }

        let mapped = devices.map { device in
            let isExternal = device.deviceType == .external || device.deviceType == .continuityCamera
            let isVirtual = isLikelyVirtualCamera(
                name: device.localizedName,
                manufacturer: device.manufacturer,
                uniqueID: device.uniqueID
            )
            return DiscoveredCameraDevice(
                uniqueID: device.uniqueID,
                name: device.localizedName,
                manufacturer: device.manufacturer,
                isExternal: isExternal,
                isVirtual: isVirtual
            )
        }

        let defaultID = AVCaptureDevice.default(for: .video)?.uniqueID
        return sortDiscoveredCameras(mapped, systemDefaultID: defaultID)
    }

    // MARK: - VideoFrameProvider

    public func start() {
        sessionQueue.async { [weak self] in
            guard let self else { return }
            self.desiredRunning = true
            self.startIfAuthorizedOnSessionQueue()
        }
    }

    public func stop() {
        sessionQueue.async { [weak self] in
            guard let self else { return }
            self.desiredRunning = false
            self.teardownSessionOnSessionQueue(status: "Stopped")
        }
    }

    public func updateConfig(_ newConfig: VideoSourceConfig) {
        let oldConfig: VideoSourceConfig
        stateLock.lock()
        oldConfig = _config
        _config = newConfig
        _hardwareSettings = newConfig.cameraHardware
        stateLock.unlock()

        if oldConfig.deviceUniqueID != newConfig.deviceUniqueID {
            sessionQueue.async { [weak self] in
                guard let self else { return }
                if self.desiredRunning {
                    self.teardownSessionOnSessionQueue(status: "Switching camera...")
                    self.startIfAuthorizedOnSessionQueue()
                }
            }
        } else if oldConfig.cameraHardware != newConfig.cameraHardware {
            applyHardwareSettings(newConfig.cameraHardware)
        }
    }

    public func latestPixelBuffer() -> CVPixelBuffer? {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _latestPixelBuffer
    }

    public func latestImage() -> CIImage? {
        stateLock.lock()
        let seq = _frameSequence
        if let cached = _latestImage, _latestImageSequence == seq {
            stateLock.unlock()
            return cached
        }
        guard let pixelBuffer = _latestPixelBuffer else {
            stateLock.unlock()
            return nil
        }
        let hw = _hardwareSettings
        stateLock.unlock()

        var image = CIImage(cvPixelBuffer: pixelBuffer)

        if !hw.autoExposure, abs(hw.exposureBias) > 0.005 {
            if let filter = CIFilter(name: "CIExposureAdjust") {
                filter.setValue(image, forKey: kCIInputImageKey)
                filter.setValue(hw.exposureBias, forKey: kCIInputEVKey)
                if let out = filter.outputImage {
                    image = out
                }
            }
        }

        if !hw.autoWhiteBalance, abs(hw.whiteBalanceKelvin - 5200.0) > 10.0 {
            if let filter = CIFilter(name: "CITemperatureAndTint") {
                filter.setValue(image, forKey: kCIInputImageKey)
                filter.setValue(CIVector(x: CGFloat(hw.whiteBalanceKelvin), y: 0), forKey: "inputNeutral")
                filter.setValue(CIVector(x: 5200.0, y: 0), forKey: "inputTargetNeutral")
                if let out = filter.outputImage {
                    image = out
                }
            }
        }

        stateLock.lock()
        if _frameSequence == seq {
            _latestImage = image
            _latestImageSequence = seq
        }
        stateLock.unlock()
        return image
    }

    /// Returns true if the camera's active minimum frame duration is invalid or drifted more than 2 fps
    /// away from the desired capture frame rate (common on macOS after `AVCaptureSession.startRunning()`
    /// or USB UVC cold-start stream negotiation).
    public static func captureRateHasDrifted(
        activeMinFrameDuration: CMTime,
        desiredFPS: Double
    ) -> Bool {
        guard desiredFPS > 0 else { return false }
        guard activeMinFrameDuration.isValid, !activeMinFrameDuration.isIndefinite else { return true }
        let seconds = CMTimeGetSeconds(activeMinFrameDuration)
        guard seconds.isFinite, seconds > 0 else { return true }
        let activeFPS = 1.0 / seconds
        return abs(activeFPS - desiredFPS) > 2.0
    }

    /// Updates preferred capture ceiling to match the studio output canvas so 1080p canvases
    /// run native 1080p@60 without wasting 4x USB/GPU bandwidth, while 1440p/4K canvases capture native 4K.
    public func setPreferredCapture(maxWidth: Int32, maxHeight: Int32, maxFPS: Double) {
        let targetW = max(1280, maxWidth)
        let targetH = max(720, maxHeight)
        let targetFPS = max(30.0, min(60.0, maxFPS))

        sessionQueue.async { [weak self] in
            guard let self else { return }
            let changed = (self.preferredMaxWidth != targetW || self.preferredMaxHeight != targetH || abs(self.preferredMaxFPS - targetFPS) > 0.5)
            self.preferredMaxWidth = targetW
            self.preferredMaxHeight = targetH
            self.preferredMaxFPS = targetFPS

            guard let device = self.activeDevice, let session = self.captureSession, session.isRunning else {
                return
            }
            self.applyPreferredFormatToRunningSessionOnSessionQueue(
                session: session,
                device: device,
                output: self.videoOutput,
                force: changed
            )
        }
    }

    /// Re-enforces preferred capture format, pixel format, and min/max frame durations on a live running
    /// `AVCaptureSession`. On macOS (`AVCaptureSessionPresetInputPriority` is unavailable), cold-starting a
    /// session via `startRunning()` can reset a camera's `activeFormat` and frame duration back to 30 fps;
    /// calling this after `startRunning()` ensures the saved target FPS (e.g. 60 fps) sticks immediately.
    @discardableResult
    private func applyPreferredFormatToRunningSessionOnSessionQueue(
        session: AVCaptureSession,
        device: AVCaptureDevice,
        output: AVCaptureVideoDataOutput?,
        force: Bool
    ) -> String {
        let previousFormat = device.activeFormat
        let previousSubType = CMFormatDescriptionGetMediaSubType(previousFormat.formatDescription)
        let desired = selectBestFormatCandidate(
            for: device,
            maxWidth: preferredMaxWidth,
            maxHeight: preferredMaxHeight,
            maxFPS: preferredMaxFPS
        )
        let formatWillChange = (desired != nil && desired!.format != previousFormat)
        let fpsDrifted = desired.map {
            Self.captureRateHasDrifted(
                activeMinFrameDuration: device.activeVideoMinFrameDuration,
                desiredFPS: $0.targetFPS
            )
        } ?? false

        guard force || formatWillChange || fpsDrifted else {
            let dims = CMVideoFormatDescriptionGetDimensions(previousFormat.formatDescription)
            let fps = Int(round(desired?.targetFPS ?? preferredMaxFPS))
            return "\(dims.width)×\(dims.height) @ \(fps)fps"
        }

        let selectedSummary: String
        if formatWillChange {
            session.beginConfiguration()
            selectedSummary = configureBestFormat(
                for: device,
                maxWidth: preferredMaxWidth,
                maxHeight: preferredMaxHeight,
                maxFPS: preferredMaxFPS
            )
            let newSubType = CMFormatDescriptionGetMediaSubType(device.activeFormat.formatDescription)
            if newSubType != previousSubType, let output {
                configureOptimalPixelFormat(for: output, matching: device)
            }
            session.commitConfiguration()
        } else {
            selectedSummary = configureBestFormat(
                for: device,
                maxWidth: preferredMaxWidth,
                maxHeight: preferredMaxHeight,
                maxFPS: preferredMaxFPS
            )
        }
        applyHardwareSettingsOnSessionQueue(config.cameraHardware, to: device)
        setState(running: true, status: "\(device.localizedName) · \(selectedSummary)")
        return selectedSummary
    }

    // MARK: - Camera Hardware Settings

    public func applyHardwareSettings(_ settings: CameraHardwareSettings) {
        stateLock.lock()
        _hardwareSettings = settings
        _config.cameraHardware = settings
        stateLock.unlock()

        sessionQueue.async { [weak self] in
            guard let self, let device = self.activeDevice else { return }
            self.applyHardwareSettingsOnSessionQueue(settings, to: device)
        }
    }

    private func applyHardwareSettingsOnSessionQueue(_ settings: CameraHardwareSettings, to device: AVCaptureDevice) {
        do {
            try device.lockForConfiguration()
            defer { device.unlockForConfiguration() }

            // Exposure mode
            if settings.autoExposure {
                if device.isExposureModeSupported(.continuousAutoExposure) {
                    device.exposureMode = .continuousAutoExposure
                } else if device.isExposureModeSupported(.autoExpose) {
                    device.exposureMode = .autoExpose
                }
            } else {
                if device.isExposureModeSupported(.locked) {
                    device.exposureMode = .locked
                }
            }

            // White balance mode
            if settings.autoWhiteBalance {
                if device.isWhiteBalanceModeSupported(.continuousAutoWhiteBalance) {
                    device.whiteBalanceMode = .continuousAutoWhiteBalance
                } else if device.isWhiteBalanceModeSupported(.autoWhiteBalance) {
                    device.whiteBalanceMode = .autoWhiteBalance
                }
            } else {
                if device.isWhiteBalanceModeSupported(.locked) {
                    device.whiteBalanceMode = .locked
                }
            }

            // Focus mode
            if settings.autoFocus {
                if device.isFocusModeSupported(.continuousAutoFocus) {
                    device.focusMode = .continuousAutoFocus
                } else if device.isFocusModeSupported(.autoFocus) {
                    device.focusMode = .autoFocus
                }
            } else {
                if device.isFocusModeSupported(.locked) {
                    device.focusMode = .locked
                }
            }

            // Low-light boost behavior on macOS: permit longer exposure frame duration when enabled,
            // while preserving the active preferredMaxFPS ceiling (30 vs 60 fps).
            let ranges = device.activeFormat.videoSupportedFrameRateRanges
            if let bestRange = ranges.max(by: { $0.maxFrameRate < $1.maxFrameRate }) {
                let targetFPS = min(self.preferredMaxFPS, max(bestRange.minFrameRate, bestRange.maxFrameRate))
                let minDuration = CMTime(value: 1, timescale: CMTimeScale(max(1, Int32(round(targetFPS)))))
                if settings.lowLightBoost {
                    let floorFPS = Self.lowLightFloorFPS(forTargetFPS: targetFPS)
                    let lowLightFPS = max(bestRange.minFrameRate, min(floorFPS, targetFPS))
                    let maxDuration = CMTime(value: 1, timescale: CMTimeScale(max(1, Int32(round(lowLightFPS)))))
                    device.activeVideoMinFrameDuration = clampDuration(minDuration, to: bestRange)
                    device.activeVideoMaxFrameDuration = clampDuration(maxDuration, to: bestRange)
                } else {
                    let clamped = clampDuration(minDuration, to: bestRange)
                    device.activeVideoMinFrameDuration = clamped
                    device.activeVideoMaxFrameDuration = clamped
                }
            }
        } catch {
            // Device may not allow locking certain parameters (e.g. virtual or UVC cameras); ignore safely.
        }
    }

    // MARK: - Session Management

    private func startIfAuthorizedOnSessionQueue() {
        guard desiredRunning else { return }

        if let session = captureSession, session.isRunning {
            return
        }

        let authStatus = AVCaptureDevice.authorizationStatus(for: .video)
        switch authStatus {
        case .authorized:
            configureAndStartSessionOnSessionQueue()
        case .notDetermined:
            setState(running: false, status: "Requesting camera permission...")
            AVCaptureDevice.requestAccess(for: .video) { [weak self] granted in
                guard let self else { return }
                self.sessionQueue.async {
                    guard self.desiredRunning else { return }
                    if granted {
                        self.configureAndStartSessionOnSessionQueue()
                    } else {
                        self.setState(running: false, status: "Camera permission denied")
                    }
                }
            }
        case .denied, .restricted:
            setState(running: false, status: "Camera permission denied (enable in System Settings)")
        @unknown default:
            setState(running: false, status: "Camera authorization unavailable")
        }
    }

    private func configureAndStartSessionOnSessionQueue() {
        guard desiredRunning else { return }

        let currentConfig = config
        guard let device = resolveCameraDevice(preferredUniqueID: currentConfig.deviceUniqueID) else {
            let hadExplicitTarget = !(currentConfig.deviceUniqueID?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
            let available = Self.discoverCameras()
            let candidates = available.map { cam in
                SourceReplacementCandidate(
                    id: "cam-\(cam.uniqueID)",
                    label: cam.name,
                    subtitle: cam.isExternal ? "External Camera" : (cam.isVirtual ? "Virtual Camera" : "Built-in Camera"),
                    cameraUniqueID: cam.uniqueID
                )
            }
            let callback: ((SourceTargetLossInfo) -> Void)?
            stateLock.lock()
            _isRunning = false
            _isTargetMissing = hadExplicitTarget
            _latestPixelBuffer = nil
            _latestImage = nil
            _latestImageSequence = 0
            _statusText = hadExplicitTarget ? "Camera disconnected (\(currentConfig.name)) — off air" : "No camera device found"
            callback = hadExplicitTarget ? _onTargetLost : nil
            stateLock.unlock()
            if let callback {
                callback(SourceTargetLossInfo(
                    sourceID: sourceID,
                    sourceName: currentConfig.name,
                    kind: .webcam,
                    missingTargetLabel: currentConfig.name,
                    candidates: candidates
                ))
            }
            return
        }

        let session = AVCaptureSession()
        session.beginConfiguration()

        do {
            let input = try AVCaptureDeviceInput(device: device)
            guard session.canAddInput(input) else {
                session.commitConfiguration()
                setState(running: false, status: "Unable to attach camera input")
                return
            }
            session.addInput(input)

            let output = AVCaptureVideoDataOutput()
            output.alwaysDiscardsLateVideoFrames = true
            output.setSampleBufferDelegate(self, queue: videoOutputQueue)

            guard session.canAddOutput(output) else {
                session.commitConfiguration()
                setState(running: false, status: "Unable to attach video output")
                return
            }
            session.addOutput(output)

            if let connection = output.connection(with: .video), connection.isVideoMirroringSupported {
                connection.automaticallyAdjustsVideoMirroring = false
                connection.isVideoMirrored = false
            }

            _ = configureBestFormat(
                for: device,
                maxWidth: preferredMaxWidth,
                maxHeight: preferredMaxHeight,
                maxFPS: preferredMaxFPS
            )
            // Select zero-conversion Metal/CoreImage-native pixel format matching the camera's active format.
            // This eliminates VTPixelTransferSession CPU/accelerator BGRA conversion in CMIOBaseUnits.
            configureOptimalPixelFormat(for: output, matching: device)

            session.commitConfiguration()

            let hwSettings = config.cameraHardware
            applyHardwareSettingsOnSessionQueue(hwSettings, to: device)

            self.captureSession = session
            self.activeDevice = device
            self.activeInput = input
            self.videoOutput = output

            installObservers(for: session, device: device)
            session.startRunning()

            if session.isRunning {
                // On macOS, `AVCaptureSession.startRunning()` uses the default `.high` preset and can reset
                // `device.activeFormat` / `activeVideoMinFrameDuration` back to 30 fps on cold launch.
                // Immediately re-enforce our target format & frame rate on the live running session, and
                // run one lightweight 350ms post-start check for USB UVC cameras that renegotiate on stream open.
                let finalSummary = applyPreferredFormatToRunningSessionOnSessionQueue(
                    session: session,
                    device: device,
                    output: output,
                    force: true
                )
                setState(running: true, status: "\(device.localizedName) · \(finalSummary)")

                sessionQueue.asyncAfter(deadline: .now() + 0.35) { [weak self, weak session, weak device] in
                    guard let self, let session, let device,
                          self.desiredRunning,
                          self.captureSession === session,
                          self.activeDevice === device,
                          session.isRunning else {
                        return
                    }
                    _ = self.applyPreferredFormatToRunningSessionOnSessionQueue(
                        session: session,
                        device: device,
                        output: self.videoOutput,
                        force: false
                    )
                }
            } else {
                setState(running: false, status: "Failed to start camera session")
            }
        } catch {
            session.commitConfiguration()
            setState(running: false, status: "Camera error: \(error.localizedDescription)")
        }
    }

    private func teardownSessionOnSessionQueue(status: String) {
        removeObservers()
        if let output = videoOutput {
            output.setSampleBufferDelegate(nil, queue: nil)
        }
        if let session = captureSession {
            if session.isRunning {
                session.stopRunning()
            }
        }
        sessionGeneration &+= 1
        healthyStreamStartTime = 0
        captureSession = nil
        activeDevice = nil
        activeInput = nil
        videoOutput = nil

        stateLock.lock()
        _isRunning = false
        _statusText = status
        _latestPixelBuffer = nil
        _latestImage = nil
        _latestImageSequence = 0
        stateLock.unlock()
    }

    /// Pure, unit-testable camera resolver (FIX-01):
    /// - When `preferredUniqueID` is explicitly configured, matches ONLY that exact device (returns `nil` if unplugged).
    /// - Only chooses a default camera on first-run setup (`preferredUniqueID == nil` or empty).
    public static func selectCamera(
        from cameras: [DiscoveredCameraDevice],
        preferredUniqueID: String?,
        systemDefaultID: String? = nil
    ) -> DiscoveredCameraDevice? {
        if let preferred = preferredUniqueID?.trimmingCharacters(in: .whitespacesAndNewlines), !preferred.isEmpty {
            return cameras.first(where: { $0.uniqueID == preferred })
        }
        let sorted = sortDiscoveredCameras(cameras, systemDefaultID: systemDefaultID)
        return sorted.first(where: { !$0.isVirtual }) ?? sorted.first
    }

    private func resolveCameraDevice(preferredUniqueID: String?) -> AVCaptureDevice? {
        if let preferred = preferredUniqueID?.trimmingCharacters(in: .whitespacesAndNewlines), !preferred.isEmpty {
            // Explicit device configured: never silently substitute an unrelated camera if unplugged.
            return AVCaptureDevice(uniqueID: preferred)
        }
        let discovered = Self.discoverCameras()
        let defaultID = AVCaptureDevice.default(for: .video)?.uniqueID
        if let chosen = Self.selectCamera(from: discovered, preferredUniqueID: nil, systemDefaultID: defaultID),
           let dev = AVCaptureDevice(uniqueID: chosen.uniqueID) {
            return dev
        }
        return AVCaptureDevice.default(for: .video)
    }

    /// Eliminates `VTPixelTransferSession` conversion inside `CMIOBaseUnits`:
    /// When the camera's active format is already an uncompressed native YUV/BGRA format,
    /// `videoSettings = nil` delivers raw hardware IOSurfaces straight to our Metal uber-shader with 0 copy.
    /// For compressed USB formats (e.g., MJPEG), requests 12-bit biplanar `420v` NV12.
    private func configureOptimalPixelFormat(for output: AVCaptureVideoDataOutput, matching device: AVCaptureDevice) {
        let activeSubType = CMFormatDescriptionGetMediaSubType(device.activeFormat.formatDescription)
        let directMetalNativeFormats: Set<FourCharCode> = [
            kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
            kCVPixelFormatType_422YpCbCr8,
            kCVPixelFormatType_422YpCbCr8_yuvs,
            kCVPixelFormatType_32BGRA
        ]

        // 1. Native uncompressed format -> videoSettings = nil bypasses CMIOBaseUnits pixel transfer completely!
        if directMetalNativeFormats.contains(activeSubType) {
            output.videoSettings = nil
            return
        }

        // 2. Compressed camera stream (e.g. MJPEG) -> decode directly to 12-bit biplanar YUV 420v
        let supported = Set(output.availableVideoPixelFormatTypes)
        let preferredFallbacks: [FourCharCode] = [
            kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
            kCVPixelFormatType_422YpCbCr8,
            kCVPixelFormatType_32BGRA
        ]
        for preferred in preferredFallbacks where supported.contains(preferred) {
            output.videoSettings = [
                kCVPixelBufferPixelFormatTypeKey as String: Int(preferred)
            ]
            return
        }

        output.videoSettings = nil
    }

    /// Pure value representation of an `AVCaptureDevice.Format` candidate for deterministic ranking & testing.
    public struct FormatRankingCandidate: Equatable, Sendable {
        public let width: Int32
        public let height: Int32
        public let targetFPS: Double
        public let isStandardFormat: Bool

        public init(width: Int32, height: Int32, targetFPS: Double, isStandardFormat: Bool = true) {
            self.width = width
            self.height = height
            self.targetFPS = targetFPS
            self.isStandardFormat = isStandardFormat
        }
    }

    /// Minimum frame-rate floor permitted when `lowLightBoost` extends auto-exposure duration.
    /// Keeps 60 fps webcams >= 30 fps and 30 fps webcams >= 24 fps so indoor lighting never halves
    /// a 30 fps camera down to a choppy 15 fps.
    public static func lowLightFloorFPS(forTargetFPS targetFPS: Double) -> Double {
        if targetFPS >= 55.0 { return 30.0 }
        if targetFPS >= 29.0 { return 24.0 }
        return 15.0
    }

    /// Ranks video format candidates by effective usable pixel area matching the canvas aspect ratio
    /// (`maxWidth × maxHeight`), preventing square Center Stage sensor formats (e.g. `1552×1552`)
    /// from outranking native 16:9 formats (`1920×1080`) on widescreen canvases.
    public static func selectBestFormatIndex(
        from candidates: [FormatRankingCandidate],
        maxWidth: Int32,
        maxHeight: Int32,
        maxFPS: Double
    ) -> Int? {
        let targetAspect = Double(max(1, maxWidth)) / Double(max(1, maxHeight))

        struct Scored {
            let index: Int
            let cappedFPS: Double
            let meets30FPS: Bool
            let usablePixels: Int64
            let aspectDelta: Double
            let isStandardFormat: Bool
        }

        var capped: [Scored] = []
        var fallback: [Scored] = []

        for (idx, c) in candidates.enumerated() {
            guard c.width > 0, c.height > 0, c.width <= 3840, c.height <= 2160 else { continue }
            let cappedFPS = min(c.targetFPS, maxFPS)
            let fmtW = Double(c.width)
            let fmtH = Double(c.height)
            let fmtAspect = fmtW / max(1.0, fmtH)
            let usableW = (fmtAspect > targetAspect) ? (fmtH * targetAspect) : fmtW
            let usableH = (fmtAspect > targetAspect) ? fmtH : (fmtW / targetAspect)
            let usablePixels = Int64((usableW * usableH).rounded())

            let scored = Scored(
                index: idx,
                cappedFPS: cappedFPS,
                meets30FPS: cappedFPS >= 29.0,
                usablePixels: usablePixels,
                aspectDelta: abs(fmtAspect - targetAspect),
                isStandardFormat: c.isStandardFormat
            )
            if c.width <= maxWidth && c.height <= maxHeight {
                capped.append(scored)
            } else {
                fallback.append(scored)
            }
        }

        let usingFallback = capped.isEmpty
        let pool = usingFallback ? fallback : capped
        return pool.max { lhs, rhs in
            if lhs.meets30FPS != rhs.meets30FPS {
                return !lhs.meets30FPS && rhs.meets30FPS
            }
            if lhs.usablePixels != rhs.usablePixels {
                return usingFallback ? (lhs.usablePixels > rhs.usablePixels) : (lhs.usablePixels < rhs.usablePixels)
            }
            if abs(lhs.aspectDelta - rhs.aspectDelta) > 0.02 {
                return lhs.aspectDelta > rhs.aspectDelta
            }
            if abs(lhs.cappedFPS - rhs.cappedFPS) > 0.5 {
                return lhs.cappedFPS < rhs.cappedFPS
            }
            if lhs.isStandardFormat != rhs.isStandardFormat {
                return !lhs.isStandardFormat && rhs.isStandardFormat
            }
            return false
        }?.index
    }

    private struct FormatCandidate {
        let format: AVCaptureDevice.Format
        let width: Int32
        let height: Int32
        let targetFPS: Double
        let bestRange: AVFrameRateRange
        let isStandardFormat: Bool
    }

    private func selectBestFormatCandidate(
        for device: AVCaptureDevice,
        maxWidth: Int32,
        maxHeight: Int32,
        maxFPS: Double
    ) -> FormatCandidate? {
        let preferredSubTypes: Set<FourCharCode> = [
            kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
            kCVPixelFormatType_422YpCbCr8,
            kCVPixelFormatType_422YpCbCr8_yuvs,
            kCVPixelFormatType_32BGRA
        ]

        var rawCandidates: [FormatCandidate] = []
        var rankingDescriptors: [FormatRankingCandidate] = []

        for format in device.formats {
            let desc = format.formatDescription
            guard CMFormatDescriptionGetMediaType(desc) == kCMMediaType_Video else { continue }
            let dims = CMVideoFormatDescriptionGetDimensions(desc)
            guard dims.width > 0, dims.height > 0 else { continue }
            guard dims.width <= 3840, dims.height <= 2160 else { continue }

            guard let bestRange = format.videoSupportedFrameRateRanges.max(by: { lhs, rhs in
                min(lhs.maxFrameRate, maxFPS) < min(rhs.maxFrameRate, maxFPS)
            }) else {
                continue
            }

            let cappedFPS = min(bestRange.maxFrameRate, maxFPS)
            let subType = CMFormatDescriptionGetMediaSubType(desc)
            let isStandard = preferredSubTypes.contains(subType)
            rawCandidates.append(
                FormatCandidate(
                    format: format,
                    width: dims.width,
                    height: dims.height,
                    targetFPS: cappedFPS,
                    bestRange: bestRange,
                    isStandardFormat: isStandard
                )
            )
            rankingDescriptors.append(
                FormatRankingCandidate(
                    width: dims.width,
                    height: dims.height,
                    targetFPS: cappedFPS,
                    isStandardFormat: isStandard
                )
            )
        }

        guard let bestIdx = Self.selectBestFormatIndex(
            from: rankingDescriptors,
            maxWidth: maxWidth,
            maxHeight: maxHeight,
            maxFPS: maxFPS
        ) else {
            return nil
        }
        return rawCandidates[bestIdx]
    }

    /// Selects the highest-resolution format up to `maxWidth × maxHeight @ maxFPS`, favoring >= 30fps
    /// and zero-copy native formats. Falls back gracefully if the camera only exposes formats above the cap.
    @discardableResult
    private func configureBestFormat(
        for device: AVCaptureDevice,
        maxWidth: Int32,
        maxHeight: Int32,
        maxFPS: Double
    ) -> String {
        guard let chosen = selectBestFormatCandidate(
            for: device,
            maxWidth: maxWidth,
            maxHeight: maxHeight,
            maxFPS: maxFPS
        ) else {
            let dims = CMVideoFormatDescriptionGetDimensions(device.activeFormat.formatDescription)
            return "\(dims.width)×\(dims.height)"
        }

        do {
            try device.lockForConfiguration()
            defer { device.unlockForConfiguration() }

            if device.activeFormat != chosen.format {
                device.activeFormat = chosen.format
            }
            let fpsScale = CMTimeScale(max(1, Int32(round(chosen.targetFPS))))
            let targetDuration = clampDuration(CMTime(value: 1, timescale: fpsScale), to: chosen.bestRange)
            device.activeVideoMinFrameDuration = targetDuration
            device.activeVideoMaxFrameDuration = targetDuration
        } catch {
            // Keep device default format if lock fails.
        }

        let finalDims = CMVideoFormatDescriptionGetDimensions(device.activeFormat.formatDescription)
        return "\(finalDims.width)×\(finalDims.height) @ \(Int(round(chosen.targetFPS)))fps"
    }

    private func clampDuration(_ duration: CMTime, to range: AVFrameRateRange) -> CMTime {
        if CMTimeCompare(duration, range.minFrameDuration) < 0 {
            return range.minFrameDuration
        }
        if CMTimeCompare(duration, range.maxFrameDuration) > 0 {
            return range.maxFrameDuration
        }
        return duration
    }

    private func installObservers(for session: AVCaptureSession, device: AVCaptureDevice) {
        removeObservers()
        let center = NotificationCenter.default

        let errorObs = center.addObserver(
            forName: .AVCaptureSessionRuntimeError,
            object: session,
            queue: nil
        ) { [weak self] notification in
            guard let self else { return }
            let err = notification.userInfo?[AVCaptureSessionErrorKey] as? NSError
            self.sessionQueue.async { [weak self] in
                guard let self, self.desiredRunning else { return }
                guard !self.isReconnectPending else { return }
                guard self.consecutiveReconnectAttempts < Self.maxReconnectAttempts else {
                    self.setState(running: false, status: "Camera runtime error: \(err?.localizedDescription ?? "Unknown") (stopped retrying)")
                    return
                }
                let scheduledGeneration = self.sessionGeneration
                self.isReconnectPending = true
                self.consecutiveReconnectAttempts += 1
                let delaySeconds = min(16.0, pow(2.0, Double(self.consecutiveReconnectAttempts - 1)))
                self.setState(
                    running: false,
                    status: "Camera runtime error: \(err?.localizedDescription ?? "Unknown") — retrying in \(Int(delaySeconds))s…"
                )
                self.sessionQueue.asyncAfter(deadline: .now() + delaySeconds) { [weak self] in
                    guard let self else { return }
                    self.isReconnectPending = false
                    guard self.desiredRunning, self.sessionGeneration == scheduledGeneration else { return }
                    self.teardownSessionOnSessionQueue(status: "Reconnecting camera…")
                    self.startIfAuthorizedOnSessionQueue()
                }
            }
        }

        let disconnectObs = center.addObserver(
            forName: .AVCaptureDeviceWasDisconnected,
            object: device,
            queue: nil
        ) { [weak self] _ in
            guard let self else { return }
            self.sessionQueue.async {
                let disconnectedName = device.localizedName
                self.teardownSessionOnSessionQueue(status: "Camera disconnected — \(disconnectedName)")
                let (cfg, callback) = self.stateLock.withLock { () -> (VideoSourceConfig, ((SourceTargetLossInfo) -> Void)?) in
                    self._isTargetMissing = true
                    return (self._config, self._onTargetLost)
                }
                if let callback {
                    let remaining = Self.discoverCameras().filter { !$0.isVirtual }
                    let candidates = remaining.map { cam in
                        SourceReplacementCandidate(
                            id: "cam-\(cam.uniqueID)",
                            label: cam.name,
                            subtitle: cam.isExternal ? "External Camera" : "Built-in Camera",
                            cameraUniqueID: cam.uniqueID
                        )
                    }
                    callback(SourceTargetLossInfo(
                        sourceID: self.sourceID,
                        sourceName: cfg.name,
                        kind: .webcam,
                        missingTargetLabel: disconnectedName,
                        candidates: candidates
                    ))
                }
            }
        }

        let wakeObs = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            guard let self else { return }
            let seqAtWake = self.latestFrameSequence
            // Give USB webcams a moment to re-enumerate after sleep; restart cleanly if stalled.
            self.sessionQueue.asyncAfter(deadline: .now() + 2.0) { [weak self] in
                guard let self, self.desiredRunning else { return }
                let sessionStopped = !(self.captureSession?.isRunning ?? false)
                let frameStalled = (self.latestFrameSequence == seqAtWake)
                if sessionStopped || frameStalled {
                    self.teardownSessionOnSessionQueue(status: "Recovering camera after sleep…")
                    self.startIfAuthorizedOnSessionQueue()
                }
            }
        }

        observers = [errorObs, disconnectObs]
        workspaceObservers = [wakeObs]
    }

    private func removeObservers() {
        let center = NotificationCenter.default
        for observer in observers {
            center.removeObserver(observer)
        }
        observers.removeAll()
        let wsCenter = NSWorkspace.shared.notificationCenter
        for observer in workspaceObservers {
            wsCenter.removeObserver(observer)
        }
        workspaceObservers.removeAll()
    }

    private func setState(running: Bool, status: String) {
        stateLock.lock()
        _isRunning = running
        _statusText = status
        stateLock.unlock()
    }

    // MARK: - AVCaptureVideoDataOutputSampleBufferDelegate

    public func captureOutput(
        _ output: AVCaptureOutput,
        didOutput sampleBuffer: CMSampleBuffer,
        from connection: AVCaptureConnection
    ) {
        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }

        stateLock.lock()
        _latestPixelBuffer = pixelBuffer
        _latestImage = nil
        _frameSequence &+= 1
        let callback = _onNewFrame
        let isFirstFrameAfterRecovery = (_frameSequence == 1)
        stateLock.unlock()

        if isFirstFrameAfterRecovery || consecutiveReconnectAttempts > 0 {
            let now = CFAbsoluteTimeGetCurrent()
            sessionQueue.async { [weak self] in
                guard let self else { return }
                if self.healthyStreamStartTime <= 0 {
                    self.healthyStreamStartTime = now
                } else if (now - self.healthyStreamStartTime) >= Self.healthyResetSeconds {
                    self.consecutiveReconnectAttempts = 0
                }
            }
        }

        callback?()
    }
}
