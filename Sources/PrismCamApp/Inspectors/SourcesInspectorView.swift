import SwiftUI
import AppKit
import UniformTypeIdentifiers
import PrismCamCore
import PrismCamSources
import PrismCamMedia

public struct SourcesInspectorView: View {
    @ObservedObject private var engine: StudioEngine
    @State private var isRefreshingHardware: Bool = false
    @State private var isScanningNDI: Bool = false
    @State private var copiedMobileURL: Bool = false
    @State private var showUVCControls: Bool = false
    @State private var selectedUVCLocationID: UInt32 = 0
    @State private var slideControlTick: Int = 0
    @State private var dismissedPermissionBanner: Bool = false

    public init(engine: StudioEngine) {
        self.engine = engine
    }

    private var selectedSource: VideoSourceConfig? {
        if let id = engine.selectedSourceID,
           let match = engine.project.sources.first(where: { $0.id == id }) {
            return match
        }
        return engine.project.sources.first
    }

    public var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                topBar
                if !engine.lostSourceAlerts.isEmpty {
                    lostSourcesSection
                }
                if !dismissedPermissionBanner && (!engine.hasCameraPermission || !engine.hasScreenCapturePermission) {
                    permissionsBannerCard
                }
                sourceListCard
                if let source = selectedSource {
                    sourceDetailCard(for: source)
                } else {
                    emptySelectionCard
                }
            }
            .padding(12)
        }
        .onAppear {
            if engine.selectedSourceID == nil {
                engine.selectedSourceID = engine.project.sources.first?.id
            }
        }
    }

    // MARK: - Top Bar

    private var topBar: some View {
        HStack(spacing: 8) {
            Label {
                Text("Video Sources")
                    .font(.system(size: 13, weight: .semibold))
            } icon: {
                Image(systemName: "video.badge.plus")
                    .foregroundStyle(Color.accentColor)
            }

            Text("\(engine.project.sources.count)")
                .font(.system(size: 10, weight: .semibold, design: .monospaced))
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(Color.primary.opacity(0.08), in: Capsule())

            Spacer(minLength: 4)

            Button {
                isRefreshingHardware = true
                Task {
                    await engine.refreshDevicesAndScreens(allowScreenPermissionProbe: true)
                    isRefreshingHardware = false
                }
            } label: {
                Image(systemName: "arrow.clockwise")
                    .rotationEffect(.degrees(isRefreshingHardware ? 360 : 0))
                    .animation(
                        isRefreshingHardware
                            ? .linear(duration: 0.7).repeatForever(autoreverses: false)
                            : .default,
                        value: isRefreshingHardware
                    )
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .help("Refresh Cameras, Displays & Windows")

            Menu {
                // Live camera submenu listing every physical & virtual camera directly
                Menu {
                    let physicalCams = engine.cameras.filter { !$0.isVirtual }
                    let virtualCams = engine.cameras.filter { $0.isVirtual }

                    if !physicalCams.isEmpty {
                        Section("Connected Cameras") {
                            ForEach(physicalCams) { cam in
                                Button {
                                    engine.addWebcamSource(device: cam)
                                } label: {
                                    Label(cam.name, systemImage: "web.camera")
                                }
                            }
                        }
                    }

                    if !virtualCams.isEmpty {
                        Section("Virtual Cameras") {
                            ForEach(virtualCams) { cam in
                                Button {
                                    engine.addWebcamSource(device: cam)
                                } label: {
                                    Label("\(cam.name) (Virtual)", systemImage: "video.badge.ellipsis")
                                }
                            }
                        }
                    }

                    if engine.cameras.isEmpty {
                        Button {
                            engine.addSource(kind: .webcam)
                        } label: {
                            Label("Default System Camera", systemImage: "web.camera")
                        }
                    }

                    Divider()

                    Button {
                        Task { await engine.refreshDevicesAndScreens() }
                    } label: {
                        Label("Refresh Camera List", systemImage: "arrow.clockwise")
                    }
                } label: {
                    Label(VideoSourceKind.webcam.displayName, systemImage: VideoSourceKind.webcam.systemImage)
                }

                Divider()

                ForEach(VideoSourceKind.allCases.filter { $0 != .webcam }) { kind in
                    Button {
                        engine.addSource(kind: kind)
                    } label: {
                        Label(kind.displayName, systemImage: kind.systemImage)
                    }
                }
            } label: {
                Label("Add Source", systemImage: "plus")
                    .font(.system(size: 11, weight: .medium))
            }
            .menuStyle(.borderedButton)
            .controlSize(.small)
            .fixedSize()
        }
    }

    // MARK: - Lost-Source Privacy Recovery (FIX-01)

    private var lostSourcesSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(engine.lostSourceAlerts) { alert in
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 6) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                        Text("\(alert.sourceName) paused")
                            .font(.system(size: 11, weight: .semibold))
                        Spacer()
                        Button {
                            engine.dismissLostSourceAlert(sourceID: alert.sourceID)
                        } label: {
                            Image(systemName: "xmark")
                                .font(.system(size: 9.5, weight: .bold))
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                    }
                    Text("\(alert.missingTargetLabel) is no longer available. Choose a replacement below to resume.")
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    ForEach(alert.candidates.prefix(3)) { cand in
                        Button("Switch to \(cand.label)") {
                            engine.confirmSourceReplacement(sourceID: alert.sourceID, candidate: cand)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                    }
                }
                .padding(9)
                .background(Color.orange.opacity(0.10), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .stroke(Color.orange.opacity(0.32), lineWidth: 1)
                )
            }
        }
    }

    // MARK: - Permissions Guidance Banner

    private var permissionsBannerCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "lock.shield.fill")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.orange)
                Text("macOS Permissions Needed")
                    .font(.system(size: 11, weight: .semibold))
                Spacer()
                Button {
                    dismissedPermissionBanner = true
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help("Dismiss")
            }

            if !engine.hasCameraPermission {
                HStack(spacing: 6) {
                    Text("Camera access is off.")
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("Open Camera Settings") {
                        StudioEngine.openCameraPrivacySettings()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                }
            }

            if !engine.hasScreenCapturePermission {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Screen Recording is needed for display & window capture.")
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    HStack(spacing: 6) {
                        Button("Open Settings") {
                            Task { await engine.requestAndOpenScreenRecordingSettings() }
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.mini)

                        Button("Re-check") {
                            Task { await engine.refreshDevicesAndScreens(allowScreenPermissionProbe: true) }
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.mini)

                        if engine.canRelaunchAppBundle {
                            Button("Quit & Reopen") {
                                Task { await engine.relaunchApplication() }
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.mini)
                            .help("Quit and relaunch FocalBay so macOS activates the Screen Recording toggle")
                        }
                    }
                    Text("After turning it ON (or removing an older entry with \"−\" and re-adding), click Quit & Reopen.")
                        .font(.system(size: 9.5))
                        .foregroundStyle(.tertiary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .padding(9)
        .background(Color.orange.opacity(0.10), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .stroke(Color.orange.opacity(0.32), lineWidth: 1)
        )
    }

    // MARK: - Source List

    private var sourceListCard: some View {
        VStack(alignment: .leading, spacing: 6) {
            if engine.project.sources.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "video.slash")
                        .font(.system(size: 22))
                        .foregroundStyle(.secondary)
                    Text("No video sources configured")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.secondary)
                    Text("Use + Add Source above to connect webcams, displays, media, IP streams, or mobile cameras.")
                        .font(.system(size: 11))
                        .foregroundStyle(.tertiary)
                        .multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 16)
            } else {
                ForEach(engine.project.sources) { source in
                    sourceRow(source)
                }
            }
        }
        .padding(8)
        .background(cardBackground)
    }

    private func sourceRow(_ source: VideoSourceConfig) -> some View {
        let isSelected = selectedSource?.id == source.id
        let status = engine.sourceManager.statusText(for: source.id) ?? "Standby"
        let isActive = engine.sourceManager.provider(for: source.id)?.isRunning ?? false

        return HStack(spacing: 8) {
            ZStack {
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(isSelected ? Color.accentColor.opacity(0.22) : Color.primary.opacity(0.06))
                    .frame(width: 28, height: 28)
                Image(systemName: source.kind.systemImage)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(isSelected ? Color.accentColor : .primary)
            }

            VStack(alignment: .leading, spacing: 2) {
                Text(source.name)
                    .font(.system(size: 12, weight: isSelected ? .semibold : .medium))
                    .lineLimit(1)

                HStack(spacing: 4) {
                    Circle()
                        .fill(isActive ? Color.green : Color.orange.opacity(0.7))
                        .frame(width: 6, height: 6)
                    Text(status)
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }

            Spacer(minLength: 4)

            Button {
                engine.addLayer(using: source.id)
                engine.notify("Added \"\(source.name)\" to scene")
            } label: {
                Image(systemName: "plus.rectangle.on.rectangle")
                    .font(.system(size: 11))
            }
            .buttonStyle(.borderless)
            .help("Add \"\(source.name)\" to Current Scene")

            Button(role: .destructive) {
                let deletingSelected = engine.selectedSourceID == source.id
                engine.removeSource(source.id)
                if deletingSelected {
                    engine.selectedSourceID = engine.project.sources.first?.id
                }
            } label: {
                Image(systemName: "trash")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.borderless)
            .help("Delete Source")
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(isSelected ? Color.accentColor.opacity(0.14) : Color.clear)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .stroke(isSelected ? Color.accentColor.opacity(0.55) : Color.clear, lineWidth: 1)
        )
        .contentShape(Rectangle())
        .onTapGesture {
            engine.selectedSourceID = source.id
        }
    }

    private var emptySelectionCard: some View {
        VStack(spacing: 6) {
            Text("Select a source to configure its properties.")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
        .padding(16)
        .background(cardBackground)
    }

    // MARK: - Selected Source Detail Editor

    private func sourceDetailCard(for source: VideoSourceConfig) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            // Header + Editable Name
            HStack(spacing: 8) {
                Image(systemName: source.kind.systemImage)
                    .foregroundStyle(Color.accentColor)
                    .font(.system(size: 13, weight: .semibold))
                Text(source.kind.displayName)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                Button {
                    engine.addLayer(using: source.id)
                } label: {
                    Label("Add to Scene", systemImage: "plus.square.on.square")
                        .font(.system(size: 10, weight: .medium))
                }
                .buttonStyle(.bordered)
                .controlSize(.mini)
            }

            HStack(spacing: 6) {
                Text("Name")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.secondary)
                    .frame(width: 44, alignment: .leading)
                TextField("Source Name", text: binding(for: source, keyPath: \.name))
                    .textFieldStyle(.roundedBorder)
                    .controlSize(.small)
            }

            Divider()

            switch source.kind {
            case .webcam:
                webcamEditor(source)
            case .screenDisplay:
                screenDisplayEditor(source)
            case .appWindow:
                appWindowEditor(source)
            case .screenRegion:
                screenRegionEditor(source)
            case .mediaFile:
                mediaFileEditor(source)
            case .mediaPlaylist:
                mediaPlaylistEditor(source)
            case .ipCamera, .lanStream:
                ipAndLANStreamEditor(source)
            case .ndiSource:
                ndiSourceEditor(source)
            case .mobileCompanion:
                mobileCompanionEditor(source)
            case .webPage:
                webPageEditor(source)
            case .solidColor:
                solidColorEditor(source)
            case .whiteboard:
                whiteboardEditor(source)
            case .testPattern:
                testPatternEditor
            }
        }
        .padding(10)
        .background(cardBackground)
    }

    // MARK: - 1. Webcam Editor

    @ViewBuilder
    private func webcamEditor(_ source: VideoSourceConfig) -> some View {
        let cameraSelection = Binding<String>(
            get: { source.deviceUniqueID ?? "" },
            set: { newID in
                mutate(source) { updated in
                    updated.deviceUniqueID = newID.isEmpty ? nil : newID
                    if let cam = engine.cameras.first(where: { $0.uniqueID == newID }) {
                        updated.name = cam.name
                    }
                }
            }
        )

        VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Camera Device")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.secondary)
                Picker("Camera Device", selection: cameraSelection) {
                    Text("Default Physical Camera").tag("")
                    ForEach(engine.cameras) { cam in
                        let suffix = cam.isVirtual ? " (Virtual)" : (cam.isExternal ? " (USB / External)" : "")
                        Text("\(cam.name)\(suffix)")
                            .tag(cam.uniqueID)
                    }
                    if let currentID = source.deviceUniqueID,
                       !currentID.isEmpty,
                       !engine.cameras.contains(where: { $0.uniqueID == currentID }) {
                        Text("Connected Device (\(currentID.prefix(8))…)").tag(currentID)
                    }
                }
                .labelsHidden()
                .controlSize(.small)
            }

            // Quick Mirror / Flip controls right inside Webcam editor
            HStack(spacing: 8) {
                let isMirrored = engine.isSourceFlippedHorizontal(source.id)
                let isFlippedV = engine.isSourceFlippedVertical(source.id)

                if isMirrored {
                    Button {
                        engine.setSourceFlip(source.id, horizontal: false)
                    } label: {
                        Label("Mirror (Flip H)", systemImage: "arrow.left.and.right.righttriangle.left.righttriangle.right")
                            .font(.system(size: 10, weight: .semibold))
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.accentColor)
                    .controlSize(.small)
                } else {
                    Button {
                        engine.setSourceFlip(source.id, horizontal: true)
                    } label: {
                        Label("Mirror (Flip H)", systemImage: "arrow.left.and.right.righttriangle.left.righttriangle.right")
                            .font(.system(size: 10, weight: .medium))
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }

                if isFlippedV {
                    Button {
                        engine.setSourceFlip(source.id, vertical: false)
                    } label: {
                        Label("Flip V", systemImage: "arrow.up.and.down.righttriangle.up.righttriangle.down")
                            .font(.system(size: 10, weight: .semibold))
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.accentColor)
                    .controlSize(.small)
                } else {
                    Button {
                        engine.setSourceFlip(source.id, vertical: true)
                    } label: {
                        Label("Flip V", systemImage: "arrow.up.and.down.righttriangle.up.righttriangle.down")
                            .font(.system(size: 10, weight: .medium))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
            }

            Divider()

            HStack {
                Text("Hardware Controls")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Reset") {
                    mutate(source) { $0.cameraHardware = CameraHardwareSettings() }
                }
                .buttonStyle(.borderless)
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(Color.accentColor)
            }

            // Exposure
            Toggle("Auto Exposure", isOn: binding(for: source, keyPath: \.cameraHardware.autoExposure))
                .toggleStyle(.switch)
                .controlSize(.mini)
                .font(.system(size: 11))

            compactSlider(
                title: "Exposure Bias",
                value: binding(for: source, keyPath: \.cameraHardware.exposureBias),
                range: -2.0...2.0,
                formatted: String(format: "%+.2f EV", source.cameraHardware.exposureBias)
            )
            .disabled(source.cameraHardware.autoExposure)
            .opacity(source.cameraHardware.autoExposure ? 0.5 : 1.0)

            // White Balance
            Toggle("Auto White Balance", isOn: binding(for: source, keyPath: \.cameraHardware.autoWhiteBalance))
                .toggleStyle(.switch)
                .controlSize(.mini)
                .font(.system(size: 11))

            compactSlider(
                title: "White Balance",
                value: binding(for: source, keyPath: \.cameraHardware.whiteBalanceKelvin),
                range: 2800...7500,
                formatted: "\(Int(source.cameraHardware.whiteBalanceKelvin.rounded())) K"
            )
            .disabled(source.cameraHardware.autoWhiteBalance)
            .opacity(source.cameraHardware.autoWhiteBalance ? 0.5 : 1.0)

            // Focus
            Toggle("Auto Focus", isOn: binding(for: source, keyPath: \.cameraHardware.autoFocus))
                .toggleStyle(.switch)
                .controlSize(.mini)
                .font(.system(size: 11))

            compactSlider(
                title: "Manual Focus",
                value: binding(for: source, keyPath: \.cameraHardware.focusPosition),
                range: 0.0...1.0,
                formatted: "\(Int((source.cameraHardware.focusPosition * 100).rounded()))%"
            )
            .disabled(source.cameraHardware.autoFocus)
            .opacity(source.cameraHardware.autoFocus ? 0.5 : 1.0)

            // Low-Light Boost
            Toggle("Low-Light Boost", isOn: binding(for: source, keyPath: \.cameraHardware.lowLightBoost))
                .toggleStyle(.switch)
                .controlSize(.mini)
                .font(.system(size: 11))

            Divider()

            uvcHardwareControlsSection
        }
    }

    @ViewBuilder
    private var uvcHardwareControlsSection: some View {
        DisclosureGroup(isExpanded: $showUVCControls) {
            VStack(alignment: .leading, spacing: 8) {
                if engine.uvcDevices.isEmpty {
                    Text("Plug in a USB UVC webcam and tap Refresh to unlock raw hardware PTZ, gain, exposure & anti-flicker controls.")
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                } else {
                    let effectiveLocID: UInt32 = {
                        if selectedUVCLocationID != 0,
                           engine.uvcDevices.contains(where: { $0.locationID == selectedUVCLocationID }) {
                            return selectedUVCLocationID
                        }
                        return engine.uvcDevices[0].locationID
                    }()

                    let uvcSelection = Binding<UInt32>(
                        get: { effectiveLocID },
                        set: { newLocID in
                            selectedUVCLocationID = newLocID
                            if engine.uvcCapabilities[newLocID] == nil {
                                engine.queryUVCCapabilities(for: newLocID)
                            }
                        }
                    )

                    VStack(alignment: .leading, spacing: 4) {
                        Text("USB UVC Interface")
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(.secondary)

                        Picker("USB UVC Interface", selection: uvcSelection) {
                            ForEach(engine.uvcDevices) { device in
                                Text("\(device.name) (\(String(format: "0x%04X:0x%04X", device.vendorID, device.productID)))")
                                    .tag(device.locationID)
                            }
                        }
                        .labelsHidden()
                        .controlSize(.small)
                    }

                    HStack(spacing: 6) {
                        Button {
                            selectedUVCLocationID = effectiveLocID
                            engine.queryUVCCapabilities(for: effectiveLocID)
                        } label: {
                            Label("Query Hardware", systemImage: "cpu")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)

                        Button {
                            engine.resetUVCControls(locationID: effectiveLocID)
                        } label: {
                            Label("Reset UVC Defaults", systemImage: "arrow.counterclockwise")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }

                    if let capabilities = engine.uvcCapabilities[effectiveLocID] {
                        if capabilities.isEmpty {
                            Text("No writable UVC controls reported by this USB camera interface.")
                                .font(.system(size: 10))
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        } else {
                            VStack(alignment: .leading, spacing: 8) {
                                ForEach(capabilities, id: \.control) { cap in
                                    uvcCapabilityControlRow(cap, locationID: effectiveLocID)
                                }
                            }
                            .padding(.top, 2)
                        }
                    } else {
                        Text("Tap \"Query Hardware\" to read supported UVC registers from this USB device.")
                            .font(.system(size: 10))
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            .padding(.top, 6)
        } label: {
            HStack(spacing: 6) {
                Label("USB UVC Hardware Controls (IOKit)", systemImage: "cable.connector")
                    .font(.system(size: 11, weight: .semibold))
                Spacer()
                if !engine.uvcDevices.isEmpty {
                    Text("\(engine.uvcDevices.count)")
                        .font(.system(size: 9, weight: .semibold, design: .monospaced))
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(Color.accentColor.opacity(0.18), in: Capsule())
                        .foregroundStyle(Color.accentColor)
                }
            }
        }
    }

    @ViewBuilder
    private func uvcCapabilityControlRow(_ cap: UVCCapabilityRange, locationID: UInt32) -> some View {
        let formattedValue = formatUVCValue(cap)
        if cap.maxValue > cap.minValue {
            compactSlider(
                title: cap.control.rawValue,
                value: Binding<Double>(
                    get: { Double(cap.currentValue) },
                    set: { newVal in
                        let clamped = max(Double(cap.minValue), min(Double(cap.maxValue), newVal.rounded()))
                        engine.setUVCControl(cap.control, value: Int32(clamped), locationID: locationID)
                    }
                ),
                range: Double(cap.minValue)...Double(cap.maxValue),
                formatted: formattedValue
            )
        } else {
            HStack {
                Text(cap.control.rawValue)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                Spacer()
                Text(formattedValue)
                    .font(.system(size: 10, weight: .medium, design: .monospaced))
                    .foregroundStyle(.primary)
            }
        }
    }

    private func formatUVCValue(_ cap: UVCCapabilityRange) -> String {
        switch cap.control {
        case .powerLineFrequency:
            switch cap.currentValue {
            case 0: return "Off"
            case 1: return "50 Hz"
            case 2: return "60 Hz"
            case 3: return "Auto"
            default: return "\(cap.currentValue)"
            }
        case .whiteBalanceTemp:
            return "\(cap.currentValue) K"
        default:
            return "\(cap.currentValue)"
        }
    }

    // MARK: - 2. Screen Display Editor

    private func screenCaptureModePicker(for source: VideoSourceConfig) -> some View {
        Picker("Capture Mode", selection: Binding<VideoSourceKind>(
            get: { source.kind == .screenRegion ? .screenRegion : .screenDisplay },
            set: { newKind in
                mutate(source) { updated in
                    updated.kind = newKind
                    if newKind == .screenRegion &&
                        updated.screenCropRect.width >= 0.99 &&
                        updated.screenCropRect.height >= 0.99 {
                        updated.screenCropRect = NormalizedRect(x: 0.15, y: 0.15, width: 0.70, height: 0.70)
                    }
                }
            }
        )) {
            Text("Full Display").tag(VideoSourceKind.screenDisplay)
            Text("Custom Region").tag(VideoSourceKind.screenRegion)
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .controlSize(.small)
    }

    @ViewBuilder
    private func screenDisplayEditor(_ source: VideoSourceConfig) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            screenCaptureModePicker(for: source)
            displayPicker(for: source)

            Button {
                var regionSource = source
                regionSource.kind = .screenRegion
                if regionSource.screenCropRect.width >= 0.99 && regionSource.screenCropRect.height >= 0.99 {
                    regionSource.screenCropRect = NormalizedRect(x: 0.15, y: 0.15, width: 0.70, height: 0.70)
                }
                engine.updateSource(regionSource)
                ScreenRegionOverlayController.shared.show(
                    for: regionSource.id,
                    displayID: regionSource.displayID,
                    initialRect: regionSource.screenCropRect,
                    onChange: { newRect in
                        mutate(regionSource) { $0.kind = .screenRegion; $0.screenCropRect = newRect }
                    }
                )
            } label: {
                Label("Select & Crop Region on Screen…", systemImage: "crop")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
            .controlSize(.small)

            Toggle("Auto-size presentation to 1080p", isOn: binding(for: source, keyPath: \.autoFit1080p))
                .toggleStyle(.switch)
                .controlSize(.mini)
                .font(.system(size: 11))
                .help("Scales 4K/5K/ultrawide displays into 1920×1080 while preserving aspect ratio")

            Toggle("Exclude FocalBay windows", isOn: binding(for: source, keyPath: \.excludeOwnWindows))
                .toggleStyle(.switch)
                .controlSize(.mini)
                .font(.system(size: 11))

            Toggle("Show Mouse Cursor", isOn: binding(for: source, keyPath: \.showCursor))
                .toggleStyle(.switch)
                .controlSize(.mini)
                .font(.system(size: 11))

            Toggle("Capture System Audio", isOn: binding(for: source, keyPath: \.captureSystemAudio))
                .toggleStyle(.switch)
                .controlSize(.mini)
                .font(.system(size: 11))

            Toggle("Keep audio playing across scenes", isOn: binding(for: source, keyPath: \.playAudioAcrossScenes))
                .toggleStyle(.switch)
                .controlSize(.mini)
                .font(.system(size: 11))
        }
    }

    // MARK: - 3. App Window Editor

    @ViewBuilder
    private func appWindowEditor(_ source: VideoSourceConfig) -> some View {
        let windowSelection = Binding<UInt32>(
            get: { source.windowID ?? 0 },
            set: { newID in
                mutate(source) { updated in
                    if newID == 0 {
                        updated.windowID = nil
                        updated.windowTitle = nil
                        updated.windowOwnerBundleID = nil
                        updated.windowOwnerAppName = nil
                    } else {
                        updated.windowID = newID
                        if let win = engine.windows.first(where: { $0.windowID == newID }) {
                            updated.windowTitle = win.title
                            updated.windowOwnerBundleID = win.ownerBundleID
                            updated.windowOwnerAppName = win.appName
                        }
                    }
                }
            }
        )

        VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text("Application Window")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("Refresh") {
                        Task { await engine.refreshDevicesAndScreens(allowScreenPermissionProbe: true) }
                    }
                    .buttonStyle(.borderless)
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(Color.accentColor)
                }

                Picker("Application Window", selection: windowSelection) {
                    Text("Select Application Window…").tag(UInt32(0))
                    ForEach(engine.windows) { win in
                        let displayTitle = win.title.isEmpty ? "Untitled Window" : win.title
                        Text("\(win.appName) — \(displayTitle)")
                            .tag(win.windowID)
                    }
                    if let currentID = source.windowID,
                       currentID != 0,
                       !engine.windows.contains(where: { $0.windowID == currentID }) {
                        Text(source.windowTitle ?? "Window #\(currentID)").tag(currentID)
                    }
                }
                .labelsHidden()
                .controlSize(.small)
            }

            Toggle("Auto-size presentation to 1080p", isOn: binding(for: source, keyPath: \.autoFit1080p))
                .toggleStyle(.switch)
                .controlSize(.mini)
                .font(.system(size: 11))
                .help("Automatically scales oversized Retina/4K/5K windows cleanly into 1920×1080 while preserving aspect ratio")

            Toggle("Show Mouse Cursor", isOn: binding(for: source, keyPath: \.showCursor))
                .toggleStyle(.switch)
                .controlSize(.mini)
                .font(.system(size: 11))

            Toggle("Capture System Audio", isOn: binding(for: source, keyPath: \.captureSystemAudio))
                .toggleStyle(.switch)
                .controlSize(.mini)
                .font(.system(size: 11))
        }
    }

    // MARK: - 4. Screen Region Editor

    @ViewBuilder
    private func screenRegionEditor(_ source: VideoSourceConfig) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            screenCaptureModePicker(for: source)
            displayPicker(for: source)

            Button {
                ScreenRegionOverlayController.shared.toggle(
                    for: source.id,
                    displayID: source.displayID,
                    initialRect: source.screenCropRect,
                    onChange: { newRect in
                        mutate(source) { $0.screenCropRect = newRect }
                    }
                )
            } label: {
                Label("Drag & Resize Box on Screen…", systemImage: "viewfinder.rectangular")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)

            // Interactive mini visual crop map (drag directly to reposition!)
            GeometryReader { geo in
                let w = max(1, geo.size.width)
                let h = max(1, geo.size.height)
                ZStack(alignment: .topLeading) {
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(Color.primary.opacity(0.06))
                        .overlay(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .stroke(Color.primary.opacity(0.15), lineWidth: 1)
                        )
                    RoundedRectangle(cornerRadius: 4, style: .continuous)
                        .fill(Color.accentColor.opacity(0.28))
                        .overlay(
                            RoundedRectangle(cornerRadius: 4, style: .continuous)
                                .stroke(Color.accentColor, lineWidth: 1.5)
                        )
                        .frame(
                            width: max(8, min(w, source.screenCropRect.width * w)),
                            height: max(8, min(h, source.screenCropRect.height * h))
                        )
                        .offset(
                            x: max(0, min(w - 8, source.screenCropRect.x * w)),
                            y: max(0, min(h - 8, source.screenCropRect.y * h))
                        )
                }
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { value in
                            let rw = source.screenCropRect.width
                            let rh = source.screenCropRect.height
                            let nx = max(0.0, min(1.0 - rw, Double(value.location.x / w) - rw * 0.5))
                            let ny = max(0.0, min(1.0 - rh, Double(value.location.y / h) - rh * 0.5))
                            mutate(source) { $0.screenCropRect = NormalizedRect(x: nx, y: ny, width: rw, height: rh) }
                        }
                )
            }
            .frame(height: 76)

            // Quick Preset Regions
            VStack(alignment: .leading, spacing: 4) {
                Text("Quick Region Presets")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.secondary)
                HStack(spacing: 6) {
                    Button("Top-Left Quarter") {
                        mutate(source) { $0.screenCropRect = NormalizedRect(x: 0.0, y: 0.0, width: 0.5, height: 0.5) }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)

                    Button("Center 16:9") {
                        mutate(source) { $0.screenCropRect = NormalizedRect(x: 0.15, y: 0.15, width: 0.70, height: 0.70) }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)

                    Button("Full") {
                        mutate(source) { $0.screenCropRect = .full }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                }
            }

            compactSlider(
                title: "Crop X",
                value: Binding(
                    get: { source.screenCropRect.x },
                    set: { newX in
                        mutate(source) { updated in
                            updated.screenCropRect.x = max(0, min(0.95, newX))
                            if updated.screenCropRect.x + updated.screenCropRect.width > 1.0 {
                                updated.screenCropRect.width = max(0.05, 1.0 - updated.screenCropRect.x)
                            }
                        }
                    }
                ),
                range: 0.0...0.95,
                formatted: "\(Int((source.screenCropRect.x * 100).rounded()))%"
            )

            compactSlider(
                title: "Crop Y",
                value: Binding(
                    get: { source.screenCropRect.y },
                    set: { newY in
                        mutate(source) { updated in
                            updated.screenCropRect.y = max(0, min(0.95, newY))
                            if updated.screenCropRect.y + updated.screenCropRect.height > 1.0 {
                                updated.screenCropRect.height = max(0.05, 1.0 - updated.screenCropRect.y)
                            }
                        }
                    }
                ),
                range: 0.0...0.95,
                formatted: "\(Int((source.screenCropRect.y * 100).rounded()))%"
            )

            compactSlider(
                title: "Crop Width",
                value: Binding(
                    get: { source.screenCropRect.width },
                    set: { newW in
                        mutate(source) { updated in
                            let maxW = max(0.05, 1.0 - updated.screenCropRect.x)
                            updated.screenCropRect.width = max(0.05, min(maxW, newW))
                        }
                    }
                ),
                range: 0.05...1.0,
                formatted: "\(Int((source.screenCropRect.width * 100).rounded()))%"
            )

            compactSlider(
                title: "Crop Height",
                value: Binding(
                    get: { source.screenCropRect.height },
                    set: { newH in
                        mutate(source) { updated in
                            let maxH = max(0.05, 1.0 - updated.screenCropRect.y)
                            updated.screenCropRect.height = max(0.05, min(maxH, newH))
                        }
                    }
                ),
                range: 0.05...1.0,
                formatted: "\(Int((source.screenCropRect.height * 100).rounded()))%"
            )

            Divider()

            Toggle("Auto-size presentation to 1080p", isOn: binding(for: source, keyPath: \.autoFit1080p))
                .toggleStyle(.switch)
                .controlSize(.mini)
                .font(.system(size: 11))
                .help("Automatically scales large cropped screen regions cleanly into 1920×1080 while preserving aspect ratio")

            Toggle("Show Mouse Cursor", isOn: binding(for: source, keyPath: \.showCursor))
                .toggleStyle(.switch)
                .controlSize(.mini)
                .font(.system(size: 11))

            Toggle("Capture System Audio", isOn: binding(for: source, keyPath: \.captureSystemAudio))
                .toggleStyle(.switch)
                .controlSize(.mini)
                .font(.system(size: 11))
        }
    }

    // MARK: - 5. Media File & Slides Editor

    @ViewBuilder
    private func mediaFileEditor(_ source: VideoSourceConfig) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Media File / Presentation")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.secondary)

                if let path = source.filePath, !path.isEmpty {
                    let filename = URL(fileURLWithPath: path).lastPathComponent
                    VStack(alignment: .leading, spacing: 2) {
                        Text(filename)
                            .font(.system(size: 11, weight: .semibold))
                            .lineLimit(1)
                        Text(path)
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                            .truncationMode(.middle)
                    }
                    .padding(8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 6))
                } else {
                    Text("No file selected")
                        .font(.system(size: 11))
                        .foregroundStyle(.tertiary)
                        .padding(8)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 6))
                }

                Button {
                    browseSingleMediaFile(for: source)
                } label: {
                    Label("Browse Video / Image / Slides…", systemImage: "folder")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)

                Text("Supports MP4, MOV, PNG, JPEG, GIF, multi-page PDF, and PowerPoint/Keynote (.pptx / .key) slides")
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            // Image / Video Framing Mode (Fit prevents zooming/cropping!)
            VStack(alignment: .leading, spacing: 4) {
                Text("Image / Slide Fit")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.secondary)
                Picker("Fit Mode", selection: Binding(
                    get: { engine.scaleMode(forSource: source.id) },
                    set: { engine.setScaleMode($0, forSource: source.id) }
                )) {
                    Text("Fit (No Crop)").tag(ContentScaleMode.aspectFit)
                    Text("Fill").tag(ContentScaleMode.aspectFill)
                    Text("Stretch").tag(ContentScaleMode.stretch)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .controlSize(.small)
            }

            Toggle("Keep audio playing across scenes", isOn: binding(for: source, keyPath: \.playAudioAcrossScenes))
                .toggleStyle(.switch)
                .controlSize(.mini)
                .font(.system(size: 11))

            Toggle("Continue playing while offstage", isOn: binding(for: source, keyPath: \.continuePlayingOffstage))
                .toggleStyle(.switch)
                .controlSize(.mini)
                .font(.system(size: 11))

            // Isolated leaf view for live slide controls & video progress (0 parent redraws when static/paused!)
            MediaFilePlaybackControlsView(
                provider: engine.playlistProvider(for: source.id),
                filePath: source.filePath,
                loopMedia: binding(for: source, keyPath: \.loopMedia)
            )
        }
    }

    // MARK: - 6. Media Playlist Editor

    @ViewBuilder
    private func mediaPlaylistEditor(_ source: VideoSourceConfig) -> some View {
        let provider = engine.playlistProvider(for: source.id)
        let isPlaying = provider?.isPlaying ?? source.playlist.isPlaying
        let activeIdx = provider?.currentIndex ?? source.playlist.currentIndex

        VStack(alignment: .leading, spacing: 10) {
            Button {
                browsePlaylistFiles(for: source)
            } label: {
                Label("Add Files…", systemImage: "plus.circle.fill")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)

            Text("Supports MP4, MOV, PNG, JPEG, GIF, multi-page PDF, and PowerPoint/Keynote (.pptx / .key) slides")
                .font(.system(size: 10))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            VStack(alignment: .leading, spacing: 4) {
                Text("Image / Slide Fit")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.secondary)
                Picker("Fit Mode", selection: Binding(
                    get: { engine.scaleMode(forSource: source.id) },
                    set: { engine.setScaleMode($0, forSource: source.id) }
                )) {
                    Text("Fit (No Crop)").tag(ContentScaleMode.aspectFit)
                    Text("Fill").tag(ContentScaleMode.aspectFill)
                    Text("Stretch").tag(ContentScaleMode.stretch)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .controlSize(.small)
            }

            // Transport Bar
            VStack(spacing: 6) {
                if let provider, !source.playlist.items.isEmpty {
                    HStack {
                        Text("Now Playing:")
                            .font(.system(size: 10))
                            .foregroundStyle(.secondary)
                        Text(provider.currentItemTitle)
                            .font(.system(size: 10, weight: .semibold))
                            .lineLimit(1)
                        Spacer()
                    }
                    ProgressView(value: provider.currentProgress)
                        .progressViewStyle(.linear)
                        .controlSize(.small)
                }

                HStack(spacing: 6) {
                    Button {
                        provider?.previousItem()
                    } label: {
                        Image(systemName: "backward.end.fill")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(source.playlist.items.isEmpty)
                    .help("Previous Item")

                    Button {
                        if isPlaying {
                            provider?.pause()
                            mutate(source) { $0.playlist.isPlaying = false }
                        } else {
                            provider?.play()
                            mutate(source) { $0.playlist.isPlaying = true }
                        }
                    } label: {
                        Label(isPlaying ? "Pause" : "Play", systemImage: isPlaying ? "pause.fill" : "play.fill")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .disabled(source.playlist.items.isEmpty)

                    Button {
                        provider?.nextItem()
                    } label: {
                        Image(systemName: "forward.end.fill")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(source.playlist.items.isEmpty)
                    .help("Next Item")
                }
            }
            .padding(8)
            .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 7))

            // Loop Mode & Shuffle & Transition
            VStack(alignment: .leading, spacing: 4) {
                Text("Loop Mode")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.secondary)
                Picker("Loop Mode", selection: binding(for: source, keyPath: \.playlist.loopMode)) {
                    ForEach(PlaylistLoopMode.allCases) { mode in
                        Text(mode.rawValue).tag(mode)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .controlSize(.small)
            }

            Toggle("Keep audio playing across scenes", isOn: binding(for: source, keyPath: \.playAudioAcrossScenes))
                .toggleStyle(.switch)
                .controlSize(.mini)
                .font(.system(size: 11))

            Toggle("Continue playing while offstage", isOn: binding(for: source, keyPath: \.continuePlayingOffstage))
                .toggleStyle(.switch)
                .controlSize(.mini)
                .font(.system(size: 11))

            Toggle("Shuffle Playlist", isOn: binding(for: source, keyPath: \.playlist.shuffle))
                .toggleStyle(.switch)
                .controlSize(.mini)
                .font(.system(size: 11))

            compactSlider(
                title: "Transition Duration",
                value: binding(for: source, keyPath: \.playlist.transitionDuration),
                range: 0.0...3.0,
                formatted: String(format: "%.1fs", source.playlist.transitionDuration)
            )

            Divider()

            // Playlist Items List
            HStack {
                Text("Queue (\(source.playlist.items.count))")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                if !source.playlist.items.isEmpty {
                    Button("Clear All") {
                        mutate(source) {
                            $0.playlist.items.removeAll()
                            $0.playlist.currentIndex = 0
                        }
                    }
                    .buttonStyle(.borderless)
                    .font(.system(size: 10))
                    .foregroundStyle(.red)
                }
            }

            if source.playlist.items.isEmpty {
                Text("Supports MP4, MOV, PNG, JPEG, GIF, PDF, and PowerPoint/Keynote (.pptx / .key) slides — add files above to build a continuous playlist.")
                    .font(.system(size: 11))
                    .foregroundStyle(.tertiary)
                    .padding(.vertical, 6)
            } else {
                VStack(spacing: 4) {
                    ForEach(Array(source.playlist.items.enumerated()), id: \.element.id) { index, item in
                        let isCurrent = index == activeIdx
                        HStack(spacing: 6) {
                            Button {
                                provider?.selectItem(at: index)
                                mutate(source) { $0.playlist.currentIndex = index }
                            } label: {
                                HStack(spacing: 5) {
                                    Text("\(index + 1)")
                                        .font(.system(size: 10, weight: .semibold, design: .monospaced))
                                        .foregroundStyle(isCurrent ? Color.accentColor : .secondary)
                                        .frame(width: 16, alignment: .trailing)
                                    Image(systemName: item.isImage ? "photo" : "film")
                                        .font(.system(size: 10))
                                        .foregroundStyle(isCurrent ? Color.accentColor : .secondary)
                                    Text(item.title)
                                        .font(.system(size: 11, weight: isCurrent ? .semibold : .regular))
                                        .lineLimit(1)
                                }
                            }
                            .buttonStyle(.plain)

                            Spacer(minLength: 4)

                            Stepper(
                                value: Binding(
                                    get: { item.durationSeconds },
                                    set: { newDur in
                                        mutate(source) { updated in
                                            if updated.playlist.items.indices.contains(index) {
                                                updated.playlist.items[index].durationSeconds = max(1.0, min(120.0, newDur))
                                            }
                                        }
                                    }
                                ),
                                in: 1...120,
                                step: 1
                            ) {
                                Text("\(Int(item.durationSeconds))s")
                                    .font(.system(size: 10, design: .monospaced))
                                    .monospacedDigit()
                                    .foregroundStyle(.secondary)
                            }
                            .controlSize(.mini)
                            .fixedSize()
                            .help("Slide / Image Display Duration (seconds)")

                            Button(role: .destructive) {
                                mutate(source) { updated in
                                    updated.playlist.items.removeAll { $0.id == item.id }
                                    if updated.playlist.currentIndex >= updated.playlist.items.count {
                                        updated.playlist.currentIndex = max(0, updated.playlist.items.count - 1)
                                    }
                                }
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .font(.system(size: 12))
                                    .foregroundStyle(.secondary)
                            }
                            .buttonStyle(.borderless)
                            .help("Remove from Playlist")
                        }
                        .padding(.horizontal, 6)
                        .padding(.vertical, 5)
                        .background(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .fill(isCurrent ? Color.accentColor.opacity(0.14) : Color.primary.opacity(0.04))
                        )
                    }
                }
            }
        }
    }

    // MARK: - 7. IP Camera & LAN Stream Editor

    @ViewBuilder
    private func ipAndLANStreamEditor(_ source: VideoSourceConfig) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Stream URL (RTSP / MJPEG / HTTP)")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.secondary)
                TextField(
                    "rtsp://192.168.1.100:554/stream1 or http://.../live.mjpg",
                    text: optionalStringBinding(for: source, keyPath: \.streamURL)
                )
                .textFieldStyle(.roundedBorder)
                .controlSize(.small)
                .font(.system(size: 11, design: .monospaced))
            }

            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Username")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(.secondary)
                    TextField("Optional", text: optionalStringBinding(for: source, keyPath: \.streamUsername))
                        .textFieldStyle(.roundedBorder)
                        .controlSize(.small)
                }

                VStack(alignment: .leading, spacing: 3) {
                    Text("Password")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(.secondary)
                    SecureField("Optional", text: optionalStringBinding(for: source, keyPath: \.streamPassword))
                        .textFieldStyle(.roundedBorder)
                        .controlSize(.small)
                }
            }

            HStack {
                if source.requiresConnectionConfirmation {
                    Text("Paused (imported source)")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.orange)
                }
                Spacer()
                Button {
                    if source.requiresConnectionConfirmation {
                        mutate(source) { $0.requiresConnectionConfirmation = false }
                        engine.approveImportedNetworkSources([source.id])
                    } else if let provider = engine.sourceManager.provider(for: source.id) {
                        provider.stop()
                        provider.start()
                    }
                } label: {
                    Label(
                        source.requiresConnectionConfirmation ? "Approve & Connect" : "Reconnect Stream",
                        systemImage: source.requiresConnectionConfirmation ? "checkmark.shield" : "arrow.triangle.2.circlepath"
                    )
                }
                .buttonStyle(.bordered)
                .controlSize(.mini)
            }

            Divider()

            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Label("Discovered LAN Feeds", systemImage: "bonjour")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.secondary)
                    Spacer()
                    Text("\(engine.discoveredLANStreams.count)")
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(.tertiary)
                }

                if engine.discoveredLANStreams.isEmpty {
                    Text("Listening for FocalBay & Bonjour LAN feeds on your local network…")
                        .font(.system(size: 10))
                        .foregroundStyle(.tertiary)
                } else {
                    ForEach(engine.discoveredLANStreams) { stream in
                        Button {
                            mutate(source) { updated in
                                updated.streamURL = stream.streamURL
                                updated.name = stream.name
                            }
                        } label: {
                            HStack(spacing: 6) {
                                Image(systemName: "network")
                                    .foregroundStyle(Color.accentColor)
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(stream.name)
                                        .font(.system(size: 11, weight: .medium))
                                    Text(stream.streamURL)
                                        .font(.system(size: 9, design: .monospaced))
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                                Image(systemName: "arrow.down.circle")
                                    .foregroundStyle(.secondary)
                            }
                            .padding(.horizontal, 8)
                            .padding(.vertical, 5)
                            .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 6))
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
    }

    // MARK: - 7b. NDI Network Source Editor

    @ViewBuilder
    private func ndiSourceEditor(_ source: VideoSourceConfig) -> some View {
        let runtimeAvailable = NDISourceProvider.isNDIRuntimeAvailable

        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                HStack(spacing: 5) {
                    Circle()
                        .fill(runtimeAvailable ? Color.green : Color.orange)
                        .frame(width: 7, height: 7)
                    Text(runtimeAvailable ? "NDI® Runtime Available" : "NDI® Runtime Not Installed")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(runtimeAvailable ? Color.green : Color.orange)
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(
                    (runtimeAvailable ? Color.green : Color.orange).opacity(0.14),
                    in: Capsule()
                )

                Spacer()

                Button {
                    isScanningNDI = true
                    Task {
                        await engine.refreshDevicesAndScreens()
                        isScanningNDI = false
                    }
                } label: {
                    Label(isScanningNDI ? "Scanning…" : "Scan NDI", systemImage: "antenna.radiowaves.left.and.right")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(isScanningNDI)
            }

            if !runtimeAvailable {
                Text(NDISourceProvider.missingRuntimeStatus)
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            VStack(alignment: .leading, spacing: 4) {
                Text("NDI® Source Name")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.secondary)
                TextField(
                    "e.g. STUDIO-MAC (Camera 1)",
                    text: optionalStringBinding(for: source, keyPath: \.ndiSourceName)
                )
                .textFieldStyle(.roundedBorder)
                .controlSize(.small)
                .font(.system(size: 11, design: .monospaced))
            }

            HStack {
                if source.requiresConnectionConfirmation {
                    Text("Paused (imported source)")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.orange)
                }
                Spacer()
                Button {
                    if source.requiresConnectionConfirmation {
                        mutate(source) { $0.requiresConnectionConfirmation = false }
                        engine.approveImportedNetworkSources([source.id])
                    } else if let provider = engine.sourceManager.provider(for: source.id) {
                        provider.stop()
                        provider.start()
                    }
                } label: {
                    Label(
                        source.requiresConnectionConfirmation ? "Approve & Connect NDI" : "Reconnect NDI",
                        systemImage: source.requiresConnectionConfirmation ? "checkmark.shield" : "arrow.triangle.2.circlepath"
                    )
                }
                .buttonStyle(.bordered)
                .controlSize(.mini)
                .disabled(!runtimeAvailable)
            }

            Divider()

            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Label("Discovered NDI® Sources", systemImage: "antenna.radiowaves.left.and.right")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.secondary)
                    Spacer()
                    Text("\(engine.ndiSources.count)")
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(.tertiary)
                }

                if engine.ndiSources.isEmpty {
                    Text(runtimeAvailable
                         ? "No NDI® sources discovered on your network yet. Tap \"Scan NDI\" to search."
                         : "Install free NDI Tools for macOS, then tap \"Scan NDI\" to discover live network feeds.")
                        .font(.system(size: 10))
                        .foregroundStyle(.tertiary)
                        .fixedSize(horizontal: false, vertical: true)
                } else {
                    ForEach(engine.ndiSources) { ndi in
                        let isSelected = source.ndiSourceName == ndi.name
                        Button {
                            mutate(source) { updated in
                                updated.ndiSourceName = ndi.name
                                updated.name = ndi.name
                            }
                        } label: {
                            HStack(spacing: 6) {
                                Image(systemName: "antenna.radiowaves.left.and.right")
                                    .foregroundStyle(isSelected ? Color.accentColor : .secondary)
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(ndi.name)
                                        .font(.system(size: 11, weight: isSelected ? .semibold : .medium))
                                        .lineLimit(1)
                                    if !ndi.urlAddress.isEmpty {
                                        Text(ndi.urlAddress)
                                            .font(.system(size: 9, design: .monospaced))
                                            .foregroundStyle(.secondary)
                                            .lineLimit(1)
                                    }
                                }
                                Spacer()
                                Image(systemName: isSelected ? "checkmark.circle.fill" : "arrow.down.circle")
                                    .foregroundStyle(isSelected ? Color.accentColor : .secondary)
                            }
                            .padding(.horizontal, 8)
                            .padding(.vertical, 5)
                            .background(
                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    .fill(isSelected ? Color.accentColor.opacity(0.16) : Color.primary.opacity(0.05))
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    .stroke(isSelected ? Color.accentColor.opacity(0.55) : Color.clear, lineWidth: 1)
                            )
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
    }

    // MARK: - 8. Mobile Companion (Wi-Fi + Live QR Code)

    @ViewBuilder
    private func mobileCompanionEditor(_ source: VideoSourceConfig) -> some View {
        let _ = slideControlTick
        let companionURL = engine.sourceManager.mobileCompanionURL(for: source.id)
            ?? "http://\(MobileCompanionServer.resolveLocalIPv4Address()):\(source.mobilePort)"
        let httpFallbackURL = engine.sourceManager.mobileCompanionHTTPURL(for: source.id)
        let isHTTPS = companionURL.hasPrefix("https://")

        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Text("Server Port")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.secondary)
                Spacer()
                TextField(
                    "8765",
                    value: Binding(
                        get: { Int(source.mobilePort) },
                        set: { newVal in
                            let clamped = UInt16(max(1024, min(65534, newVal)))
                            mutate(source) { $0.mobilePort = clamped }
                        }
                    ),
                    format: .number.grouping(.never)
                )
                .textFieldStyle(.roundedBorder)
                .controlSize(.small)
                .frame(width: 78)
                .multilineTextAlignment(.trailing)
                .font(.system(size: 11, design: .monospaced))
            }

            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text(isHTTPS ? "Secure HTTPS Camera URL" : "Wi-Fi Camera URL")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.secondary)
                    if isHTTPS {
                        Text("TLS Ready")
                            .font(.system(size: 9, weight: .semibold))
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(Color.green.opacity(0.18), in: Capsule())
                            .foregroundStyle(.green)
                    }
                }

                HStack(spacing: 6) {
                    Text(companionURL)
                        .font(.system(size: 11, weight: .medium, design: .monospaced))
                        .textSelection(.enabled)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 5)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 6))

                    Button {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(companionURL, forType: .string)
                        copiedMobileURL = true
                        engine.notify("Copied Wi-Fi Camera URL")
                        DispatchQueue.main.asyncAfter(deadline: .now() + 1.8) {
                            copiedMobileURL = false
                        }
                    } label: {
                        Image(systemName: copiedMobileURL ? "checkmark" : "doc.on.doc")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .help("Copy URL to Clipboard")
                }

                if isHTTPS, let fallback = httpFallbackURL, fallback != companionURL {
                    Text("HTTP fallback: \(fallback)")
                        .font(.system(size: 9.5, design: .monospaced))
                        .foregroundStyle(.tertiary)
                        .textSelection(.enabled)
                }
            }

            // Live QR Code Renderer
            VStack(spacing: 8) {
                if let qrImage = MobileCompanionServer.generateQRCode(for: companionURL) {
                    Image(decorative: qrImage, scale: 1.0)
                        .interpolation(.none)
                        .resizable()
                        .scaledToFit()
                        .frame(width: 164, height: 164)
                        .padding(10)
                        .background(Color.white, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .stroke(Color.primary.opacity(0.12), lineWidth: 1)
                        )
                        .shadow(color: .black.opacity(0.15), radius: 6, y: 2)
                } else {
                    RoundedRectangle(cornerRadius: 10)
                        .fill(Color.primary.opacity(0.06))
                        .frame(width: 164, height: 164)
                        .overlay(
                            Text("QR Unavailable")
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                        )
                }

                Text(isHTTPS
                     ? "Scan with iPhone or Android on the same Wi-Fi. On first visit, tap Show Details / Advanced → Proceed to trust the local camera certificate."
                     : "Scan with your iPhone or Android camera on the same Wi-Fi network to stream directly into FocalBay.")
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 4)
        }
        .task(id: "\(source.id.uuidString)-\(source.mobilePort)") {
            // Poll briefly while self-signed HTTPS TLS listener binds asynchronously
            for _ in 0..<8 {
                try? await Task.sleep(nanoseconds: 350_000_000)
                if Task.isCancelled { break }
                slideControlTick &+= 1
                if engine.sourceManager.mobileCompanionURL(for: source.id)?.hasPrefix("https://") == true {
                    break
                }
            }
        }
    }

    // MARK: - 9. Web Page Editor

    @ViewBuilder
    private func webPageEditor(_ source: VideoSourceConfig) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Web Page URL")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.secondary)

                HStack(spacing: 6) {
                    TextField("https://example.com", text: optionalStringBinding(for: source, keyPath: \.webURL))
                        .textFieldStyle(.roundedBorder)
                        .controlSize(.small)
                        .font(.system(size: 11, design: .monospaced))

                    Button {
                        (engine.sourceManager.provider(for: source.id) as? WebPageSourceProvider)?.reload()
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .help("Reload Web Page")
                }
            }

            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text("Custom CSS Injection")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.secondary)
                    Spacer()
                    if let css = source.webCustomCSS, !css.isEmpty {
                        Button("Clear") {
                            mutate(source) { $0.webCustomCSS = nil }
                        }
                        .buttonStyle(.borderless)
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                    }
                }

                ZStack(alignment: .topLeading) {
                    TextEditor(text: optionalStringBinding(for: source, keyPath: \.webCustomCSS))
                        .font(.system(size: 11, design: .monospaced))
                        .scrollContentBackground(.hidden)
                        .padding(6)
                        .frame(minHeight: 88, maxHeight: 140)
                        .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 6))
                        .overlay(
                            RoundedRectangle(cornerRadius: 6)
                                .stroke(Color.primary.opacity(0.14), lineWidth: 1)
                        )

                    if (source.webCustomCSS ?? "").isEmpty {
                        Text("body { background: transparent !important; }")
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(.tertiary)
                            .padding(.horizontal, 11)
                            .padding(.vertical, 8)
                            .allowsHitTesting(false)
                    }
                }
            }
        }
    }

    // MARK: - 10. Solid Color / Gradient Editor

    @ViewBuilder
    private func solidColorEditor(_ source: VideoSourceConfig) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            // Live swatch preview
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(
                    source.useGradient
                        ? AnyShapeStyle(LinearGradient(
                            colors: [Color(rgba: source.primaryColor), Color(rgba: source.secondaryColor)],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        ))
                        : AnyShapeStyle(Color(rgba: source.primaryColor))
                )
                .frame(height: 44)
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .stroke(Color.primary.opacity(0.16), lineWidth: 1)
                )

            Toggle("Enable Linear Gradient", isOn: binding(for: source, keyPath: \.useGradient))
                .toggleStyle(.switch)
                .controlSize(.mini)
                .font(.system(size: 11))

            HStack {
                Text("Primary Color")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.secondary)
                Spacer()
                ColorPicker(
                    "",
                    selection: rgbaColorBinding(binding(for: source, keyPath: \.primaryColor)),
                    supportsOpacity: true
                )
                .labelsHidden()
            }

            if source.useGradient {
                HStack {
                    Text("Secondary Color")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.secondary)
                    Spacer()
                    ColorPicker(
                        "",
                        selection: rgbaColorBinding(binding(for: source, keyPath: \.secondaryColor)),
                        supportsOpacity: true
                    )
                    .labelsHidden()
                }
            }
        }
    }

    // MARK: - 11. Whiteboard Editor

    @ViewBuilder
    private func whiteboardEditor(_ source: VideoSourceConfig) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Whiteboard Background Style")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.secondary)
                Picker("Background Style", selection: binding(for: source, keyPath: \.whiteboardStyle)) {
                    ForEach(WhiteboardBackgroundStyle.allCases) { style in
                        Text(style.rawValue).tag(style)
                    }
                }
                .labelsHidden()
                .controlSize(.small)
            }

            Button {
                engine.drawTargetWhiteboard = true
                engine.selectedTab = .whiteboard
            } label: {
                Label("Open Whiteboard Drawing Tools", systemImage: "pencil.and.outline")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
        }
    }

    // MARK: - 12. Test Pattern Editor

    private var testPatternEditor: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "checkerboard.rectangle")
                .font(.system(size: 18))
                .foregroundStyle(Color.accentColor)
                .padding(.top, 2)
            VStack(alignment: .leading, spacing: 4) {
                Text("1080p SMPTE Broadcast Bars Active")
                    .font(.system(size: 12, weight: .semibold))
                Text("Generating full-resolution 1920×1080 SMPTE color bars with animated sweep reference for color calibration, latency tests, and stream verification.")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.accentColor.opacity(0.10), in: RoundedRectangle(cornerRadius: 8))
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .stroke(Color.accentColor.opacity(0.32), lineWidth: 1)
        )
    }

    // MARK: - Shared Helpers

    @ViewBuilder
    private func displayPicker(for source: VideoSourceConfig) -> some View {
        let displaySelection = Binding<UInt32>(
            get: { source.displayID ?? 0 },
            set: { newID in
                mutate(source) { updated in
                    updated.displayID = (newID == 0) ? nil : newID
                }
            }
        )

        VStack(alignment: .leading, spacing: 4) {
            Text("Target Display")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.secondary)
            Picker("Target Display", selection: displaySelection) {
                Text("Primary Display").tag(UInt32(0))
                ForEach(engine.displays) { display in
                    Text("\(display.name) (\(display.width)×\(display.height))")
                        .tag(display.displayID)
                }
                if let currentID = source.displayID,
                   currentID != 0,
                   !engine.displays.contains(where: { $0.displayID == currentID }) {
                    Text("Display #\(currentID)").tag(currentID)
                }
            }
            .labelsHidden()
            .controlSize(.small)
        }
    }

    private func compactSlider(
        title: String,
        value: Binding<Double>,
        range: ClosedRange<Double>,
        formatted: String
    ) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text(title)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                Spacer()
                Text(formatted)
                    .font(.system(size: 10, weight: .medium, design: .monospaced))
                    .monospacedDigit()
                    .foregroundStyle(.primary)
            }
            Slider(value: value, in: range)
                .controlSize(.small)
        }
    }

    private var cardBackground: some View {
        RoundedRectangle(cornerRadius: 10, style: .continuous)
            .fill(Color(nsColor: .controlBackgroundColor).opacity(0.65))
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .stroke(Color.primary.opacity(0.08), lineWidth: 1)
            )
    }

    private func mutate(_ source: VideoSourceConfig, _ edit: (inout VideoSourceConfig) -> Void) {
        var updated = engine.project.sources.first(where: { $0.id == source.id }) ?? source
        edit(&updated)
        engine.updateSource(updated)
    }

    private func binding<Value>(
        for source: VideoSourceConfig,
        keyPath: WritableKeyPath<VideoSourceConfig, Value>
    ) -> Binding<Value> {
        Binding<Value>(
            get: {
                (engine.project.sources.first(where: { $0.id == source.id }) ?? source)[keyPath: keyPath]
            },
            set: { newValue in
                mutate(source) { updated in
                    updated[keyPath: keyPath] = newValue
                }
            }
        )
    }

    private func optionalStringBinding(
        for source: VideoSourceConfig,
        keyPath: WritableKeyPath<VideoSourceConfig, String?>
    ) -> Binding<String> {
        Binding<String>(
            get: {
                (engine.project.sources.first(where: { $0.id == source.id }) ?? source)[keyPath: keyPath] ?? ""
            },
            set: { newValue in
                mutate(source) { updated in
                    updated[keyPath: keyPath] = newValue.isEmpty ? nil : newValue
                }
            }
        )
    }

    // MARK: - NSOpenPanel Helpers

    private static var allowedMediaTypes: [UTType] {
        var types: [UTType] = [
            .mpeg4Movie,
            .quickTimeMovie,
            .png,
            .jpeg,
            .heic,
            .gif,
            .pdf
        ]
        for ext in ["mkv", "pptx", "key", "odp"] {
            if let type = UTType(filenameExtension: ext) {
                types.append(type)
            }
        }
        return types
    }

    private func browseSingleMediaFile(for source: VideoSourceConfig) {
        let panel = NSOpenPanel()
        panel.title = "Select Video, Image, or Slide Deck"
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.allowedContentTypes = Self.allowedMediaTypes
        if panel.runModal() == .OK, let url = panel.url {
            mutate(source) { updated in
                updated.filePath = url.path
                if updated.name == VideoSourceKind.mediaFile.displayName || updated.name.isEmpty {
                    updated.name = url.deletingPathExtension().lastPathComponent
                }
            }
        }
    }

    private func browsePlaylistFiles(for source: VideoSourceConfig) {
        let panel = NSOpenPanel()
        panel.title = "Add Media Files to Playlist"
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.allowedContentTypes = Self.allowedMediaTypes
        if panel.runModal() == .OK, !panel.urls.isEmpty {
            engine.addPlaylistFiles(to: source.id, urls: panel.urls)
        }
    }
}

/// Isolated leaf view for live slide controls & video playback progress so ticking only
/// re-renders this tiny sub-view — and runs ZERO background timers on static images or paused decks.
private struct MediaFilePlaybackControlsView: View {
    let provider: MediaAndPlaylistProvider?
    let filePath: String?
    @Binding var loopMedia: Bool

    @State private var tick: Int = 0

    var body: some View {
        let _ = tick
        let isPlaying = provider?.isPlaying ?? false
        let slideCount = provider?.itemCount ?? 0
        let currentSlideIndex = provider?.currentIndex ?? 0
        let slideTitles = provider?.resolvedItemTitles ?? []
        let hasMultipleSlides = slideCount > 1

        VStack(alignment: .leading, spacing: 8) {
            if hasMultipleSlides, let provider {
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Label("Slide Controls", systemImage: "rectangle.on.rectangle.angled")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(Color.accentColor)
                        Spacer()
                        Text("Slide \(currentSlideIndex + 1) of \(slideCount)")
                            .font(.system(size: 10, weight: .semibold, design: .monospaced))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color.accentColor.opacity(0.16), in: Capsule())
                    }

                    HStack(spacing: 6) {
                        Button {
                            provider.previousItem()
                            bumpAfterAction()
                        } label: {
                            Label("Prev", systemImage: "chevron.left")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)

                        Button {
                            if isPlaying {
                                provider.pause()
                            } else {
                                provider.play()
                            }
                            bumpAfterAction()
                        } label: {
                            Label(isPlaying ? "Hold" : "Auto", systemImage: isPlaying ? "pause.fill" : "play.fill")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .tint(isPlaying ? .accentColor : nil)
                        .help(isPlaying ? "Stop Auto-Advance & Hold Current Slide" : "Auto-Advance Slides")

                        Button {
                            provider.nextItem()
                            bumpAfterAction()
                        } label: {
                            Label("Next", systemImage: "chevron.right")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                    }

                    if provider.isPresentationApproximation, let warn = provider.presentationWarningMessage {
                        HStack(alignment: .top, spacing: 6) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .font(.system(size: 10.5))
                                .foregroundStyle(.orange)
                                .padding(.top, 1)
                            Text(warn)
                                .font(.system(size: 10))
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .padding(7)
                        .background(Color.orange.opacity(0.10), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                    }

                    ScrollView(.horizontal, showsIndicators: false) {
                        LazyHStack(spacing: 6) {
                            ForEach(0..<min(slideCount, 60), id: \.self) { idx in
                                let active = (idx == currentSlideIndex)
                                AsyncSlideThumbnailTile(
                                    provider: provider,
                                    slideIndex: idx,
                                    isActive: active,
                                    helpText: slideTitles.indices.contains(idx) ? slideTitles[idx] : "Slide \(idx + 1)"
                                ) {
                                    provider.selectItem(at: idx)
                                    bumpAfterAction()
                                }
                            }
                            if slideCount > 60 {
                                Text("+\(slideCount - 60) more")
                                    .font(.system(size: 10))
                                    .foregroundStyle(.secondary)
                                    .padding(.horizontal, 6)
                            }
                        }
                    }
                }
                .padding(8)
                .background(Color.accentColor.opacity(0.06), in: RoundedRectangle(cornerRadius: 8))
                .overlay(
                    RoundedRectangle(cornerRadius: 8)
                        .stroke(Color.accentColor.opacity(0.22), lineWidth: 1)
                )
            } else {
                Toggle("Loop Playback", isOn: $loopMedia)
                    .toggleStyle(.switch)
                    .controlSize(.mini)
                    .font(.system(size: 11))

                HStack(spacing: 8) {
                    Button {
                        provider?.play()
                        bumpAfterAction()
                    } label: {
                        Label("Play", systemImage: "play.fill")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .tint(isPlaying ? .accentColor : nil)

                    Button {
                        provider?.pause()
                        bumpAfterAction()
                    } label: {
                        Label("Pause", systemImage: "pause.fill")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }

                if let provider, filePath != nil {
                    ProgressView(value: provider.currentProgress)
                        .progressViewStyle(.linear)
                        .controlSize(.small)
                }
            }
        }
        .task(id: "\(filePath ?? "")-\(isPlaying)") {
            // Brief extraction probe for newly loaded slide decks (.pptx / .key / .pdf)
            if let path = filePath, !path.isEmpty,
               (MediaAndPlaylistProvider.isPresentationPath(path) || path.lowercased().hasSuffix(".pdf")),
               slideCount <= 1 {
                for _ in 0..<6 {
                    try? await Task.sleep(nanoseconds: 450_000_000)
                    if Task.isCancelled { return }
                    tick &+= 1
                    if (provider?.itemCount ?? 0) > 1 { break }
                }
            }
            // Only run progress polling while actively playing (0 redraws for static images / paused decks!)
            guard isPlaying else { return }
            while !Task.isCancelled && (provider?.isPlaying == true) {
                try? await Task.sleep(nanoseconds: 500_000_000)
                if Task.isCancelled { break }
                tick &+= 1
            }
        }
    }

    private func bumpAfterAction() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) {
            tick &+= 1
        }
    }
}

/// Asynchronous, cached slide thumbnail tile so SwiftUI filmstrips never rasterize PDFs on `@MainActor` (`FIX-06`).
private struct AsyncSlideThumbnailTile: View {
    let provider: MediaAndPlaylistProvider
    let slideIndex: Int
    let isActive: Bool
    let helpText: String
    let onSelect: () -> Void

    @State private var thumbnail: CGImage?

    var body: some View {
        Button(action: onSelect) {
            VStack(spacing: 2) {
                if let thumb = thumbnail ?? provider.cachedSlideThumbnail(at: slideIndex, maxDimension: 120) {
                    Image(decorative: thumb, scale: 1.0)
                        .resizable()
                        .aspectRatio(contentMode: .fill)
                        .frame(width: 56, height: 32)
                        .clipped()
                        .cornerRadius(4)
                } else {
                    RoundedRectangle(cornerRadius: 4, style: .continuous)
                        .fill(Color.primary.opacity(0.08))
                        .frame(width: 56, height: 32)
                        .overlay(
                            Text("\(slideIndex + 1)")
                                .font(.system(size: 10, weight: .semibold, design: .monospaced))
                                .foregroundStyle(.secondary)
                        )
                }
                Text("\(slideIndex + 1)")
                    .font(.system(size: 9.5, weight: isActive ? .bold : .medium, design: .monospaced))
            }
            .padding(3)
            .background(
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .fill(isActive ? Color.accentColor : Color.primary.opacity(0.08))
            )
            .foregroundStyle(isActive ? Color.white : Color.primary)
        }
        .buttonStyle(.plain)
        .help(helpText)
        .task(id: "\(provider.sourceID.uuidString)-\(slideIndex)-\(provider.itemCount)") {
            if let cached = provider.cachedSlideThumbnail(at: slideIndex, maxDimension: 120) {
                thumbnail = cached
                return
            }
            let loaded = await provider.slideThumbnailAsync(at: slideIndex, maxDimension: 120)
            if !Task.isCancelled {
                thumbnail = loaded
            }
        }
    }
}
