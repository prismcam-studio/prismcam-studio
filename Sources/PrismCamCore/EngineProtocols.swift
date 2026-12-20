import Foundation
import CoreVideo
import CoreImage
import CoreMedia

// MARK: - Telemetry & Diagnostics

public struct StreamDestinationStatus: Equatable {
    public var destinationID: UUID
    public var isLive: Bool
    public var bitrateKbps: Double
    public var uptimeSeconds: Double
    public var lastError: String?

    public init(destinationID: UUID, isLive: Bool = false, bitrateKbps: Double = 0, uptimeSeconds: Double = 0, lastError: String? = nil) {
        self.destinationID = destinationID
        self.isLive = isLive
        self.bitrateKbps = bitrateKbps
        self.uptimeSeconds = uptimeSeconds
        self.lastError = lastError
    }
}

public struct AudioLevelMeter: Equatable {
    public var channelID: UUID
    public var peakDB: Float    // -60 ... 0
    public var rmsDB: Float     // -60 ... 0
    public var normalized: Float // 0 ... 1

    public init(channelID: UUID, peakDB: Float = -60, rmsDB: Float = -60, normalized: Float = 0) {
        self.channelID = channelID
        self.peakDB = peakDB
        self.rmsDB = rmsDB
        self.normalized = normalized
    }
}

public struct MotionEvent: Identifiable, Equatable {
    public var id: UUID
    public var timestamp: Date
    public var intensityPercent: Double
    public var snapshotPath: String?
    public var actionSummary: String

    public init(id: UUID = UUID(), timestamp: Date = Date(), intensityPercent: Double, snapshotPath: String? = nil, actionSummary: String) {
        self.id = id
        self.timestamp = timestamp
        self.intensityPercent = intensityPercent
        self.snapshotPath = snapshotPath
        self.actionSummary = actionSummary
    }
}

public struct StudioTelemetry: Equatable {
    public var actualFPS: Double
    public var targetFPS: Int
    public var renderTimeMs: Double
    public var outputWidth: Int
    public var outputHeight: Int
    public var cpuPercent: Double
    public var gpuName: String
    public var isRecording: Bool
    public var recordingDurationSeconds: Double
    public var recordingFileSizeBytes: Int64
    public var activeStreamCount: Int
    public var virtualCameraState: VirtualCameraState
    public var motionIntensityPercent: Double
    public var lanStreamURL: String?
    public var lanConnectedClientCount: Int
    public var lanLastError: String?
    public var mobileCompanionURL: String?
    public var ndiStatusText: String
    public var rtmpLiveAudioActive: Bool

    public init(
        actualFPS: Double = 0,
        targetFPS: Int = 30,
        renderTimeMs: Double = 0,
        outputWidth: Int = 1920,
        outputHeight: Int = 1080,
        cpuPercent: Double = 0,
        gpuName: String = "Apple Silicon GPU",
        isRecording: Bool = false,
        recordingDurationSeconds: Double = 0,
        recordingFileSizeBytes: Int64 = 0,
        activeStreamCount: Int = 0,
        virtualCameraState: VirtualCameraState = .bridgeReady,
        motionIntensityPercent: Double = 0,
        lanStreamURL: String? = nil,
        lanConnectedClientCount: Int = 0,
        lanLastError: String? = nil,
        mobileCompanionURL: String? = nil,
        ndiStatusText: String = "NDI Runtime Not Installed",
        rtmpLiveAudioActive: Bool = false
    ) {
        self.actualFPS = actualFPS
        self.targetFPS = targetFPS
        self.renderTimeMs = renderTimeMs
        self.outputWidth = outputWidth
        self.outputHeight = outputHeight
        self.cpuPercent = cpuPercent
        self.gpuName = gpuName
        self.isRecording = isRecording
        self.recordingDurationSeconds = recordingDurationSeconds
        self.recordingFileSizeBytes = recordingFileSizeBytes
        self.activeStreamCount = activeStreamCount
        self.virtualCameraState = virtualCameraState
        self.motionIntensityPercent = motionIntensityPercent
        self.lanStreamURL = lanStreamURL
        self.lanConnectedClientCount = lanConnectedClientCount
        self.lanLastError = lanLastError
        self.mobileCompanionURL = mobileCompanionURL
        self.ndiStatusText = ndiStatusText
        self.rtmpLiveAudioActive = rtmpLiveAudioActive
    }
}

public enum VirtualCameraState: String, Equatable {
    case inactive = "Inactive"
    case bridgeReady = "Frame Bridge Ready (Sign Extension to Activate)"
    case activating = "Activating Extension..."
    case active = "Virtual Camera Live"
    case needsApproval = "Approve in Login Items & Extensions → Camera Extensions"
    case error = "Extension Error"
}

// MARK: - Discovered Hardware & Screen Targets

public struct DiscoveredCameraDevice: Identifiable, Equatable, Hashable {
    public var id: String { uniqueID }
    public var uniqueID: String
    public var name: String
    public var manufacturer: String
    public var isExternal: Bool
    public var isVirtual: Bool

    public init(uniqueID: String, name: String, manufacturer: String = "", isExternal: Bool = false, isVirtual: Bool = false) {
        self.uniqueID = uniqueID
        self.name = name
        self.manufacturer = manufacturer
        self.isExternal = isExternal
        self.isVirtual = isVirtual
    }
}

public struct DiscoveredAudioDevice: Identifiable, Equatable, Hashable {
    public var id: String { uniqueID }
    public var uniqueID: String
    public var name: String

    public init(uniqueID: String, name: String) {
        self.uniqueID = uniqueID
        self.name = name
    }
}

public struct DiscoveredAudioOutputDevice: Identifiable, Equatable, Hashable {
    public var id: String { uid }
    public var uid: String
    public var name: String
    public var coreAudioDeviceID: UInt32
    public var isVirtual: Bool

    public init(uid: String, name: String, coreAudioDeviceID: UInt32, isVirtual: Bool = false) {
        self.uid = uid
        self.name = name
        self.coreAudioDeviceID = coreAudioDeviceID
        self.isVirtual = isVirtual
    }
}

public struct DiscoveredUVCDevice: Identifiable, Equatable, Hashable {
    public var id: UInt32 { locationID }
    public var name: String
    public var vendorID: UInt16
    public var productID: UInt16
    public var locationID: UInt32

    public init(name: String, vendorID: UInt16, productID: UInt16, locationID: UInt32) {
        self.name = name
        self.vendorID = vendorID
        self.productID = productID
        self.locationID = locationID
    }
}

public enum UVCControlID: String, Codable, CaseIterable, Identifiable {
    case brightness = "Brightness"
    case contrast = "Contrast"
    case saturation = "Saturation"
    case sharpness = "Sharpness"
    case gain = "Gain"
    case backlightCompensation = "Backlight Comp"
    case powerLineFrequency = "Anti-Flicker (50/60Hz)"
    case whiteBalanceTemp = "White Balance (K)"
    case exposureAbsolute = "Manual Exposure"
    case focusAbsolute = "Manual Focus"
    case zoomAbsolute = "Optical Zoom"
    case panAbsolute = "Hardware Pan"
    case tiltAbsolute = "Hardware Tilt"

    public var id: String { rawValue }
}

public struct UVCCapabilityRange: Equatable, Hashable {
    public var control: UVCControlID
    public var minValue: Int32
    public var maxValue: Int32
    public var defaultValue: Int32
    public var currentValue: Int32

    public init(control: UVCControlID, minValue: Int32, maxValue: Int32, defaultValue: Int32, currentValue: Int32) {
        self.control = control
        self.minValue = minValue
        self.maxValue = maxValue
        self.defaultValue = defaultValue
        self.currentValue = currentValue
    }
}

public struct DiscoveredNDISource: Identifiable, Equatable, Hashable {
    public var id: String { name }
    public var name: String
    public var urlAddress: String

    public init(name: String, urlAddress: String = "") {
        self.name = name
        self.urlAddress = urlAddress
    }
}

public struct DiscoveredDisplay: Identifiable, Equatable, Hashable {
    public var id: UInt32 { displayID }
    public var displayID: UInt32
    public var name: String
    public var width: Int
    public var height: Int

    public init(displayID: UInt32, name: String, width: Int, height: Int) {
        self.displayID = displayID
        self.name = name
        self.width = width
        self.height = height
    }
}

public struct DiscoveredWindow: Identifiable, Equatable, Hashable {
    public var id: UInt32 { windowID }
    public var windowID: UInt32
    public var title: String
    public var appName: String
    public var width: Int
    public var height: Int

    public init(windowID: UInt32, title: String, appName: String, width: Int, height: Int) {
        self.windowID = windowID
        self.title = title
        self.appName = appName
        self.width = width
        self.height = height
    }
}

// MARK: - Core Source & Pipeline Protocols

public protocol VideoFrameProvider: AnyObject {
    var sourceID: UUID { get }
    var config: VideoSourceConfig { get }
    var isRunning: Bool { get }
    var statusText: String { get }

    func start()
    func stop()
    func updateConfig(_ config: VideoSourceConfig)
    func latestImage() -> CIImage?
    func latestPixelBuffer() -> CVPixelBuffer?
    var latestFrameSequence: UInt64 { get }
}

public extension VideoFrameProvider {
    func latestPixelBuffer() -> CVPixelBuffer? { nil }
    var latestFrameSequence: UInt64 { 0 }
}

public struct TransitionState: Equatable {
    public var isActive: Bool
    public var kind: TransitionKind
    public var progress: Double // 0.0 ... 1.0
    public var fromPresetID: UUID?
    public var toPresetID: UUID?

    public init(
        isActive: Bool = false,
        kind: TransitionKind = .fade,
        progress: Double = 0,
        fromPresetID: UUID? = nil,
        toPresetID: UUID? = nil
    ) {
        self.isActive = isActive
        self.kind = kind
        self.progress = progress
        self.fromPresetID = fromPresetID
        self.toPresetID = toPresetID
    }
}

// MARK: - Shared Layout Helper

public enum LayoutTemplateEngine {
    public static func apply(template: LayoutTemplate, to layers: inout [SceneLayer]) {
        guard !layers.isEmpty else { return }
        switch template {
        case .singleFull:
            layers[0].isVisible = true
            layers[0].transform.rect = .full
            layers[0].transform.cornerRadius = 0
            layers[0].transform.borderWidth = 0
            layers[0].transform.dropShadow = false
            if layers.count > 1 {
                for idx in 1..<layers.count {
                    layers[idx].isVisible = false
                }
            }
        case .pipBottomRight:
            layers[0].isVisible = true
            layers[0].transform.rect = .full
            layers[0].transform.cornerRadius = 0
            layers[0].transform.borderWidth = 0
            layers[0].transform.dropShadow = false
            if layers.count > 1 {
                layers[1].isVisible = true
                layers[1].transform.rect = .pipBottomRight
                layers[1].transform.cornerRadius = 24
                layers[1].transform.borderWidth = 4
                layers[1].transform.dropShadow = true
            }
            if layers.count > 2 {
                for idx in 2..<layers.count {
                    layers[idx].isVisible = false
                }
            }
        case .pipTopRight:
            layers[0].isVisible = true
            layers[0].transform.rect = .full
            layers[0].transform.cornerRadius = 0
            layers[0].transform.borderWidth = 0
            layers[0].transform.dropShadow = false
            if layers.count > 1 {
                layers[1].isVisible = true
                layers[1].transform.rect = .pipTopRight
                layers[1].transform.cornerRadius = 24
                layers[1].transform.borderWidth = 4
                layers[1].transform.dropShadow = true
            }
            if layers.count > 2 {
                for idx in 2..<layers.count {
                    layers[idx].isVisible = false
                }
            }
        case .splitHorizontal:
            layers[0].isVisible = true
            layers[0].transform.rect = .splitLeft
            layers[0].transform.cornerRadius = 0
            layers[0].transform.borderWidth = 0
            layers[0].transform.dropShadow = false
            if layers.count > 1 {
                layers[1].isVisible = true
                layers[1].transform.rect = .splitRight
                layers[1].transform.cornerRadius = 0
                layers[1].transform.borderWidth = 0
                layers[1].transform.dropShadow = false
            }
            if layers.count > 2 {
                for idx in 2..<layers.count {
                    layers[idx].isVisible = false
                }
            }
        case .presenterBubble:
            layers[0].isVisible = true
            layers[0].transform.rect = .full
            layers[0].transform.cornerRadius = 0
            layers[0].transform.borderWidth = 0
            layers[0].transform.dropShadow = false
            if layers.count > 1 {
                layers[1].isVisible = true
                layers[1].transform.rect = NormalizedRect(x: 0.74, y: 0.62, width: 0.22, height: 0.34)
                layers[1].transform.cornerRadius = 180
                layers[1].transform.borderWidth = 5
                layers[1].transform.borderColor = .accent
                layers[1].transform.dropShadow = true
            }
            if layers.count > 2 {
                for idx in 2..<layers.count {
                    layers[idx].isVisible = false
                }
            }
        case .quadGrid:
            let rects: [NormalizedRect] = [
                NormalizedRect(x: 0.0, y: 0.0, width: 0.5, height: 0.5),
                NormalizedRect(x: 0.5, y: 0.0, width: 0.5, height: 0.5),
                NormalizedRect(x: 0.0, y: 0.5, width: 0.5, height: 0.5),
                NormalizedRect(x: 0.5, y: 0.5, width: 0.5, height: 0.5)
            ]
            for idx in 0..<min(layers.count, 4) {
                layers[idx].isVisible = true
                layers[idx].transform.rect = rects[idx]
                layers[idx].transform.cornerRadius = 0
                layers[idx].transform.borderWidth = 1
                layers[idx].transform.dropShadow = false
            }
            if layers.count > 4 {
                for idx in 4..<layers.count {
                    layers[idx].isVisible = false
                }
            }
        }
    }
}

// MARK: - Project Persistence Helper

public enum ProjectSerializer {
    public static func encode(_ project: StudioProject) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(project)
    }

    public static func decode(_ data: Data) throws -> StudioProject {
        let decoder = JSONDecoder()
        return try decoder.decode(StudioProject.self, from: data)
    }

    public static var defaultProjectURL: URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory() + "/Library/Application Support")
        let dir = appSupport.appendingPathComponent("PrismCamStudio", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("workspace.prismcam.json")
    }
}
