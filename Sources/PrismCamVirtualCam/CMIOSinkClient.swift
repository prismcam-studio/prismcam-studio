import Foundation
import CoreMediaIO
import CoreMedia
import CoreVideo
import os.log

/// Zero-copy CoreMediaIO Sink Stream client running inside PrismCam Studio.app.
/// Discovers the `PrismCam Studio Virtual Camera` CMIOExtension device, opens its
/// `.sink` stream (`kCMIOStreamPropertyDirection == 0`), and enqueues IOSurface-backed
/// `CMSampleBuffer`s directly across the macOS kernel boundary into `_cmiodalassistants`.
public final class CMIOSinkClient {
    private static let logger = Logger(subsystem: "dev.aimickyj.prismcam", category: "CMIOSinkClient")

    private static let unknownID: CMIOObjectID = CMIOObjectID(kCMIOObjectUnknown)
    /// Custom CMIO device property FourCC `'prsc'` exposed by PrismCam Camera Extension v5+
    /// reporting active external consumer count (`"0"`, `"1"`, ...).
    private static let activeClientsSelector: CMIOObjectPropertySelector = 0x70727363

    private let lock = NSLock()
    private var deviceID: CMIODeviceID = CMIOSinkClient.unknownID
    private var sinkStreamID: CMIOStreamID = CMIOSinkClient.unknownID
    private var sourceStreamID: CMIOStreamID = CMIOSinkClient.unknownID
    private var bufferQueue: CMSimpleQueue?
    private var isStreamStarted: Bool = false
    private var lastConnectAttemptNanos: UInt64 = 0
    private var lastClientQueryNanos: UInt64 = 0
    private var cachedHasActiveClients: Bool = true
    private var lastFormatQueryNanos: UInt64 = 0
    private var cachedConsumerDims: (width: Int, height: Int)? = nil
    private var _supportsNV12Sink: Bool = false
    private var sentFrameCount: UInt64 = 0
    private var cachedFormatDesc: CMFormatDescription?
    private var cachedFormatWidth: Int = 0
    private var cachedFormatHeight: Int = 0
    private var cachedFormatType: OSType = 0
    public var onDisconnected: (() -> Void)?

    /// Returns `true` when external apps (Zoom, Chrome, Teams, OBS) are actively pulling frames
    /// from `PrismCam Studio Virtual Camera`, or `true` as a safe fallback on extension v4.
    /// Polls at most once per 0.35s so zero-idle host gating costs <10 microseconds/sec.
    public var hasActiveExternalClients: Bool {
        let now = DispatchTime.now().uptimeNanoseconds
        lock.lock()
        let dev = deviceID
        let lastQuery = lastClientQueryNanos
        let cached = cachedHasActiveClients
        if dev == Self.unknownID || (now &- lastQuery) < 350_000_000 {
            lock.unlock()
            return cached
        }
        lastClientQueryNanos = now
        lock.unlock()

        let active: Bool
        if let countStr = Self.copyStringProperty(objectID: dev, selector: Self.activeClientsSelector),
           let count = Int(countStr.trimmingCharacters(in: .whitespacesAndNewlines)) {
            active = count > 0
        } else {
            // Backward-compatible fallback for v4 extension (property not exposed -> keep streaming)
            active = true
        }

        lock.lock()
        cachedHasActiveClients = active
        lock.unlock()
        return active
    }

    /// Active negotiated output dimensions on the PrismCam Virtual Camera source stream
    /// (works on both v4 and v5+ extensions via standard CoreMediaIO `kCMIOStreamPropertyFormatDescription`).
    /// Polls at most once per 0.5s so per-frame overhead is ~0 microseconds.
    public var activeConsumerDimensions: (width: Int, height: Int)? {
        let now = DispatchTime.now().uptimeNanoseconds
        lock.lock()
        let srcID = sourceStreamID
        let lastQuery = lastFormatQueryNanos
        let cached = cachedConsumerDims
        if srcID == Self.unknownID || (now &- lastQuery) < 500_000_000 {
            lock.unlock()
            return cached
        }
        lastFormatQueryNanos = now
        lock.unlock()

        let dims = Self.queryActiveFormatDimensions(streamID: srcID)
        lock.lock()
        cachedConsumerDims = dims
        lock.unlock()
        return dims
    }

    public var isConnected: Bool {
        lock.lock()
        defer { lock.unlock() }
        return isStreamStarted && bufferQueue != nil
    }

    /// True when the active CoreMediaIO Camera Extension advertises `420v` (NV12) on its sink stream.
    /// Safely returns `false` for v4 extensions so existing installs stay 100% uninterrupted on `32BGRA`.
    public var supportsNV12Sink: Bool {
        lock.lock()
        defer { lock.unlock() }
        return isStreamStarted && _supportsNV12Sink
    }

    public var framesEnqueued: UInt64 {
        lock.lock()
        defer { lock.unlock() }
        return sentFrameCount
    }

    public init() {}

    deinit {
        disconnect()
    }

    /// Attempts to connect to the `PrismCam Studio Virtual Camera` CoreMediaIO sink stream.
    @discardableResult
    public func connectIfNeeded() -> Bool {
        lock.lock()
        if isStreamStarted && bufferQueue != nil {
            lock.unlock()
            return true
        }
        let now = DispatchTime.now().uptimeNanoseconds
        if now &- lastConnectAttemptNanos < 1_000_000_000 {
            lock.unlock()
            return false
        }
        lastConnectAttemptNanos = now
        lock.unlock()

        guard let foundDeviceID = Self.findPrismCamDeviceID() else {
            return false
        }
        guard let foundSinkID = Self.findSinkStreamID(for: foundDeviceID) else {
            return false
        }

        var queueUnmanaged: Unmanaged<CMSimpleQueue>?
        let queueStatus = CMIOStreamCopyBufferQueue(
            foundSinkID,
            { _, _, _ in },
            nil,
            &queueUnmanaged
        )
        guard queueStatus == kCMIOHardwareNoError, let queue = queueUnmanaged?.takeRetainedValue() else {
            Self.logger.error("CMIOStreamCopyBufferQueue failed with status \(queueStatus)")
            return false
        }

        let startStatus = CMIODeviceStartStream(foundDeviceID, foundSinkID)
        guard startStatus == kCMIOHardwareNoError else {
            Self.logger.error("CMIODeviceStartStream failed with status \(startStatus)")
            return false
        }

        let foundSourceID = Self.findStreamID(for: foundDeviceID, direction: 1) ?? Self.unknownID
        let initialConsumerDims = (foundSourceID != Self.unknownID)
            ? Self.queryActiveFormatDimensions(streamID: foundSourceID)
            : nil
        let nv12Supported = Self.streamSupportsPixelFormat(
            streamID: foundSinkID,
            pixelFormat: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        )

        lock.lock()
        deviceID = foundDeviceID
        sinkStreamID = foundSinkID
        sourceStreamID = foundSourceID
        bufferQueue = queue
        isStreamStarted = true
        _supportsNV12Sink = nv12Supported
        cachedConsumerDims = initialConsumerDims
        lastFormatQueryNanos = DispatchTime.now().uptimeNanoseconds
        lock.unlock()

        Self.logger.info("Connected zero-copy CMIO Sink Stream (device=\(foundDeviceID), sink=\(foundSinkID), nv12=\(nv12Supported))")
        return true
    }

    /// Stops and releases the active CoreMediaIO sink stream connection.
    public func disconnect() {
        lock.lock()
        let dev = deviceID
        let sink = sinkStreamID
        let wasStarted = isStreamStarted
        deviceID = Self.unknownID
        sinkStreamID = Self.unknownID
        sourceStreamID = Self.unknownID
        bufferQueue = nil
        isStreamStarted = false
        _supportsNV12Sink = false
        cachedConsumerDims = nil
        lock.unlock()

        if wasStarted && dev != Self.unknownID && sink != Self.unknownID {
            _ = CMIODeviceStopStream(dev, sink)
        }
        if wasStarted {
            onDisconnected?()
        }
    }

    /// Enqueues a BGRA `CVPixelBuffer` directly into the CMIOExtension's sink buffer queue.
    @discardableResult
    public func enqueue(pixelBuffer: CVPixelBuffer, fps: Int = 30) -> Bool {
        if !connectIfNeeded() {
            return false
        }

        lock.lock()
        guard let queue = bufferQueue, isStreamStarted else {
            lock.unlock()
            return false
        }

        // Backpressure guard: drop frame instead of overflowing if extension hasn't drained yet.
        let count = CMSimpleQueueGetCount(queue)
        let capacity = CMSimpleQueueGetCapacity(queue)
        if capacity > 0 && count >= capacity {
            lock.unlock()
            return true
        }

        let w = CVPixelBufferGetWidth(pixelBuffer)
        let h = CVPixelBufferGetHeight(pixelBuffer)
        let fmt = CVPixelBufferGetPixelFormatType(pixelBuffer)
        let validDesc: CMFormatDescription
        if let cached = cachedFormatDesc, cachedFormatWidth == w, cachedFormatHeight == h, cachedFormatType == fmt {
            validDesc = cached
        } else {
            var formatDesc: CMFormatDescription?
            let descStatus = CMVideoFormatDescriptionCreateForImageBuffer(
                allocator: kCFAllocatorDefault,
                imageBuffer: pixelBuffer,
                formatDescriptionOut: &formatDesc
            )
            guard descStatus == noErr, let created = formatDesc else {
                lock.unlock()
                return false
            }
            cachedFormatDesc = created
            cachedFormatWidth = w
            cachedFormatHeight = h
            cachedFormatType = fmt
            validDesc = created
        }

        let now = CMClockGetTime(CMClockGetHostTimeClock())
        var timing = CMSampleTimingInfo(
            duration: CMTime(value: 1, timescale: CMTimeScale(max(15, min(60, fps)))),
            presentationTimeStamp: now,
            decodeTimeStamp: .invalid
        )

        var sampleBuffer: CMSampleBuffer?
        let sbStatus = CMSampleBufferCreateReadyWithImageBuffer(
            allocator: kCFAllocatorDefault,
            imageBuffer: pixelBuffer,
            formatDescription: validDesc,
            sampleTiming: &timing,
            sampleBufferOut: &sampleBuffer
        )
        guard sbStatus == noErr, let validSB = sampleBuffer else {
            lock.unlock()
            return false
        }

        // CoreMediaIO sink queues expect a +1 retained CMSampleBuffer reference.
        let retainedPtr = Unmanaged.passRetained(validSB).toOpaque()
        let enqueueStatus = CMSimpleQueueEnqueue(queue, element: retainedPtr)
        if enqueueStatus == noErr {
            sentFrameCount &+= 1
            lock.unlock()
            return true
        } else {
            // Release on failure so we never leak.
            Unmanaged<CMSampleBuffer>.fromOpaque(retainedPtr).release()
            lock.unlock()
            // Reconnect next interval if extension restarted or stream invalidated.
            disconnect()
            return false
        }
    }

    // MARK: - CoreMediaIO C API Discovery Helpers

    private static func findPrismCamDeviceID() -> CMIODeviceID? {
        var addr = CMIOObjectPropertyAddress(
            mSelector: CMIOObjectPropertySelector(kCMIOHardwarePropertyDevices),
            mScope: CMIOObjectPropertyScope(kCMIOObjectPropertyScopeGlobal),
            mElement: CMIOObjectPropertyElement(kCMIOObjectPropertyElementMain)
        )
        var dataSize: UInt32 = 0
        guard CMIOObjectGetPropertyDataSize(CMIOObjectID(kCMIOObjectSystemObject), &addr, 0, nil, &dataSize) == kCMIOHardwareNoError,
              dataSize >= MemoryLayout<CMIODeviceID>.size else {
            return nil
        }

        let count = Int(dataSize) / MemoryLayout<CMIODeviceID>.size
        var devices = [CMIODeviceID](repeating: Self.unknownID, count: count)
        var usedSize: UInt32 = 0
        guard CMIOObjectGetPropertyData(CMIOObjectID(kCMIOObjectSystemObject), &addr, 0, nil, dataSize, &usedSize, &devices) == kCMIOHardwareNoError else {
            return nil
        }

        let targetUID = PrismCamVirtualCameraConstants.deviceUUID.uuidString
        let targetModel = PrismCamVirtualCameraConstants.modelID
        let targetName = PrismCamVirtualCameraConstants.localizedDeviceName

        for dev in devices {
            if let uid = copyStringProperty(objectID: dev, selector: CMIOObjectPropertySelector(kCMIODevicePropertyDeviceUID)),
               uid.caseInsensitiveCompare(targetUID) == .orderedSame {
                return dev
            }
            if let model = copyStringProperty(objectID: dev, selector: CMIOObjectPropertySelector(kCMIODevicePropertyModelUID)),
               model == targetModel {
                return dev
            }
            if let name = copyStringProperty(objectID: dev, selector: CMIOObjectPropertySelector(kCMIOObjectPropertyName)),
               name == targetName {
                return dev
            }
        }
        return nil
    }

    private static func findSinkStreamID(for deviceID: CMIODeviceID) -> CMIOStreamID? {
        findStreamID(for: deviceID, direction: 0)
    }

    /// Finds the stream with the given CMIO direction (`0` = output/sink, `1` = input/source).
    private static func findStreamID(for deviceID: CMIODeviceID, direction targetDirection: UInt32) -> CMIOStreamID? {
        var addr = CMIOObjectPropertyAddress(
            mSelector: CMIOObjectPropertySelector(kCMIODevicePropertyStreams),
            mScope: CMIOObjectPropertyScope(kCMIOObjectPropertyScopeGlobal),
            mElement: CMIOObjectPropertyElement(kCMIOObjectPropertyElementMain)
        )
        var dataSize: UInt32 = 0
        guard CMIOObjectGetPropertyDataSize(deviceID, &addr, 0, nil, &dataSize) == kCMIOHardwareNoError,
              dataSize >= MemoryLayout<CMIOStreamID>.size else {
            return nil
        }

        let count = Int(dataSize) / MemoryLayout<CMIOStreamID>.size
        var streams = [CMIOStreamID](repeating: Self.unknownID, count: count)
        var usedSize: UInt32 = 0
        guard CMIOObjectGetPropertyData(deviceID, &addr, 0, nil, dataSize, &usedSize, &streams) == kCMIOHardwareNoError else {
            return nil
        }

        for stream in streams {
            var dirAddr = CMIOObjectPropertyAddress(
                mSelector: CMIOObjectPropertySelector(kCMIOStreamPropertyDirection),
                mScope: CMIOObjectPropertyScope(kCMIOObjectPropertyScopeGlobal),
                mElement: CMIOObjectPropertyElement(kCMIOObjectPropertyElementMain)
            )
            var direction: UInt32 = 1
            var dirUsed: UInt32 = 0
            let status = CMIOObjectGetPropertyData(
                stream,
                &dirAddr,
                0,
                nil,
                UInt32(MemoryLayout<UInt32>.size),
                &dirUsed,
                &direction
            )
            if status == kCMIOHardwareNoError && direction == targetDirection {
                return stream
            }
        }
        return nil
    }

    private static func queryActiveFormatDimensions(streamID: CMIOStreamID) -> (width: Int, height: Int)? {
        var addr = CMIOObjectPropertyAddress(
            mSelector: CMIOObjectPropertySelector(kCMIOStreamPropertyFormatDescription),
            mScope: CMIOObjectPropertyScope(kCMIOObjectPropertyScopeGlobal),
            mElement: CMIOObjectPropertyElement(kCMIOObjectPropertyElementMain)
        )
        var value: Unmanaged<CMFormatDescription>?
        var usedSize: UInt32 = 0
        let status = CMIOObjectGetPropertyData(
            streamID,
            &addr,
            0,
            nil,
            UInt32(MemoryLayout<Unmanaged<CMFormatDescription>?>.size),
            &usedSize,
            &value
        )
        guard status == kCMIOHardwareNoError, let desc = value?.takeRetainedValue() else {
            return nil
        }
        let dims = CMVideoFormatDescriptionGetDimensions(desc)
        guard dims.width > 0, dims.height > 0 else { return nil }
        return (Int(dims.width), Int(dims.height))
    }

    private static func copyStringProperty(objectID: CMIOObjectID, selector: CMIOObjectPropertySelector) -> String? {
        var addr = CMIOObjectPropertyAddress(
            mSelector: selector,
            mScope: CMIOObjectPropertyScope(kCMIOObjectPropertyScopeGlobal),
            mElement: CMIOObjectPropertyElement(kCMIOObjectPropertyElementMain)
        )
        var value: Unmanaged<CFString>?
        var usedSize: UInt32 = 0
        let status = CMIOObjectGetPropertyData(
            objectID,
            &addr,
            0,
            nil,
            UInt32(MemoryLayout<Unmanaged<CFString>?>.size),
            &usedSize,
            &value
        )
        guard status == kCMIOHardwareNoError, let cfStr = value?.takeRetainedValue() else {
            return nil
        }
        return cfStr as String
    }

    private static func streamSupportsPixelFormat(streamID: CMIOStreamID, pixelFormat: OSType) -> Bool {
        var addr = CMIOObjectPropertyAddress(
            mSelector: CMIOObjectPropertySelector(kCMIOStreamPropertyFormatDescriptions),
            mScope: CMIOObjectPropertyScope(kCMIOObjectPropertyScopeGlobal),
            mElement: CMIOObjectPropertyElement(kCMIOObjectPropertyElementMain)
        )
        var value: Unmanaged<CFArray>?
        var usedSize: UInt32 = 0
        let status = CMIOObjectGetPropertyData(
            streamID,
            &addr,
            0,
            nil,
            UInt32(MemoryLayout<Unmanaged<CFArray>?>.size),
            &usedSize,
            &value
        )
        guard status == kCMIOHardwareNoError, let cfArray = value?.takeRetainedValue() else {
            return false
        }
        let count = CFArrayGetCount(cfArray)
        for i in 0..<count {
            guard let ptr = CFArrayGetValueAtIndex(cfArray, i) else { continue }
            let desc = unsafeBitCast(ptr, to: CMFormatDescription.self)
            if CMFormatDescriptionGetMediaSubType(desc) == pixelFormat {
                return true
            }
        }
        return false
    }
}
