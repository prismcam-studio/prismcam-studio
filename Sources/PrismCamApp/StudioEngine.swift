import Foundation
import AppKit
import SwiftUI
import CoreImage
import CoreVideo
import CoreMedia
import AVFoundation
import Combine
import os
@preconcurrency import PrismCamCore
import PrismCamSources
@preconcurrency import PrismCamRender
import PrismCamMedia
import PrismCamVirtualCam

// MARK: - Isolated High-Frequency UI Stores (Zero Whole-App SwiftUI Layout Thrashing)

@MainActor
public final class StudioTelemetryStore: ObservableObject {
    @Published public var telemetry: StudioTelemetry = StudioTelemetry()
    @Published public var streamStatuses: [UUID: StreamDestinationStatus] = [:]
    @Published public var motionHistory: [Double] = []
    public init() {}
}

@MainActor
public final class StudioAudioMeterStore: ObservableObject {
    @Published public var audioMeters: [UUID: AudioLevelMeter] = [:]
    @Published public var masterAudioMeter: AudioLevelMeter = AudioLevelMeter(channelID: AudioMixerEngine.masterChannelID)
    public init() {}
}

@MainActor
public final class PresetThumbnailStore: ObservableObject {
    @Published public var thumbnails: [UUID: CGImage] = [:]
    public init() {}
}

public enum InspectorTab: String, CaseIterable, Identifiable {
    case sources = "Sources"
    case layers = "Layers & FX"
    case background = "Virtual BG"
    case overlays = "Overlays"
    case whiteboard = "Draw / Board"
    case audio = "Audio"
    case broadcast = "Stream & Rec"
    case automation = "Motion & Keys"

    public var id: String { rawValue }

    public var icon: String {
        switch self {
        case .sources: return "video.badge.plus"
        case .layers: return "slider.horizontal.3"
        case .background: return "person.and.background.dotted"
        case .overlays: return "text.below.photo"
        case .whiteboard: return "pencil.and.outline"
        case .audio: return "waveform.badge.mic"
        case .broadcast: return "dot.radiowaves.left.and.right"
        case .automation: return "bolt.badge.a"
        }
    }

    public var shortLabel: String {
        switch self {
        case .sources: return "Sources"
        case .layers: return "Layers"
        case .background: return "BG/Key"
        case .overlays: return "Overlays"
        case .whiteboard: return "Draw"
        case .audio: return "Audio"
        case .broadcast: return "Output"
        case .automation: return "Setup"
        }
    }
}

/// Central @MainActor coordinator driving PrismCam Studio's live Apple Silicon pipeline:
/// Sources -> Metal/Vision Compositor -> Preview/Program UI + Virtual Camera + Recorder + RTMP + LAN.
@MainActor
public final class StudioEngine: ObservableObject {
    // MARK: - Published Project & UI State (Low-Frequency Only)
    @Published public var project: StudioProject {
        didSet {
            if !isSyncingClockFromRenderLoop && oldValue.overlays.clock != project.overlays.clock {
                clockUserRevision &+= 1
            }
            if oldValue.resolution != project.resolution {
                let newRes = project.resolution
                renderQueue.async { [weak self] in
                    self?.compositor.trimMemory(clearAllPools: true)
                    self?.compositor.configurePixelBufferPool(for: newRes)
                }
            }
            if oldValue.presets != project.presets ||
               oldValue.sources != project.sources ||
               oldValue.activePresetID != project.activePresetID ||
               oldValue.previewPresetID != project.previewPresetID ||
               oldValue.studioModeEnabled != project.studioModeEnabled {
                thumbnailVisualRevision &+= 1
                lastThumbnailVisualChangeTime = CACurrentMediaTime()
            }
            projectRevision &+= 1
            syncRenderSnapshot()
        }
    }
    @Published public var selectedTab: InspectorTab = .sources {
        didSet { syncRenderSnapshot() }
    }
    @Published public var selectedLayerID: UUID?
    @Published public var selectedSourceID: UUID?

    // Kept for --smoke-test and explicit on-demand CGImage snapshots (never mutated in live render loop)
    @Published public var programCGImage: CGImage?
    @Published public var previewCGImage: CGImage?

    // Isolated high-frequency live stores + zero-copy hardware video surface bus
    public nonisolated let videoSurfaceBus = VideoSurfaceBus()
    public let telemetryStore = StudioTelemetryStore()
    public let audioMeterStore = StudioAudioMeterStore()
    public let thumbnailStore = PresetThumbnailStore()

    // Non-@Published forwarding accessors for convenience / compatibility
    public var telemetry: StudioTelemetry {
        get { telemetryStore.telemetry }
        set { telemetryStore.telemetry = newValue }
    }
    public var audioMeters: [UUID: AudioLevelMeter] {
        get { audioMeterStore.audioMeters }
        set { audioMeterStore.audioMeters = newValue }
    }
    public var masterAudioMeter: AudioLevelMeter {
        get { audioMeterStore.masterAudioMeter }
        set { audioMeterStore.masterAudioMeter = newValue }
    }
    public var streamStatuses: [UUID: StreamDestinationStatus] {
        get { telemetryStore.streamStatuses }
        set { telemetryStore.streamStatuses = newValue }
    }
    public var motionHistory: [Double] {
        get { telemetryStore.motionHistory }
        set { telemetryStore.motionHistory = newValue }
    }
    public var presetThumbnails: [UUID: CGImage] {
        get { thumbnailStore.thumbnails }
        set { thumbnailStore.thumbnails = newValue }
    }

    // Discovered devices & LAN feeds
    @Published public var hasCameraPermission: Bool = (AVCaptureDevice.authorizationStatus(for: .video) != .denied && AVCaptureDevice.authorizationStatus(for: .video) != .restricted)
    @Published public var hasScreenCapturePermission: Bool = CGPreflightScreenCaptureAccess()
    @Published public var cameras: [DiscoveredCameraDevice] = []
    @Published public var microphones: [DiscoveredAudioDevice] = []
    @Published public var audioOutputDevices: [DiscoveredAudioOutputDevice] = []
    @Published public var uvcDevices: [DiscoveredUVCDevice] = []
    @Published public var uvcCapabilities: [UInt32: [UVCCapabilityRange]] = [:]
    @Published public var displays: [DiscoveredDisplay] = []
    @Published public var windows: [DiscoveredWindow] = []
    @Published public var discoveredLANStreams: [DiscoveredLANStream] = []
    @Published public var ndiSources: [DiscoveredNDISource] = []

    // Low-frequency broadcast & automation state
    @Published public var masterVolume: Double = 1.0
    @Published public var isMasterMuted: Bool = false
    @Published public var isStreaming: Bool = false
    @Published public var isRecording: Bool = false
    @Published public var isRecordingPaused: Bool = false
    @Published public var motionEvents: [MotionEvent] = []
    @Published public var lastNotification: String?
    @Published public var isCleanFeedWindowOpen: Bool = false {
        didSet { syncRenderSnapshot() }
    }
    @Published public var virtualCamStatusMessage: String = ""
    @Published public var hasCameraExtensionUpdateAvailable: Bool = false

    // Live Local MCP server & connected AI client session status
    @Published public var isMCPServerRunning: Bool = false
    @Published public var activeMCPClientName: String? = nil
    @Published public var mcpSnapshotPulseActive: Bool = false
    private var mcpIdleClearTask: Task<Void, Never>?

    // Lightweight GitHub Releases update checker state
    @Published public var availableUpdate: AppReleaseInfo?
    @Published public var isCheckingForUpdates: Bool = false
    @Published public var updateStatusText: String = "v\(AppUpdateChecker.currentAppVersion())"
    @Published public var showingUpdateSheet: Bool = false
    @Published public var dismissedUpdateTag: String?

    // Active drawing/whiteboard tool state
    @Published public var isCanvasDrawModeActive: Bool = false
    @Published public var activeDrawingTool: DrawingToolKind = .pen
    @Published public var activeDrawingColor: RGBA = .red
    @Published public var activeDrawingWidth: Double = 6.0
    @Published public var drawTargetWhiteboard: Bool = false // false = live on-screen annotations, true = active whiteboard source
    private var annotationRedoStack: [DrawingStroke] = []
    private var whiteboardRedoStack: [UUID: [DrawingStroke]] = [:]

    // Transition animation state
    @Published public var transitionState: TransitionState = TransitionState() {
        didSet { syncRenderSnapshot() }
    }
    private var transitionStartTime: CFTimeInterval = 0 {
        didSet { syncRenderSnapshot() }
    }
    private var clockUserRevision: UInt64 = 0
    private var isSyncingClockFromRenderLoop: Bool = false
    private var projectRevision: UInt64 = 0
    private var thumbnailVisualRevision: UInt64 = 0
    private var lastThumbnailVisualChangeTime: CFTimeInterval = 0
    private var isMainWindowVisible: Bool = true
    private var deferredNetworkSourceIDs: Set<UUID> = []

    // MARK: - Subsystems
    public nonisolated let sourceManager = SourceManager()
    public nonisolated let compositor = StudioCompositor()
    public nonisolated let audioMixer = AudioMixerEngine()
    public nonisolated let recorder = VideoRecorder()
    public nonisolated let rtmpStreamer = RTMPMultiStreamer()
    public nonisolated let lanBroadcaster = LANBroadcaster()
    public let lanDiscovery = LANStreamDiscovery()
    public nonisolated let ndiBroadcaster = NDIOutputBroadcaster()
    public nonisolated let virtualCamera = VirtualCameraController()
    public nonisolated let mcpServer = LocalMCPServer()
    public let hotkeyManager = HotkeyManager()

    // AI Studio Director live state & 1-click Undo snapshot
    public struct AILookUndoSnapshot {
        public let presetIndex: Int
        public let layerID: UUID
        public let sourceID: UUID
        public let color: ColorAdjustment
        public let face: FaceTrackingConfig
        public let virtualBG: VirtualBackgroundConfig
        public let hardware: CameraHardwareSettings?
    }
    @Published public var lastAIRecipe: AIStudioLookRecipe?
    @Published public var canRevertAILook: Bool = false
    @Published public var isComparingOriginalLook: Bool = false
    private var aiUndoSnapshot: AILookUndoSnapshot?
    private var aiAppliedLookBackup: (color: ColorAdjustment, face: FaceTrackingConfig, virtualBG: VirtualBackgroundConfig)?

    // MARK: - Off-Main-Thread Render Loop Internals
    private struct RenderSnapshot {
        var project: StudioProject
        var sourcesByID: [UUID: VideoSourceConfig]
        var activePreset: ScenePreset?
        var previewPreset: ScenePreset?
        var selectedTab: InspectorTab
        var transitionState: TransitionState
        var transitionStartTime: CFTimeInterval
        var systemAudioChannelID: UUID?
        var mediaAudioChannelID: UUID?
        var clockUserRevision: UInt64
        var projectRevision: UInt64
        var thumbnailVisualRevision: UInt64
        var lastThumbnailVisualChangeTime: CFTimeInterval
        var isMainWindowVisible: Bool
        var isCleanFeedWindowOpen: Bool
    }

    private nonisolated let snapshotLock = NSLock()
    private nonisolated(unsafe) var renderSnapshot: RenderSnapshot!
    private nonisolated(unsafe) var lastProgramPixelBuffer: CVPixelBuffer?

    private nonisolated(unsafe) var renderTimer: DispatchSourceTimer?
    private nonisolated(unsafe) var isShuttingDown: Bool = false
    private nonisolated(unsafe) var isRenderTimerStandby: Bool = false
    private nonisolated(unsafe) var activeTimerFPS: Int = 30
    private nonisolated let renderQueue = DispatchQueue(
        label: "com.prismcam.studio.renderloop",
        qos: .userInteractive,
        autoreleaseFrequency: .workItem
    )

    // Accessed strictly on renderQueue
    private nonisolated(unsafe) var isRenderingFrame = false
    private nonisolated(unsafe) var hasPendingFrameTrigger = false
    private nonisolated(unsafe) var lastRenderDispatchTime: CFTimeInterval = 0
    private nonisolated(unsafe) var lastRenderedProjectRevision: UInt64 = 0
    private nonisolated(unsafe) var lastRenderedSourceSeqHash: UInt64 = 0
    private nonisolated(unsafe) var startTime: CFTimeInterval = CACurrentMediaTime()
    private nonisolated(unsafe) var lastFrameTick: CFTimeInterval = CACurrentMediaTime()
    private nonisolated(unsafe) var fpsAccumulator: Double = 0
    private nonisolated(unsafe) var fpsFrameCount: Int = 0
    private nonisolated(unsafe) var frameCounter: UInt64 = 0
    private nonisolated(unsafe) var lastThumbnailUpdate: CFTimeInterval = 0
    private nonisolated(unsafe) var lastThumbnailVisualRevision: UInt64 = .max
    private nonisolated(unsafe) var populatedThumbnailPresetIDs: Set<UUID> = []
    private nonisolated(unsafe) var pendingThumbnailPresetIDs: Set<UUID> = []
    private nonisolated(unsafe) var lastTelemetryUpdate: CFTimeInterval = 0
    private nonisolated(unsafe) var lastAudioMeterUpdate: CFTimeInterval = 0
    private nonisolated(unsafe) var lastTransitionUIUpdate: CFTimeInterval = 0
    private nonisolated(unsafe) var lastClockSyncTime: CFTimeInterval = 0
    private nonisolated(unsafe) var lastTimerTick: CFTimeInterval = CACurrentMediaTime()
    private nonisolated(unsafe) var localClockRevision: UInt64 = 0
    private nonisolated(unsafe) var localCountdownRemaining: Double = 0
    private nonisolated(unsafe) var localStopwatchElapsed: Double = 0
    private nonisolated(unsafe) var localTimerRunning: Bool = false
    private nonisolated(unsafe) var wasAnyWindowVisible: Bool = true
    private nonisolated(unsafe) var lastMemoryTrimTime: CFTimeInterval = CACurrentMediaTime()

    private var cleanFeedWindowController: NSWindowController?
    private var deviceObservers: [NSObjectProtocol] = []
    private var userRequestedScreenPermission: Bool = false

    public init(loadSavedProject: Bool = true) {
        let discoveredCams = WebcamSourceProvider.discoverCameras()
        let initialProject: StudioProject
        var shouldRewriteMigratedProject = false
        if loadSavedProject,
           let data = try? Data(contentsOf: ProjectSerializer.defaultProjectURL),
           var decoded = try? ProjectSerializer.decode(data),
           !decoded.presets.isEmpty {
            shouldRewriteMigratedProject = decoded.hydrateSecretsFromKeychain()
            initialProject = decoded
        } else {
            let firstCam = discoveredCams.first
            initialProject = StudioProject.makeStarterProject(
                defaultCameraID: firstCam?.uniqueID,
                defaultCameraName: firstCam?.name ?? "Default Webcam"
            )
        }

        self.project = initialProject
        if shouldRewriteMigratedProject {
            let diskSafe = initialProject.persistingSecretsToKeychainAndRedactingForDisk()
            if let migratedData = try? ProjectSerializer.encode(diskSafe) {
                try? migratedData.write(to: ProjectSerializer.defaultProjectURL, options: .atomic)
            }
        }
        self.cameras = discoveredCams
        self.microphones = AudioMixerEngine.discoverMicrophones()
        self.audioOutputDevices = AudioMixerEngine.discoverOutputDevices()
        self.uvcDevices = sourceManager.discoverUVCDevices()
        self.selectedSourceID = initialProject.sources.first?.id
        self.selectedLayerID = initialProject.presets.first?.layers.first?.id
        self.telemetry.gpuName = compositor.gpuName
        self.telemetry.targetFPS = initialProject.frameRate.rawValue
        self.telemetry.outputWidth = initialProject.resolution.width
        self.telemetry.outputHeight = initialProject.resolution.height
        self.telemetry.virtualCameraState = virtualCamera.state
        self.telemetry.ndiStatusText = ndiBroadcaster.statusText
        self.virtualCamStatusMessage = virtualCamera.statusMessage

        syncRenderSnapshot()
        wireSubsystems()
    }

    private func syncRenderSnapshot() {
        let activeIdx: Int?
        if let id = project.activePresetID {
            activeIdx = project.presets.firstIndex(where: { $0.id == id })
        } else {
            activeIdx = project.presets.isEmpty ? nil : 0
        }
        let previewIdx: Int?
        if let id = project.previewPresetID {
            previewIdx = project.presets.firstIndex(where: { $0.id == id })
        } else {
            previewIdx = activeIdx
        }

        let snap = RenderSnapshot(
            project: project,
            sourcesByID: Dictionary(uniqueKeysWithValues: project.sources.map { ($0.id, $0) }),
            activePreset: activeIdx.map { project.presets[$0] },
            previewPreset: previewIdx.map { project.presets[$0] },
            selectedTab: selectedTab,
            transitionState: transitionState,
            transitionStartTime: transitionStartTime,
            systemAudioChannelID: project.audioChannels.first(where: { $0.kind == .systemAudio })?.id,
            mediaAudioChannelID: project.audioChannels.first(where: { $0.kind == .mediaAudio })?.id,
            clockUserRevision: clockUserRevision,
            projectRevision: projectRevision,
            thumbnailVisualRevision: thumbnailVisualRevision,
            lastThumbnailVisualChangeTime: lastThumbnailVisualChangeTime,
            isMainWindowVisible: isMainWindowVisible,
            isCleanFeedWindowOpen: isCleanFeedWindowOpen
        )
        snapshotLock.lock()
        renderSnapshot = snap
        snapshotLock.unlock()
    }

    /// Called by `StudioAppDelegate` on `NSWindow.didChangeOcclusionStateNotification`
    /// so hidden/minimized windows skip preview presentation, drop the render timer to 1 Hz standby, and trim pools.
    public func setMainWindowVisible(_ visible: Bool) {
        guard isMainWindowVisible != visible else { return }
        isMainWindowVisible = visible
        syncRenderSnapshot()
        if visible {
            let fps = max(15, project.frameRate.rawValue)
            renderQueue.async { [weak self] in
                self?.configureRenderTimerOnRenderQueue(standby: false, fps: fps)
                self?.renderTickOnRenderQueue(isTimerTick: false)
            }
        }
    }

    private nonisolated func readRenderSnapshot() -> RenderSnapshot {
        snapshotLock.lock()
        let snap = renderSnapshot!
        snapshotLock.unlock()
        return snap
    }

    private func wireSubsystems() {
        virtualCamera.onStateChanged = { [weak self] state, message in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.telemetry.virtualCameraState = state
                self.virtualCamStatusMessage = message
                self.hasCameraExtensionUpdateAvailable = self.virtualCamera.hasExtensionUpdateAvailable
            }
        }

        lanDiscovery.onStreamsChanged = { [weak self] streams in
            Task { @MainActor [weak self] in
                self?.discoveredLANStreams = streams
            }
        }

        sourceManager.onSystemAudioSampleBuffer = { [weak self] sampleBuffer in
            guard let self else { return }
            let snap = self.readRenderSnapshot()
            if let sysChannelID = snap.systemAudioChannelID {
                self.audioMixer.ingestExternalAudio(channelID: sysChannelID, sampleBuffer: sampleBuffer)
            }
        }

        sourceManager.onMediaAudioSampleBuffer = { [weak self] sampleBuffer in
            guard let self else { return }
            let snap = self.readRenderSnapshot()
            if let mediaChannelID = snap.mediaAudioChannelID {
                self.audioMixer.ingestExternalAudio(channelID: mediaChannelID, sampleBuffer: sampleBuffer)
            }
        }

        // Frame-driven render scheduling: wakes renderQueue immediately on new camera/screen frames
        // for ~50% lower glass-to-glass latency and zero duplicate-frame re-rendering.
        sourceManager.onFrameArrived = { [weak self] _ in
            self?.scheduleFrameDrivenTick()
        }

        audioMixer.onMixedAudioBuffer = { [weak self] pcmBuffer, audioTime in
            guard let self else { return }
            if self.recorder.isRecording && !self.recorder.isPaused {
                let sampleTime: CMTime = audioTime.isSampleTimeValid
                    ? CMTime(value: audioTime.sampleTime, timescale: CMTimeScale(pcmBuffer.format.sampleRate))
                    : .invalid
                self.recorder.appendAudioBuffer(pcmBuffer, at: sampleTime)
            }
            if self.rtmpStreamer.isStreaming {
                self.rtmpStreamer.pushAudioBuffer(pcmBuffer)
            }
        }

        hotkeyManager.onAction = { [weak self] action in
            self?.performHotkeyAction(action)
        }
        hotkeyManager.updateBindings(project.hotkeys)

        // Automatically refresh camera & UVC lists whenever cameras connect or disconnect
        let center = NotificationCenter.default
        let connectedObs = center.addObserver(
            forName: .AVCaptureDeviceWasConnected,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.cameras = self.sourceManager.discoverCameras()
                self.uvcDevices = self.sourceManager.discoverUVCDevices()
            }
        }
        let disconnectedObs = center.addObserver(
            forName: .AVCaptureDeviceWasDisconnected,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.cameras = self.sourceManager.discoverCameras()
                self.uvcDevices = self.sourceManager.discoverUVCDevices()
            }
        }
        deviceObservers = [connectedObs, disconnectedObs]
    }

    // MARK: - Lifecycle

    public func startEngine() {
        compositor.configurePixelBufferPool(for: project.resolution)
        sourceManager.setPreferredCapture(resolution: project.resolution, fps: project.frameRate.rawValue)
        virtualCamera.isEnabled = project.virtualCameraEnabled
        hasCameraExtensionUpdateAvailable = virtualCamera.hasExtensionUpdateAvailable
        syncAllSources()
        syncAudioChannels()
        audioMixer.configureVirtualAudioOutput(
            uid: project.virtualAudioOutputUID,
            enabled: project.virtualAudioRoutingEnabled
        )
        Task { [weak self] in
            let granted = await AudioMixerEngine.requestMicrophonePermission()
            if granted {
                await MainActor.run {
                    self?.audioMixer.start()
                }
            }
        }
        audioMixer.start()
        lanDiscovery.start()

        if project.lanBroadcastEnabled {
            let persistedToken = KeychainSecretStore.loadOrCreateLANBroadcastToken()
            lanBroadcaster.start(
                port: project.lanBroadcastPort,
                allowRemoteNetwork: project.lanBroadcastAllowRemoteNetwork,
                accessToken: persistedToken
            )
        }
        if project.ndiOutputEnabled {
            ndiBroadcaster.start(name: project.ndiOutputName, fps: project.frameRate.rawValue)
        }

        configureMCPServerHandlers()
        if project.mcpServerEnabled {
            mcpServer.start(port: project.mcpServerPort)
        }

        Task {
            await refreshDevicesAndScreens()
        }

        // Automatically re-check Camera & Screen Recording permissions when returning from System Settings
        var lastActiveRefresh: CFAbsoluteTime = 0
        let activeObs = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            let now = CFAbsoluteTimeGetCurrent()
            guard now - lastActiveRefresh >= 2.0 else { return }
            lastActiveRefresh = now
            Task { @MainActor [weak self] in
                await self?.refreshDevicesAndScreens()
            }
        }
        deviceObservers.append(activeObs)

        startRenderLoop()

        // Silent one-shot GitHub Releases check (~4s after launch) for bundled .app installs only
        if canRelaunchAppBundle {
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 4_000_000_000)
                await self?.checkForUpdates(userInitiated: false)
            }
        }
    }

    /// Checks GitHub Releases (`prismcam-studio/prismcam-studio`) for a newer signed release.
    public func checkForUpdates(userInitiated: Bool) async {
        guard !isCheckingForUpdates else { return }
        isCheckingForUpdates = true
        if userInitiated {
            updateStatusText = "Checking GitHub Releases…"
        }

        let current = AppUpdateChecker.currentAppVersion()
        let result = await AppUpdateChecker.fetchLatestRelease(currentVersion: current)
        isCheckingForUpdates = false

        switch result {
        case .success(let release):
            if let release {
                availableUpdate = release
                updateStatusText = "Update available: \(release.tagName)"
                if userInitiated {
                    dismissedUpdateTag = nil
                    showingUpdateSheet = true
                }
            } else {
                availableUpdate = nil
                updateStatusText = "Up to date (v\(current))"
                if userInitiated {
                    notify("PrismCam Studio v\(current) is up to date.")
                }
            }
        case .failure:
            updateStatusText = "v\(current) (could not reach GitHub)"
            if userInitiated {
                notify("Could not check for updates — verify your internet connection.")
            }
        }
    }

    public func shutdown() {
        for obs in deviceObservers {
            NotificationCenter.default.removeObserver(obs)
        }
        deviceObservers.removeAll()
        renderQueue.sync {
            isShuttingDown = true
            renderTimer?.cancel()
            renderTimer = nil
        }
        hotkeyManager.stop()
        rtmpStreamer.stopStreaming()
        lanBroadcaster.stop()
        mcpServer.stop()
        ndiBroadcaster.stop()
        lanDiscovery.stop()
        audioMixer.stop()
        sourceManager.stopAll()
        saveProjectQuietly()
    }

    public func refreshDevicesAndScreens(allowScreenPermissionProbe: Bool = false) async {
        let camAuth = AVCaptureDevice.authorizationStatus(for: .video)
        hasCameraPermission = (camAuth != .denied && camAuth != .restricted)
        hasScreenCapturePermission = CGPreflightScreenCaptureAccess()
        cameras = sourceManager.discoverCameras()
        microphones = AudioMixerEngine.discoverMicrophones()
        audioOutputDevices = AudioMixerEngine.discoverOutputDevices()
        uvcDevices = sourceManager.discoverUVCDevices()
        if let firstUVC = uvcDevices.first {
            queryUVCCapabilities(for: firstUVC.locationID)
        }
        ndiSources = sourceManager.discoverNDISources(timeoutMs: 350)

        let hasScreenSources = project.sources.contains {
            $0.kind == .screenDisplay || $0.kind == .appWindow || $0.kind == .screenRegion
        }
        let shouldProbe = allowScreenPermissionProbe || userRequestedScreenPermission || hasScreenSources
        let (foundDisplays, foundWindows) = await sourceManager.discoverDisplaysAndWindows(allowPermissionProbe: shouldProbe)
        displays = foundDisplays
        windows = foundWindows
        if !foundDisplays.isEmpty || !foundWindows.isEmpty {
            hasScreenCapturePermission = true
            userRequestedScreenPermission = false
        }
        if hasScreenCapturePermission {
            sourceManager.restartInactiveScreenCaptureProviders()
        }
    }

    public static func openCameraPrivacySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Camera") {
            NSWorkspace.shared.open(url)
        }
    }

    public static func openScreenRecordingPrivacySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
            NSWorkspace.shared.open(url)
        }
    }

    /// Probes macOS ScreenCaptureKit directly first (registering the bundle in Screen & System Audio
    /// Recording without legacy `CGRequestScreenCaptureAccess` quirks); if already authorized, refreshes
    /// displays/windows immediately, otherwise opens the Screen Recording privacy pane cleanly.
    public func requestAndOpenScreenRecordingSettings() async {
        userRequestedScreenPermission = true
        let granted = await ScreenCaptureSourceProvider.requestScreenCapturePermission()
        if granted {
            await refreshDevicesAndScreens(allowScreenPermissionProbe: true)
            if hasScreenCapturePermission {
                notify("Screen Recording permission active — displays & windows ready.")
                return
            }
        }
        Self.openScreenRecordingPrivacySettings()
    }

    public var canRelaunchAppBundle: Bool {
        Bundle.main.bundleURL.pathExtension == "app"
    }

    /// Cleanly quits and relaunches PrismCam Studio so macOS loads newly granted Screen Recording
    /// TCC permissions (required on macOS Sequoia/Tahoe after toggling Screen Recording ON).
    public func relaunchApplication() {
        guard canRelaunchAppBundle else { return }
        let bundlePath = Bundle.main.bundleURL.path
        saveProjectQuietly()

        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/bin/sh")
        task.arguments = ["-c", "sleep 0.6; /usr/bin/open \"$1\"", "_", bundlePath]
        try? task.run()

        NSApp.terminate(nil)
    }

    public func queryUVCCapabilities(for locationID: UInt32) {
        uvcCapabilities[locationID] = sourceManager.uvcController.queryCapabilities(locationID: locationID)
    }

    public func setUVCControl(_ control: UVCControlID, value: Int32, locationID: UInt32) {
        if sourceManager.uvcController.setControl(control, value: value, locationID: locationID) {
            if var caps = uvcCapabilities[locationID],
               let idx = caps.firstIndex(where: { $0.control == control }) {
                caps[idx].currentValue = value
                uvcCapabilities[locationID] = caps
            }
        }
    }

    public func resetUVCControls(locationID: UInt32) {
        sourceManager.uvcController.resetAllToDefaults(locationID: locationID)
        queryUVCCapabilities(for: locationID)
        notify("Reset USB UVC hardware camera controls to defaults.")
    }

    public func updateVirtualAudioRouting() {
        audioMixer.configureVirtualAudioOutput(
            uid: project.virtualAudioOutputUID,
            enabled: project.virtualAudioRoutingEnabled
        )
    }

    public func toggleNDIOutput() {
        project.ndiOutputEnabled.toggle()
        if project.ndiOutputEnabled {
            ndiBroadcaster.start(name: project.ndiOutputName, fps: project.frameRate.rawValue)
            notify(ndiBroadcaster.statusText)
        } else {
            ndiBroadcaster.stop()
            notify("NDI output stopped.")
        }
        telemetry.ndiStatusText = ndiBroadcaster.statusText
    }

    public func syncAllSources() {
        let persistedPaused = Set(
            project.sources
                .filter { $0.requiresConnectionConfirmation && StudioProject.isNetworkActiveSourceKind($0.kind) }
                .map(\.id)
        )
        let deferred = deferredNetworkSourceIDs.union(persistedPaused)
        sourceManager.syncSources(project.sources, deferredStartIDs: deferred)
    }

    // MARK: - Computed Helpers

    public var activePresetIndex: Int? {
        guard let id = project.activePresetID else { return project.presets.isEmpty ? nil : 0 }
        return project.presets.firstIndex(where: { $0.id == id })
    }

    public var previewPresetIndex: Int? {
        guard let id = project.previewPresetID else { return activePresetIndex }
        return project.presets.firstIndex(where: { $0.id == id })
    }

    public var activePreset: ScenePreset? {
        guard let idx = activePresetIndex else { return nil }
        return project.presets[idx]
    }

    public var editingPresetIndex: Int? {
        if project.studioModeEnabled {
            return previewPresetIndex ?? activePresetIndex
        }
        return activePresetIndex
    }

    public var editingPreset: ScenePreset? {
        guard let idx = editingPresetIndex else { return nil }
        return project.presets[idx]
    }

    public var selectedLayerBinding: Binding<SceneLayer>? {
        guard let layerID = selectedLayerID else { return nil }
        if let gIdx = project.globalLayers.firstIndex(where: { $0.id == layerID }) {
            return Binding(
                get: { [weak self] in
                    guard let self, self.project.globalLayers.indices.contains(gIdx) else {
                        return SceneLayer(name: "", sourceID: UUID())
                    }
                    return self.project.globalLayers[gIdx]
                },
                set: { [weak self] newVal in
                    guard let self, self.project.globalLayers.indices.contains(gIdx) else { return }
                    self.project.globalLayers[gIdx] = newVal
                }
            )
        }
        guard let pIdx = editingPresetIndex,
              let lIdx = project.presets[pIdx].layers.firstIndex(where: { $0.id == layerID }) else {
            return nil
        }
        return Binding(
            get: { [weak self] in
                guard let self,
                      self.project.presets.indices.contains(pIdx),
                      self.project.presets[pIdx].layers.indices.contains(lIdx) else {
                    return SceneLayer(name: "", sourceID: UUID())
                }
                return self.project.presets[pIdx].layers[lIdx]
            },
            set: { [weak self] newVal in
                guard let self,
                      self.project.presets.indices.contains(pIdx),
                      self.project.presets[pIdx].layers.indices.contains(lIdx) else { return }
                self.project.presets[pIdx].layers[lIdx] = newVal
            }
        )
    }

    /// Switches into Pro mode and opens the requested inspector tab cleanly.
    public func openProTab(_ tab: InspectorTab) {
        project.interfaceMode = .pro
        selectedTab = tab
    }

    /// Resolves a direct SwiftUI `Binding` to the active preset's primary webcam/mobile layer
    /// (falling back to the selected or first layer) so Simple Mode controls always affect the live camera.
    public var primaryCameraLayerBinding: Binding<SceneLayer>? {
        guard let pIdx = editingPresetIndex else { return selectedLayerBinding }
        let layers = project.presets[pIdx].layers
        let targetIdx: Int? = layers.firstIndex(where: { layer in
            guard let kind = project.sources.first(where: { $0.id == layer.sourceID })?.kind else { return false }
            return kind == .webcam || kind == .mobileCompanion
        }) ?? layers.firstIndex(where: { $0.id == selectedLayerID }) ?? (layers.isEmpty ? nil : 0)

        guard let lIdx = targetIdx else { return selectedLayerBinding }
        return Binding(
            get: { [weak self] in
                guard let self,
                      self.project.presets.indices.contains(pIdx),
                      self.project.presets[pIdx].layers.indices.contains(lIdx) else {
                    return SceneLayer(name: "", sourceID: UUID())
                }
                return self.project.presets[pIdx].layers[lIdx]
            },
            set: { [weak self] newVal in
                guard let self,
                      self.project.presets.indices.contains(pIdx),
                      self.project.presets[pIdx].layers.indices.contains(lIdx) else { return }
                self.project.presets[pIdx].layers[lIdx] = newVal
            }
        )
    }

    public var activeWhiteboardSourceID: UUID? {
        if let preset = editingPreset {
            for layer in preset.layers where layer.isVisible {
                if let src = project.sources.first(where: { $0.id == layer.sourceID && $0.kind == .whiteboard }) {
                    return src.id
                }
            }
        }
        return project.sources.first(where: { $0.kind == .whiteboard })?.id
    }

    // MARK: - Preset & Transition Management

    public func selectPreset(_ presetID: UUID, instantCut: Bool = false) {
        guard project.presets.contains(where: { $0.id == presetID }) else { return }
        if project.studioModeEnabled && !instantCut {
            project.previewPresetID = presetID
            selectedLayerID = project.presets.first(where: { $0.id == presetID })?.layers.first?.id
            return
        }
        switchProgram(to: presetID, kind: instantCut ? .cut : project.transitionKind)
    }

    public func triggerStudioTransition(instantCut: Bool = false) {
        guard let targetID = project.previewPresetID ?? project.activePresetID else { return }
        let previousActive = project.activePresetID
        switchProgram(to: targetID, kind: instantCut ? .cut : project.transitionKind)
        if project.studioModeEnabled, let prev = previousActive, prev != targetID {
            project.previewPresetID = prev
            selectedLayerID = project.presets.first(where: { $0.id == prev })?.layers.first?.id
        }
    }

    public func switchProgram(to presetID: UUID, kind: TransitionKind) {
        guard let currentID = project.activePresetID, currentID != presetID else {
            project.activePresetID = presetID
            return
        }
        if kind == .cut || project.transitionDuration <= 0.02 {
            transitionState = TransitionState(isActive: false)
            project.activePresetID = presetID
        } else {
            transitionStartTime = CACurrentMediaTime()
            transitionState = TransitionState(
                isActive: true,
                kind: kind,
                progress: 0,
                fromPresetID: currentID,
                toPresetID: presetID
            )
            project.activePresetID = presetID
        }
        if !project.studioModeEnabled {
            selectedLayerID = project.presets.first(where: { $0.id == presetID })?.layers.first?.id
        }
    }

    public func addPreset(name: String? = nil) {
        let count = project.presets.count + 1
        let defaultSourceID = project.sources.first?.id ?? addSource(kind: .solidColor, name: "Studio Backdrop").id
        let preset = ScenePreset(
            name: name ?? "\(count) · Scene \(count)",
            layers: [SceneLayer(name: "Main Layer", sourceID: defaultSourceID)],
            hotkeyDigit: count <= 9 ? count : nil
        )
        project.presets.append(preset)
        selectPreset(preset.id, instantCut: !project.studioModeEnabled)
    }

    public func duplicatePreset(_ presetID: UUID) {
        guard let existing = project.presets.first(where: { $0.id == presetID }) else { return }
        var copy = existing
        copy.id = UUID()
        copy.name = existing.name + " Copy"
        copy.hotkeyDigit = nil
        copy.layers = existing.layers.map { layer in
            var l = layer
            l.id = UUID()
            return l
        }
        project.presets.append(copy)
        selectPreset(copy.id, instantCut: !project.studioModeEnabled)
    }

    public func deletePreset(_ presetID: UUID) {
        guard project.presets.count > 1 else { return }
        project.presets.removeAll { $0.id == presetID }
        if project.activePresetID == presetID {
            project.activePresetID = project.presets.first?.id
        }
        if project.previewPresetID == presetID {
            project.previewPresetID = project.presets.first?.id
        }
    }

    public func renamePreset(_ presetID: UUID, name: String) {
        guard let idx = project.presets.firstIndex(where: { $0.id == presetID }) else { return }
        project.presets[idx].name = name
    }

    // MARK: - Source & Layer Management

    @discardableResult
    public func addWebcamSource(device: DiscoveredCameraDevice, addLayerToCurrentPreset: Bool = true) -> VideoSourceConfig {
        let config = VideoSourceConfig(
            name: device.name,
            kind: .webcam,
            deviceUniqueID: device.uniqueID
        )
        project.sources.append(config)
        selectedSourceID = config.id
        syncAllSources()

        if addLayerToCurrentPreset, let pIdx = editingPresetIndex {
            let isFirst = project.presets[pIdx].layers.isEmpty
            let layer = SceneLayer(
                name: config.name,
                sourceID: config.id,
                transform: LayerTransform(
                    rect: isFirst ? .full : .pipBottomRight,
                    cornerRadius: isFirst ? 0 : 20,
                    borderWidth: isFirst ? 0 : 3,
                    borderColor: .accent,
                    dropShadow: !isFirst,
                    scaleMode: .aspectFill
                )
            )
            project.presets[pIdx].layers.append(layer)
            selectedLayerID = layer.id
        }
        return config
    }

    @discardableResult
    public func addSource(kind: VideoSourceKind, name: String? = nil, addLayerToCurrentPreset: Bool = true) -> VideoSourceConfig {
        var config = VideoSourceConfig(
            name: name ?? kind.displayName,
            kind: kind
        )
        if kind == .webcam {
            cameras = sourceManager.discoverCameras()
            let preferredCam = cameras.first(where: { !$0.isVirtual }) ?? cameras.first
            config.deviceUniqueID = preferredCam?.uniqueID
            if let camName = preferredCam?.name { config.name = camName }
        } else if kind == .screenDisplay || kind == .screenRegion {
            config.displayID = displays.first?.displayID
            if displays.isEmpty {
                userRequestedScreenPermission = true
                Task { [weak self] in
                    await self?.refreshDevicesAndScreens(allowScreenPermissionProbe: true)
                }
            }
        } else if kind == .appWindow {
            config.windowID = windows.first?.windowID
            config.windowTitle = windows.first?.title
            if windows.isEmpty {
                userRequestedScreenPermission = true
                Task { [weak self] in
                    await self?.refreshDevicesAndScreens(allowScreenPermissionProbe: true)
                }
            }
        } else if kind == .ipCamera {
            config.streamURL = "rtsp://192.168.1.100:554/stream1"
        } else if kind == .mobileCompanion {
            config.mobilePort = 8765
        } else if kind == .webPage {
            config.webURL = "https://example.com"
        }

        project.sources.append(config)
        selectedSourceID = config.id
        syncAllSources()

        if addLayerToCurrentPreset, let pIdx = editingPresetIndex {
            let isFirst = project.presets[pIdx].layers.isEmpty
            let layer = SceneLayer(
                name: config.name,
                sourceID: config.id,
                transform: LayerTransform(
                    rect: isFirst ? .full : .pipBottomRight,
                    cornerRadius: isFirst ? 0 : 20,
                    borderWidth: isFirst ? 0 : 3,
                    borderColor: .accent,
                    dropShadow: !isFirst,
                    scaleMode: Self.defaultScaleMode(for: kind)
                )
            )
            project.presets[pIdx].layers.append(layer)
            selectedLayerID = layer.id
        }
        return config
    }

    public static func defaultScaleMode(for kind: VideoSourceKind) -> ContentScaleMode {
        switch kind {
        case .mediaFile, .mediaPlaylist, .screenDisplay, .appWindow, .screenRegion, .webPage, .whiteboard:
            return .aspectFit
        default:
            return .aspectFill
        }
    }

    public func scaleMode(forSource sourceID: UUID) -> ContentScaleMode {
        if let pIdx = editingPresetIndex,
           let layer = project.presets[pIdx].layers.first(where: { $0.sourceID == sourceID }) {
            return layer.transform.scaleMode
        }
        if let layer = project.globalLayers.first(where: { $0.sourceID == sourceID }) {
            return layer.transform.scaleMode
        }
        if let src = project.sources.first(where: { $0.id == sourceID }) {
            return Self.defaultScaleMode(for: src.kind)
        }
        return .aspectFit
    }

    public func setScaleMode(_ mode: ContentScaleMode, forSource sourceID: UUID) {
        var changed = false
        for pIdx in project.presets.indices {
            for lIdx in project.presets[pIdx].layers.indices where project.presets[pIdx].layers[lIdx].sourceID == sourceID {
                project.presets[pIdx].layers[lIdx].transform.scaleMode = mode
                changed = true
            }
        }
        for lIdx in project.globalLayers.indices where project.globalLayers[lIdx].sourceID == sourceID {
            project.globalLayers[lIdx].transform.scaleMode = mode
            changed = true
        }
        if changed {
            projectRevision &+= 1
            syncRenderSnapshot()
        }
    }

    public func updateSource(_ config: VideoSourceConfig) {
        guard let idx = project.sources.firstIndex(where: { $0.id == config.id }) else { return }
        project.sources[idx] = config
        syncAllSources()
        if config.kind == .webcam,
           let camProvider = sourceManager.provider(for: config.id) as? WebcamSourceProvider {
            camProvider.applyHardwareSettings(config.cameraHardware)
        }
    }

    public func removeSource(_ sourceID: UUID) {
        KeychainSecretStore.deleteSourcePassword(for: sourceID)
        deferredNetworkSourceIDs.remove(sourceID)
        project.sources.removeAll { $0.id == sourceID }
        for i in project.presets.indices {
            project.presets[i].layers.removeAll { $0.sourceID == sourceID }
        }
        project.globalLayers.removeAll { $0.sourceID == sourceID }
        syncAllSources()
    }

    public func removeRTMPDestination(_ destinationID: UUID) {
        KeychainSecretStore.deleteRTMPStreamKey(for: destinationID)
        project.rtmpDestinations.removeAll { $0.id == destinationID }
    }

    @discardableResult
    public func rotateLANBroadcastToken() -> String {
        let newToken = lanBroadcaster.regenerateAccessToken()
        KeychainSecretStore.saveLANBroadcastToken(newToken)
        telemetry.lanStreamURL = lanBroadcaster.broadcastURL
        notify("Access token rotated — existing stream connections closed.")
        return newToken
    }

    public func addLayer(using sourceID: UUID, asGlobal: Bool = false) {
        let source = project.sources.first(where: { $0.id == sourceID })
        let sourceName = source?.name ?? "Layer"
        let defaultScale = source.map { Self.defaultScaleMode(for: $0.kind) } ?? .aspectFill
        let layer = SceneLayer(
            name: sourceName,
            sourceID: sourceID,
            isGlobal: asGlobal,
            transform: LayerTransform(
                rect: asGlobal ? .pipTopRight : .pipBottomRight,
                cornerRadius: 18,
                borderWidth: 3,
                borderColor: .accent,
                dropShadow: true,
                scaleMode: defaultScale
            )
        )
        if asGlobal {
            project.globalLayers.append(layer)
        } else if let pIdx = editingPresetIndex {
            project.presets[pIdx].layers.append(layer)
        }
        selectedLayerID = layer.id
    }

    public func removeLayer(_ layerID: UUID) {
        project.globalLayers.removeAll { $0.id == layerID }
        if let pIdx = editingPresetIndex {
            project.presets[pIdx].layers.removeAll { $0.id == layerID }
        }
        if selectedLayerID == layerID {
            selectedLayerID = editingPreset?.layers.first?.id
        }
    }

    public func moveLayer(_ layerID: UUID, direction: Int) {
        guard let pIdx = editingPresetIndex,
              let idx = project.presets[pIdx].layers.firstIndex(where: { $0.id == layerID }) else { return }
        let target = idx + direction
        guard target >= 0 && target < project.presets[pIdx].layers.count else { return }
        project.presets[pIdx].layers.swapAt(idx, target)
    }

    public func applyLayoutTemplate(_ template: LayoutTemplate) {
        guard let pIdx = editingPresetIndex else { return }
        if (template == .presenterBubble || template == .pipBottomRight || template == .pipTopRight),
           project.presets[pIdx].layers.count >= 2 {
            // Ensure presentation/screen/media fills the background (index 0) and webcam sits in the PiP/Bubble (index 1)
            let kind0 = project.sources.first(where: { $0.id == project.presets[pIdx].layers[0].sourceID })?.kind
            let kind1 = project.sources.first(where: { $0.id == project.presets[pIdx].layers[1].sourceID })?.kind
            if kind0 == .webcam, let kind1, kind1 != .webcam {
                project.presets[pIdx].layers.swapAt(0, 1)
            }
        }
        LayoutTemplateEngine.apply(template: template, to: &project.presets[pIdx].layers)
        if project.presets[pIdx].layers.count < 2 && template != .singleFull {
            notify("Add a 2nd source (or click Share Screen) to use \(template.rawValue).")
        }
    }

    /// Adds a 1080p-auto-fitted presentation screen as the background layer (index 0)
    /// and places your webcam cleanly in the Presenter Bubble overlay (index 1).
    public func shareScreenWithPresenterBubble() {
        let screenSrc = addSource(kind: .screenDisplay, name: "Presentation Display", addLayerToCurrentPreset: false)
        guard let pIdx = editingPresetIndex else { return }
        let screenLayer = SceneLayer(name: screenSrc.name, sourceID: screenSrc.id, isVisible: true)
        project.presets[pIdx].layers.insert(screenLayer, at: 0)
        applyLayoutTemplate(.presenterBubble)
        notify("Sharing screen (1080p Smart Fit) with Presenter Bubble.")
    }

    public func isSourceFlippedHorizontal(_ sourceID: UUID) -> Bool {
        if let pIdx = editingPresetIndex,
           let layer = project.presets[pIdx].layers.first(where: { $0.sourceID == sourceID }) {
            return layer.transform.flipHorizontal
        }
        if let global = project.globalLayers.first(where: { $0.sourceID == sourceID }) {
            return global.transform.flipHorizontal
        }
        for preset in project.presets {
            if let layer = preset.layers.first(where: { $0.sourceID == sourceID }) {
                return layer.transform.flipHorizontal
            }
        }
        return false
    }

    public func isSourceFlippedVertical(_ sourceID: UUID) -> Bool {
        if let pIdx = editingPresetIndex,
           let layer = project.presets[pIdx].layers.first(where: { $0.sourceID == sourceID }) {
            return layer.transform.flipVertical
        }
        if let global = project.globalLayers.first(where: { $0.sourceID == sourceID }) {
            return global.transform.flipVertical
        }
        return false
    }

    public func setSourceFlip(_ sourceID: UUID, horizontal: Bool? = nil, vertical: Bool? = nil) {
        for pIdx in project.presets.indices {
            for lIdx in project.presets[pIdx].layers.indices where project.presets[pIdx].layers[lIdx].sourceID == sourceID {
                if let h = horizontal {
                    project.presets[pIdx].layers[lIdx].transform.flipHorizontal = h
                }
                if let v = vertical {
                    project.presets[pIdx].layers[lIdx].transform.flipVertical = v
                }
            }
        }
        for gIdx in project.globalLayers.indices where project.globalLayers[gIdx].sourceID == sourceID {
            if let h = horizontal {
                project.globalLayers[gIdx].transform.flipHorizontal = h
            }
            if let v = vertical {
                project.globalLayers[gIdx].transform.flipVertical = v
            }
        }
    }

    // MARK: - Playlist Controls

    public func playlistProvider(for sourceID: UUID) -> MediaAndPlaylistProvider? {
        sourceManager.provider(for: sourceID) as? MediaAndPlaylistProvider
    }

    public func addPlaylistFiles(to sourceID: UUID, urls: [URL]) {
        guard let idx = project.sources.firstIndex(where: { $0.id == sourceID }) else { return }
        for url in urls {
            let item = PlaylistItem(
                title: url.deletingPathExtension().lastPathComponent,
                filePath: url.path,
                isImage: MediaAndPlaylistProvider.isImagePath(url.path),
                durationSeconds: 6.0
            )
            project.sources[idx].playlist.items.append(item)
        }
        syncAllSources()
    }

    // MARK: - Drawing & Whiteboard Strokes

    public func beginStroke(at point: NormalizedPoint) {
        let stroke = DrawingStroke(
            tool: activeDrawingTool,
            color: activeDrawingColor,
            lineWidth: activeDrawingWidth,
            points: [point]
        )
        if drawTargetWhiteboard, let wbID = activeWhiteboardSourceID {
            project.whiteboardStrokes[wbID, default: []].append(stroke)
            whiteboardRedoStack[wbID] = []
            markThumbnailVisualChanged()
        } else {
            project.overlays.annotationEnabled = true
            project.overlays.annotations.append(stroke)
            annotationRedoStack = []
        }
    }

    public func appendStrokePoint(_ point: NormalizedPoint) {
        if drawTargetWhiteboard, let wbID = activeWhiteboardSourceID {
            guard var strokes = project.whiteboardStrokes[wbID], !strokes.isEmpty else { return }
            strokes[strokes.count - 1].points.append(point)
            project.whiteboardStrokes[wbID] = strokes
        } else {
            guard !project.overlays.annotations.isEmpty else { return }
            project.overlays.annotations[project.overlays.annotations.count - 1].points.append(point)
        }
    }

    public func endStroke() {
        if drawTargetWhiteboard, activeWhiteboardSourceID != nil {
            markThumbnailVisualChanged()
        }
    }

    public func undoStroke() {
        if drawTargetWhiteboard, let wbID = activeWhiteboardSourceID {
            guard var strokes = project.whiteboardStrokes[wbID], let last = strokes.popLast() else { return }
            project.whiteboardStrokes[wbID] = strokes
            whiteboardRedoStack[wbID, default: []].append(last)
            markThumbnailVisualChanged()
        } else {
            guard let last = project.overlays.annotations.popLast() else { return }
            annotationRedoStack.append(last)
        }
    }

    public func redoStroke() {
        if drawTargetWhiteboard, let wbID = activeWhiteboardSourceID {
            guard var redo = whiteboardRedoStack[wbID], let item = redo.popLast() else { return }
            whiteboardRedoStack[wbID] = redo
            project.whiteboardStrokes[wbID, default: []].append(item)
            markThumbnailVisualChanged()
        } else {
            guard let item = annotationRedoStack.popLast() else { return }
            project.overlays.annotations.append(item)
        }
    }

    public func clearStrokes() {
        if drawTargetWhiteboard, let wbID = activeWhiteboardSourceID {
            project.whiteboardStrokes[wbID] = []
            whiteboardRedoStack[wbID] = []
            markThumbnailVisualChanged()
        } else {
            project.overlays.annotations = []
            annotationRedoStack = []
        }
    }

    public func markThumbnailVisualChanged() {
        thumbnailVisualRevision &+= 1
        lastThumbnailVisualChangeTime = CACurrentMediaTime()
        syncRenderSnapshot()
    }

    // MARK: - Audio, Recording, Streaming, Snapshots, Virtual Cam & LAN

    public func syncAudioChannels() {
        audioMixer.updateChannels(project.audioChannels)
        audioMixer.setMasterVolume(masterVolume)
        audioMixer.setMasterMuted(isMasterMuted)

        // Sync Media / Playlist channel gain & mute to all active MediaAndPlaylistProviders
        if let mediaCh = project.audioChannels.first(where: { $0.kind == .mediaAudio }) {
            let anySolo = project.audioChannels.contains(where: { $0.isSolo })
            let effectiveMuted = isMasterMuted || mediaCh.isMuted || (anySolo && !mediaCh.isSolo)
            let effectiveVol = Float(max(0.0, min(2.0, mediaCh.volume * masterVolume)))
            for provider in sourceManager.allProviders() {
                if let mp = provider as? MediaAndPlaylistProvider {
                    mp.isMuted = effectiveMuted
                    mp.volume = effectiveVol
                }
            }
        }
    }

    public func toggleMasterMute() {
        isMasterMuted.toggle()
        audioMixer.setMasterMuted(isMasterMuted)
    }

    public func triggerSoundboardPad(_ pad: SoundboardPad) {
        audioMixer.triggerSoundboardPad(pad)
    }

    public func toggleRecording() {
        if recorder.isRecording {
            Task {
                if let url = await recorder.stopRecording() {
                    isRecording = false
                    isRecordingPaused = false
                    notify("Saved recording: \(url.lastPathComponent)")
                } else {
                    isRecording = false
                    isRecordingPaused = false
                }
            }
        } else {
            do {
                let url = try recorder.startRecording(
                    config: project.recording,
                    resolution: project.resolution,
                    fps: project.frameRate.rawValue
                )
                isRecording = true
                isRecordingPaused = false
                notify("Recording started → \(url.lastPathComponent)")
            } catch {
                notify("Recording failed: \(error.localizedDescription)")
            }
        }
    }

    public func toggleRecordingPause() {
        guard recorder.isRecording else { return }
        if recorder.isPaused {
            recorder.resume()
            isRecordingPaused = false
        } else {
            recorder.pause()
            isRecordingPaused = true
        }
    }

    public func takeSnapshot() {
        let latestPB: CVPixelBuffer? = videoSurfaceBus.latestPixelBuffer(for: .program) ?? {
            snapshotLock.lock()
            defer { snapshotLock.unlock() }
            return lastProgramPixelBuffer
        }()
        let cgImage: CGImage?
        if let latestPB {
            cgImage = compositor.createCGImage(from: latestPB)
        } else {
            cgImage = programCGImage
        }
        guard let cgImage else {
            notify("No live frame available for snapshot.")
            return
        }
        do {
            let url = try SnapshotManager.saveSnapshot(cgImage: cgImage)
            notify("Snapshot saved: \(url.lastPathComponent)")
        } catch {
            notify("Snapshot failed: \(error.localizedDescription)")
        }
    }

    public func toggleStreaming() {
        if rtmpStreamer.isStreaming {
            rtmpStreamer.stopStreaming()
            isStreaming = false
            streamStatuses = rtmpStreamer.statuses()
            notify("Live streaming stopped.")
        } else {
            let enabled = project.rtmpDestinations.filter { $0.enabled && !$0.fullRTMPURL.isEmpty }
            guard !enabled.isEmpty else {
                notify("Add & enable at least one RTMP destination first.")
                return
            }
            do {
                try rtmpStreamer.startStreaming(
                    destinations: enabled,
                    resolution: project.resolution,
                    fps: project.frameRate.rawValue
                )
                isStreaming = true
                notify("Live streaming to \(enabled.count) destination(s).")
            } catch {
                notify("Streaming failed: \(error.localizedDescription)")
            }
        }
    }

    public func toggleLANBroadcast() {
        project.lanBroadcastEnabled.toggle()
        if project.lanBroadcastEnabled {
            let persistedToken = KeychainSecretStore.loadOrCreateLANBroadcastToken()
            lanBroadcaster.start(
                port: project.lanBroadcastPort,
                allowRemoteNetwork: project.lanBroadcastAllowRemoteNetwork,
                accessToken: persistedToken
            )
            telemetry.lanStreamURL = lanBroadcaster.broadcastURL
            let scope = project.lanBroadcastAllowRemoteNetwork ? "LAN" : "Localhost (127.0.0.1)"
            notify("\(scope) token-protected feed active")
        } else {
            lanBroadcaster.stop()
            telemetry.lanStreamURL = nil
            notify("Local/LAN broadcast stopped.")
        }
    }

    public func toggleVirtualCameraBridge() {
        project.virtualCameraEnabled.toggle()
        virtualCamera.isEnabled = project.virtualCameraEnabled
    }

    public func installVirtualCameraExtension() {
        virtualCamera.installExtension()
        virtualCamStatusMessage = virtualCamera.statusMessage
        telemetry.virtualCameraState = virtualCamera.state
    }

    public func uninstallVirtualCameraExtension() {
        virtualCamera.uninstallExtension()
        virtualCamStatusMessage = virtualCamera.statusMessage
        telemetry.virtualCameraState = virtualCamera.state
    }

    public func applyResolution(_ resolution: OutputResolution) {
        project.resolution = resolution
        compositor.configurePixelBufferPool(for: resolution)
        sourceManager.setPreferredCapture(resolution: resolution, fps: project.frameRate.rawValue)
        telemetry.outputWidth = resolution.width
        telemetry.outputHeight = resolution.height
    }

    public func applyFrameRate(_ fps: FrameRateOption) {
        project.frameRate = fps
        sourceManager.setPreferredCapture(resolution: project.resolution, fps: fps.rawValue)
        telemetry.targetFPS = fps.rawValue
        startRenderLoop()
    }

    // MARK: - Project Save / Load

    public func saveProjectQuietly() {
        let diskSafe = project.persistingSecretsToKeychainAndRedactingForDisk()
        if let data = try? ProjectSerializer.encode(diskSafe) {
            try? data.write(to: ProjectSerializer.defaultProjectURL, options: .atomic)
        }
    }

    public func exportProject(to url: URL) throws {
        // Always strip RTMP stream keys, camera passwords, embedded URL credentials,
        // webhooks, and active broadcast flags from shared project exports.
        let shareSafe = project.redactedForExport()
        let data = try ProjectSerializer.encode(shareSafe)
        try data.write(to: url, options: .atomic)
        notify("Project exported (secrets & keys redacted) to \(url.lastPathComponent)")
    }

    public func importProject(from url: URL) throws {
        let data = try Data(contentsOf: url)
        let loaded = try ProjectSerializer.decode(data)
        let (sanitized, deferredNetIDs) = loaded.sanitizedForUntrustedImport()

        lanBroadcaster.stop()
        mcpServer.stop()
        ndiBroadcaster.stop()
        deferredNetworkSourceIDs = deferredNetIDs

        project = sanitized
        applyResolution(project.resolution)
        applyFrameRate(project.frameRate)
        virtualCamera.isEnabled = project.virtualCameraEnabled
        sourceManager.syncSources(project.sources, deferredStartIDs: deferredNetIDs)
        syncAudioChannels()
        updateVirtualAudioRouting()
        hotkeyManager.updateBindings(project.hotkeys)
        compositor.motionDetector.reset()

        if !deferredNetIDs.isEmpty {
            let networkSources = project.sources.filter { deferredNetIDs.contains($0.id) }
            let summaryLines = networkSources.map { src -> String in
                var parts: [String] = []
                if src.kind == .webPage, let web = src.webURL, !web.isEmpty {
                    parts.append("web: \(web)")
                }
                if let stream = src.streamURL, !stream.isEmpty {
                    parts.append("stream: \(stream)")
                }
                if src.kind == .ndiSource, let ndi = src.ndiSourceName, !ndi.isEmpty {
                    parts.append("ndi: \(ndi)")
                }
                if src.kind == .mobileCompanion {
                    parts.append("port \(src.mobilePort)")
                }
                let detail = parts.isEmpty ? "no URL configured" : parts.joined(separator: " | ")
                return "• \(src.name) (\(src.kind.displayName)): \(detail)"
            }.joined(separator: "\n")

            let alert = NSAlert()
            alert.alertStyle = .informational
            alert.messageText = "Imported Project Contains Network Sources"
            alert.informativeText = """
            For security, PrismCam Studio paused \(networkSources.count) network source(s) from "\(sanitized.name)", disabled RTMP destinations, LAN/NDI broadcasting & webhooks, and removed modifier-less hotkeys:

            \(summaryLines)

            Only connect network sources from projects you trust. Paused sources remain paused even after restart until approved.
            """
            alert.addButton(withTitle: "Keep Paused (Recommended)")
            alert.addButton(withTitle: "Connect Network Sources")

            if alert.runModal() == .alertSecondButtonReturn {
                approveImportedNetworkSources(deferredNetIDs)
                notify("Loaded project: \(sanitized.name) (network sources connected)")
            } else {
                notify("Loaded project: \(sanitized.name) (\(networkSources.count) network source(s) kept paused)")
            }
        } else {
            notify("Loaded project: \(sanitized.name)")
        }
    }

    /// Explicitly approves and starts previously paused imported network sources.
    public func approveImportedNetworkSources(_ ids: Set<UUID>) {
        guard !ids.isEmpty else { return }
        for idx in project.sources.indices where ids.contains(project.sources[idx].id) {
            project.sources[idx].requiresConnectionConfirmation = false
        }
        deferredNetworkSourceIDs.subtract(ids)
        syncAllSources()
        for id in ids {
            sourceManager.startProvider(for: id)
        }
    }

    // MARK: - AI Studio Director & Local MCP Integration

    /// Resolves the primary camera/editable layer targeted by AI Studio Director & MCP tools.
    private func resolveAITargetLayerLocation() -> (presetIndex: Int, layerIndex: Int, layer: SceneLayer)? {
        guard let pIdx = editingPresetIndex ?? activePresetIndex,
              project.presets.indices.contains(pIdx) else {
            return nil
        }
        let layers = project.presets[pIdx].layers
        if let selID = selectedLayerID,
           let lIdx = layers.firstIndex(where: { $0.id == selID }) {
            return (pIdx, lIdx, layers[lIdx])
        }
        if let camIdx = layers.firstIndex(where: { layer in
            project.sources.first(where: { $0.id == layer.sourceID })?.kind == .webcam
        }) {
            return (pIdx, camIdx, layers[camIdx])
        }
        guard !layers.isEmpty else { return nil }
        return (pIdx, 0, layers[0])
    }

    public func currentAITargetColorAndHardware() -> (ColorAdjustment, CameraHardwareSettings?) {
        guard let target = resolveAITargetLayerLocation() else {
            return (ColorAdjustment(), nil)
        }
        let hw = project.sources.first(where: { $0.id == target.layer.sourceID })?.cameraHardware
        return (target.layer.color, hw)
    }

    /// Captures a clean, resized vision-ready JPEG of the current live program/camera frame.
    public func captureVisionSnapshotJPEG(maxWidth: Int = 768) -> Data? {
        guard let pb = latestProgramPixelBufferSnapshot() else { return nil }
        guard let cg = compositor.createCGImage(from: pb) else { return nil }
        return AIStudioDirectorClient.encodeVisionJPEG(from: cg, maxWidth: maxWidth)
    }

    public func latestProgramPixelBufferSnapshot() -> CVPixelBuffer? {
        snapshotLock.lock()
        let pb = lastProgramPixelBuffer
        snapshotLock.unlock()
        return pb ?? videoSurfaceBus.latestPixelBuffer(for: .program)
    }

    /// Runs instant, 100% offline Face-Aware Apple Silicon Auto-Tune on the live frame and applies it cleanly.
    @discardableResult
    public func runOnDeviceFaceAwareAutoTune(goal: AIStudioGoal) -> AIStudioLookRecipe? {
        guard let pb = latestProgramPixelBufferSnapshot(),
              let target = resolveAITargetLayerLocation() else {
            notify("No live camera frame available yet to analyze.")
            return nil
        }
        let (recipe, _) = OnDeviceFaceAwareAutoTuner.analyze(
            pixelBuffer: pb,
            currentColor: target.layer.color,
            goal: goal
        )
        applyAILookRecipe(recipe, sourceLabel: "On-Device Auto-Tune")
        return recipe
    }

    /// Safely applies a clamped `AIStudioLookRecipe` (software Metal grading, subtle beauty/blur,
    /// and optional UVC hardware focus/exposure/WB) while preserving a 1-click Undo snapshot.
    public func applyAILookRecipe(_ recipe: AIStudioLookRecipe, sourceLabel: String = "AI Director") {
        guard let target = resolveAITargetLayerLocation() else { return }
        let safe = recipe.clamped()

        if aiUndoSnapshot == nil {
            let srcHW = project.sources.first(where: { $0.id == target.layer.sourceID })?.cameraHardware
            aiUndoSnapshot = AILookUndoSnapshot(
                presetIndex: target.presetIndex,
                layerID: target.layer.id,
                sourceID: target.layer.sourceID,
                color: target.layer.color,
                face: target.layer.faceTracking,
                virtualBG: target.layer.virtualBackground,
                hardware: srcHW
            )
        }
        isComparingOriginalLook = false

        var updatedLayer = project.presets[target.presetIndex].layers[target.layerIndex]
        updatedLayer.color = safe.applied(to: updatedLayer.color)
        if let skin = safe.skinSmoothing, skin >= 0.02 {
            if updatedLayer.faceTracking.faceEffect == .none || updatedLayer.faceTracking.faceEffect == .studioBeauty {
                updatedLayer.faceTracking.faceEffect = .studioBeauty
                updatedLayer.faceTracking.beautyStrength = skin
            }
        }
        if let blur = safe.backgroundBlurRadius, blur >= 1.0 {
            updatedLayer.virtualBackground.mode = .blur
            updatedLayer.virtualBackground.blurRadius = blur
        }
        project.presets[target.presetIndex].layers[target.layerIndex] = updatedLayer

        if let sIdx = project.sources.firstIndex(where: { $0.id == target.layer.sourceID }),
           project.sources[sIdx].kind == .webcam {
            var hwChanged = false
            var hw = project.sources[sIdx].cameraHardware
            if let lockAF = safe.lockAutoFocus {
                hw.autoFocus = !lockAF
                hwChanged = true
            }
            if let ev = safe.cameraExposureBias {
                hw.autoExposure = false
                hw.exposureBias = ev
                hwChanged = true
            }
            if let wb = safe.cameraWhiteBalanceKelvin {
                hw.autoWhiteBalance = false
                hw.whiteBalanceKelvin = wb
                hwChanged = true
            }
            if hwChanged {
                project.sources[sIdx].cameraHardware = hw
                if let camProvider = sourceManager.provider(for: project.sources[sIdx].id) as? WebcamSourceProvider {
                    camProvider.applyHardwareSettings(hw)
                }
            }
        }

        aiAppliedLookBackup = (updatedLayer.color, updatedLayer.faceTracking, updatedLayer.virtualBackground)
        lastAIRecipe = safe
        canRevertAILook = true
        notify("\(sourceLabel): \(safe.summary)")
    }

    /// Toggles live Before / After comparison on the real video feed without losing the AI look.
    public func setCompareOriginalLook(_ showOriginal: Bool) {
        guard let snap = aiUndoSnapshot,
              project.presets.indices.contains(snap.presetIndex),
              let lIdx = project.presets[snap.presetIndex].layers.firstIndex(where: { $0.id == snap.layerID }) else {
            return
        }
        if showOriginal && !isComparingOriginalLook {
            let cur = project.presets[snap.presetIndex].layers[lIdx]
            aiAppliedLookBackup = (cur.color, cur.faceTracking, cur.virtualBackground)
            project.presets[snap.presetIndex].layers[lIdx].color = snap.color
            project.presets[snap.presetIndex].layers[lIdx].faceTracking = snap.face
            project.presets[snap.presetIndex].layers[lIdx].virtualBackground = snap.virtualBG
            isComparingOriginalLook = true
        } else if !showOriginal && isComparingOriginalLook, let applied = aiAppliedLookBackup {
            project.presets[snap.presetIndex].layers[lIdx].color = applied.color
            project.presets[snap.presetIndex].layers[lIdx].faceTracking = applied.face
            project.presets[snap.presetIndex].layers[lIdx].virtualBackground = applied.virtualBG
            isComparingOriginalLook = false
        }
    }

    /// Restores the exact pre-AI color, beauty, virtual background, and camera hardware settings.
    public func revertAILookRecipe() {
        guard let snap = aiUndoSnapshot else { return }
        if project.presets.indices.contains(snap.presetIndex),
           let lIdx = project.presets[snap.presetIndex].layers.firstIndex(where: { $0.id == snap.layerID }) {
            project.presets[snap.presetIndex].layers[lIdx].color = snap.color
            project.presets[snap.presetIndex].layers[lIdx].faceTracking = snap.face
            project.presets[snap.presetIndex].layers[lIdx].virtualBackground = snap.virtualBG
        }
        if let hw = snap.hardware,
           let sIdx = project.sources.firstIndex(where: { $0.id == snap.sourceID }) {
            project.sources[sIdx].cameraHardware = hw
            if let camProvider = sourceManager.provider(for: snap.sourceID) as? WebcamSourceProvider {
                camProvider.applyHardwareSettings(hw)
            }
        }
        aiUndoSnapshot = nil
        aiAppliedLookBackup = nil
        isComparingOriginalLook = false
        canRevertAILook = false
        notify("Restored original picture settings.")
    }

    public func setMCPServerEnabled(_ enabled: Bool) {
        project.mcpServerEnabled = enabled
        if enabled {
            configureMCPServerHandlers()
            mcpServer.start(port: project.mcpServerPort)
            notify("Starting Local AI Bridge (MCP) on 127.0.0.1:\(project.mcpServerPort)…")
        } else {
            mcpIdleClearTask?.cancel()
            mcpIdleClearTask = nil
            mcpServer.stop()
            isMCPServerRunning = false
            activeMCPClientName = nil
            notify("Local AI Bridge (MCP) stopped.")
        }
        saveProjectQuietly()
    }

    public func disconnectActiveMCPSessions() {
        mcpIdleClearTask?.cancel()
        mcpIdleClearTask = nil
        mcpServer.disconnectAllSessions()
        activeMCPClientName = nil
        notify("Disconnected active AI (MCP) session — next client will require approval.")
    }

    /// Revokes idle MCP sessions and clears the toolbar "AI: <App>" indicator cleanly after 5 minutes
    /// of inactivity (for example after Claude Desktop or Antigravity quits) so no background session
    /// can ever remain silently approved once the toolbar indicator disappears.
    private func scheduleMCPActivePillIdleClear() {
        mcpIdleClearTask?.cancel()
        mcpIdleClearTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 300_000_000_000)
            guard !Task.isCancelled, let self else { return }
            self.mcpServer.disconnectAllSessions()
            self.activeMCPClientName = nil
        }
    }

    /// Safely adds or updates ONLY the `"prismcam-studio"` entry inside Claude Desktop's config
    /// after explicit user confirmation — storing zero plaintext tokens (auth reads from macOS Keychain).
    public func installIntoClaudeDesktopConfig() {
        let configDir = URL(fileURLWithPath: NSHomeDirectory())
            .appendingPathComponent("Library/Application Support/Claude", isDirectory: true)
        let configURL = configDir.appendingPathComponent("claude_desktop_config.json")
        let execPath = Bundle.main.executableURL?.path ?? "/Applications/PrismCam Studio.app/Contents/MacOS/PrismCam Studio"
        let args: [String] = project.mcpServerPort == LocalMCPServer.defaultPort
            ? ["--mcp-bridge"]
            : ["--mcp-bridge", "--mcp-port", "\(project.mcpServerPort)"]

        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = "Connect PrismCam Studio to Claude Desktop?"
        alert.informativeText = """
        This adds a "prismcam-studio" MCP entry to:
        \(configURL.path)

        Zero secrets or tokens are written to the file — PrismCam authenticates locally via macOS Keychain over 127.0.0.1 only when Local AI Bridge is enabled.
        """
        alert.addButton(withTitle: "Connect Claude Desktop")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return }

        do {
            try FileManager.default.createDirectory(at: configDir, withIntermediateDirectories: true)
            let resolvedURL = configURL.resolvingSymlinksInPath()
            var root: [String: Any] = [:]
            if FileManager.default.fileExists(atPath: resolvedURL.path) {
                let existing = try Data(contentsOf: resolvedURL)
                if !existing.isEmpty {
                    guard let parsed = try JSONSerialization.jsonObject(with: existing) as? [String: Any] else {
                        notify("Claude Desktop config is not a JSON object — left untouched to protect your settings.")
                        return
                    }
                    root = parsed
                }
                // Preserve a backup copy before modifying
                let backupURL = resolvedURL.appendingPathExtension("prismcam.bak")
                try? existing.write(to: backupURL, options: .atomic)
            }
            var servers = root["mcpServers"] as? [String: Any] ?? [:]
            servers["prismcam-studio"] = [
                "command": execPath,
                "args": args
            ]
            root["mcpServers"] = servers
            let outData = try JSONSerialization.data(withJSONObject: root, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
            try outData.write(to: resolvedURL, options: .atomic)
            if !project.mcpServerEnabled {
                setMCPServerEnabled(true)
            }
            notify("Connected! Restart Claude Desktop once, then say \"Optimize my PrismCam\".")
        } catch {
            notify("Could not safely parse/update Claude Desktop config (file left untouched): \(error.localizedDescription)")
        }
    }

    private func configureMCPServerHandlers() {
        mcpServer.onRunningStateChanged = { [weak self] running in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.isMCPServerRunning = running
                if !running {
                    self.activeMCPClientName = nil
                    if self.project.mcpServerEnabled, let err = self.mcpServer.lastError, !err.isEmpty {
                        self.notify("Local AI Bridge failed to bind port \(self.project.mcpServerPort): \(err)")
                    }
                }
            }
        }
        mcpServer.onActiveSessionChanged = { [weak self] session in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.activeMCPClientName = session?.clientName
                if session != nil {
                    self.scheduleMCPActivePillIdleClear()
                } else {
                    self.mcpIdleClearTask?.cancel()
                    self.mcpIdleClearTask = nil
                }
            }
        }
        mcpServer.onActivity = { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if self.activeMCPClientName == nil, let live = self.mcpServer.activeClientSession {
                    self.activeMCPClientName = live.clientName
                }
                if self.activeMCPClientName != nil {
                    self.scheduleMCPActivePillIdleClear()
                }
            }
        }
        mcpServer.onApproveSession = { [weak self] info in
            guard let engine = self else { return false }
            return await MainActor.run {
                NSApp.activate(ignoringOtherApps: true)
                let alert = NSAlert()
                alert.alertStyle = .warning
                alert.messageText = "Allow \"\(info.clientName)\" to control PrismCam Studio?"
                let pidLine = info.parentPID > 0 ? " (PID \(info.parentPID))" : ""
                let sourceNote = info.isKernelVerifiedPeer
                    ? "Verified via macOS kernel Unix socket peer inspection:"
                    : "Unverified direct TCP connection (process identity unavailable):"
                alert.informativeText = """
                \(sourceNote)
                • App: \(info.clientName)\(pidLine)
                • Path: \(info.clientPath)
                • Signature: \(info.signingIdentity)

                While connected, it can capture snapshots of your full program output (including any shared screen), tune picture & camera settings, and switch presets until you disconnect or turn off Local AI Bridge.
                """
                // Default button (Return) is strictly "Deny"; "Allow for This Session" has no key equivalent
                // so accidental Return/Escape keypresses can never approve a connection.
                let denyBtn = alert.addButton(withTitle: "Deny")
                denyBtn.keyEquivalent = "\r"
                let allowBtn = alert.addButton(withTitle: "Allow for This Session")
                allowBtn.keyEquivalent = ""
                let approved = alert.runModal() == .alertSecondButtonReturn
                if approved {
                    engine.notify("AI client approved: \(info.clientName)")
                } else {
                    engine.notify("Blocked MCP connection from \(info.clientName) for this session (toggle Local AI Bridge off/on to reset).")
                }
                return approved
            }
        }
        mcpServer.configure(handlers: LocalMCPServer.ToolHandlers(
            captureSnapshotJPEG: { [weak self] in
                guard let engine = self else { return nil }
                return await MainActor.run {
                    engine.mcpSnapshotPulseActive = true
                    Task { @MainActor [weak engine] in
                        try? await Task.sleep(nanoseconds: 1_500_000_000)
                        engine?.mcpSnapshotPulseActive = false
                    }
                    let who = engine.activeMCPClientName ?? "AI Studio Director"
                    engine.notify("\(who) (MCP) captured a live program snapshot.")
                    return engine.captureVisionSnapshotJPEG(maxWidth: 768)
                }
            },
            getPictureStateJSON: { [weak self] in
                guard let engine = self else { return [:] }
                return await MainActor.run {
                    let target = engine.resolveAITargetLayerLocation()
                    let c = target?.layer.color ?? ColorAdjustment()
                    let f = target?.layer.faceTracking ?? FaceTrackingConfig()
                    let bg = target?.layer.virtualBackground ?? VirtualBackgroundConfig()
                    let hw = target.flatMap { loc in
                        engine.project.sources.first(where: { $0.id == loc.layer.sourceID })?.cameraHardware
                    }
                    return [
                        "activePreset": engine.activePreset?.name ?? "",
                        "availablePresets": engine.project.presets.map { ["id": $0.id.uuidString, "name": $0.name] },
                        "resolution": "\(engine.project.resolution.width)x\(engine.project.resolution.height)",
                        "fps": engine.project.frameRate.rawValue,
                        "color": [
                            "exposure": c.exposure,
                            "brightness": c.brightness,
                            "contrast": c.contrast,
                            "saturation": c.saturation,
                            "gamma": c.gamma,
                            "temperature": c.temperature,
                            "tint": c.tint,
                            "sharpness": c.sharpness,
                            "vignette": c.vignette
                        ],
                        "studioPolish": [
                            "faceEffect": f.faceEffect.rawValue,
                            "skinSmoothing": f.faceEffect == .studioBeauty ? f.beautyStrength : 0.0,
                            "autoFraming": f.autoFraming,
                            "virtualBackgroundMode": bg.mode.rawValue,
                            "backgroundBlurRadius": bg.blurRadius
                        ],
                        "cameraHardware": hw.map {
                            [
                                "autoExposure": $0.autoExposure,
                                "exposureBias": $0.exposureBias,
                                "autoWhiteBalance": $0.autoWhiteBalance,
                                "whiteBalanceKelvin": $0.whiteBalanceKelvin,
                                "autoFocus": $0.autoFocus
                            ]
                        } ?? [:]
                    ]
                }
            },
            applyPictureLook: { [weak self] recipe in
                guard let engine = self else { return ["ok": false] }
                return await MainActor.run {
                    engine.applyAILookRecipe(recipe, sourceLabel: "MCP AI Director")
                    return [
                        "ok": true,
                        "appliedSummary": recipe.summary,
                        "coachingTips": recipe.coachingTips
                    ]
                }
            },
            switchPreset: { [weak self] query in
                guard let engine = self else { return ["ok": false] }
                return await MainActor.run {
                    let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
                    if let match = engine.project.presets.first(where: {
                        $0.id.uuidString.caseInsensitiveCompare(trimmed) == .orderedSame ||
                        $0.name.localizedCaseInsensitiveContains(trimmed)
                    }) {
                        engine.selectPreset(match.id)
                        return ["ok": true, "activePreset": match.name]
                    }
                    return ["ok": false, "error": "No scene preset matching '\(trimmed)'"]
                }
            }
        ))
    }

    public func notify(_ message: String) {
        lastNotification = message
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 4_000_000_000)
            if self?.lastNotification == message {
                self?.lastNotification = nil
            }
        }
    }

    // MARK: - Clean Feed Popout Window

    public func toggleCleanFeedWindow<Content: View>(@ViewBuilder content: () -> Content) {
        if let existing = cleanFeedWindowController {
            existing.close()
            cleanFeedWindowController = nil
            isCleanFeedWindowOpen = false
            return
        }
        let hosting = NSHostingController(rootView: content())
        let window = NSWindow(contentViewController: hosting)
        window.title = "PrismCam Studio — Clean Program Feed"
        window.setContentSize(NSSize(width: 960, height: 540))
        window.styleMask = [.titled, .closable, .resizable, .miniaturizable]
        window.backgroundColor = .black
        window.isReleasedWhenClosed = false
        let controller = NSWindowController(window: window)
        controller.showWindow(nil)
        cleanFeedWindowController = controller
        isCleanFeedWindowOpen = true
    }

    // MARK: - Hotkey Dispatcher

    public func performHotkeyAction(_ action: HotkeyAction) {
        switch action {
        case .switchPreset1: switchPresetByIndex(0)
        case .switchPreset2: switchPresetByIndex(1)
        case .switchPreset3: switchPresetByIndex(2)
        case .switchPreset4: switchPresetByIndex(3)
        case .switchPreset5: switchPresetByIndex(4)
        case .switchPreset6: switchPresetByIndex(5)
        case .triggerTransition: triggerStudioTransition()
        case .toggleRecording: toggleRecording()
        case .toggleStreaming: toggleStreaming()
        case .takeSnapshot: takeSnapshot()
        case .toggleMuteMaster: toggleMasterMute()
        case .toggleLowerThird: project.overlays.lowerThird.enabled.toggle()
        case .toggleAnnotation: project.overlays.annotationEnabled.toggle()
        case .toggleVirtualBG:
            guard let pIdx = editingPresetIndex,
                  let lID = selectedLayerID ?? project.presets[pIdx].layers.first?.id,
                  let lIdx = project.presets[pIdx].layers.firstIndex(where: { $0.id == lID }) else { return }
            let cur = project.presets[pIdx].layers[lIdx].virtualBackground.mode
            project.presets[pIdx].layers[lIdx].virtualBackground.mode = (cur == .off) ? .blur : .off
        }
    }

    private func switchPresetByIndex(_ index: Int) {
        guard project.presets.indices.contains(index) else { return }
        selectPreset(project.presets[index].id)
    }

    // MARK: - High-Performance Frame-Driven & Fused Metal Render Loop

    private func startRenderLoop() {
        let fps = max(15, project.frameRate.rawValue)
        renderQueue.async { [weak self] in
            self?.configureRenderTimerOnRenderQueue(standby: false, fps: fps)
        }
    }

    private nonisolated func configureRenderTimerOnRenderQueue(standby: Bool, fps: Int) {
        guard !isShuttingDown else { return }
        if renderTimer != nil && isRenderTimerStandby == standby && (standby || activeTimerFPS == fps) {
            return
        }
        renderTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(flags: standby ? [] : .strict, queue: renderQueue)
        if standby {
            // True idle standby: 1 Hz lightweight poll with generous coalescing leeway (~0% CPU / wakeups)
            timer.schedule(deadline: .now() + .seconds(1), repeating: .seconds(1), leeway: .milliseconds(250))
        } else {
            let intervalNanos = UInt64(1_000_000_000 / max(15, fps))
            timer.schedule(deadline: .now(), repeating: .nanoseconds(Int(intervalNanos)), leeway: .milliseconds(2))
        }
        timer.setEventHandler { [weak self] in
            self?.renderTickOnRenderQueue(isTimerTick: true)
        }
        renderTimer = timer
        isRenderTimerStandby = standby
        activeTimerFPS = fps
        timer.resume()
    }

    private nonisolated func scheduleFrameDrivenTick() {
        renderQueue.async { [weak self] in
            guard let self, !self.isShuttingDown else { return }
            let snap = self.readRenderSnapshot()
            let shouldPresent = snap.isMainWindowVisible || snap.isCleanFeedWindowOpen
            let wantsVCam = snap.project.virtualCameraEnabled && self.virtualCamera.shouldPublishFrames
            let needsSteady = self.recorder.isRecording || self.rtmpStreamer.isStreaming ||
                (snap.project.ndiOutputEnabled && self.ndiBroadcaster.isSending) ||
                (snap.project.lanBroadcastEnabled && self.lanBroadcaster.wantsFrameNow)
            if !shouldPresent && !wantsVCam && !needsSteady && !snap.project.motionDetection.enabled {
                return
            }
            if self.isRenderTimerStandby {
                self.configureRenderTimerOnRenderQueue(standby: false, fps: max(15, snap.project.frameRate.rawValue))
            }
            let minInterval = 0.85 / Double(max(15, snap.project.frameRate.rawValue))
            let now = CACurrentMediaTime()
            if now - self.lastRenderDispatchTime < minInterval {
                return
            }
            self.renderTickOnRenderQueue(isTimerTick: false)
        }
    }

    /// Executes PrismCam Studio's 3-tier Apple Silicon pipeline directly on `renderQueue`:
    /// - Tier 0: Zero-copy raw camera `IOSurface` passthrough (0% GPU shader work)
    /// - Tier 1: Custom fused TBDR Metal uber-shader (`MetalFastCompositor`, 0% CoreImage, async double-buffered)
    /// - Tier 2: Full CoreImage + Vision AI fallback (Face Tracking, Transitions, Media, Whiteboards, Motion)
    private nonisolated func renderTickOnRenderQueue(isTimerTick: Bool) {
        guard !isRenderingFrame else { return }
        isRenderingFrame = true
        defer { isRenderingFrame = false }

        let tickStart = CACurrentMediaTime()
        let elapsed = tickStart - startTime
        let snap = readRenderSnapshot()
        let project = snap.project

        guard let programPreset = snap.activePreset else { return }

        // Advance countdown/stopwatch timers locally on renderQueue, syncing UI at ~4 Hz only when running.
        let dt = max(0, min(0.25, tickStart - lastTimerTick))
        lastTimerTick = tickStart
        var overlays = project.overlays
        if snap.clockUserRevision != localClockRevision {
            localClockRevision = snap.clockUserRevision
            localCountdownRemaining = overlays.clock.countdownRemainingSeconds
            localStopwatchElapsed = overlays.clock.stopwatchElapsedSeconds
            localTimerRunning = overlays.clock.isTimerRunning
        }
        if localTimerRunning {
            var finishedCountdown = false
            switch overlays.clock.mode {
            case .countdown:
                localCountdownRemaining = max(0, localCountdownRemaining - dt)
                if localCountdownRemaining <= 0 {
                    localTimerRunning = false
                    finishedCountdown = true
                }
            case .stopwatch:
                localStopwatchElapsed += dt
            default:
                break
            }
            overlays.clock.countdownRemainingSeconds = localCountdownRemaining
            overlays.clock.stopwatchElapsedSeconds = localStopwatchElapsed
            overlays.clock.isTimerRunning = localTimerRunning

            if finishedCountdown || (tickStart - lastClockSyncTime) >= 0.25 {
                lastClockSyncTime = tickStart
                let rem = localCountdownRemaining
                let sw = localStopwatchElapsed
                let running = localTimerRunning
                let expectedRev = localClockRevision
                Task { @MainActor [weak self] in
                    guard let self, self.clockUserRevision == expectedRev else { return }
                    self.isSyncingClockFromRenderLoop = true
                    self.project.overlays.clock.countdownRemainingSeconds = rem
                    self.project.overlays.clock.stopwatchElapsedSeconds = sw
                    self.project.overlays.clock.isTimerRunning = running
                    self.isSyncingClockFromRenderLoop = false
                }
            }
        }

        // Advance scene transition progress locally; only notify UI at ~15 Hz or on completion.
        var activeTransition = snap.transitionState
        if activeTransition.isActive {
            let dur = max(0.05, project.transitionDuration)
            let p = min(1.0, (tickStart - snap.transitionStartTime) / dur)
            activeTransition.progress = p
            let didFinish = p >= 1.0
            if didFinish {
                activeTransition.isActive = false
            }
            if didFinish || (tickStart - lastTransitionUIUpdate) >= 0.066 {
                lastTransitionUIUpdate = tickStart
                let updatedTransition = activeTransition
                Task { @MainActor [weak self] in
                    guard let self, self.transitionState.isActive else { return }
                    self.transitionState.progress = updatedTransition.progress
                    if didFinish {
                        self.transitionState.isActive = false
                    }
                }
            }
        }

        let needsSteadyOutput = recorder.isRecording || rtmpStreamer.isStreaming ||
            (project.ndiOutputEnabled && ndiBroadcaster.isSending) ||
            (project.lanBroadcastEnabled && lanBroadcaster.wantsFrameNow)
        let shouldPresentDisplay = snap.isMainWindowVisible || snap.isCleanFeedWindowOpen
        let wantsVirtualCam = project.virtualCameraEnabled && virtualCamera.shouldPublishFrames

        // Dynamic Consumer-Matched Canvas Resolution:
        // When canvas is >1080p (e.g. 4K/1440p) and autoMatchOutputResolution is ON, render at 1080p during
        // preview-only or <=1080p video calls (~4x lower IOSurface memory), automatically jumping to full
        // configured resolution for Recording, RTMP, NDI, Clean Feed, or 4K virtual-camera consumers.
        let needsFullResolution = recorder.isRecording || rtmpStreamer.isStreaming ||
            (project.ndiOutputEnabled && ndiBroadcaster.isSending) ||
            snap.isCleanFeedWindowOpen
        let consumerDims: (width: Int, height: Int)? = wantsVirtualCam
            ? (virtualCamera.activeConsumerDimensions ?? (Int(project.resolution.size.width), Int(project.resolution.size.height)))
            : nil
        let canvasSize = StudioProject.resolveEffectiveCanvasSize(
            configured: project.resolution.size,
            autoMatch: project.autoMatchOutputResolution,
            needsFullResolution: needsFullResolution,
            consumerDimensions: consumerDims
        )

        let sourcesByID = snap.sourcesByID
        let srcMgr = self.sourceManager
        let visibleLayers = (programPreset.layers + project.globalLayers).filter {
            $0.isVisible && $0.transform.opacity > 0.001
        }

        // Duplicate-frame gate on wall-clock timer ticks: if all active sources are frame-driven
        // (webcam/screen) and no new frame arrived + no animations/recording/streaming/VCam clients,
        // skip redundant GPU work completely!
        let hasAnimatedOverlay = overlays.clock.enabled ||
            overlays.textItems.contains(where: { $0.enabled && $0.isScrollingTicker }) ||
            overlays.lowerThird.enabled
        let previewVisibleLayers: [SceneLayer]
        if snap.isMainWindowVisible && project.studioModeEnabled, let previewPreset = snap.previewPreset {
            previewVisibleLayers = (previewPreset.layers + project.globalLayers).filter {
                $0.isVisible && $0.transform.opacity > 0.001
            }
        } else {
            previewVisibleLayers = []
        }

        let trackedLayers = previewVisibleLayers.isEmpty ? visibleLayers : (visibleLayers + previewVisibleLayers)
        let allSourcesHaveSequences = !trackedLayers.isEmpty && trackedLayers.allSatisfy { layer in
            guard let kind = sourcesByID[layer.sourceID]?.kind else { return false }
            return kind == .webcam || kind == .screenDisplay || kind == .appWindow || kind == .screenRegion
        }
        var seqHash: UInt64 = 1469598103934665603
        for layer in trackedLayers {
            let seq = srcMgr.frameSequence(for: layer.sourceID)
            seqHash ^= seq
            seqHash &*= 1099511628211
        }

        if wasAnyWindowVisible && !shouldPresentDisplay {
            videoSurfaceBus.releaseHiddenBuffers()
            compositor.trimMemory(clearAllPools: !wantsVirtualCam && !needsSteadyOutput)
            lastMemoryTrimTime = tickStart
        }
        wasAnyWindowVisible = shouldPresentDisplay

        if (tickStart - lastMemoryTrimTime) >= 30.0 {
            lastMemoryTrimTime = tickStart
            compositor.trimMemory(clearAllPools: false)
        }

        if isTimerTick && allSourcesHaveSequences && !activeTransition.isActive && !hasAnimatedOverlay && !needsSteadyOutput {
            let sameFrame = (seqHash == lastRenderedSourceSeqHash && snap.projectRevision == lastRenderedProjectRevision)
            let recentlyRendered = (tickStart - lastRenderDispatchTime) < 0.45
            if sameFrame && recentlyRendered {
                // Still keep audio meters & telemetry alive without burning GPU on a duplicate frame.
                updateMetersAndTelemetryOnRenderQueue(tickStart: tickStart, snap: snap, renderMs: 0, countedFrame: false)
                return
            }
        }

        // If window is hidden AND no output consumer (VCam/Rec/RTMP/NDI/LAN/Motion) is active, drop to 1 Hz standby sleep!
        if !shouldPresentDisplay && !wantsVirtualCam && !needsSteadyOutput && !project.motionDetection.enabled {
            configureRenderTimerOnRenderQueue(standby: true, fps: max(15, project.frameRate.rawValue))
            return
        } else if isRenderTimerStandby {
            configureRenderTimerOnRenderQueue(standby: false, fps: max(15, project.frameRate.rawValue))
        }

        lastRenderDispatchTime = tickStart
        lastRenderedSourceSeqHash = seqHash
        lastRenderedProjectRevision = snap.projectRevision

        let fps = project.frameRate.rawValue
        let publishBuffer: (CVPixelBuffer, CMTime) -> Void = { [weak self] pixelBuffer, mediaPTS in
            guard let self else { return }
            let hostPTS = CMClockGetTime(CMClockGetHostTimeClock())

            self.snapshotLock.lock()
            self.lastProgramPixelBuffer = pixelBuffer
            self.snapshotLock.unlock()

            // 1. Zero-Copy Hardware Viewport Display (skipped when window & clean feed are occluded)
            if shouldPresentDisplay {
                self.videoSurfaceBus.enqueue(pixelBuffer: pixelBuffer, channel: .program, presentationTime: hostPTS)
            }

            // 2. Zero-Copy CoreMediaIO Virtual Camera Sink Stream
            if wantsVirtualCam {
                self.virtualCamera.publishFrame(pixelBuffer, fps: fps)
            }

            // 3. 4K60 VideoToolbox Hardware Recorder
            if self.recorder.isRecording && !self.recorder.isPaused {
                self.recorder.appendVideoFrame(pixelBuffer, presentationTime: mediaPTS)
            }

            // 4. Multi-RTMP Hardware Streamer
            if self.rtmpStreamer.isStreaming {
                self.rtmpStreamer.pushVideoFrame(pixelBuffer)
            }

            // 5. Dynamic NDI® Network Output
            if project.ndiOutputEnabled && self.ndiBroadcaster.isSending {
                self.ndiBroadcaster.pushFrame(pixelBuffer, fps: fps)
            }

            // 6. On-demand LAN MJPEG Broadcast (0 CPU when no viewers / browser extension polling)
            if project.lanBroadcastEnabled && self.lanBroadcaster.wantsFrameNow {
                if let cg = self.compositor.createCGImage(from: pixelBuffer) {
                    self.lanBroadcaster.pushFrame(cgImage: cg)
                }
            }
        }

        let mediaPTS = CMTime(seconds: elapsed, preferredTimescale: 600)

        // Check eligibility for Tier 0 (Zero-Copy Raw Passthrough) or Tier 1 (Custom Fused TBDR Metal)
        var fastInputs: [MetalFastCompositor.FastLayerInput]? = nil
        if compositor.fastMetal.isAvailable && !activeTransition.isActive && !project.motionDetection.enabled && !visibleLayers.isEmpty {
            var collected: [MetalFastCompositor.FastLayerInput] = []
            collected.reserveCapacity(visibleLayers.count)
            var allEligible = true
            for layer in visibleLayers {
                let cfg = sourcesByID[layer.sourceID]
                guard MetalFastCompositor.canRenderFast(layer: layer, sourceConfig: cfg),
                      let pb = srcMgr.pixelBuffer(for: layer.sourceID),
                      MetalFastCompositor.supportsPixelFormat(CVPixelBufferGetPixelFormatType(pb)) else {
                    allEligible = false
                    break
                }
                let vbgMatte: VirtualBackgroundProcessor.FastMatteInput?
                if layer.virtualBackground.mode != .off {
                    vbgMatte = compositor.virtualBG.prepareFastMatte(
                        for: pb,
                        config: layer.virtualBackground,
                        layerID: layer.id,
                        canvasSize: canvasSize
                    )
                } else {
                    vbgMatte = nil
                }
                collected.append(
                    MetalFastCompositor.FastLayerInput(
                        layer: layer,
                        pixelBuffer: pb,
                        hardwareSettings: cfg?.kind == .webcam ? cfg?.cameraHardware : nil,
                        virtualBGMatte: vbgMatte
                    )
                )
            }
            if allEligible {
                fastInputs = collected
            }
        }

        let requiresBGRAForConsumers =
            (wantsVirtualCam && !virtualCamera.supportsNV12Output) ||
            (project.ndiOutputEnabled && ndiBroadcaster.isSending) ||
            (recorder.isRecording && project.recording.codec == .proRes422)
        let preferredOutputFormat: MetalFastCompositor.OutputPixelFormat =
            requiresBGRAForConsumers ? .bgra32 : .nv12VideoRange

        var usedFastPath = false
        if let fastInputs {
            let hasVisibleOverlay = compositor.overlayRenderer.hasActiveOverlay(overlays, elapsedTime: elapsed)

            // TIER 0: Pure Zero-Copy Direct Camera Passthrough (0% GPU shader work!)
            // Applies when 1 clean unmodified layer has no overlays, no Virtual BG, and matches active consumers.
            if fastInputs.count == 1, !hasVisibleOverlay {
                let item = fastInputs[0]
                let t = item.layer.transform
                let hw = item.hardwareSettings
                let hasHWTrim = hw.map { (!$0.autoExposure && abs($0.exposureBias) > 0.005) || (!$0.autoWhiteBalance && abs($0.whiteBalanceKelvin - 5200.0) > 10.0) } ?? false
                let isCleanFullScreen =
                    abs(t.rect.x) <= 0.001 && abs(t.rect.y) <= 0.001 &&
                    abs(t.rect.width - 1.0) <= 0.001 && abs(t.rect.height - 1.0) <= 0.001 &&
                    t.opacity >= 0.999 && !t.flipHorizontal && !t.flipVertical &&
                    t.zoom <= 1.001 && t.cornerRadius <= 0.5 && t.borderWidth <= 0.4 &&
                    abs(t.rotationDegrees) <= 0.01 &&
                    t.crop.left <= 0.0005 && t.crop.right <= 0.0005 && t.crop.top <= 0.0005 && t.crop.bottom <= 0.0005 &&
                    item.layer.color.isIdentity && !item.layer.chromaKey.enabled &&
                    item.layer.virtualBackground.mode == .off && !hasHWTrim

                let rawPB = item.pixelBuffer
                let rawFmt = CVPixelBufferGetPixelFormatType(rawPB)
                let rawIsBGRA = (rawFmt == kCVPixelFormatType_32BGRA)
                let rawIsNV12 = (rawFmt == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange || rawFmt == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange)
                let rawMatchesCanvas = CVPixelBufferGetWidth(rawPB) == Int(canvasSize.width) &&
                    CVPixelBufferGetHeight(rawPB) == Int(canvasSize.height)
                let scaleMatchesRaw = (t.scaleMode == .aspectFit) || rawMatchesCanvas
                let rawCompatibleWithVCam = !wantsVirtualCam || (rawMatchesCanvas && (rawIsBGRA || (rawIsNV12 && virtualCamera.supportsNV12Output)))
                let rawCompatibleWithSteady = !needsSteadyOutput || (rawMatchesCanvas && (rawIsBGRA || (rawIsNV12 && !requiresBGRAForConsumers)))

                if isCleanFullScreen && scaleMatchesRaw && rawCompatibleWithVCam && rawCompatibleWithSteady {
                    publishBuffer(rawPB, mediaPTS)
                    usedFastPath = true
                }
            }

            // TIER 1: Custom Fused Apple Silicon TBDR Metal Uber-Shader (FP16 + Function Constants + NV12/BGRA, 0% CoreImage!)
            // Rasterizes overlays lazily ONLY after acquiring a free GPU slot (zero wasted CPU work on dropped frames).
            if !usedFastPath {
                usedFastPath = compositor.fastMetal.renderAsync(
                    layers: fastInputs,
                    backgroundColor: programPreset.backgroundColor,
                    overlayCGImage: nil,
                    overlayPixelBufferProvider: hasVisibleOverlay ? { [overlayRenderer = compositor.overlayRenderer] in
                        guard let lease = overlayRenderer.renderOverlaysPixelBufferWithLease(
                            overlays,
                            size: canvasSize,
                            elapsedTime: elapsed
                        ) else {
                            return nil
                        }
                        return (lease.pixelBuffer, { lease.release() })
                    } : nil,
                    canvasSize: canvasSize,
                    outputFormat: preferredOutputFormat
                ) { renderedPB in
                    publishBuffer(renderedPB, mediaPTS)
                }
            }
        }

        // TIER 2: Full CoreImage + Vision AI Fallback (Virtual BG, Face Tracking, Transitions, Media, Motion)
        if !usedFastPath {
            let lookup: (UUID) -> (VideoSourceConfig?, CIImage?) = { id in
                (sourcesByID[id], srcMgr.frame(for: id))
            }

            var programCI = compositor.composePreset(
                programPreset,
                globalLayers: project.globalLayers,
                sourceLookup: lookup,
                whiteboardStrokes: project.whiteboardStrokes,
                canvasSize: canvasSize,
                elapsedTime: elapsed
            )

            if activeTransition.isActive,
               let fromID = activeTransition.fromPresetID,
               let fromPreset = project.presets.first(where: { $0.id == fromID }) {
                let fromCI = compositor.composePreset(
                    fromPreset,
                    globalLayers: project.globalLayers,
                    sourceLookup: lookup,
                    whiteboardStrokes: project.whiteboardStrokes,
                    canvasSize: canvasSize,
                    elapsedTime: elapsed
                )
                programCI = compositor.applyTransition(
                    from: fromCI,
                    to: programCI,
                    kind: activeTransition.kind,
                    progress: activeTransition.progress,
                    canvasSize: canvasSize
                )
            }

            programCI = compositor.compositeOverlays(
                overlays,
                over: programCI,
                canvasSize: canvasSize,
                elapsedTime: elapsed
            )

            if let pixelBuffer = compositor.renderToPixelBuffer(programCI, size: canvasSize) {
                publishBuffer(pixelBuffer, mediaPTS)
            }

            // Motion detection (~10x/sec when enabled; completely skipped when disabled)
            frameCounter &+= 1
            if project.motionDetection.enabled && frameCounter % 3 == 0 {
                let result = compositor.motionDetector.analyze(image: programCI, config: project.motionDetection)
                let historySnapshot = compositor.motionDetector.history
                let intensity = result.intensityPercent
                let triggered = result.shouldTrigger
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.telemetryStore.motionHistory = historySnapshot
                    self.telemetryStore.telemetry.motionIntensityPercent = intensity
                    if triggered {
                        self.handleMotionTriggered(intensity: intensity)
                    }
                }
            }
        } else {
            frameCounter &+= 1
        }

        // Studio Mode Preview Viewport (only when main window is visible!)
        if snap.isMainWindowVisible && project.studioModeEnabled, let previewPreset = snap.previewPreset {
            let previewSize = CGSize(width: 1280, height: 720)
            let prevVisible = (previewPreset.layers + project.globalLayers).filter {
                $0.isVisible && $0.transform.opacity > 0.001
            }
            var prevFastInputs: [MetalFastCompositor.FastLayerInput]? = nil
            if compositor.fastMetal.isAvailable && !prevVisible.isEmpty {
                var collected: [MetalFastCompositor.FastLayerInput] = []
                var ok = true
                for layer in prevVisible {
                    let cfg = sourcesByID[layer.sourceID]
                    guard MetalFastCompositor.canRenderFast(layer: layer, sourceConfig: cfg),
                          let pb = srcMgr.pixelBuffer(for: layer.sourceID),
                          MetalFastCompositor.supportsPixelFormat(CVPixelBufferGetPixelFormatType(pb)) else {
                        ok = false
                        break
                    }
                    let prevVbgMatte: VirtualBackgroundProcessor.FastMatteInput?
                    if layer.virtualBackground.mode != .off {
                        prevVbgMatte = compositor.virtualBG.prepareFastMatte(
                            for: pb,
                            config: layer.virtualBackground,
                            layerID: layer.id,
                            canvasSize: previewSize
                        )
                    } else {
                        prevVbgMatte = nil
                    }
                    collected.append(
                        MetalFastCompositor.FastLayerInput(
                            layer: layer,
                            pixelBuffer: pb,
                            hardwareSettings: cfg?.kind == .webcam ? cfg?.cameraHardware : nil,
                            virtualBGMatte: prevVbgMatte
                        )
                    )
                }
                if ok { prevFastInputs = collected }
            }

            // Composite active on-screen annotations onto Studio Preview via GPU-fenced pooled IOSurface
            let previewOverlayLease: OverlayAndWhiteboardRenderer.OverlayBufferLease?
            if overlays.annotationEnabled && !overlays.annotations.isEmpty {
                var annotOnly = OverlayStack()
                annotOnly.annotationEnabled = true
                annotOnly.annotations = overlays.annotations
                previewOverlayLease = compositor.overlayRenderer.renderOverlaysPixelBufferWithLease(
                    annotOnly,
                    size: previewSize,
                    elapsedTime: elapsed
                )
            } else {
                previewOverlayLease = nil
            }
            let previewOverlayPB = previewOverlayLease?.pixelBuffer

            if let prevFastInputs {
                // Studio Mode Preview only feeds AVSampleBufferDisplayLayer -> always use native NV12 (-62.5% RAM!)
                _ = compositor.fastMetal.renderAsync(
                    layers: prevFastInputs,
                    backgroundColor: previewPreset.backgroundColor,
                    overlayCGImage: nil,
                    overlayPixelBuffer: previewOverlayPB,
                    canvasSize: previewSize,
                    outputFormat: .nv12VideoRange,
                    overlayCompletion: {
                        previewOverlayLease?.release()
                    }
                ) { [weak self] prevPB in
                    self?.videoSurfaceBus.enqueue(
                        pixelBuffer: prevPB,
                        channel: .preview,
                        presentationTime: CMClockGetTime(CMClockGetHostTimeClock())
                    )
                }
            } else {
                defer { previewOverlayLease?.release() }
                let lookup: (UUID) -> (VideoSourceConfig?, CIImage?) = { id in
                    (sourcesByID[id], srcMgr.frame(for: id))
                }
                var prevCI = compositor.composePreset(
                    previewPreset,
                    globalLayers: project.globalLayers,
                    sourceLookup: lookup,
                    whiteboardStrokes: project.whiteboardStrokes,
                    canvasSize: previewSize,
                    elapsedTime: elapsed
                )
                if let previewOverlayPB {
                    prevCI = CIImage(cvPixelBuffer: previewOverlayPB).composited(over: prevCI).cropped(to: CGRect(origin: .zero, size: previewSize))
                }
                if let prevPB = compositor.renderToPixelBuffer(prevCI, size: previewSize) {
                    videoSurfaceBus.enqueue(
                        pixelBuffer: prevPB,
                        channel: .preview,
                        presentationTime: CMClockGetTime(CMClockGetHostTimeClock())
                    )
                }
            }
        }

        // Static preset thumbnails for inactive cards:
        // Only triggered on visual scene/source changes (never clock ticks, audio sliders, or whiteboard mid-stroke),
        // debounced by 350ms so slider drags never cause GPU storms, and skips active LIVE/PVW cards once initialized
        // because LIVE and Studio PVW cards display live zero-copy VideoSurfaceBus frames!
        let visualChangedForThumbs = (snap.thumbnailVisualRevision != lastThumbnailVisualRevision)
        let visualChangeSettled = (tickStart - snap.lastThumbnailVisualChangeTime) >= 0.35
        let shouldRunVisualThumbRefresh = visualChangedForThumbs && visualChangeSettled
        let retryPendingThumbs = !pendingThumbnailPresetIDs.isEmpty && (tickStart - lastThumbnailUpdate > 0.6)
        if snap.isMainWindowVisible && (shouldRunVisualThumbRefresh || retryPendingThumbs) {
            lastThumbnailUpdate = tickStart
            let livePresetIDs: Set<UUID> = {
                var s: Set<UUID> = [programPreset.id]
                if project.studioModeEnabled, let pvwID = snap.previewPreset?.id {
                    s.insert(pvwID)
                }
                return s
            }()

            if shouldRunVisualThumbRefresh {
                lastThumbnailVisualRevision = snap.thumbnailVisualRevision
                // Only queue inactive presets (plus any active preset that has never had an initial snapshot)
                let neededIDs = project.presets.map(\.id).filter { id in
                    !livePresetIDs.contains(id) || !populatedThumbnailPresetIDs.contains(id)
                }
                pendingThumbnailPresetIDs = Set(neededIDs)
            }

            let thumbSize = CGSize(width: 240, height: 135)
            let presetsToRender = project.presets.filter { pendingThumbnailPresetIDs.contains($0.id) }

            var generated: [UUID: CGImage] = [:]
            generated.reserveCapacity(presetsToRender.count)
            let lookup: (UUID) -> (VideoSourceConfig?, CIImage?) = { id in
                (sourcesByID[id], srcMgr.frame(for: id))
            }
            for preset in presetsToRender {
                let pLayers = preset.layers.filter { $0.isVisible && $0.transform.opacity > 0.001 }
                let allLayerSourcesReady = pLayers.allSatisfy { layer in
                    srcMgr.pixelBuffer(for: layer.sourceID) != nil || srcMgr.frame(for: layer.sourceID) != nil
                }
                if !pLayers.isEmpty && !allLayerSourcesReady {
                    continue
                }

                var handledAsync = false
                var usedFastMetalPath = false
                if compositor.fastMetal.isAvailable && !pLayers.isEmpty {
                    var fastThumbInputs: [MetalFastCompositor.FastLayerInput] = []
                    var ok = true
                    for l in pLayers {
                        let cfg = sourcesByID[l.sourceID]
                        guard MetalFastCompositor.canRenderFast(layer: l, sourceConfig: cfg),
                              let pb = srcMgr.pixelBuffer(for: l.sourceID),
                              MetalFastCompositor.supportsPixelFormat(CVPixelBufferGetPixelFormatType(pb)) else {
                            ok = false
                            break
                        }
                        let thumbVbg: VirtualBackgroundProcessor.FastMatteInput? =
                            l.virtualBackground.mode != .off
                                ? compositor.virtualBG.prepareFastMatte(for: pb, config: l.virtualBackground, layerID: l.id, canvasSize: thumbSize)
                                : nil
                        fastThumbInputs.append(
                            MetalFastCompositor.FastLayerInput(layer: l, pixelBuffer: pb, virtualBGMatte: thumbVbg)
                        )
                    }
                    if ok {
                        usedFastMetalPath = true
                        let presetID = preset.id
                        handledAsync = compositor.fastMetal.renderAsync(
                            layers: fastThumbInputs,
                            backgroundColor: preset.backgroundColor,
                            overlayCGImage: nil,
                            canvasSize: thumbSize,
                            isThumbnail: true
                        ) { [weak self] renderedThumbPB in
                            guard let self, let cg = self.compositor.createCGImage(from: renderedThumbPB) else { return }
                            Task { @MainActor [weak self] in
                                guard let self,
                                      self.project.presets.contains(where: { $0.id == presetID }) else { return }
                                self.thumbnailStore.thumbnails[presetID] = cg
                            }
                        }
                    }
                }

                var renderedSync = false
                if !usedFastMetalPath {
                    let thumbCI = compositor.composePreset(
                        preset,
                        globalLayers: [],
                        sourceLookup: lookup,
                        whiteboardStrokes: project.whiteboardStrokes,
                        canvasSize: thumbSize,
                        elapsedTime: elapsed
                    )
                    if let cg = compositor.createCGImage(from: thumbCI, size: thumbSize) {
                        generated[preset.id] = cg
                        renderedSync = true
                    }
                }

                // Only mark preset done if a thumbnail was actually scheduled or rendered (never silently drop when busy!)
                if (handledAsync || renderedSync) && (allLayerSourcesReady || pLayers.isEmpty) {
                    pendingThumbnailPresetIDs.remove(preset.id)
                    populatedThumbnailPresetIDs.insert(preset.id)
                }
            }
            if !generated.isEmpty || shouldRunVisualThumbRefresh {
                let validIDs = Set(project.presets.map(\.id))
                let pruneDeleted = shouldRunVisualThumbRefresh
                if pruneDeleted {
                    populatedThumbnailPresetIDs = populatedThumbnailPresetIDs.intersection(validIDs)
                }
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    if pruneDeleted {
                        self.thumbnailStore.thumbnails = self.thumbnailStore.thumbnails.filter { validIDs.contains($0.key) }
                    }
                    for (id, img) in generated {
                        self.thumbnailStore.thumbnails[id] = img
                    }
                }
            }
        }

        let renderMs = (CACurrentMediaTime() - tickStart) * 1000.0
        updateMetersAndTelemetryOnRenderQueue(tickStart: tickStart, snap: snap, renderMs: renderMs, countedFrame: true)
    }

    private nonisolated func updateMetersAndTelemetryOnRenderQueue(
        tickStart: CFTimeInterval,
        snap: RenderSnapshot,
        renderMs: Double,
        countedFrame: Bool
    ) {
        // Audio VU meters at ~15 Hz ONLY while the Audio tab is visible and window is not occluded
        if snap.isMainWindowVisible && snap.selectedTab == .audio && (tickStart - lastAudioMeterUpdate) >= 0.066 {
            lastAudioMeterUpdate = tickStart
            let meters = audioMixer.currentMeters()
            let master = audioMixer.masterMeter
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.audioMeterStore.audioMeters = meters
                self.audioMeterStore.masterAudioMeter = master
            }
        }

        if countedFrame {
            fpsFrameCount += 1
        }
        let frameDelta = tickStart - lastFrameTick
        lastFrameTick = tickStart
        fpsAccumulator += frameDelta

        let telemetryInterval = (recorder.isRecording || rtmpStreamer.isStreaming) ? 0.25 : 0.50
        if tickStart - lastTelemetryUpdate >= telemetryInterval {
            lastTelemetryUpdate = tickStart
            let actualFPS = fpsAccumulator > 0 ? Double(fpsFrameCount) / fpsAccumulator : 0
            fpsFrameCount = 0
            fpsAccumulator = 0

            let isRec = recorder.isRecording
            let recDur = recorder.elapsedDurationSeconds
            let recBytes = recorder.currentFileSizeBytes
            let rtmpLive = rtmpStreamer.isStreaming
            let activeStreams = rtmpStreamer.activeStreamCount
            let streamMap = rtmpStreamer.statuses()
            let lanURL = lanBroadcaster.broadcastURL
            let lanClients = lanBroadcaster.connectedClientCount
            let lanErr = lanBroadcaster.lastError
            let companionURL = sourceManager.activeMobileCompanionURL()
            let ndiStatus = ndiBroadcaster.statusText
            let rtmpAudioLive = rtmpStreamer.isLiveAudioActive
            let roundedFPS = (actualFPS * 10.0).rounded() / 10.0
            let roundedRenderMs = (renderMs * 10.0).rounded() / 10.0

            Task { @MainActor [weak self] in
                guard let self else { return }
                if self.isStreaming != rtmpLive {
                    self.isStreaming = rtmpLive
                }
                var next = self.telemetryStore.telemetry
                next.actualFPS = roundedFPS
                next.renderTimeMs = roundedRenderMs
                next.isRecording = isRec
                next.recordingDurationSeconds = recDur
                next.recordingFileSizeBytes = recBytes
                next.activeStreamCount = activeStreams
                next.lanStreamURL = lanURL
                next.lanConnectedClientCount = lanClients
                next.lanLastError = lanErr
                next.mobileCompanionURL = companionURL
                next.ndiStatusText = ndiStatus
                next.rtmpLiveAudioActive = rtmpAudioLive
                if next != self.telemetryStore.telemetry {
                    self.telemetryStore.telemetry = next
                }
                if streamMap != self.telemetryStore.streamStatuses {
                    self.telemetryStore.streamStatuses = streamMap
                }
            }
        }
    }

    private func handleMotionTriggered(intensity: Double) {
        var actions: [String] = []
        var snapPath: String?

        if project.motionDetection.playSoundAlert {
            NSSound.beep()
            actions.append("Alert Sound")
        }
        if project.motionDetection.saveSnapshot {
            let latestPB: CVPixelBuffer? = videoSurfaceBus.latestPixelBuffer(for: .program) ?? {
                snapshotLock.lock()
                defer { snapshotLock.unlock() }
                return lastProgramPixelBuffer
            }()
            let snapshotCG: CGImage?
            if let latestPB {
                snapshotCG = compositor.createCGImage(from: latestPB)
            } else {
                snapshotCG = programCGImage
            }
            if let cg = snapshotCG, let url = try? SnapshotManager.saveSnapshot(cgImage: cg) {
                snapPath = url.path
                actions.append("Snapshot")
            }
        }
        if let targetID = project.motionDetection.switchToPresetID, targetID != project.activePresetID {
            switchProgram(to: targetID, kind: project.transitionKind)
            actions.append("Switched Preset")
        }
        if project.motionDetection.sendDesktopNotification {
            let pct = String(format: "%.1f%%", intensity)
            let script = "display notification \"Motion intensity \(pct) detected in PrismCam Studio\" with title \"PrismCam Motion Alert\""
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
            proc.arguments = ["-e", script]
            try? proc.run()
            actions.append("Desktop Alert")
        }
        if let webhook = project.motionDetection.webhookURL, let url = URL(string: webhook), !webhook.isEmpty {
            var req = URLRequest(url: url)
            req.httpMethod = "POST"
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            let body = ["event": "motion_detected", "intensity": intensity] as [String: Any]
            req.httpBody = try? JSONSerialization.data(withJSONObject: body)
            URLSession.shared.dataTask(with: req).resume()
            actions.append("Webhook")
        }

        let event = MotionEvent(
            intensityPercent: intensity,
            snapshotPath: snapPath,
            actionSummary: actions.isEmpty ? "Logged" : actions.joined(separator: " + ")
        )
        motionEvents.insert(event, at: 0)
        if motionEvents.count > 40 { motionEvents.removeLast() }
    }
}
