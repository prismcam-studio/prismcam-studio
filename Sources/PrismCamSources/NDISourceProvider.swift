import Foundation
import Darwin
import CoreGraphics
import CoreImage
import PrismCamCore

/// VideoFrameProvider for NewTek / Vizrt NDI® network video sources.
/// Dynamically binds `libndi.dylib` at runtime via `dlopen`/`dlsym` so PrismCam Studio
/// runs cleanly with zero link-time dependency when NDI Tools is not installed.
public final class NDISourceProvider: VideoFrameProvider {
    public static let missingRuntimeStatus = "NDI Runtime not installed (install free NDI Tools for macOS)"

    public static let runtimeSearchPaths: [String] = [
        "/Library/NDI SDK for Apple/lib/macOS/libndi.dylib",
        "/Library/Application Support/NDI/libndi.dylib"
    ]

    public let sourceID: UUID

    private let stateLock = NSLock()
    private let captureQueue = DispatchQueue(label: "com.prismcam.sources.ndi.capture", qos: .userInteractive)

    private var _config: VideoSourceConfig
    private var _isRunning: Bool = false
    private var _statusText: String
    private var _latestImage: CIImage?
    private var _generation: UInt64 = 0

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

    // MARK: - Runtime Availability & Network Discovery

    public static var isNDIRuntimeAvailable: Bool {
        NDIRuntimeLibrary.shared.isAvailable
    }

    public static func discoverNDISources(timeoutMs: UInt32 = 800) -> [DiscoveredNDISource] {
        guard let api = NDIRuntimeLibrary.shared.api else {
            return []
        }

        let findBuf = UnsafeMutableRawPointer.allocate(byteCount: 24, alignment: 8)
        defer { findBuf.deallocate() }
        memset(findBuf, 0, 24)
        findBuf.storeBytes(of: UInt8(1), toByteOffset: 0, as: UInt8.self) // show_local_sources = true

        guard let finder = api.findCreateV2(UnsafeRawPointer(findBuf)) else {
            return []
        }
        defer { api.findDestroy(finder) }

        let clampedTimeout = max(UInt32(50), min(timeoutMs, 10_000))
        let deadline = Date().addingTimeInterval(Double(clampedTimeout) / 1000.0)

        // Wait up to timeoutMs for mDNS / NDI discovery announcements
        while true {
            let remainingMs = Int(deadline.timeIntervalSinceNow * 1000.0)
            if remainingMs <= 0 { break }
            let sliceMs = UInt32(min(remainingMs, 250))
            _ = api.findWaitForSources(finder, sliceMs)
        }

        var sourceCount: UInt32 = 0
        guard let rawSources = api.findGetCurrentSources(finder, &sourceCount), sourceCount > 0 else {
            return []
        }

        var results: [DiscoveredNDISource] = []
        var seenNames = Set<String>()
        for index in 0..<Int(sourceCount) {
            let entryBase = rawSources.advanced(by: index * 16)
            guard let namePtr = entryBase.load(fromByteOffset: 0, as: UnsafePointer<CChar>?.self) else { continue }
            let name = String(cString: namePtr)
            guard !name.isEmpty, !seenNames.contains(name) else { continue }
            let urlPtr = entryBase.load(fromByteOffset: 8, as: UnsafePointer<CChar>?.self)
            let url = urlPtr.map { String(cString: $0) } ?? ""
            seenNames.insert(name)
            results.append(DiscoveredNDISource(name: name, urlAddress: url))
        }

        return results.sorted {
            $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
        }
    }

    // MARK: - Lifecycle

    public init(config: VideoSourceConfig) {
        self.sourceID = config.id
        self._config = config
        self._statusText = Self.isNDIRuntimeAvailable ? "Idle (NDI Ready)" : Self.missingRuntimeStatus
    }

    deinit {
        stop()
    }

    public func start() {
        guard let api = NDIRuntimeLibrary.shared.api else {
            stateLock.lock()
            _isRunning = false
            _statusText = Self.missingRuntimeStatus
            stateLock.unlock()
            return
        }

        stateLock.lock()
        _generation &+= 1
        let activeGeneration = _generation
        _isRunning = true
        let targetName = resolvedTargetName(from: _config)
        _statusText = targetName.isEmpty ? "Searching for NDI sources..." : "Connecting NDI · \(targetName)"
        stateLock.unlock()

        captureQueue.async { [weak self] in
            self?.runReceiveLoop(api: api, generation: activeGeneration, requestedName: targetName)
        }
    }

    public func stop() {
        stateLock.lock()
        _generation &+= 1
        _isRunning = false
        _statusText = Self.isNDIRuntimeAvailable ? "Stopped" : Self.missingRuntimeStatus
        stateLock.unlock()
    }

    public func updateConfig(_ newConfig: VideoSourceConfig) {
        stateLock.lock()
        let oldName = resolvedTargetName(from: _config)
        let newName = resolvedTargetName(from: newConfig)
        let wasRunning = _isRunning
        _config = newConfig
        if !Self.isNDIRuntimeAvailable {
            _statusText = Self.missingRuntimeStatus
        }
        stateLock.unlock()

        if wasRunning && oldName != newName {
            start()
        }
    }

    public func latestImage() -> CIImage? {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _latestImage
    }

    // MARK: - Capture Loop

    private func resolvedTargetName(from cfg: VideoSourceConfig) -> String {
        if let ndi = cfg.ndiSourceName?.trimmingCharacters(in: .whitespacesAndNewlines), !ndi.isEmpty {
            return ndi
        }
        if let url = cfg.streamURL?.trimmingCharacters(in: .whitespacesAndNewlines), !url.isEmpty {
            return url
        }
        return ""
    }

    private func isGenerationActive(_ generation: UInt64) -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _isRunning && _generation == generation
    }

    private func setStatus(_ text: String, generation: UInt64) {
        stateLock.lock()
        if _generation == generation {
            _statusText = text
        }
        stateLock.unlock()
    }

    private func runReceiveLoop(api: NDIRuntimeAPI, generation: UInt64, requestedName: String) {
        var resolvedSourceName = requestedName
        var resolvedSourceURL = ""

        // If no explicit NDI source was chosen yet, try discovering the first available feed on the LAN.
        if resolvedSourceName.isEmpty {
            let discovered = Self.discoverNDISources(timeoutMs: 600)
            guard isGenerationActive(generation) else { return }
            if let first = discovered.first {
                resolvedSourceName = first.name
                resolvedSourceURL = first.urlAddress
            } else {
                setStatus("No NDI sources found on network", generation: generation)
                return
            }
        } else {
            // Optional quick lookup to enrich URL address if announced locally
            let discovered = Self.discoverNDISources(timeoutMs: 350)
            guard isGenerationActive(generation) else { return }
            if let exact = discovered.first(where: { $0.name == resolvedSourceName }) {
                resolvedSourceURL = exact.urlAddress
            }
        }

        let recvDescBuf = UnsafeMutableRawPointer.allocate(byteCount: 40, alignment: 8)
        defer { recvDescBuf.deallocate() }
        memset(recvDescBuf, 0, 40)
        recvDescBuf.storeBytes(of: NDILibRecvColorFormat.bgrxBGRA, toByteOffset: 16, as: Int32.self)
        recvDescBuf.storeBytes(of: NDILibRecvBandwidth.highest, toByteOffset: 20, as: Int32.self)
        recvDescBuf.storeBytes(of: UInt8(0), toByteOffset: 24, as: UInt8.self) // allow_video_fields = false

        let receiver: UnsafeMutableRawPointer? = "PrismCam Studio".withCString { recvNamePtr in
            recvDescBuf.storeBytes(of: Optional(recvNamePtr), toByteOffset: 32, as: UnsafePointer<CChar>?.self)
            return api.recvCreateV3(UnsafeRawPointer(recvDescBuf))
        }

        guard let recv = receiver else {
            setStatus("Failed to initialize NDI receiver", generation: generation)
            return
        }
        defer { api.recvDestroy(recv) }

        let sourceBuf = UnsafeMutableRawPointer.allocate(byteCount: 16, alignment: 8)
        defer { sourceBuf.deallocate() }
        memset(sourceBuf, 0, 16)

        resolvedSourceName.withCString { nameCStr in
            sourceBuf.storeBytes(of: Optional(nameCStr), toByteOffset: 0, as: UnsafePointer<CChar>?.self)
            if resolvedSourceURL.isEmpty {
                sourceBuf.storeBytes(of: UnsafePointer<CChar>?.none, toByteOffset: 8, as: UnsafePointer<CChar>?.self)
                api.recvConnect(recv, UnsafeRawPointer(sourceBuf))
            } else {
                resolvedSourceURL.withCString { urlCStr in
                    sourceBuf.storeBytes(of: Optional(urlCStr), toByteOffset: 8, as: UnsafePointer<CChar>?.self)
                    api.recvConnect(recv, UnsafeRawPointer(sourceBuf))
                }
            }
        }

        setStatus("Connected NDI · \(resolvedSourceName)", generation: generation)

        let videoFrameBuf = UnsafeMutableRawPointer.allocate(byteCount: 72, alignment: 8)
        defer { videoFrameBuf.deallocate() }

        var frameCount: UInt64 = 0
        while isGenerationActive(generation) {
            memset(videoFrameBuf, 0, 72)
            let frameType = api.recvCaptureV2(recv, videoFrameBuf, nil, nil, 150)

            switch frameType {
            case NDILibFrameType.video:
                let videoFrame = NDILibVideoFrameV2.decode(from: UnsafeRawPointer(videoFrameBuf))
                if let image = Self.makeCIImage(from: videoFrame) {
                    frameCount &+= 1
                    stateLock.lock()
                    if _generation == generation {
                        _latestImage = image
                        if frameCount == 1 || frameCount % 30 == 0 {
                            _statusText = "Live NDI · \(resolvedSourceName) (\(videoFrame.xres)×\(videoFrame.yres))"
                        }
                    }
                    stateLock.unlock()
                }
                api.recvFreeVideoV2(recv, UnsafeRawPointer(videoFrameBuf))

            case NDILibFrameType.error:
                setStatus("NDI connection interrupted · \(resolvedSourceName)", generation: generation)
                Thread.sleep(forTimeInterval: 0.25)

            default:
                // none (timeout), status change, etc. — continue polling until stopped
                break
            }
        }
    }

    // MARK: - Pixel Conversion (BGRA / BGRX / RGBA / RGBX -> CIImage)

    private static let sRGBColorSpace: CGColorSpace =
        CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()

    private static func makeCIImage(from frame: NDILibVideoFrameV2) -> CIImage? {
        let width = Int(frame.xres)
        let height = Int(frame.yres)
        guard width > 0, height > 0, width <= 16_384, height <= 16_384,
              let srcBase = frame.p_data else {
            return nil
        }

        let rawStride = Int(frame.line_stride_in_bytes)
        let absStride = rawStride == 0 ? (width * 4) : abs(rawStride)
        let rowBytes = width * 4
        guard absStride >= rowBytes else { return nil }

        let bitmapInfo: CGBitmapInfo
        switch frame.FourCC {
        case NDILibFourCC.bgra:
            bitmapInfo = CGBitmapInfo(rawValue: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.first.rawValue)
        case NDILibFourCC.bgrx:
            bitmapInfo = CGBitmapInfo(rawValue: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.noneSkipFirst.rawValue)
        case NDILibFourCC.rgba:
            bitmapInfo = CGBitmapInfo(rawValue: CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.last.rawValue)
        case NDILibFourCC.rgbx:
            bitmapInfo = CGBitmapInfo(rawValue: CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.noneSkipLast.rawValue)
        default:
            // Default to BGRX when color format is BGRX/BGRA
            bitmapInfo = CGBitmapInfo(rawValue: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.noneSkipFirst.rawValue)
        }

        // Copy frame memory into owned Data before calling NDIlib_recv_free_video_v2
        let totalBytes = rowBytes * height
        var pixelData = Data(count: totalBytes)
        pixelData.withUnsafeMutableBytes { dstRaw in
            guard let dstBase = dstRaw.baseAddress else { return }
            if rawStride >= 0 && absStride == rowBytes {
                memcpy(dstBase, srcBase, totalBytes)
            } else {
                for row in 0..<height {
                    let srcRowIndex = rawStride < 0 ? (height - 1 - row) : row
                    let srcRow = srcBase.advanced(by: srcRowIndex * absStride)
                    let dstRow = dstBase.advanced(by: row * rowBytes)
                    memcpy(dstRow, srcRow, rowBytes)
                }
            }
        }

        guard let provider = CGDataProvider(data: pixelData as CFData),
              let cgImage = CGImage(
                width: width,
                height: height,
                bitsPerComponent: 8,
                bitsPerPixel: 32,
                bytesPerRow: rowBytes,
                space: sRGBColorSpace,
                bitmapInfo: bitmapInfo,
                provider: provider,
                decode: nil,
                shouldInterpolate: false,
                intent: .defaultIntent
              ) else {
            return nil
        }

        return CIImage(cgImage: cgImage)
    }
}

// MARK: - NDI C ABI Structs & Dynamic Runtime Loader

private enum NDILibRecvColorFormat {
    static let bgrxBGRA: Int32 = 0
}

private enum NDILibRecvBandwidth {
    static let highest: Int32 = 100
}

private enum NDILibFrameType {
    static let none: Int32 = 0
    static let video: Int32 = 1
    static let audio: Int32 = 2
    static let metadata: Int32 = 3
    static let error: Int32 = 4
    static let statusChange: Int32 = 100
}

private enum NDILibFourCC {
    static let bgra: UInt32 = 0x41524742 // 'BGRA'
    static let bgrx: UInt32 = 0x58524742 // 'BGRX'
    static let rgba: UInt32 = 0x41424752 // 'RGBA'
    static let rgbx: UInt32 = 0x58424752 // 'RGBX'
}

private struct NDILibVideoFrameV2 {
    var xres: Int32 = 0
    var yres: Int32 = 0
    var FourCC: UInt32 = 0
    var frame_rate_N: Int32 = 0
    var frame_rate_D: Int32 = 0
    var picture_aspect_ratio: Float = 0
    var frame_format_type: Int32 = 0
    var timecode: Int64 = 0
    var p_data: UnsafeMutablePointer<UInt8>? = nil
    var line_stride_in_bytes: Int32 = 0
    var p_metadata: UnsafePointer<CChar>? = nil
    var timestamp: Int64 = 0

    static func decode(from raw: UnsafeRawPointer) -> NDILibVideoFrameV2 {
        NDILibVideoFrameV2(
            xres: raw.load(fromByteOffset: 0, as: Int32.self),
            yres: raw.load(fromByteOffset: 4, as: Int32.self),
            FourCC: raw.load(fromByteOffset: 8, as: UInt32.self),
            frame_rate_N: raw.load(fromByteOffset: 12, as: Int32.self),
            frame_rate_D: raw.load(fromByteOffset: 16, as: Int32.self),
            picture_aspect_ratio: raw.load(fromByteOffset: 20, as: Float.self),
            frame_format_type: raw.load(fromByteOffset: 24, as: Int32.self),
            timecode: raw.load(fromByteOffset: 32, as: Int64.self),
            p_data: raw.load(fromByteOffset: 40, as: UnsafeMutablePointer<UInt8>?.self),
            line_stride_in_bytes: raw.load(fromByteOffset: 48, as: Int32.self),
            p_metadata: raw.load(fromByteOffset: 56, as: UnsafePointer<CChar>?.self),
            timestamp: raw.load(fromByteOffset: 64, as: Int64.self)
        )
    }
}

private struct NDIRuntimeAPI {
    typealias InitializeFn = @convention(c) () -> Bool
    typealias DestroyFn = @convention(c) () -> Void
    typealias FindCreateV2Fn = @convention(c) (UnsafeRawPointer?) -> UnsafeMutableRawPointer?
    typealias FindDestroyFn = @convention(c) (UnsafeMutableRawPointer?) -> Void
    typealias FindWaitForSourcesFn = @convention(c) (UnsafeMutableRawPointer?, UInt32) -> Bool
    typealias FindGetCurrentSourcesFn = @convention(c) (UnsafeMutableRawPointer?, UnsafeMutablePointer<UInt32>?) -> UnsafeRawPointer?
    typealias RecvCreateV3Fn = @convention(c) (UnsafeRawPointer?) -> UnsafeMutableRawPointer?
    typealias RecvDestroyFn = @convention(c) (UnsafeMutableRawPointer?) -> Void
    typealias RecvConnectFn = @convention(c) (UnsafeMutableRawPointer?, UnsafeRawPointer?) -> Void
    typealias RecvCaptureV2Fn = @convention(c) (
        UnsafeMutableRawPointer?,
        UnsafeMutableRawPointer?,
        UnsafeMutableRawPointer?,
        UnsafeMutableRawPointer?,
        UInt32
    ) -> Int32
    typealias RecvFreeVideoV2Fn = @convention(c) (UnsafeMutableRawPointer?, UnsafeRawPointer?) -> Void

    let initialize: InitializeFn
    let destroy: DestroyFn
    let findCreateV2: FindCreateV2Fn
    let findDestroy: FindDestroyFn
    let findWaitForSources: FindWaitForSourcesFn
    let findGetCurrentSources: FindGetCurrentSourcesFn
    let recvCreateV3: RecvCreateV3Fn
    let recvDestroy: RecvDestroyFn
    let recvConnect: RecvConnectFn
    let recvCaptureV2: RecvCaptureV2Fn
    let recvFreeVideoV2: RecvFreeVideoV2Fn
}

private final class NDIRuntimeLibrary {
    static let shared = NDIRuntimeLibrary()

    let handle: UnsafeMutableRawPointer?
    let api: NDIRuntimeAPI?
    let loadedPath: String?

    var isAvailable: Bool { api != nil }

    private init() {
        // Only search root-owned system NDI directories; never honor untrusted env vars or user-writable folders.
        let candidatePaths = NDISourceProvider.runtimeSearchPaths

        var openedHandle: UnsafeMutableRawPointer?
        var resolvedPath: String?
        var resolvedAPI: NDIRuntimeAPI?

        for path in candidatePaths {
            var st = stat()
            guard lstat(path, &st) == 0,
                  (st.st_mode & S_IFMT) == S_IFREG,
                  st.st_uid == 0,
                  (st.st_mode & (S_IWGRP | S_IWOTH)) == 0 else { continue }
            guard let dlHandle = dlopen(path, RTLD_LAZY | RTLD_LOCAL) else { continue }

            if let loaded = Self.bindSymbols(handle: dlHandle), loaded.initialize() {
                openedHandle = dlHandle
                resolvedPath = path
                resolvedAPI = loaded
                break
            } else {
                dlclose(dlHandle)
            }
        }

        self.handle = openedHandle
        self.loadedPath = resolvedPath
        self.api = resolvedAPI
    }

    private static func bindSymbols(handle: UnsafeMutableRawPointer) -> NDIRuntimeAPI? {
        func load<T>(_ symbol: String, as type: T.Type) -> T? {
            guard let ptr = dlsym(handle, symbol) else { return nil }
            return unsafeBitCast(ptr, to: T.self)
        }

        guard let initialize = load("NDIlib_initialize", as: NDIRuntimeAPI.InitializeFn.self),
              let destroy = load("NDIlib_destroy", as: NDIRuntimeAPI.DestroyFn.self),
              let findCreateV2 = load("NDIlib_find_create_v2", as: NDIRuntimeAPI.FindCreateV2Fn.self),
              let findDestroy = load("NDIlib_find_destroy", as: NDIRuntimeAPI.FindDestroyFn.self),
              let findWaitForSources = load("NDIlib_find_wait_for_sources", as: NDIRuntimeAPI.FindWaitForSourcesFn.self),
              let findGetCurrentSources = load("NDIlib_find_get_current_sources", as: NDIRuntimeAPI.FindGetCurrentSourcesFn.self),
              let recvCreateV3 = load("NDIlib_recv_create_v3", as: NDIRuntimeAPI.RecvCreateV3Fn.self),
              let recvDestroy = load("NDIlib_recv_destroy", as: NDIRuntimeAPI.RecvDestroyFn.self),
              let recvConnect = load("NDIlib_recv_connect", as: NDIRuntimeAPI.RecvConnectFn.self),
              let recvCaptureV2 = load("NDIlib_recv_capture_v2", as: NDIRuntimeAPI.RecvCaptureV2Fn.self),
              let recvFreeVideoV2 = load("NDIlib_recv_free_video_v2", as: NDIRuntimeAPI.RecvFreeVideoV2Fn.self) else {
            return nil
        }

        return NDIRuntimeAPI(
            initialize: initialize,
            destroy: destroy,
            findCreateV2: findCreateV2,
            findDestroy: findDestroy,
            findWaitForSources: findWaitForSources,
            findGetCurrentSources: findGetCurrentSources,
            recvCreateV3: recvCreateV3,
            recvDestroy: recvDestroy,
            recvConnect: recvConnect,
            recvCaptureV2: recvCaptureV2,
            recvFreeVideoV2: recvFreeVideoV2
        )
    }
}
