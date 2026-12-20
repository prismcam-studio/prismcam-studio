import Foundation
import CoreImage
import CoreMedia
import PrismCamCore

public final class SourceManager {
    private let lock = NSLock()
    private var providers: [UUID: VideoFrameProvider] = [:]
    private var _onSystemAudioSampleBuffer: ((CMSampleBuffer) -> Void)?
    private var _onMediaAudioSampleBuffer: ((CMSampleBuffer) -> Void)?
    private var _onFrameArrived: ((UUID) -> Void)?
    private var preferredCaptureWidth: Int32 = 1920
    private var preferredCaptureHeight: Int32 = 1080
    private var preferredCaptureFPS: Double = 60.0
    public let uvcController = UVCController()

    /// Invoked directly on capture queues whenever a webcam or screen provider delivers a new frame.
    public var onFrameArrived: ((UUID) -> Void)? {
        get {
            lock.lock()
            defer { lock.unlock() }
            return _onFrameArrived
        }
        set {
            lock.lock()
            _onFrameArrived = newValue
            let snapshot = Array(providers)
            lock.unlock()
            for (id, provider) in snapshot {
                if let cam = provider as? WebcamSourceProvider {
                    cam.onNewFrame = newValue.map { cb in { cb(id) } }
                } else if let screen = provider as? ScreenCaptureSourceProvider {
                    screen.onNewFrame = newValue.map { cb in { cb(id) } }
                }
            }
        }
    }

    public var onSystemAudioSampleBuffer: ((CMSampleBuffer) -> Void)? {
        get {
            lock.lock()
            defer { lock.unlock() }
            return _onSystemAudioSampleBuffer
        }
        set {
            lock.lock()
            _onSystemAudioSampleBuffer = newValue
            let screenProviders = providers.values.compactMap { $0 as? ScreenCaptureSourceProvider }
            lock.unlock()

            for provider in screenProviders {
                provider.onAudioSampleBuffer = newValue
            }
        }
    }

    public var onMediaAudioSampleBuffer: ((CMSampleBuffer) -> Void)? {
        get {
            lock.lock()
            defer { lock.unlock() }
            return _onMediaAudioSampleBuffer
        }
        set {
            lock.lock()
            _onMediaAudioSampleBuffer = newValue
            let mediaProviders = providers.values.compactMap { $0 as? MediaAndPlaylistProvider }
            lock.unlock()

            for provider in mediaProviders {
                provider.onAudioSampleBuffer = newValue
            }
        }
    }

    public init() {}

    deinit {
        stopAll()
    }

    // MARK: - Source Lifecycle Management

    /// Synchronizes managed providers against the supplied configurations:
    /// - Creates and starts providers for newly added sources
    /// - Updates existing providers whose configuration changed (replacing if provider class changed)
    /// - Stops and removes providers no longer present in `configs`
    public func syncSources(_ configs: [VideoSourceConfig], deferredStartIDs: Set<UUID> = []) {
        let incomingByID = Dictionary(configs.map { ($0.id, $0) }, uniquingKeysWith: { _, latest in latest })

        var toStop: [VideoFrameProvider] = []
        var toStart: [VideoFrameProvider] = []
        var toUpdate: [(VideoFrameProvider, VideoSourceConfig)] = []

        lock.lock()
        let audioCallback = _onSystemAudioSampleBuffer
        let mediaAudioCallback = _onMediaAudioSampleBuffer
        let frameCallback = _onFrameArrived
        let capW = preferredCaptureWidth
        let capH = preferredCaptureHeight
        let capFPS = preferredCaptureFPS

        // 1. Identify removed sources
        let removedIDs = providers.keys.filter { incomingByID[$0] == nil }
        for id in removedIDs {
            if let removed = providers.removeValue(forKey: id) {
                toStop.append(removed)
            }
        }

        // 2. Create new or update existing sources
        for config in configs {
            if let existing = providers[config.id] {
                if Self.provider(existing, matchesKind: config.kind) {
                    if let screenProvider = existing as? ScreenCaptureSourceProvider {
                        screenProvider.onAudioSampleBuffer = audioCallback
                        screenProvider.onNewFrame = frameCallback.map { cb in { cb(config.id) } }
                    } else if let camProvider = existing as? WebcamSourceProvider {
                        camProvider.onNewFrame = frameCallback.map { cb in { cb(config.id) } }
                    } else if let mobileProvider = existing as? MobileCompanionServer {
                        mobileProvider.onNewFrame = frameCallback.map { cb in { cb(config.id) } }
                    } else if let mediaProvider = existing as? MediaAndPlaylistProvider {
                        mediaProvider.onAudioSampleBuffer = mediaAudioCallback
                        mediaProvider.onNewFrame = frameCallback.map { cb in { cb(config.id) } }
                    }
                    if existing.config != config {
                        toUpdate.append((existing, config))
                    }
                } else {
                    toStop.append(existing)
                    let replacement = Self.makeProvider(for: config, audioCallback: audioCallback, mediaAudioCallback: mediaAudioCallback)
                    if let cam = replacement as? WebcamSourceProvider {
                        cam.setPreferredCapture(maxWidth: capW, maxHeight: capH, maxFPS: capFPS)
                        cam.onNewFrame = frameCallback.map { cb in { cb(config.id) } }
                    } else if let screen = replacement as? ScreenCaptureSourceProvider {
                        screen.onNewFrame = frameCallback.map { cb in { cb(config.id) } }
                    } else if let mobile = replacement as? MobileCompanionServer {
                        mobile.onNewFrame = frameCallback.map { cb in { cb(config.id) } }
                    } else if let media = replacement as? MediaAndPlaylistProvider {
                        media.onNewFrame = frameCallback.map { cb in { cb(config.id) } }
                    }
                    providers[config.id] = replacement
                    if !deferredStartIDs.contains(config.id) {
                        toStart.append(replacement)
                    }
                }
            } else {
                let created = Self.makeProvider(for: config, audioCallback: audioCallback, mediaAudioCallback: mediaAudioCallback)
                if let cam = created as? WebcamSourceProvider {
                    cam.setPreferredCapture(maxWidth: capW, maxHeight: capH, maxFPS: capFPS)
                    cam.onNewFrame = frameCallback.map { cb in { cb(config.id) } }
                } else if let screen = created as? ScreenCaptureSourceProvider {
                    screen.onNewFrame = frameCallback.map { cb in { cb(config.id) } }
                } else if let mobile = created as? MobileCompanionServer {
                    mobile.onNewFrame = frameCallback.map { cb in { cb(config.id) } }
                } else if let media = created as? MediaAndPlaylistProvider {
                    media.onNewFrame = frameCallback.map { cb in { cb(config.id) } }
                }
                providers[config.id] = created
                if !deferredStartIDs.contains(config.id) {
                    toStart.append(created)
                }
            }
        }
        lock.unlock()

        // Execute lifecycle calls outside the lock to prevent re-entrant deadlocks
        for provider in toStop {
            provider.stop()
        }
        for (provider, config) in toUpdate {
            provider.updateConfig(config)
        }
        for provider in toStart {
            provider.start()
        }
    }

    /// Synchronizes only sources whose IDs are in `activeIDs` (useful for starting only active/preview scene sources).
    public func syncSources(_ allConfigs: [VideoSourceConfig], activeIDs: Set<UUID>, deferredStartIDs: Set<UUID> = []) {
        let filtered = allConfigs.filter { activeIDs.contains($0.id) }
        syncSources(filtered, deferredStartIDs: deferredStartIDs)
    }

    /// Starts a previously deferred provider (for example after the user approves imported network sources).
    public func startProvider(for id: UUID) {
        if let provider = provider(for: id), !provider.isRunning {
            provider.start()
        }
    }

    public func stopAll() {
        lock.lock()
        let all = Array(providers.values)
        providers.removeAll()
        lock.unlock()

        for provider in all {
            provider.stop()
        }
    }

    /// Tunes webcam capture ceilings to match the active studio resolution & frame rate
    /// (1080p@60 for 720p/1080p canvases; full 4K@60 for 1440p/4K canvases).
    public func setPreferredCapture(resolution: OutputResolution, fps: Int) {
        let capW: Int32 = resolution.width > 1920 ? 3840 : 1920
        let capH: Int32 = resolution.height > 1080 ? 2160 : 1080
        let capFPS: Double = Double(max(30, min(60, fps)))

        lock.lock()
        preferredCaptureWidth = capW
        preferredCaptureHeight = capH
        preferredCaptureFPS = capFPS
        let webcams = providers.values.compactMap { $0 as? WebcamSourceProvider }
        lock.unlock()

        for cam in webcams {
            cam.setPreferredCapture(maxWidth: capW, maxHeight: capH, maxFPS: capFPS)
        }
    }

    // MARK: - Queries

    public func provider(for id: UUID) -> VideoFrameProvider? {
        lock.lock()
        defer { lock.unlock() }
        return providers[id]
    }

    public func frame(for id: UUID) -> CIImage? {
        guard let provider = provider(for: id) else { return nil }
        return provider.latestImage()
    }

    public func pixelBuffer(for id: UUID) -> CVPixelBuffer? {
        guard let provider = provider(for: id) else { return nil }
        return provider.latestPixelBuffer()
    }

    public func frameSequence(for id: UUID) -> UInt64 {
        guard let provider = provider(for: id) else { return 0 }
        return provider.latestFrameSequence
    }

    public func statusText(for id: UUID) -> String? {
        provider(for: id)?.statusText
    }

    public func allProviders() -> [VideoFrameProvider] {
        lock.lock()
        defer { lock.unlock() }
        return Array(providers.values)
    }

    // MARK: - Discovery & Helpers

    public func discoverCameras() -> [DiscoveredCameraDevice] {
        WebcamSourceProvider.discoverCameras()
    }

    public func discoverUVCDevices() -> [DiscoveredUVCDevice] {
        uvcController.discoverUVCDevices()
    }

    public func discoverNDISources() -> [DiscoveredNDISource] {
        NDISourceProvider.discoverNDISources()
    }

    public func discoverNDISources(timeoutMs: UInt32) -> [DiscoveredNDISource] {
        NDISourceProvider.discoverNDISources(timeoutMs: timeoutMs)
    }

    public func discoverDisplaysAndWindows(allowPermissionProbe: Bool = false) async -> ([DiscoveredDisplay], [DiscoveredWindow]) {
        await ScreenCaptureSourceProvider.discoverDisplaysAndWindows(allowPermissionProbe: allowPermissionProbe)
    }

    public func mobileCompanionURL(for sourceID: UUID) -> String? {
        guard let server = provider(for: sourceID) as? MobileCompanionServer else {
            return nil
        }
        return server.preferredCompanionURL
    }

    public func mobileCompanionHTTPURL(for sourceID: UUID) -> String? {
        guard let server = provider(for: sourceID) as? MobileCompanionServer else {
            return nil
        }
        return server.companionURL
    }

    public func activeMobileCompanionURL() -> String? {
        lock.lock()
        let servers = providers.values.compactMap { $0 as? MobileCompanionServer }
        lock.unlock()
        return servers.first(where: { $0.isRunning })?.preferredCompanionURL ?? servers.first?.preferredCompanionURL
    }

    public func restartInactiveScreenCaptureProviders() {
        lock.lock()
        let screens = providers.values.compactMap { $0 as? ScreenCaptureSourceProvider }
        lock.unlock()
        for provider in screens where !provider.isRunning || provider.latestPixelBuffer() == nil {
            provider.stop()
            provider.start()
        }
    }

    // MARK: - Factory

    private static func makeProvider(
        for config: VideoSourceConfig,
        audioCallback: ((CMSampleBuffer) -> Void)?,
        mediaAudioCallback: ((CMSampleBuffer) -> Void)?
    ) -> VideoFrameProvider {
        switch config.kind {
        case .webcam:
            return WebcamSourceProvider(config: config)

        case .screenDisplay, .appWindow, .screenRegion:
            let provider = ScreenCaptureSourceProvider(config: config)
            provider.onAudioSampleBuffer = audioCallback
            return provider

        case .mediaFile, .mediaPlaylist:
            let provider = MediaAndPlaylistProvider(config: config)
            provider.onAudioSampleBuffer = mediaAudioCallback
            return provider

        case .ipCamera, .lanStream:
            return IPCameraAndNetworkProvider(config: config)

        case .ndiSource:
            return NDISourceProvider(config: config)

        case .mobileCompanion:
            return MobileCompanionServer(config: config)

        case .webPage:
            return WebPageSourceProvider(config: config)

        case .solidColor, .testPattern:
            return SolidAndTestPatternProvider(config: config)

        case .whiteboard:
            return WhiteboardPlaceholderProvider(config: config)
        }
    }

    private static func provider(_ provider: VideoFrameProvider, matchesKind kind: VideoSourceKind) -> Bool {
        switch kind {
        case .webcam:
            return provider is WebcamSourceProvider
        case .screenDisplay, .appWindow, .screenRegion:
            return provider is ScreenCaptureSourceProvider
        case .mediaFile, .mediaPlaylist:
            return provider is MediaAndPlaylistProvider
        case .ipCamera, .lanStream:
            return provider is IPCameraAndNetworkProvider
        case .ndiSource:
            return provider is NDISourceProvider
        case .mobileCompanion:
            return provider is MobileCompanionServer
        case .webPage:
            return provider is WebPageSourceProvider
        case .solidColor, .testPattern:
            return provider is SolidAndTestPatternProvider
        case .whiteboard:
            return provider is WhiteboardPlaceholderProvider
        }
    }
}
