import Foundation

/// Pure, unit-testable presentation & Return-to-Camera safety state machine (`NEW-02`, `NEW-03`, `NEW-01`, `FIX-08`).
/// Shared directly between `StudioEngine` and `PrismCamTests` so app-level scene safety,
/// Privacy Hold verification, Check Setup output isolation, and Simple Mode AI targeting
/// run under `swift test` in CI on every commit.
public enum StudioPresentationSafety {

    public static func isCaptureSourceKind(_ kind: VideoSourceKind) -> Bool {
        kind == .screenDisplay || kind == .appWindow || kind == .screenRegion
    }

    public static func isCameraSourceKind(_ kind: VideoSourceKind) -> Bool {
        kind == .webcam || kind == .mobileCompanion
    }

    public static func hasVisibleGlobalCaptureLayer(in project: StudioProject) -> Bool {
        project.globalLayers.contains { layer in
            guard layer.isVisible && layer.transform.opacity > 0.001 else { return false }
            guard let kind = project.sources.first(where: { $0.id == layer.sourceID })?.kind else { return false }
            return isCaptureSourceKind(kind)
        }
    }

    /// Returns `true` ONLY when `preset` has at least one visible layer and EVERY visible layer is a
    /// camera source (`.webcam` or `.mobileCompanion`), ensuring non-camera scenes like Whiteboard+PiP
    /// or Media+PiP are never mistaken for a clean camera-only scene (`NEW-02` / `NEW-03`).
    public static func isCleanCameraOnlyPreset(_ preset: ScenePreset, in project: StudioProject) -> Bool {
        let visible = preset.layers.filter { $0.isVisible && $0.transform.opacity > 0.001 }
        guard !visible.isEmpty else { return false }
        return visible.allSatisfy { layer in
            guard let kind = project.sources.first(where: { $0.id == layer.sourceID })?.kind else { return false }
            return isCameraSourceKind(kind)
        }
    }

    public static func isSafeReturnCameraDestination(_ preset: ScenePreset, in project: StudioProject) -> Bool {
        !hasVisibleGlobalCaptureLayer(in: project) && isCleanCameraOnlyPreset(preset, in: project)
    }

    /// Honest label describing what ordinary Privacy Hold resume will reveal on Program (`NEW-03`).
    public static func holdResumeDestinationLabel(for project: StudioProject) -> String {
        guard let preset = project.presets.first(where: { $0.id == project.activePresetID }) ?? project.presets.first else {
            return "Output"
        }
        if isSafeReturnCameraDestination(preset, in: project) {
            return "Camera"
        }
        let hasCapture = hasVisibleGlobalCaptureLayer(in: project) || preset.layers.contains { layer in
            guard layer.isVisible && layer.transform.opacity > 0.001 else { return false }
            guard let kind = project.sources.first(where: { $0.id == layer.sourceID })?.kind else { return false }
            return isCaptureSourceKind(kind)
        }
        if hasCapture {
            return "Presentation"
        }
        let trimmed = preset.name.replacingOccurrences(of: #"^\d+\s*·\s*"#, with: "", options: .regularExpression)
        return trimmed.isEmpty ? "Output" : trimmed
    }

    /// Outcome of attempting `Return to Camera` with Privacy Hold + mute-state invariants (`NEW-02` / `NEW-03`).
    public struct ReturnToCameraOutcome: Equatable, Sendable {
        public let succeeded: Bool
        public let targetPresetID: UUID?
        public let shouldKeepOrEnableHold: Bool
        public let shouldLiftHold: Bool
        public let resultingMasterMuted: Bool
        public let reason: String
    }

    /// Evaluates `Return to Camera` safely:
    /// - Never returns a scene containing any visible capture layer or while a visible global capture layer exists.
    /// - Never falls back to an unverified `presets.first`.
    /// - Fails closed into Privacy Hold (muted) when no verified camera-only scene is available.
    /// - Preserves `preHoldMasterMuted` when lifting Hold onto a verified camera-only scene.
    public static func evaluateReturnToCamera(
        in project: StudioProject,
        preferredCameraPresetID: UUID?,
        isPrivacyHoldActive: Bool,
        currentMasterMuted: Bool,
        preHoldMasterMuted: Bool,
        targetCameraHasFreshFrame: Bool = true
    ) -> ReturnToCameraOutcome {
        if hasVisibleGlobalCaptureLayer(in: project) {
            return ReturnToCameraOutcome(
                succeeded: false,
                targetPresetID: nil,
                shouldKeepOrEnableHold: true,
                shouldLiftHold: false,
                resultingMasterMuted: true,
                reason: "Privacy Hold kept active — hide global screen/window layer before returning to camera."
            )
        }

        let safePreset: ScenePreset? = {
            if let savedID = preferredCameraPresetID,
               let saved = project.presets.first(where: { $0.id == savedID }),
               isSafeReturnCameraDestination(saved, in: project) {
                return saved
            }
            return project.presets.first(where: { isSafeReturnCameraDestination($0, in: project) })
        }()

        guard let target = safePreset else {
            return ReturnToCameraOutcome(
                succeeded: false,
                targetPresetID: nil,
                shouldKeepOrEnableHold: true,
                shouldLiftHold: false,
                resultingMasterMuted: true,
                reason: "No camera-only scene available — Privacy Hold kept active so shared content stays off air."
            )
        }

        if isPrivacyHoldActive && !targetCameraHasFreshFrame {
            return ReturnToCameraOutcome(
                succeeded: false,
                targetPresetID: target.id,
                shouldKeepOrEnableHold: true,
                shouldLiftHold: false,
                resultingMasterMuted: true,
                reason: "Waiting for a live frame from \(target.name) — Privacy Hold kept active."
            )
        }

        let nextMuted = isPrivacyHoldActive ? preHoldMasterMuted : currentMasterMuted
        return ReturnToCameraOutcome(
            succeeded: true,
            targetPresetID: target.id,
            shouldKeepOrEnableHold: false,
            shouldLiftHold: isPrivacyHoldActive,
            resultingMasterMuted: nextMuted,
            reason: "Returned to \(target.name)."
        )
    }

    /// Applies a window or display share into a reusable presentation preset without mutating any clean
    /// camera-only preset, preserving Studio Mode preview, and pruning unreferenced replaced capture sources (`NEW-02`).
    public struct SharePresentationResult: Equatable, Sendable {
        public let presentationPresetID: UUID
        public let createdSourceID: UUID
        public let createdSourceName: String
        public let removedSourceIDs: Set<UUID>
    }

    public static func applyShareWithPresenterBubble(
        to project: inout StudioProject,
        prePresentationCameraPresetID: inout UUID?,
        reusablePresentationPresetID: inout UUID?,
        displayID: UInt32? = nil,
        window: DiscoveredWindow? = nil
    ) -> SharePresentationResult {
        let currentProgram = project.presets.first(where: { $0.id == project.activePresetID }) ?? project.presets.first
        var templateCameraLayer: SceneLayer? = nil

        if let currentProgram, isCleanCameraOnlyPreset(currentProgram, in: project) {
            prePresentationCameraPresetID = currentProgram.id
            templateCameraLayer = currentProgram.layers.first(where: { layer in
                guard layer.isVisible && layer.transform.opacity > 0.001 else { return false }
                guard let kind = project.sources.first(where: { $0.id == layer.sourceID })?.kind else { return false }
                return isCameraSourceKind(kind)
            })
        } else if let savedCamID = prePresentationCameraPresetID,
                  let savedCamPreset = project.presets.first(where: { $0.id == savedCamID && isCleanCameraOnlyPreset($0, in: project) }) {
            templateCameraLayer = savedCamPreset.layers.first(where: { layer in
                guard layer.isVisible && layer.transform.opacity > 0.001 else { return false }
                guard let kind = project.sources.first(where: { $0.id == layer.sourceID })?.kind else { return false }
                return isCameraSourceKind(kind)
            })
        } else if let anyCamPreset = project.presets.first(where: { isCleanCameraOnlyPreset($0, in: project) }) {
            if prePresentationCameraPresetID == nil {
                prePresentationCameraPresetID = anyCamPreset.id
            }
            templateCameraLayer = anyCamPreset.layers.first(where: { layer in
                guard layer.isVisible && layer.transform.opacity > 0.001 else { return false }
                guard let kind = project.sources.first(where: { $0.id == layer.sourceID })?.kind else { return false }
                return isCameraSourceKind(kind)
            })
        }

        let protectedCameraID = prePresentationCameraPresetID
        let queuedPreviewID = project.studioModeEnabled ? project.previewPresetID : nil
        let kindBySourceID = Dictionary(project.sources.map { ($0.id, $0.kind) }, uniquingKeysWith: { first, _ in first })

        // Strict eligibility check (`NEW-02`): one-click Share ONLY reuses an unedited app-managed
        // presentation slot and NEVER repurposes a user-authored layout, a scene with extra/hidden
        // media layers, or a queued Studio Mode Preview scene.
        func isEligibleManagedPresenterSlot(_ scene: ScenePreset) -> Bool {
            guard scene.managedPresenterID == scene.id,
                  scene.id != protectedCameraID,
                  scene.id != queuedPreviewID,
                  let first = scene.layers.first,
                  let firstKind = kindBySourceID[first.sourceID],
                  isCaptureSourceKind(firstKind),
                  scene.layers.allSatisfy({ $0.isVisible && $0.transform.opacity > 0.001 }) else {
                return false
            }
            if scene.layers.count == 1 {
                return templateCameraLayer == nil
            }
            guard scene.layers.count == 2,
                  let secondKind = kindBySourceID[scene.layers[1].sourceID],
                  isCameraSourceKind(secondKind) else {
                return false
            }
            return scene.layers[1].sourceID == templateCameraLayer?.sourceID
        }

        let presIdx: Int = {
            if let reuseID = reusablePresentationPresetID,
               let idx = project.presets.firstIndex(where: { $0.id == reuseID && isEligibleManagedPresenterSlot($0) }) {
                return idx
            }
            if let existingIdx = project.presets.firstIndex(where: isEligibleManagedPresenterSlot) {
                reusablePresentationPresetID = project.presets[existingIdx].id
                return existingIdx
            }

            let num = project.presets.count + 1
            var newPreset = ScenePreset(
                name: "\(num) · Presentation",
                layers: [],
                hotkeyDigit: num <= 9 ? num : nil
            )
            newPreset.managedPresenterID = newPreset.id
            project.presets.append(newPreset)
            reusablePresentationPresetID = newPreset.id
            return project.presets.count - 1
        }()

        let captureSourceIDs = Set(project.sources.filter { isCaptureSourceKind($0.kind) }.map(\.id))
        let replacedSourceIDs = Set(project.presets[presIdx].layers.map(\.sourceID).filter { captureSourceIDs.contains($0) })

        // Preserve the existing presenter PiP layer styling if this managed slot already carries the
        // matching visible camera source; otherwise derive cleanly from the active visible camera layer.
        let preservedPresenterLayer: SceneLayer? = {
            if let existingCam = project.presets[presIdx].layers.first(where: { layer in
                guard layer.isVisible && layer.transform.opacity > 0.001,
                      let kind = kindBySourceID[layer.sourceID],
                      isCameraSourceKind(kind) else { return false }
                return templateCameraLayer == nil || layer.sourceID == templateCameraLayer?.sourceID
            }) {
                return existingCam
            }
            if var camLayer = templateCameraLayer {
                camLayer.id = UUID()
                camLayer.isVisible = true
                return camLayer
            }
            return nil
        }()

        let screenSrc: VideoSourceConfig
        if let window {
            var cfg = VideoSourceConfig(
                name: window.title.isEmpty ? window.appName : window.title,
                kind: .appWindow,
                windowID: window.windowID,
                windowTitle: window.title,
                windowOwnerBundleID: window.ownerBundleID,
                windowOwnerAppName: window.appName
            )
            cfg.autoFit1080p = true
            project.sources.append(cfg)
            screenSrc = cfg
        } else {
            var cfg = VideoSourceConfig(
                name: "Presentation Display",
                kind: .screenDisplay,
                displayID: displayID
            )
            cfg.autoFit1080p = true
            project.sources.append(cfg)
            screenSrc = cfg
        }

        // Explicitly construct the screen + visible presenter camera pair so hidden/non-camera layers
        // can NEVER be unhidden or mixed onto Program by template application.
        var builtLayers: [SceneLayer] = [
            SceneLayer(name: screenSrc.name, sourceID: screenSrc.id, isVisible: true)
        ]
        if let presenterLayer = preservedPresenterLayer {
            builtLayers.append(presenterLayer)
        }
        LayoutTemplateEngine.apply(template: .presenterBubble, to: &builtLayers)
        project.presets[presIdx].layers = builtLayers
        let managedID = project.presets[presIdx].id
        project.presets[presIdx].managedPresenterID = managedID

        let referencedSourceIDs: Set<UUID> = {
            var ids = Set<UUID>()
            for preset in project.presets {
                for layer in preset.layers { ids.insert(layer.sourceID) }
            }
            for layer in project.globalLayers { ids.insert(layer.sourceID) }
            return ids
        }()
        var removed = Set<UUID>()
        for oldID in replacedSourceIDs where oldID != screenSrc.id && !referencedSourceIDs.contains(oldID) {
            project.sources.removeAll { $0.id == oldID }
            removed.insert(oldID)
        }

        return SharePresentationResult(
            presentationPresetID: project.presets[presIdx].id,
            createdSourceID: screenSrc.id,
            createdSourceName: screenSrc.name,
            removedSourceIDs: removed
        )
    }

    /// Pure live-output isolation guard for Check Setup (`NEW-01`): returns `true` whenever ANY live
    /// output path (recording, RTMP, external virtual-camera viewer, NDI, LAN viewer, or Clean Feed)
    /// is active so numbered test frames can never interrupt an on-air program.
    public static func hasActiveLiveOutputsBlockingSetupCheck(
        isRecording: Bool,
        isStreaming: Bool,
        externalVirtualCamViewers: Int,
        ndiEnabled: Bool,
        ndiSending: Bool,
        lanEnabled: Bool,
        lanActive: Bool,
        cleanFeedOpen: Bool
    ) -> Bool {
        if isRecording || isStreaming || externalVirtualCamViewers > 0 { return true }
        if ndiEnabled && ndiSending { return true }
        if lanEnabled && lanActive { return true }
        if cleanFeedOpen { return true }
        return false
    }

    /// Pure AI / Auto-Tune layer resolver (`FIX-08`):
    /// - Explicit `preferredLayerID` always wins.
    /// - In Simple Mode, ALWAYS resolves the visible primary camera layer before `selectedLayerID` so
    ///   switching to Screen + PiP never applies camera exposure recipes to the shared desktop layer.
    /// - In Pro Mode, preserves explicit `selectedLayerID` selection.
    public static func resolveAITargetLayer(
        in project: StudioProject,
        editingPresetID: UUID?,
        selectedLayerID: UUID?,
        preferredLayerID: UUID? = nil,
        preferredPresetID: UUID? = nil
    ) -> (presetID: UUID, presetIndex: Int, layerIndex: Int, layer: SceneLayer)? {
        let pIdx: Int
        if let preferredPresetID,
           let explicitPresetIdx = project.presets.firstIndex(where: { $0.id == preferredPresetID }) {
            pIdx = explicitPresetIdx
        } else if let targetID = editingPresetID ?? project.activePresetID,
                  let idx = project.presets.firstIndex(where: { $0.id == targetID }) {
            pIdx = idx
        } else if !project.presets.isEmpty {
            pIdx = 0
        } else {
            return nil
        }

        let presetID = project.presets[pIdx].id
        let layers = project.presets[pIdx].layers

        if let preferredLayerID,
           let explicitLayerIdx = layers.firstIndex(where: { $0.id == preferredLayerID }) {
            return (presetID, pIdx, explicitLayerIdx, layers[explicitLayerIdx])
        }

        if project.interfaceMode == .simple {
            if let visibleCamIdx = layers.firstIndex(where: { layer in
                guard layer.isVisible && layer.transform.opacity > 0.001 else { return false }
                guard let kind = project.sources.first(where: { $0.id == layer.sourceID })?.kind else { return false }
                return isCameraSourceKind(kind)
            }) {
                return (presetID, pIdx, visibleCamIdx, layers[visibleCamIdx])
            }
            if let anyCamIdx = layers.firstIndex(where: { layer in
                guard let kind = project.sources.first(where: { $0.id == layer.sourceID })?.kind else { return false }
                return isCameraSourceKind(kind)
            }) {
                return (presetID, pIdx, anyCamIdx, layers[anyCamIdx])
            }
        }

        if let selID = selectedLayerID,
           let lIdx = layers.firstIndex(where: { $0.id == selID }) {
            return (presetID, pIdx, lIdx, layers[lIdx])
        }
        if let camIdx = layers.firstIndex(where: { layer in
            guard let kind = project.sources.first(where: { $0.id == layer.sourceID })?.kind else { return false }
            return isCameraSourceKind(kind)
        }) {
            return (presetID, pIdx, camIdx, layers[camIdx])
        }
        guard !layers.isEmpty else { return nil }
        return (presetID, pIdx, 0, layers[0])
    }
}
