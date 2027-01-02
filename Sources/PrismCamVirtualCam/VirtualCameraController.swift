import Foundation
import AppKit
import AVFoundation
import CoreVideo
import SystemExtensions
import os.log

#if canImport(PrismCamCore)
import PrismCamCore
#endif

/// Host-app controller that manages the zero-copy `SharedFrameBridge` writer and
/// submits `OSSystemExtensionRequest` activation/deactivation requests for the
/// PrismCam Studio CoreMediaIO Virtual Camera Extension.
public final class VirtualCameraController: NSObject, OSSystemExtensionRequestDelegate {
    private enum PendingExtensionAction {
        case activate
        case deactivate
    }

    private static let logger = Logger(subsystem: "com.prismcam.studio", category: "VirtualCameraController")

    public let bridge: SharedFrameBridge
    public let sinkClient: CMIOSinkClient
    public let extensionIdentifier: String

    /// Expected location of the embedded `.systemextension` inside a signed `.app` bundle.
    public let embeddedExtensionURL: URL

    /// Cached once at startup so per-frame hot paths never hit the filesystem.
    public let isExtensionBundled: Bool

    public var isSinkConnected: Bool {
        sinkClient.isConnected
    }

    /// True when the active CoreMediaIO virtual camera sink accepts native NV12 (`420v`) frames zero-copy.
    public var supportsNV12Output: Bool {
        isExtensionBundled && sinkClient.isConnected && sinkClient.supportsNV12Sink
    }

    /// Active negotiated output dimensions on the virtual camera source stream (e.g. 1920x1080 or 3840x2160).
    public var activeConsumerDimensions: (width: Int, height: Int)? {
        guard isExtensionBundled && sinkClient.isConnected else { return nil }
        return sinkClient.activeConsumerDimensions
    }

    /// Active negotiated frame rate on the virtual camera source stream (OPT-03).
    public var activeConsumerFPS: Int? {
        guard isExtensionBundled && sinkClient.isConnected else { return nil }
        return sinkClient.activeConsumerFPS
    }

    /// Number of built-in self-test readers (e.g. Check My Setup) currently open so they never inflate real external viewer count (FIX-07 / NEW-01).
    public var internalTestViewerCount: Int {
        get { stateLock.withLock { _internalTestViewerCount } }
        set { stateLock.withLock { _internalTestViewerCount = max(0, newValue) } }
    }

    /// Exact external viewer status `(count, isKnown)` with built-in test viewers excluded (FIX-07).
    public var externalViewerStatus: (count: Int, isKnown: Bool) {
        guard isExtensionBundled && sinkClient.isConnected else { return (0, false) }
        let raw = sinkClient.externalViewerStatus
        let excluded = internalTestViewerCount
        return (max(0, raw.count - excluded), raw.isKnown)
    }

    /// Age in seconds since the last frame was delivered to the virtual camera sink.
    public var lastEnqueuedFrameAgeSeconds: Double {
        sinkClient.lastEnqueuedFrameAgeSeconds
    }

    /// Pure status resolver separating Off, Ready, In Use (N), Stalled, Disconnected, and Viewer Status Unknown (FIX-07).
    public static func resolveViewerStatus(
        isEnabled: Bool,
        isExtensionBundled: Bool,
        isSinkConnected: Bool,
        wasDisconnectedMidSession: Bool,
        rawViewerCount: Int,
        viewerStatusKnown: Bool,
        testViewerCount: Int = 0,
        lastFrameAgeSeconds: Double = 0,
        hasPublishedFrames: Bool = false
    ) -> VirtualCameraViewerStatus {
        guard isEnabled else { return .off }
        if isExtensionBundled {
            if !isSinkConnected {
                // Honest status (FIX-07): never claim "Ready" when the bundled extension sink isn't connected.
                return .disconnected
            }
            if !viewerStatusKnown {
                return .viewerStatusUnknown
            }
            let externalCount = max(0, rawViewerCount - max(0, testViewerCount))
            if externalCount > 0 {
                if hasPublishedFrames && lastFrameAgeSeconds > 2.5 {
                    return .stalled
                }
                return .inUse(viewerCount: externalCount)
            }
            return .ready
        }
        return .ready
    }

    /// Current live viewer status for UI display (FIX-07).
    public var currentViewerStatus: VirtualCameraViewerStatus {
        let (enabled, disconnected, testCount, published) = stateLock.withLock {
            (_isEnabled, _wasDisconnectedMidSession, _internalTestViewerCount, _publishedFrameCount > 0)
        }
        let raw: (count: Int, isKnown: Bool) = isExtensionBundled && sinkClient.isConnected
            ? sinkClient.externalViewerStatus
            : (count: 0, isKnown: false)
        return Self.resolveViewerStatus(
            isEnabled: enabled,
            isExtensionBundled: isExtensionBundled,
            isSinkConnected: sinkClient.isConnected,
            wasDisconnectedMidSession: disconnected,
            rawViewerCount: raw.count,
            viewerStatusKnown: raw.isKnown,
            testViewerCount: testCount,
            lastFrameAgeSeconds: sinkClient.lastEnqueuedFrameAgeSeconds,
            hasPublishedFrames: published
        )
    }

    /// Returns `true` when frames should be rendered/pushed to the virtual camera sink:
    /// always `false` when virtual camera is disabled, `false` when the bundled extension's
    /// CMIO sink is disconnected (avoiding idle GPU burn), and `false` when zero readers (including
    /// any active Check My Setup test reader) are pulling frames.
    public var shouldPublishFrames: Bool {
        guard isEnabled else { return false }
        if isExtensionBundled {
            guard sinkClient.isConnected else { return false }
            let raw = sinkClient.externalViewerStatus
            return raw.isKnown ? (raw.count > 0) : true
        }
        return bridge.isOpen
    }

    private let stateLock = NSLock()
    private let requestQueue = DispatchQueue(label: "com.prismcam.studio.virtualcam.sysext", qos: .userInitiated)

    private var _state: VirtualCameraState = .inactive
    private var _statusMessage: String = ""
    private var _publishedFrameCount: UInt64 = 0
    private var _isEnabled: Bool = true
    private var _wasDisconnectedMidSession: Bool = false
    private var _internalTestViewerCount: Int = 0
    private var pendingAction: PendingExtensionAction?
    private var _activationGeneration: UInt64 = 0
    private var sinkReconnectTimer: DispatchSourceTimer?
    private var postActivationCheckWorkItem: DispatchWorkItem?

    /// Invoked whenever `state` or `statusMessage` changes.
    public var onStateChanged: ((VirtualCameraState, String) -> Void)?

    public init(
        bridgeFileURL: URL = SharedFrameBridge.defaultSharedFileURL,
        extensionIdentifier: String = PrismCamVirtualCameraConstants.extensionBundleIdentifier
    ) {
        self.bridge = SharedFrameBridge(fileURL: bridgeFileURL)
        self.sinkClient = CMIOSinkClient()
        self.extensionIdentifier = extensionIdentifier
        let extURL = Bundle.main.bundleURL
            .appendingPathComponent("Contents", isDirectory: true)
            .appendingPathComponent("Library", isDirectory: true)
            .appendingPathComponent("SystemExtensions", isDirectory: true)
            .appendingPathComponent("\(extensionIdentifier).systemextension", isDirectory: true)
        self.embeddedExtensionURL = extURL
        let isBundled = FileManager.default.fileExists(atPath: extURL.path)
        self.isExtensionBundled = isBundled
        super.init()

        // Try zero-copy CoreMediaIO sink connection first; only open legacy SharedFrameBridge
        // when running as an unsigned dev build without an embedded .systemextension.
        if isBundled {
            self.sinkClient.startMonitoringDevices()
        }
        let sinkReady = self.sinkClient.connectIfNeeded()
        let opened = (sinkReady || isBundled) ? true : self.bridge.openForWriting()

        if sinkReady || Self.isVirtualCameraRegisteredInSystem() {
            self._state = .active
            self._statusMessage = sinkReady
                ? "FocalBay Virtual Camera is live (zero-copy CoreMediaIO sink connected)."
                : "FocalBay Virtual Camera is live and ready."
        } else if opened {
            self._state = .bridgeReady
            if self.isExtensionBundled {
                self._statusMessage = "Virtual Camera ready to install. Click Activate System Extension below."
            } else {
                self._statusMessage = Self.unsignedBuildGuidance(bridgePath: bridgeFileURL.path)
            }
        } else {
            self._state = .error
            self._statusMessage = "Unable to initialize shared-memory frame bridge at \(bridgeFileURL.path)."
        }

        if isBundled && !sinkReady {
            scheduleSinkReconnectTimerIfNeeded()
        }
        sinkClient.onDisconnected = { [weak self] in
            guard let self else { return }
            let hasPendingLifecycleAction = self.stateLock.withLock { self.pendingAction != nil }
            guard !hasPendingLifecycleAction else { return }
            self.stateLock.withLock {
                self._wasDisconnectedMidSession = true
            }
            // FIX-07: Never leave the UI claiming "Virtual Camera Live" after a sink disconnect!
            self.updateState(
                .bridgeReady,
                message: "Virtual Camera disconnected — attempting automatic reconnect (relaunch FocalBay if the camera extension restarted)."
            )
            self.scheduleSinkReconnectTimerIfNeeded()
        }
        sinkClient.onDeviceArrived = { [weak self] in
            guard let self else { return }
            self.scheduleSinkReconnectTimerIfNeeded()
        }
    }

    deinit {
        stopSinkReconnectTimer()
        cancelPostActivationCheck()
        sinkClient.disconnect(notify: false)
        bridge.close()
    }

    /// Periodically attempts to attach to the CoreMediaIO sink stream while enabled & disconnected
    /// (e.g. right after first activation, upgrade, or slow system-extension startup), stopping
    /// immediately once connected or disabled so idle overhead stays zero.
    public func scheduleSinkReconnectTimerIfNeeded() {
        guard isExtensionBundled else { return }
        requestQueue.async { [weak self] in
            guard let self else { return }
            guard self.isEnabled, !self.sinkClient.isConnected else {
                self.stopSinkReconnectTimerOnQueue()
                return
            }
            if self.sinkReconnectTimer != nil { return }
            let timer = DispatchSource.makeTimerSource(queue: self.requestQueue)
            timer.schedule(deadline: .now() + .seconds(2), repeating: .seconds(2), leeway: .milliseconds(250))
            timer.setEventHandler { [weak self] in
                guard let self else { return }
                guard self.isEnabled else {
                    self.stopSinkReconnectTimerOnQueue()
                    return
                }
                if self.sinkClient.isConnected || self.sinkClient.connectIfNeeded() {
                    self.stopSinkReconnectTimerOnQueue()
                    self.cancelPostActivationCheckOnQueue()
                    self.stateLock.withLock {
                        self._wasDisconnectedMidSession = false
                    }
                    self.updateState(.active, message: "FocalBay Virtual Camera is ready (zero-copy CoreMediaIO sink connected).")
                }
            }
            self.sinkReconnectTimer = timer
            timer.resume()
        }
    }

    private func stopSinkReconnectTimer() {
        requestQueue.async { [weak self] in
            self?.stopSinkReconnectTimerOnQueue()
        }
    }

    private func stopSinkReconnectTimerOnQueue() {
        sinkReconnectTimer?.cancel()
        sinkReconnectTimer = nil
    }

    private func cancelPostActivationCheck() {
        requestQueue.async { [weak self] in
            self?.cancelPostActivationCheckOnQueue()
        }
    }

    private func cancelPostActivationCheckOnQueue() {
        postActivationCheckWorkItem?.cancel()
        postActivationCheckWorkItem = nil
    }

    /// Pure post-activation outcome helper: distinguishes immediate sink readiness,
    /// macOS stale-DAL relaunch needed (extension registered, current process hasn't re-bound),
    /// and macOS leaving an extension disabled until approved in Camera Extensions settings.
    public static func resolvePostActivationOutcome(
        sinkConnected: Bool,
        systemRegistered: Bool
    ) -> (state: VirtualCameraState, message: String, needsToggleRecovery: Bool) {
        if sinkConnected {
            return (
                .active,
                "FocalBay Virtual Camera is ready (zero-copy CoreMediaIO sink connected).",
                false
            )
        }
        if systemRegistered {
            return (
                .bridgeReady,
                "Camera extension activated — relaunch FocalBay once to attach to the updated virtual camera.",
                false
            )
        }
        return (
            .needsApproval,
            "Camera extension installed. Enable FocalBay Virtual Camera in System Settings → General → Login Items & Extensions → Camera Extensions (ⓘ), then relaunch FocalBay once if needed.",
            true
        )
    }

    // MARK: - Public State Properties

    public var state: VirtualCameraState {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _state
    }

    public var statusMessage: String {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _statusMessage
    }

    public var publishedFrameCount: UInt64 {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _publishedFrameCount
    }

    public var isEnabled: Bool {
        get {
            stateLock.lock()
            defer { stateLock.unlock() }
            return _isEnabled
        }
        set {
            stateLock.lock()
            _isEnabled = newValue
            stateLock.unlock()
            if newValue {
                if isExtensionBundled {
                    if !sinkClient.isConnected {
                        scheduleSinkReconnectTimerIfNeeded()
                    }
                } else if !bridge.isOpen {
                    _ = bridge.openForWriting()
                }
            } else {
                stopSinkReconnectTimer()
            }
        }
    }

    // MARK: - Frame Publishing

    /// Sends a rendered BGRA `CVPixelBuffer` directly into the live CoreMediaIO Sink Stream
    /// (zero-copy IOSurface transfer), falling back to `SharedFrameBridge` if not connected yet.
    public func publishFrame(_ pixelBuffer: CVPixelBuffer, fps: Int = 30) {
        stateLock.lock()
        let enabled = _isEnabled
        stateLock.unlock()
        guard enabled else { return }

        if sinkClient.enqueue(pixelBuffer: pixelBuffer, fps: fps) {
            stateLock.lock()
            _publishedFrameCount &+= 1
            let shouldPromoteToActive = (_state != .active)
            stateLock.unlock()
            if shouldPromoteToActive {
                updateState(.active, message: "FocalBay Virtual Camera is live (zero-copy CoreMediaIO sink connected).")
            }
            return
        }

        // Skip legacy mmap SharedFrameBridge writes when running the signed system extension bundle
        // (avoids 250 MB/s CPU memcpy + ~130 MB mmap RAM when no sink is connected yet).
        guard !isExtensionBundled else { return }

        if !bridge.isOpen {
            guard bridge.openForWriting() else { return }
        }

        if bridge.writeFrame(pixelBuffer, fps: fps) {
            stateLock.lock()
            _publishedFrameCount &+= 1
            stateLock.unlock()
        }
    }

    /// Opens macOS System Settings directly to Login Items & Extensions where Camera Extensions live.
    public static func openCameraExtensionsSettings() {
        let urls = [
            "x-apple.systempreferences:com.apple.LoginItems-Settings.extension",
            "x-apple.systempreferences:com.apple.preference.security?Privacy_Camera"
        ]
        for raw in urls {
            if let url = URL(string: raw), NSWorkspace.shared.open(url) {
                return
            }
        }
    }

    /// Reads `CFBundleVersion` from the embedded `.systemextension`'s `Info.plist`, if present.
    public var embeddedExtensionBundleVersion: String? {
        let plistURL = embeddedExtensionURL
            .appendingPathComponent("Contents", isDirectory: true)
            .appendingPathComponent("Info.plist")
        guard let data = try? Data(contentsOf: plistURL),
              let dict = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let version = dict["CFBundleVersion"] as? String else {
            return nil
        }
        return version
    }

    /// Reads `CFBundleShortVersionString` from the embedded `.systemextension`'s `Info.plist`, if present.
    public var embeddedExtensionShortVersion: String? {
        let plistURL = embeddedExtensionURL
            .appendingPathComponent("Contents", isDirectory: true)
            .appendingPathComponent("Info.plist")
        guard let data = try? Data(contentsOf: plistURL),
              let dict = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let version = dict["CFBundleShortVersionString"] as? String else {
            return nil
        }
        return version
    }

    public static let activatedExtensionVersionDefaultsKey = "PrismCamActivatedExtensionVersion"

    /// Pure version-comparison helper: returns `true` only when an existing, already-registered
    /// system extension is older than the version embedded inside this app bundle.
    public static func isExtensionUpdateNeeded(
        isBundled: Bool,
        isRegistered: Bool,
        embeddedVersion: String?,
        activatedVersion: String?
    ) -> Bool {
        guard isBundled, isRegistered,
              let embedded = embeddedVersion?.trimmingCharacters(in: .whitespacesAndNewlines),
              !embedded.isEmpty else {
            return false
        }
        let activated = activatedVersion?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if activated.isEmpty {
            // Extension is registered in macOS, but was installed prior to version tracking (<= v1.2.x / build 5)
            return true
        }
        if let embInt = Int(embedded), let actInt = Int(activated) {
            return actInt < embInt
        }
        return activated != embedded
    }

    /// Non-blocking check indicating whether the app bundles a newer Camera Extension than the one
    /// currently activated on this Mac. Never auto-submits an activation request at launch.
    public var hasExtensionUpdateAvailable: Bool {
        Self.isExtensionUpdateNeeded(
            isBundled: isExtensionBundled,
            isRegistered: Self.isVirtualCameraRegisteredInSystem(),
            embeddedVersion: embeddedExtensionBundleVersion,
            activatedVersion: UserDefaults.standard.string(forKey: Self.activatedExtensionVersionDefaultsKey)
        )
    }

    /// Explicitly submits a replacement request when the user clicks "Update Extension".
    public func upgradeExtensionIfNeeded() {
        guard hasExtensionUpdateAvailable,
              let embeddedVer = embeddedExtensionBundleVersion else {
            return
        }
        Self.logger.info("User-initiated upgrade of PrismCam Virtual Camera extension to build \(embeddedVer)")
        installExtension()
    }
    /// Re-checks whether macOS currently exposes "PrismCam Studio Virtual Camera" as a capture device.
    public func refreshRegistrationState() {
        if !bridge.isOpen {
            _ = bridge.openForWriting()
        }

        if Self.isVirtualCameraRegisteredInSystem() {
            updateState(.active, message: "FocalBay Virtual Camera is live and visible to video apps.")
        } else if bridge.isOpen {
            if isExtensionBundled {
                updateState(.bridgeReady, message: "Shared frame bridge ready. Click Install Virtual Camera to register the CoreMediaIO extension.")
            } else {
                updateState(.bridgeReady, message: Self.unsignedBuildGuidance(bridgePath: bridge.fileURL.path))
            }
        } else {
            updateState(.error, message: "Unable to open shared-memory frame bridge at \(bridge.fileURL.path).")
        }
    }

    // MARK: - System Extension Lifecycle

    /// Submits an `OSSystemExtensionRequest.activationRequest` for `dev.aimickyj.prismcam.cameraextension`.
    /// Cleanly disconnects any active CMIO sink stream *before* requesting macOS to replace the
    /// running system extension, avoiding stale stream handles during in-place upgrades.
    public func installExtension() {
        if !bridge.isOpen {
            _ = bridge.openForWriting()
        }

        guard isExtensionBundled else {
            Self.logger.info("Skipping OSSystemExtension activation: no embedded .systemextension at \(self.embeddedExtensionURL.path)")
            updateState(.bridgeReady, message: Self.unsignedBuildGuidance(bridgePath: bridge.fileURL.path))
            return
        }

        stateLock.lock()
        pendingAction = .activate
        _activationGeneration &+= 1
        let submitGen = _activationGeneration
        _wasDisconnectedMidSession = false
        stateLock.unlock()

        updateState(.activating, message: "Disconnecting active stream and activating FocalBay Virtual Camera extension...")

        requestQueue.async { [weak self] in
            guard let self else { return }
            self.stopSinkReconnectTimerOnQueue()
            self.cancelPostActivationCheckOnQueue()
            // Release any open CoreMediaIO sink stream and give `_cmiodalassistants` 350 ms
            // to finish asynchronous XPC teardown before `sysextd` swaps the extension binary.
            let wasConnected = self.sinkClient.isConnected
            self.sinkClient.disconnect(notify: false)

            let submit = { [weak self] in
                guard let self else { return }
                let stillCurrent: Bool = self.stateLock.withLock {
                    self._activationGeneration == submitGen && self.pendingAction == .activate
                }
                guard stillCurrent else { return }
                let request = OSSystemExtensionRequest.activationRequest(
                    forExtensionWithIdentifier: self.extensionIdentifier,
                    queue: self.requestQueue
                )
                request.delegate = self
                OSSystemExtensionManager.shared.submitRequest(request)
            }
            if wasConnected {
                self.requestQueue.asyncAfter(deadline: .now() + .milliseconds(350), execute: submit)
            } else {
                submit()
            }
        }
    }

    /// Submits an `OSSystemExtensionRequest.deactivationRequest` for `dev.aimickyj.prismcam.cameraextension`.
    public func uninstallExtension() {
        guard isExtensionBundled else {
            Self.logger.info("Skipping OSSystemExtension deactivation: no embedded .systemextension at \(self.embeddedExtensionURL.path)")
            updateState(.bridgeReady, message: Self.unsignedBuildGuidance(bridgePath: bridge.fileURL.path))
            return
        }

        stateLock.lock()
        pendingAction = .deactivate
        _activationGeneration &+= 1
        stateLock.unlock()

        updateState(.activating, message: "Requesting macOS to uninstall FocalBay Virtual Camera extension...")

        requestQueue.async { [weak self] in
            guard let self else { return }
            self.stopSinkReconnectTimerOnQueue()
            self.cancelPostActivationCheckOnQueue()
            self.sinkClient.disconnect(notify: false)

            let request = OSSystemExtensionRequest.deactivationRequest(
                forExtensionWithIdentifier: self.extensionIdentifier,
                queue: self.requestQueue
            )
            request.delegate = self
            OSSystemExtensionManager.shared.submitRequest(request)
        }
    }

    // MARK: - System Camera Discovery

    /// Scans macOS `AVCaptureDevice.DiscoverySession` for "PrismCam Studio Virtual Camera".
    public static func isVirtualCameraRegisteredInSystem() -> Bool {
        let deviceTypes: [AVCaptureDevice.DeviceType] = [
            .external,
            .builtInWideAngleCamera,
            .continuityCamera
        ]
        let discoverySession = AVCaptureDevice.DiscoverySession(
            deviceTypes: deviceTypes,
            mediaType: .video,
            position: .unspecified
        )
        return discoverySession.devices.contains { device in
            device.localizedName == PrismCamVirtualCameraConstants.localizedDeviceName ||
            device.modelID == PrismCamVirtualCameraConstants.modelID
        }
    }

    // MARK: - OSSystemExtensionRequestDelegate

    public func request(
        _ request: OSSystemExtensionRequest,
        actionForReplacingExtension existing: OSSystemExtensionProperties,
        withExtension ext: OSSystemExtensionProperties
    ) -> OSSystemExtensionRequest.ReplacementAction {
        Self.logger.info("Replacing virtual camera extension \(existing.bundleShortVersion) with \(ext.bundleShortVersion)")
        return .replace
    }

    public func requestNeedsUserApproval(_ request: OSSystemExtensionRequest) {
        Self.logger.info("Virtual camera extension awaiting user approval in System Settings")
        updateState(
            .needsApproval,
            message: "In System Settings → General → Login Items & Extensions, click (i) next to Camera Extensions and switch FocalBay Virtual Camera ON."
        )
        DispatchQueue.main.async {
            Self.openCameraExtensionsSettings()
        }
    }

    public func request(_ request: OSSystemExtensionRequest, didFinishWithResult result: OSSystemExtensionRequest.Result) {
        stateLock.lock()
        let action = pendingAction ?? .activate
        let generation = _activationGeneration
        pendingAction = nil
        stateLock.unlock()

        switch (action, result) {
        case (.activate, .completed):
            Self.logger.info("Virtual camera extension activated")
            if let ver = embeddedExtensionBundleVersion {
                UserDefaults.standard.set(ver, forKey: Self.activatedExtensionVersionDefaultsKey)
            }
            sinkClient.disconnect(notify: false)
            if sinkClient.connectIfNeeded() {
                stopSinkReconnectTimerOnQueue()
                cancelPostActivationCheckOnQueue()
                updateState(.active, message: "FocalBay Virtual Camera is ready (zero-copy CoreMediaIO sink connected).")
            } else {
                // Stay honest while macOS spins up the replacement CMIOExtension host process.
                updateState(.activating, message: "Camera extension updated — waiting for macOS to start the virtual camera...")
                scheduleSinkReconnectTimerIfNeeded()

                cancelPostActivationCheckOnQueue()
                let workItem = DispatchWorkItem { [weak self] in
                    guard let self else { return }
                    let stillCurrent = self.stateLock.withLock {
                        self._activationGeneration == generation && self.pendingAction == nil && self._isEnabled
                    }
                    guard stillCurrent else { return }
                    if self.sinkClient.isConnected || self.sinkClient.connectIfNeeded() {
                        self.stopSinkReconnectTimerOnQueue()
                        self.updateState(.active, message: "FocalBay Virtual Camera is ready (zero-copy CoreMediaIO sink connected).")
                        return
                    }
                    let outcome = Self.resolvePostActivationOutcome(
                        sinkConnected: false,
                        systemRegistered: Self.isVirtualCameraRegisteredInSystem()
                    )
                    if outcome.needsToggleRecovery || outcome.state == .bridgeReady {
                        Self.logger.warning("Extension activated cleanly but sink did not re-attach within 6s (registered=\(Self.isVirtualCameraRegisteredInSystem())); surfacing clean recovery action")
                        self.updateState(outcome.state, message: outcome.message)
                    }
                }
                postActivationCheckWorkItem = workItem
                requestQueue.asyncAfter(deadline: .now() + .seconds(6), execute: workItem)
            }
        case (.activate, .willCompleteAfterReboot):
            Self.logger.info("Virtual camera extension activation pending reboot")
            updateState(.needsApproval, message: "Virtual Camera extension installed. Restart macOS to finish activation.")
        case (.deactivate, .completed):
            Self.logger.info("Virtual camera extension deactivated")
            updateState(.inactive, message: "FocalBay Virtual Camera extension has been uninstalled.")
        case (.deactivate, .willCompleteAfterReboot):
            Self.logger.info("Virtual camera extension deactivation pending reboot")
            updateState(.inactive, message: "Virtual Camera extension removal will complete after restarting macOS.")
        @unknown default:
            updateState(.bridgeReady, message: "System extension request finished with status \(result.rawValue).")
        }
    }

    public func request(_ request: OSSystemExtensionRequest, didFailWithError error: Error) {
        stateLock.lock()
        pendingAction = nil
        stateLock.unlock()

        let nsError = error as NSError
        let friendlyMessage = Self.describeSystemExtensionError(error)
        let diagnostic = "[\(Date())] domain=\(nsError.domain) code=\(nsError.code) desc=\(nsError.localizedDescription) userInfo=\(nsError.userInfo) | friendly=\(friendlyMessage)\n"
        let diagURL = FileManager.default.temporaryDirectory.appendingPathComponent("prismcam_sysext_last_error.txt")
        try? diagnostic.write(to: diagURL, atomically: true, encoding: .utf8)
        Self.logger.error("System extension request failed: \(friendlyMessage) [domain=\(nsError.domain) code=\(nsError.code)]")
        updateState(.error, message: "\(friendlyMessage) [code \(nsError.code)]")
    }

    // MARK: - Helpers

    private func updateState(_ newState: VirtualCameraState, message: String) {
        stateLock.lock()
        _state = newState
        _statusMessage = message
        let callback = onStateChanged
        stateLock.unlock()

        guard let callback else { return }
        if Thread.isMainThread {
            callback(newState, message)
        } else {
            DispatchQueue.main.async {
                callback(newState, message)
            }
        }
    }

    private static func unsignedBuildGuidance(bridgePath: String) -> String {
        "Shared-memory frame bridge is active (\(bridgePath)). Running an unsigned SwiftPM build without an embedded .systemextension. To activate the macOS CoreMediaIO Virtual Camera, open Extension/project.yml in Xcode, assign your Apple Developer Team ID, and build & run the signed FocalBay.app from /Applications."
    }

    private static func describeSystemExtensionError(_ error: Error) -> String {
        let nsError = error as NSError
        if nsError.domain == OSSystemExtensionErrorDomain,
           let code = OSSystemExtensionError.Code(rawValue: nsError.code) {
            switch code {
            case .unsupportedParentBundleLocation:
                return "Move FocalBay.app into /Applications before installing the Virtual Camera extension."
            case .missingEntitlement:
                return "Missing System Extension entitlement. Sign FocalBay.app in Xcode with an Apple Developer Team ID."
            case .extensionNotFound:
                return "Embedded extension dev.aimickyj.prismcam.cameraextension.systemextension was not found inside the app bundle."
            case .authorizationRequired:
                return "Administrator authorization is required to install or remove the Virtual Camera extension."
            case .requestCanceled:
                return "Virtual Camera extension request was canceled."
            case .requestSuperseded:
                return "Virtual Camera extension request was superseded by a newer request."
            case .validationFailed:
                return "Extension signature validation failed. Ensure app and camera extension share the same Developer Team ID and App Group."
            default:
                return "System Extension error (\(code.rawValue)): \(error.localizedDescription)"
            }
        }
        return "System Extension error: \(error.localizedDescription)"
    }
}
