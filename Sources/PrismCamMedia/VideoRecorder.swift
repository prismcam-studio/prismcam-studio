import Foundation
import Darwin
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
    case finalizingPreviousRecording
    case cannotCreateOutputDirectory(String)
    case cannotAddVideoInput
    case cannotAddAudioInput
    case failedToStartWriting(String)

    public var errorDescription: String? {
        switch self {
        case .alreadyRecording:
            return "A recording session is already in progress."
        case .finalizingPreviousRecording:
            return "Still finalizing the previous recording. Wait a moment and try again."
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

    public var isFinalizing: Bool {
        stateLock.withLock { _isFinalizing }
    }

    public var currentOutputURL: URL? {
        stateLock.withLock { _currentOutputURL }
    }

    public var elapsedDurationSeconds: Double {
        stateLock.withLock {
            if _isRecording {
                // Prefer exact media-clock active duration once frames are flowing so the UI timer,
                // video track, and audio track stay aligned within 1 frame across pauses (FIX-02).
                if _activeMediaDurationSeconds > 0 {
                    return _activeMediaDurationSeconds
                }
                guard let startWall = _recordingWallStart else {
                    return _lastCompletedDurationSeconds
                }
                let referenceNow = _isPaused ? (_pauseWallStart ?? CFAbsoluteTimeGetCurrent()) : CFAbsoluteTimeGetCurrent()
                return max(0.0, referenceNow - startWall - _accumulatedPausedWallSeconds)
            }
            return _lastCompletedDurationSeconds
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
    private var _isFinalizing: Bool = false
    private var _finalizationWaiters: [(URL?) -> Void] = []
    private var _currentOutputURL: URL?
    private var _recordingWallStart: CFAbsoluteTime?
    private var _pauseWallStart: CFAbsoluteTime?
    private var _accumulatedPausedWallSeconds: Double = 0
    private var _activeMediaDurationSeconds: Double = 0
    private var _lastCompletedDurationSeconds: Double = 0
    private var _lastError: String?

    // Accessed strictly on writerQueue
    private var assetWriter: AVAssetWriter?
    private var videoInput: AVAssetWriterInput?
    private var pixelBufferAdaptor: AVAssetWriterInputPixelBufferAdaptor?
    private var audioInput: AVAssetWriterInput?
    private var audioTrackEnabled: Bool = true
    private var silenceFormat: AVAudioFormat?

    private var sessionStarted: Bool = false
    private var sessionStartTime: CMTime = .invalid
    private var lastRawVideoPTS: CMTime = .invalid
    private var lastAdjustedVideoPTS: CMTime = .invalid
    private var lastAdjustedAudioPTS: CMTime = .invalid
    private var audioClockOffset: CMTime? = nil
    private var hasReceivedRealAudio: Bool = false
    private var totalPausedCMDuration: CMTime = .zero
    private var pauseAnchorPTS: CMTime = .invalid
    private var pendingPauseSync: Bool = false
    private var isPausedOnWriterQueue: Bool = false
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
        fps: Int,
        includeAudio: Bool? = nil
    ) throws -> URL {
        let (alreadyActive, finalizing) = stateLock.withLock { (_isRecording, _isFinalizing) }
        if finalizing {
            throw VideoRecorderError.finalizingPreviousRecording
        }
        if alreadyActive {
            throw VideoRecorderError.alreadyRecording
        }

        let safeFPS = max(1, min(120, fps))
        let shouldIncludeAudio = includeAudio ?? config.includeAudio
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
        // Crash-safe fragmented MP4/MOV: flush first recoverable fragment after 1 s (FIX-03),
        // then every 5 seconds so even short interrupted takes stay playable.
        writer.shouldOptimizeForNetworkUse = false
        writer.initialMovieFragmentInterval = CMTime(seconds: 1, preferredTimescale: 600)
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

        // Real-time AAC stereo audio input (omitted cleanly in video-only mode so fragmented flushing never stalls)
        var aInput: AVAssetWriterInput? = nil
        if shouldIncludeAudio {
            let audioBitrate = max(64, min(512, config.audioBitrateKbps)) * 1000
            let audioSettings: [String: Any] = [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: 48_000,
                AVNumberOfChannelsKey: 2,
                AVEncoderBitRateKey: audioBitrate
            ]
            let createdAudio = AVAssetWriterInput(mediaType: .audio, outputSettings: audioSettings)
            createdAudio.expectsMediaDataInRealTime = true

            guard writer.canAdd(createdAudio) else {
                throw VideoRecorderError.cannotAddAudioInput
            }
            writer.add(createdAudio)
            aInput = createdAudio
        }

        guard writer.startWriting() else {
            let reason = writer.error?.localizedDescription ?? "Unknown AVAssetWriter error"
            throw VideoRecorderError.failedToStartWriting(reason)
        }

        writerQueue.sync {
            self.assetWriter = writer
            self.videoInput = vInput
            self.pixelBufferAdaptor = adaptor
            self.audioInput = aInput
            self.audioTrackEnabled = shouldIncludeAudio
            self.silenceFormat = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2)
            self.sessionStarted = false
            self.sessionStartTime = .invalid
            self.lastRawVideoPTS = .invalid
            self.lastAdjustedVideoPTS = .invalid
            self.lastAdjustedAudioPTS = .invalid
            self.audioClockOffset = nil
            self.hasReceivedRealAudio = false
            self.totalPausedCMDuration = .zero
            self.pauseAnchorPTS = .invalid
            self.pendingPauseSync = false
            self.isPausedOnWriterQueue = false
            self.targetFPS = safeFPS
            self.appendedVideoFrameCount = 0
            self.appendedAudioSampleCount = 0
        }

        stateLock.withLock {
            _isRecording = true
            _isPaused = false
            _isFinalizing = false
            _currentOutputURL = outputURL
            _recordingWallStart = CFAbsoluteTimeGetCurrent()
            _pauseWallStart = nil
            _accumulatedPausedWallSeconds = 0
            _activeMediaDurationSeconds = 0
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

            // Serialize pause state strictly on writerQueue (FIX-02)
            guard !self.isPausedOnWriterQueue else { return }

            let incomingPTS: CMTime
            if presentationTime.isValid && !presentationTime.isIndefinite {
                incomingPTS = presentationTime
            } else {
                incomingPTS = CMTime(value: self.appendedVideoFrameCount, timescale: CMTimeScale(self.targetFPS))
            }

            // Adjust pause offset in the SAME clock domain as incoming video frames (never mix host uptime vs elapsed!).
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

                let frameDurSec = 1.0 / Double(max(1, self.targetFPS))
                let mediaDur = max(0.0, CMTimeGetSeconds(CMTimeSubtract(adjustedPTS, self.sessionStartTime)) + frameDurSec)
                self.stateLock.withLock {
                    self._activeMediaDurationSeconds = mediaDur
                }

                // If audio track is enabled but no real audio has arrived after 0.45s, feed clocked silence
                // so fragmented MP4 flushing never stalls on an empty audio track (FIX-03).
                if self.audioTrackEnabled && !self.hasReceivedRealAudio && mediaDur >= 0.45 {
                    self.appendClockedSilenceUpTo(videoPTS: adjustedPTS)
                }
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

            guard !self.isPausedOnWriterQueue, !self.pendingPauseSync else { return }
            guard aInput.isReadyForMoreMediaData else { return }

            let sampleRate = max(8_000.0, copiedBuffer.format.sampleRate)
            let bufDuration = CMTime(value: Int64(copiedBuffer.frameLength), timescale: CMTimeScale(sampleRate))
            let adjustedPTS: CMTime
            if time.isValid && !time.isIndefinite {
                // Map independent audio input clocks onto the video timeline once at session start (FIX-02).
                if self.audioClockOffset == nil, self.lastRawVideoPTS.isValid {
                    let rawDiff = CMTimeGetSeconds(CMTimeSubtract(time, self.lastRawVideoPTS))
                    if abs(rawDiff) > 0.08 {
                        self.audioClockOffset = CMTimeSubtract(self.lastRawVideoPTS, time)
                    } else {
                        self.audioClockOffset = .zero
                    }
                }
                let mappedRaw = self.audioClockOffset.map { CMTimeAdd(time, $0) } ?? time
                adjustedPTS = CMTimeSubtract(mappedRaw, self.totalPausedCMDuration)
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
                self.hasReceivedRealAudio = true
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

        // Serialize pause strictly on writerQueue using the exact same clock domain as accepted video frames (FIX-02).
        writerQueue.sync {
            self.isPausedOnWriterQueue = true
            if self.lastRawVideoPTS.isValid {
                let oneFrame = CMTime(value: 1, timescale: CMTimeScale(max(1, self.targetFPS)))
                self.pauseAnchorPTS = CMTimeAdd(self.lastRawVideoPTS, oneFrame)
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

    /// Appends clocked stereo silence packets up to `videoPTS` when audio is enabled but no microphone/media audio arrived.
    private func appendClockedSilenceUpTo(videoPTS: CMTime) {
        guard let aInput = audioInput, let fmt = silenceFormat, sessionStarted, sessionStartTime.isValid else { return }
        let chunkFrames: AVAudioFrameCount = 1024
        let chunkDur = CMTime(value: Int64(chunkFrames), timescale: 48_000)
        var nextPTS = lastAdjustedAudioPTS.isValid ? CMTimeAdd(lastAdjustedAudioPTS, chunkDur) : sessionStartTime
        var safetyIterations = 0
        while CMTimeCompare(nextPTS, videoPTS) <= 0 && safetyIterations < 32 {
            safetyIterations += 1
            guard aInput.isReadyForMoreMediaData,
                  let silentBuf = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: chunkFrames) else {
                break
            }
            silentBuf.frameLength = chunkFrames
            if let ch = silentBuf.floatChannelData {
                memset(ch[0], 0, Int(chunkFrames) * MemoryLayout<Float>.size)
                memset(ch[1], 0, Int(chunkFrames) * MemoryLayout<Float>.size)
            }
            guard let sb = Self.makeAudioSampleBuffer(from: silentBuf, presentationTime: nextPTS),
                  aInput.append(sb) else {
                break
            }
            lastAdjustedAudioPTS = nextPTS
            appendedAudioSampleCount += Int64(chunkFrames)
            nextPTS = CMTimeAdd(nextPTS, chunkDur)
        }
    }

    /// Resumes a paused recording seamlessly.
    public func resume() {
        let shouldResume: Bool = stateLock.withLock {
            guard _isRecording && _isPaused else { return false }
            if let pauseStart = _pauseWallStart {
                _accumulatedPausedWallSeconds += max(0, CFAbsoluteTimeGetCurrent() - pauseStart)
            }
            _pauseWallStart = nil
            _isPaused = false
            return true
        }
        guard shouldResume else { return }
        writerQueue.sync {
            self.isPausedOnWriterQueue = false
        }
    }

    /// Finalizes the active recording asynchronously and returns the finalized output file URL (or `nil` if no frames were recorded).
    /// If finalization is already in flight (e.g. user pressed Stop then immediately pressed `⌘Q`), callers cleanly join
    /// the in-flight `AVAssetWriter.finishWriting` completion instead of returning early and corrupting the file (`FIX-03`).
    public func stopRecording() async -> URL? {
        enum StopAction {
            case startFinalizing(URL)
            case joinInFlight
            case notRunning
        }

        let action: StopAction = stateLock.withLock {
            if _isFinalizing {
                return .joinInFlight
            }
            guard _isRecording, let url = _currentOutputURL else {
                return .notRunning
            }
            let finalDuration: Double
            if _activeMediaDurationSeconds > 0 {
                finalDuration = _activeMediaDurationSeconds
            } else if let startWall = _recordingWallStart {
                let ref = _isPaused ? (_pauseWallStart ?? CFAbsoluteTimeGetCurrent()) : CFAbsoluteTimeGetCurrent()
                finalDuration = max(0, ref - startWall - _accumulatedPausedWallSeconds)
            } else {
                finalDuration = 0
            }
            _lastCompletedDurationSeconds = finalDuration
            _isRecording = false
            _isPaused = false
            _isFinalizing = true
            _recordingWallStart = nil
            _pauseWallStart = nil
            _accumulatedPausedWallSeconds = 0
            _activeMediaDurationSeconds = 0
            return .startFinalizing(url)
        }

        switch action {
        case .notRunning:
            return nil
        case .joinInFlight:
            return await withCheckedContinuation { continuation in
                let shouldResumeImmediately: Bool = stateLock.withLock {
                    if _isFinalizing {
                        _finalizationWaiters.append { url in
                            continuation.resume(returning: url)
                        }
                        return false
                    }
                    return true
                }
                if shouldResumeImmediately {
                    continuation.resume(returning: nil)
                }
            }
        case .startFinalizing(let outputURL):
            return await withCheckedContinuation { continuation in
                let completeAll: (URL?) -> Void = { [weak self] finalURL in
                    let waiters: [(URL?) -> Void]
                    if let self {
                        waiters = self.stateLock.withLock {
                            self._isFinalizing = false
                            let w = self._finalizationWaiters
                            self._finalizationWaiters.removeAll()
                            return w
                        }
                    } else {
                        waiters = []
                    }
                    continuation.resume(returning: finalURL)
                    for waiter in waiters {
                        waiter(finalURL)
                    }
                }

                writerQueue.async { [weak self] in
                    guard let self else {
                        completeAll(nil)
                        return
                    }
                    guard let writer = self.assetWriter else {
                        self.resetWriterReferencesLocked()
                        completeAll(nil)
                        return
                    }

                    let hadSession = self.sessionStarted && self.appendedVideoFrameCount > 0
                    if !hadSession || writer.status != .writing {
                        writer.cancelWriting()
                        try? FileManager.default.removeItem(at: outputURL)
                        self.resetWriterReferencesLocked()
                        self.stateLock.withLock {
                            self._currentOutputURL = nil
                        }
                        completeAll(nil)
                        return
                    }

                    // End the writer session cleanly at the last video frame + 1 frame duration so trailing pauses never stretch output.
                    if self.lastAdjustedVideoPTS.isValid {
                        let endPTS = CMTimeAdd(
                            self.lastAdjustedVideoPTS,
                            CMTime(value: 1, timescale: CMTimeScale(max(1, self.targetFPS)))
                        )
                        writer.endSession(atSourceTime: endPTS)
                    }

                    self.videoInput?.markAsFinished()
                    self.audioInput?.markAsFinished()

                    writer.finishWriting { [weak self] in
                        let finalStatus = writer.status
                        let writerError = writer.error
                        let resultURL: URL? = (finalStatus == .completed) ? outputURL : nil
                        if let finalURL = resultURL {
                            Self.markCleanlyFinalized(url: finalURL)
                        }
                        guard let self else {
                            completeAll(resultURL)
                            return
                        }
                        self.writerQueue.async { [weak self] in
                            guard let self else {
                                completeAll(resultURL)
                                return
                            }
                            self.resetWriterReferencesLocked()
                            self.stateLock.withLock {
                                if finalStatus != .completed {
                                    self._lastError = writerError?.localizedDescription ?? "Recording failed to finalize."
                                }
                            }
                            completeAll(resultURL)
                        }
                    }
                }
            }
        }
    }

    /// Stops recording (or awaits any already-in-flight finalization) and validates the resulting container via `AVURLAsset` (FIX-03 / NEW-04).
    public func stopRecordingAndValidate() async -> RecordedTakeSummary? {
        let wasActive = isRecording || isFinalizing
        guard wasActive else { return nil }
        let candidateURL = currentOutputURL
        guard let url = await stopRecording() else {
            if let url = candidateURL, FileManager.default.fileExists(atPath: url.path) {
                return await Self.validateRecordedFile(at: url, isRecoveredCandidate: true)
            }
            return nil
        }
        return await Self.validateRecordedFile(at: url, isRecoveredCandidate: false)
    }

    /// Inspects a recorded MP4/MOV file with AVFoundation to confirm playability, duration, and tracks.
    public static func validateRecordedFile(at url: URL, isRecoveredCandidate: Bool = false) async -> RecordedTakeSummary {
        let fileSize: Int64 = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value ?? 0
        guard FileManager.default.fileExists(atPath: url.path), fileSize > 0 else {
            return RecordedTakeSummary(
                url: url,
                isPlayable: false,
                durationSeconds: 0,
                hasVideo: false,
                hasAudio: false,
                fileSizeBytes: fileSize,
                errorMessage: "Recording file is missing or empty.",
                isRecoveredCandidate: isRecoveredCandidate
            )
        }
        let asset = AVURLAsset(url: url)
        do {
            let isPlayable = try await asset.load(.isPlayable)
            let duration = try await asset.load(.duration)
            let videoTracks = try await asset.loadTracks(withMediaType: .video)
            let audioTracks = try await asset.loadTracks(withMediaType: .audio)
            let durSeconds = duration.isNumeric ? max(0, CMTimeGetSeconds(duration)) : 0
            let ok = isPlayable && !videoTracks.isEmpty && durSeconds > 0
            return RecordedTakeSummary(
                url: url,
                isPlayable: ok,
                durationSeconds: durSeconds,
                hasVideo: !videoTracks.isEmpty,
                hasAudio: !audioTracks.isEmpty,
                fileSizeBytes: fileSize,
                errorMessage: ok ? nil : "Recording file could not be verified as playable.",
                isRecoveredCandidate: isRecoveredCandidate
            )
        } catch {
            return RecordedTakeSummary(
                url: url,
                isPlayable: false,
                durationSeconds: 0,
                hasVideo: false,
                hasAudio: false,
                fileSizeBytes: fileSize,
                errorMessage: error.localizedDescription,
                isRecoveredCandidate: isRecoveredCandidate
            )
        }
    }

    private static let finalizedXattrName = "dev.aimickyj.prismcam.finalized"

    /// Marks a cleanly finalized recording via a lightweight filesystem extended attribute (`NEW-04`),
    /// avoiding extra sidecar files while letting `scanRecentRecordings` distinguish clean takes from
    /// interrupted/crashed fragmented candidates.
    public static func markCleanlyFinalized(url: URL) {
        let marker: UInt8 = 1
        _ = withUnsafePointer(to: marker) { ptr in
            setxattr(url.path, finalizedXattrName, ptr, 1, 0, 0)
        }
    }

    /// Returns `true` when `url` carries the clean-finalization marker written upon normal `finishWriting()`.
    public static func isMarkedCleanlyFinalized(url: URL) -> Bool {
        var value: UInt8 = 0
        let readBytes = getxattr(url.path, finalizedXattrName, &value, 1, 0, 0)
        return readBytes == 1 && value == 1
    }

    /// Allocates a unique, non-colliding sibling filename for a verified copy export
    /// (`<base>_verified.<ext>`, `<base>_verified_2.<ext>`, ...) so repeat exports never overwrite earlier copies (`NEW-04`).
    public static func nextAvailableVerifiedCopyURL(for sourceURL: URL) -> URL {
        let folder = sourceURL.deletingLastPathComponent()
        let base = sourceURL.deletingPathExtension().lastPathComponent
        let ext = sourceURL.pathExtension.isEmpty ? "mp4" : sourceURL.pathExtension
        var candidate = folder.appendingPathComponent("\(base)_verified.\(ext)")
        var suffix = 2
        while FileManager.default.fileExists(atPath: candidate.path) {
            candidate = folder.appendingPathComponent("\(base)_verified_\(suffix).\(ext)")
            suffix += 1
        }
        return candidate
    }

    /// Saves a cleanly remuxed copy of a playable interrupted/fragmented take via `AVAssetExportSession`
    /// passthrough while leaving the original file AND any existing destination untouched (`NEW-04`):
    /// - Refuses to overwrite an already-existing `destinationURL`.
    /// - Validates `sourceURL` is readable/playable before writing anything.
    /// - Exports into a hidden temporary sibling file, verifies playability/tracks/duration, stamps the
    ///   finalized marker, and moves into `destinationURL` atomically without replacing.
    public static func exportVerifiedCopy(from sourceURL: URL, to destinationURL: URL) async -> Bool {
        let fm = FileManager.default
        guard !fm.fileExists(atPath: destinationURL.path) else {
            return false
        }
        let inputSummary = await validateRecordedFile(at: sourceURL)
        guard inputSummary.isPlayable else {
            return false
        }

        let asset = AVURLAsset(url: sourceURL)
        guard let session = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetPassthrough) else {
            return false
        }

        let ext = destinationURL.pathExtension.lowercased()
        let fileExt = (ext == "mov") ? "mov" : "mp4"
        let tempURL = destinationURL
            .deletingLastPathComponent()
            .appendingPathComponent(".FocalBay-verified-\(UUID().uuidString)")
            .appendingPathExtension(fileExt)
        defer { try? fm.removeItem(at: tempURL) }

        session.outputURL = tempURL
        session.outputFileType = (fileExt == "mov") ? .mov : .mp4
        await session.export()
        guard session.status == .completed else {
            return false
        }

        let outputSummary = await validateRecordedFile(at: tempURL)
        let durationDelta = abs(outputSummary.durationSeconds - inputSummary.durationSeconds)
        let allowedDrift = max(0.25, inputSummary.durationSeconds * 0.02)
        guard outputSummary.isPlayable,
              outputSummary.durationSeconds > 0,
              (!inputSummary.hasAudio || outputSummary.hasAudio),
              durationDelta <= allowedDrift else {
            return false
        }

        markCleanlyFinalized(url: tempURL)
        do {
            try fm.moveItem(at: tempURL, to: destinationURL)
            return true
        } catch {
            return false
        }
    }

    /// Scans `directory` for recent fragmented PrismCam recordings and accurately distinguishes cleanly
    /// finalized takes (`isRecoveredCandidate = false`) from interrupted recovery candidates (`NEW-04`).
    public static func scanRecentRecordings(in directoryPath: String, maxCount: Int = 5) async -> [RecordedTakeSummary] {
        let expanded = (directoryPath as NSString).expandingTildeInPath
        let dirURL = URL(fileURLWithPath: expanded, isDirectory: true)
        guard let items = try? FileManager.default.contentsOfDirectory(
            at: dirURL,
            includingPropertiesForKeys: [.contentModificationDateKey, .isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else { return [] }

        let media = items.filter { url in
            let ext = url.pathExtension.lowercased()
            let name = url.lastPathComponent
            return (ext == "mp4" || ext == "mov") && (name.hasPrefix("FocalBay_") || name.hasPrefix("PrismCam_"))
        }.sorted { lhs, rhs in
            let lDate = (try? lhs.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            let rDate = (try? rhs.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            return lDate > rDate
        }

        var results: [RecordedTakeSummary] = []
        for url in media.prefix(maxCount) {
            let clean = isMarkedCleanlyFinalized(url: url)
            let summary = await validateRecordedFile(at: url, isRecoveredCandidate: !clean)
            results.append(summary)
        }
        return results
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
        audioClockOffset = nil
        hasReceivedRealAudio = false
        totalPausedCMDuration = .zero
        pauseAnchorPTS = .invalid
        pendingPauseSync = false
        isPausedOnWriterQueue = false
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

        var candidate = directory.appendingPathComponent("FocalBay_\(baseStamp).\(fileExtension)")
        var suffix = 1
        while FileManager.default.fileExists(atPath: candidate.path) {
            candidate = directory.appendingPathComponent("FocalBay_\(baseStamp)_\(suffix).\(fileExtension)")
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

    /// Default snapshot directory (`~/Pictures/FocalBay`).
    public static var defaultDirectory: URL {
        URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
            .appendingPathComponent("Pictures", isDirectory: true)
            .appendingPathComponent("FocalBay", isDirectory: true)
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

        var outputURL = targetDir.appendingPathComponent("FocalBay_Snapshot_\(timestamp).\(ext)")
        var counter = 1
        while FileManager.default.fileExists(atPath: outputURL.path) {
            outputURL = targetDir.appendingPathComponent("FocalBay_Snapshot_\(timestamp)_\(counter).\(ext)")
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
