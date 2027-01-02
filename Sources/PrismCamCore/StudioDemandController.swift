import Foundation
import CoreGraphics

// MARK: - Unified Demand-Driven Resource Management (OPT-01 through OPT-04)

/// Snapshot of current user & consumer activity used by `StudioDemandController`
/// to compute the minimal active capture, audio, render, and transport envelope.
public struct StudioDemandInput: Equatable, @unchecked Sendable {
    public var project: StudioProject
    public var isMainWindowVisible: Bool
    public var isCleanFeedWindowOpen: Bool
    public var isTransitionActive: Bool
    public var transitionFromPresetID: UUID?
    public var isRecording: Bool
    public var isStreaming: Bool
    public var isNDISending: Bool
    public var isLANClientActive: Bool
    public var isVirtualCamSinkConnected: Bool
    public var virtualCamActiveViewerCount: Int
    public var virtualCamViewerStatusKnown: Bool
    public var virtualCamNegotiatedWidth: Int?
    public var virtualCamNegotiatedHeight: Int?
    public var virtualCamNegotiatedFPS: Int?
    public var virtualCamSourceIsBGRAOnly: Bool
    public var isPrivacyHoldActive: Bool
    public var isAudioTabVisible: Bool
    public var hoveredOrNextPresetID: UUID?
    /// Camera sources temporarily woken while Privacy Hold stays on air during `returnToCameraScene()`
    /// so we verify a fresh camera frame before lifting the Hold card and unmuting (`NEW-03`).
    public var wakingCameraSourceIDs: Set<UUID>

    public init(
        project: StudioProject,
        isMainWindowVisible: Bool = true,
        isCleanFeedWindowOpen: Bool = false,
        isTransitionActive: Bool = false,
        transitionFromPresetID: UUID? = nil,
        isRecording: Bool = false,
        isStreaming: Bool = false,
        isNDISending: Bool = false,
        isLANClientActive: Bool = false,
        isVirtualCamSinkConnected: Bool = false,
        virtualCamActiveViewerCount: Int = 0,
        virtualCamViewerStatusKnown: Bool = true,
        virtualCamNegotiatedWidth: Int? = nil,
        virtualCamNegotiatedHeight: Int? = nil,
        virtualCamNegotiatedFPS: Int? = nil,
        virtualCamSourceIsBGRAOnly: Bool = true,
        isPrivacyHoldActive: Bool = false,
        isAudioTabVisible: Bool = false,
        hoveredOrNextPresetID: UUID? = nil,
        wakingCameraSourceIDs: Set<UUID> = []
    ) {
        self.project = project
        self.isMainWindowVisible = isMainWindowVisible
        self.isCleanFeedWindowOpen = isCleanFeedWindowOpen
        self.isTransitionActive = isTransitionActive
        self.transitionFromPresetID = transitionFromPresetID
        self.isRecording = isRecording
        self.isStreaming = isStreaming
        self.isNDISending = isNDISending
        self.isLANClientActive = isLANClientActive
        self.isVirtualCamSinkConnected = isVirtualCamSinkConnected
        self.virtualCamActiveViewerCount = virtualCamActiveViewerCount
        self.virtualCamViewerStatusKnown = virtualCamViewerStatusKnown
        self.virtualCamNegotiatedWidth = virtualCamNegotiatedWidth
        self.virtualCamNegotiatedHeight = virtualCamNegotiatedHeight
        self.virtualCamNegotiatedFPS = virtualCamNegotiatedFPS
        self.virtualCamSourceIsBGRAOnly = virtualCamSourceIsBGRAOnly
        self.isPrivacyHoldActive = isPrivacyHoldActive
        self.isAudioTabVisible = isAudioTabVisible
        self.hoveredOrNextPresetID = hoveredOrNextPresetID
        self.wakingCameraSourceIDs = wakingCameraSourceIDs
    }
}

/// Pure, unit-testable resource plan computed by `StudioDemandController`.
public struct StudioDemandPlan: Equatable, Sendable {
    /// Sources actively rendered, transitioning, previewed, or explicitly pinned for audio across scenes.
    public var activeSourceIDs: Set<UUID>
    /// Recently deactivated sources kept warm briefly to avoid scene-switch restart glitches.
    public var warmGraceSourceIDs: Set<UUID>
    /// Subset of `runningSourceIDs` that are actively on live Program (or transitioning / global /
    /// explicitly pinned via `playAudioAcrossScenes` or `continuePlayingOffstage`) and therefore allowed
    /// to advance media playback timelines (`OPT-01`).
    public var programActiveSourceIDs: Set<UUID>
    /// Running sources currently demanded ONLY offstage (hover preload, Studio Mode Preview, or warm grace)
    /// that should decode/cue frame 0 paused without advancing movie playheads (`OPT-01`).
    public var cuePausedSourceIDs: Set<UUID>
    /// Union of `activeSourceIDs` and `warmGraceSourceIDs` that should currently remain running.
    public var runningSourceIDs: Set<UUID> { activeSourceIDs.union(warmGraceSourceIDs) }
    /// Sources explicitly permitted to emit audio buffers into `AudioMixerEngine`.
    /// Hidden or suspended media/screen sources are excluded here so they emit zero callbacks/audio.
    public var activeAudioSourceIDs: Set<UUID>
    /// True when no UI window, virtual camera viewer, recorder, streamer, or motion detector needs frames.
    public var isStandby: Bool
    /// True when `AudioMixerEngine` hardware capture/mixing is actually needed.
    public var needsAudioEngine: Bool
    /// True when LAN Bonjour discovery is actually needed (e.g., LAN broadcast or LAN stream sources exist).
    public var needsLANDiscovery: Bool
    /// Optimal canvas size matched to actual active consumers while preserving full resolution for Recording/RTMP/NDI/Clean Feed.
    public var effectiveCanvasSize: CGSize
    /// Optimal capture & render frame rate ceiling matched to actual consumers.
    public var effectiveFPS: Int
    /// True when composed GPU output should emit direct `32BGRA` to avoid NV12->BGRA reconversion in the virtual camera extension.
    public var preferDirectBGRAForComposedOutput: Bool

    public init(
        activeSourceIDs: Set<UUID>,
        warmGraceSourceIDs: Set<UUID> = [],
        programActiveSourceIDs: Set<UUID>? = nil,
        cuePausedSourceIDs: Set<UUID> = [],
        activeAudioSourceIDs: Set<UUID>,
        isStandby: Bool,
        needsAudioEngine: Bool,
        needsLANDiscovery: Bool,
        effectiveCanvasSize: CGSize,
        effectiveFPS: Int,
        preferDirectBGRAForComposedOutput: Bool
    ) {
        self.activeSourceIDs = activeSourceIDs
        self.warmGraceSourceIDs = warmGraceSourceIDs
        self.programActiveSourceIDs = programActiveSourceIDs ?? activeSourceIDs
        self.cuePausedSourceIDs = cuePausedSourceIDs
        self.activeAudioSourceIDs = activeAudioSourceIDs
        self.isStandby = isStandby
        self.needsAudioEngine = needsAudioEngine
        self.needsLANDiscovery = needsLANDiscovery
        self.effectiveCanvasSize = effectiveCanvasSize
        self.effectiveFPS = effectiveFPS
        self.preferDirectBGRAForComposedOutput = preferDirectBGRAForComposedOutput
    }
}

/// Central demand-driven resource planner unifying OPT-01 (active-only sources & audio policy),
/// OPT-03 (consumer-matched canvas size & capture cadence), and OPT-04 (zero redundant pixel conversion).
public final class StudioDemandController: @unchecked Sendable {
    public let gracePeriodSeconds: TimeInterval
    private let lock = NSLock()
    private var lastActiveTimeBySource: [UUID: TimeInterval] = [:]

    public init(gracePeriodSeconds: TimeInterval = 10.0) {
        self.gracePeriodSeconds = max(0, gracePeriodSeconds)
    }

    public func resetGracePool() {
        lock.lock()
        lastActiveTimeBySource.removeAll()
        lock.unlock()
    }

    /// Evaluates the exact resource plan for `input` at monotonic timestamp `now`.
    public func evaluate(input: StudioDemandInput, now: TimeInterval) -> StudioDemandPlan {
        let project = input.project
        let sourcesByID = Dictionary(uniqueKeysWithValues: project.sources.map { ($0.id, $0) })

        let hasVCamDemand = project.virtualCameraEnabled &&
            input.isVirtualCamSinkConnected &&
            (!input.virtualCamViewerStatusKnown || input.virtualCamActiveViewerCount > 0)
        let needsSteadyOutput = input.isRecording || input.isStreaming ||
            (project.ndiOutputEnabled && input.isNDISending) ||
            (project.lanBroadcastEnabled && input.isLANClientActive)
        let shouldPresentDisplay = input.isMainWindowVisible || input.isCleanFeedWindowOpen
        let isStandby = !shouldPresentDisplay && !hasVCamDemand && !needsSteadyOutput && !project.motionDetection.enabled

        var activeSources = Set<UUID>()
        var programActiveSources = Set<UUID>()
        var activeAudioSources = Set<UUID>()

        if !isStandby && !input.isPrivacyHoldActive {
            let activePreset = project.presets.first(where: { $0.id == project.activePresetID }) ?? project.presets.first
            if let preset = activePreset {
                for layer in preset.layers where layer.isVisible && layer.transform.opacity > 0.001 {
                    activeSources.insert(layer.sourceID)
                    programActiveSources.insert(layer.sourceID)
                    activeAudioSources.insert(layer.sourceID)
                }
            }

            for layer in project.globalLayers where layer.isVisible && layer.transform.opacity > 0.001 {
                activeSources.insert(layer.sourceID)
                programActiveSources.insert(layer.sourceID)
                activeAudioSources.insert(layer.sourceID)
            }

            if input.isTransitionActive,
               let fromID = input.transitionFromPresetID,
               let fromPreset = project.presets.first(where: { $0.id == fromID }) {
                for layer in fromPreset.layers where layer.isVisible && layer.transform.opacity > 0.001 {
                    activeSources.insert(layer.sourceID)
                    programActiveSources.insert(layer.sourceID)
                    activeAudioSources.insert(layer.sourceID)
                }
            }

            if input.isMainWindowVisible && project.studioModeEnabled,
               let previewID = project.previewPresetID,
               previewID != project.activePresetID,
               let previewPreset = project.presets.first(where: { $0.id == previewID }) {
                // Preview sources render visually in Studio Mode, but do NOT emit live Program audio
                // and hold movie timelines paused at their cue point unless `continuePlayingOffstage` is enabled.
                for layer in previewPreset.layers where layer.isVisible && layer.transform.opacity > 0.001 {
                    activeSources.insert(layer.sourceID)
                }
            }

            if input.isMainWindowVisible,
               let preloadID = input.hoveredOrNextPresetID,
               let preloadPreset = project.presets.first(where: { $0.id == preloadID }) {
                for layer in preloadPreset.layers where layer.isVisible && layer.transform.opacity > 0.001 {
                    activeSources.insert(layer.sourceID)
                }
            }
        } else if input.isPrivacyHoldActive && !input.wakingCameraSourceIDs.isEmpty {
            // While verifying camera readiness before lifting Privacy Hold, wake ONLY the verified
            // destination camera(s) while keeping the Hold card on air and all audio sources muted.
            for id in input.wakingCameraSourceIDs where sourcesByID[id] != nil {
                activeSources.insert(id)
                programActiveSources.insert(id)
            }
        }

        // Explicitly pinned audio-across-scenes sources stay active (unless in Privacy Hold or Standby)
        if !isStandby && !input.isPrivacyHoldActive {
            for src in project.sources where src.playAudioAcrossScenes {
                activeSources.insert(src.id)
                programActiveSources.insert(src.id)
                activeAudioSources.insert(src.id)
            }
        }

        // Keep recently deactivated sources warm for `gracePeriodSeconds` unless in Standby or Privacy Hold
        var warmSources = Set<UUID>()
        let validSourceIDs = Set(sourcesByID.keys)
        lock.lock()
        for id in activeSources where validSourceIDs.contains(id) {
            lastActiveTimeBySource[id] = now
        }
        // Prune deleted sources
        lastActiveTimeBySource = lastActiveTimeBySource.filter { validSourceIDs.contains($0.key) }

        if !isStandby && !input.isPrivacyHoldActive && gracePeriodSeconds > 0 {
            for (id, lastSeen) in lastActiveTimeBySource where !activeSources.contains(id) {
                if (now - lastSeen) < gracePeriodSeconds {
                    warmSources.insert(id)
                }
            }
        }
        lock.unlock()

        // Only run AudioMixerEngine when an output, live monitor, or Audio meter view actually consumes PrismCam audio
        // (OPT-01: video-only recordings with `includeAudio == false` never wake the audio engine or mic!)
        let hasMonitoredChannel = project.audioChannels.contains { $0.monitorOutput && !$0.isMuted }
        let needsAudioEngine =
            (input.isRecording && project.recording.includeAudio) ||
            input.isStreaming ||
            (project.virtualAudioRoutingEnabled && project.virtualAudioOutputUID != nil) ||
            (input.isMainWindowVisible && (hasMonitoredChannel || input.isAudioTabVisible))

        let hasLANSource = project.sources.contains { $0.kind == .lanStream }
        let needsLANDiscovery = project.lanBroadcastEnabled || hasLANSource

        // Demand-matched canvas resolution (OPT-03)
        let needsFullResolution = input.isRecording || input.isStreaming ||
            (project.ndiOutputEnabled && input.isNDISending) ||
            input.isCleanFeedWindowOpen
        let consumerDims: (width: Int, height: Int)? = {
            if hasVCamDemand, let w = input.virtualCamNegotiatedWidth, let h = input.virtualCamNegotiatedHeight, w > 0, h > 0 {
                return (w, h)
            }
            return nil
        }()
        let allow720pStepDown = hasVCamDemand && !needsFullResolution && !input.isMainWindowVisible
        let effectiveCanvasSize = StudioProject.resolveEffectiveCanvasSize(
            configured: project.resolution.size,
            autoMatch: project.autoMatchOutputResolution,
            needsFullResolution: needsFullResolution,
            consumerDimensions: consumerDims,
            allow720pStepDown: allow720pStepDown
        )

        // Demand-matched FPS ceiling (OPT-03)
        let configuredFPS = max(15, min(60, project.frameRate.rawValue))
        let effectiveFPS: Int
        if isStandby {
            effectiveFPS = 1
        } else if !needsFullResolution && hasVCamDemand,
                  let vcamFPS = input.virtualCamNegotiatedFPS,
                  vcamFPS >= 15, vcamFPS < configuredFPS {
            effectiveFPS = vcamFPS
        } else {
            effectiveFPS = configuredFPS
        }

        // Direct BGRA vs NV12 composed output policy (OPT-04):
        // When composed output feeds a BGRA-only virtual camera at matching dimensions (and no H.264/HEVC
        // recorder or RTMP stream wants NV12), outputting direct 32BGRA avoids the 2nd VTPixelTransferSession
        // NV12->BGRA pass inside _cmiodalassistants and eliminates 4:2:0 chroma subsampling on thin screen text.
        let needsNV12ForEncoder = (input.isRecording && project.recording.codec != .proRes422) || input.isStreaming
        let vcamDimsMatchCanvas: Bool = {
            guard let dims = consumerDims else { return true }
            return dims.width == Int(effectiveCanvasSize.width) && dims.height == Int(effectiveCanvasSize.height)
        }()
        let preferDirectBGRAForComposedOutput =
            (project.ndiOutputEnabled && input.isNDISending) ||
            (input.isRecording && project.recording.codec == .proRes422) ||
            (hasVCamDemand && input.virtualCamSourceIsBGRAOnly && vcamDimsMatchCanvas && !needsNV12ForEncoder)

        let runningAll = activeSources.union(warmSources)
        var cuePaused = Set<UUID>()
        for id in runningAll where !programActiveSources.contains(id) {
            if let src = sourcesByID[id], !src.continuePlayingOffstage && !src.playAudioAcrossScenes {
                cuePaused.insert(id)
            }
        }

        return StudioDemandPlan(
            activeSourceIDs: activeSources,
            warmGraceSourceIDs: warmSources,
            programActiveSourceIDs: programActiveSources,
            cuePausedSourceIDs: cuePaused,
            activeAudioSourceIDs: activeAudioSources,
            isStandby: isStandby,
            needsAudioEngine: needsAudioEngine,
            needsLANDiscovery: needsLANDiscovery,
            effectiveCanvasSize: effectiveCanvasSize,
            effectiveFPS: effectiveFPS,
            preferDirectBGRAForComposedOutput: preferDirectBGRAForComposedOutput
        )
    }
}

// MARK: - Monotonic Overlay Clock Helper (FIX-12)

/// Pure monotonic stopwatch & countdown evaluator unaffected by 1 Hz standby throttling.
public enum MonotonicOverlayClock {
    public struct Evaluation: Equatable, Sendable {
        public var stopwatchElapsedSeconds: Double
        public var countdownRemainingSeconds: Double
        public var isRunning: Bool
        public var didFinishCountdown: Bool
    }

    public static func evaluate(
        mode: ClockOverlayMode,
        isRunning: Bool,
        baseStopwatchSeconds: Double,
        baseCountdownSeconds: Double,
        anchorTime: TimeInterval,
        now: TimeInterval
    ) -> Evaluation {
        guard isRunning else {
            return Evaluation(
                stopwatchElapsedSeconds: max(0, baseStopwatchSeconds),
                countdownRemainingSeconds: max(0, baseCountdownSeconds),
                isRunning: false,
                didFinishCountdown: false
            )
        }
        let elapsed = max(0, now - anchorTime)
        switch mode {
        case .stopwatch:
            return Evaluation(
                stopwatchElapsedSeconds: max(0, baseStopwatchSeconds + elapsed),
                countdownRemainingSeconds: max(0, baseCountdownSeconds),
                isRunning: true,
                didFinishCountdown: false
            )
        case .countdown:
            let remaining = max(0, baseCountdownSeconds - elapsed)
            let finished = remaining <= 0
            return Evaluation(
                stopwatchElapsedSeconds: max(0, baseStopwatchSeconds),
                countdownRemainingSeconds: remaining,
                isRunning: !finished,
                didFinishCountdown: finished
            )
        default:
            return Evaluation(
                stopwatchElapsedSeconds: max(0, baseStopwatchSeconds),
                countdownRemainingSeconds: max(0, baseCountdownSeconds),
                isRunning: isRunning,
                didFinishCountdown: false
            )
        }
    }
}
