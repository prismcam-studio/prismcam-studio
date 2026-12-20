import Foundation
import AVFoundation
import CoreGraphics
import CoreMedia
import CoreVideo
import ImageIO
import UniformTypeIdentifiers
import PrismCamCore

// MARK: - Recorder Errors

public enum VideoRecorderError: LocalizedError {
    case alreadyRecording
    case cannotCreateOutputDirectory(String)
    case cannotAddVideoInput
    case cannotAddAudioInput
    case failedToStartWriting(String)

    public var errorDescription: String? {
        switch self {
        case .alreadyRecording:
            return "A recording session is already in progress."
        case .cannotCreateOutputDirectory(let path):
            return "Unable to create recording output directory at \(path)."
        case .cannotAddVideoInput:
            return "AVAssetWriter could not attach the configured hardware video encoder input."
        case .cannotAddAudioInput:
            return "AVAssetWriter could not attach the AAC audio encoder input."
        case .failedToStartWriting(let reason):
            return "AVAssetWriter failed to start writing: \(reason)"
        }
    }
}

public enum SnapshotError: LocalizedError {
    case cannotCreateDirectory(String)
    case unsupportedFormat(String)
    case cannotCreateImageDestination
    case failedToFinalizeImage

    public var errorDescription: String? {
        switch self {
        case .cannotCreateDirectory(let path):
            return "Unable to create snapshot directory at \(path)."
        case .unsupportedFormat(let format):
            return "Unsupported snapshot image format '\(format)'. Use 'png' or 'jpg'."
        case .cannotCreateImageDestination:
            return "Could not create ImageIO destination for snapshot."
        case .failedToFinalizeImage:
            return "Failed to finalize snapshot image file on disk."
        }
    }
}

// MARK: - Hardware-Accelerated Video Recorder

/// Hardware-accelerated macOS video & audio recorder backed by `AVAssetWriter`
/// supporting H.264, HEVC/H.265, and Apple ProRes 422 with real-time AAC stereo audio and pause/resume.
public final class VideoRecorder: @unchecked Sendable {

    // MARK: - Public Thread-Safe State

    public var isRecording: Bool {
        stateLock.withLock { _isRecording }
    }

    public var isPaused: Bool {
        stateLock.withLock { _isPaused }
    }

    public var currentOutputURL: URL? {
        stateLock.withLock { _currentOutputURL }
    }

    public var elapsedDurationSeconds: Double {
        stateLock.withLock {
            guard _isRecording, let startWall = _recordingWallStart else {
                return _lastCompletedDurationSeconds
            }
            let referenceNow = _isPaused ? (_pauseWallStart ?? CFAbsoluteTimeGetCurrent()) : CFAbsoluteTimeGetCurrent()
            return max(0.0, referenceNow - startWall - _accumulatedPausedWallSeconds)
        }
    }

    public var currentFileSizeBytes: Int64 {
        guard let url = currentOutputURL else { return 0 }
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let fileSize = attrs[.size] as? NSNumber else {
            return 0
        }
        return fileSize.int64Value
    }

    /// Last non-fatal writer error message, if any.
    public var lastError: String? {
        stateLock.withLock { _lastError }
    }

    /// Whether `AVAssetWriter` is configured to write crash-safe 5-second movie fragments.
    public var isCrashSafeFragmented: Bool { true }

    // MARK: - Private State

    private let writerQueue = DispatchQueue(label: "com.prismcam.videorecorder.writer", qos: .userInitiated)
    private let stateLock = NSLock()

    // Protected by stateLock
    private var _isRecording: Bool = false
    private var _isPaused: Bool = false
    private var _currentOutputURL: URL?
    private var _recordingWallStart: CFAbsoluteTime?
    private var _pauseWallStart: CFAbsoluteTime?
    private var _accumulatedPausedWallSeconds: Double = 0
    private var _lastCompletedDurationSeconds: Double = 0
    private var _lastError: String?

    // Accessed strictly on writerQueue
    private var assetWriter: AVAssetWriter?
    private var videoInput: AVAssetWriterInput?
    private var pixelBufferAdaptor: AVAssetWriterInputPixelBufferAdaptor?
    private var audioInput: AVAssetWriterInput?

    private var sessionStarted: Bool = false
    private var sessionStartTime: CMTime = .invalid
    private var lastRawVideoPTS: CMTime = .invalid
    private var lastAdjustedVideoPTS: CMTime = .invalid
    private var lastAdjustedAudioPTS: CMTime = .invalid
    private var totalPausedCMDuration: CMTime = .zero
    private var pauseAnchorPTS: CMTime = .invalid
    private var pendingPauseSync: Bool = false
    private var targetFPS: Int = 30
    private var appendedVideoFrameCount: Int64 = 0
    private var appendedAudioSampleCount: Int64 = 0

    // MARK: - Lifecycle

    public init() {}

    // MARK: - Start Recording

    /// Configures and starts a new hardware-accelerated recording session, returning the output file URL.
    @discardableResult
    public func startRecording(
        config: RecordingConfig,
        resolution: OutputResolution,
        fps: Int
    ) throws -> URL {
        let alreadyActive = stateLock.withLock { _isRecording }
        if alreadyActive {
            throw VideoRecorderError.alreadyRecording
        }

        let safeFPS = max(1, min(120, fps))
        let directoryPath = (config.outputDirectory as NSString).expandingTildeInPath
        let directoryURL = URL(fileURLWithPath: directoryPath, isDirectory: true)

        do {
            try FileManager.default.createDirectory(at: directoryURL, withIntermediateDirectories: true)
        } catch {
            throw VideoRecorderError.cannotCreateOutputDirectory(directoryURL.path)
        }

        // ProRes 422 requires a QuickTime (.mov) container.
        let normalizedFormat = config.fileFormat.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        let useMOV = config.codec == .proRes422 || normalizedFormat == "mov"
        let fileExtension = useMOV ? "mov" : "mp4"
        let avFileType: AVFileType = useMOV ? .mov : .mp4

        let outputURL = Self.makeUniqueRecordingURL(in: directoryURL, fileExtension: fileExtension)
        if FileManager.default.fileExists(atPath: outputURL.path) {
            try? FileManager.default.removeItem(at: outputURL)
        }

        let writer = try AVAssetWriter(outputURL: outputURL, fileType: avFileType)
        // Crash-safe fragmented MP4/MOV: flush recoverable movie fragments every 5 seconds.
        // AVAssetWriter forbids shouldOptimizeForNetworkUse = true when movieFragmentInterval is valid
        // (raises NSInvalidArgumentException), so explicitly disable network optimization.
        writer.shouldOptimizeForNetworkUse = false
        writer.movieFragmentInterval = CMTime(seconds: 5, preferredTimescale: 600)

        // Hardware-accelerated video encoder settings
        let videoSettings = Self.makeVideoSettings(config: config, resolution: resolution, fps: safeFPS)
        let vInput = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings)
        vInput.expectsMediaDataInRealTime = true

        guard writer.canAdd(vInput) else {
            throw VideoRecorderError.cannotAddVideoInput
        }
        writer.add(vInput)

        // Pass `nil` sourcePixelBufferAttributes for H.264/HEVC so AVAssetWriter natively ingests
        // zero-copy NV12 (`420v`) AND `32BGRA` IOSurfaces directly into Apple's Media Engine without
        // allocating a redundant pixel buffer pool or color-converting.
        let sourcePixelBufferAttributes: [String: Any]?
        if config.codec == .proRes422 {
            sourcePixelBufferAttributes = [
                kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_32BGRA),
                kCVPixelBufferWidthKey as String: resolution.width,
                kCVPixelBufferHeightKey as String: resolution.height,
                kCVPixelBufferMetalCompatibilityKey as String: true
            ]
        } else {
            sourcePixelBufferAttributes = nil
        }
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: vInput,
            sourcePixelBufferAttributes: sourcePixelBufferAttributes
        )

        // Real-time AAC stereo audio input
        let audioBitrate = max(64, min(512, config.audioBitrateKbps)) * 1000
        let audioSettings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: 48_000,
            AVNumberOfChannelsKey: 2,
            AVEncoderBitRateKey: audioBitrate
        ]
        let aInput = AVAssetWriterInput(mediaType: .audio, outputSettings: audioSettings)
        aInput.expectsMediaDataInRealTime = true

        guard writer.canAdd(aInput) else {
            throw VideoRecorderError.cannotAddAudioInput
        }
        writer.add(aInput)

        guard writer.startWriting() else {
            let reason = writer.error?.localizedDescription ?? "Unknown AVAssetWriter error"
            throw VideoRecorderError.failedToStartWriting(reason)
        }

        writerQueue.sync {
            self.assetWriter = writer
            self.videoInput = vInput
            self.pixelBufferAdaptor = adaptor
            self.audioInput = aInput
            self.sessionStarted = false
            self.sessionStartTime = .invalid
            self.lastRawVideoPTS = .invalid
            self.lastAdjustedVideoPTS = .invalid
            self.lastAdjustedAudioPTS = .invalid
            self.totalPausedCMDuration = .zero
            self.pauseAnchorPTS = .invalid
            self.pendingPauseSync = false
            self.targetFPS = safeFPS
            self.appendedVideoFrameCount = 0
            self.appendedAudioSampleCount = 0
        }

        stateLock.withLock {
            _isRecording = true
            _isPaused = false
            _currentOutputURL = outputURL
            _recordingWallStart = CFAbsoluteTimeGetCurrent()
            _pauseWallStart = nil
            _accumulatedPausedWallSeconds = 0
            _lastCompletedDurationSeconds = 0
            _lastError = nil
        }

        return outputURL
    }

    // MARK: - Append Video & Audio

    /// Appends a BGRA `CVPixelBuffer` video frame at `presentationTime` to the active recording.
    public func appendVideoFrame(_ pixelBuffer: CVPixelBuffer, presentationTime: CMTime) {
        let active = stateLock.withLock { _isRecording && !_isPaused }
        guard active else { return }

        writerQueue.async { [weak self] in
            guard let self,
                  let writer = self.assetWriter,
                  let vInput = self.videoInput,
                  let adaptor = self.pixelBufferAdaptor,
                  writer.status == .writing else {
                return
            }

            // Double-check pause state on writerQueue
            let paused = self.stateLock.withLock { self._isPaused || !self._isRecording }
            guard !paused else { return }

            let incomingPTS: CMTime
            if presentationTime.isValid && !presentationTime.isIndefinite {
                incomingPTS = presentationTime
            } else {
                incomingPTS = CMTime(value: self.appendedVideoFrameCount, timescale: CMTimeScale(self.targetFPS))
            }

            // Adjust pause offset on the first frame arriving after resume()
            if self.pendingPauseSync {
                if self.pauseAnchorPTS.isValid {
                    let delta = CMTimeSubtract(incomingPTS, self.pauseAnchorPTS)
                    if delta.isValid && CMTimeCompare(delta, .zero) > 0 {
                        self.totalPausedCMDuration = CMTimeAdd(self.totalPausedCMDuration, delta)
                    }
                }
                self.pendingPauseSync = false
                self.pauseAnchorPTS = .invalid
            }

            let adjustedPTS = CMTimeSubtract(incomingPTS, self.totalPausedCMDuration)

            if !self.sessionStarted {
                writer.startSession(atSourceTime: adjustedPTS)
                self.sessionStarted = true
                self.sessionStartTime = adjustedPTS
            }

            // Enforce strictly increasing timestamps for AVAssetWriter stability
            if self.lastAdjustedVideoPTS.isValid && CMTimeCompare(adjustedPTS, self.lastAdjustedVideoPTS) <= 0 {
                return
            }

            guard vInput.isReadyForMoreMediaData else { return }

            if adaptor.append(pixelBuffer, withPresentationTime: adjustedPTS) {
                self.lastRawVideoPTS = incomingPTS
                self.lastAdjustedVideoPTS = adjustedPTS
                self.appendedVideoFrameCount += 1
            } else if let error = writer.error {
                self.stateLock.withLock {
                    self._lastError = error.localizedDescription
                }
            }
        }
    }

    /// Appends a mixed `AVAudioPCMBuffer` at `time` to the active recording's AAC track.
    public func appendAudioBuffer(_ buffer: AVAudioPCMBuffer, at time: CMTime) {
        let active = stateLock.withLock { _isRecording && !_isPaused }
        guard active, buffer.frameLength > 0 else { return }

        // Copy PCM buffer eagerly before dispatching so caller's buffer can be recycled safely.
        guard let copiedBuffer = Self.copyPCMBuffer(buffer) else { return }

        writerQueue.async { [weak self] in
            guard let self,
                  let writer = self.assetWriter,
                  let aInput = self.audioInput,
                  writer.status == .writing,
                  self.sessionStarted else {
                return
            }

            let paused = self.stateLock.withLock { self._isPaused || !self._isRecording }
            guard !paused, !self.pendingPauseSync else { return }
            guard aInput.isReadyForMoreMediaData else { return }

            let sampleRate = max(8_000.0, copiedBuffer.format.sampleRate)
            let bufDuration = CMTime(value: Int64(copiedBuffer.frameLength), timescale: CMTimeScale(sampleRate))
            let adjustedPTS: CMTime
            if time.isValid && !time.isIndefinite {
                let candidate = CMTimeSubtract(time, self.totalPausedCMDuration)
                // If audio timestamp is on a mismatched clock epoch (>5s away from video), align smoothly to live video timeline
                if self.lastAdjustedVideoPTS.isValid &&
                    abs(CMTimeGetSeconds(candidate) - CMTimeGetSeconds(self.lastAdjustedVideoPTS)) > 5.0 {
                    adjustedPTS = self.alignedAudioFallbackPTS(bufferDuration: bufDuration)
                } else {
                    adjustedPTS = candidate
                }
            } else {
                adjustedPTS = self.alignedAudioFallbackPTS(bufferDuration: bufDuration)
            }

            // Never append audio before the writer session start time or out of order
            if self.sessionStartTime.isValid && CMTimeCompare(adjustedPTS, self.sessionStartTime) < 0 {
                return
            }
            if self.lastAdjustedAudioPTS.isValid && CMTimeCompare(adjustedPTS, self.lastAdjustedAudioPTS) <= 0 {
                return
            }

            guard let sampleBuffer = Self.makeAudioSampleBuffer(from: copiedBuffer, presentationTime: adjustedPTS) else {
                return
            }

            if aInput.append(sampleBuffer) {
                self.lastAdjustedAudioPTS = adjustedPTS
                self.appendedAudioSampleCount += Int64(copiedBuffer.frameLength)
            } else if let error = writer.error {
                self.stateLock.withLock {
                    self._lastError = error.localizedDescription
                }
            }
        }
    }

    // MARK: - Pause / Resume / Stop

    /// Pauses frame & audio appending while keeping the output file open and A/V timestamps aligned on resume.
    public func pause() {
        let shouldPause: Bool = stateLock.withLock {
            guard _isRecording && !_isPaused else { return false }
            _isPaused = true
            _pauseWallStart = CFAbsoluteTimeGetCurrent()
            return true
        }
        guard shouldPause else { return }

        writerQueue.async { [weak self] in
            guard let self else { return }
            let nowHost = CMClockGetTime(CMClockGetHostTimeClock())
            if self.lastRawVideoPTS.isValid &&
                abs(CMTimeGetSeconds(nowHost) - CMTimeGetSeconds(self.lastRawVideoPTS)) < 0.25 {
                self.pauseAnchorPTS = self.lastRawVideoPTS
            } else if self.lastRawVideoPTS.isValid {
                self.pauseAnchorPTS = nowHost
            } else {
                self.pauseAnchorPTS = .invalid
            }
            self.pendingPauseSync = true
        }
    }

    /// Computes a drift-free fallback audio PTS aligned to the active adjusted video clock (resyncs across pauses!).
    private func alignedAudioFallbackPTS(bufferDuration: CMTime) -> CMTime {
        if lastAdjustedAudioPTS.isValid {
            let contiguous = CMTimeAdd(lastAdjustedAudioPTS, bufferDuration)
            if lastAdjustedVideoPTS.isValid &&
                CMTimeGetSeconds(lastAdjustedVideoPTS) - CMTimeGetSeconds(contiguous) > 0.12 {
                // Re-anchor forward cleanly after pause/resume or brief drop so audio never drifts early
                return lastAdjustedVideoPTS
            }
            return contiguous
        }
        return lastAdjustedVideoPTS.isValid ? lastAdjustedVideoPTS : sessionStartTime
    }

    /// Resumes a paused recording seamlessly.
    public func resume() {
        stateLock.withLock {
            guard _isRecording && _isPaused else { return }
            if let pauseStart = _pauseWallStart {
                _accumulatedPausedWallSeconds += max(0, CFAbsoluteTimeGetCurrent() - pauseStart)
            }
            _pauseWallStart = nil
            _isPaused = false
        }
    }

    /// Finalizes the active recording asynchronously and returns the finalized output file URL (or `nil` if no frames were recorded).
    public func stopRecording() async -> URL? {
        let activeURL: URL? = stateLock.withLock {
            guard _isRecording else { return nil }
            let finalDuration: Double
            if let startWall = _recordingWallStart {
                let ref = _isPaused ? (_pauseWallStart ?? CFAbsoluteTimeGetCurrent()) : CFAbsoluteTimeGetCurrent()
                finalDuration = max(0, ref - startWall - _accumulatedPausedWallSeconds)
            } else {
                finalDuration = 0
            }
            _lastCompletedDurationSeconds = finalDuration
            _isRecording = false
            _isPaused = false
            _recordingWallStart = nil
            _pauseWallStart = nil
            _accumulatedPausedWallSeconds = 0
            return _currentOutputURL
        }

        guard let outputURL = activeURL else { return nil }

        return await withCheckedContinuation { continuation in
            writerQueue.async { [weak self] in
                guard let self else {
                    continuation.resume(returning: nil)
                    return
                }
                guard let writer = self.assetWriter else {
                    self.resetWriterReferencesLocked()
                    continuation.resume(returning: nil)
                    return
                }

                let hadSession = self.sessionStarted && self.appendedVideoFrameCount > 0
                if !hadSession || writer.status != .writing {
                    writer.cancelWriting()
                    try? FileManager.default.removeItem(at: outputURL)
                    self.resetWriterReferencesLocked()
                    self.stateLock.withLock { self._currentOutputURL = nil }
                    continuation.resume(returning: nil)
                    return
                }

                self.videoInput?.markAsFinished()
                self.audioInput?.markAsFinished()

                writer.finishWriting { [weak self] in
                    let finalStatus = writer.status
                    let writerError = writer.error
                    self?.writerQueue.async {
                        self?.resetWriterReferencesLocked()
                    }
                    if finalStatus == .completed {
                        continuation.resume(returning: outputURL)
                    } else {
                        self?.stateLock.withLock {
                            self?._lastError = writerError?.localizedDescription ?? "Recording failed to finalize."
                        }
                        continuation.resume(returning: nil)
                    }
                }
            }
        }
    }

    // MARK: - Private Helpers

    private func resetWriterReferencesLocked() {
        assetWriter = nil
        videoInput = nil
        pixelBufferAdaptor = nil
        audioInput = nil
        sessionStarted = false
        sessionStartTime = .invalid
        lastRawVideoPTS = .invalid
        lastAdjustedVideoPTS = .invalid
        lastAdjustedAudioPTS = .invalid
        totalPausedCMDuration = .zero
        pauseAnchorPTS = .invalid
        pendingPauseSync = false
        appendedVideoFrameCount = 0
        appendedAudioSampleCount = 0
    }

    private static func makeVideoSettings(
        config: RecordingConfig,
        resolution: OutputResolution,
        fps: Int
    ) -> [String: Any] {
        let codecType: AVVideoCodecType
        switch config.codec {
        case .h264:
            codecType = .h264
        case .hevc:
            codecType = .hevc
        case .proRes422:
            codecType = .proRes422
        }

        var settings: [String: Any] = [
            AVVideoCodecKey: codecType,
            AVVideoWidthKey: resolution.width,
            AVVideoHeightKey: resolution.height
        ]

        if config.codec == .h264 || config.codec == .hevc {
            let bitrateBps = max(500, config.videoBitrateKbps) * 1000
            var compression: [String: Any] = [
                AVVideoAverageBitRateKey: bitrateBps,
                AVVideoExpectedSourceFrameRateKey: fps,
                AVVideoMaxKeyFrameIntervalKey: fps * 2,
                AVVideoAllowFrameReorderingKey: false
            ]
            if config.codec == .h264 {
                compression[AVVideoProfileLevelKey] = AVVideoProfileLevelH264HighAutoLevel
            }
            settings[AVVideoCompressionPropertiesKey] = compression
        }

        return settings
    }

    private static func makeUniqueRecordingURL(in directory: URL, fileExtension: String) -> URL {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd_HH-mm-ss"
        let baseStamp = formatter.string(from: Date())

        var candidate = directory.appendingPathComponent("PrismCam_\(baseStamp).\(fileExtension)")
        var suffix = 1
        while FileManager.default.fileExists(atPath: candidate.path) {
            candidate = directory.appendingPathComponent("PrismCam_\(baseStamp)_\(suffix).\(fileExtension)")
            suffix += 1
        }
        return candidate
    }

    private static func copyPCMBuffer(_ source: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        guard source.frameLength > 0,
              let copy = AVAudioPCMBuffer(pcmFormat: source.format, frameCapacity: source.frameLength) else {
            return nil
        }
        copy.frameLength = source.frameLength

        let srcList = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: source.audioBufferList))
        let dstList = UnsafeMutableAudioBufferListPointer(copy.mutableAudioBufferList)
        let count = min(srcList.count, dstList.count)
        for i in 0..<count {
            guard let srcData = srcList[i].mData, let dstData = dstList[i].mData else { continue }
            let bytes = min(Int(srcList[i].mDataByteSize), Int(dstList[i].mDataByteSize))
            memcpy(dstData, srcData, bytes)
            dstList[i].mDataByteSize = UInt32(bytes)
        }
        return copy
    }

    private static func makeAudioSampleBuffer(
        from buffer: AVAudioPCMBuffer,
        presentationTime: CMTime
    ) -> CMSampleBuffer? {
        let sampleRate = max(8_000.0, buffer.format.sampleRate)
        var timing = CMSampleTimingInfo(
            duration: CMTime(value: 1, timescale: CMTimeScale(sampleRate)),
            presentationTimeStamp: presentationTime,
            decodeTimeStamp: .invalid
        )

        var sampleBuffer: CMSampleBuffer?
        let createStatus = CMSampleBufferCreate(
            allocator: kCFAllocatorDefault,
            dataBuffer: nil,
            dataReady: false,
            makeDataReadyCallback: nil,
            refcon: nil,
            formatDescription: buffer.format.formatDescription,
            sampleCount: CMItemCount(buffer.frameLength),
            sampleTimingEntryCount: 1,
            sampleTimingArray: &timing,
            sampleSizeEntryCount: 0,
            sampleSizeArray: nil,
            sampleBufferOut: &sampleBuffer
        )
        guard createStatus == noErr, let sb = sampleBuffer else { return nil }

        let dataStatus = CMSampleBufferSetDataBufferFromAudioBufferList(
            sb,
            blockBufferAllocator: kCFAllocatorDefault,
            blockBufferMemoryAllocator: kCFAllocatorDefault,
            flags: kCMSampleBufferFlag_AudioBufferList_Assure16ByteAlignment,
            bufferList: buffer.audioBufferList
        )
        guard dataStatus == noErr else { return nil }
        return sb
    }
}

// MARK: - Snapshot Manager

/// Saves full-resolution still snapshots (`PNG` or `JPEG`) with timestamped filenames.
public enum SnapshotManager {

    /// Default snapshot directory (`~/Pictures/PrismCam`).
    public static var defaultDirectory: URL {
        URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
            .appendingPathComponent("Pictures", isDirectory: true)
            .appendingPathComponent("PrismCam", isDirectory: true)
    }

    /// Saves `cgImage` to `directory` (defaults to `~/Pictures/PrismCam`) in the requested format (`"png"` or `"jpg"`/`"jpeg"`).
    @discardableResult
    public static func saveSnapshot(
        cgImage: CGImage,
        directory: URL? = nil,
        format: String = "png"
    ) throws -> URL {
        let targetDir = directory ?? defaultDirectory
        do {
            try FileManager.default.createDirectory(at: targetDir, withIntermediateDirectories: true)
        } catch {
            throw SnapshotError.cannotCreateDirectory(targetDir.path)
        }

        let normalized = format.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        let utType: UTType
        let ext: String
        var properties: [CFString: Any] = [:]

        switch normalized {
        case "png", "":
            utType = .png
            ext = "png"
        case "jpg", "jpeg":
            utType = .jpeg
            ext = "jpg"
            properties[kCGImageDestinationLossyCompressionQuality] = 0.94
        default:
            throw SnapshotError.unsupportedFormat(format)
        }

        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd_HH-mm-ss-SSS"
        let timestamp = formatter.string(from: Date())

        var outputURL = targetDir.appendingPathComponent("PrismCam_Snapshot_\(timestamp).\(ext)")
        var counter = 1
        while FileManager.default.fileExists(atPath: outputURL.path) {
            outputURL = targetDir.appendingPathComponent("PrismCam_Snapshot_\(timestamp)_\(counter).\(ext)")
            counter += 1
        }

        guard let destination = CGImageDestinationCreateWithURL(
            outputURL as CFURL,
            utType.identifier as CFString,
            1,
            nil
        ) else {
            throw SnapshotError.cannotCreateImageDestination
        }

        CGImageDestinationAddImage(destination, cgImage, properties.isEmpty ? nil : (properties as CFDictionary))
        guard CGImageDestinationFinalize(destination) else {
            throw SnapshotError.failedToFinalizeImage
        }

        return outputURL
    }
}
