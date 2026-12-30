import Foundation
import CoreMediaIO
import CoreVideo
import CoreMedia
import CoreGraphics
import CoreText
import VideoToolbox
import Security
import os.log

#if canImport(PrismCamCore)
import PrismCamCore
#endif

// MARK: - Virtual Camera Constants

public enum PrismCamVirtualCameraConstants {
    public static let extensionBundleIdentifier = "dev.aimickyj.prismcam.cameraextension"
    public static let localizedDeviceName = "PrismCam Studio Virtual Camera"
    public static let manufacturer = "PrismCam Studio"
    public static let modelID = "PrismCam-AppleSilicon-v1"
    public static let streamLocalizedName = "PrismCam Studio Video"
    public static let sinkStreamLocalizedName = "PrismCam Studio Sink"
    public static let deviceUUID = UUID(uuidString: "A4B7C2D0-8F3E-4E91-9A25-505249534D01")!
    public static let streamUUID = UUID(uuidString: "A4B7C2D0-8F3E-4E91-9A25-505249534D02")!
    public static let sinkStreamUUID = UUID(uuidString: "A4B7C2D0-8F3E-4E91-9A25-505249534D03")!

    /// FourCC `'virt'` (`kIOAudioDeviceTransportTypeVirtual`)
    public static let virtualTransportType: Int = 0x76697274

    /// Supported BGRA output resolutions offered to CoreMediaIO clients.
    public static let supportedDimensions: [(width: Int, height: Int)] = [
        (1920, 1080),
        (1280, 720),
        (3840, 2160)
    ]

    /// Custom CMIO device property (`4cc_prsc_glob_0000` -> FourCC `'prsc'`, global scope, element 0)
    /// reporting active external streaming client count so PrismCam Studio can drop XPC/GPU sink
    /// transfers to 0 fps when no video app is watching.
    public static let activeClientsProperty = CMIOExtensionProperty(rawValue: "4cc_prsc_glob_0000")
}

// MARK: - Stream Source

/// CoreMediaIO stream source exposing 1080p, 720p, and 4K `kCVPixelFormatType_32BGRA` formats.
public final class PrismCamStreamSource: NSObject, CMIOExtensionStreamSource {
    private static let logger = Logger(subsystem: PrismCamVirtualCameraConstants.extensionBundleIdentifier, category: "StreamSource")

    public private(set) var stream: CMIOExtensionStream!
    public let formats: [CMIOExtensionStreamFormat]

    private let stateLock = NSLock()
    private var _activeFormatIndex: Int = 0
    private var _frameDuration: CMTime = CMTime(value: 1, timescale: 30)
    private var _maxFrameDuration: CMTime = CMTime(value: 1, timescale: 15)
    private var _streamingClientCount: Int = 0
    private var _cachedSendFormatDesc: CMFormatDescription?
    private var _cachedSendWidth: Int = 0
    private var _cachedSendHeight: Int = 0
    private var _cachedSendPixelFormat: OSType = 0

    /// Called whenever clients transition between 0 active streams and >=1 active streams.
    public var onStreamingStateChanged: ((Bool) -> Void)?

    /// Called whenever a client negotiates a new resolution or frame rate.
    public var onStreamConfigurationChanged: ((_ width: Int, _ height: Int, _ fps: Int) -> Void)?

    public init(
        localizedName: String = PrismCamVirtualCameraConstants.streamLocalizedName,
        streamID: UUID = PrismCamVirtualCameraConstants.streamUUID
    ) {
        self.formats = Self.buildSupportedFormats()
        super.init()

        self.stream = CMIOExtensionStream(
            localizedName: localizedName,
            streamID: streamID,
            direction: .source,
            clockType: .hostTime,
            source: self
        )
    }

    private static func buildSupportedFormats() -> [CMIOExtensionStreamFormat] {
        let minDuration = CMTime(value: 1, timescale: 60) // up to 60 fps
        let maxDuration = CMTime(value: 1, timescale: 15) // down to 15 fps

        var result: [CMIOExtensionStreamFormat] = []
        for dims in PrismCamVirtualCameraConstants.supportedDimensions {
            var formatDesc: CMFormatDescription?
            let status = CMVideoFormatDescriptionCreate(
                allocator: kCFAllocatorDefault,
                codecType: kCVPixelFormatType_32BGRA,
                width: Int32(dims.width),
                height: Int32(dims.height),
                extensions: nil,
                formatDescriptionOut: &formatDesc
            )
            if status == noErr, let desc = formatDesc {
                let format = CMIOExtensionStreamFormat(
                    formatDescription: desc,
                    maxFrameDuration: maxDuration,
                    minFrameDuration: minDuration,
                    validFrameDurations: nil
                )
                result.append(format)
            }
        }
        return result
    }

    public var activeFormatIndex: Int {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _activeFormatIndex
    }

    public var activeFrameDuration: CMTime {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _frameDuration
    }

    public var targetFPS: Int {
        let duration = activeFrameDuration
        let seconds = CMTimeGetSeconds(duration)
        guard seconds.isFinite, seconds > 0 else { return 30 }
        let rawFPS = Int(round(1.0 / seconds))
        return max(15, min(60, rawFPS))
    }

    public var activeDimensions: (width: Int, height: Int) {
        let idx = activeFormatIndex
        let dimsList = PrismCamVirtualCameraConstants.supportedDimensions
        if idx >= 0 && idx < dimsList.count {
            return dimsList[idx]
        }
        return (1920, 1080)
    }

    public var isStreaming: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _streamingClientCount > 0
    }

    public var streamingClientCount: Int {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _streamingClientCount
    }

    // MARK: CMIOExtensionStreamSource

    public var availableProperties: Set<CMIOExtensionProperty> {
        [
            .streamActiveFormatIndex,
            .streamFrameDuration,
            .streamMaxFrameDuration
        ]
    }

    public func streamProperties(forProperties properties: Set<CMIOExtensionProperty>) throws -> CMIOExtensionStreamProperties {
        let streamProperties = CMIOExtensionStreamProperties(dictionary: [:])

        stateLock.lock()
        let formatIndex = _activeFormatIndex
        let frameDur = _frameDuration
        let maxFrameDur = _maxFrameDuration
        stateLock.unlock()

        if properties.contains(.streamActiveFormatIndex) {
            streamProperties.activeFormatIndex = formatIndex
        }
        if properties.contains(.streamFrameDuration) {
            streamProperties.frameDuration = frameDur
        }
        if properties.contains(.streamMaxFrameDuration) {
            streamProperties.maxFrameDuration = maxFrameDur
        }

        return streamProperties
    }

    public func setStreamProperties(_ streamProperties: CMIOExtensionStreamProperties) throws {
        var didChangeConfig = false
        var newDims: (width: Int, height: Int) = (1920, 1080)
        var newFPS: Int = 30

        stateLock.lock()
        if let requestedIndex = streamProperties.activeFormatIndex {
            if requestedIndex >= 0 && requestedIndex < formats.count {
                if _activeFormatIndex != requestedIndex {
                    _activeFormatIndex = requestedIndex
                    didChangeConfig = true
                }
            } else {
                stateLock.unlock()
                throw NSError(
                    domain: NSOSStatusErrorDomain,
                    code: Int(kCMIOHardwareIllegalOperationError),
                    userInfo: [NSLocalizedDescriptionKey: "Invalid active format index \(requestedIndex)"]
                )
            }
        }

        if let requestedDuration = streamProperties.frameDuration, requestedDuration.isValid, requestedDuration.seconds > 0 {
            let minDur = CMTime(value: 1, timescale: 60)
            let maxDur = CMTime(value: 1, timescale: 15)
            let clamped: CMTime
            if CMTimeCompare(requestedDuration, minDur) < 0 {
                clamped = minDur
            } else if CMTimeCompare(requestedDuration, maxDur) > 0 {
                clamped = maxDur
            } else {
                clamped = requestedDuration
            }
            if CMTimeCompare(_frameDuration, clamped) != 0 {
                _frameDuration = clamped
                didChangeConfig = true
            }
        }

        if let requestedMaxDuration = streamProperties.maxFrameDuration, requestedMaxDuration.isValid, requestedMaxDuration.seconds > 0 {
            _maxFrameDuration = requestedMaxDuration
        }

        let dimsList = PrismCamVirtualCameraConstants.supportedDimensions
        if _activeFormatIndex >= 0 && _activeFormatIndex < dimsList.count {
            newDims = dimsList[_activeFormatIndex]
        }
        let secs = CMTimeGetSeconds(_frameDuration)
        newFPS = (secs.isFinite && secs > 0) ? max(15, min(60, Int(round(1.0 / secs)))) : 30
        stateLock.unlock()

        if didChangeConfig {
            Self.logger.info("Stream configuration updated: \(newDims.width)x\(newDims.height) @ \(newFPS)fps")
            onStreamConfigurationChanged?(newDims.width, newDims.height, newFPS)
        }
    }

    public func authorizedToStartStream(for client: CMIOExtensionClient) -> Bool {
        true
    }

    public func startStream() throws {
        var becameActive = false
        stateLock.lock()
        _streamingClientCount += 1
        if _streamingClientCount == 1 {
            becameActive = true
        }
        stateLock.unlock()

        if becameActive {
            Self.logger.info("Virtual camera stream started")
            onStreamingStateChanged?(true)
        }
    }

    public func stopStream() throws {
        var becameInactive = false
        stateLock.lock()
        if _streamingClientCount > 0 {
            _streamingClientCount -= 1
            if _streamingClientCount == 0 {
                becameInactive = true
            }
        }
        stateLock.unlock()

        if becameInactive {
            Self.logger.info("Virtual camera stream stopped")
            onStreamingStateChanged?(false)
        }
    }

    /// Wraps a BGRA `CVPixelBuffer` in a `CMSampleBuffer` and dispatches it through `CMIOExtensionStream.send`.
    @discardableResult
    public func sendPixelBuffer(
        _ pixelBuffer: CVPixelBuffer,
        presentationTime: CMTime,
        duration: CMTime,
        hostTimeInNanoseconds: UInt64,
        discontinuity: CMIOExtensionStream.DiscontinuityFlags = []
    ) -> Bool {
        let w = CVPixelBufferGetWidth(pixelBuffer)
        let h = CVPixelBufferGetHeight(pixelBuffer)
        let fmt = CVPixelBufferGetPixelFormatType(pixelBuffer)

        stateLock.lock()
        let validFormatDesc: CMFormatDescription
        if let cached = _cachedSendFormatDesc, _cachedSendWidth == w, _cachedSendHeight == h, _cachedSendPixelFormat == fmt {
            validFormatDesc = cached
            stateLock.unlock()
        } else {
            stateLock.unlock()
            var formatDescription: CMFormatDescription?
            let descStatus = CMVideoFormatDescriptionCreateForImageBuffer(
                allocator: kCFAllocatorDefault,
                imageBuffer: pixelBuffer,
                formatDescriptionOut: &formatDescription
            )
            guard descStatus == noErr, let created = formatDescription else {
                return false
            }
            stateLock.lock()
            _cachedSendFormatDesc = created
            _cachedSendWidth = w
            _cachedSendHeight = h
            _cachedSendPixelFormat = fmt
            stateLock.unlock()
            validFormatDesc = created
        }

        var timingInfo = CMSampleTimingInfo(
            duration: duration,
            presentationTimeStamp: presentationTime,
            decodeTimeStamp: .invalid
        )

        var sampleBuffer: CMSampleBuffer?
        let sbStatus = CMSampleBufferCreateReadyWithImageBuffer(
            allocator: kCFAllocatorDefault,
            imageBuffer: pixelBuffer,
            formatDescription: validFormatDesc,
            sampleTiming: &timingInfo,
            sampleBufferOut: &sampleBuffer
        )
        guard sbStatus == noErr, let validSampleBuffer = sampleBuffer else {
            return false
        }

        stream.send(
            validSampleBuffer,
            discontinuity: discontinuity,
            hostTimeInNanoseconds: hostTimeInNanoseconds
        )
        return true
    }
}

// MARK: - Sink Stream Source (Receives Zero-Copy Frames from Host App)

/// CoreMediaIO sink stream accepting zero-copy IOSurface-backed `CMSampleBuffer`s
/// pushed from `PrismCam Studio.app` across the sandbox / `_cmiodalassistants` boundary.
public final class PrismCamSinkStreamSource: NSObject, CMIOExtensionStreamSource {
    private static let logger = Logger(subsystem: PrismCamVirtualCameraConstants.extensionBundleIdentifier, category: "SinkStreamSource")

    public private(set) var stream: CMIOExtensionStream!
    public let formats: [CMIOExtensionStreamFormat]

    private let stateLock = NSLock()
    private let consumeQueue = DispatchQueue(
        label: "dev.aimickyj.prismcam.cmio.sinkconsume",
        qos: .userInteractive,
        autoreleaseFrequency: .workItem
    )

    private var _activeFormatIndex: Int = 0
    private var _frameDuration: CMTime = CMTime(value: 1, timescale: 30)
    private var _maxFrameDuration: CMTime = CMTime(value: 1, timescale: 15)
    private var _sinkBufferQueueSize: Int = 2
    private var _sinkBuffersRequiredForStartup: Int = 1
    private var _sinkBufferUnderrunCount: Int = 0
    private var _sinkEndOfData: Int = 0
    private var _activeClient: CMIOExtensionClient?
    private var _isConsuming: Bool = false

    /// Invoked whenever the host app delivers a live `CVPixelBuffer` over the CMIO sink queue.
    public var onReceivedPixelBuffer: ((CVPixelBuffer) -> Void)?

    /// Optional query reporting whether any external app is actively pulling frames from the source stream.
    public var isOutputStreaming: (() -> Bool)?

    public init(
        localizedName: String = PrismCamVirtualCameraConstants.sinkStreamLocalizedName,
        streamID: UUID = PrismCamVirtualCameraConstants.sinkStreamUUID
    ) {
        self.formats = Self.buildSupportedFormats()
        super.init()

        self.stream = CMIOExtensionStream(
            localizedName: localizedName,
            streamID: streamID,
            direction: .sink,
            clockType: .hostTime,
            source: self
        )
    }

    private static func buildSupportedFormats() -> [CMIOExtensionStreamFormat] {
        let minDuration = CMTime(value: 1, timescale: 60)
        let maxDuration = CMTime(value: 1, timescale: 15)
        let pixelFormats: [OSType] = [
            kCVPixelFormatType_32BGRA,
            kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        ]

        var result: [CMIOExtensionStreamFormat] = []
        for codec in pixelFormats {
            for dims in PrismCamVirtualCameraConstants.supportedDimensions {
                var formatDesc: CMFormatDescription?
                let status = CMVideoFormatDescriptionCreate(
                    allocator: kCFAllocatorDefault,
                    codecType: codec,
                    width: Int32(dims.width),
                    height: Int32(dims.height),
                    extensions: nil,
                    formatDescriptionOut: &formatDesc
                )
                if status == noErr, let desc = formatDesc {
                    result.append(
                        CMIOExtensionStreamFormat(
                            formatDescription: desc,
                            maxFrameDuration: maxDuration,
                            minFrameDuration: minDuration,
                            validFrameDurations: nil
                        )
                    )
                }
            }
        }
        return result
    }

    public var availableProperties: Set<CMIOExtensionProperty> {
        [
            .streamActiveFormatIndex,
            .streamFrameDuration,
            .streamMaxFrameDuration,
            .streamSinkBufferQueueSize,
            .streamSinkBuffersRequiredForStartup,
            .streamSinkBufferUnderrunCount,
            .streamSinkEndOfData
        ]
    }

    public func streamProperties(forProperties properties: Set<CMIOExtensionProperty>) throws -> CMIOExtensionStreamProperties {
        let props = CMIOExtensionStreamProperties(dictionary: [:])
        stateLock.lock()
        let idx = _activeFormatIndex
        let dur = _frameDuration
        let maxDur = _maxFrameDuration
        let qSize = _sinkBufferQueueSize
        let reqStartup = _sinkBuffersRequiredForStartup
        let underruns = _sinkBufferUnderrunCount
        let eod = _sinkEndOfData
        stateLock.unlock()

        if properties.contains(.streamActiveFormatIndex) { props.activeFormatIndex = idx }
        if properties.contains(.streamFrameDuration) { props.frameDuration = dur }
        if properties.contains(.streamMaxFrameDuration) { props.maxFrameDuration = maxDur }
        if properties.contains(.streamSinkBufferQueueSize) { props.sinkBufferQueueSize = qSize }
        if properties.contains(.streamSinkBuffersRequiredForStartup) { props.sinkBuffersRequiredForStartup = reqStartup }
        if properties.contains(.streamSinkBufferUnderrunCount) { props.sinkBufferUnderrunCount = underruns }
        if properties.contains(.streamSinkEndOfData) { props.sinkEndOfData = eod }
        return props
    }

    public func setStreamProperties(_ streamProperties: CMIOExtensionStreamProperties) throws {
        stateLock.lock()
        defer { stateLock.unlock() }

        if let idx = streamProperties.activeFormatIndex, idx >= 0 && idx < formats.count {
            _activeFormatIndex = idx
        }
        if let dur = streamProperties.frameDuration, dur.isValid, dur.seconds > 0 {
            _frameDuration = dur
        }
        if let maxDur = streamProperties.maxFrameDuration, maxDur.isValid, maxDur.seconds > 0 {
            _maxFrameDuration = maxDur
        }
        if let qSize = streamProperties.sinkBufferQueueSize {
            _sinkBufferQueueSize = max(1, min(8, qSize))
        }
        if let req = streamProperties.sinkBuffersRequiredForStartup {
            _sinkBuffersRequiredForStartup = max(1, min(4, req))
        }
        if let eod = streamProperties.sinkEndOfData {
            _sinkEndOfData = eod
        }
    }

    public static let authorizedHostSigningIdentifiers: Set<String> = [
        "dev.aimickyj.prismcam",
        "com.prismcam.studio"
    ]

    /// Returns this extension process's own Apple Developer Team ID (empty only on unsigned dev builds).
    private static let selfTeamIdentifier: String? = {
        var selfCode: SecCode?
        guard SecCodeCopySelf([], &selfCode) == errSecSuccess, let code = selfCode else { return nil }
        var staticCode: SecStaticCode?
        guard SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let sCode = staticCode else { return nil }
        var infoCF: CFDictionary?
        guard SecCodeCopySigningInformation(sCode, SecCSFlags(rawValue: kSecCSSigningInformation), &infoCF) == errSecSuccess,
              let info = infoCF as? [String: Any],
              let teamID = info[kSecCodeInfoTeamIdentifier as String] as? String,
              !teamID.isEmpty else {
            return nil
        }
        return teamID
    }()

    /// Returns `true` only when macOS populated a concrete `CMIOExtensionClient.signingID`
    /// (not `nil`, empty, or the literal `"unknown"` placeholder CoreMediaIO emits for non-sandboxed apps).
    public static func isConcreteClientSigningID(_ signingID: String?) -> Bool {
        guard let raw = signingID?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return false
        }
        return raw.lowercased() != "unknown"
    }

    /// Builds a strict Apple-anchored `SecRequirement` matching our own Team ID and any allowed host identifier.
    public static func buildAuthorizedSinkRequirementString(teamID: String, signingIdentifiers: Set<String> = authorizedHostSigningIdentifiers) -> String? {
        guard !teamID.isEmpty,
              teamID.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) }) else {
            return nil
        }
        let validIDs = signingIdentifiers.sorted().filter {
            !$0.isEmpty && $0.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "." || $0 == "-" || $0 == "_") })
        }
        guard !validIDs.isEmpty else { return nil }
        let idClause = validIDs.map { "identifier \"\($0)\"" }.joined(separator: " or ")
        return "anchor apple generic and (\(idClause)) and certificate leaf[subject.OU] = \"\(teamID)\""
    }

    /// Best-effort verification of a connecting sink client's Apple-anchored code signature
    /// (`anchor apple generic` + allowed `identifier` + exact `subject.OU` Team ID) when macOS's
    /// `_cmiodalassistants` App Sandbox permits cross-process `SecCode` inspection.
    /// - Rejects (`false`) whenever `SecCode` inspection succeeds and the peer fails the Apple-anchored
    ///   `SecRequirement` (unsigned, ad-hoc, self-signed, wrong bundle ID, or mismatched Team ID).
    /// - Falls back (`true`) only when macOS's `_cmiodalassistants` sandbox itself denies
    ///   cross-process `SecCode` lookup (standard macOS Camera Extension constraint).
    private static func verifyClientCodeSignatureIfInspectable(for client: CMIOExtensionClient) -> Bool {
        guard let expectedTeam = selfTeamIdentifier,
              let reqStr = buildAuthorizedSinkRequirementString(teamID: expectedTeam) else {
            // Unsigned local development build has no Team ID.
            return true
        }
        var req: SecRequirement?
        guard SecRequirementCreateWithString(reqStr as CFString, [], &req) == errSecSuccess,
              let requirement = req else {
            return false
        }
        let attrs: [String: Any] = [kSecGuestAttributePid as String: NSNumber(value: client.pid)]
        var guestCode: SecCode?
        let copyStatus = SecCodeCopyGuestWithAttributes(nil, attrs as CFDictionary, [], &guestCode)
        guard copyStatus == errSecSuccess, let code = guestCode else {
            Self.logger.info("CMIO sandbox restricted SecCode guest lookup pid=\(client.pid) status=\(copyStatus)")
            return true
        }
        // Evaluate explicit Apple-anchored requirement without requiring sandbox disk reads of sealed resource files.
        let reqStatus = SecCodeCheckValidity(code, SecCSFlags(rawValue: kSecCSDoNotValidateResources), requirement)
        if reqStatus == errSecSuccess {
            Self.logger.info("Verified CMIO sink client signature pid=\(client.pid) team=\(expectedTeam, privacy: .public)")
            return true
        }
        if reqStatus == errSecCSReqFailed ||
            reqStatus == errSecCSUnsigned ||
            reqStatus == errSecCSSignatureFailed ||
            reqStatus == errSecCSSignatureInvalid ||
            reqStatus == errSecCSBadObjectFormat {
            Self.logger.warning("Rejected CMIO sink client failing Apple SecRequirement pid=\(client.pid) status=\(reqStatus)")
            return false
        }
        Self.logger.info("CMIO sandbox restricted SecCodeCheckValidity pid=\(client.pid) status=\(reqStatus)")
        return true
    }

    public func authorizedToStartStream(for client: CMIOExtensionClient) -> Bool {
        if Self.isConcreteClientSigningID(client.signingID), let signingID = client.signingID {
            guard Self.authorizedHostSigningIdentifiers.contains(signingID) else {
                Self.logger.warning("Rejected unauthorized CMIO sink client pid=\(client.pid) signingID=\(signingID, privacy: .public)")
                return false
            }
        }
        guard Self.verifyClientCodeSignatureIfInspectable(for: client) else {
            return false
        }
        stateLock.lock()
        _activeClient = client
        stateLock.unlock()
        Self.logger.info("Authorized CMIO sink client pid=\(client.pid) signingID=\(client.signingID ?? "nil", privacy: .public)")
        return true
    }

    public func startStream() throws {
        stateLock.lock()
        let alreadyConsuming = _isConsuming
        _isConsuming = true
        _sinkEndOfData = 0
        stateLock.unlock()

        if !alreadyConsuming {
            Self.logger.info("CMIO Sink Stream started — consuming host frames")
            consumeQueue.async { [weak self] in
                self?.consumeNextBuffer()
            }
        }
    }

    public func stopStream() throws {
        stateLock.lock()
        _isConsuming = false
        _activeClient = nil
        _sinkEndOfData = 1
        stateLock.unlock()
        Self.logger.info("CMIO Sink Stream stopped")
    }

    private func consumeNextBuffer() {
        stateLock.lock()
        let consuming = _isConsuming
        let client = _activeClient
        stateLock.unlock()

        guard consuming, let client else { return }

        stream.consumeSampleBuffer(from: client) { [weak self] sampleBuffer, sequenceNumber, _, hasMoreSampleBuffers, error in
            guard let self else { return }

            if let sb = sampleBuffer {
                if let pb = CMSampleBufferGetImageBuffer(sb) {
                    self.onReceivedPixelBuffer?(pb)
                }
                let hostTime = UInt64(max(0, CMTimeConvertScale(CMClockGetTime(CMClockGetHostTimeClock()), timescale: 1_000_000_000, method: .default).value))
                let scheduled = CMIOExtensionScheduledOutput(sequenceNumber: sequenceNumber, hostTimeInNanoseconds: hostTime)
                self.stream.notifyScheduledOutputChanged(scheduled)
            } else if error != nil {
                self.stateLock.lock()
                self._sinkBufferUnderrunCount &+= 1
                self.stateLock.unlock()
            }

            self.stateLock.lock()
            let stillConsuming = self._isConsuming && self._activeClient != nil
            let durSecs = CMTimeGetSeconds(self._frameDuration)
            self.stateLock.unlock()
            guard stillConsuming else { return }

            if hasMoreSampleBuffers {
                self.consumeQueue.async { [weak self] in
                    self?.consumeNextBuffer()
                }
            } else {
                let outputActive = self.isOutputStreaming?() ?? true
                let delayMs: Int
                if !outputActive {
                    // Zero external consumers (Zoom/Chrome/Teams) -> relax polling to 4 Hz
                    delayMs = 250
                } else {
                    let frameMs = (durSecs.isFinite && durSecs > 0) ? (durSecs * 1000.0) : 33.3
                    delayMs = sampleBuffer != nil
                        ? max(7, min(14, Int(frameMs * 0.40)))
                        : 20
                }
                self.consumeQueue.asyncAfter(deadline: .now() + .milliseconds(delayMs)) { [weak self] in
                    self?.consumeNextBuffer()
                }
            }
        }
    }
}

// MARK: - Device Source

/// CoreMediaIO device source exposing "PrismCam Studio Virtual Camera".
public final class PrismCamDeviceSource: NSObject, CMIOExtensionDeviceSource {
    private static let logger = Logger(subsystem: PrismCamVirtualCameraConstants.extensionBundleIdentifier, category: "DeviceSource")

    public private(set) var device: CMIOExtensionDevice!
    public let streamSource: PrismCamStreamSource
    public let sinkStreamSource: PrismCamSinkStreamSource
    public let manufacturer: String
    public let modelID: String

    public init(
        localizedName: String = PrismCamVirtualCameraConstants.localizedDeviceName,
        deviceID: UUID = PrismCamVirtualCameraConstants.deviceUUID,
        manufacturer: String = PrismCamVirtualCameraConstants.manufacturer,
        modelID: String = PrismCamVirtualCameraConstants.modelID
    ) {
        self.manufacturer = manufacturer
        self.modelID = modelID
        self.streamSource = PrismCamStreamSource()
        self.sinkStreamSource = PrismCamSinkStreamSource()
        super.init()

        self.device = CMIOExtensionDevice(
            localizedName: localizedName,
            deviceID: deviceID,
            legacyDeviceID: deviceID.uuidString,
            source: self
        )

        do {
            try self.device.addStream(self.streamSource.stream)
            try self.device.addStream(self.sinkStreamSource.stream)
        } catch {
            Self.logger.error("Failed to attach streams to virtual camera device: \(error.localizedDescription)")
        }
    }

    // MARK: CMIOExtensionDeviceSource

    public var availableProperties: Set<CMIOExtensionProperty> {
        [
            .deviceTransportType,
            .deviceModel,
            .deviceIsSuspended,
            PrismCamVirtualCameraConstants.activeClientsProperty
        ]
    }

    public func deviceProperties(forProperties properties: Set<CMIOExtensionProperty>) throws -> CMIOExtensionDeviceProperties {
        let deviceProperties = CMIOExtensionDeviceProperties(dictionary: [:])

        if properties.contains(.deviceTransportType) {
            deviceProperties.transportType = PrismCamVirtualCameraConstants.virtualTransportType
        }
        if properties.contains(.deviceModel) {
            deviceProperties.model = modelID
        }
        if properties.contains(.deviceIsSuspended) {
            deviceProperties.setPropertyState(
                CMIOExtensionPropertyState(value: NSNumber(value: false), attributes: .readOnlyPropertyAttribute),
                forProperty: .deviceIsSuspended
            )
        }
        if properties.contains(PrismCamVirtualCameraConstants.activeClientsProperty) {
            deviceProperties.setPropertyState(
                CMIOExtensionPropertyState(
                    value: "\(streamSource.streamingClientCount)" as NSString,
                    attributes: .readOnlyPropertyAttribute
                ),
                forProperty: PrismCamVirtualCameraConstants.activeClientsProperty
            )
        }

        return deviceProperties
    }

    public func notifyActiveClientsChanged() {
        let state = CMIOExtensionPropertyState(
            value: "\(streamSource.streamingClientCount)" as NSString,
            attributes: .readOnlyPropertyAttribute
        )
        device.notifyPropertiesChanged([PrismCamVirtualCameraConstants.activeClientsProperty: state])
    }

    public func setDeviceProperties(_ deviceProperties: CMIOExtensionDeviceProperties) throws {
        // All exposed device properties are read-only.
    }
}

// MARK: - Provider Source & High-Precision Frame Pump

/// Unified single-owner frame pacer for the CoreMediaIO Virtual Camera provider (`OPT-03`).
/// Smooths input *intervals* before inverting (immune to alternating-jitter Jensen bias),
/// applies hysteresis on Direct vs Clocked mode transitions, and shares one `nextDueNanos`
/// deadline so arrival forwarding and the fallback timer can never double-send or halve rates.
public struct CMIOFramePacer: Sendable {
    private var smoothedIntervalSec: Double = 0
    private var warmupIntervalSumSec: Double = 0
    private var intervalSampleCount: Int = 0
    private var lastArrivalNanos: UInt64 = 0
    public private(set) var isClockedMode: Bool = false
    private var modeCandidateStreak: Int = 0
    private var nextDueNanos: UInt64 = 0
    private var lastSentNanos: UInt64 = 0

    public init() {}

    public var estimatedInputFPS: Double {
        smoothedIntervalSec > 0 ? (1.0 / smoothedIntervalSec) : 0
    }

    public mutating func reset(keepRateEstimate: Bool = false) {
        nextDueNanos = 0
        lastSentNanos = 0
        modeCandidateStreak = 0
        if !keepRateEstimate {
            smoothedIntervalSec = 0
            warmupIntervalSumSec = 0
            intervalSampleCount = 0
            lastArrivalNanos = 0
            isClockedMode = false
        }
    }

    public mutating func shouldSendOnArrival(nowNanos: UInt64, requestedFPS: Int) -> Bool {
        if lastArrivalNanos > 0 && nowNanos > lastArrivalNanos {
            let deltaSec = Double(nowNanos &- lastArrivalNanos) / 1_000_000_000.0
            if deltaSec > 0.004 && deltaSec < 0.5 {
                intervalSampleCount += 1
                if intervalSampleCount <= 6 {
                    warmupIntervalSumSec += deltaSec
                    smoothedIntervalSec = warmupIntervalSumSec / Double(intervalSampleCount)
                } else {
                    smoothedIntervalSec = smoothedIntervalSec * 0.85 + deltaSec * 0.15
                }
            }
        }
        lastArrivalNanos = nowNanos

        let req = Double(max(1, requestedFPS))
        let est = estimatedInputFPS
        if intervalSampleCount >= 6 && est > 0 {
            let ratio = est / req
            let nonIntDelta = abs(ratio - round(ratio))
            if !isClockedMode {
                if est > req + 4.0 && nonIntDelta > 0.14 {
                    modeCandidateStreak += 1
                    if modeCandidateStreak >= 4 {
                        isClockedMode = true
                        modeCandidateStreak = 0
                    }
                } else {
                    modeCandidateStreak = 0
                }
            } else {
                if est <= req + 2.0 || nonIntDelta < 0.08 {
                    modeCandidateStreak += 1
                    if modeCandidateStreak >= 4 {
                        isClockedMode = false
                        modeCandidateStreak = 0
                    }
                } else {
                    modeCandidateStreak = 0
                }
            }
        }

        // In clocked mode (e.g. 60 -> 50 fps), the timer is the sole scheduling owner.
        guard !isClockedMode else { return false }

        let period = UInt64(round(1_000_000_000.0 / req))
        if nextDueNanos == 0 {
            nextDueNanos = nowNanos &+ period
            lastSentNanos = nowNanos
            return true
        }

        // Matched/slower input (e.g. 60->60, 30->30, 30->60) tolerates up to 42% arrival jitter
        // without dropping frames; faster integer multiples (e.g. 60->30) use a tighter 22% early
        // window to skip surplus frames cleanly before pixel conversion regardless of starting phase.
        let isMatchedOrSlower = (est <= 0) || (est <= req + 3.0)
        let earlyTolerance = isMatchedOrSlower ? ((period * 42) / 100) : ((period * 22) / 100)
        let earliestAllowed = nextDueNanos > earlyTolerance ? (nextDueNanos &- earlyTolerance) : 0
        guard nowNanos >= earliestAllowed else {
            return false
        }

        var next = nextDueNanos &+ period
        if nowNanos > nextDueNanos &+ period || next < nowNanos {
            next = nowNanos &+ period
        } else if next > nowNanos &+ period &+ earlyTolerance {
            next = nowNanos &+ period
        }
        nextDueNanos = next
        lastSentNanos = nowNanos
        return true
    }

    public mutating func shouldSendOnTimer(nowNanos: UInt64, requestedFPS: Int, sinkIsFresh: Bool) -> Bool {
        if !sinkIsFresh {
            return true
        }
        guard isClockedMode else {
            return false
        }
        let period = UInt64(round(1_000_000_000.0 / Double(max(1, requestedFPS))))
        let minSpacing = (period * 70) / 100
        if lastSentNanos > 0 && nowNanos > lastSentNanos && (nowNanos &- lastSentNanos) < minSpacing {
            return false
        }
        nextDueNanos = nowNanos &+ period
        lastSentNanos = nowNanos
        return true
    }
}

/// CoreMediaIO provider source that manages the virtual camera device and pumps BGRA frames
/// from `SharedFrameBridge` (with automatic fallback to a crisp CGContext standby slate after 1.5s).
public final class PrismCamProviderSource: NSObject, CMIOExtensionProviderSource {
    private static let logger = Logger(subsystem: PrismCamVirtualCameraConstants.extensionBundleIdentifier, category: "ProviderSource")

    public private(set) var provider: CMIOExtensionProvider!
    public let deviceSource: PrismCamDeviceSource
    public let frameBridge: SharedFrameBridge

    /// Duration without a new shared-memory frame before transitioning to the standby card.
    public var standbyTimeoutSeconds: TimeInterval = 1.5

    private let pumpQueue = DispatchQueue(
        label: "com.prismcam.studio.cmio.framepump",
        qos: .userInteractive,
        attributes: [],
        autoreleaseFrequency: .workItem
    )

    private var timer: DispatchSourceTimer?
    private var isTimerRunning: Bool = false
    private var activeFPS: Int = 30
    private var lastSequence: UInt64 = 0
    private var lastLiveFrameTimeNanos: UInt64 = 0
    private var lastSinkFrameTimeNanos: UInt64 = 0
    private var lastBridgeOpenAttemptNanos: UInt64 = 0
    private var framePacer = CMIOFramePacer()
    private var receivedUniqueInputFrameCount: UInt64 = 0
    private var lastLivePixelBuffer: CVPixelBuffer?
    private var sentFirstFrame: Bool = false

    private var cachedStandbyBuffer: CVPixelBuffer?
    private var cachedStandbyKey: String = ""

    private var scalePool: CVPixelBufferPool?
    private var scalePoolWidth: Int = 0
    private var scalePoolHeight: Int = 0
    private var pixelTransferSession: VTPixelTransferSession?

    public init(
        clientQueue: DispatchQueue? = nil,
        sharedFrameFileURL: URL = SharedFrameBridge.defaultSharedFileURL
    ) {
        self.deviceSource = PrismCamDeviceSource()
        self.frameBridge = SharedFrameBridge(fileURL: sharedFrameFileURL)
        super.init()

        self.provider = CMIOExtensionProvider(source: self, clientQueue: clientQueue)

        do {
            try self.provider.addDevice(self.deviceSource.device)
        } catch {
            Self.logger.error("Failed to register PrismCam device with CMIO provider: \(error.localizedDescription)")
        }

        self.deviceSource.streamSource.onStreamingStateChanged = { [weak self] isActive in
            self?.deviceSource.notifyActiveClientsChanged()
            self?.handleStreamingStateChanged(isActive)
        }

        self.deviceSource.streamSource.onStreamConfigurationChanged = { [weak self] _, _, fps in
            self?.handleFrameRateChanged(fps)
        }

        self.deviceSource.sinkStreamSource.isOutputStreaming = { [weak self] in
            self?.deviceSource.streamSource.isStreaming ?? false
        }

        // Zero-latency single-owner cadence pacing (OPT-03):
        // - Smooths input intervals before inverting (immune to alternating-jitter Jensen bias).
        // - Shares one next-send deadline between arrival forwarding and timer fallback so neither
        //   double-sends under jitter nor drops frames at 60->60.
        self.deviceSource.sinkStreamSource.onReceivedPixelBuffer = { [weak self] pixelBuffer in
            guard let self else { return }
            self.pumpQueue.async { [weak self] in
                guard let self else { return }
                let now = DispatchTime.now().uptimeNanoseconds
                self.lastLivePixelBuffer = pixelBuffer
                self.lastLiveFrameTimeNanos = now
                self.lastSinkFrameTimeNanos = now
                self.receivedUniqueInputFrameCount &+= 1
                guard self.deviceSource.streamSource.isStreaming else { return }

                let requestedFPS = max(1, self.activeFPS)
                if self.framePacer.shouldSendOnArrival(nowNanos: now, requestedFPS: requestedFPS) {
                    self.deliverBufferImmediatelyLocked(pixelBuffer)
                }
            }
        }
    }

    deinit {
        stopFramePumpSync()
        frameBridge.close()
    }

    // MARK: CMIOExtensionProviderSource

    public var availableProperties: Set<CMIOExtensionProperty> {
        [
            .providerManufacturer,
            .providerName
        ]
    }

    public func connect(to client: CMIOExtensionClient) throws {
        Self.logger.info("Client connected: \(client.clientID.uuidString) (pid: \(client.pid))")
    }

    public func disconnect(from client: CMIOExtensionClient) {
        Self.logger.info("Client disconnected: \(client.clientID.uuidString) (pid: \(client.pid))")
    }

    public func providerProperties(forProperties properties: Set<CMIOExtensionProperty>) throws -> CMIOExtensionProviderProperties {
        let providerProperties = CMIOExtensionProviderProperties(dictionary: [:])
        if properties.contains(.providerManufacturer) {
            providerProperties.manufacturer = deviceSource.manufacturer
        }
        if properties.contains(.providerName) {
            providerProperties.name = PrismCamVirtualCameraConstants.localizedDeviceName
        }
        return providerProperties
    }

    public func setProviderProperties(_ providerProperties: CMIOExtensionProviderProperties) throws {
        // Provider properties are read-only.
    }

    // MARK: Frame Pump Lifecycle

    private func handleStreamingStateChanged(_ isActive: Bool) {
        pumpQueue.async { [weak self] in
            guard let self else { return }
            if isActive {
                self.startFramePumpLocked(fps: self.deviceSource.streamSource.targetFPS)
            } else {
                self.stopFramePumpLocked()
            }
        }
    }

    private func handleFrameRateChanged(_ fps: Int) {
        pumpQueue.async { [weak self] in
            guard let self else { return }
            let clampedFPS = Self.normalizePumpFPS(fps)
            guard self.isTimerRunning, clampedFPS != self.activeFPS else {
                self.activeFPS = clampedFPS
                return
            }
            self.startFramePumpLocked(fps: clampedFPS)
        }
    }

    private static func normalizePumpFPS(_ requestedFPS: Int) -> Int {
        // Honor exact negotiated consumer rate in 15...60 fps (OPT-03: don't round 50 fps up to 60!)
        return max(15, min(60, requestedFPS))
    }

    /// Pure cadence gate (OPT-03): skips early surplus arrivals BEFORE `VTPixelTransferSession` conversion
    /// when input cadence exceeds the consumer's negotiated `requestedFPS` (e.g. 60 fps in -> 30 fps out).
    public static func shouldForwardImmediateFrame(
        lastSentNanos: UInt64,
        nowNanos: UInt64,
        requestedFPS: Int
    ) -> Bool {
        guard lastSentNanos > 0 else { return true }
        let targetIntervalNanos = UInt64(1_000_000_000 / max(1, requestedFPS))
        // Allow 18% jitter tolerance so matching 30->30 or 60->60 never drops a valid frame,
        // while 60->30 (16.6ms arrival vs 27.3ms threshold) skips every alternate surplus frame.
        let minSpacingNanos = (targetIntervalNanos * 82) / 100
        return (nowNanos &- lastSentNanos) >= minSpacingNanos
    }

    /// Pure pacing selector (OPT-03): returns `true` for uneven non-integer ratios (e.g. 60 -> 50 fps)
    /// where clocked 1-frame-buffer delivery yields smoother spacing than direct arrival gating.
    public static func shouldUseClockedPacing(estimatedInputFPS: Double, requestedFPS: Int) -> Bool {
        guard estimatedInputFPS > Double(requestedFPS) + 3.0 else { return false }
        let ratio = estimatedInputFPS / Double(max(1, requestedFPS))
        let nearestInt = round(ratio)
        return abs(ratio - nearestInt) > 0.12
    }

    private func startFramePumpLocked(fps: Int) {
        stopTimerOnlyLocked()

        let normalizedFPS = Self.normalizePumpFPS(fps)
        activeFPS = normalizedFPS
        sentFirstFrame = false
        framePacer.reset(keepRateEstimate: false)

        _ = frameBridge.openForReading()

        let intervalNanos = max(1_000_000, 1_000_000_000 / normalizedFPS)
        let newTimer = DispatchSource.makeTimerSource(flags: .strict, queue: pumpQueue)
        newTimer.schedule(
            deadline: .now(),
            repeating: .nanoseconds(intervalNanos),
            leeway: .nanoseconds(min(2_000_000, intervalNanos / 8))
        )
        newTimer.setEventHandler { [weak self] in
            self?.pumpFrameLocked()
        }
        timer = newTimer
        isTimerRunning = true
        newTimer.resume()

        Self.logger.info("Started high-precision CMIO frame pump at \(normalizedFPS)fps")
    }

    private func stopFramePumpLocked() {
        stopTimerOnlyLocked()
        lastLivePixelBuffer = nil
        framePacer.reset(keepRateEstimate: false)
        receivedUniqueInputFrameCount = 0
        cachedStandbyBuffer = nil
        cachedStandbyKey = ""
        scalePool = nil
        scalePoolWidth = 0
        scalePoolHeight = 0
        if let vt = pixelTransferSession {
            VTPixelTransferSessionInvalidate(vt)
            pixelTransferSession = nil
        }
        Self.logger.info("Stopped CMIO frame pump")
    }

    private func stopTimerOnlyLocked() {
        if let existing = timer {
            existing.setEventHandler {}
            existing.cancel()
            timer = nil
        }
        isTimerRunning = false
    }

    private func stopFramePumpSync() {
        pumpQueue.sync {
            stopFramePumpLocked()
        }
    }

    /// Returns `true` when an incoming sink frame requires hardware format conversion (e.g. `420v` NV12 -> `32BGRA`)
    /// or dimension scaling before being sent over the `32BGRA` CoreMediaIO source stream.
    public static func needsPixelFormatOrScaleConversion(
        sourceWidth: Int,
        sourceHeight: Int,
        sourcePixelFormat: OSType,
        targetWidth: Int,
        targetHeight: Int,
        targetPixelFormat: OSType = kCVPixelFormatType_32BGRA
    ) -> Bool {
        sourceWidth != targetWidth || sourceHeight != targetHeight || sourcePixelFormat != targetPixelFormat
    }

    /// Converts and/or scales an arbitrary `CVPixelBuffer` (including planar `420v` NV12) into a
    /// `kCVPixelFormatType_32BGRA` buffer matching `(width, height)` via hardware VideoToolbox.
    public func convertOrScaleForSourceOutput(_ source: CVPixelBuffer, width: Int, height: Int) -> CVPixelBuffer? {
        pumpQueue.sync {
            scalePixelBufferLocked(source, toWidth: width, height: height)
        }
    }

    // MARK: Per-Tick Frame Delivery

    /// Zero-latency direct forward of a live sink frame straight to `CMIOExtensionStream.send`.
    private func deliverBufferImmediatelyLocked(_ liveBuffer: CVPixelBuffer) {
        let nowCMTime = CMClockGetTime(CMClockGetHostTimeClock())
        let nowHostNanos = UInt64(max(0, CMTimeConvertScale(nowCMTime, timescale: 1_000_000_000, method: .default).value))
        let targetDims = deviceSource.streamSource.activeDimensions
        let targetWidth = targetDims.width
        let targetHeight = targetDims.height
        let pumpFPS = max(1, activeFPS)

        let liveW = CVPixelBufferGetWidth(liveBuffer)
        let liveH = CVPixelBufferGetHeight(liveBuffer)
        let liveFmt = CVPixelBufferGetPixelFormatType(liveBuffer)
        let outputBuffer: CVPixelBuffer
        if !Self.needsPixelFormatOrScaleConversion(
            sourceWidth: liveW,
            sourceHeight: liveH,
            sourcePixelFormat: liveFmt,
            targetWidth: targetWidth,
            targetHeight: targetHeight
        ) {
            outputBuffer = liveBuffer
        } else if let converted = scalePixelBufferLocked(liveBuffer, toWidth: targetWidth, height: targetHeight) {
            outputBuffer = converted
        } else {
            // Never forward a non-BGRA frame onto a BGRA-only source stream.
            guard liveFmt == kCVPixelFormatType_32BGRA else { return }
            outputBuffer = liveBuffer
        }

        let frameDuration = CMTime(value: 1, timescale: CMTimeScale(pumpFPS))
        let discontinuity: CMIOExtensionStream.DiscontinuityFlags = sentFirstFrame ? [] : [.time]
        if deviceSource.streamSource.sendPixelBuffer(
            outputBuffer,
            presentationTime: nowCMTime,
            duration: frameDuration,
            hostTimeInNanoseconds: nowHostNanos,
            discontinuity: discontinuity
        ) {
            sentFirstFrame = true
        }
    }

    private func pumpFrameLocked() {
        let nowMonotonicNanos = DispatchTime.now().uptimeNanoseconds

        // Unified single-owner send schedule (OPT-03): while sink frames are fresh (<250ms),
        // only clocked mode sends on timer ticks and enforces the shared next-send deadline.
        let sinkIsFresh = lastSinkFrameTimeNanos > 0 && (nowMonotonicNanos &- lastSinkFrameTimeNanos) < 250_000_000
        if !framePacer.shouldSendOnTimer(nowNanos: nowMonotonicNanos, requestedFPS: max(1, activeFPS), sinkIsFresh: sinkIsFresh) {
            return
        }

        let nowCMTime = CMClockGetTime(CMClockGetHostTimeClock())
        let nowHostNanos = UInt64(max(0, CMTimeConvertScale(nowCMTime, timescale: 1_000_000_000, method: .default).value))

        let targetDims = deviceSource.streamSource.activeDimensions
        let targetWidth = targetDims.width
        let targetHeight = targetDims.height
        let pumpFPS = max(1, activeFPS)

        // Skip SharedFrameBridge disk checks while zero-copy CMIO sink frames are actively arriving.
        let sinkActive = lastSinkFrameTimeNanos > 0 && (nowMonotonicNanos &- lastSinkFrameTimeNanos) < 1_000_000_000
        if !sinkActive {
            // Attempt to connect to SharedFrameBridge if not open yet (retry every 0.5s)
            if !frameBridge.isOpen {
                if nowMonotonicNanos &- lastBridgeOpenAttemptNanos >= 500_000_000 {
                    lastBridgeOpenAttemptNanos = nowMonotonicNanos
                    if frameBridge.openForReading() {
                        lastSequence = 0
                        Self.logger.info("Connected to SharedFrameBridge at \(self.frameBridge.fileURL.path)")
                    }
                }
            }

            // Pull latest frame from SharedFrameBridge when open
            if frameBridge.isOpen {
                if let incoming = frameBridge.readLatestFrame(lastSequence: &lastSequence) {
                    lastLivePixelBuffer = incoming
                    lastLiveFrameTimeNanos = nowMonotonicNanos
                }
            }
        }

        // Check standby timeout (>1.5s since last live frame)
        let outputBuffer: CVPixelBuffer?
        let hasFreshLiveFrame: Bool
        if lastLivePixelBuffer != nil {
            let elapsedSeconds = Double(nowMonotonicNanos &- lastLiveFrameTimeNanos) / 1_000_000_000.0
            hasFreshLiveFrame = elapsedSeconds <= standbyTimeoutSeconds
            if !hasFreshLiveFrame {
                lastLivePixelBuffer = nil
                // Re-verify shared file availability in case the host app was restarted
                if !FileManager.default.fileExists(atPath: frameBridge.fileURL.path) {
                    frameBridge.close()
                    lastSequence = 0
                }
            }
        } else {
            hasFreshLiveFrame = false
        }

        if hasFreshLiveFrame, let liveBuffer = lastLivePixelBuffer {
            let liveW = CVPixelBufferGetWidth(liveBuffer)
            let liveH = CVPixelBufferGetHeight(liveBuffer)
            let liveFmt = CVPixelBufferGetPixelFormatType(liveBuffer)
            if !Self.needsPixelFormatOrScaleConversion(
                sourceWidth: liveW,
                sourceHeight: liveH,
                sourcePixelFormat: liveFmt,
                targetWidth: targetWidth,
                targetHeight: targetHeight
            ) {
                outputBuffer = liveBuffer
            } else if let converted = scalePixelBufferLocked(liveBuffer, toWidth: targetWidth, height: targetHeight) {
                outputBuffer = converted
            } else {
                outputBuffer = (liveFmt == kCVPixelFormatType_32BGRA) ? liveBuffer : nil
            }
        } else {
            outputBuffer = standbyPixelBufferLocked(width: targetWidth, height: targetHeight, fps: pumpFPS)
        }

        guard let finalPixelBuffer = outputBuffer else { return }

        let frameDuration = CMTime(value: 1, timescale: CMTimeScale(pumpFPS))
        let discontinuity: CMIOExtensionStream.DiscontinuityFlags = sentFirstFrame ? [] : [.time]

        if deviceSource.streamSource.sendPixelBuffer(
            finalPixelBuffer,
            presentationTime: nowCMTime,
            duration: frameDuration,
            hostTimeInNanoseconds: nowHostNanos,
            discontinuity: discontinuity
        ) {
            sentFirstFrame = true
        }
    }

    // MARK: Format-Safe Rescaling

    private func ensureScalePoolLocked(width: Int, height: Int) -> CVPixelBufferPool? {
        if let existing = scalePool, scalePoolWidth == width, scalePoolHeight == height {
            return existing
        }
        let poolAttrs: [String: Any] = [
            kCVPixelBufferPoolMinimumBufferCountKey as String: 3
        ]
        let pbAttrs: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: width,
            kCVPixelBufferHeightKey as String: height,
            kCVPixelBufferCGImageCompatibilityKey as String: true,
            kCVPixelBufferCGBitmapContextCompatibilityKey as String: true,
            kCVPixelBufferIOSurfacePropertiesKey as String: [:]
        ]
        var newPool: CVPixelBufferPool?
        let status = CVPixelBufferPoolCreate(kCFAllocatorDefault, poolAttrs as CFDictionary, pbAttrs as CFDictionary, &newPool)
        guard status == kCVReturnSuccess, let created = newPool else { return nil }
        scalePool = created
        scalePoolWidth = width
        scalePoolHeight = height
        return created
    }

    private func ensurePixelTransferSessionLocked() -> VTPixelTransferSession? {
        if let existing = pixelTransferSession {
            return existing
        }
        var session: VTPixelTransferSession?
        let status = VTPixelTransferSessionCreate(allocator: kCFAllocatorDefault, pixelTransferSessionOut: &session)
        guard status == noErr, let created = session else { return nil }
        VTSessionSetProperty(created, key: kVTPixelTransferPropertyKey_ScalingMode, value: kVTScalingMode_Letterbox)
        VTSessionSetProperty(created, key: kVTPixelTransferPropertyKey_RealTime, value: kCFBooleanTrue)
        pixelTransferSession = created
        return created
    }

    private func scalePixelBufferLocked(_ source: CVPixelBuffer, toWidth width: Int, height: Int) -> CVPixelBuffer? {
        guard let pool = ensureScalePoolLocked(width: width, height: height) else { return nil }

        var dstOpt: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &dstOpt) == kCVReturnSuccess,
              let dst = dstOpt else {
            return nil
        }

        // Fast path: Apple Silicon hardware IOSurfaceAccelerator scaling via VideoToolbox (<0.5% CPU).
        if let vtSession = ensurePixelTransferSessionLocked(),
           VTPixelTransferSessionTransferImage(vtSession, from: source, to: dst) == noErr {
            return dst
        }

        // CoreGraphics software fallback if hardware transfer session is unavailable (non-planar BGRA only).
        guard !CVPixelBufferIsPlanar(source),
              CVPixelBufferGetPixelFormatType(source) == kCVPixelFormatType_32BGRA else {
            return nil
        }
        CVPixelBufferLockBaseAddress(source, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(source, .readOnly) }
        CVPixelBufferLockBaseAddress(dst, [])
        defer { CVPixelBufferUnlockBaseAddress(dst, []) }

        guard let srcBase = CVPixelBufferGetBaseAddress(source),
              let dstBase = CVPixelBufferGetBaseAddress(dst) else {
            return nil
        }

        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue

        guard let srcCtx = CGContext(
            data: srcBase,
            width: CVPixelBufferGetWidth(source),
            height: CVPixelBufferGetHeight(source),
            bitsPerComponent: 8,
            bytesPerRow: CVPixelBufferGetBytesPerRow(source),
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ),
        let srcImage = srcCtx.makeImage(),
        let dstCtx = CGContext(
            data: dstBase,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: CVPixelBufferGetBytesPerRow(dst),
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ) else {
            return nil
        }

        dstCtx.interpolationQuality = .medium
        dstCtx.setFillColor(CGColor(red: 0.04, green: 0.05, blue: 0.08, alpha: 1.0))
        dstCtx.fill(CGRect(x: 0, y: 0, width: width, height: height))

        // Aspect-fit source into target frame to preserve geometry without distortion
        let srcW = CGFloat(CVPixelBufferGetWidth(source))
        let srcH = CGFloat(CVPixelBufferGetHeight(source))
        let dstW = CGFloat(width)
        let dstH = CGFloat(height)
        let scale = min(dstW / max(1, srcW), dstH / max(1, srcH))
        let drawW = srcW * scale
        let drawH = srcH * scale
        let drawRect = CGRect(x: (dstW - drawW) * 0.5, y: (dstH - drawH) * 0.5, width: drawW, height: drawH)
        dstCtx.draw(srcImage, in: drawRect)

        return dst
    }

    // MARK: Standby Slate Renderer

    private func standbyPixelBufferLocked(width: Int, height: Int, fps: Int) -> CVPixelBuffer? {
        let key = "\(width)x\(height)@\(fps)"
        if let cached = cachedStandbyBuffer, cachedStandbyKey == key {
            return cached
        }
        guard let created = Self.makeStandbyPixelBuffer(width: width, height: height, fps: fps) else {
            return cachedStandbyBuffer
        }
        cachedStandbyBuffer = created
        cachedStandbyKey = key
        return created
    }

    /// Generates a crisp, anti-aliased BGRA standby slate (`"PrismCam Studio Virtual Camera — Ready"`)
    /// using CoreGraphics + CoreText.
    public static func makeStandbyPixelBuffer(width: Int, height: Int, fps: Int = 30) -> CVPixelBuffer? {
        guard width > 0, height > 0 else { return nil }

        let attrs: [String: Any] = [
            kCVPixelBufferCGImageCompatibilityKey as String: true,
            kCVPixelBufferCGBitmapContextCompatibilityKey as String: true,
            kCVPixelBufferMetalCompatibilityKey as String: true,
            kCVPixelBufferIOSurfacePropertiesKey as String: [:]
        ]

        var pixelBufferOpt: CVPixelBuffer?
        let status = CVPixelBufferCreate(
            kCFAllocatorDefault,
            width,
            height,
            kCVPixelFormatType_32BGRA,
            attrs as CFDictionary,
            &pixelBufferOpt
        )
        guard status == kCVReturnSuccess, let pixelBuffer = pixelBufferOpt else {
            return nil
        }

        CVPixelBufferLockBaseAddress(pixelBuffer, [])
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, []) }

        guard let baseAddress = CVPixelBufferGetBaseAddress(pixelBuffer) else {
            return nil
        }

        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
        let bytesPerRow = CVPixelBufferGetBytesPerRow(pixelBuffer)

        guard let ctx = CGContext(
            data: baseAddress,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: bytesPerRow,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ) else {
            return nil
        }

        let w = CGFloat(width)
        let h = CGFloat(height)
        let scale = h / 1080.0

        // 1. Studio dark radial/linear gradient backdrop
        let bgColors = [
            CGColor(red: 0.055, green: 0.075, blue: 0.125, alpha: 1.0),
            CGColor(red: 0.095, green: 0.125, blue: 0.205, alpha: 1.0),
            CGColor(red: 0.045, green: 0.058, blue: 0.098, alpha: 1.0)
        ] as CFArray
        let locations: [CGFloat] = [0.0, 0.52, 1.0]
        if let gradient = CGGradient(colorsSpace: colorSpace, colors: bgColors, locations: locations) {
            ctx.drawLinearGradient(
                gradient,
                start: CGPoint(x: 0, y: h),
                end: CGPoint(x: w, y: 0),
                options: []
            )
        } else {
            ctx.setFillColor(CGColor(red: 0.06, green: 0.08, blue: 0.13, alpha: 1.0))
            ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
        }

        // 2. Subtle broadcast alignment grid
        ctx.saveGState()
        ctx.setStrokeColor(CGColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 0.035))
        ctx.setLineWidth(max(1.0, 1.0 * scale))
        let gridStep = 90.0 * scale
        var gx: CGFloat = gridStep
        while gx < w {
            ctx.move(to: CGPoint(x: gx, y: 0))
            ctx.addLine(to: CGPoint(x: gx, y: h))
            gx += gridStep
        }
        var gy: CGFloat = gridStep
        while gy < h {
            ctx.move(to: CGPoint(x: 0, y: gy))
            ctx.addLine(to: CGPoint(x: w, y: gy))
            gy += gridStep
        }
        ctx.strokePath()
        ctx.restoreGState()

        // 3. Soft center accent glow
        let glowColors = [
            CGColor(red: 0.22, green: 0.56, blue: 0.98, alpha: 0.22),
            CGColor(red: 0.22, green: 0.56, blue: 0.98, alpha: 0.0)
        ] as CFArray
        if let glow = CGGradient(colorsSpace: colorSpace, colors: glowColors, locations: [0.0, 1.0]) {
            ctx.drawRadialGradient(
                glow,
                startCenter: CGPoint(x: w * 0.5, y: h * 0.54),
                startRadius: 20 * scale,
                endCenter: CGPoint(x: w * 0.5, y: h * 0.54),
                endRadius: 420 * scale,
                options: []
            )
        }

        // 4. Frosted studio card container
        let cardW = min(w * 0.72, 1180.0 * scale)
        let cardH = 380.0 * scale
        let cardRect = CGRect(x: (w - cardW) * 0.5, y: (h - cardH) * 0.5, width: cardW, height: cardH)
        let cardPath = CGPath(
            roundedRect: cardRect,
            cornerWidth: 28.0 * scale,
            cornerHeight: 28.0 * scale,
            transform: nil
        )

        ctx.saveGState()
        ctx.addPath(cardPath)
        ctx.setFillColor(CGColor(red: 0.08, green: 0.10, blue: 0.16, alpha: 0.84))
        ctx.fillPath()
        ctx.addPath(cardPath)
        ctx.setStrokeColor(CGColor(red: 0.35, green: 0.62, blue: 1.0, alpha: 0.35))
        ctx.setLineWidth(2.0 * scale)
        ctx.strokePath()
        ctx.restoreGState()

        // 5. Geometric Prism emblem above title
        let prismCenterY = cardRect.maxY - 96.0 * scale
        let prismSize = 44.0 * scale
        let prismPath = CGMutablePath()
        prismPath.move(to: CGPoint(x: w * 0.5, y: prismCenterY + prismSize * 0.85))
        prismPath.addLine(to: CGPoint(x: w * 0.5 + prismSize, y: prismCenterY - prismSize * 0.65))
        prismPath.addLine(to: CGPoint(x: w * 0.5 - prismSize, y: prismCenterY - prismSize * 0.65))
        prismPath.closeSubpath()

        ctx.saveGState()
        ctx.addPath(prismPath)
        ctx.setFillColor(CGColor(red: 0.24, green: 0.58, blue: 0.99, alpha: 0.25))
        ctx.fillPath()
        ctx.addPath(prismPath)
        ctx.setStrokeColor(CGColor(red: 0.42, green: 0.76, blue: 1.0, alpha: 0.95))
        ctx.setLineWidth(3.0 * scale)
        ctx.setLineJoin(.round)
        ctx.strokePath()
        ctx.restoreGState()

        // 6. Crisp CoreText typography
        ctx.textMatrix = .identity
        ctx.setAllowsAntialiasing(true)
        ctx.setShouldAntialias(true)
        ctx.setAllowsFontSmoothing(true)

        drawCenteredText(
            "PrismCam Studio Virtual Camera — Ready",
            in: ctx,
            centerX: w * 0.5,
            baselineY: cardRect.midY - 6.0 * scale,
            fontName: "HelveticaNeue-Bold",
            fontSize: 42.0 * scale,
            color: CGColor(red: 0.96, green: 0.98, blue: 1.0, alpha: 1.0)
        )

        drawCenteredText(
            "Launch PrismCam Studio to stream live video  •  \(width)×\(height) @ \(fps) fps",
            in: ctx,
            centerX: w * 0.5,
            baselineY: cardRect.midY - 64.0 * scale,
            fontName: "HelveticaNeue-Medium",
            fontSize: 22.0 * scale,
            color: CGColor(red: 0.68, green: 0.78, blue: 0.92, alpha: 0.92)
        )

        drawCenteredText(
            "COREMEDIAIO CAMERA EXTENSION  •  APPLE SILICON",
            in: ctx,
            centerX: w * 0.5,
            baselineY: cardRect.minY + 42.0 * scale,
            fontName: "HelveticaNeue-Medium",
            fontSize: 15.0 * scale,
            color: CGColor(red: 0.42, green: 0.72, blue: 1.0, alpha: 0.85)
        )

        return pixelBuffer
    }

    private static func drawCenteredText(
        _ text: String,
        in context: CGContext,
        centerX: CGFloat,
        baselineY: CGFloat,
        fontName: String,
        fontSize: CGFloat,
        color: CGColor
    ) {
        let font = CTFontCreateWithName(fontName as CFString, max(8.0, fontSize), nil)
        let attributes: [CFString: Any] = [
            kCTFontAttributeName: font,
            kCTForegroundColorAttributeName: color
        ]
        let attrString = CFAttributedStringCreate(kCFAllocatorDefault, text as CFString, attributes as CFDictionary)!
        let line = CTLineCreateWithAttributedString(attrString)
        let bounds = CTLineGetBoundsWithOptions(line, .useOpticalBounds)
        let drawX = centerX - bounds.width * 0.5 - bounds.origin.x
        context.textPosition = CGPoint(x: drawX, y: baselineY)
        CTLineDraw(line, context)
    }
}
