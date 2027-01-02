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

    public static let queueStallTimeoutSeconds: CFAbsoluteTime = 3.0

    private let lock = NSLock()
    private let listenerLock = NSLock()
    private let deviceListenerQueue = DispatchQueue(label: "dev.aimickyj.prismcam.cmio.devicelistener", qos: .utility)
    private var deviceID: CMIODeviceID = CMIOSinkClient.unknownID
    private var sinkStreamID: CMIOStreamID = CMIOSinkClient.unknownID
    private var sourceStreamID: CMIOStreamID = CMIOSinkClient.unknownID
    private var bufferQueue: CMSimpleQueue?
    private var isStreamStarted: Bool = false
    private var lastConnectAttemptNanos: UInt64 = 0
    private var queueFullSince: CFAbsoluteTime?
    private var deviceListenerBlock: CMIOObjectPropertyListenerBlock?
    private var lastClientQueryNanos: UInt64 = 0
    private var cachedExternalViewerCount: Int = 0
    private var cachedViewerStatusKnown: Bool = false
    private var lastFormatQueryNanos: UInt64 = 0
    private var cachedConsumerDims: (width: Int, height: Int)? = nil
    private var cachedConsumerFPS: Int? = nil
    private var _supportsNV12Sink: Bool = false
    private var sentFrameCount: UInt64 = 0
    private var lastEnqueuedFrameNanos: UInt64 = 0
    private var cachedFormatDesc: CMFormatDescription?
    private var cachedFormatWidth: Int = 0
    private var cachedFormatHeight: Int = 0
    private var cachedFormatType: OSType = 0
    public var onDisconnected: (() -> Void)?
    public var onDeviceArrived: (() -> Void)?

    /// Returns `(count, isKnown)` from the extension's `'prsc'` property (`4cc_prsc_glob_0000`).
    /// Never conflates unknown status with an active viewer count (FIX-07).
    public var externalViewerStatus: (count: Int, isKnown: Bool) {
        let now = DispatchTime.now().uptimeNanoseconds
        lock.lock()
        let dev = deviceID
        let lastQuery = lastClientQueryNanos
        let cached = (cachedExternalViewerCount, cachedViewerStatusKnown)
        if dev == Self.unknownID || (now &- lastQuery) < 350_000_000 {
            lock.unlock()
            return cached
        }
        lastClientQueryNanos = now
        lock.unlock()

        let count: Int
        let known: Bool
        if let countStr = Self.copyStringProperty(objectID: dev, selector: Self.activeClientsSelector),
           let parsed = Int(countStr.trimmingCharacters(in: .whitespacesAndNewlines)) {
            count = max(0, parsed)
            known = true
        } else {
            count = 0
            known = false
        }

        lock.lock()
        cachedExternalViewerCount = count
        cachedViewerStatusKnown = known
        lock.unlock()
        return (count, known)
    }

    /// Returns `true` when external apps (Zoom, Chrome, Teams, OBS) are actively pulling frames
    /// from `PrismCam Studio Virtual Camera`, or `true` as a safe fallback on older extensions where `'prsc'` is unknown.
    public var hasActiveExternalClients: Bool {
        let st = externalViewerStatus
        return st.isKnown ? (st.count > 0) : true
    }

    /// Age in seconds since the last frame was successfully enqueued into the CMIO sink (0 if none sent yet).
    public var lastEnqueuedFrameAgeSeconds: Double {
        lock.lock()
        let last = lastEnqueuedFrameNanos
        lock.unlock()
        guard last > 0 else { return 0 }
        let now = DispatchTime.now().uptimeNanoseconds
        return Double(now &- last) / 1_000_000_000.0
    }

    /// Active negotiated output dimensions on the PrismCam Virtual Camera source stream
    /// (works on both v4 and v5+ extensions via standard CoreMediaIO `kCMIOStreamPropertyFormatDescription`).
    /// Polls at most once per 0.5s so per-frame overhead is ~0 microseconds.
    public var activeConsumerDimensions: (width: Int, height: Int)? {
        refreshConsumerFormatCacheIfNeeded()
        lock.lock()
        defer { lock.unlock() }
        return cachedConsumerDims
    }

    /// Active negotiated frame rate on the PrismCam Virtual Camera source stream (OPT-03).
    public var activeConsumerFPS: Int? {
        refreshConsumerFormatCacheIfNeeded()
        lock.lock()
        defer { lock.unlock() }
        return cachedConsumerFPS
    }

    private func refreshConsumerFormatCacheIfNeeded() {
        let now = DispatchTime.now().uptimeNanoseconds
        lock.lock()
        let srcID = sourceStreamID
        let lastQuery = lastFormatQueryNanos
        if srcID == Self.unknownID || (now &- lastQuery) < 500_000_000 {
            lock.unlock()
            return
        }
        lastFormatQueryNanos = now
        lock.unlock()

        let dims = Self.queryActiveFormatDimensions(streamID: srcID)
        let fps = Self.queryActiveFrameRate(streamID: srcID)
        lock.lock()
        cachedConsumerDims = dims
        cachedConsumerFPS = fps
        lock.unlock()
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
        disconnect(notify: false)
        removeDeviceListChangeListener()
    }

    /// Starts persistent monitoring of CoreMediaIO hardware device additions/removals so
    /// reconnecting after sleep/wake, extension upgrades, or System Settings toggles works
    /// automatically without requiring an existing active sink connection.
    public func startMonitoringDevices() {
        listenerLock.lock()
        defer { listenerLock.unlock() }
        let alreadyInstalled = lock.withLock { deviceListenerBlock != nil }
        if !alreadyInstalled {
            installDeviceListChangeListenerLocked()
        }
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
        let initialConsumerFPS = (foundSourceID != Self.unknownID)
            ? Self.queryActiveFrameRate(streamID: foundSourceID)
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
        queueFullSince = nil
        _supportsNV12Sink = nv12Supported
        cachedConsumerDims = initialConsumerDims
        cachedConsumerFPS = initialConsumerFPS
        lastFormatQueryNanos = DispatchTime.now().uptimeNanoseconds
        lock.unlock()

        startMonitoringDevices()
        Self.logger.info("Connected zero-copy CMIO Sink Stream (device=\(foundDeviceID), sink=\(foundSinkID), nv12=\(nv12Supported))")
        return true
    }

    /// Stops and releases the active CoreMediaIO sink stream connection.
    /// Pass `notify: false` for intentional lifecycle teardowns (such as extension replacement
    /// or deactivation) so mid-session disconnect alerts/reconnect timers aren't triggered.
    public func disconnect(notify: Bool = true) {
        disconnectInternal(expectedDeviceID: nil, notify: notify)
    }

    /// Atomically disconnects ONLY if the currently attached device still matches `expectedDeviceID`
    /// (preventing a delayed async device-list callback from tearing down a freshly reconnected stream).
    public func disconnect(ifDeviceIDMatches expectedDeviceID: CMIODeviceID) {
        disconnectInternal(expectedDeviceID: expectedDeviceID, notify: true)
    }

    private func disconnectInternal(expectedDeviceID: CMIODeviceID?, notify: Bool) {
        lock.lock()
        if let expected = expectedDeviceID, deviceID != expected {
            lock.unlock()
            return
        }
        let dev = deviceID
        let sink = sinkStreamID
        let wasStarted = isStreamStarted
        deviceID = Self.unknownID
        sinkStreamID = Self.unknownID
        sourceStreamID = Self.unknownID
        bufferQueue = nil
        isStreamStarted = false
        lastConnectAttemptNanos = 0
        queueFullSince = nil
        _supportsNV12Sink = false
        cachedConsumerDims = nil
        cachedConsumerFPS = nil
        cachedExternalViewerCount = 0
        cachedViewerStatusKnown = false
        lastClientQueryNanos = 0
        lastFormatQueryNanos = 0
        lock.unlock()

        // Keep `deviceListenerBlock` registered across disconnects so `onDeviceArrived`
        // fires automatically when macOS respawns or re-enables the Camera Extension;
        // listener teardown happens strictly in `deinit`.

        if wasStarted && dev != Self.unknownID && sink != Self.unknownID {
            _ = CMIODeviceStopStream(dev, sink)
        }
        if wasStarted && notify {
            onDisconnected?()
        }
    }

    /// Pure threshold helper: returns `true` when the CMIO sink queue has stayed continuously full
    /// for at least `threshold` seconds (indicating the Camera Extension stopped draining or restarted).
    public static func shouldDisconnectForQueueStall(
        fullSince: CFAbsoluteTime?,
        now: CFAbsoluteTime,
        threshold: CFAbsoluteTime = queueStallTimeoutSeconds
    ) -> Bool {
        guard let fullSince else { return false }
        return (now - fullSince) >= threshold
    }

    private func installDeviceListChangeListenerLocked() {
        removeDeviceListChangeListenerLocked()
        var addr = CMIOObjectPropertyAddress(
            mSelector: CMIOObjectPropertySelector(kCMIOHardwarePropertyDevices),
            mScope: CMIOObjectPropertyScope(kCMIOObjectPropertyScopeGlobal),
            mElement: CMIOObjectPropertyElement(kCMIOObjectPropertyElementMain)
        )
        let block: CMIOObjectPropertyListenerBlock = { [weak self] _, _ in
            guard let self else { return }
            self.lock.lock()
            let connected = self.isStreamStarted
            let currentDev = self.deviceID
            self.lock.unlock()
            let liveID = Self.findPrismCamDeviceID()
            if connected, currentDev != Self.unknownID {
                if liveID == nil || liveID != currentDev {
                    Self.logger.warning("CMIO hardware device list changed (active=\(currentDev), live=\(liveID ?? 0)); disconnecting sink asynchronously to reconnect")
                    DispatchQueue.global(qos: .utility).async { [weak self] in
                        self?.disconnect(ifDeviceIDMatches: currentDev)
                    }
                }
            } else if liveID != nil {
                DispatchQueue.global(qos: .utility).async { [weak self] in
                    self?.onDeviceArrived?()
                }
            }
        }
        let status = CMIOObjectAddPropertyListenerBlock(
            CMIOObjectID(kCMIOObjectSystemObject),
            &addr,
            deviceListenerQueue,
            block
        )
        if status == kCMIOHardwareNoError {
            lock.lock()
            deviceListenerBlock = block
            lock.unlock()
        }
    }

    private func removeDeviceListChangeListener() {
        listenerLock.lock()
        defer { listenerLock.unlock() }
        removeDeviceListChangeListenerLocked()
    }

    private func removeDeviceListChangeListenerLocked() {
        lock.lock()
        let block = deviceListenerBlock
        deviceListenerBlock = nil
        lock.unlock()
        guard let block else { return }
        var addr = CMIOObjectPropertyAddress(
            mSelector: CMIOObjectPropertySelector(kCMIOHardwarePropertyDevices),
            mScope: CMIOObjectPropertyScope(kCMIOObjectPropertyScopeGlobal),
            mElement: CMIOObjectPropertyElement(kCMIOObjectPropertyElementMain)
        )
        _ = CMIOObjectRemovePropertyListenerBlock(
            CMIOObjectID(kCMIOObjectSystemObject),
            &addr,
            deviceListenerQueue,
            block
        )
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

        // Backpressure & stall guard: drop frames while queue is full, and if it stays continuously
        // full for >=3s (e.g., Camera Extension crashed/restarted leaving an orphaned queue),
        // disconnect immediately so VirtualCameraController's reconnect timer re-attaches.
        let count = CMSimpleQueueGetCount(queue)
        let capacity = CMSimpleQueueGetCapacity(queue)
        if capacity > 0 && count >= capacity {
            let nowTime = CFAbsoluteTimeGetCurrent()
            if queueFullSince == nil {
                queueFullSince = nowTime
            }
            if Self.shouldDisconnectForQueueStall(fullSince: queueFullSince, now: nowTime) {
                lock.unlock()
                Self.logger.warning("CMIO sink queue stayed full for >= \(Self.queueStallTimeoutSeconds)s; disconnecting to trigger reconnect")
                disconnect()
                return false
            }
            lock.unlock()
            return true
        }
        queueFullSince = nil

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
            lastEnqueuedFrameNanos = DispatchTime.now().uptimeNanoseconds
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

    private static func queryActiveFrameRate(streamID: CMIOStreamID) -> Int? {
        var addr = CMIOObjectPropertyAddress(
            mSelector: CMIOObjectPropertySelector(kCMIOStreamPropertyFrameRate),
            mScope: CMIOObjectPropertyScope(kCMIOObjectPropertyScopeGlobal),
            mElement: CMIOObjectPropertyElement(kCMIOObjectPropertyElementMain)
        )
        var fpsValue: Float64 = 0
        var usedSize: UInt32 = 0
        let status = CMIOObjectGetPropertyData(
            streamID,
            &addr,
            0,
            nil,
            UInt32(MemoryLayout<Float64>.size),
            &usedSize,
            &fpsValue
        )
        guard status == kCMIOHardwareNoError, fpsValue.isFinite, fpsValue >= 15, fpsValue <= 120 else {
            return nil
        }
        return max(15, min(60, Int(fpsValue.rounded())))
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
