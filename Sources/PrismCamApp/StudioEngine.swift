import Foundation
import AppKit
import SwiftUI
import CoreImage
import CoreVideo
import CoreMedia
@preconcurrency import AVFoundation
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
            if oldValue.activePresetID != project.activePresetID ||
               oldValue.previewPresetID != project.previewPresetID ||
               oldValue.studioModeEnabled != project.studioModeEnabled ||
               oldValue.interfaceMode != project.interfaceMode ||
               oldValue.virtualCameraEnabled != project.virtualCameraEnabled ||
               oldValue.virtualAudioRoutingEnabled != project.virtualAudioRoutingEnabled ||
               oldValue.virtualAudioOutputUID != project.virtualAudioOutputUID ||
               oldValue.audioChannels != project.audioChannels ||
               oldValue.lanBroadcastEnabled != project.lanBroadcastEnabled ||
               oldValue.ndiOutputEnabled != project.ndiOutputEnabled ||
               oldValue.motionDetection != project.motionDetection ||
               oldValue.sources != project.sources ||
               oldValue.presets != project.presets ||
               oldValue.globalLayers != project.globalLayers {
                reconcileDemandState()
            }
        }
    }
    @Published public var selectedTab: InspectorTab = .sources {
        didSet {
            syncRenderSnapshot()
            if oldValue == .audio || selectedTab == .audio {
                reconcileDemandState()
            }
        }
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
    @Published public var isStreaming: Bool = false {
        didSet {
            if oldValue && !isStreaming {
                triggerDeferredUpdateIfSessionEnded()
            }
        }
    }
    @Published public var isRecording: Bool = false {
        didSet {
            if oldValue && !isRecording {
                triggerDeferredUpdateIfSessionEnded()
            }
        }
    }
    @Published public var isRecordingPaused: Bool = false
    @Published public var isFinalizingRecording: Bool = false {
        didSet {
            if oldValue && !isFinalizingRecording {
                triggerDeferredUpdateIfSessionEnded()
            }
        }
    }
    @Published public var lastCompletedRecording: RecordedTakeSummary?
    @Published public var recentRecordings: [RecordedTakeSummary] = []
    @Published public var isPrivacyHoldActive: Bool = false {
        didSet {
            syncRenderSnapshot()
            reconcileDemandState()
        }
    }
    @Published public var lostSourceAlerts: [SourceTargetLossInfo] = []
    @Published public var isRunningSetupCheck: Bool = false
    @Published public var lastSetupCheckResult: SetupCheckResult?
    @Published public var motionEvents: [MotionEvent] = []
    @Published public var lastNotification: String?
    @Published public var isCleanFeedWindowOpen: Bool = false {
        didSet {
            syncRenderSnapshot()
            reconcileDemandState()
        }
    }
    @Published public var virtualCamStatusMessage: String = ""
    @Published public var hasCameraExtensionUpdateAvailable: Bool = false
    @Published public var cameraReadinessHoldWarning: String? = nil
    private var preHoldMasterMuted: Bool = false
    private var prePresentationCameraPresetID: UUID?
    private var reusablePresentationPresetID: UUID?
    private var setupCheckOverlayFrameCounter: Int = 0
    private var wakingCameraSourceIDs: Set<UUID> = []
    private var cameraReadinessTask: Task<Void, Never>?
    private var hoveredPresetID: UUID? {
        didSet {
            if hoveredPresetID != oldValue {
                reconcileDemandState()
            }
        }
    }

    // Live Local MCP server & connected AI client session status
    @Published public var isMCPServerRunning: Bool = false
    @Published public var activeMCPClientName: String? = nil
    @Published public var mcpSnapshotPulseActive: Bool = false

    // Lightweight GitHub Releases update checker & native 1-click installer state
    @Published public var availableUpdate: AppReleaseInfo?
    @Published public var isCheckingForUpdates: Bool = false
    @Published public var updateStatusText: String = "v\(AppUpdateChecker.currentAppVersion())"
    @Published public var showingUpdateSheet: Bool = false
    @Published public var dismissedUpdateTag: String?
    @Published public var updateInstallState: AppUpdateInstallState = .idle
    @Published public var installUpdateWhenSessionEnds: Bool = false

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
    public nonisolated let demandController = StudioDemandController(gracePeriodSeconds: 10.0)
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
    private var demandReconcileTimer: Timer?
    private var isEngineStarted: Bool = false
    private var didRequestLazyMicPermission: Bool = false

    // 10-second live end-to-end Setup Check result (NEW-01)
    public struct SetupCheckResult: Equatable, Sendable {
        public var passed: Bool
        public var firstFrameLatencyMs: Double?
        public var uniqueFrameCount: Int
        public var isFrozen: Bool
        public var negotiatedWidth: Int
        public var negotiatedHeight: Int
        public var microphoneName: String
        public var microphonePermissionGranted: Bool
        public var screenPermissionGranted: Bool
        public var virtualCameraStatus: VirtualCameraViewerStatus
        public var summary: String
        public var guidance: [String]

        public init(
            passed: Bool,
            firstFrameLatencyMs: Double? = nil,
            uniqueFrameCount: Int = 0,
            isFrozen: Bool = false,
            negotiatedWidth: Int = 0,
            negotiatedHeight: Int = 0,
            microphoneName: String = "System Default",
            microphonePermissionGranted: Bool = false,
            screenPermissionGranted: Bool = false,
            virtualCameraStatus: VirtualCameraViewerStatus = .off,
            summary: String,
            guidance: [String] = []
        ) {
            self.passed = passed
            self.firstFrameLatencyMs = firstFrameLatencyMs
            self.uniqueFrameCount = uniqueFrameCount
            self.isFrozen = isFrozen
            self.negotiatedWidth = negotiatedWidth
            self.negotiatedHeight = negotiatedHeight
            self.microphoneName = microphoneName
            self.microphonePermissionGranted = microphonePermissionGranted
            self.screenPermissionGranted = screenPermissionGranted
            self.virtualCameraStatus = virtualCameraStatus
            self.summary = summary
            self.guidance = guidance
        }
    }

    // AI Studio Director live state & stable per-layer 1-click Undo stack (FIX-08)
    public struct AILookUndoSnapshot {
        public let presetID: UUID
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
    private var aiUndoStacksByLayer: [UUID: [AILookUndoSnapshot]] = [:]
    private var aiLastEditedLayerID: UUID?
    private var aiAppliedLookBackup: (presetID: UUID, layerID: UUID, color: ColorAdjustment, face: FaceTrackingConfig, virtualBG: VirtualBackgroundConfig)?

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
        var activeAudioSourceIDs: Set<UUID>
        var isPrivacyHoldActive: Bool
        var isRunningSetupCheck: Bool
        var setupCheckFrameIndex: Int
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
    private nonisolated let completedFrameLock = NSLock()
    private nonisolated(unsafe) var completedFrameCountSinceTelemetry: Int = 0
    private nonisolated(unsafe) var skippedBusyFrameCount: UInt64 = 0
    private nonisolated(unsafe) var fallbackTier2FrameCount: UInt64 = 0
    private nonisolated(unsafe) var cachedPrivacyHoldPB: CVPixelBuffer?
    private nonisolated(unsafe) var cachedPrivacyHoldSize: CGSize = .zero
    private nonisolated(unsafe) var frameCounter: UInt64 = 0
    private nonisolated(unsafe) var lastThumbnailUpdate: CFTimeInterval = 0
    private nonisolated(unsafe) var lastThumbnailVisualRevision: UInt64 = .max
    private nonisolated(unsafe) var populatedThumbnailPresetIDs: Set<UUID> = []
    private nonisolated(unsafe) var pendingThumbnailPresetIDs: Set<UUID> = []
    private nonisolated(unsafe) var lastTelemetryUpdate: CFTimeInterval = 0
    private nonisolated(unsafe) var lastAudioMeterUpdate: CFTimeInterval = 0
    private nonisolated(unsafe) var lastTransitionUIUpdate: CFTimeInterval = 0
    private nonisolated(unsafe) var lastClockSyncTime: CFTimeInterval = 0
    private nonisolated(unsafe) var localClockRevision: UInt64 = 0
    private nonisolated(unsafe) var localClockBaseCountdown: Double = 0
    private nonisolated(unsafe) var localClockBaseStopwatch: Double = 0
    private nonisolated(unsafe) var localClockAnchorTime: CFTimeInterval = CACurrentMediaTime()
    private nonisolated(unsafe) var localTimerRunning: Bool = false
    private nonisolated(unsafe) var wasAnyWindowVisible: Bool = true
    private nonisolated(unsafe) var lastMemoryTrimTime: CFTimeInterval = CACurrentMediaTime()
    private var lastSyncedActiveAudioSourceIDs: Set<UUID> = []

    private var cleanFeedWindowController: NSWindowController?
    private var deviceObservers: [NSObjectProtocol] = []
    private var userRequestedScreenPermission: Bool = false

    public init(loadSavedProject: Bool = true) {
        let discoveredCams = WebcamSourceProvider.discoverCameras()
        let initialProject: StudioProject
        var shouldRewriteMigratedProject = false
        let initialProjectURL = ProjectSerializer.resolvedInitialProjectURL
        if loadSavedProject,
           let data = try? Data(contentsOf: initialProjectURL),
           var decoded = try? ProjectSerializer.decode(data),
           !decoded.presets.isEmpty {
            let migratedFromLegacyPath = (initialProjectURL == ProjectSerializer.legacyProjectURL)
            shouldRewriteMigratedProject = decoded.hydrateSecretsFromKeychain() || migratedFromLegacyPath
            if migratedFromLegacyPath && (decoded.name == "PrismCam Studio" || decoded.name == "My Studio") {
                decoded.name = "FocalBay"
            }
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
            activeAudioSourceIDs: lastSyncedActiveAudioSourceIDs,
            isPrivacyHoldActive: isPrivacyHoldActive,
            isRunningSetupCheck: isRunningSetupCheck,
            setupCheckFrameIndex: setupCheckOverlayFrameCounter,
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
        reconcileDemandState()
        if visible {
            let fps = max(15, project.frameRate.rawValue)
            renderQueue.async { [weak self] in
                self?.configureRenderTimerOnRenderQueue(standby: false, fps: fps)
                self?.renderTickOnRenderQueue(isTimerTick: false)
            }
        }
    }

    /// Hints the demand controller to pre-warm a scene when hovering or preparing to switch (`OPT-01`).
    public func setHoveredPresetForPreload(_ presetID: UUID?) {
        hoveredPresetID = presetID
    }

    /// Computes the current unified demand-driven resource plan (`OPT-01` through `OPT-04`).
    public func currentDemandPlan(now: TimeInterval = CACurrentMediaTime()) -> StudioDemandPlan {
        let extStatus = virtualCamera.externalViewerStatus
        let dims = virtualCamera.activeConsumerDimensions
        let input = StudioDemandInput(
            project: project,
            isMainWindowVisible: isMainWindowVisible,
            isCleanFeedWindowOpen: isCleanFeedWindowOpen,
            isTransitionActive: transitionState.isActive,
            transitionFromPresetID: transitionState.fromPresetID,
            isRecording: recorder.isRecording,
            isStreaming: rtmpStreamer.isStreaming,
            isNDISending: ndiBroadcaster.isSending,
            isLANClientActive: lanBroadcaster.wantsFrameNow,
            isVirtualCamSinkConnected: virtualCamera.isSinkConnected,
            virtualCamActiveViewerCount: extStatus.count + (isRunningSetupCheck ? 1 : 0),
            virtualCamViewerStatusKnown: extStatus.isKnown,
            virtualCamNegotiatedWidth: dims?.width,
            virtualCamNegotiatedHeight: dims?.height,
            virtualCamNegotiatedFPS: virtualCamera.activeConsumerFPS,
            virtualCamSourceIsBGRAOnly: true,
            isPrivacyHoldActive: isPrivacyHoldActive,
            isAudioTabVisible: (project.interfaceMode == .pro && selectedTab == .audio) || isRunningSetupCheck || audioMixer.isSoundboardPlaying,
            hoveredOrNextPresetID: hoveredPresetID,
            wakingCameraSourceIDs: wakingCameraSourceIDs
        )
        return demandController.evaluate(input: input, now: now)
    }

    /// Reconciles active sources, audio engine, LAN discovery, and capture FPS against live demand (`OPT-01`–`OPT-04`).
    public func reconcileDemandState() {
        let plan = currentDemandPlan()
        if lastSyncedActiveAudioSourceIDs != plan.activeAudioSourceIDs {
            lastSyncedActiveAudioSourceIDs = plan.activeAudioSourceIDs
            syncRenderSnapshot()
        }
        if installUpdateWhenSessionEnds {
            triggerDeferredUpdateIfSessionEnded()
        }
        guard isEngineStarted else { return }

        let persistedPaused = Set(
            project.sources
                .filter { $0.requiresConnectionConfirmation && StudioProject.isNetworkActiveSourceKind($0.kind) }
                .map(\.id)
        )
        let deferred = deferredNetworkSourceIDs.union(persistedPaused)
        sourceManager.syncSources(
            project.sources,
            activeIDs: plan.runningSourceIDs,
            cuePausedIDs: plan.cuePausedSourceIDs,
            deferredStartIDs: deferred
        )
        sourceManager.setTargetCaptureFPS(plan.effectiveFPS)

        // Lazy AudioMixerEngine lifecycle (OPT-01): 0 audio wakeups when idle/video-only.
        // Only request macOS Microphone permission when an unmuted microphone channel actually requires it.
        if plan.needsAudioEngine {
            let needsMicrophoneChannel = project.audioChannels.contains { $0.kind == .microphone && !$0.isMuted }
            if needsMicrophoneChannel && !didRequestLazyMicPermission && AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined {
                didRequestLazyMicPermission = true
                Task { [weak self] in
                    let granted = await AudioMixerEngine.requestMicrophonePermission()
                    if granted {
                        await MainActor.run {
                            self?.reconcileDemandState()
                        }
                    }
                }
            }
            if !audioMixer.isRunning {
                audioMixer.start()
            }
        } else if audioMixer.isRunning {
            audioMixer.stop()
        }

        // Lazy LAN Bonjour discovery (OPT-01): only browse when LAN broadcast or LAN source is configured
        if plan.needsLANDiscovery {
            lanDiscovery.start()
        } else {
            lanDiscovery.stop()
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
                self.telemetry.virtualCameraViewerStatus = self.virtualCamera.currentViewerStatus
                self.virtualCamStatusMessage = message
                self.hasCameraExtensionUpdateAvailable = self.virtualCamera.hasExtensionUpdateAvailable
                self.reconcileDemandState()
            }
        }

        lanDiscovery.onStreamsChanged = { [weak self] streams in
            Task { @MainActor [weak self] in
                self?.discoveredLANStreams = streams
            }
        }

        // Strict active-source audio gating (OPT-01 & NEW-03): inactive scenes, warm-grace sources,
        // and Privacy Hold NEVER leak audio into AudioMixerEngine!
        sourceManager.onSystemAudioFromSource = { [weak self] sourceID, sampleBuffer in
            guard let self else { return }
            let snap = self.readRenderSnapshot()
            guard !snap.isPrivacyHoldActive, snap.activeAudioSourceIDs.contains(sourceID) else { return }
            if let sysChannelID = snap.systemAudioChannelID {
                self.audioMixer.ingestExternalAudio(channelID: sysChannelID, sampleBuffer: sampleBuffer)
            }
        }

        sourceManager.onMediaAudioFromSource = { [weak self] sourceID, sampleBuffer in
            guard let self else { return }
            let snap = self.readRenderSnapshot()
            guard !snap.isPrivacyHoldActive, snap.activeAudioSourceIDs.contains(sourceID) else { return }
            if let mediaChannelID = snap.mediaAudioChannelID {
                self.audioMixer.ingestExternalAudio(channelID: mediaChannelID, sampleBuffer: sampleBuffer)
            }
        }

        // Privacy-safe lost-source alerts (FIX-01): never silently fall back to another window/display/camera!
        sourceManager.onTargetLost = { [weak self] info in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.lostSourceAlerts.removeAll { $0.sourceID == info.sourceID }
                self.lostSourceAlerts.append(info)
                self.notify("\(info.sourceName): \(info.missingTargetLabel) unavailable — choose replacement.")
                self.markThumbnailVisualChanged()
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
                let captureHostSec: Double? = audioTime.isHostTimeValid
                    ? AVAudioTime.seconds(forHostTime: audioTime.hostTime)
                    : nil
                self.rtmpStreamer.pushAudioBuffer(pcmBuffer, captureHostTime: captureHostSec)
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
        isEngineStarted = true
        compositor.configurePixelBufferPool(for: project.resolution)
        sourceManager.setPreferredCapture(resolution: project.resolution, fps: project.frameRate.rawValue)
        virtualCamera.isEnabled = project.virtualCameraEnabled
        hasCameraExtensionUpdateAvailable = virtualCamera.hasExtensionUpdateAvailable
        syncAudioChannels()
        audioMixer.configureVirtualAudioOutput(
            uid: project.virtualAudioOutputUID,
            enabled: project.virtualAudioRoutingEnabled
        )
        reconcileDemandState()

        if currentDemandPlan().needsAudioEngine {
            Task { [weak self] in
                let granted = await AudioMixerEngine.requestMicrophonePermission()
                if granted {
                    await MainActor.run {
                        self?.reconcileDemandState()
                    }
                }
            }
        }

        // Periodic lightweight timer (every 2.5s) to expire 10s warm-grace sources and sync demand changes
        demandReconcileTimer?.invalidate()
        demandReconcileTimer = Timer.scheduledTimer(withTimeInterval: 2.5, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.reconcileDemandState()
            }
        }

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
            await refreshRecentRecordings()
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
                if case .failed = updateInstallState {
                    updateInstallState = .idle
                }
                updateStatusText = "Update available: \(release.tagName)"
                if userInitiated {
                    dismissedUpdateTag = nil
                    showingUpdateSheet = true
                }
            } else {
                availableUpdate = nil
                updateInstallState = .idle
                updateStatusText = "Up to date (v\(current))"
                if userInitiated {
                    let alert = NSAlert()
                    alert.alertStyle = .informational
                    alert.messageText = "You’re up to date!"
                    alert.informativeText = "FocalBay v\(current) is the latest version available."
                    alert.addButton(withTitle: "OK")
                    alert.runModal()
                }
            }
        case .failure(let error):
            updateStatusText = "v\(current) (could not reach GitHub)"
            if userInitiated {
                let alert = NSAlert()
                alert.alertStyle = .warning
                alert.messageText = "Could Not Check for Updates"
                alert.informativeText = "FocalBay couldn’t reach GitHub Releases (\(error.localizedDescription)). Check your internet connection and try again."
                alert.addButton(withTitle: "OK")
                alert.runModal()
            }
        }
    }

    /// Downloads, checksum-verifies, signature-verifies, and stages the available update in-app.
    public func startInAppUpdateDownload() async {
        guard let release = availableUpdate else { return }
        guard !updateInstallState.isBusy else { return }

        updateInstallState = .downloading(progress: 0, downloadedBytes: 0, totalBytes: release.dmgByteSize ?? 0)
        let finalState = await AppUpdateChecker.downloadAndVerifyUpdate(
            release: release,
            currentBundleURL: Bundle.main.bundleURL
        ) { [weak self] newState in
            Task { @MainActor [weak self] in
                self?.updateInstallState = newState
            }
        }
        updateInstallState = finalState
        if case .readyToRelaunch(_, _, _, let ver) = finalState {
            notify("FocalBay v\(ver) verified and ready to install.")
        }
    }

    /// Cleanly finalizes any active recording/session, launches the atomic swap-and-relaunch helper,
    /// and terminates this process so the updated app opens automatically.
    public func installStagedUpdateAndRelaunch() async {
        guard case .readyToRelaunch(let stagedAppURL, let targetAppURL, let stagingDir, _) = updateInstallState else {
            return
        }
        guard FileManager.default.fileExists(atPath: stagedAppURL.path) else {
            installUpdateWhenSessionEnds = false
            updateInstallState = .failed(message: "Staged update bundle was removed from caches — please click Download & Install again.")
            return
        }
        updateInstallState = .installing
        await shutdownAsync()
        do {
            try AppUpdateChecker.launchAtomicReplaceAndRelaunchHelper(
                stagedAppURL: stagedAppURL,
                targetAppURL: targetAppURL,
                stagingDir: stagingDir
            )
            NSApp.terminate(nil)
        } catch {
            updateInstallState = .failed(message: error.localizedDescription)
        }
    }

    /// Cancels/cleans up any staged update directory when the user dismisses the update sheet.
    public func discardStagedUpdateIfNeeded() {
        if case .readyToRelaunch(_, _, let stagingDir, _) = updateInstallState {
            try? FileManager.default.removeItem(at: stagingDir)
            updateInstallState = .idle
        }
    }

    /// Triggers a previously deferred verified update once active recording, streaming,
    /// and external virtual camera sessions have all ended (`UPD-01`).
    private func triggerDeferredUpdateIfSessionEnded() {
        guard installUpdateWhenSessionEnds,
              !isRecording,
              !isFinalizingRecording,
              !isStreaming,
              virtualCamera.externalViewerStatus.count == 0,
              case .readyToRelaunch = updateInstallState else {
            return
        }
        installUpdateWhenSessionEnds = false
        Task { [weak self] in
            await self?.installStagedUpdateAndRelaunch()
        }
    }

    /// Cleanly finalizes any active recording/session and relaunches the app bundle (used after
    /// macOS CoreMediaIO extension upgrades or Screen Recording permission changes).
    public func relaunchApplication() async {
        guard canRelaunchAppBundle else { return }
        let bundlePath = Bundle.main.bundleURL.path
        let pid = ProcessInfo.processInfo.processIdentifier
        await shutdownAsync()
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/bin/sh")
        proc.arguments = [
            "-c",
            "PID=\"$1\"; APP=\"$2\"; i=0; while [ \"$i\" -lt 150 ] && /bin/kill -0 \"$PID\" 2>/dev/null; do /bin/sleep 0.1; i=$((i + 1)); done; /usr/bin/open \"$APP\"",
            "focalbay-relaunch",
            "\(pid)",
            bundlePath
        ]
        try? proc.run()
        NSApp.terminate(nil)
    }

    /// Asynchronous shutdown path invoked from `applicationShouldTerminate(_:)` so active recordings
    /// finalize cleanly on disk before the process exits (`FIX-03`).
    public func shutdownAsync() async {
        cameraReadinessTask?.cancel()
        cameraReadinessTask = nil
        wakingCameraSourceIDs.removeAll()
        isEngineStarted = false
        demandReconcileTimer?.invalidate()
        demandReconcileTimer = nil

        for obs in deviceObservers {
            NotificationCenter.default.removeObserver(obs)
        }
        deviceObservers.removeAll()
        renderQueue.sync {
            isShuttingDown = true
            renderTimer?.cancel()
            renderTimer = nil
        }

        if recorder.isRecording || recorder.isFinalizing {
            isFinalizingRecording = true
            if let summary = await recorder.stopRecordingAndValidate() {
                lastCompletedRecording = summary
            }
            isRecording = false
            isRecordingPaused = false
            isFinalizingRecording = false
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

    public func shutdown() {
        cameraReadinessTask?.cancel()
        cameraReadinessTask = nil
        wakingCameraSourceIDs.removeAll()
        cameraReadinessHoldWarning = nil
        isEngineStarted = false
        demandReconcileTimer?.invalidate()
        demandReconcileTimer = nil
        for obs in deviceObservers {
            NotificationCenter.default.removeObserver(obs)
        }
        deviceObservers.removeAll()
        renderQueue.sync {
            isShuttingDown = true
            renderTimer?.cancel()
            renderTimer = nil
        }
        // Last-resort synchronous finalization if called outside `shutdownAsync()` (FIX-03)
        if recorder.isRecording {
            let sem = DispatchSemaphore(value: 0)
            Task.detached { [recorder = self.recorder] in
                _ = await recorder.stopRecording()
                sem.signal()
            }
            _ = sem.wait(timeout: .now() + 4.0)
            isRecording = false
            isRecordingPaused = false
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
        if isEngineStarted {
            reconcileDemandState()
            return
        }
        let persistedPaused = Set(
            project.sources
                .filter { $0.requiresConnectionConfirmation && StudioProject.isNetworkActiveSourceKind($0.kind) }
                .map(\.id)
        )
        let deferred = deferredNetworkSourceIDs.union(persistedPaused)
        let plan = currentDemandPlan()
        sourceManager.syncSources(
            project.sources,
            activeIDs: plan.runningSourceIDs,
            cuePausedIDs: plan.cuePausedSourceIDs,
            deferredStartIDs: deferred
        )
    }

    /// Explicitly confirms a user-selected replacement for a closed window, disconnected display,
    /// or unplugged camera (`FIX-01`). Never called automatically.
    public func confirmSourceReplacement(sourceID: UUID, candidate: SourceReplacementCandidate) {
        guard let idx = project.sources.firstIndex(where: { $0.id == sourceID }) else { return }
        switch project.sources[idx].kind {
        case .appWindow:
            if let wid = candidate.windowID {
                project.sources[idx].windowID = wid
                project.sources[idx].windowTitle = candidate.windowTitle ?? candidate.label
                project.sources[idx].windowOwnerBundleID = candidate.ownerBundleID
                project.sources[idx].windowOwnerAppName = candidate.ownerAppName
                project.sources[idx].name = candidate.label
            }
        case .screenDisplay, .screenRegion:
            if let did = candidate.displayID {
                project.sources[idx].displayID = did
                project.sources[idx].name = candidate.label
            }
        case .webcam:
            if let uid = candidate.cameraUniqueID {
                project.sources[idx].deviceUniqueID = uid
                project.sources[idx].name = candidate.label
            }
        default:
            break
        }
        lostSourceAlerts.removeAll { $0.sourceID == sourceID }
        syncAllSources()
        sourceManager.startProvider(for: sourceID)
        notify("Switched source to \(candidate.label).")
    }

    public func dismissLostSourceAlert(sourceID: UUID) {
        lostSourceAlerts.removeAll { $0.sourceID == sourceID }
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

    /// Resolves a direct SwiftUI `Binding` to the active preset's primary visible camera layer
    /// using the single-source-of-truth `StudioPresentationSafety.resolveAITargetLayer` selector (`FIX-08`),
    /// so hidden cameras above a visible camera are never accidentally bound in Simple Mode.
    public var primaryCameraLayerBinding: Binding<SceneLayer>? {
        var simpleViewProject = project
        simpleViewProject.interfaceMode = .simple
        guard let resolved = StudioPresentationSafety.resolveAITargetLayer(
            in: simpleViewProject,
            editingPresetID: editingPreset?.id,
            selectedLayerID: selectedLayerID
        ) else {
            return selectedLayerBinding
        }
        let targetPresetID = resolved.presetID
        let targetLayerID = resolved.layer.id
        return Binding(
            get: { [weak self] in
                guard let self,
                      let pIdx = self.project.presets.firstIndex(where: { $0.id == targetPresetID }),
                      let lIdx = self.project.presets[pIdx].layers.firstIndex(where: { $0.id == targetLayerID }) else {
                    return SceneLayer(name: "", sourceID: UUID())
                }
                return self.project.presets[pIdx].layers[lIdx]
            },
            set: { [weak self] newVal in
                guard let self,
                      let pIdx = self.project.presets.firstIndex(where: { $0.id == targetPresetID }),
                      let lIdx = self.project.presets[pIdx].layers.firstIndex(where: { $0.id == targetLayerID }) else { return }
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
        switchProgram(to: presetID, kind: kind, cancellingReadinessPoll: true)
    }

    private func switchProgram(to presetID: UUID, kind: TransitionKind, cancellingReadinessPoll: Bool) {
        if cancellingReadinessPoll && (cameraReadinessTask != nil || !wakingCameraSourceIDs.isEmpty) {
            cancelPendingCameraReadinessPoll()
        }
        guard let currentID = project.activePresetID, currentID != presetID else {
            if kind == .cut {
                transitionState = TransitionState(isActive: false)
            }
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
            config.windowOwnerBundleID = windows.first?.ownerBundleID
            config.windowOwnerAppName = windows.first?.appName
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

    /// Returns `true` when any visible global layer draws a screen, window, or region capture (`NEW-02` / `NEW-03`).
    public func hasVisibleGlobalCaptureLayer() -> Bool {
        StudioPresentationSafety.hasVisibleGlobalCaptureLayer(in: project)
    }

    /// Returns `true` when `preset` contains at least one visible camera layer and zero visible screen/window/region layers.
    public func isCleanCameraOnlyPreset(_ preset: ScenePreset) -> Bool {
        StudioPresentationSafety.isCleanCameraOnlyPreset(preset, in: project)
    }

    /// Returns `true` only when cutting Program to `preset` guarantees a clean camera-only picture with zero global capture layers.
    public func isSafeReturnCameraDestination(_ preset: ScenePreset) -> Bool {
        StudioPresentationSafety.isSafeReturnCameraDestination(preset, in: project)
    }

    /// Honest destination label for ordinary Privacy Hold resume controls (`NEW-03`).
    public var currentHoldResumeDestinationLabel: String {
        StudioPresentationSafety.holdResumeDestinationLabel(for: project)
    }

    /// Shares a 1080p-auto-fitted presentation screen/window in a reusable presentation scene with Presenter Bubble,
    /// preserving the user's original camera-only scene intact and pruning unreferenced presentation sources (`NEW-02`).
    public func shareScreenWithPresenterBubble(displayID: UInt32? = nil, window: DiscoveredWindow? = nil) {
        cancelPendingCameraReadinessPoll()
        let result = StudioPresentationSafety.applyShareWithPresenterBubble(
            to: &project,
            prePresentationCameraPresetID: &prePresentationCameraPresetID,
            reusablePresentationPresetID: &reusablePresentationPresetID,
            displayID: displayID,
            window: window
        )
        for oldID in result.removedSourceIDs {
            deferredNetworkSourceIDs.remove(oldID)
            lostSourceAlerts.removeAll { $0.sourceID == oldID }
        }
        switchProgram(to: result.presentationPresetID, kind: .cut)
        syncAllSources()
        syncRenderSnapshot()
        notify("Sharing \(result.createdSourceName) with Presenter Bubble.")
    }

    /// Returns Program to a verified camera-only scene in 1 click (`NEW-02` / `NEW-03`).
    /// Cuts while Privacy Hold remains active, verifies zero global or preset screen/window capture layers,
    /// verifies a real frame is ready from the destination camera before lifting Privacy Hold,
    /// and keeps Privacy Hold active (failing closed & muted) if no verified camera-only destination or
    /// live camera frame is available.
    @discardableResult
    public func returnToCameraScene() -> Bool {
        let baseOutcome = StudioPresentationSafety.evaluateReturnToCamera(
            in: project,
            preferredCameraPresetID: prePresentationCameraPresetID,
            isPrivacyHoldActive: isPrivacyHoldActive,
            currentMasterMuted: isMasterMuted,
            preHoldMasterMuted: preHoldMasterMuted,
            targetCameraHasFreshFrame: true
        )

        guard baseOutcome.succeeded, let targetID = baseOutcome.targetPresetID else {
            if !isPrivacyHoldActive {
                activatePrivacyHold(message: baseOutcome.reason)
            } else {
                notify(baseOutcome.reason)
            }
            return false
        }

        // Cut Program directly to the verified camera-only scene WHILE Hold remains active (cancelling transitions).
        switchProgram(to: targetID, kind: .cut, cancellingReadinessPoll: false)

        // Verify Program is genuinely on the clean camera-only destination before lifting Hold.
        guard let verified = activePreset,
              verified.id == targetID,
              isSafeReturnCameraDestination(verified) else {
            syncAllSources()
            syncRenderSnapshot()
            if !isPrivacyHoldActive {
                activatePrivacyHold(message: "Could not verify camera-only scene — Privacy Hold enabled.")
            }
            return false
        }

        let targetCameraSourceIDs = Set(
            verified.layers
                .filter { $0.isVisible && $0.transform.opacity > 0.001 }
                .map(\.sourceID)
        )

        if baseOutcome.shouldLiftHold {
            // Wake destination camera(s) while Privacy Hold + mute remain on air so we can check for a real frame (`NEW-03`).
            wakingCameraSourceIDs = targetCameraSourceIDs
            syncAllSources()
            syncRenderSnapshot()

            let hasReadyFrameNow = targetCameraSourceIDs.contains { id in
                sourceManager.pixelBuffer(for: id) != nil || sourceManager.frame(for: id) != nil
            }
            if hasReadyFrameNow {
                wakingCameraSourceIDs.removeAll()
                cameraReadinessHoldWarning = nil
                deactivatePrivacyHold(message: baseOutcome.reason)
                return true
            }

            // No camera frame available yet: keep Privacy Hold card & master mute active and wait briefly
            // for hardware startup (or fail closed if the camera is unplugged/blocked/withheld).
            cameraReadinessTask?.cancel()
            cameraReadinessHoldWarning = "Waiting for camera frame — Privacy Hold kept active."
            notify("Waiting for a live camera frame before resuming from Privacy Hold…")
            cameraReadinessTask = Task { @MainActor [weak self] in
                let deadline = CACurrentMediaTime() + 2.5
                while !Task.isCancelled && CACurrentMediaTime() < deadline {
                    try? await Task.sleep(nanoseconds: 60_000_000)
                    guard !Task.isCancelled,
                          let self,
                          self.isPrivacyHoldActive,
                          self.activePreset?.id == targetID else { return }
                    let ready = targetCameraSourceIDs.contains { id in
                        self.sourceManager.pixelBuffer(for: id) != nil || self.sourceManager.frame(for: id) != nil
                    }
                    if ready,
                       let current = self.activePreset,
                       current.id == targetID,
                       self.isSafeReturnCameraDestination(current) {
                        self.cameraReadinessTask = nil
                        self.wakingCameraSourceIDs.removeAll()
                        self.cameraReadinessHoldWarning = nil
                        self.deactivatePrivacyHold(message: baseOutcome.reason)
                        return
                    }
                }
                guard let self, !Task.isCancelled, self.isPrivacyHoldActive, self.activePreset?.id == targetID else { return }
                self.cameraReadinessTask = nil
                self.wakingCameraSourceIDs.removeAll()
                self.reconcileDemandState()
                self.cameraReadinessHoldWarning = "Camera not producing frames yet — Privacy Hold kept active. Pick another camera or click Resume Anyway."
                self.notify(self.cameraReadinessHoldWarning ?? "Camera unavailable — Privacy Hold kept active.")
            }
            return false
        }

        syncAllSources()
        syncRenderSnapshot()
        return true
    }

    private func cancelPendingCameraReadinessPoll() {
        cameraReadinessTask?.cancel()
        cameraReadinessTask = nil
        cameraReadinessHoldWarning = nil
        if !wakingCameraSourceIDs.isEmpty {
            wakingCameraSourceIDs.removeAll()
            reconcileDemandState()
        }
    }

    private func activatePrivacyHold(message: String) {
        cancelPendingCameraReadinessPoll()
        guard !isPrivacyHoldActive else {
            notify(message)
            return
        }
        preHoldMasterMuted = isMasterMuted
        isPrivacyHoldActive = true
        isMasterMuted = true
        audioMixer.setMasterMuted(true)
        let holdSize = project.resolution.size
        let fps = max(15, project.frameRate.rawValue)
        renderQueue.async { [weak self] in
            guard let self else { return }
            let hostPTS = CMClockGetTime(CMClockGetHostTimeClock())
            if let holdPB = self.makePrivacyHoldPixelBufferOnRenderQueue(size: holdSize) {
                self.snapshotLock.lock()
                self.lastProgramPixelBuffer = holdPB
                self.snapshotLock.unlock()
                self.videoSurfaceBus.enqueue(pixelBuffer: holdPB, channel: .program, presentationTime: hostPTS)
                if self.virtualCamera.shouldPublishFrames {
                    self.virtualCamera.publishFrame(holdPB, fps: fps)
                }
            } else {
                self.snapshotLock.lock()
                self.lastProgramPixelBuffer = nil
                self.snapshotLock.unlock()
            }
        }
        notify(message)
    }

    private func deactivatePrivacyHold(message: String) {
        cameraReadinessTask?.cancel()
        cameraReadinessTask = nil
        wakingCameraSourceIDs.removeAll()
        cameraReadinessHoldWarning = nil
        guard isPrivacyHoldActive else { return }
        isPrivacyHoldActive = false
        isMasterMuted = preHoldMasterMuted
        audioMixer.setMasterMuted(preHoldMasterMuted)
        notify(message)
    }

    /// Instant Privacy Hold (`NEW-03`): switches all outputs to a clean `"Back Shortly"` card,
    /// suspends camera/screen/media capture, hides private overlays, and mutes PrismCam audio buses.
    /// Immediately overwrites cached program buffers so MCP/user snapshots can never leak a pre-hold frame.
    public func togglePrivacyHold() {
        if !isPrivacyHoldActive {
            activatePrivacyHold(message: "Privacy Hold active — camera & FocalBay audio paused.")
        } else {
            let dest = currentHoldResumeDestinationLabel
            deactivatePrivacyHold(message: "Resumed \(dest) from Privacy Hold.")
        }
    }

    /// Saves the active camera layer's current look as the remembered default for this physical camera (`NEW-04`).
    public func saveDeviceLookPresetForActiveCamera(targetLayerID: UUID? = nil) {
        guard let target = resolveAITargetLayerLocation(preferredLayerID: targetLayerID),
              let src = project.sources.first(where: { $0.id == target.layer.sourceID }),
              let uid = src.deviceUniqueID, !uid.isEmpty else {
            notify("Select a physical webcam first.")
            return
        }
        project.deviceLookPresets[uid] = target.layer.color
        saveProjectQuietly()
        notify("Saved look preset for \(src.name).")
    }

    /// Applies a previously saved per-camera look preset when switching hardware cameras (`NEW-04`).
    public func applySavedDeviceLookPresetIfAvailable(for sourceID: UUID) {
        guard let src = project.sources.first(where: { $0.id == sourceID }),
              let uid = src.deviceUniqueID,
              let savedColor = project.deviceLookPresets[uid] else { return }
        for pIdx in project.presets.indices {
            for lIdx in project.presets[pIdx].layers.indices where project.presets[pIdx].layers[lIdx].sourceID == sourceID {
                project.presets[pIdx].layers[lIdx].color = savedColor
            }
        }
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
        audioMixer.setActiveMicrophoneDevice(uniqueID: project.activeMicrophoneDeviceUniqueID)
        audioMixer.setVirtualAudioMixMinus(project.virtualAudioMixMinusEnabled)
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

    public func setActiveMicrophone(uniqueID: String?) {
        project.activeMicrophoneDeviceUniqueID = uniqueID
        // Keep legacy per-strip microphone UID aligned for backward compatibility
        for idx in project.audioChannels.indices where project.audioChannels[idx].kind == .microphone {
            project.audioChannels[idx].deviceUniqueID = uniqueID
        }
        syncAudioChannels()
    }

    public func setVirtualAudioMixMinus(_ enabled: Bool) {
        project.virtualAudioMixMinusEnabled = enabled
        audioMixer.setVirtualAudioMixMinus(enabled)
    }

    public func restartRTMPDestination(_ destinationID: UUID) {
        rtmpStreamer.restartDestination(destinationID)
        notify("Reconnecting stream destination…")
    }

    public func refreshRecentRecordings() async {
        let summaries = await VideoRecorder.scanRecentRecordings(in: project.recording.outputDirectory, maxCount: 8)
        recentRecordings = summaries
    }

    public func toggleMasterMute() {
        isMasterMuted.toggle()
        audioMixer.setMasterMuted(isMasterMuted)
    }

    public func triggerSoundboardPad(_ pad: SoundboardPad) {
        audioMixer.triggerSoundboardPad(pad)
    }

    public func toggleRecording() {
        if isFinalizingRecording {
            notify("Finalizing previous recording…")
            return
        }
        if recorder.isRecording {
            isFinalizingRecording = true
            Task { @MainActor [weak self] in
                guard let self else { return }
                let summary = await self.recorder.stopRecordingAndValidate()
                self.isRecordingPaused = false
                self.isFinalizingRecording = false
                self.isRecording = false
                self.reconcileDemandState()
                if let summary {
                    self.lastCompletedRecording = summary
                    await self.refreshRecentRecordings()
                    if summary.isPlayable {
                        let audioTag = summary.hasAudio ? "video + audio" : "video only"
                        self.notify("Saved \(summary.url.lastPathComponent) (\(String(format: "%.1fs", summary.durationSeconds)), \(audioTag))")
                    } else {
                        self.notify("Recording saved with warning: \(summary.errorMessage ?? "could not verify")")
                    }
                }
            }
        } else {
            do {
                let url = try recorder.startRecording(
                    config: project.recording,
                    resolution: project.resolution,
                    fps: project.frameRate.rawValue,
                    includeAudio: project.recording.includeAudio
                )
                isRecording = true
                isRecordingPaused = false
                reconcileDemandState()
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
            reconcileDemandState()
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
                reconcileDemandState()
                notify("Connecting to \(enabled.count) stream destination(s)…")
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
        cancelPendingCameraReadinessPoll()
        let data = try Data(contentsOf: url)
        let loaded = try ProjectSerializer.decode(data)
        let (sanitized, deferredNetIDs) = loaded.sanitizedForUntrustedImport()

        lanBroadcaster.stop()
        mcpServer.stop()
        ndiBroadcaster.stop()
        deferredNetworkSourceIDs = deferredNetIDs

        project = sanitized
        prePresentationCameraPresetID = nil
        reusablePresentationPresetID = nil
        applyResolution(project.resolution)
        applyFrameRate(project.frameRate)
        virtualCamera.isEnabled = project.virtualCameraEnabled
        // Honor demand-driven source filtering right on import (preserving deferred network pause) (`OPT-01`).
        syncAllSources()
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
            For security, FocalBay paused \(networkSources.count) network source(s) from "\(sanitized.name)", disabled RTMP destinations, LAN/NDI broadcasting & webhooks, and removed modifier-less hotkeys:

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

    /// Human-readable label of the exact layer & scene Auto-Tune will modify (`FIX-08`).
    public var currentAITargetDescription: String {
        guard let target = resolveAITargetLayerLocation() else {
            return "No active camera layer"
        }
        let presetName = project.presets[target.presetIndex].name
        let scope = project.studioModeEnabled ? "Preview" : "Program"
        return "\(target.layer.name) · \(presetName) (\(scope))"
    }

    private func resolveAITargetLayerLocation(
        preferredLayerID: UUID? = nil,
        preferredPresetID: UUID? = nil
    ) -> (presetID: UUID, presetIndex: Int, layerIndex: Int, layer: SceneLayer)? {
        StudioPresentationSafety.resolveAITargetLayer(
            in: project,
            editingPresetID: editingPreset?.id ?? activePreset?.id,
            selectedLayerID: selectedLayerID,
            preferredLayerID: preferredLayerID,
            preferredPresetID: preferredPresetID
        )
    }

    public func currentAITargetColorAndHardware() -> (ColorAdjustment, CameraHardwareSettings?) {
        guard let target = resolveAITargetLayerLocation() else {
            return (ColorAdjustment(), nil)
        }
        let hw = project.sources.first(where: { $0.id == target.layer.sourceID })?.cameraHardware
        return (target.layer.color, hw)
    }

    /// Captures a clean, resized vision-ready JPEG of the current live program/camera frame.
    /// Refuses capture while Privacy Hold is active so pre-hold camera/screen frames never leak (`NEW-03`).
    public func captureVisionSnapshotJPEG(maxWidth: Int = 768) -> Data? {
        guard !isPrivacyHoldActive else { return nil }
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

    /// Runs instant, 100% offline Face-Aware Apple Silicon Auto-Tune on the **target layer's actual source frame**
    /// (so Studio Mode Preview tunes the preview feed, never the on-air program feed) (`FIX-08`).
    @discardableResult
    public func runOnDeviceFaceAwareAutoTune(
        goal: AIStudioGoal,
        targetLayerID: UUID? = nil,
        targetPresetID: UUID? = nil
    ) -> AIStudioLookRecipe? {
        guard let target = resolveAITargetLayerLocation(preferredLayerID: targetLayerID, preferredPresetID: targetPresetID) else {
            notify("No camera layer available to auto-tune.")
            return nil
        }
        let targetPB: CVPixelBuffer? =
            sourceManager.pixelBuffer(for: target.layer.sourceID) ??
            (project.studioModeEnabled ? videoSurfaceBus.latestPixelBuffer(for: .preview) : nil) ??
            latestProgramPixelBufferSnapshot()
        guard let pb = targetPB else {
            notify("No live camera frame available yet to analyze.")
            return nil
        }
        let (recipe, _) = OnDeviceFaceAwareAutoTuner.analyze(
            pixelBuffer: pb,
            currentColor: target.layer.color,
            goal: goal
        )
        applyAILookRecipe(
            recipe,
            sourceLabel: "Auto-Tune",
            targetLayerID: target.layer.id,
            targetPresetID: target.presetID
        )
        return recipe
    }

    /// Safely applies a clamped `AIStudioLookRecipe` keyed by stable `(presetID, layerID, sourceID)`
    /// with an independent per-layer Undo stack (`FIX-08`).
    public func applyAILookRecipe(
        _ recipe: AIStudioLookRecipe,
        sourceLabel: String = "Auto-Tune",
        targetLayerID: UUID? = nil,
        targetPresetID: UUID? = nil
    ) {
        guard let target = resolveAITargetLayerLocation(preferredLayerID: targetLayerID, preferredPresetID: targetPresetID) else { return }
        let safe = recipe.clamped()

        let srcHW = project.sources.first(where: { $0.id == target.layer.sourceID })?.cameraHardware
        let snap = AILookUndoSnapshot(
            presetID: target.presetID,
            layerID: target.layer.id,
            sourceID: target.layer.sourceID,
            color: target.layer.color,
            face: target.layer.faceTracking,
            virtualBG: target.layer.virtualBackground,
            hardware: srcHW
        )
        var stack = aiUndoStacksByLayer[target.layer.id] ?? []
        stack.append(snap)
        if stack.count > 10 { stack.removeFirst() }
        aiUndoStacksByLayer[target.layer.id] = stack
        aiLastEditedLayerID = target.layer.id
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

        aiAppliedLookBackup = (target.presetID, target.layer.id, updatedLayer.color, updatedLayer.faceTracking, updatedLayer.virtualBackground)
        lastAIRecipe = safe
        canRevertAILook = true
        notify("\(sourceLabel): \(safe.summary)")
    }

    private func activeUndoSnapshotForCompareOrRevert(preferredLayerID: UUID? = nil) -> AILookUndoSnapshot? {
        if let target = resolveAITargetLayerLocation(preferredLayerID: preferredLayerID),
           let latest = aiUndoStacksByLayer[target.layer.id]?.last {
            return latest
        }
        if let lastID = aiLastEditedLayerID,
           let latest = aiUndoStacksByLayer[lastID]?.last {
            return latest
        }
        return nil
    }

    /// Toggles live Before / After comparison on the real video feed without losing the tuned look (`FIX-08`).
    public func setCompareOriginalLook(_ showOriginal: Bool, targetLayerID: UUID? = nil) {
        guard let snap = activeUndoSnapshotForCompareOrRevert(preferredLayerID: targetLayerID),
              let pIdx = project.presets.firstIndex(where: { $0.id == snap.presetID }),
              let lIdx = project.presets[pIdx].layers.firstIndex(where: { $0.id == snap.layerID }) else {
            return
        }
        if showOriginal && !isComparingOriginalLook {
            let cur = project.presets[pIdx].layers[lIdx]
            aiAppliedLookBackup = (snap.presetID, snap.layerID, cur.color, cur.faceTracking, cur.virtualBackground)
            project.presets[pIdx].layers[lIdx].color = snap.color
            project.presets[pIdx].layers[lIdx].faceTracking = snap.face
            project.presets[pIdx].layers[lIdx].virtualBackground = snap.virtualBG
            isComparingOriginalLook = true
        } else if !showOriginal && isComparingOriginalLook,
                  let applied = aiAppliedLookBackup,
                  applied.layerID == snap.layerID {
            project.presets[pIdx].layers[lIdx].color = applied.color
            project.presets[pIdx].layers[lIdx].faceTracking = applied.face
            project.presets[pIdx].layers[lIdx].virtualBackground = applied.virtualBG
            isComparingOriginalLook = false
        }
    }

    /// Restores the exact pre-Auto-Tune settings for the targeted layer by stable UUID (`FIX-08`).
    public func revertAILookRecipe(targetLayerID: UUID? = nil) {
        guard let snap = activeUndoSnapshotForCompareOrRevert(preferredLayerID: targetLayerID) else { return }
        if let pIdx = project.presets.firstIndex(where: { $0.id == snap.presetID }),
           let lIdx = project.presets[pIdx].layers.firstIndex(where: { $0.id == snap.layerID }) {
            project.presets[pIdx].layers[lIdx].color = snap.color
            project.presets[pIdx].layers[lIdx].faceTracking = snap.face
            project.presets[pIdx].layers[lIdx].virtualBackground = snap.virtualBG
        }
        if let hw = snap.hardware,
           let sIdx = project.sources.firstIndex(where: { $0.id == snap.sourceID }) {
            project.sources[sIdx].cameraHardware = hw
            if let camProvider = sourceManager.provider(for: snap.sourceID) as? WebcamSourceProvider {
                camProvider.applyHardwareSettings(hw)
            }
        }
        if var stack = aiUndoStacksByLayer[snap.layerID], !stack.isEmpty {
            stack.removeLast()
            if stack.isEmpty {
                aiUndoStacksByLayer.removeValue(forKey: snap.layerID)
            } else {
                aiUndoStacksByLayer[snap.layerID] = stack
            }
        }
        aiAppliedLookBackup = nil
        isComparingOriginalLook = false
        canRevertAILook = !aiUndoStacksByLayer.isEmpty
        notify("Restored previous picture settings.")
    }

    // MARK: - 10-Second Local "Check My Setup" Self-Test (NEW-01)

    /// Verifies PrismCam's virtual camera end-to-end by opening an independent local `AVCaptureSession`
    /// reading `"PrismCam Studio Camera"` while rendering moving numbered frames, plus checking mic & permissions.
    public nonisolated static func hasActiveLiveOutputsBlockingSetupCheck(
        isRecording: Bool,
        isStreaming: Bool,
        externalVirtualCamViewers: Int,
        ndiEnabled: Bool,
        ndiSending: Bool,
        lanEnabled: Bool,
        lanActive: Bool,
        cleanFeedOpen: Bool
    ) -> Bool {
        StudioPresentationSafety.hasActiveLiveOutputsBlockingSetupCheck(
            isRecording: isRecording,
            isStreaming: isStreaming,
            externalVirtualCamViewers: externalVirtualCamViewers,
            ndiEnabled: ndiEnabled,
            ndiSending: ndiSending,
            lanEnabled: lanEnabled,
            lanActive: lanActive,
            cleanFeedOpen: cleanFeedOpen
        )
    }

    public func runSetupCheck() async {
        guard !isRunningSetupCheck else { return }

        let micGranted = AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
        let screenGranted = CGPreflightScreenCaptureAccess()
        let activeMicName: String = {
            if let uid = project.activeMicrophoneDeviceUniqueID,
               let match = microphones.first(where: { $0.uniqueID == uid }) {
                return match.name
            }
            return microphones.first?.name ?? "System Default"
        }()

        // Refuse to override an active call, recording, broadcast, or Privacy Hold with test frames (`NEW-01`).
        if isPrivacyHoldActive {
            lastSetupCheckResult = SetupCheckResult(
                passed: false,
                microphoneName: activeMicName,
                microphonePermissionGranted: micGranted,
                screenPermissionGranted: screenGranted,
                virtualCameraStatus: virtualCamera.currentViewerStatus,
                summary: "Turn off Privacy Hold before running Check Setup.",
                guidance: ["Privacy Hold keeps your output locked to the Back Shortly card."]
            )
            return
        }
        // Pure helper check covering EVERY live output path before running Check Setup (`NEW-01`).
        let hasLiveExternalOutputs = Self.hasActiveLiveOutputsBlockingSetupCheck(
            isRecording: isRecording,
            isStreaming: isStreaming,
            externalVirtualCamViewers: virtualCamera.externalViewerStatus.count,
            ndiEnabled: project.ndiOutputEnabled,
            ndiSending: ndiBroadcaster.isSending,
            lanEnabled: project.lanBroadcastEnabled,
            lanActive: lanBroadcaster.wantsFrameNow || lanBroadcaster.connectedClientCount > 0,
            cleanFeedOpen: isCleanFeedWindowOpen
        )
        if hasLiveExternalOutputs {
            lastSetupCheckResult = SetupCheckResult(
                passed: false,
                microphoneName: activeMicName,
                microphonePermissionGranted: micGranted,
                screenPermissionGranted: screenGranted,
                virtualCameraStatus: virtualCamera.currentViewerStatus,
                summary: "Finish your active call, broadcast, recording, or clean feed before running Check Setup.",
                guidance: ["Check Setup temporarily sends numbered test frames to verify live virtual camera motion and never interrupts live outputs."]
            )
            return
        }

        isRunningSetupCheck = true
        setupCheckOverlayFrameCounter = 0
        syncRenderSnapshot()

        let previousVCamEnabled = project.virtualCameraEnabled
        if !previousVCamEnabled {
            project.virtualCameraEnabled = true
            virtualCamera.isEnabled = true
        }
        virtualCamera.internalTestViewerCount += 1
        reconcileDemandState()

        defer {
            virtualCamera.internalTestViewerCount = max(0, virtualCamera.internalTestViewerCount - 1)
            if !previousVCamEnabled {
                project.virtualCameraEnabled = false
                virtualCamera.isEnabled = false
            }
            isRunningSetupCheck = false
            setupCheckOverlayFrameCounter = 0
            syncRenderSnapshot()
            reconcileDemandState()
        }

        // Locate FocalBay Virtual Camera (by stable modelID or display name / legacy PrismCam name)
        let discovery = AVCaptureDevice.DiscoverySession(
            deviceTypes: [.external, .builtInWideAngleCamera],
            mediaType: .video,
            position: .unspecified
        )
        let vcamDevice = discovery.devices.first(where: {
            $0.modelID == PrismCamVirtualCameraConstants.modelID ||
            $0.localizedName.localizedCaseInsensitiveContains("FocalBay") ||
            $0.localizedName.localizedCaseInsensitiveContains("PrismCam") ||
            $0.manufacturer.localizedCaseInsensitiveContains("FocalBay") ||
            $0.manufacturer.localizedCaseInsensitiveContains("PrismCam")
        })

        guard let vcamDevice else {
            var tips: [String] = []
            let wasPreviouslyActivated = UserDefaults.standard.string(forKey: VirtualCameraController.activatedExtensionVersionDefaultsKey) != nil
            if virtualCamera.state == .needsApproval || (virtualCamera.isExtensionBundled && wasPreviouslyActivated) {
                tips.append("Open System Settings → General → Login Items & Extensions → Camera Extensions (ⓘ) and enable FocalBay Virtual Camera, then relaunch FocalBay once if needed.")
            } else if virtualCamera.state != .active {
                tips.append("Click Install / Update Virtual Camera in the Virtual Camera menu and approve it in System Settings → Login Items & Extensions.")
            } else {
                tips.append("macOS has not exposed FocalBay Virtual Camera yet — enable it in System Settings → Camera Extensions, or relaunch FocalBay.")
            }
            if !micGranted { tips.append("Grant Microphone access in System Settings → Privacy & Security.") }
            lastSetupCheckResult = SetupCheckResult(
                passed: false,
                microphoneName: activeMicName,
                microphonePermissionGranted: micGranted,
                screenPermissionGranted: screenGranted,
                virtualCameraStatus: virtualCamera.currentViewerStatus,
                summary: "Virtual camera device not visible to macOS apps yet.",
                guidance: tips
            )
            return
        }

        final class FrameProbeDelegate: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate, @unchecked Sendable {
            private let lock = NSLock()
            let startTime = CACurrentMediaTime()
            var firstFrameMs: Double?
            var totalFrames: Int = 0
            var uniqueHashes: Set<UInt64> = []
            var width: Int = 0
            var height: Int = 0

            func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
                guard let pb = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
                let now = CACurrentMediaTime()
                let w = CVPixelBufferGetWidth(pb)
                let h = CVPixelBufferGetHeight(pb)
                CVPixelBufferLockBaseAddress(pb, .readOnly)
                var hash: UInt64 = 1469598103934665603
                if let base = CVPixelBufferGetBaseAddress(pb) {
                    let bpr = CVPixelBufferGetBytesPerRow(pb)
                    let ptr = base.assumingMemoryBound(to: UInt8.self)
                    let stepY = max(1, h / 16)
                    let stepX = max(1, w / 16)
                    for y in stride(from: 0, to: h, by: stepY) {
                        for x in stride(from: 0, to: w, by: stepX) {
                            let off = y * bpr + x * 4
                            if off + 2 < h * bpr {
                                hash ^= UInt64(ptr[off]) | (UInt64(ptr[off + 1]) << 8) | (UInt64(ptr[off + 2]) << 16)
                                hash &*= 1099511628211
                            }
                        }
                    }
                }
                CVPixelBufferUnlockBaseAddress(pb, .readOnly)

                lock.lock()
                if firstFrameMs == nil {
                    firstFrameMs = (now - startTime) * 1000.0
                }
                totalFrames += 1
                uniqueHashes.insert(hash)
                width = w
                height = h
                lock.unlock()
            }

            func snapshot() -> (firstMs: Double?, total: Int, unique: Int, w: Int, h: Int) {
                lock.lock()
                defer { lock.unlock() }
                return (firstFrameMs, totalFrames, uniqueHashes.count, width, height)
            }
        }

        let probe = FrameProbeDelegate()
        let session = AVCaptureSession()
        let output = AVCaptureVideoDataOutput()
        let probeQueue = DispatchQueue(label: "com.prismcam.setupcheck.probe", qos: .userInitiated)
        let sessionQueue = DispatchQueue(label: "com.prismcam.setupcheck.session", qos: .userInitiated)

        // Configure and start AVCaptureSession off `@MainActor` so UI never stalls while CMIO connects (`NEW-01`).
        let startError: Error? = await withCheckedContinuation { continuation in
            sessionQueue.async {
                do {
                    let input = try AVCaptureDeviceInput(device: vcamDevice)
                    guard session.canAddInput(input) else {
                        throw NSError(domain: "PrismCamSetupCheck", code: 1, userInfo: [NSLocalizedDescriptionKey: "Cannot attach virtual camera input"])
                    }
                    session.addInput(input)
                    output.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_32BGRA)]
                    output.setSampleBufferDelegate(probe, queue: probeQueue)
                    guard session.canAddOutput(output) else {
                        throw NSError(domain: "PrismCamSetupCheck", code: 2, userInfo: [NSLocalizedDescriptionKey: "Cannot attach video probe output"])
                    }
                    session.addOutput(output)
                    session.startRunning()
                    continuation.resume(returning: nil)
                } catch {
                    continuation.resume(returning: error)
                }
            }
        }
        if let startError {
            lastSetupCheckResult = SetupCheckResult(
                passed: false,
                microphoneName: activeMicName,
                microphonePermissionGranted: micGranted,
                screenPermissionGranted: screenGranted,
                virtualCameraStatus: virtualCamera.currentViewerStatus,
                summary: "Could not open FocalBay Virtual Camera: \(startError.localizedDescription)",
                guidance: ["Check Camera permission in System Settings → Privacy & Security."]
            )
            return
        }

        // Pump moving test counter for up to 5 seconds (stops early once >= 8 unique frames arrive!)
        for step in 1...50 {
            setupCheckOverlayFrameCounter = step
            syncRenderSnapshot()
            try? await Task.sleep(nanoseconds: 100_000_000)
            let snap = probe.snapshot()
            if snap.unique >= 8 && step >= 12 {
                break
            }
        }

        // Tear down probe delegate & AVCaptureSession cleanly off `@MainActor`.
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            sessionQueue.async {
                output.setSampleBufferDelegate(nil, queue: nil)
                if session.isRunning {
                    session.stopRunning()
                }
                continuation.resume()
            }
        }

        let finalSnap = probe.snapshot()
        let isFrozen = finalSnap.total > 0 && finalSnap.unique <= 1
        let passed = finalSnap.total >= 5 && !isFrozen && finalSnap.w > 0 && finalSnap.h > 0
        var guidance: [String] = []
        if finalSnap.total == 0 {
            guidance.append("No frames reached FocalBay Virtual Camera. Confirm Virtual Camera is active or relaunch FocalBay.")
        } else if isFrozen {
            guidance.append("Frames arrived but stayed identical (frozen). Check your selected webcam or scene source.")
        }
        if !micGranted {
            guidance.append("Microphone permission is not granted (only needed for recording, streaming, or virtual audio output).")
        }
        if !screenGranted {
            guidance.append("Screen Recording permission is not granted yet (only needed when sharing your screen or window).")
        }

        let latencyStr = finalSnap.firstMs.map { String(format: "%.0f ms", $0) } ?? "—"
        let summary = passed
            ? "Verified live video (\(finalSnap.w)×\(finalSnap.h), first frame \(latencyStr), \(finalSnap.unique) unique frames). Mic: \(activeMicName)."
            : (finalSnap.total == 0 ? "No video frames received from Virtual Camera." : "Virtual camera frame appeared frozen (\(finalSnap.total) identical frames).")

        lastSetupCheckResult = SetupCheckResult(
            passed: passed,
            firstFrameLatencyMs: finalSnap.firstMs,
            uniqueFrameCount: finalSnap.unique,
            isFrozen: isFrozen,
            negotiatedWidth: finalSnap.w,
            negotiatedHeight: finalSnap.h,
            microphoneName: activeMicName,
            microphonePermissionGranted: micGranted,
            screenPermissionGranted: screenGranted,
            virtualCameraStatus: virtualCamera.currentViewerStatus,
            summary: summary,
            guidance: guidance
        )
    }

    public func setMCPServerEnabled(_ enabled: Bool) {
        project.mcpServerEnabled = enabled
        if enabled {
            configureMCPServerHandlers()
            mcpServer.start(port: project.mcpServerPort)
            notify("Starting Local AI Bridge (MCP) over private local socket…")
        } else {
            mcpServer.stop()
            isMCPServerRunning = false
            activeMCPClientName = nil
            notify("Local AI Bridge (MCP) stopped.")
        }
        saveProjectQuietly()
    }

    public func disconnectActiveMCPSessions() {
        mcpServer.disconnectAllSessions()
        activeMCPClientName = nil
        notify("Disconnected active AI (MCP) session — next client will require approval.")
    }

    /// Safely adds or updates ONLY the `"prismcam-studio"` entry inside Claude Desktop's config
    /// after explicit user confirmation — storing zero plaintext tokens (auth reads from macOS Keychain).
    public func installIntoClaudeDesktopConfig() {
        let configDir = URL(fileURLWithPath: NSHomeDirectory())
            .appendingPathComponent("Library/Application Support/Claude", isDirectory: true)
        let configURL = configDir.appendingPathComponent("claude_desktop_config.json")
        let execPath = Bundle.main.executableURL?.path ?? "/Applications/FocalBay.app/Contents/MacOS/FocalBay"
        let args: [String] = project.mcpServerPort == LocalMCPServer.defaultPort
            ? ["--mcp-bridge"]
            : ["--mcp-bridge", "--mcp-port", "\(project.mcpServerPort)"]

        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = "Connect FocalBay to Claude Desktop?"
        alert.informativeText = """
        This adds a "focalbay" MCP entry to:
        \(configURL.path)

        Zero secrets or tokens are written to the file — FocalBay authenticates locally via macOS Keychain over a private local Unix socket only when Local AI Bridge is enabled.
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
            // Cleanly migrate any legacy PrismCam Studio bridge entry if it pointed to PrismCam Studio.app
            if let legacyEntry = servers["prismcam-studio"] as? [String: Any],
               let legacyCmd = legacyEntry["command"] as? String,
               legacyCmd.contains("PrismCam Studio.app") {
                servers.removeValue(forKey: "prismcam-studio")
            }
            servers["focalbay"] = [
                "command": execPath,
                "args": args
            ]
            root["mcpServers"] = servers
            let outData = try JSONSerialization.data(withJSONObject: root, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
            try outData.write(to: resolvedURL, options: .atomic)
            if !project.mcpServerEnabled {
                setMCPServerEnabled(true)
            }
            notify("Connected! Restart Claude Desktop once, then say \"Optimize my FocalBay\".")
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
                        self.notify("Local AI Bridge failed to start: \(err)")
                    }
                }
            }
        }
        mcpServer.onActiveSessionChanged = { [weak self] session in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.activeMCPClientName = session?.verifiedDisplayName
            }
        }
        mcpServer.onActivity = { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if self.activeMCPClientName == nil, let live = self.mcpServer.activeClientSession {
                    self.activeMCPClientName = live.verifiedDisplayName
                }
            }
        }
        mcpServer.onApproveSession = { [weak self] info in
            guard let engine = self else { return false }
            return await MainActor.run {
                NSApp.activate(ignoringOtherApps: true)
                let (headline, isCritical) = LocalMCPServer.approvalDialogPresentation(for: info)
                let alert = NSAlert()
                alert.alertStyle = isCritical ? .critical : .warning
                alert.messageText = headline
                let pidLine = info.parentPID > 0 ? " (PID \(info.parentPID))" : ""
                var detailLines: [String] = []
                if let code = info.pairingCode, !code.isEmpty {
                    detailLines.append("Pairing Code: \(code)")
                    detailLines.append("Only click Allow if your AI chat just displayed code \(code).")
                    detailLines.append("")
                }
                detailLines.append("Started by (as reported by macOS):")
                detailLines.append("• Process: \(info.verifiedDisplayName)\(pidLine)")
                detailLines.append("• Path: \(info.clientPath)")
                detailLines.append("• Signature: \(info.signingIdentity)")
                if info.processChain.count > 1 {
                    detailLines.append("• Launcher chain:")
                    for hop in info.processChain {
                        detailLines.append("    ↳ \(hop)")
                    }
                }
                detailLines.append("")
                detailLines.append("While connected, it can capture snapshots of your full program output (including any shared screen), tune picture & camera settings, and switch presets until the AI app exits, you click Disconnect, or you turn off Local AI Bridge.")
                alert.informativeText = detailLines.joined(separator: "\n")

                // Default button (Return) AND initial keyboard focus (Spacebar when Keyboard Navigation is enabled)
                // are strictly on "Deny"; "Allow for This Session" has no key equivalent so accidental keypresses never approve.
                let denyBtn = alert.addButton(withTitle: "Deny")
                denyBtn.keyEquivalent = "\r"
                let allowBtn = alert.addButton(withTitle: "Allow for This Session")
                allowBtn.keyEquivalent = ""
                alert.layout()
                alert.window.initialFirstResponder = denyBtn

                let approved = alert.runModal() == .alertSecondButtonReturn
                if approved {
                    engine.notify("AI client approved: \(info.verifiedDisplayName)")
                } else {
                    engine.notify("Blocked MCP connection from \(info.verifiedDisplayName) (toggle Local AI Bridge off/on to reset).")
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
        window.title = "FocalBay — Clean Program Feed"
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
        case .togglePrivacyHold: togglePrivacyHold()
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

        // Advance countdown/stopwatch timers using monotonic wall clock (FIX-12: stays exact across 1 Hz standby!).
        var overlays = project.overlays
        if snap.clockUserRevision != localClockRevision {
            localClockRevision = snap.clockUserRevision
            localClockBaseCountdown = overlays.clock.countdownRemainingSeconds
            localClockBaseStopwatch = overlays.clock.stopwatchElapsedSeconds
            localClockAnchorTime = tickStart
            localTimerRunning = overlays.clock.isTimerRunning
        }
        if localTimerRunning {
            let eval = MonotonicOverlayClock.evaluate(
                mode: overlays.clock.mode,
                isRunning: localTimerRunning,
                baseStopwatchSeconds: localClockBaseStopwatch,
                baseCountdownSeconds: localClockBaseCountdown,
                anchorTime: localClockAnchorTime,
                now: tickStart
            )
            localTimerRunning = eval.isRunning
            overlays.clock.countdownRemainingSeconds = eval.countdownRemainingSeconds
            overlays.clock.stopwatchElapsedSeconds = eval.stopwatchElapsedSeconds
            overlays.clock.isTimerRunning = eval.isRunning

            if eval.didFinishCountdown || (tickStart - lastClockSyncTime) >= 0.25 {
                lastClockSyncTime = tickStart
                let rem = eval.countdownRemainingSeconds
                let sw = eval.stopwatchElapsedSeconds
                let running = eval.isRunning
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

        // Unified Demand-Driven Canvas, FPS & Pixel-Format Policy (OPT-03 & OPT-04)
        let extStatus = virtualCamera.externalViewerStatus
        let vcamDims = virtualCamera.activeConsumerDimensions
        let demandPlan = demandController.evaluate(
            input: StudioDemandInput(
                project: project,
                isMainWindowVisible: snap.isMainWindowVisible,
                isCleanFeedWindowOpen: snap.isCleanFeedWindowOpen,
                isTransitionActive: activeTransition.isActive,
                transitionFromPresetID: activeTransition.fromPresetID,
                isRecording: recorder.isRecording,
                isStreaming: rtmpStreamer.isStreaming,
                isNDISending: ndiBroadcaster.isSending,
                isLANClientActive: lanBroadcaster.wantsFrameNow,
                isVirtualCamSinkConnected: virtualCamera.isSinkConnected,
                virtualCamActiveViewerCount: extStatus.count + (snap.isRunningSetupCheck ? 1 : 0),
                virtualCamViewerStatusKnown: extStatus.isKnown,
                virtualCamNegotiatedWidth: vcamDims?.width,
                virtualCamNegotiatedHeight: vcamDims?.height,
                virtualCamNegotiatedFPS: virtualCamera.activeConsumerFPS,
                virtualCamSourceIsBGRAOnly: true,
                isPrivacyHoldActive: snap.isPrivacyHoldActive,
                isAudioTabVisible: snap.selectedTab == .audio || snap.isRunningSetupCheck
            ),
            now: tickStart
        )
        let canvasSize = demandPlan.effectiveCanvasSize
        let effectiveFPS = max(15, demandPlan.effectiveFPS)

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

        if isTimerTick && allSourcesHaveSequences && !activeTransition.isActive && !hasAnimatedOverlay && !needsSteadyOutput && !snap.isPrivacyHoldActive && !snap.isRunningSetupCheck {
            let sameFrame = (seqHash == lastRenderedSourceSeqHash && snap.projectRevision == lastRenderedProjectRevision)
            let recentlyRendered = (tickStart - lastRenderDispatchTime) < 0.45
            if sameFrame && recentlyRendered {
                // Still keep audio meters & telemetry alive without burning GPU on a duplicate frame.
                updateMetersAndTelemetryOnRenderQueue(tickStart: tickStart, snap: snap, renderMs: 0)
                return
            }
        }

        // If window is hidden AND no output consumer (VCam/Rec/RTMP/NDI/LAN/Motion) is active, drop to 1 Hz standby sleep!
        if demandPlan.isStandby {
            configureRenderTimerOnRenderQueue(standby: true, fps: effectiveFPS)
            return
        } else if isRenderTimerStandby || activeTimerFPS != effectiveFPS {
            configureRenderTimerOnRenderQueue(standby: false, fps: effectiveFPS)
        }

        lastRenderDispatchTime = tickStart
        lastRenderedSourceSeqHash = seqHash
        lastRenderedProjectRevision = snap.projectRevision

        let fps = effectiveFPS
        let isHoldRender = snap.isPrivacyHoldActive
        let publishBuffer: (CVPixelBuffer) -> Void = { [weak self] pixelBuffer in
            guard let self else { return }
            // Drop any in-flight non-hold GPU frame that finished after Privacy Hold became active (`NEW-03`).
            if !isHoldRender && self.readRenderSnapshot().isPrivacyHoldActive {
                return
            }
            let hostPTS = CMClockGetTime(CMClockGetHostTimeClock())

            // Count ONLY actually completed & published frames (FIX-11)
            self.completedFrameLock.lock()
            self.completedFrameCountSinceTelemetry += 1
            self.completedFrameLock.unlock()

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

            // 3. 4K60 VideoToolbox Hardware Recorder (unified monotonic host clock domain — FIX-02)
            if self.recorder.isRecording && !self.recorder.isPaused {
                self.recorder.appendVideoFrame(pixelBuffer, presentationTime: hostPTS)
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

        // Instant Privacy Hold (`NEW-03`) or Check My Setup moving test card (`NEW-01`)
        if snap.isPrivacyHoldActive {
            if let holdPB = makePrivacyHoldPixelBufferOnRenderQueue(size: canvasSize) {
                publishBuffer(holdPB)
                frameCounter &+= 1
            }
            let renderMs = (CACurrentMediaTime() - tickStart) * 1000.0
            updateMetersAndTelemetryOnRenderQueue(tickStart: tickStart, snap: snap, renderMs: renderMs)
            return
        }
        if snap.isRunningSetupCheck {
            // Double-guard live outputs mid-check (`NEW-01`): if any external viewer or live broadcast/clean-feed
            // appeared mid-check, never send numbered test frames out; and route test frames ONLY to the virtual camera
            // self-test sink (never to recorder, RTMP, NDI, LAN, or Clean Feed!).
            let liveBlocked = Self.hasActiveLiveOutputsBlockingSetupCheck(
                isRecording: recorder.isRecording,
                isStreaming: rtmpStreamer.isStreaming,
                externalVirtualCamViewers: virtualCamera.externalViewerStatus.count,
                ndiEnabled: project.ndiOutputEnabled,
                ndiSending: ndiBroadcaster.isSending,
                lanEnabled: project.lanBroadcastEnabled,
                lanActive: lanBroadcaster.wantsFrameNow || lanBroadcaster.connectedClientCount > 0,
                cleanFeedOpen: snap.isCleanFeedWindowOpen
            )
            if !liveBlocked,
               let testPB = makeSetupCheckPixelBufferOnRenderQueue(size: canvasSize, frameNumber: snap.setupCheckFrameIndex) {
                if wantsVirtualCam {
                    self.virtualCamera.publishFrame(testPB, fps: fps)
                }
                if snap.isMainWindowVisible && !snap.isCleanFeedWindowOpen {
                    self.videoSurfaceBus.enqueue(
                        pixelBuffer: testPB,
                        channel: .program,
                        presentationTime: CMClockGetTime(CMClockGetHostTimeClock())
                    )
                }
                frameCounter &+= 1
            }
            let renderMs = (CACurrentMediaTime() - tickStart) * 1000.0
            updateMetersAndTelemetryOnRenderQueue(tickStart: tickStart, snap: snap, renderMs: renderMs)
            return
        }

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
                    compositor.virtualBG.resetState(for: layer.id)
                    vbgMatte = nil
                }
                let faceBeauty: FaceTrackingProcessor.FastBeautyInput?
                if layer.faceTracking.faceEffect == .studioBeauty {
                    faceBeauty = compositor.faceTracking.prepareFastBeautyInput(
                        for: pb,
                        config: layer.faceTracking,
                        layerID: layer.id
                    )
                } else {
                    compositor.faceTracking.resetState(for: layer.id)
                    faceBeauty = nil
                }
                collected.append(
                    MetalFastCompositor.FastLayerInput(
                        layer: layer,
                        pixelBuffer: pb,
                        hardwareSettings: cfg?.kind == .webcam ? cfg?.cameraHardware : nil,
                        virtualBGMatte: vbgMatte,
                        faceBeauty: faceBeauty
                    )
                )
            }
            if allEligible {
                fastInputs = collected
            }
        }

        let requiresBGRAForConsumers = demandPlan.preferDirectBGRAForComposedOutput ||
            (wantsVirtualCam && !virtualCamera.supportsNV12Output)
        let preferredOutputFormat: MetalFastCompositor.OutputPixelFormat =
            requiresBGRAForConsumers ? .bgra32 : .nv12VideoRange

        var handledByFastPath = false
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
                    !t.dropShadow && abs(t.rotationDegrees) <= 0.01 &&
                    t.crop.left <= 0.0005 && t.crop.right <= 0.0005 && t.crop.top <= 0.0005 && t.crop.bottom <= 0.0005 &&
                    item.layer.color.isIdentity && !item.layer.chromaKey.enabled &&
                    item.layer.virtualBackground.mode == .off &&
                    item.layer.faceTracking.faceEffect == .none &&
                    !item.layer.faceTracking.autoFraming && !hasHWTrim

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
                    publishBuffer(rawPB)
                    handledByFastPath = true
                }
            }

            // TIER 1: Custom Fused Apple Silicon TBDR Metal Uber-Shader (FP16 + Function Constants + SDF Shadow + Direct BGRA/NV12)
            // Uses `renderAsyncDetailed` (FIX-11): when GPU slots are busy, skips frame cleanly instead of falling back to Tier 2 CoreImage!
            if !handledByFastPath {
                let submission = compositor.fastMetal.renderAsyncDetailed(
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
                    publishBuffer(renderedPB)
                }
                switch submission {
                case .submitted:
                    handledByFastPath = true
                case .skippedBusy:
                    skippedBusyFrameCount &+= 1
                    handledByFastPath = true // Never double-burn CPU/GPU via CoreImage fallback when Metal is busy!
                case .unavailable:
                    handledByFastPath = false
                }
            }
        }

        // TIER 2: Full CoreImage + Vision AI Fallback (Face Tracking, Transitions, Media, Whiteboards, Motion)
        if !handledByFastPath {
            fallbackTier2FrameCount &+= 1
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

            let tier2Status = compositor.renderToPixelBufferAsync(programCI, size: canvasSize) { renderedPB in
                publishBuffer(renderedPB)
            }
            switch tier2Status {
            case .submitted:
                break
            case .skippedBusy:
                skippedBusyFrameCount &+= 1
            case .unavailable:
                if let pixelBuffer = compositor.renderToPixelBuffer(programCI, size: canvasSize) {
                    publishBuffer(pixelBuffer)
                }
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
                        compositor.virtualBG.resetState(for: layer.id)
                        prevVbgMatte = nil
                    }
                    let prevFaceBeauty: FaceTrackingProcessor.FastBeautyInput?
                    if layer.faceTracking.faceEffect == .studioBeauty {
                        prevFaceBeauty = compositor.faceTracking.prepareFastBeautyInput(
                            for: pb,
                            config: layer.faceTracking,
                            layerID: layer.id
                        )
                    } else {
                        prevFaceBeauty = nil
                    }
                    collected.append(
                        MetalFastCompositor.FastLayerInput(
                            layer: layer,
                            pixelBuffer: pb,
                            hardwareSettings: cfg?.kind == .webcam ? cfg?.cameraHardware : nil,
                            virtualBGMatte: prevVbgMatte,
                            faceBeauty: prevFaceBeauty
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
                let prevStatus = compositor.renderToPixelBufferAsync(prevCI, size: previewSize) { [weak self] prevPB in
                    previewOverlayLease?.release()
                    self?.videoSurfaceBus.enqueue(
                        pixelBuffer: prevPB,
                        channel: .preview,
                        presentationTime: CMClockGetTime(CMClockGetHostTimeClock())
                    )
                }
                switch prevStatus {
                case .submitted:
                    break
                case .skippedBusy:
                    previewOverlayLease?.release()
                case .unavailable:
                    defer { previewOverlayLease?.release() }
                    if let prevPB = compositor.renderToPixelBuffer(prevCI, size: previewSize) {
                        videoSurfaceBus.enqueue(
                            pixelBuffer: prevPB,
                            channel: .preview,
                            presentationTime: CMClockGetTime(CMClockGetHostTimeClock())
                        )
                    }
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
                        let thumbBeauty: FaceTrackingProcessor.FastBeautyInput? =
                            l.faceTracking.faceEffect == .studioBeauty
                                ? compositor.faceTracking.prepareFastBeautyInput(for: pb, config: l.faceTracking, layerID: l.id)
                                : nil
                        fastThumbInputs.append(
                            MetalFastCompositor.FastLayerInput(
                                layer: l,
                                pixelBuffer: pb,
                                virtualBGMatte: thumbVbg,
                                faceBeauty: thumbBeauty
                            )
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
        updateMetersAndTelemetryOnRenderQueue(tickStart: tickStart, snap: snap, renderMs: renderMs)
    }

    private nonisolated func makePrivacyHoldPixelBufferOnRenderQueue(size: CGSize) -> CVPixelBuffer? {
        let w = max(320, Int(size.width.rounded()))
        let h = max(180, Int(size.height.rounded()))
        if let cached = cachedPrivacyHoldPB,
           Int(cachedPrivacyHoldSize.width) == w,
           Int(cachedPrivacyHoldSize.height) == h {
            return cached
        }
        let pb = Self.renderStatusCardPixelBuffer(
            width: w,
            height: h,
            headline: "Back Shortly",
            subtitle: "Camera & audio paused · FocalBay",
            accentDotX: nil
        )
        cachedPrivacyHoldPB = pb
        cachedPrivacyHoldSize = CGSize(width: w, height: h)
        return pb
    }

    private nonisolated func makeSetupCheckPixelBufferOnRenderQueue(size: CGSize, frameNumber: Int) -> CVPixelBuffer? {
        let w = max(320, Int(size.width.rounded()))
        let h = max(180, Int(size.height.rounded()))
        let progress = Double(frameNumber % 25) / 25.0
        return Self.renderStatusCardPixelBuffer(
            width: w,
            height: h,
            headline: "Checking Virtual Camera · Frame #\(frameNumber)",
            subtitle: "Verifying live non-frozen motion & resolution (\(w)×\(h))",
            accentDotX: progress
        )
    }

    private nonisolated static func renderStatusCardPixelBuffer(
        width: Int,
        height: Int,
        headline: String,
        subtitle: String,
        accentDotX: Double?
    ) -> CVPixelBuffer? {
        let attrs: [CFString: Any] = [
            kCVPixelBufferCGImageCompatibilityKey: true,
            kCVPixelBufferCGBitmapContextCompatibilityKey: true,
            kCVPixelBufferMetalCompatibilityKey: true,
            kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary
        ]
        var pbOut: CVPixelBuffer?
        guard CVPixelBufferCreate(kCFAllocatorDefault, width, height, kCVPixelFormatType_32BGRA, attrs as CFDictionary, &pbOut) == kCVReturnSuccess,
              let pb = pbOut else { return nil }

        CVPixelBufferLockBaseAddress(pb, [])
        defer { CVPixelBufferUnlockBaseAddress(pb, []) }
        guard let base = CVPixelBufferGetBaseAddress(pb) else { return nil }
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
        guard let ctx = CGContext(
            data: base,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: CVPixelBufferGetBytesPerRow(pb),
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ) else { return nil }

        // Clean neutral slate card
        ctx.setFillColor(CGColor(red: 0.08, green: 0.09, blue: 0.11, alpha: 1.0))
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))

        let scale = CGFloat(height) / 1080.0
        let titleFont = CTFontCreateWithName("HelveticaNeue-Bold" as CFString, max(20, 56 * scale), nil)
        let subFont = CTFontCreateWithName("HelveticaNeue" as CFString, max(14, 28 * scale), nil)

        let drawCentered: (String, CTFont, CGColor, CGFloat) -> Void = { text, font, color, y in
            let attr = NSAttributedString(string: text, attributes: [
                NSAttributedString.Key(kCTFontAttributeName as String): font,
                NSAttributedString.Key(kCTForegroundColorAttributeName as String): color
            ])
            let line = CTLineCreateWithAttributedString(attr)
            let bounds = CTLineGetBoundsWithOptions(line, [])
            ctx.textPosition = CGPoint(x: (CGFloat(width) - bounds.width) * 0.5, y: y)
            CTLineDraw(line, ctx)
        }

        drawCentered(headline, titleFont, CGColor(red: 0.96, green: 0.97, blue: 0.99, alpha: 1.0), CGFloat(height) * 0.52)
        drawCentered(subtitle, subFont, CGColor(red: 0.62, green: 0.66, blue: 0.72, alpha: 1.0), CGFloat(height) * 0.43)

        if let dotProgress = accentDotX {
            let trackW = CGFloat(width) * 0.42
            let trackX = (CGFloat(width) - trackW) * 0.5
            let trackY = CGFloat(height) * 0.34
            ctx.setFillColor(CGColor(red: 0.22, green: 0.25, blue: 0.30, alpha: 1.0))
            ctx.fill(CGRect(x: trackX, y: trackY, width: trackW, height: max(4, 8 * scale)))
            let dotW = max(24, 48 * scale)
            let dotX = trackX + CGFloat(dotProgress) * (trackW - dotW)
            ctx.setFillColor(CGColor(red: 0.16, green: 0.68, blue: 0.96, alpha: 1.0))
            ctx.fill(CGRect(x: dotX, y: trackY - 2 * scale, width: dotW, height: max(8, 12 * scale)))
        }
        return pb
    }

    private nonisolated func updateMetersAndTelemetryOnRenderQueue(
        tickStart: CFTimeInterval,
        snap: RenderSnapshot,
        renderMs: Double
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

        let frameDelta = tickStart - lastFrameTick
        lastFrameTick = tickStart
        fpsAccumulator += frameDelta

        let telemetryInterval = (recorder.isRecording || rtmpStreamer.isStreaming) ? 0.25 : 0.50
        if tickStart - lastTelemetryUpdate >= telemetryInterval {
            lastTelemetryUpdate = tickStart
            completedFrameLock.lock()
            let completedFrames = completedFrameCountSinceTelemetry
            completedFrameCountSinceTelemetry = 0
            completedFrameLock.unlock()

            let actualFPS = fpsAccumulator > 0 ? Double(completedFrames) / fpsAccumulator : 0
            fpsAccumulator = 0

            let isRec = recorder.isRecording
            let recDur = recorder.elapsedDurationSeconds
            let recBytes = recorder.currentFileSizeBytes
            let rtmpLive = rtmpStreamer.isStreaming
            let activeStreams = rtmpStreamer.activeStreamCount
            let enabledStreams = rtmpStreamer.enabledDestinationCount
            let droppedStreamAudio = rtmpStreamer.totalOverwrittenAudioFrames
            let streamMap = rtmpStreamer.statuses()
            let lanURL = lanBroadcaster.broadcastURL
            let lanClients = lanBroadcaster.connectedClientCount
            let lanErr = lanBroadcaster.lastError
            let companionURL = sourceManager.activeMobileCompanionURL()
            let ndiStatus = ndiBroadcaster.statusText
            let rtmpAudioLive = rtmpStreamer.isLiveAudioActive
            let vcamViewerStatus = virtualCamera.currentViewerStatus
            let vcamExtCount = virtualCamera.externalViewerStatus.count
            let vcamDims = virtualCamera.activeConsumerDimensions
            let vcamFrameAge = virtualCamera.lastEnqueuedFrameAgeSeconds
            let skippedBusy = skippedBusyFrameCount
            let tier2Fallbacks = fallbackTier2FrameCount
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
                next.enabledStreamCount = enabledStreams
                next.droppedStreamAudioFrames = UInt64(max(0, droppedStreamAudio))
                next.skippedBusyFrameCount = skippedBusy
                next.fallbackTier2FrameCount = tier2Fallbacks
                next.virtualCameraViewerStatus = vcamViewerStatus
                next.virtualCameraViewerCount = vcamExtCount
                next.virtualCameraNegotiatedWidth = vcamDims?.width ?? 0
                next.virtualCameraNegotiatedHeight = vcamDims?.height ?? 0
                next.virtualCameraLastFrameAgeSeconds = vcamFrameAge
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
                if self.installUpdateWhenSessionEnds && vcamExtCount == 0 {
                    self.triggerDeferredUpdateIfSessionEnded()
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
            let script = "display notification \"Motion intensity \(pct) detected in FocalBay\" with title \"FocalBay Motion Alert\""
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
