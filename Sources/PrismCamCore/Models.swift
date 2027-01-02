import Foundation
import CoreGraphics
import CoreVideo
import CoreImage

// MARK: - Basic Value Types

public struct RGBA: Codable, Equatable, Hashable {
    public var r: Double
    public var g: Double
    public var b: Double
    public var a: Double

    public init(r: Double, g: Double, b: Double, a: Double = 1.0) {
        self.r = r
        self.g = g
        self.b = b
        self.a = a
    }

    public static let white = RGBA(r: 1, g: 1, b: 1, a: 1)
    public static let black = RGBA(r: 0, g: 0, b: 0, a: 1)
    public static let clear = RGBA(r: 0, g: 0, b: 0, a: 0)
    public static let red = RGBA(r: 0.92, g: 0.24, b: 0.22, a: 1)
    public static let green = RGBA(r: 0.0, g: 0.85, b: 0.15, a: 1)
    public static let blue = RGBA(r: 0.15, g: 0.48, b: 0.96, a: 1)
    public static let accent = RGBA(r: 0.25, g: 0.56, b: 0.98, a: 1)
    public static let amber = RGBA(r: 0.98, g: 0.72, b: 0.14, a: 1)
    public static let darkSlate = RGBA(r: 0.08, g: 0.09, b: 0.12, a: 0.88)

    public var cgColor: CGColor {
        CGColor(red: r, green: g, blue: b, alpha: a)
    }

    public var ciColor: CIColor {
        CIColor(red: r, green: g, blue: b, alpha: a)
    }
}

public struct NormalizedRect: Codable, Equatable, Hashable {
    public var x: Double      // 0...1 from left
    public var y: Double      // 0...1 from top (UI coordinates)
    public var width: Double  // 0...1
    public var height: Double // 0...1

    public init(x: Double = 0, y: Double = 0, width: Double = 1, height: Double = 1) {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }

    public static let full = NormalizedRect(x: 0, y: 0, width: 1, height: 1)
    public static let pipBottomRight = NormalizedRect(x: 0.68, y: 0.66, width: 0.29, height: 0.29)
    public static let pipBottomLeft = NormalizedRect(x: 0.03, y: 0.66, width: 0.29, height: 0.29)
    public static let pipTopRight = NormalizedRect(x: 0.68, y: 0.05, width: 0.29, height: 0.29)
    public static let pipTopLeft = NormalizedRect(x: 0.03, y: 0.05, width: 0.29, height: 0.29)
    public static let splitLeft = NormalizedRect(x: 0, y: 0, width: 0.5, height: 1.0)
    public static let splitRight = NormalizedRect(x: 0.5, y: 0, width: 0.5, height: 1.0)

    /// Convert UI normalized rect (origin top-left) to CoreImage pixel rect (origin bottom-left).
    public func toCoreImageRect(canvasSize: CGSize) -> CGRect {
        let pxW = width * canvasSize.width
        let pxH = height * canvasSize.height
        let pxX = x * canvasSize.width
        let pxY = (1.0 - y - height) * canvasSize.height
        return CGRect(x: pxX, y: pxY, width: pxW, height: pxH)
    }
}

public struct NormalizedPoint: Codable, Equatable, Hashable {
    public var x: Double // 0...1 left to right
    public var y: Double // 0...1 top to bottom

    public init(x: Double, y: Double) {
        self.x = x
        self.y = y
    }
}

public struct EdgeInsetsNormalized: Codable, Equatable, Hashable {
    public var top: Double
    public var left: Double
    public var bottom: Double
    public var right: Double

    public init(top: Double = 0, left: Double = 0, bottom: Double = 0, right: Double = 0) {
        self.top = top
        self.left = left
        self.bottom = bottom
        self.right = right
    }

    public static let zero = EdgeInsetsNormalized()
}

// MARK: - Output Resolution & Quality

public enum OutputResolution: String, Codable, CaseIterable, Identifiable {
    case hd720 = "1280x720"
    case fullHD1080 = "1920x1080"
    case qhd1440 = "2560x1440"
    case uhd4K = "3840x2160"

    public var id: String { rawValue }

    public var size: CGSize {
        switch self {
        case .hd720: return CGSize(width: 1280, height: 720)
        case .fullHD1080: return CGSize(width: 1920, height: 1080)
        case .qhd1440: return CGSize(width: 2560, height: 1440)
        case .uhd4K: return CGSize(width: 3840, height: 2160)
        }
    }

    public var label: String {
        switch self {
        case .hd720: return "720p HD"
        case .fullHD1080: return "1080p Full HD"
        case .qhd1440: return "1440p QHD"
        case .uhd4K: return "4K UHD"
        }
    }

    public var width: Int { Int(size.width) }
    public var height: Int { Int(size.height) }
}

public enum FrameRateOption: Int, Codable, CaseIterable, Identifiable {
    case fps24 = 24
    case fps30 = 30
    case fps60 = 60

    public var id: Int { rawValue }
    public var label: String { "\(rawValue) fps" }
}

// MARK: - Video Source Types & Configurations

public enum VideoSourceKind: String, Codable, CaseIterable, Identifiable {
    case webcam
    case screenDisplay
    case appWindow
    case screenRegion
    case mediaFile
    case mediaPlaylist
    case ipCamera
    case mobileCompanion
    case webPage
    case whiteboard
    case lanStream
    case ndiSource
    case solidColor
    case testPattern

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .webcam: return "Webcam / Camera"
        case .screenDisplay: return "Desktop Display"
        case .appWindow: return "Application Window"
        case .screenRegion: return "Custom Screen Region"
        case .mediaFile: return "Video / Image File"
        case .mediaPlaylist: return "Media Playlist"
        case .ipCamera: return "IP Camera (RTSP / MJPEG)"
        case .mobileCompanion: return "Mobile Camera (Wi-Fi)"
        case .webPage: return "Web Page / URL"
        case .whiteboard: return "Interactive Whiteboard"
        case .lanStream: return "LAN Network Feed"
        case .ndiSource: return "NDI® Network Source"
        case .solidColor: return "Solid Color / Gradient"
        case .testPattern: return "Studio Test Pattern"
        }
    }

    public var systemImage: String {
        switch self {
        case .webcam: return "web.camera"
        case .screenDisplay: return "display"
        case .appWindow: return "macwindow"
        case .screenRegion: return "crop"
        case .mediaFile: return "film"
        case .mediaPlaylist: return "list.and.film"
        case .ipCamera: return "video.badge.waveform"
        case .mobileCompanion: return "iphone.radiowaves.left.and.right"
        case .webPage: return "globe"
        case .whiteboard: return "scribble.variable"
        case .lanStream: return "network"
        case .ndiSource: return "antenna.radiowaves.left.and.right"
        case .solidColor: return "paintpalette"
        case .testPattern: return "checkerboard.rectangle"
        }
    }
}

public struct PlaylistItem: Codable, Identifiable, Equatable {
    public var id: UUID
    public var title: String
    public var filePath: String
    public var isImage: Bool
    public var durationSeconds: Double // used for images/slides

    public init(id: UUID = UUID(), title: String, filePath: String, isImage: Bool = false, durationSeconds: Double = 6.0) {
        self.id = id
        self.title = title
        self.filePath = filePath
        self.isImage = isImage
        self.durationSeconds = durationSeconds
    }
}

public enum PlaylistLoopMode: String, Codable, CaseIterable, Identifiable {
    case off = "Off"
    case loopAll = "Loop All"
    case loopOne = "Loop Current"
    public var id: String { rawValue }
}

public struct PlaylistConfig: Codable, Equatable {
    public var items: [PlaylistItem]
    public var currentIndex: Int
    public var loopMode: PlaylistLoopMode
    public var shuffle: Bool
    public var isPlaying: Bool
    public var transitionDuration: Double

    public init(
        items: [PlaylistItem] = [],
        currentIndex: Int = 0,
        loopMode: PlaylistLoopMode = .loopAll,
        shuffle: Bool = false,
        isPlaying: Bool = true,
        transitionDuration: Double = 0.5
    ) {
        self.items = items
        self.currentIndex = currentIndex
        self.loopMode = loopMode
        self.shuffle = shuffle
        self.isPlaying = isPlaying
        self.transitionDuration = transitionDuration
    }
}

public struct CameraHardwareSettings: Codable, Equatable {
    public var autoExposure: Bool
    public var exposureBias: Double       // -2.0...2.0
    public var autoWhiteBalance: Bool
    public var whiteBalanceKelvin: Double // 2800...7500
    public var autoFocus: Bool
    public var focusPosition: Double      // 0...1
    public var lowLightBoost: Bool

    public init(
        autoExposure: Bool = true,
        exposureBias: Double = 0,
        autoWhiteBalance: Bool = true,
        whiteBalanceKelvin: Double = 5200,
        autoFocus: Bool = true,
        focusPosition: Double = 0.5,
        lowLightBoost: Bool = false
    ) {
        self.autoExposure = autoExposure
        self.exposureBias = exposureBias
        self.autoWhiteBalance = autoWhiteBalance
        self.whiteBalanceKelvin = whiteBalanceKelvin
        self.autoFocus = autoFocus
        self.focusPosition = focusPosition
        self.lowLightBoost = lowLightBoost
    }
}

public struct VideoSourceConfig: Codable, Identifiable, Equatable {
    public var id: UUID
    public var name: String
    public var kind: VideoSourceKind

    // Webcam
    public var deviceUniqueID: String?
    public var cameraHardware: CameraHardwareSettings

    // Screen / Window / Region
    public var displayID: UInt32?
    public var windowID: UInt32?
    public var windowTitle: String?
    public var windowOwnerBundleID: String?
    public var windowOwnerAppName: String?
    public var showCursor: Bool
    public var excludeOwnWindows: Bool
    public var captureSystemAudio: Bool
    public var playAudioAcrossScenes: Bool
    public var screenCropRect: NormalizedRect
    /// Automatically scales oversized desktop/window/region captures (4K/5K/ultrawide) cleanly to fit 1920×1080.
    public var autoFit1080p: Bool

    // Security / Untrusted Import Gate
    /// Persisted safety pause for network sources imported from external project files until user approves connecting.
    public var requiresConnectionConfirmation: Bool

    // Media File & Playlist
    public var filePath: String?
    public var loopMedia: Bool
    /// When true, media files keep advancing their timeline offstage (hover, Studio Preview, warm grace).
    /// Defaults to false so preloaded clips hold cleanly at their cue point until cut live to Program (`OPT-01`).
    public var continuePlayingOffstage: Bool
    public var playlist: PlaylistConfig

    // IP Camera / RTSP / MJPEG / LAN / NDI Stream
    public var streamURL: String?
    public var streamUsername: String?
    public var streamPassword: String?
    public var ndiSourceName: String?

    // Mobile Companion
    public var mobilePort: UInt16

    // Web Page
    public var webURL: String?
    public var webCustomCSS: String?

    // Solid / Gradient
    public var primaryColor: RGBA
    public var secondaryColor: RGBA
    public var useGradient: Bool

    // Whiteboard
    public var whiteboardStyle: WhiteboardBackgroundStyle

    public init(
        id: UUID = UUID(),
        name: String,
        kind: VideoSourceKind,
        deviceUniqueID: String? = nil,
        cameraHardware: CameraHardwareSettings = CameraHardwareSettings(),
        displayID: UInt32? = nil,
        windowID: UInt32? = nil,
        windowTitle: String? = nil,
        windowOwnerBundleID: String? = nil,
        windowOwnerAppName: String? = nil,
        showCursor: Bool = true,
        excludeOwnWindows: Bool = true,
        captureSystemAudio: Bool = false,
        playAudioAcrossScenes: Bool = false,
        screenCropRect: NormalizedRect = .full,
        autoFit1080p: Bool = true,
        requiresConnectionConfirmation: Bool = false,
        filePath: String? = nil,
        loopMedia: Bool = true,
        continuePlayingOffstage: Bool = false,
        playlist: PlaylistConfig = PlaylistConfig(),
        streamURL: String? = nil,
        streamUsername: String? = nil,
        streamPassword: String? = nil,
        ndiSourceName: String? = nil,
        mobilePort: UInt16 = 8765,
        webURL: String? = "https://example.com",
        webCustomCSS: String? = nil,
        primaryColor: RGBA = RGBA(r: 0.12, g: 0.15, b: 0.24, a: 1),
        secondaryColor: RGBA = RGBA(r: 0.05, g: 0.07, b: 0.12, a: 1),
        useGradient: Bool = true,
        whiteboardStyle: WhiteboardBackgroundStyle = .cleanWhite
    ) {
        self.id = id
        self.name = name
        self.kind = kind
        self.deviceUniqueID = deviceUniqueID
        self.cameraHardware = cameraHardware
        self.displayID = displayID
        self.windowID = windowID
        self.windowTitle = windowTitle
        self.windowOwnerBundleID = windowOwnerBundleID
        self.windowOwnerAppName = windowOwnerAppName
        self.showCursor = showCursor
        self.excludeOwnWindows = excludeOwnWindows
        self.captureSystemAudio = captureSystemAudio
        self.playAudioAcrossScenes = playAudioAcrossScenes
        self.screenCropRect = screenCropRect
        self.autoFit1080p = autoFit1080p
        self.requiresConnectionConfirmation = requiresConnectionConfirmation
        self.filePath = filePath
        self.loopMedia = loopMedia
        self.continuePlayingOffstage = continuePlayingOffstage
        self.playlist = playlist
        self.streamURL = streamURL
        self.streamUsername = streamUsername
        self.streamPassword = streamPassword
        self.ndiSourceName = ndiSourceName
        self.mobilePort = mobilePort
        self.webURL = webURL
        self.webCustomCSS = webCustomCSS
        self.primaryColor = primaryColor
        self.secondaryColor = secondaryColor
        self.useGradient = useGradient
        self.whiteboardStyle = whiteboardStyle
    }

    private enum CodingKeys: String, CodingKey {
        case id, name, kind, deviceUniqueID, cameraHardware
        case displayID, windowID, windowTitle, windowOwnerBundleID, windowOwnerAppName
        case showCursor, excludeOwnWindows, captureSystemAudio, playAudioAcrossScenes, screenCropRect, autoFit1080p
        case requiresConnectionConfirmation
        case filePath, loopMedia, continuePlayingOffstage, playlist
        case streamURL, streamUsername, streamPassword, ndiSourceName
        case mobilePort, webURL, webCustomCSS
        case primaryColor, secondaryColor, useGradient, whiteboardStyle
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        name = try c.decode(String.self, forKey: .name)
        kind = try c.decode(VideoSourceKind.self, forKey: .kind)
        deviceUniqueID = try c.decodeIfPresent(String.self, forKey: .deviceUniqueID)
        cameraHardware = try c.decodeIfPresent(CameraHardwareSettings.self, forKey: .cameraHardware) ?? CameraHardwareSettings()
        displayID = try c.decodeIfPresent(UInt32.self, forKey: .displayID)
        windowID = try c.decodeIfPresent(UInt32.self, forKey: .windowID)
        windowTitle = try c.decodeIfPresent(String.self, forKey: .windowTitle)
        windowOwnerBundleID = try c.decodeIfPresent(String.self, forKey: .windowOwnerBundleID)
        windowOwnerAppName = try c.decodeIfPresent(String.self, forKey: .windowOwnerAppName)
        showCursor = try c.decodeIfPresent(Bool.self, forKey: .showCursor) ?? true
        excludeOwnWindows = try c.decodeIfPresent(Bool.self, forKey: .excludeOwnWindows) ?? true
        captureSystemAudio = try c.decodeIfPresent(Bool.self, forKey: .captureSystemAudio) ?? false
        playAudioAcrossScenes = try c.decodeIfPresent(Bool.self, forKey: .playAudioAcrossScenes) ?? false
        screenCropRect = try c.decodeIfPresent(NormalizedRect.self, forKey: .screenCropRect) ?? .full
        autoFit1080p = try c.decodeIfPresent(Bool.self, forKey: .autoFit1080p) ?? false
        requiresConnectionConfirmation = try c.decodeIfPresent(Bool.self, forKey: .requiresConnectionConfirmation) ?? false
        filePath = try c.decodeIfPresent(String.self, forKey: .filePath)
        loopMedia = try c.decodeIfPresent(Bool.self, forKey: .loopMedia) ?? true
        continuePlayingOffstage = try c.decodeIfPresent(Bool.self, forKey: .continuePlayingOffstage) ?? false
        playlist = try c.decodeIfPresent(PlaylistConfig.self, forKey: .playlist) ?? PlaylistConfig()
        streamURL = try c.decodeIfPresent(String.self, forKey: .streamURL)
        streamUsername = try c.decodeIfPresent(String.self, forKey: .streamUsername)
        streamPassword = try c.decodeIfPresent(String.self, forKey: .streamPassword)
        ndiSourceName = try c.decodeIfPresent(String.self, forKey: .ndiSourceName)
        mobilePort = try c.decodeIfPresent(UInt16.self, forKey: .mobilePort) ?? 8765
        webURL = try c.decodeIfPresent(String.self, forKey: .webURL)
        webCustomCSS = try c.decodeIfPresent(String.self, forKey: .webCustomCSS)
        primaryColor = try c.decodeIfPresent(RGBA.self, forKey: .primaryColor) ?? RGBA(r: 0.12, g: 0.15, b: 0.24, a: 1)
        secondaryColor = try c.decodeIfPresent(RGBA.self, forKey: .secondaryColor) ?? RGBA(r: 0.05, g: 0.07, b: 0.12, a: 1)
        useGradient = try c.decodeIfPresent(Bool.self, forKey: .useGradient) ?? true
        whiteboardStyle = try c.decodeIfPresent(WhiteboardBackgroundStyle.self, forKey: .whiteboardStyle) ?? .cleanWhite
    }
}

// MARK: - Layer Transform, Color, Effects, Virtual BG, Chroma Key, Face AR

public enum ContentScaleMode: String, Codable, CaseIterable, Identifiable {
    case aspectFill = "Fill"
    case aspectFit = "Fit"
    case stretch = "Stretch"
    public var id: String { rawValue }
}

public struct LayerTransform: Codable, Equatable {
    public var rect: NormalizedRect
    public var zoom: Double           // 1.0 ... 8.0
    public var panX: Double           // -1.0 ... 1.0
    public var panY: Double           // -1.0 ... 1.0
    public var rotationDegrees: Double // -180 ... 180
    public var flipHorizontal: Bool
    public var flipVertical: Bool
    public var crop: EdgeInsetsNormalized
    public var opacity: Double        // 0 ... 1
    public var cornerRadius: Double   // 0 ... 200 px
    public var borderWidth: Double    // 0 ... 24 px
    public var borderColor: RGBA
    public var dropShadow: Bool
    public var scaleMode: ContentScaleMode

    public init(
        rect: NormalizedRect = .full,
        zoom: Double = 1.0,
        panX: Double = 0,
        panY: Double = 0,
        rotationDegrees: Double = 0,
        flipHorizontal: Bool = false,
        flipVertical: Bool = false,
        crop: EdgeInsetsNormalized = .zero,
        opacity: Double = 1.0,
        cornerRadius: Double = 0,
        borderWidth: Double = 0,
        borderColor: RGBA = .white,
        dropShadow: Bool = false,
        scaleMode: ContentScaleMode = .aspectFill
    ) {
        self.rect = rect
        self.zoom = zoom
        self.panX = panX
        self.panY = panY
        self.rotationDegrees = rotationDegrees
        self.flipHorizontal = flipHorizontal
        self.flipVertical = flipVertical
        self.crop = crop
        self.opacity = opacity
        self.cornerRadius = cornerRadius
        self.borderWidth = borderWidth
        self.borderColor = borderColor
        self.dropShadow = dropShadow
        self.scaleMode = scaleMode
    }
}

public enum VideoFilterPreset: String, Codable, CaseIterable, Identifiable {
    case none = "Original"
    case studioClean = "Studio Clean"
    case warmCinema = "Warm Cinema"
    case tealOrange = "Teal & Orange"
    case noirBW = "Noir B&W"
    case vintageFilm = "Vintage Film"
    case crispDaylight = "Crisp Daylight"
    case cyberpunk = "Cyberpunk Neon"
    case softGlow = "Soft Broadcast Glow"
    case comicSketch = "Comic / Sketch"
    case pixelate = "Retro Pixelate"

    public var id: String { rawValue }
}

public struct ColorAdjustment: Codable, Equatable {
    public var brightness: Double   // -0.5 ... 0.5
    public var contrast: Double     // 0.2 ... 2.5 (1.0 default)
    public var saturation: Double   // 0.0 ... 2.5 (1.0 default)
    public var gamma: Double        // 0.3 ... 2.5 (1.0 default)
    public var exposure: Double     // -2.0 ... 2.0 (0 default)
    public var temperature: Double  // -1.0 ... 1.0 (0 default)
    public var tint: Double         // -1.0 ... 1.0 (0 default)
    public var sharpness: Double    // 0.0 ... 2.0 (0 default)
    public var vignette: Double     // 0.0 ... 2.0 (0 default)
    public var filterPreset: VideoFilterPreset
    public var customLUTPath: String?
    public var customLUTIntensity: Double // 0.0 ... 1.0 (1.0 default)

    enum CodingKeys: String, CodingKey {
        case brightness, contrast, saturation, gamma, exposure
        case temperature, tint, sharpness, vignette, filterPreset
        case customLUTPath, customLUTIntensity
    }

    public init(
        brightness: Double = 0,
        contrast: Double = 1.0,
        saturation: Double = 1.0,
        gamma: Double = 1.0,
        exposure: Double = 0,
        temperature: Double = 0,
        tint: Double = 0,
        sharpness: Double = 0,
        vignette: Double = 0,
        filterPreset: VideoFilterPreset = .none,
        customLUTPath: String? = nil,
        customLUTIntensity: Double = 1.0
    ) {
        self.brightness = brightness
        self.contrast = contrast
        self.saturation = saturation
        self.gamma = gamma
        self.exposure = exposure
        self.temperature = temperature
        self.tint = tint
        self.sharpness = sharpness
        self.vignette = vignette
        self.filterPreset = filterPreset
        self.customLUTPath = customLUTPath
        self.customLUTIntensity = min(max(customLUTIntensity, 0.0), 1.0)
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        brightness = try c.decodeIfPresent(Double.self, forKey: .brightness) ?? 0
        contrast = try c.decodeIfPresent(Double.self, forKey: .contrast) ?? 1.0
        saturation = try c.decodeIfPresent(Double.self, forKey: .saturation) ?? 1.0
        gamma = try c.decodeIfPresent(Double.self, forKey: .gamma) ?? 1.0
        exposure = try c.decodeIfPresent(Double.self, forKey: .exposure) ?? 0
        temperature = try c.decodeIfPresent(Double.self, forKey: .temperature) ?? 0
        tint = try c.decodeIfPresent(Double.self, forKey: .tint) ?? 0
        sharpness = try c.decodeIfPresent(Double.self, forKey: .sharpness) ?? 0
        vignette = try c.decodeIfPresent(Double.self, forKey: .vignette) ?? 0
        filterPreset = try c.decodeIfPresent(VideoFilterPreset.self, forKey: .filterPreset) ?? .none
        customLUTPath = try c.decodeIfPresent(String.self, forKey: .customLUTPath)
        let decodedIntensity = try c.decodeIfPresent(Double.self, forKey: .customLUTIntensity) ?? 1.0
        customLUTIntensity = min(max(decodedIntensity, 0.0), 1.0)
    }

    public var hasCustomLUT: Bool {
        guard let path = customLUTPath?.trimmingCharacters(in: .whitespacesAndNewlines), !path.isEmpty else {
            return false
        }
        return customLUTIntensity > 0.001
    }

    public var isIdentity: Bool {
        brightness == 0 && contrast == 1.0 && saturation == 1.0 &&
        gamma == 1.0 && exposure == 0 && temperature == 0 &&
        tint == 0 && sharpness == 0 && vignette == 0 && filterPreset == .none &&
        !hasCustomLUT
    }
}

public enum VirtualBackgroundMode: String, Codable, CaseIterable, Identifiable {
    case off = "Off"
    case blur = "Blur"
    case remove = "Transparent Cutout"
    case solidColor = "Color Backdrop"
    case builtInStudio = "Studio Backdrop"
    case customImage = "Custom Image"
    case customVideo = "Custom Video Loop"
    public var id: String { rawValue }
}

public enum BuiltInBackdropStyle: String, Codable, CaseIterable, Identifiable {
    case modernOffice = "Modern Office"
    case warmBokeh = "Warm Studio Bokeh"
    case darkGradient = "Executive Dark"
    case neonGrid = "Creator Neon"
    case softSky = "Minimal Daylight"
    public var id: String { rawValue }
}

public enum SegmentationQuality: String, Codable, CaseIterable, Identifiable {
    case fast = "Fast (60fps)"
    case balanced = "Balanced (Neural Engine)"
    case accurate = "Accurate (Studio)"
    public var id: String { rawValue }
}

public struct VirtualBackgroundConfig: Codable, Equatable {
    public var mode: VirtualBackgroundMode
    public var quality: SegmentationQuality
    public var blurRadius: Double          // 2 ... 40
    public var edgeFeather: Double         // 0 ... 8
    public var temporalSmoothing: Double   // 0 ... 0.85
    public var replacementColor: RGBA
    public var builtInBackdrop: BuiltInBackdropStyle
    public var customImagePath: String?
    public var customVideoPath: String?

    public init(
        mode: VirtualBackgroundMode = .off,
        quality: SegmentationQuality = .balanced,
        blurRadius: Double = 16.0,
        edgeFeather: Double = 1.5,
        temporalSmoothing: Double = 0.35,
        replacementColor: RGBA = RGBA(r: 0.08, g: 0.11, b: 0.18, a: 1),
        builtInBackdrop: BuiltInBackdropStyle = .darkGradient,
        customImagePath: String? = nil,
        customVideoPath: String? = nil
    ) {
        self.mode = mode
        self.quality = quality
        self.blurRadius = blurRadius
        self.edgeFeather = edgeFeather
        self.temporalSmoothing = temporalSmoothing
        self.replacementColor = replacementColor
        self.builtInBackdrop = builtInBackdrop
        self.customImagePath = customImagePath
        self.customVideoPath = customVideoPath
    }
}

public struct ChromaKeyConfig: Codable, Equatable {
    public var enabled: Bool
    public var keyColor: RGBA
    public var similarity: Double       // 0.01 ... 0.8
    public var smoothness: Double       // 0.01 ... 0.5
    public var spillSuppression: Double // 0.0 ... 1.0
    public var edgeChoke: Double        // 0.0 ... 4.0

    public init(
        enabled: Bool = false,
        keyColor: RGBA = RGBA(r: 0.0, g: 0.82, b: 0.18, a: 1.0),
        similarity: Double = 0.32,
        smoothness: Double = 0.12,
        spillSuppression: Double = 0.65,
        edgeChoke: Double = 0.5
    ) {
        self.enabled = enabled
        self.keyColor = keyColor
        self.similarity = similarity
        self.smoothness = smoothness
        self.spillSuppression = spillSuppression
        self.edgeChoke = edgeChoke
    }
}

public enum FaceEffectKind: String, Codable, CaseIterable, Identifiable {
    case none = "None"
    case studioGlasses = "Studio Glasses"
    case sunglasses = "Dark Shades"
    case broadcastHalo = "Spotlight Halo"
    case privacyBlur = "Privacy Face Blur"
    case pixelFace = "Privacy Pixelate"
    case neonVisor = "Cyber Visor"
    case studioBeauty = "Studio Skin Smooth"
    case customSticker = "Custom PNG Sticker"
    public var id: String { rawValue }
}

public struct FaceTrackingConfig: Codable, Equatable {
    public var autoFraming: Bool
    public var autoFramingStrength: Double // 0.2 ... 1.0
    public var autoFramingZoom: Double     // 1.1 ... 2.5
    public var faceEffect: FaceEffectKind
    public var beautyStrength: Double      // 0.0 ... 1.0
    public var customStickerPath: String?

    public init(
        autoFraming: Bool = false,
        autoFramingStrength: Double = 0.5,
        autoFramingZoom: Double = 1.45,
        faceEffect: FaceEffectKind = .none,
        beautyStrength: Double = 0.45,
        customStickerPath: String? = nil
    ) {
        self.autoFraming = autoFraming
        self.autoFramingStrength = autoFramingStrength
        self.autoFramingZoom = autoFramingZoom
        self.faceEffect = faceEffect
        self.beautyStrength = beautyStrength
        self.customStickerPath = customStickerPath
    }
}

public struct SceneLayer: Codable, Identifiable, Equatable {
    public var id: UUID
    public var name: String
    public var sourceID: UUID
    public var isVisible: Bool
    public var isLocked: Bool
    public var isGlobal: Bool
    public var transform: LayerTransform
    public var color: ColorAdjustment
    public var virtualBackground: VirtualBackgroundConfig
    public var chromaKey: ChromaKeyConfig
    public var faceTracking: FaceTrackingConfig

    public init(
        id: UUID = UUID(),
        name: String,
        sourceID: UUID,
        isVisible: Bool = true,
        isLocked: Bool = false,
        isGlobal: Bool = false,
        transform: LayerTransform = LayerTransform(),
        color: ColorAdjustment = ColorAdjustment(),
        virtualBackground: VirtualBackgroundConfig = VirtualBackgroundConfig(),
        chromaKey: ChromaKeyConfig = ChromaKeyConfig(),
        faceTracking: FaceTrackingConfig = FaceTrackingConfig()
    ) {
        self.id = id
        self.name = name
        self.sourceID = sourceID
        self.isVisible = isVisible
        self.isLocked = isLocked
        self.isGlobal = isGlobal
        self.transform = transform
        self.color = color
        self.virtualBackground = virtualBackground
        self.chromaKey = chromaKey
        self.faceTracking = faceTracking
    }
}

// MARK: - Overlays: Lower Thirds, Text, Ticker, Clock/Timer, Watermark, Drawing

public enum LowerThirdStyle: String, Codable, CaseIterable, Identifiable {
    case newsBar = "Broadcast News Bar"
    case minimalGlass = "Minimal Frosted Glass"
    case accentPill = "Creator Pill"
    case splitReveal = "Split Accent"
    case corporateClean = "Executive Clean"
    case neonEdge = "Neon Stream"
    public var id: String { rawValue }
}

public struct LowerThirdConfig: Codable, Equatable {
    public var enabled: Bool
    public var title: String
    public var subtitle: String
    public var style: LowerThirdStyle
    public var accentColor: RGBA
    public var backgroundColor: RGBA
    public var textColor: RGBA
    public var positionX: Double // 0...1
    public var positionY: Double // 0...1
    public var scale: Double     // 0.5...2.0

    public init(
        enabled: Bool = false,
        title: String = "Alex Rivera",
        subtitle: String = "Live on FocalBay",
        style: LowerThirdStyle = .minimalGlass,
        accentColor: RGBA = .accent,
        backgroundColor: RGBA = .darkSlate,
        textColor: RGBA = .white,
        positionX: Double = 0.04,
        positionY: Double = 0.82,
        scale: Double = 1.0
    ) {
        self.enabled = enabled
        self.title = title
        self.subtitle = subtitle
        self.style = style
        self.accentColor = accentColor
        self.backgroundColor = backgroundColor
        self.textColor = textColor
        self.positionX = positionX
        self.positionY = positionY
        self.scale = scale
    }
}

public struct TextOverlayItem: Codable, Identifiable, Equatable {
    public var id: UUID
    public var enabled: Bool
    public var text: String
    public var fontName: String
    public var fontSize: Double
    public var textColor: RGBA
    public var backgroundColor: RGBA
    public var position: NormalizedPoint
    public var isScrollingTicker: Bool
    public var scrollSpeed: Double // pixels per second

    public init(
        id: UUID = UUID(),
        enabled: Bool = true,
        text: String = "LIVE BROADCAST",
        fontName: String = "HelveticaNeue-Bold",
        fontSize: Double = 36,
        textColor: RGBA = .white,
        backgroundColor: RGBA = RGBA(r: 0, g: 0, b: 0, a: 0.55),
        position: NormalizedPoint = NormalizedPoint(x: 0.05, y: 0.08),
        isScrollingTicker: Bool = false,
        scrollSpeed: Double = 120
    ) {
        self.id = id
        self.enabled = enabled
        self.text = text
        self.fontName = fontName
        self.fontSize = fontSize
        self.textColor = textColor
        self.backgroundColor = backgroundColor
        self.position = position
        self.isScrollingTicker = isScrollingTicker
        self.scrollSpeed = scrollSpeed
    }
}

public enum ClockOverlayMode: String, Codable, CaseIterable, Identifiable {
    case localTime = "Local Clock"
    case dateAndTime = "Date & Time"
    case countdown = "Countdown Timer"
    case stopwatch = "Stopwatch"
    public var id: String { rawValue }
}

public struct ClockOverlayConfig: Codable, Equatable {
    public var enabled: Bool
    public var mode: ClockOverlayMode
    public var use24Hour: Bool
    public var showSeconds: Bool
    public var countdownDurationSeconds: Double
    public var countdownRemainingSeconds: Double
    public var stopwatchElapsedSeconds: Double
    public var isTimerRunning: Bool
    public var position: NormalizedPoint
    public var fontSize: Double
    public var textColor: RGBA
    public var backgroundColor: RGBA

    public init(
        enabled: Bool = false,
        mode: ClockOverlayMode = .localTime,
        use24Hour: Bool = false,
        showSeconds: Bool = true,
        countdownDurationSeconds: Double = 300,
        countdownRemainingSeconds: Double = 300,
        stopwatchElapsedSeconds: Double = 0,
        isTimerRunning: Bool = false,
        position: NormalizedPoint = NormalizedPoint(x: 0.78, y: 0.05),
        fontSize: Double = 34,
        textColor: RGBA = .white,
        backgroundColor: RGBA = .darkSlate
    ) {
        self.enabled = enabled
        self.mode = mode
        self.use24Hour = use24Hour
        self.showSeconds = showSeconds
        self.countdownDurationSeconds = countdownDurationSeconds
        self.countdownRemainingSeconds = countdownRemainingSeconds
        self.stopwatchElapsedSeconds = stopwatchElapsedSeconds
        self.isTimerRunning = isTimerRunning
        self.position = position
        self.fontSize = fontSize
        self.textColor = textColor
        self.backgroundColor = backgroundColor
    }
}

public struct WatermarkConfig: Codable, Equatable {
    public var enabled: Bool
    public var imagePath: String?
    public var textFallback: String
    public var position: NormalizedPoint
    public var scale: Double    // 0.05 ... 0.5 of canvas width
    public var opacity: Double  // 0.1 ... 1.0

    public init(
        enabled: Bool = false,
        imagePath: String? = nil,
        textFallback: String = "",
        position: NormalizedPoint = NormalizedPoint(x: 0.84, y: 0.88),
        scale: Double = 0.12,
        opacity: Double = 0.85
    ) {
        self.enabled = enabled
        self.imagePath = imagePath
        self.textFallback = textFallback
        self.position = position
        self.scale = scale
        self.opacity = opacity
    }
}

// MARK: - Whiteboard & On-Screen Drawing

public enum WhiteboardBackgroundStyle: String, Codable, CaseIterable, Identifiable {
    case cleanWhite = "Clean White"
    case darkChalk = "Dark Slate"
    case gridPaper = "Engineering Grid"
    case dotGrid = "Dot Grid"
    case transparent = "Transparent Overlay"
    public var id: String { rawValue }
}

public enum DrawingToolKind: String, Codable, CaseIterable, Identifiable {
    case pen = "Pen"
    case highlighter = "Highlighter"
    case line = "Line"
    case arrow = "Arrow"
    case rectangle = "Rectangle"
    case ellipse = "Ellipse"
    case eraser = "Eraser"
    public var id: String { rawValue }
}

public struct DrawingStroke: Codable, Identifiable, Equatable {
    public var id: UUID
    public var tool: DrawingToolKind
    public var color: RGBA
    public var lineWidth: Double // normalized relative to 1080p height (e.g., 4...40)
    public var points: [NormalizedPoint]

    public init(
        id: UUID = UUID(),
        tool: DrawingToolKind = .pen,
        color: RGBA = .red,
        lineWidth: Double = 6.0,
        points: [NormalizedPoint] = []
    ) {
        self.id = id
        self.tool = tool
        self.color = color
        self.lineWidth = lineWidth
        self.points = points
    }
}

public struct OverlayStack: Codable, Equatable {
    public var lowerThird: LowerThirdConfig
    public var textItems: [TextOverlayItem]
    public var clock: ClockOverlayConfig
    public var watermark: WatermarkConfig
    public var annotationEnabled: Bool
    public var annotations: [DrawingStroke]

    public init(
        lowerThird: LowerThirdConfig = LowerThirdConfig(),
        textItems: [TextOverlayItem] = [],
        clock: ClockOverlayConfig = ClockOverlayConfig(),
        watermark: WatermarkConfig = WatermarkConfig(),
        annotationEnabled: Bool = false,
        annotations: [DrawingStroke] = []
    ) {
        self.lowerThird = lowerThird
        self.textItems = textItems
        self.clock = clock
        self.watermark = watermark
        self.annotationEnabled = annotationEnabled
        self.annotations = annotations
    }
}

// MARK: - Presets & Transitions

public enum TransitionKind: String, Codable, CaseIterable, Identifiable {
    case cut = "Cut"
    case fade = "Crossfade"
    case dipToBlack = "Dip to Black"
    case wipeLeft = "Wipe Left"
    case wipeRight = "Wipe Right"
    case slideLeft = "Slide Left"
    case zoom = "Zoom Blend"
    public var id: String { rawValue }
}

public enum LayoutTemplate: String, CaseIterable, Identifiable {
    case singleFull = "Full Screen"
    case pipBottomRight = "Main + PiP (Bottom Right)"
    case pipTopRight = "Main + PiP (Top Right)"
    case splitHorizontal = "50/50 Side-by-Side"
    case presenterBubble = "Slides + Presenter Bubble"
    case quadGrid = "2×2 Quad Grid"
    public var id: String { rawValue }
}

public struct ScenePreset: Codable, Identifiable, Equatable {
    public var id: UUID
    public var name: String {
        didSet { if name != oldValue { managedPresenterID = nil } }
    }
    public var layers: [SceneLayer] {
        didSet { if layers != oldValue { managedPresenterID = nil } }
    }
    public var backgroundColor: RGBA {
        didSet { if backgroundColor != oldValue { managedPresenterID = nil } }
    }
    public var hotkeyDigit: Int? // 1...9

    /// Ownership marker set strictly on app-managed presentation scenes eligible for reuse by
    /// one-click Share (`NEW-02`). Automatically cleared on any user edit (`name`, `layers`, `backgroundColor`),
    /// `nil` for legacy/user-authored scenes, and invalidated when duplicated (new `id`).
    public internal(set) var managedPresenterID: UUID? = nil

    public init(
        id: UUID = UUID(),
        name: String,
        layers: [SceneLayer] = [],
        backgroundColor: RGBA = RGBA(r: 0.05, g: 0.06, b: 0.08, a: 1),
        hotkeyDigit: Int? = nil,
        managedPresenterID: UUID? = nil
    ) {
        self.id = id
        self.name = name
        self.layers = layers
        self.backgroundColor = backgroundColor
        self.hotkeyDigit = hotkeyDigit
        self.managedPresenterID = managedPresenterID
    }

    private enum CodingKeys: String, CodingKey {
        case id, name, layers, backgroundColor, hotkeyDigit, managedPresenterID
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        name = try c.decode(String.self, forKey: .name)
        layers = try c.decodeIfPresent([SceneLayer].self, forKey: .layers) ?? []
        backgroundColor = try c.decodeIfPresent(RGBA.self, forKey: .backgroundColor) ?? RGBA(r: 0.05, g: 0.06, b: 0.08, a: 1)
        hotkeyDigit = try c.decodeIfPresent(Int.self, forKey: .hotkeyDigit)
        managedPresenterID = try c.decodeIfPresent(UUID.self, forKey: .managedPresenterID)
    }
}

// MARK: - Audio Mixer

public enum AudioChannelKind: String, Codable, CaseIterable, Identifiable {
    case microphone = "Microphone"
    case systemAudio = "Desktop / System Audio"
    case mediaAudio = "Media Playback"
    case soundboard = "Soundboard"
    public var id: String { rawValue }
}

public struct AudioChannelConfig: Codable, Identifiable, Equatable {
    public var id: UUID
    public var name: String
    public var kind: AudioChannelKind
    public var deviceUniqueID: String?
    public var volume: Double       // 0.0 ... 2.0 (1.0 = 100%)
    public var pan: Double          // -1.0 ... 1.0
    public var isMuted: Bool
    public var isSolo: Bool
    public var syncDelayMs: Double  // 0 ... 500
    public var noiseGateDB: Double  // -80 ... -10 (-80 = off)
    public var voiceClarityEQ: Bool
    public var monitorOutput: Bool
    public var excludeFromVirtualOutput: Bool

    public init(
        id: UUID = UUID(),
        name: String,
        kind: AudioChannelKind,
        deviceUniqueID: String? = nil,
        volume: Double = 1.0,
        pan: Double = 0.0,
        isMuted: Bool = false,
        isSolo: Bool = false,
        syncDelayMs: Double = 0,
        noiseGateDB: Double = -80,
        voiceClarityEQ: Bool = false,
        monitorOutput: Bool = false,
        excludeFromVirtualOutput: Bool = false
    ) {
        self.id = id
        self.name = name
        self.kind = kind
        self.deviceUniqueID = deviceUniqueID
        self.volume = volume
        self.pan = pan
        self.isMuted = isMuted
        self.isSolo = isSolo
        self.syncDelayMs = syncDelayMs
        self.noiseGateDB = noiseGateDB
        self.voiceClarityEQ = voiceClarityEQ
        self.monitorOutput = monitorOutput
        self.excludeFromVirtualOutput = excludeFromVirtualOutput
    }

    private enum CodingKeys: String, CodingKey {
        case id, name, kind, deviceUniqueID, volume, pan, isMuted, isSolo, syncDelayMs, noiseGateDB, voiceClarityEQ, monitorOutput, excludeFromVirtualOutput
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        name = try c.decode(String.self, forKey: .name)
        kind = try c.decode(AudioChannelKind.self, forKey: .kind)
        deviceUniqueID = try c.decodeIfPresent(String.self, forKey: .deviceUniqueID)
        volume = try c.decodeIfPresent(Double.self, forKey: .volume) ?? 1.0
        pan = try c.decodeIfPresent(Double.self, forKey: .pan) ?? 0.0
        isMuted = try c.decodeIfPresent(Bool.self, forKey: .isMuted) ?? false
        isSolo = try c.decodeIfPresent(Bool.self, forKey: .isSolo) ?? false
        syncDelayMs = try c.decodeIfPresent(Double.self, forKey: .syncDelayMs) ?? 0
        noiseGateDB = try c.decodeIfPresent(Double.self, forKey: .noiseGateDB) ?? -80
        voiceClarityEQ = try c.decodeIfPresent(Bool.self, forKey: .voiceClarityEQ) ?? false
        monitorOutput = try c.decodeIfPresent(Bool.self, forKey: .monitorOutput) ?? false
        excludeFromVirtualOutput = try c.decodeIfPresent(Bool.self, forKey: .excludeFromVirtualOutput) ?? false
    }
}

public struct SoundboardPad: Codable, Identifiable, Equatable {
    public var id: UUID
    public var label: String
    public var color: RGBA
    public var filePath: String?
    public var builtInToneFreq: Double? // synthesized chime if no file

    public init(id: UUID = UUID(), label: String, color: RGBA = .accent, filePath: String? = nil, builtInToneFreq: Double? = nil) {
        self.id = id
        self.label = label
        self.color = color
        self.filePath = filePath
        self.builtInToneFreq = builtInToneFreq
    }
}

// MARK: - Streaming, Recording & Virtual Camera

public enum RecordingCodec: String, Codable, CaseIterable, Identifiable {
    case h264 = "H.264 (Hardware)"
    case hevc = "HEVC / H.265 (Hardware)"
    case proRes422 = "Apple ProRes 422"
    public var id: String { rawValue }
}

public struct RecordingConfig: Codable, Equatable {
    public var outputDirectory: String
    public var codec: RecordingCodec
    public var videoBitrateKbps: Int
    public var audioBitrateKbps: Int
    public var fileFormat: String // "mp4" or "mov"
    public var includeAudio: Bool

    public init(
        outputDirectory: String = NSHomeDirectory() + "/Movies/FocalBay",
        codec: RecordingCodec = .h264,
        videoBitrateKbps: Int = 12000,
        audioBitrateKbps: Int = 192,
        fileFormat: String = "mp4",
        includeAudio: Bool = true
    ) {
        self.outputDirectory = outputDirectory
        self.codec = codec
        self.videoBitrateKbps = videoBitrateKbps
        self.audioBitrateKbps = audioBitrateKbps
        self.fileFormat = fileFormat
        self.includeAudio = includeAudio
    }

    private enum CodingKeys: String, CodingKey {
        case outputDirectory, codec, videoBitrateKbps, audioBitrateKbps, fileFormat, includeAudio
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        outputDirectory = try c.decodeIfPresent(String.self, forKey: .outputDirectory) ?? (NSHomeDirectory() + "/Movies/FocalBay")
        codec = try c.decodeIfPresent(RecordingCodec.self, forKey: .codec) ?? .h264
        videoBitrateKbps = try c.decodeIfPresent(Int.self, forKey: .videoBitrateKbps) ?? 12000
        audioBitrateKbps = try c.decodeIfPresent(Int.self, forKey: .audioBitrateKbps) ?? 192
        fileFormat = try c.decodeIfPresent(String.self, forKey: .fileFormat) ?? "mp4"
        includeAudio = try c.decodeIfPresent(Bool.self, forKey: .includeAudio) ?? true
    }
}

public enum StreamPlatformPreset: String, Codable, CaseIterable, Identifiable {
    case youtube = "YouTube Live"
    case twitch = "Twitch"
    case facebook = "Facebook Live"
    case kick = "Kick"
    case linkedin = "LinkedIn Live"
    case customRTMP = "Custom RTMP / RTMPS"
    public var id: String { rawValue }

    public var defaultIngestURL: String {
        switch self {
        case .youtube: return "rtmps://a.rtmps.youtube.com/live2"
        case .twitch: return "rtmps://ingest.global-contribute.live-video.net/app"
        case .facebook: return "rtmps://live-api-s.facebook.com:443/rtmp/"
        case .kick: return "rtmps://fa723fc1b171.global-contribute.live-video.net/app"
        case .linkedin: return ""
        case .customRTMP: return "rtmps://localhost/live"
        }
    }
}

public struct RTMPDestination: Codable, Identifiable, Equatable {
    public var id: UUID
    public var name: String
    public var platform: StreamPlatformPreset
    public var serverURL: String
    public var streamKey: String
    public var enabled: Bool
    public var videoBitrateKbps: Int
    public var audioBitrateKbps: Int

    public init(
        id: UUID = UUID(),
        name: String = "YouTube Main",
        platform: StreamPlatformPreset = .youtube,
        serverURL: String? = nil,
        streamKey: String = "",
        enabled: Bool = true,
        videoBitrateKbps: Int = 6000,
        audioBitrateKbps: Int = 160
    ) {
        self.id = id
        self.name = name
        self.platform = platform
        self.serverURL = serverURL ?? platform.defaultIngestURL
        self.streamKey = streamKey
        self.enabled = enabled
        self.videoBitrateKbps = videoBitrateKbps
        self.audioBitrateKbps = audioBitrateKbps
    }

    public var fullRTMPURL: String {
        let base = serverURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let key = streamKey.trimmingCharacters(in: .whitespacesAndNewlines)
        if key.isEmpty { return base }
        if base.hasSuffix("/") { return base + key }
        return base + "/" + key
    }
}

// MARK: - Motion Detection & Hotkeys

public struct MotionDetectionConfig: Codable, Equatable {
    public var enabled: Bool
    public var sensitivity: Double          // 0.05 ... 1.0
    public var thresholdPercent: Double     // 1.0 ... 50.0
    public var cooldownSeconds: Double      // 1 ... 60
    public var playSoundAlert: Bool
    public var saveSnapshot: Bool
    public var sendDesktopNotification: Bool
    public var switchToPresetID: UUID?
    public var webhookURL: String?
    public var alertEmailAddress: String?

    public init(
        enabled: Bool = false,
        sensitivity: Double = 0.45,
        thresholdPercent: Double = 4.0,
        cooldownSeconds: Double = 5.0,
        playSoundAlert: Bool = true,
        saveSnapshot: Bool = true,
        sendDesktopNotification: Bool = true,
        switchToPresetID: UUID? = nil,
        webhookURL: String? = nil,
        alertEmailAddress: String? = nil
    ) {
        self.enabled = enabled
        self.sensitivity = sensitivity
        self.thresholdPercent = thresholdPercent
        self.cooldownSeconds = cooldownSeconds
        self.playSoundAlert = playSoundAlert
        self.saveSnapshot = saveSnapshot
        self.sendDesktopNotification = sendDesktopNotification
        self.switchToPresetID = switchToPresetID
        self.webhookURL = webhookURL
        self.alertEmailAddress = alertEmailAddress
    }
}

public enum HotkeyAction: String, Codable, CaseIterable, Identifiable {
    case switchPreset1 = "Switch to Preset 1"
    case switchPreset2 = "Switch to Preset 2"
    case switchPreset3 = "Switch to Preset 3"
    case switchPreset4 = "Switch to Preset 4"
    case switchPreset5 = "Switch to Preset 5"
    case switchPreset6 = "Switch to Preset 6"
    case triggerTransition = "Trigger Studio Transition"
    case toggleRecording = "Start / Stop Recording"
    case toggleStreaming = "Start / Stop Streaming"
    case takeSnapshot = "Take Snapshot"
    case toggleMuteMaster = "Mute / Unmute Master Audio"
    case toggleLowerThird = "Show / Hide Lower Third"
    case toggleAnnotation = "Toggle On-Screen Drawing"
    case toggleVirtualBG = "Toggle Virtual Background"
    case togglePrivacyHold = "Toggle Privacy Hold"

    public var id: String { rawValue }
}

public struct HotkeyBinding: Codable, Identifiable, Equatable {
    public var id: UUID
    public var action: HotkeyAction
    public var keyEquivalent: String  // e.g., "1", "r", "s", "t"
    public var command: Bool
    public var shift: Bool
    public var option: Bool
    public var control: Bool

    public init(
        id: UUID = UUID(),
        action: HotkeyAction,
        keyEquivalent: String,
        command: Bool = true,
        shift: Bool = true,
        option: Bool = false,
        control: Bool = false
    ) {
        self.id = id
        self.action = action
        self.keyEquivalent = keyEquivalent
        self.command = command
        self.shift = shift
        self.option = option
        self.control = control
    }

    public var displayShortcut: String {
        var s = ""
        if control { s += "⌃" }
        if option { s += "⌥" }
        if shift { s += "⇧" }
        if command { s += "⌘" }
        s += keyEquivalent.uppercased()
        return s
    }

    public static var defaults: [HotkeyBinding] {
        [
            HotkeyBinding(action: .switchPreset1, keyEquivalent: "1", command: true, shift: false, option: true),
            HotkeyBinding(action: .switchPreset2, keyEquivalent: "2", command: true, shift: false, option: true),
            HotkeyBinding(action: .switchPreset3, keyEquivalent: "3", command: true, shift: false, option: true),
            HotkeyBinding(action: .switchPreset4, keyEquivalent: "4", command: true, shift: false, option: true),
            HotkeyBinding(action: .switchPreset5, keyEquivalent: "5", command: true, shift: false, option: true),
            HotkeyBinding(action: .switchPreset6, keyEquivalent: "6", command: true, shift: false, option: true),
            HotkeyBinding(action: .triggerTransition, keyEquivalent: "t", command: true, shift: true),
            HotkeyBinding(action: .toggleRecording, keyEquivalent: "r", command: true, shift: true),
            HotkeyBinding(action: .toggleStreaming, keyEquivalent: "l", command: true, shift: true),
            HotkeyBinding(action: .takeSnapshot, keyEquivalent: "p", command: true, shift: true),
            HotkeyBinding(action: .toggleMuteMaster, keyEquivalent: "m", command: true, shift: true),
            HotkeyBinding(action: .toggleLowerThird, keyEquivalent: "b", command: true, shift: true),
            HotkeyBinding(action: .toggleAnnotation, keyEquivalent: "d", command: true, shift: true),
            HotkeyBinding(action: .toggleVirtualBG, keyEquivalent: "v", command: true, shift: true)
        ]
    }
}

// MARK: - Full Workspace Project

public enum AppAppearanceMode: String, Codable, CaseIterable, Identifiable {
    case system = "System"
    case dark = "Dark Studio"
    case light = "Light Studio"
    public var id: String { rawValue }
}

public enum StudioInterfaceMode: String, Codable, CaseIterable, Identifiable, Sendable {
    case simple = "Simple"
    case pro = "Pro"
    public var id: String { rawValue }
}

public struct StudioProject: Codable, Equatable {
    public var schemaVersion: Int
    public var name: String
    public var resolution: OutputResolution
    public var frameRate: FrameRateOption
    public var transitionKind: TransitionKind
    public var transitionDuration: Double
    public var studioModeEnabled: Bool
    public var sources: [VideoSourceConfig]
    public var presets: [ScenePreset]
    public var globalLayers: [SceneLayer]
    public var activePresetID: UUID?
    public var previewPresetID: UUID?
    public var overlays: OverlayStack
    public var whiteboardStrokes: [UUID: [DrawingStroke]] // per whiteboard source ID
    public var audioChannels: [AudioChannelConfig]
    public var soundboardPads: [SoundboardPad]
    public var recording: RecordingConfig
    public var rtmpDestinations: [RTMPDestination]
    public var motionDetection: MotionDetectionConfig
    public var hotkeys: [HotkeyBinding]
    public var appearance: AppAppearanceMode
    public var lanBroadcastEnabled: Bool
    public var lanBroadcastAllowRemoteNetwork: Bool
    public var lanBroadcastPort: UInt16
    public var ndiOutputEnabled: Bool
    public var ndiOutputName: String
    public var virtualAudioRoutingEnabled: Bool
    public var virtualAudioOutputUID: String?
    public var virtualAudioMixMinusEnabled: Bool
    public var activeMicrophoneDeviceUniqueID: String?
    public var deviceLookPresets: [String: ColorAdjustment]
    public var virtualCameraEnabled: Bool
    public var autoMatchOutputResolution: Bool
    public var mcpServerEnabled: Bool
    public var mcpServerPort: UInt16
    public var interfaceMode: StudioInterfaceMode

    public init(
        schemaVersion: Int = 2,
        name: String = "Default Studio",
        resolution: OutputResolution = .fullHD1080,
        frameRate: FrameRateOption = .fps30,
        transitionKind: TransitionKind = .fade,
        transitionDuration: Double = 0.45,
        studioModeEnabled: Bool = false,
        sources: [VideoSourceConfig] = [],
        presets: [ScenePreset] = [],
        globalLayers: [SceneLayer] = [],
        activePresetID: UUID? = nil,
        previewPresetID: UUID? = nil,
        overlays: OverlayStack = OverlayStack(),
        whiteboardStrokes: [UUID: [DrawingStroke]] = [:],
        audioChannels: [AudioChannelConfig] = [],
        soundboardPads: [SoundboardPad] = StudioProject.defaultSoundboardPads,
        recording: RecordingConfig = RecordingConfig(),
        rtmpDestinations: [RTMPDestination] = [],
        motionDetection: MotionDetectionConfig = MotionDetectionConfig(),
        hotkeys: [HotkeyBinding] = HotkeyBinding.defaults,
        appearance: AppAppearanceMode = .dark,
        lanBroadcastEnabled: Bool = false,
        lanBroadcastAllowRemoteNetwork: Bool = false,
        lanBroadcastPort: UInt16 = 8900,
        ndiOutputEnabled: Bool = false,
        ndiOutputName: String = "FocalBay",
        virtualAudioRoutingEnabled: Bool = false,
        virtualAudioOutputUID: String? = nil,
        virtualAudioMixMinusEnabled: Bool = true,
        activeMicrophoneDeviceUniqueID: String? = nil,
        deviceLookPresets: [String: ColorAdjustment] = [:],
        virtualCameraEnabled: Bool = true,
        autoMatchOutputResolution: Bool = true,
        mcpServerEnabled: Bool = false,
        mcpServerPort: UInt16 = 8901,
        interfaceMode: StudioInterfaceMode = .simple
    ) {
        self.schemaVersion = schemaVersion
        self.name = name
        self.resolution = resolution
        self.frameRate = frameRate
        self.transitionKind = transitionKind
        self.transitionDuration = transitionDuration
        self.studioModeEnabled = studioModeEnabled
        self.sources = sources
        self.presets = presets
        self.globalLayers = globalLayers
        self.activePresetID = activePresetID
        self.previewPresetID = previewPresetID
        self.overlays = overlays
        self.whiteboardStrokes = whiteboardStrokes
        self.audioChannels = audioChannels
        self.soundboardPads = soundboardPads
        self.recording = recording
        self.rtmpDestinations = rtmpDestinations
        self.motionDetection = motionDetection
        self.hotkeys = hotkeys
        self.appearance = appearance
        self.lanBroadcastEnabled = lanBroadcastEnabled
        self.lanBroadcastAllowRemoteNetwork = lanBroadcastAllowRemoteNetwork
        self.lanBroadcastPort = lanBroadcastPort
        self.ndiOutputEnabled = ndiOutputEnabled
        self.ndiOutputName = ndiOutputName
        self.virtualAudioRoutingEnabled = virtualAudioRoutingEnabled
        self.virtualAudioOutputUID = virtualAudioOutputUID
        self.virtualAudioMixMinusEnabled = virtualAudioMixMinusEnabled
        self.activeMicrophoneDeviceUniqueID = activeMicrophoneDeviceUniqueID
        self.deviceLookPresets = deviceLookPresets
        self.virtualCameraEnabled = virtualCameraEnabled
        self.autoMatchOutputResolution = autoMatchOutputResolution
        self.mcpServerEnabled = mcpServerEnabled
        self.mcpServerPort = mcpServerPort
        self.interfaceMode = interfaceMode
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = try c.decodeIfPresent(Int.self, forKey: .schemaVersion) ?? 2
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? "Default Studio"
        resolution = try c.decodeIfPresent(OutputResolution.self, forKey: .resolution) ?? .fullHD1080
        frameRate = try c.decodeIfPresent(FrameRateOption.self, forKey: .frameRate) ?? .fps30
        transitionKind = try c.decodeIfPresent(TransitionKind.self, forKey: .transitionKind) ?? .fade
        transitionDuration = try c.decodeIfPresent(Double.self, forKey: .transitionDuration) ?? 0.45
        studioModeEnabled = try c.decodeIfPresent(Bool.self, forKey: .studioModeEnabled) ?? false
        sources = try c.decodeIfPresent([VideoSourceConfig].self, forKey: .sources) ?? []
        presets = try c.decodeIfPresent([ScenePreset].self, forKey: .presets) ?? []
        globalLayers = try c.decodeIfPresent([SceneLayer].self, forKey: .globalLayers) ?? []
        activePresetID = try c.decodeIfPresent(UUID.self, forKey: .activePresetID)
        previewPresetID = try c.decodeIfPresent(UUID.self, forKey: .previewPresetID)
        overlays = try c.decodeIfPresent(OverlayStack.self, forKey: .overlays) ?? OverlayStack()
        whiteboardStrokes = try c.decodeIfPresent([UUID: [DrawingStroke]].self, forKey: .whiteboardStrokes) ?? [:]
        audioChannels = try c.decodeIfPresent([AudioChannelConfig].self, forKey: .audioChannels) ?? []
        soundboardPads = try c.decodeIfPresent([SoundboardPad].self, forKey: .soundboardPads) ?? StudioProject.defaultSoundboardPads
        recording = try c.decodeIfPresent(RecordingConfig.self, forKey: .recording) ?? RecordingConfig()
        rtmpDestinations = try c.decodeIfPresent([RTMPDestination].self, forKey: .rtmpDestinations) ?? []
        motionDetection = try c.decodeIfPresent(MotionDetectionConfig.self, forKey: .motionDetection) ?? MotionDetectionConfig()
        hotkeys = try c.decodeIfPresent([HotkeyBinding].self, forKey: .hotkeys) ?? HotkeyBinding.defaults
        appearance = try c.decodeIfPresent(AppAppearanceMode.self, forKey: .appearance) ?? .dark
        lanBroadcastEnabled = try c.decodeIfPresent(Bool.self, forKey: .lanBroadcastEnabled) ?? false
        lanBroadcastAllowRemoteNetwork = try c.decodeIfPresent(Bool.self, forKey: .lanBroadcastAllowRemoteNetwork) ?? false
        lanBroadcastPort = try c.decodeIfPresent(UInt16.self, forKey: .lanBroadcastPort) ?? 8900
        ndiOutputEnabled = try c.decodeIfPresent(Bool.self, forKey: .ndiOutputEnabled) ?? false
        ndiOutputName = try c.decodeIfPresent(String.self, forKey: .ndiOutputName) ?? "FocalBay"
        virtualAudioRoutingEnabled = try c.decodeIfPresent(Bool.self, forKey: .virtualAudioRoutingEnabled) ?? false
        virtualAudioOutputUID = try c.decodeIfPresent(String.self, forKey: .virtualAudioOutputUID)
        virtualAudioMixMinusEnabled = try c.decodeIfPresent(Bool.self, forKey: .virtualAudioMixMinusEnabled) ?? true
        activeMicrophoneDeviceUniqueID = try c.decodeIfPresent(String.self, forKey: .activeMicrophoneDeviceUniqueID)
        deviceLookPresets = try c.decodeIfPresent([String: ColorAdjustment].self, forKey: .deviceLookPresets) ?? [:]
        virtualCameraEnabled = try c.decodeIfPresent(Bool.self, forKey: .virtualCameraEnabled) ?? true
        autoMatchOutputResolution = try c.decodeIfPresent(Bool.self, forKey: .autoMatchOutputResolution) ?? true
        mcpServerEnabled = try c.decodeIfPresent(Bool.self, forKey: .mcpServerEnabled) ?? false
        mcpServerPort = try c.decodeIfPresent(UInt16.self, forKey: .mcpServerPort) ?? 8901
        interfaceMode = try c.decodeIfPresent(StudioInterfaceMode.self, forKey: .interfaceMode) ?? .simple
    }

    /// Resolves the optimal Apple Silicon render canvas size: steps down >1080p canvases (e.g. 4K/1440p)
    /// to 1080p during preview-only or <=1080p video calls (~4x lower IOSurface memory & GPU bandwidth),
    /// and optionally down to 720p when `allow720pStepDown` is enabled for 720p-only virtual camera calls,
    /// while instantly rendering at full configured resolution for Recording, RTMP, NDI, Clean Feed, or 4K consumers.
    public static func resolveEffectiveCanvasSize(
        configured: CGSize,
        autoMatch: Bool,
        needsFullResolution: Bool,
        consumerDimensions: (width: Int, height: Int)?,
        allow720pStepDown: Bool = false
    ) -> CGSize {
        guard autoMatch, !needsFullResolution else {
            return configured
        }
        if allow720pStepDown,
           let dims = consumerDimensions,
           dims.width > 0, dims.height > 0,
           dims.width <= 1280, dims.height <= 720,
           configured.width >= 1280, configured.height >= 720 {
            return CGSize(width: 1280, height: 720)
        }
        guard configured.width > 1920 else {
            return configured
        }
        if let dims = consumerDimensions, dims.width > 1920 || dims.height > 1080 {
            return configured
        }
        return CGSize(width: 1920, height: 1080)
    }

    public static var defaultSoundboardPads: [SoundboardPad] {
        [
            SoundboardPad(label: "Intro Chime", color: .accent, builtInToneFreq: 523.25),
            SoundboardPad(label: "Bell Ding", color: .amber, builtInToneFreq: 880.0),
            SoundboardPad(label: "Success Chord", color: .green, builtInToneFreq: 659.25),
            SoundboardPad(label: "Alert Ping", color: .red, builtInToneFreq: 1046.5)
        ]
    }

    public static func makeStarterProject(defaultCameraID: String? = nil, defaultCameraName: String = "FaceTime / Default Webcam") -> StudioProject {
        let camSource = VideoSourceConfig(name: defaultCameraName, kind: .webcam, deviceUniqueID: defaultCameraID)
        let deskSource = VideoSourceConfig(name: "Main Desktop", kind: .screenDisplay)
        let wbSource = VideoSourceConfig(name: "Studio Whiteboard", kind: .whiteboard, whiteboardStyle: .cleanWhite)
        let testSource = VideoSourceConfig(name: "Studio Backdrop", kind: .solidColor)

        let p1 = ScenePreset(
            name: "1 · Main Camera",
            layers: [SceneLayer(name: "Primary Camera", sourceID: camSource.id)],
            hotkeyDigit: 1
        )
        var p2 = ScenePreset(
            name: "2 · Screen + PiP",
            layers: [
                SceneLayer(name: "Desktop Share", sourceID: deskSource.id),
                SceneLayer(
                    name: "Presenter PiP",
                    sourceID: camSource.id,
                    transform: LayerTransform(
                        rect: .pipBottomRight,
                        cornerRadius: 24,
                        borderWidth: 4,
                        borderColor: .accent,
                        dropShadow: true
                    )
                )
            ],
            hotkeyDigit: 2
        )
        p2.managedPresenterID = p2.id
        let p3 = ScenePreset(
            name: "3 · Whiteboard",
            layers: [
                SceneLayer(name: "Whiteboard", sourceID: wbSource.id),
                SceneLayer(
                    name: "Presenter Corner",
                    sourceID: camSource.id,
                    transform: LayerTransform(
                        rect: .pipTopRight,
                        cornerRadius: 18,
                        borderWidth: 3,
                        borderColor: .white,
                        dropShadow: true
                    )
                )
            ],
            hotkeyDigit: 3
        )
        let p4 = ScenePreset(
            name: "4 · Standby Card",
            layers: [SceneLayer(name: "Gradient Backdrop", sourceID: testSource.id)],
            hotkeyDigit: 4
        )

        let micChannel = AudioChannelConfig(name: "Default Microphone", kind: .microphone)
        let sysChannel = AudioChannelConfig(name: "Desktop Audio", kind: .systemAudio, volume: 0.75)
        let mediaChannel = AudioChannelConfig(name: "Media / Playlist", kind: .mediaAudio, volume: 0.85)

        return StudioProject(
            sources: [camSource, deskSource, wbSource, testSource],
            presets: [p1, p2, p3, p4],
            activePresetID: p1.id,
            previewPresetID: p2.id,
            audioChannels: [micChannel, sysChannel, mediaChannel]
        )
    }
}
