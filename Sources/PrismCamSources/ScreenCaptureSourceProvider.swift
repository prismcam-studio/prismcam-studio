import Foundation
import AppKit
import CoreGraphics
import CoreImage
import CoreMedia
import CoreVideo
import ScreenCaptureKit
import PrismCamCore

public final class ScreenCaptureSourceProvider: NSObject, VideoFrameProvider, SCStreamOutput, SCStreamDelegate {
    public let sourceID: UUID

    private let stateLock = NSLock()
    private var _config: VideoSourceConfig
    private var _isRunning: Bool = false
    private var _statusText: String = "Idle"
    private var _latestPixelBuffer: CVPixelBuffer?
    private var _latestImage: CIImage?
    private var _latestImageSequence: UInt64 = 0
    private var _frameSequence: UInt64 = 0
    private var _onAudioSampleBuffer: ((CMSampleBuffer) -> Void)?
    private var _onNewFrame: (() -> Void)?
    private var _onTargetLost: ((SourceTargetLossInfo) -> Void)?
    private var _desiredRunning: Bool = false
    private var _generation: UInt64 = 0
    private var _isTargetMissing: Bool = false
    private var _targetCaptureFPS: Int = 60

    private let videoQueue = DispatchQueue(
        label: "com.prismcam.sources.screencapture.video",
        qos: .userInteractive,
        autoreleaseFrequency: .workItem
    )
    private let audioQueue = DispatchQueue(label: "com.prismcam.sources.screencapture.audio", qos: .userInitiated)
    private let controlQueue = DispatchQueue(label: "com.prismcam.sources.screencapture.control", qos: .userInitiated)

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

    public func setTargetCaptureFPS(_ fps: Int) {
        let clamped = max(15, min(60, fps))
        let changed: Bool = {
            stateLock.lock()
            defer { stateLock.unlock() }
            guard _targetCaptureFPS != clamped else { return false }
            _targetCaptureFPS = clamped
            return _desiredRunning
        }()
        guard changed else { return }
        controlQueue.async { [weak self] in
            guard let self, let stream = self.activeStream else { return }
            let cfg = self.config
            let updated = self.buildStreamConfiguration(
                for: cfg,
                targetSizePoints: self.activeTargetSizePoints,
                pointScale: self.activePointScale
            )
            Task {
                try? await stream.updateConfiguration(updated)
            }
        }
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

    private var activeStream: SCStream?
    private var _activeStreamRef: SCStream? // guarded by stateLock for stale-delegate validation (FIX-01)
    private var activeFilter: SCContentFilter?
    private var activeTargetSizePoints: CGSize = CGSize(width: 1920, height: 1080)
    private var activePointScale: CGFloat = 2.0
    private var activeTask: Task<Void, Never>?

    public var onAudioSampleBuffer: ((CMSampleBuffer) -> Void)? {
        get {
            stateLock.lock()
            defer { stateLock.unlock() }
            return _onAudioSampleBuffer
        }
        set {
            stateLock.lock()
            _onAudioSampleBuffer = newValue
            stateLock.unlock()
        }
    }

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
        super.init()
    }

    deinit {
        activeTask?.cancel()
        if let stream = activeStream {
            Task {
                try? await stream.stopCapture()
            }
        }
    }

    // MARK: - Discovery

    /// Probes macOS ScreenCaptureKit directly to register the app in Screen & System Audio Recording
    /// (preferred over legacy `CGRequestScreenCaptureAccess` on macOS Sequoia/Tahoe) and returns
    /// whether shareable content is currently accessible.
    public static func requestScreenCapturePermission() async -> Bool {
        do {
            let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
            if !content.displays.isEmpty || !content.windows.isEmpty {
                return true
            }
        } catch {
            // Fall through to legacy CoreGraphics registration request so macOS lists the bundle
        }
        return CGRequestScreenCaptureAccess()
    }

    public static func discoverDisplaysAndWindows(allowPermissionProbe: Bool = false) async -> ([DiscoveredDisplay], [DiscoveredWindow]) {
        if !allowPermissionProbe && !CGPreflightScreenCaptureAccess() {
            // On silent background refreshes, respect preflight so launching the app never pops
            // an unexpected Screen Recording prompt before the user adds a screen/window source.
            // When `allowPermissionProbe` is true (user clicked Re-check/Refresh/Open Settings or
            // added a screen source), bypass the per-process cached preflight and query
            // `SCShareableContent` directly so newly granted permissions are detected immediately.
            return ([], [])
        }

        do {
            let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
            let screenNames: [UInt32: String] = await MainActor.run {
                var map: [UInt32: String] = [:]
                for screen in NSScreen.screens {
                    if let num = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber {
                        map[num.uint32Value] = screen.localizedName
                    }
                }
                return map
            }

            let mainDisplayID = CGMainDisplayID()
            let displays: [DiscoveredDisplay] = content.displays.enumerated().map { idx, display in
                let baseName = screenNames[display.displayID] ?? "Display \(idx + 1)"
                let suffix = display.displayID == mainDisplayID ? " (Main)" : ""
                return DiscoveredDisplay(
                    displayID: display.displayID,
                    name: "\(baseName)\(suffix)",
                    width: display.width,
                    height: display.height
                )
            }.sorted { lhs, rhs in
                if lhs.displayID == mainDisplayID { return true }
                if rhs.displayID == mainDisplayID { return false }
                return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
            }

            let ownPID = ProcessInfo.processInfo.processIdentifier
            let windows: [DiscoveredWindow] = content.windows.compactMap { window in
                guard window.windowLayer == 0 else { return nil }
                guard window.frame.width >= 64, window.frame.height >= 64 else { return nil }
                if let app = window.owningApplication, app.processID == ownPID {
                    return nil
                }
                let appName = window.owningApplication?.applicationName ?? "Application"
                let bundleID = window.owningApplication?.bundleIdentifier
                let rawTitle = (window.title ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                let title = rawTitle.isEmpty ? appName : rawTitle
                return DiscoveredWindow(
                    windowID: window.windowID,
                    title: title,
                    appName: appName,
                    ownerBundleID: bundleID,
                    width: Int(window.frame.width),
                    height: Int(window.frame.height)
                )
            }.sorted { lhs, rhs in
                if lhs.appName != rhs.appName {
                    return lhs.appName.localizedCaseInsensitiveCompare(rhs.appName) == .orderedAscending
                }
                return lhs.title.localizedCaseInsensitiveCompare(rhs.title) == .orderedAscending
            }

            return (displays, windows)
        } catch {
            return ([], [])
        }
    }

    // MARK: - VideoFrameProvider

    public func start() {
        controlQueue.async { [weak self] in
            guard let self else { return }
            self.stateLock.lock()
            self._desiredRunning = true
            self._generation &+= 1
            let generation = self._generation
            let currentConfig = self._config
            self._statusText = "Starting capture..."
            self.stateLock.unlock()

            self.activeTask?.cancel()
            self.activeTask = Task { [weak self] in
                await self?.startStreamAsync(config: currentConfig, generation: generation)
            }
        }
    }

    public func stop() {
        controlQueue.async { [weak self] in
            guard let self else { return }
            self.stateLock.lock()
            self._desiredRunning = false
            self._generation &+= 1
            self._isRunning = false
            self._statusText = "Stopped"
            self._latestPixelBuffer = nil
            self._latestImage = nil
            self._latestImageSequence = 0
            self.stateLock.unlock()

            self.activeTask?.cancel()
            self.activeTask = nil

            let streamToStop = self.activeStream
            self.activeStream = nil
            self.activeFilter = nil

            if let streamToStop {
                Task {
                    try? await streamToStop.stopCapture()
                }
            }
        }
    }

    public func updateConfig(_ newConfig: VideoSourceConfig) {
        let oldConfig: VideoSourceConfig
        let shouldRun: Bool

        stateLock.lock()
        oldConfig = _config
        _config = newConfig
        shouldRun = _desiredRunning
        stateLock.unlock()

        guard shouldRun else { return }

        let targetChanged =
            oldConfig.kind != newConfig.kind ||
            oldConfig.displayID != newConfig.displayID ||
            oldConfig.windowID != newConfig.windowID ||
            oldConfig.windowTitle != newConfig.windowTitle ||
            oldConfig.windowOwnerBundleID != newConfig.windowOwnerBundleID ||
            oldConfig.excludeOwnWindows != newConfig.excludeOwnWindows ||
            oldConfig.captureSystemAudio != newConfig.captureSystemAudio

        let streamPropsChanged =
            oldConfig.showCursor != newConfig.showCursor ||
            oldConfig.screenCropRect != newConfig.screenCropRect ||
            oldConfig.autoFit1080p != newConfig.autoFit1080p

        if targetChanged {
            start()
        } else if streamPropsChanged {
            controlQueue.async { [weak self] in
                guard let self, let stream = self.activeStream else { return }
                let updated = self.buildStreamConfiguration(
                    for: newConfig,
                    targetSizePoints: self.activeTargetSizePoints,
                    pointScale: self.activePointScale
                )
                Task {
                    try? await stream.updateConfiguration(updated)
                }
            }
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
        guard let pb = _latestPixelBuffer else {
            stateLock.unlock()
            return nil
        }
        stateLock.unlock()

        let img = CIImage(cvPixelBuffer: pb)
        stateLock.lock()
        if _frameSequence == seq {
            _latestImage = img
            _latestImageSequence = seq
        }
        stateLock.unlock()
        return img
    }

    // MARK: - Stream Startup

    private func startStreamAsync(config: VideoSourceConfig, generation: UInt64) async {
        // Stop any existing stream first
        let previousStream: SCStream? = controlQueue.sync {
            let s = self.activeStream
            self.activeStream = nil
            self.activeFilter = nil
            return s
        }
        if let previousStream {
            try? await previousStream.stopCapture()
        }

        guard isGenerationCurrent(generation) else { return }

        do {
            let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
            guard isGenerationCurrent(generation) else { return }

            let ownPID = ProcessInfo.processInfo.processIdentifier
            let ownWindows: [SCWindow] = config.excludeOwnWindows
                ? content.windows.filter { $0.owningApplication?.processID == ownPID }
                : []

            let filter: SCContentFilter
            let targetSizePoints: CGSize
            let targetLabel: String

            switch config.kind {
            case .appWindow:
                let resolvedWindow = resolveWindow(from: content.windows, config: config)
                guard let window = resolvedWindow else {
                    let missingName = config.windowTitle?.trimmingCharacters(in: .whitespacesAndNewlines)
                    let label = (missingName?.isEmpty == false) ? missingName! : config.name
                    let candidates = Self.suggestWindowReplacements(
                        from: content.windows.compactMap { w -> DiscoveredWindow? in
                            guard w.windowLayer == 0, w.frame.width >= 64, w.frame.height >= 64,
                                  w.owningApplication?.processID != ownPID else { return nil }
                            let app = w.owningApplication?.applicationName ?? "Application"
                            let t = (w.title ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                            return DiscoveredWindow(
                                windowID: w.windowID,
                                title: t.isEmpty ? app : t,
                                appName: app,
                                ownerBundleID: w.owningApplication?.bundleIdentifier,
                                width: Int(w.frame.width),
                                height: Int(w.frame.height)
                            )
                        },
                        missingTitle: config.windowTitle,
                        missingOwnerBundleID: config.windowOwnerBundleID
                    )
                    markTargetLost(
                        status: "Window unavailable (\(label)) — off air",
                        missingLabel: label,
                        candidates: candidates,
                        config: config,
                        generation: generation
                    )
                    return
                }
                filter = SCContentFilter(desktopIndependentWindow: window)
                targetSizePoints = CGSize(
                    width: max(64, window.frame.width),
                    height: max(64, window.frame.height)
                )
                let appName = window.owningApplication?.applicationName ?? "Window"
                let title = (window.title ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                targetLabel = title.isEmpty ? appName : "\(appName) — \(title)"

            case .screenDisplay, .screenRegion:
                let resolvedDisplay = resolveDisplay(from: content.displays, preferredID: config.displayID)
                guard let display = resolvedDisplay else {
                    let label = config.displayID.map { "Display \($0)" } ?? config.name
                    let candidates = Self.suggestDisplayReplacements(
                        from: content.displays.enumerated().map { idx, d in
                            DiscoveredDisplay(displayID: d.displayID, name: "Display \(idx + 1) (\(d.width)×\(d.height))", width: d.width, height: d.height)
                        }
                    )
                    markTargetLost(
                        status: "Display disconnected (\(label)) — off air",
                        missingLabel: label,
                        candidates: candidates,
                        config: config,
                        generation: generation
                    )
                    return
                }
                filter = SCContentFilter(display: display, excludingWindows: ownWindows)
                targetSizePoints = CGSize(
                    width: max(64, CGFloat(display.width)),
                    height: max(64, CGFloat(display.height))
                )
                targetLabel = config.kind == .screenRegion
                    ? "Region (\(display.width)×\(display.height))"
                    : "Display \(display.displayID) (\(display.width)×\(display.height))"

            default:
                guard let display = resolveDisplay(from: content.displays, preferredID: config.displayID) else {
                    markTargetLost(
                        status: "No display available",
                        missingLabel: config.name,
                        candidates: [],
                        config: config,
                        generation: generation
                    )
                    return
                }
                filter = SCContentFilter(display: display, excludingWindows: ownWindows)
                targetSizePoints = CGSize(width: CGFloat(display.width), height: CGFloat(display.height))
                targetLabel = "Display \(display.displayID)"
            }

            let scale = max(1.0, CGFloat(filter.pointPixelScale))
            let streamConfig = buildStreamConfiguration(
                for: config,
                targetSizePoints: targetSizePoints,
                pointScale: scale
            )

            let stream = SCStream(filter: filter, configuration: streamConfig, delegate: self)
            try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: videoQueue)
            if config.captureSystemAudio {
                try stream.addStreamOutput(self, type: .audio, sampleHandlerQueue: audioQueue)
            }

            try await stream.startCapture()

            guard isGenerationCurrent(generation) else {
                try? await stream.stopCapture()
                return
            }

            controlQueue.sync {
                self.activeStream = stream
                self.activeFilter = filter
                self.activeTargetSizePoints = targetSizePoints
                self.activePointScale = scale
            }
            stateLock.withLock {
                _activeStreamRef = stream
            }

            // Re-apply latest config if user dragged Screen Region overlay while SCStream was starting up
            let latestConfig = self.config
            if latestConfig.screenCropRect != config.screenCropRect || latestConfig.showCursor != config.showCursor {
                let refreshed = buildStreamConfiguration(
                    for: latestConfig,
                    targetSizePoints: targetSizePoints,
                    pointScale: scale
                )
                try? await stream.updateConfiguration(refreshed)
            }

            let audioTag = config.captureSystemAudio ? " + Audio" : ""
            setState(running: true, status: "Capturing \(targetLabel)\(audioTag)", generation: generation)
        } catch {
            guard isGenerationCurrent(generation) else { return }
            let message = permissionFriendlyErrorMessage(error)
            setState(running: false, status: message, generation: generation)
        }
    }

    // MARK: - Strict Target Resolution (FIX-01: Never Substitute a Missing Source)

    /// Pure, unit-testable display resolver:
    /// - When `preferredID` is explicitly configured, matches ONLY that exact `displayID` (returns `nil` if disconnected).
    /// - Only falls back to main/first display during first-run setup when `preferredID == nil`.
    public static func selectDisplay(
        from displays: [DiscoveredDisplay],
        preferredID: UInt32?,
        mainDisplayID: UInt32 = CGMainDisplayID()
    ) -> DiscoveredDisplay? {
        if let preferredID {
            return displays.first(where: { $0.displayID == preferredID })
        }
        if let main = displays.first(where: { $0.displayID == mainDisplayID }) {
            return main
        }
        return displays.first
    }

    /// Pure, unit-testable window resolver:
    /// - Requires an explicit target (`windowID != nil`) AND a verified owning app bundle ID (`ownerBundleID`)
    ///   so macOS reusing a closed `CGWindowID` for another app — or a legacy project lacking a saved owner —
    ///   fails closed and asks for user confirmation instead of putting an unverified window on air (`FIX-01`).
    /// - Preserves legitimate live title changes when both `windowID` and `ownerBundleID` match.
    /// - NEVER falls back to substring title matches across apps or to arbitrary desktop windows.
    public static func selectWindow(
        from windows: [DiscoveredWindow],
        windowID: UInt32?,
        ownerBundleID: String?
    ) -> DiscoveredWindow? {
        guard let windowID else { return nil }
        guard let expectedBundle = ownerBundleID?.trimmingCharacters(in: .whitespacesAndNewlines),
              !expectedBundle.isEmpty else {
            // Fail closed (FIX-01): legacy or imported window selections lacking a saved owning app bundle ID
            // require explicit user confirmation rather than risking a reused CGWindowID exposing another app.
            return nil
        }
        guard let match = windows.first(where: { $0.windowID == windowID }) else {
            return nil
        }
        guard let actualBundle = match.ownerBundleID?.trimmingCharacters(in: .whitespacesAndNewlines),
              !actualBundle.isEmpty,
              actualBundle == expectedBundle else {
            return nil
        }
        return match
    }

    /// Builds private replacement candidates for user confirmation without putting any candidate on air.
    public static func suggestWindowReplacements(
        from windows: [DiscoveredWindow],
        missingTitle: String?,
        missingOwnerBundleID: String?
    ) -> [SourceReplacementCandidate] {
        let normalizedTitle = (missingTitle ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedBundle = (missingOwnerBundleID ?? "").trimmingCharacters(in: .whitespacesAndNewlines)

        let ranked = windows.sorted { lhs, rhs in
            let lBundleMatch = !normalizedBundle.isEmpty && lhs.ownerBundleID == normalizedBundle
            let rBundleMatch = !normalizedBundle.isEmpty && rhs.ownerBundleID == normalizedBundle
            if lBundleMatch != rBundleMatch { return lBundleMatch }

            let lTitleMatch = !normalizedTitle.isEmpty && lhs.title.localizedCaseInsensitiveContains(normalizedTitle)
            let rTitleMatch = !normalizedTitle.isEmpty && rhs.title.localizedCaseInsensitiveContains(normalizedTitle)
            if lTitleMatch != rTitleMatch { return lTitleMatch }

            return lhs.appName.localizedCaseInsensitiveCompare(rhs.appName) == .orderedAscending
        }

        return ranked.prefix(5).map { w in
            SourceReplacementCandidate(
                id: "win-\(w.windowID)",
                label: w.title,
                subtitle: "\(w.appName) · \(w.width)×\(w.height)",
                windowID: w.windowID,
                ownerBundleID: w.ownerBundleID,
                ownerAppName: w.appName,
                windowTitle: w.title
            )
        }
    }

    public static func suggestDisplayReplacements(from displays: [DiscoveredDisplay]) -> [SourceReplacementCandidate] {
        displays.map { d in
            SourceReplacementCandidate(
                id: "disp-\(d.displayID)",
                label: d.name,
                subtitle: "\(d.width)×\(d.height)",
                displayID: d.displayID
            )
        }
    }

    private func resolveDisplay(from displays: [SCDisplay], preferredID: UInt32?) -> SCDisplay? {
        let descriptors = displays.map {
            DiscoveredDisplay(displayID: $0.displayID, name: "Display \($0.displayID)", width: $0.width, height: $0.height)
        }
        guard let selected = Self.selectDisplay(from: descriptors, preferredID: preferredID) else {
            return nil
        }
        return displays.first(where: { $0.displayID == selected.displayID })
    }

    private func resolveWindow(from windows: [SCWindow], config: VideoSourceConfig) -> SCWindow? {
        let ownPID = ProcessInfo.processInfo.processIdentifier
        let descriptors: [DiscoveredWindow] = windows.compactMap { w in
            guard w.windowLayer == 0, w.frame.width >= 64, w.frame.height >= 64,
                  w.owningApplication?.processID != ownPID else { return nil }
            let app = w.owningApplication?.applicationName ?? "Application"
            let t = (w.title ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            return DiscoveredWindow(
                windowID: w.windowID,
                title: t.isEmpty ? app : t,
                appName: app,
                ownerBundleID: w.owningApplication?.bundleIdentifier,
                width: Int(w.frame.width),
                height: Int(w.frame.height)
            )
        }
        guard let selected = Self.selectWindow(
            from: descriptors,
            windowID: config.windowID,
            ownerBundleID: config.windowOwnerBundleID
        ) else {
            return nil
        }
        return windows.first(where: { $0.windowID == selected.windowID })
    }

    private func markTargetLost(
        status: String,
        missingLabel: String,
        candidates: [SourceReplacementCandidate],
        config: VideoSourceConfig,
        generation: UInt64
    ) {
        let callback: ((SourceTargetLossInfo) -> Void)?
        stateLock.lock()
        if _generation == generation {
            _isRunning = false
            _isTargetMissing = true
            _statusText = status
            _latestPixelBuffer = nil
            _latestImage = nil
            _latestImageSequence = 0
            callback = _onTargetLost
        } else {
            callback = nil
        }
        stateLock.unlock()

        if let callback {
            callback(SourceTargetLossInfo(
                sourceID: sourceID,
                sourceName: config.name,
                kind: config.kind,
                missingTargetLabel: missingLabel,
                candidates: candidates
            ))
        }
    }

    /// Computes even-pixel ScreenCaptureKit capture dimensions preserving the exact aspect ratio.
    /// When `autoFit1080p` is enabled (default), desktops/windows larger than 1080p (e.g. 4K, 5K, 6K,
    /// Retina MacBook Pro, or ultrawide displays) are automatically scaled down proportionally to fit
    /// cleanly inside `1920×1080` so presentations stay crisp without wasting GPU/memory bandwidth.
    public static func resolvedCaptureDimensions(
        pointsSize: CGSize,
        pointScale: CGFloat,
        autoFit1080p: Bool
    ) -> (width: Int, height: Int) {
        var pixelWidth = max(64.0, pointsSize.width * max(1.0, pointScale))
        var pixelHeight = max(64.0, pointsSize.height * max(1.0, pointScale))
        let maxW: CGFloat = autoFit1080p ? 1920 : 3840
        let maxH: CGFloat = autoFit1080p ? 1080 : 2160

        if pixelWidth > maxW || pixelHeight > maxH {
            let ratio = min(maxW / max(1, pixelWidth), maxH / max(1, pixelHeight))
            pixelWidth *= ratio
            pixelHeight *= ratio
        }

        let evenW = max(64, Int(pixelWidth.rounded()) & ~1)
        let evenH = max(64, Int(pixelHeight.rounded()) & ~1)
        return (evenW, evenH)
    }

    private func buildStreamConfiguration(
        for config: VideoSourceConfig,
        targetSizePoints: CGSize,
        pointScale: CGFloat
    ) -> SCStreamConfiguration {
        let streamConfig = SCStreamConfiguration()
        streamConfig.pixelFormat = kCVPixelFormatType_32BGRA
        streamConfig.showsCursor = config.showCursor
        streamConfig.capturesAudio = config.captureSystemAudio
        streamConfig.excludesCurrentProcessAudio = true
        streamConfig.sampleRate = 48_000
        streamConfig.channelCount = 2
        let captureFPS: Int = {
            stateLock.lock()
            defer { stateLock.unlock() }
            return _targetCaptureFPS
        }()
        streamConfig.queueDepth = 4
        streamConfig.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(max(15, min(60, captureFPS))))

        let crop = config.screenCropRect
        let shouldApplyCrop = config.kind == .screenRegion || crop != .full
        let effectivePointsSize: CGSize

        if shouldApplyCrop {
            let clampedX = max(0.0, min(0.98, crop.x))
            let clampedY = max(0.0, min(0.98, crop.y))
            let clampedW = max(0.02, min(1.0 - clampedX, crop.width))
            let clampedH = max(0.02, min(1.0 - clampedY, crop.height))

            let rect = CGRect(
                x: clampedX * targetSizePoints.width,
                y: clampedY * targetSizePoints.height,
                width: max(32.0, clampedW * targetSizePoints.width),
                height: max(32.0, clampedH * targetSizePoints.height)
            ).integral

            streamConfig.sourceRect = rect
            effectivePointsSize = rect.size
        } else {
            effectivePointsSize = targetSizePoints
        }

        let dims = Self.resolvedCaptureDimensions(
            pointsSize: effectivePointsSize,
            pointScale: pointScale,
            autoFit1080p: config.autoFit1080p
        )
        streamConfig.width = dims.width
        streamConfig.height = dims.height
        streamConfig.scalesToFit = true

        return streamConfig
    }

    private func isGenerationCurrent(_ generation: UInt64) -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _desiredRunning && _generation == generation
    }

    private func setState(running: Bool, status: String, generation: UInt64) {
        stateLock.lock()
        if _generation == generation {
            _isRunning = running
            if running {
                _isTargetMissing = false
            }
            _statusText = status
        }
        stateLock.unlock()
    }

    private func permissionFriendlyErrorMessage(_ error: Error) -> String {
        let nsError = error as NSError
        if nsError.domain == SCStreamErrorDomain && nsError.code == SCStreamError.userDeclined.rawValue {
            return "Screen Recording permission required (System Settings → Privacy & Security)"
        }
        return "Screen capture error: \(error.localizedDescription)"
    }

    // MARK: - SCStreamOutput

    public func stream(
        _ stream: SCStream,
        didOutputSampleBuffer sampleBuffer: CMSampleBuffer,
        of outputType: SCStreamOutputType
    ) {
        guard CMSampleBufferIsValid(sampleBuffer) else { return }

        if outputType == .screen {
            if let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
               let rawStatus = attachments.first?[.status] as? Int,
               let frameStatus = SCFrameStatus(rawValue: rawStatus),
               frameStatus != .complete {
                return
            }

            guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }

            stateLock.lock()
            _latestPixelBuffer = pixelBuffer
            _latestImage = nil
            _frameSequence &+= 1
            let callback = _onNewFrame
            stateLock.unlock()

            callback?()
        } else if outputType == .audio {
            stateLock.lock()
            let callback = _onAudioSampleBuffer
            stateLock.unlock()
            callback?(sampleBuffer)
        }
    }

    // MARK: - SCStreamDelegate

    public func stream(_ stream: SCStream, didStopWithError error: Error) {
        let cfg: VideoSourceConfig
        let callback: ((SourceTargetLossInfo) -> Void)?
        stateLock.lock()
        // Ignore delayed stop callbacks from superseded streams or intentional user stops (FIX-01).
        guard _desiredRunning, _activeStreamRef === stream else {
            stateLock.unlock()
            return
        }
        _activeStreamRef = nil
        _isRunning = false
        _isTargetMissing = true
        _latestPixelBuffer = nil
        _latestImage = nil
        _latestImageSequence = 0
        _statusText = permissionFriendlyErrorMessage(error)
        cfg = _config
        callback = _onTargetLost
        stateLock.unlock()

        if let callback {
            let label = cfg.windowTitle ?? cfg.name
            callback(SourceTargetLossInfo(
                sourceID: sourceID,
                sourceName: cfg.name,
                kind: cfg.kind,
                missingTargetLabel: label,
                candidates: []
            ))
        }
    }
}
