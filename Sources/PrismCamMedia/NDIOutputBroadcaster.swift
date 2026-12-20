import Foundation
import CoreVideo
import Darwin

// MARK: - NewTek NDI® v5/v6 C ABI Structs

/// Standard NewTek NDI® v5/v6 C ABI sender configuration struct (`NDIlib_send_create_t`).
public struct NDIlib_send_create_t {
    public var p_ndi_name: UnsafePointer<CChar>?
    public var p_groups: UnsafePointer<CChar>?
    public var clock_video: Bool
    public var clock_audio: Bool

    public init(
        p_ndi_name: UnsafePointer<CChar>? = nil,
        p_groups: UnsafePointer<CChar>? = nil,
        clock_video: Bool = false,
        clock_audio: Bool = false
    ) {
        self.p_ndi_name = p_ndi_name
        self.p_groups = p_groups
        self.clock_video = clock_video
        self.clock_audio = clock_audio
    }
}

/// Standard NewTek NDI® v5/v6 C ABI video frame struct (`NDIlib_video_frame_v2_t`).
/// Matches the 64-bit Apple Silicon (`arm64`) C struct layout byte-for-byte.
public struct NDIlib_video_frame_v2_t {
    public var xres: Int32
    public var yres: Int32
    public var FourCC: UInt32
    public var frame_rate_N: Int32
    public var frame_rate_D: Int32
    public var picture_aspect_ratio: Float
    public var frame_format_type: Int32
    public var timecode: Int64
    public var p_data: UnsafeMutablePointer<UInt8>?
    public var line_stride_in_bytes: Int32
    public var p_metadata: UnsafePointer<CChar>?
    public var timestamp: Int64

    public init(
        xres: Int32 = 0,
        yres: Int32 = 0,
        FourCC: UInt32 = NDIOutputBroadcaster.fourCCBGRA,
        frame_rate_N: Int32 = 30_000,
        frame_rate_D: Int32 = 1_000,
        picture_aspect_ratio: Float = 0,
        frame_format_type: Int32 = NDIOutputBroadcaster.frameFormatProgressive,
        timecode: Int64 = NDIOutputBroadcaster.timecodeSynthesize,
        p_data: UnsafeMutablePointer<UInt8>? = nil,
        line_stride_in_bytes: Int32 = 0,
        p_metadata: UnsafePointer<CChar>? = nil,
        timestamp: Int64 = 0
    ) {
        self.xres = xres
        self.yres = yres
        self.FourCC = FourCC
        self.frame_rate_N = frame_rate_N
        self.frame_rate_D = frame_rate_D
        self.picture_aspect_ratio = picture_aspect_ratio
        self.frame_format_type = frame_format_type
        self.timecode = timecode
        self.p_data = p_data
        self.line_stride_in_bytes = line_stride_in_bytes
        self.p_metadata = p_metadata
        self.timestamp = timestamp
    }
}

// MARK: - Dynamic NDI Runtime Loader

private final class NDIRuntimeLibrary: @unchecked Sendable {
    typealias InitializeFn = @convention(c) () -> Bool
    typealias SendCreateFn = @convention(c) (UnsafeRawPointer?) -> UnsafeMutableRawPointer?
    typealias SendVideoV2Fn = @convention(c) (UnsafeMutableRawPointer?, UnsafeRawPointer?) -> Void
    typealias SendDestroyFn = @convention(c) (UnsafeMutableRawPointer?) -> Void
    typealias GetNoConnectionsFn = @convention(c) (UnsafeMutableRawPointer?, UInt32) -> Int32

    let libraryPath: String
    private let handle: UnsafeMutableRawPointer

    let initialize: InitializeFn
    let sendCreate: SendCreateFn
    let sendVideoV2: SendVideoV2Fn
    let sendDestroy: SendDestroyFn
    let getNoConnections: GetNoConnectionsFn?

    init?(path: String) {
        var st = stat()
        guard lstat(path, &st) == 0,
              (st.st_mode & S_IFMT) == S_IFREG,
              st.st_uid == 0,
              (st.st_mode & (S_IWGRP | S_IWOTH)) == 0,
              let dlHandle = dlopen(path, RTLD_NOW | RTLD_LOCAL) else {
            return nil
        }

        guard let initSym = dlsym(dlHandle, "NDIlib_initialize"),
              let createSym = dlsym(dlHandle, "NDIlib_send_create"),
              let sendVideoSym = dlsym(dlHandle, "NDIlib_send_send_video_v2"),
              let destroySym = dlsym(dlHandle, "NDIlib_send_destroy") else {
            dlclose(dlHandle)
            return nil
        }

        let initFn = unsafeBitCast(initSym, to: InitializeFn.self)
        guard initFn() else {
            dlclose(dlHandle)
            return nil
        }

        self.libraryPath = path
        self.handle = dlHandle
        self.initialize = initFn
        self.sendCreate = unsafeBitCast(createSym, to: SendCreateFn.self)
        self.sendVideoV2 = unsafeBitCast(sendVideoSym, to: SendVideoV2Fn.self)
        self.sendDestroy = unsafeBitCast(destroySym, to: SendDestroyFn.self)
        if let connSym = dlsym(dlHandle, "NDIlib_send_get_no_connections") {
            self.getNoConnections = unsafeBitCast(connSym, to: GetNoConnectionsFn.self)
        } else {
            self.getNoConnections = nil
        }
    }
}

// MARK: - NDI Output Broadcaster

/// Clean-room dynamic NewTek NDI® v5/v6 network video broadcaster.
/// Dynamically loads the user-installed `libndi.dylib` runtime at runtime via `dlopen`/`dlsym`
/// with zero bundled proprietary binaries, streaming live `32BGRA` `CVPixelBuffer` frames
/// to NDI receivers across the local network.
public final class NDIOutputBroadcaster: @unchecked Sendable {

    /// Standard NDI FourCC code for 32-bit BGRA (`'B' | 'G'<<8 | 'R'<<16 | 'A'<<24`).
    public static let fourCCBGRA: UInt32 = 0x41524742

    /// Standard NDI progressive scan frame format (`NDIlib_frame_format_type_progressive`).
    public static let frameFormatProgressive: Int32 = 1

    /// Standard NDI synthesized timecode sentinel (`NDIlib_send_timecode_synthesize = INT64_MAX`).
    public static let timecodeSynthesize: Int64 = Int64.max

    /// Root-owned macOS system installation paths for the official NewTek NDI® v5/v6 Runtime library.
    public static let defaultLibrarySearchPaths: [String] = [
        "/Library/NDI SDK for Apple/lib/macOS/libndi.dylib",
        "/Library/Application Support/NDI/libndi.dylib"
    ]

    private static let runtimeLock = NSLock()
    private static var cachedRuntime: NDIRuntimeLibrary?

    /// Returns `true` if a compatible NewTek NDI® v5/v6 Runtime (`libndi.dylib`) is installed and loadable.
    public static var isRuntimeAvailable: Bool {
        loadRuntimeIfAvailable() != nil
    }

    private static func loadRuntimeIfAvailable() -> NDIRuntimeLibrary? {
        runtimeLock.lock()
        defer { runtimeLock.unlock() }

        if let existing = cachedRuntime {
            return existing
        }

        // Only search root-owned system locations; never honor untrusted environment variables or user-writable folders.
        for path in defaultLibrarySearchPaths {
            if let loaded = NDIRuntimeLibrary(path: path) {
                cachedRuntime = loaded
                return loaded
            }
        }
        return nil
    }

    // MARK: - Public Properties

    /// Whether an NDI sender instance is currently active and broadcasting frames.
    public var isSending: Bool {
        stateLock.withLock { _isSending }
    }

    /// Human-readable status summary for UI badges and studio telemetry.
    public var statusText: String {
        stateLock.withLock { _statusText }
    }

    /// Total number of video frames submitted during the current NDI broadcast session.
    public var framesSentCount: Int64 {
        stateLock.withLock { _framesSentCount }
    }

    /// Active NDI stream name when broadcasting, or `nil` when stopped.
    public var activeStreamName: String? {
        stateLock.withLock { _activeStreamName }
    }

    // MARK: - Private State

    private let stateLock = NSLock()
    private let sendQueue = DispatchQueue(label: "com.prismcam.ndi.output", qos: .userInitiated)

    private var _isSending: Bool = false
    private var _isPushingFrame: Bool = false
    private var _statusText: String
    private var _framesSentCount: Int64 = 0
    private var _activeStreamName: String?
    private var _targetFPS: Int = 30
    private var senderInstance: UnsafeMutableRawPointer?
    private var activeRuntime: NDIRuntimeLibrary?

    // MARK: - Lifecycle

    public init() {
        self._statusText = Self.isRuntimeAvailable
            ? "NDI Ready (Idle)"
            : "NDI Runtime Not Installed"
    }

    deinit {
        stop()
    }

    // MARK: - Broadcast Control

    /// Starts an NDI® network video broadcast advertised under `name` at `fps` frames per second.
    /// Gracefully reports unavailability if `libndi.dylib` is not installed.
    public func start(name: String, fps: Int) {
        stop()

        let sanitizedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveName = sanitizedName.isEmpty ? "PrismCam Studio" : sanitizedName
        let effectiveFPS = max(1, min(120, fps))

        guard let runtime = Self.loadRuntimeIfAvailable() else {
            stateLock.withLock {
                _isSending = false
                _activeStreamName = nil
                _statusText = "NDI Runtime Not Installed"
            }
            return
        }

        let createdInstance: UnsafeMutableRawPointer? = effectiveName.withCString { cName in
            var settings = NDIlib_send_create_t(
                p_ndi_name: cName,
                p_groups: nil,
                clock_video: false,
                clock_audio: false
            )
            return withUnsafePointer(to: &settings) { ptr in
                runtime.sendCreate(UnsafeRawPointer(ptr))
            }
        }

        guard let instance = createdInstance else {
            stateLock.withLock {
                _isSending = false
                _activeStreamName = nil
                _statusText = "NDI Sender Initialization Failed"
            }
            return
        }

        stateLock.withLock {
            self.activeRuntime = runtime
            self.senderInstance = instance
            self._isSending = true
            self._isPushingFrame = false
            self._activeStreamName = effectiveName
            self._targetFPS = effectiveFPS
            self._framesSentCount = 0
            self._statusText = "NDI Live: \(effectiveName)"
        }
    }

    /// Pushes a `32BGRA` `CVPixelBuffer` asynchronously to the active NDI® sender.
    /// Drops frames cleanly when the sender queue is busy so the studio render loop never stalls.
    public func pushFrame(_ pixelBuffer: CVPixelBuffer, fps: Int) {
        let context: (instance: UnsafeMutableRawPointer, runtime: NDIRuntimeLibrary, fps: Int, name: String)? =
            stateLock.withLock {
                guard _isSending, !_isPushingFrame,
                      let instance = senderInstance,
                      let runtime = activeRuntime else {
                    return nil
                }
                _isPushingFrame = true
                let effectiveFPS = fps > 0 ? max(1, min(120, fps)) : _targetFPS
                return (instance, runtime, effectiveFPS, _activeStreamName ?? "PrismCam Studio")
            }

        guard let ctx = context else { return }

        sendQueue.async { [weak self] in
            guard let self else { return }
            defer {
                self.stateLock.withLock { self._isPushingFrame = false }
            }
            self.transmitPixelBuffer(
                pixelBuffer,
                instance: ctx.instance,
                runtime: ctx.runtime,
                fps: ctx.fps,
                name: ctx.name
            )
        }
    }

    private func transmitPixelBuffer(
        _ pixelBuffer: CVPixelBuffer,
        instance: UnsafeMutableRawPointer,
        runtime: NDIRuntimeLibrary,
        fps: Int,
        name: String
    ) {
        let stillValid: Bool = stateLock.withLock {
            self._isSending && self.senderInstance == instance
        }
        guard stillValid else { return }

        guard CVPixelBufferGetPixelFormatType(pixelBuffer) == kCVPixelFormatType_32BGRA else {
            return
        }

        let width = CVPixelBufferGetWidth(pixelBuffer)
        let height = CVPixelBufferGetHeight(pixelBuffer)
        guard width > 0, height > 0 else { return }

        let lockResult = CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
        guard lockResult == kCVReturnSuccess else { return }
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }

        guard let baseAddress = CVPixelBufferGetBaseAddress(pixelBuffer) else { return }
        let bytesPerRow = CVPixelBufferGetBytesPerRow(pixelBuffer)

        var frame = NDIlib_video_frame_v2_t(
            xres: Int32(width),
            yres: Int32(height),
            FourCC: Self.fourCCBGRA,
            frame_rate_N: Int32(fps * 1_000),
            frame_rate_D: 1_000,
            picture_aspect_ratio: Float(width) / Float(height),
            frame_format_type: Self.frameFormatProgressive,
            timecode: Self.timecodeSynthesize,
            p_data: baseAddress.assumingMemoryBound(to: UInt8.self),
            line_stride_in_bytes: Int32(bytesPerRow),
            p_metadata: nil,
            timestamp: 0
        )

        withUnsafePointer(to: &frame) { ptr in
            runtime.sendVideoV2(instance, UnsafeRawPointer(ptr))
        }

        let updatedCount: Int64 = stateLock.withLock {
            self._framesSentCount += 1
            return self._framesSentCount
        }

        if updatedCount == 1 || updatedCount % 60 == 0,
           let getConns = runtime.getNoConnections {
            let receivers = max(0, Int(getConns(instance, 0)))
            stateLock.withLock {
                guard self._isSending && self.senderInstance == instance else { return }
                if receivers > 0 {
                    let suffix = receivers == 1 ? "receiver" : "receivers"
                    self._statusText = "NDI Live: \(name) (\(receivers) \(suffix))"
                } else {
                    self._statusText = "NDI Live: \(name)"
                }
            }
        }
    }

    /// Stops broadcasting and destroys the active NDI® sender instance cleanly after any in-flight frame finishes.
    public func stop() {
        let idleStatus = Self.isRuntimeAvailable
            ? "NDI Ready (Idle)"
            : "NDI Runtime Not Installed"

        let teardown: (instance: UnsafeMutableRawPointer, runtime: NDIRuntimeLibrary)? = stateLock.withLock {
            let previous: (UnsafeMutableRawPointer, NDIRuntimeLibrary)?
            if let inst = senderInstance, let rt = activeRuntime {
                previous = (inst, rt)
            } else {
                previous = nil
            }
            senderInstance = nil
            activeRuntime = nil
            _isSending = false
            _activeStreamName = nil
            _statusText = idleStatus
            return previous
        }

        guard let pair = teardown else { return }

        // Destroy strictly on sendQueue after any in-flight sendVideoV2 completes; do not capture self (deinit-safe).
        sendQueue.async {
            pair.runtime.sendDestroy(pair.instance)
        }
    }
}
