import Foundation
import AVFoundation
import CoreMedia
import CoreVideo
import QuartzCore
import VideoToolbox
import Darwin
import os
import PrismCamCore

// MARK: - RTMP Streamer Errors

public enum RTMPStreamerError: LocalizedError {
    case alreadyStreaming
    case noEnabledDestinations
    case invalidDestinationURL(String)
    case ffmpegNotFound([String])
    case failedToLaunchFFmpeg(String)

    public var errorDescription: String? {
        switch self {
        case .alreadyStreaming:
            return "An RTMP multi-stream session is already active."
        case .noEnabledDestinations:
            return "Enable at least one RTMP destination with a valid server URL before starting."
        case .invalidDestinationURL(let name):
            return "Destination '\(name)' does not have a valid RTMP/RTMPS URL."
        case .ffmpegNotFound(let paths):
            return "FFmpeg binary not found. Checked: \(paths.joined(separator: ", ")). Install via Homebrew (`brew install ffmpeg`)."
        case .failedToLaunchFFmpeg(let reason):
            return "Failed to launch FFmpeg encoder process: \(reason)"
        }
    }
}

// MARK: - Thread-Safe Interleaved Stereo PCM Ring Buffer

/// Bounded, real-time-safe stereo 48 kHz Float32 interleaved PCM ring buffer with explicit
/// overflow accounting (`overwrittenFrameCount`), silence-padding debt tracking (`silencePaddedFrameCount`),
/// and catch-up / late-sample trimming so brief producer stalls never leave stream audio permanently late (FIX-04).
public final class InterleavedStereoPCMRingBuffer: @unchecked Sendable {
    private static let sampleRate: Double = 48_000.0
    private static let maxSilenceDebtFrames: Int = 48_000 * 10

    private struct Storage {
        var samples: [Float] // interleaved [L0, R0, L1, R1, ...]
        var readFrame: Int = 0
        var writeFrame: Int = 0
        var availableFrames: Int = 0
        var overwrittenFrames: Int64 = 0
        var hasObservedAudio: Bool = false
        var silenceDebtFrames: Int = 0
        var silencePaddedFrames: Int64 = 0
        var trimmedLateFrames: Int64 = 0
        var lastWriteTimeSec: Double = 0
        var steadyRealTimeWrites: Int = 0
        var timelineAnchorHostSec: Double = 0
        var timelineEmittedFrames: Int64 = 0
    }

    public let capacityFrames: Int
    private let state: OSAllocatedUnfairLock<Storage>

    public init(capacityFrames: Int = 96_000) {
        let cap = max(4096, capacityFrames)
        self.capacityFrames = cap
        self.state = OSAllocatedUnfairLock(initialState: Storage(samples: [Float](repeating: 0, count: cap * 2)))
    }

    public var availableFrameCount: Int {
        state.withLock { $0.availableFrames }
    }

    public var overwrittenFrameCount: Int64 {
        state.withLock { $0.overwrittenFrames }
    }

    public var silencePaddedFrameCount: Int64 {
        state.withLock { $0.silencePaddedFrames }
    }

    public var trimmedLateFrameCount: Int64 {
        state.withLock { $0.trimmedLateFrames }
    }

    public var pendingSilenceDebtFrames: Int {
        state.withLock { $0.silenceDebtFrames }
    }

    public func clear(resetCounters: Bool = false) {
        state.withLock { s in
            s.readFrame = 0
            s.writeFrame = 0
            s.availableFrames = 0
            s.silenceDebtFrames = 0
            s.steadyRealTimeWrites = 0
            s.lastWriteTimeSec = 0
            s.timelineAnchorHostSec = 0
            s.timelineEmittedFrames = 0
            if resetCounters {
                s.overwrittenFrames = 0
                s.silencePaddedFrames = 0
                s.trimmedLateFrames = 0
                s.hasObservedAudio = false
            }
        }
    }

    /// Trims the oldest queued frames so at most `keepFrames` newest frames remain, and anchors the
    /// emitted audio timeline to `anchorHostSec` (the exact capture host time of the worker's first keyframe).
    /// Preserves startup audio overlapping the first video frame while dropping stale pre-keyframe audio on reconnects (FIX-04).
    public func trimToRetainRecent(frames keepFrames: Int, anchorHostSec: Double = 0) {
        let cap = capacityFrames
        state.withLock { s in
            let retain = max(0, min(s.availableFrames, keepFrames))
            let drop = s.availableFrames - retain
            if drop > 0 {
                s.readFrame = (s.readFrame + drop) % cap
                s.availableFrames = retain
            }
            s.silenceDebtFrames = 0
            s.steadyRealTimeWrites = 0
            s.timelineAnchorHostSec = anchorHostSec
            s.timelineEmittedFrames = 0
        }
    }

    private func reconcileSilenceDebtLocked(
        _ s: inout Storage,
        incomingFrames: Int,
        nowSec: Double,
        captureHostTime: Double?
    ) {
        s.hasObservedAudio = true
        defer { s.lastWriteTimeSec = nowSec }
        guard s.silenceDebtFrames > 0 else { return }

        let cap = capacityFrames
        let blockDurSec = Double(incomingFrames) / Self.sampleRate
        let dt = (s.lastWriteTimeSec > 0) ? max(0, nowSec - s.lastWriteTimeSec) : blockDurSec
        let isBurstArrival = (s.lastWriteTimeSec > 0) && (dt < blockDurSec * 0.65)
        let watermark = max(incomingFrames + 960, 2400)

        var timestampLateFrames = 0
        if let captureHostTime, s.timelineAnchorHostSec > 0 {
            let emittedEndSec = s.timelineAnchorHostSec + (Double(s.timelineEmittedFrames) / Self.sampleRate)
            let lagSec = emittedEndSec - captureHostTime
            if lagSec > 0.025 {
                timestampLateFrames = Int(round(lagSec * Self.sampleRate))
            }
        }

        if timestampLateFrames > 0 || isBurstArrival || s.availableFrames > watermark {
            s.steadyRealTimeWrites = 0
            let targetFloor = isBurstArrival ? 960 : max(960, incomingFrames)
            let excessByDepth = max(0, s.availableFrames - targetFloor)
            let desiredTrim = max(excessByDepth, min(timestampLateFrames, s.availableFrames))
            let trim = min(desiredTrim, s.silenceDebtFrames)
            if trim > 0 {
                s.readFrame = (s.readFrame + trim) % cap
                s.availableFrames -= trim
                s.silenceDebtFrames -= trim
                s.trimmedLateFrames += Int64(trim)
            }
        } else {
            // Steady 1x live audio after a true dropout (no backlog replay): never trim valid live audio;
            // expire the old silence debt once real-time pacing is confirmed.
            s.steadyRealTimeWrites += 1
            if s.steadyRealTimeWrites >= 8 {
                s.silenceDebtFrames = 0
                s.steadyRealTimeWrites = 0
            }
        }
    }

    public func writePlanar(
        left: UnsafePointer<Float>,
        right: UnsafePointer<Float>,
        frameCount: Int,
        captureHostTime: Double? = nil,
        nowSec: Double = CACurrentMediaTime()
    ) {
        guard frameCount > 0 else { return }
        let cap = capacityFrames
        state.withLockUnchecked { s in
            let framesToWrite = min(frameCount, cap)
            let sourceOffset = frameCount - framesToWrite
            if sourceOffset > 0 {
                s.overwrittenFrames += Int64(sourceOffset)
            }

            if s.availableFrames + framesToWrite > cap {
                let overflow = (s.availableFrames + framesToWrite) - cap
                s.readFrame = (s.readFrame + overflow) % cap
                s.availableFrames -= overflow
                s.overwrittenFrames += Int64(overflow)
            }

            let startWrite = s.writeFrame
            s.samples.withUnsafeMutableBufferPointer { dst in
                guard let base = dst.baseAddress else { return }
                var dstFrame = startWrite
                for i in 0..<framesToWrite {
                    let srcIndex = sourceOffset + i
                    let dstIndex = dstFrame * 2
                    base[dstIndex] = left[srcIndex]
                    base[dstIndex + 1] = right[srcIndex]
                    dstFrame += 1
                    if dstFrame == cap {
                        dstFrame = 0
                    }
                }
            }

            s.writeFrame = (s.writeFrame + framesToWrite) % cap
            s.availableFrames += framesToWrite
            reconcileSilenceDebtLocked(&s, incomingFrames: framesToWrite, nowSec: nowSec, captureHostTime: captureHostTime)
        }
    }

    public func writeInterleaved(
        samples: UnsafePointer<Float>,
        frameCount: Int,
        captureHostTime: Double? = nil,
        nowSec: Double = CACurrentMediaTime()
    ) {
        guard frameCount > 0 else { return }
        let cap = capacityFrames
        state.withLockUnchecked { s in
            let framesToWrite = min(frameCount, cap)
            let sourceOffsetFrames = frameCount - framesToWrite
            if sourceOffsetFrames > 0 {
                s.overwrittenFrames += Int64(sourceOffsetFrames)
            }

            if s.availableFrames + framesToWrite > cap {
                let overflow = (s.availableFrames + framesToWrite) - cap
                s.readFrame = (s.readFrame + overflow) % cap
                s.availableFrames -= overflow
                s.overwrittenFrames += Int64(overflow)
            }

            let startWrite = s.writeFrame
            let firstFrames = min(framesToWrite, cap - startWrite)
            let secondFrames = framesToWrite - firstFrames

            s.samples.withUnsafeMutableBufferPointer { dst in
                guard let base = dst.baseAddress else { return }
                base.advanced(by: startWrite * 2)
                    .update(from: samples.advanced(by: sourceOffsetFrames * 2), count: firstFrames * 2)
                if secondFrames > 0 {
                    base.update(
                        from: samples.advanced(by: (sourceOffsetFrames + firstFrames) * 2),
                        count: secondFrames * 2
                    )
                }
            }

            s.writeFrame = (s.writeFrame + framesToWrite) % cap
            s.availableFrames += framesToWrite
            reconcileSilenceDebtLocked(&s, incomingFrames: framesToWrite, nowSec: nowSec, captureHostTime: captureHostTime)
        }
    }

    /// Reads up to `frameCount` stereo frames into `destination`.
    /// When `padSilenceIfShort` is true, pads any shortfall with silence so real-time FFmpeg never starves,
    /// and records the exact padded silence frames so delayed backlog audio can be trimmed back in sync (FIX-04).
    @discardableResult
    public func readInterleaved(
        into destination: UnsafeMutablePointer<Float>,
        frameCount: Int,
        padSilenceIfShort: Bool = true
    ) -> Int {
        guard frameCount > 0 else { return 0 }
        let cap = capacityFrames

        let toRead = state.withLockUnchecked { s -> Int in
            let count = min(frameCount, s.availableFrames)
            let currentRead = s.readFrame
            if count > 0 {
                let firstFrames = min(count, cap - currentRead)
                let secondFrames = count - firstFrames

                s.samples.withUnsafeBufferPointer { src in
                    guard let base = src.baseAddress else { return }
                    destination.update(from: base.advanced(by: currentRead * 2), count: firstFrames * 2)
                    if secondFrames > 0 {
                        destination.advanced(by: firstFrames * 2)
                            .update(from: base, count: secondFrames * 2)
                    }
                }

                s.readFrame = (s.readFrame + count) % cap
                s.availableFrames -= count
            }

            if padSilenceIfShort {
                let missed = frameCount - count
                if missed > 0 && s.hasObservedAudio {
                    s.silenceDebtFrames = min(s.silenceDebtFrames + missed, Self.maxSilenceDebtFrames)
                    s.silencePaddedFrames += Int64(missed)
                }
                s.timelineEmittedFrames += Int64(frameCount)
            } else {
                s.timelineEmittedFrames += Int64(count)
            }
            return count
        }

        if padSilenceIfShort && toRead < frameCount {
            let silentFloats = (frameCount - toRead) * 2
            memset(destination.advanced(by: toRead * 2), 0, silentFloats * MemoryLayout<Float>.size)
        }

        return toRead
    }
}

// MARK: - Per-Destination Named Audio FIFO Session

/// Owns the lifecycle of one destination's POSIX named audio FIFO and its 20 ms PCM pump.
/// Preserves unwritten bytes on `EAGAIN` even when `totalWritten == 0` (FIX-04) and performs a
/// bounded drain on Stop so final audio markers are delivered before EOF.
private final class RTMPAudioFIFOSession: @unchecked Sendable {
    static let chunkStereoFrames: Int = 960 // 20 ms @ 48 kHz
    static let chunkByteCount: Int = chunkStereoFrames * 2 * MemoryLayout<Float>.size // 7680 bytes

    let fifoPath: String
    private let audioQueue: DispatchQueue
    private let ringBuffer: InterleavedStereoPCMRingBuffer
    private let onLiveStateChanged: (Bool) -> Void

    private let lock = NSLock()
    private var fd: Int32 = -1
    private var audioPumpTimer: DispatchSourceTimer?
    private var chunkFloats: [Float] = [Float](repeating: 0, count: chunkStereoFrames * 2)
    private var pendingBytes: [UInt8] = []
    private var isStopped: Bool = false
    private var isUnlinked: Bool = false
    private var openAttempts: Int = 0
    private var liveReported: Bool = false

    init(
        fifoPath: String,
        audioQueue: DispatchQueue,
        ringBuffer: InterleavedStereoPCMRingBuffer,
        onLiveStateChanged: @escaping (Bool) -> Void
    ) {
        self.fifoPath = fifoPath
        self.audioQueue = audioQueue
        self.ringBuffer = ringBuffer
        self.onLiveStateChanged = onLiveStateChanged
    }

    func start(process: Process) {
        audioQueue.async { [self, weak process] in
            let alreadyStopped = lock.withLock { isStopped }
            guard !alreadyStopped else { return }

            let timer = DispatchSource.makeTimerSource(queue: audioQueue)
            timer.schedule(deadline: .now(), repeating: .milliseconds(20), leeway: .milliseconds(1))
            timer.setEventHandler { [weak self, weak process] in
                guard let self else { return }
                self.pumpTick(process: process)
            }

            lock.withLock {
                if isStopped {
                    timer.cancel()
                } else {
                    audioPumpTimer = timer
                    timer.resume()
                }
            }
        }
    }

    /// Bounded drain of pending writes + queued PCM frames before closing the FIFO on graceful Stop (FIX-04).
    func drainAndStop(maxWaitSeconds: TimeInterval = 0.75, completion: (() -> Void)? = nil) {
        let shouldReportInactive: Bool = lock.withLock {
            isStopped = true
            let wasLive = liveReported
            liveReported = false
            return wasLive
        }
        if shouldReportInactive {
            onLiveStateChanged(false)
        }

        audioQueue.async { [self] in
            self.drainBeforeTeardownOnAudioQueue(maxWaitSeconds: maxWaitSeconds)
            self.teardownOnAudioQueue()
            completion?()
        }
    }

    func stopAndCleanup() {
        let shouldReportInactive: Bool = lock.withLock {
            isStopped = true
            let wasLive = liveReported
            liveReported = false
            return wasLive
        }
        if shouldReportInactive {
            onLiveStateChanged(false)
        }

        audioQueue.async { [self] in
            self.teardownOnAudioQueue()
        }
    }

    private func drainBeforeTeardownOnAudioQueue(maxWaitSeconds: TimeInterval) {
        let timerToCancel: DispatchSourceTimer? = lock.withLock {
            let t = audioPumpTimer
            audioPumpTimer = nil
            return t
        }
        timerToCancel?.cancel()

        guard fd >= 0, maxWaitSeconds > 0 else { return }
        let deadline = Date().addingTimeInterval(maxWaitSeconds)

        while Date() < deadline {
            if !pendingBytes.isEmpty {
                let copy = pendingBytes
                let ok = writeAllOrQueueTail(copy)
                if !ok { return }
                if !pendingBytes.isEmpty {
                    Thread.sleep(forTimeInterval: 0.005)
                    continue
                }
            }
            let remainingFrames = ringBuffer.availableFrameCount
            if remainingFrames <= 0 {
                break
            }
            let toPull = min(remainingFrames, Self.chunkStereoFrames)
            let pulled = chunkFloats.withUnsafeMutableBufferPointer { buf -> Int in
                guard let base = buf.baseAddress else { return 0 }
                return ringBuffer.readInterleaved(into: base, frameCount: toPull, padSilenceIfShort: false)
            }
            guard pulled > 0 else { break }
            let byteCount = pulled * 2 * MemoryLayout<Float>.size
            let ok = chunkFloats.withUnsafeBytes { raw -> Bool in
                guard let base = raw.baseAddress else { return true }
                return writeRawChunk(base: base, byteCount: byteCount)
            }
            if !ok { return }
            if !pendingBytes.isEmpty {
                Thread.sleep(forTimeInterval: 0.005)
            }
        }
    }

    private func pumpTick(process: Process?) {
        let stopped = lock.withLock { isStopped }
        guard !stopped else {
            teardownOnAudioQueue()
            return
        }

        if let process, !process.isRunning {
            teardownOnAudioQueue()
            return
        }

        if fd < 0 {
            openAttempts += 1
            let openedFD = Darwin.open(fifoPath, O_WRONLY | O_NONBLOCK)
            if openedFD >= 0 {
                fd = openedFD
                let notifyLive: Bool = lock.withLock {
                    guard !isStopped else { return false }
                    liveReported = true
                    return true
                }
                if notifyLive {
                    onLiveStateChanged(true)
                }
            } else {
                let err = errno
                if err == ENXIO && openAttempts < 500 {
                    return
                }
                teardownOnAudioQueue()
                return
            }
        }

        // Flush any pending bytes from a prior EAGAIN (including zero-byte EAGAIN!) BEFORE reading new PCM.
        if !pendingBytes.isEmpty {
            let copy = pendingBytes
            let writeOK = writeAllOrQueueTail(copy)
            if !writeOK {
                return
            }
            if !pendingBytes.isEmpty {
                return
            }
        }

        // Pull 960 stereo frames (7680 bytes) from the ring buffer, zero-padded with silence when empty
        chunkFloats.withUnsafeMutableBufferPointer { buf in
            guard let base = buf.baseAddress else { return }
            _ = ringBuffer.readInterleaved(into: base, frameCount: Self.chunkStereoFrames, padSilenceIfShort: true)
        }

        let writeOK = chunkFloats.withUnsafeBytes { rawBuf -> Bool in
            guard let base = rawBuf.baseAddress else { return true }
            return writeRawChunk(base: base, byteCount: Self.chunkByteCount)
        }
        if !writeOK || !pendingBytes.isEmpty {
            return
        }

        // Catch-up drain (FIX-04): if the FIFO took ~0.3-0.5s to open at stream start (or briefly hit EAGAIN),
        // drain excess real queued PCM down toward ~40ms using non-blocking writes (never padding silence!)
        // so the audio ring never carries a permanent ~430ms queue lag into future dropouts or stalls.
        var extraChunks = 0
        while extraChunks < 8 && ringBuffer.availableFrameCount >= Self.chunkStereoFrames * 3 {
            let readFrames = chunkFloats.withUnsafeMutableBufferPointer { buf -> Int in
                guard let base = buf.baseAddress else { return 0 }
                return ringBuffer.readInterleaved(into: base, frameCount: Self.chunkStereoFrames, padSilenceIfShort: false)
            }
            guard readFrames > 0 else { break }
            let byteCount = readFrames * 2 * MemoryLayout<Float>.size
            let ok = chunkFloats.withUnsafeBytes { rawBuf -> Bool in
                guard let base = rawBuf.baseAddress else { return true }
                return writeRawChunk(base: base, byteCount: byteCount)
            }
            if !ok || !pendingBytes.isEmpty {
                break
            }
            extraChunks += 1
        }
    }

    private func writeAllOrQueueTail(_ bytes: [UInt8]) -> Bool {
        pendingBytes.removeAll(keepingCapacity: true)
        return bytes.withUnsafeBytes { rawBuf -> Bool in
            guard let base = rawBuf.baseAddress else { return true }
            return writeRawChunk(base: base, byteCount: bytes.count)
        }
    }

    private func writeRawChunk(base: UnsafeRawPointer, byteCount: Int) -> Bool {
        var totalWritten = 0
        while totalWritten < byteCount {
            let written = Darwin.write(fd, base.advanced(by: totalWritten), byteCount - totalWritten)
            if written > 0 {
                totalWritten += written
            } else if written == -1 && errno == EINTR {
                continue
            } else if written == -1 && (errno == EAGAIN || errno == EWOULDBLOCK) {
                // FIX-04: Retain unwritten bytes EVEN when totalWritten == 0 so EAGAIN never silently drops PCM!
                let remaining = RTMPMultiStreamer.retainUnwrittenBytes(
                    from: base,
                    byteCount: byteCount,
                    totalWritten: totalWritten
                )
                pendingBytes = remaining
                return true
            } else {
                teardownOnAudioQueue()
                return false
            }
        }
        return true
    }

    private func teardownOnAudioQueue() {
        let timerToCancel: DispatchSourceTimer? = lock.withLock {
            isStopped = true
            let t = audioPumpTimer
            audioPumpTimer = nil
            return t
        }
        timerToCancel?.cancel()

        if fd >= 0 {
            Darwin.close(fd)
            fd = -1
        }

        pendingBytes.removeAll(keepingCapacity: false)
        ringBuffer.clear()

        let shouldUnlink: Bool = lock.withLock {
            if isUnlinked { return false }
            isUnlinked = true
            return true
        }
        if shouldUnlink {
            Darwin.unlink(fifoPath)
        }

        let shouldReportInactive: Bool = lock.withLock {
            let wasLive = liveReported
            liveReported = false
            return wasLive
        }
        if shouldReportInactive {
            onLiveStateChanged(false)
        }
    }
}

// MARK: - Encoded H.264 Packet (Shared Across All Destination Workers)

private struct EncodedFLVVideoPacket: Sendable {
    let timestampMs: UInt32
    let captureHostTimeSec: Double
    let isKeyframe: Bool
    let avcBody: Data // 5-byte AVC header + AVCC NALU payload (re-timestamped per worker!)
    let sequenceHeaderTag: Data?
}

// MARK: - Per-Destination Isolated RTMP Muxer Worker (FIX-05)

/// Runs one lightweight `-c:v copy` FFmpeg muxer process for a single RTMP destination,
/// with its own bounded video queue, its own stereo PCM ring buffer + FIFO, independent reconnect
/// state machine, and accurate output-verified delivery status (`.connecting` → `.sending` / `.retrying` / `.failed`).
private final class RTMPDestinationWorker: @unchecked Sendable {
    static let maxQueuedVideoPackets: Int = 90 // ~1.5–3s bounded queue so a stalled receiver never blocks others

    let destination: RTMPDestination
    private let ffmpegPath: String
    private let resolution: OutputResolution
    private let fps: Int
    private let usePreEncodedH264: Bool
    private let requestKeyframe: () -> Void
    private let onStatusChanged: (StreamDestinationStatus) -> Void
    private let onLiveAudioChanged: () -> Void
    private let onFrameDropped: () -> Void

    private let lock = NSLock()
    private let writerQueue: DispatchQueue
    private let audioQueue: DispatchQueue
    private let statsQueue: DispatchQueue
    private let reconnectQueue: DispatchQueue

    let audioRingBuffer = InterleavedStereoPCMRingBuffer(capacityFrames: 96_000)
    private var audioFIFOSession: RTMPAudioFIFOSession?
    private var process: Process?
    private var stdinPipe: Pipe?
    private var stderrPipe: Pipe?
    private var stderrLineBuffer: String = ""

    private var status: StreamDestinationStatus
    private var workerGeneration: UInt64 = 0
    private var isStoppedByUser: Bool = false
    private var isStopping: Bool = false
    private var isLiveAudio: Bool = false
    private var hasSentHeader: Bool = false
    private var baseTimestampMs: UInt32? = nil
    private var lastSentTimestampMs: UInt32 = 0
    private var queuedVideoCount: Int = 0
    private var isWritingRawFrame: Bool = false
    private var reconnectWorkItem: DispatchWorkItem?
    private var healthResetWorkItem: DispatchWorkItem?
    private var connectedAtDate: Date?
    private var nextRetryDate: Date?

    init(
        destination: RTMPDestination,
        ffmpegPath: String,
        resolution: OutputResolution,
        fps: Int,
        usePreEncodedH264: Bool,
        requestKeyframe: @escaping () -> Void,
        onStatusChanged: @escaping (StreamDestinationStatus) -> Void,
        onLiveAudioChanged: @escaping () -> Void,
        onFrameDropped: @escaping () -> Void = {}
    ) {
        self.destination = destination
        self.ffmpegPath = ffmpegPath
        self.resolution = resolution
        self.fps = fps
        self.usePreEncodedH264 = usePreEncodedH264
        self.requestKeyframe = requestKeyframe
        self.onStatusChanged = onStatusChanged
        self.onLiveAudioChanged = onLiveAudioChanged
        self.onFrameDropped = onFrameDropped
        self.writerQueue = DispatchQueue(label: "com.prismcam.rtmp.worker.\(destination.id.uuidString).video", qos: .userInitiated)
        self.audioQueue = DispatchQueue(label: "com.prismcam.rtmp.worker.\(destination.id.uuidString).audio", qos: .userInitiated)
        self.statsQueue = DispatchQueue(label: "com.prismcam.rtmp.worker.\(destination.id.uuidString).stats", qos: .utility)
        self.reconnectQueue = DispatchQueue(label: "com.prismcam.rtmp.worker.\(destination.id.uuidString).reconnect", qos: .utility)
        self.status = StreamDestinationStatus(
            destinationID: destination.id,
            isLive: false,
            phase: .connecting,
            bitrateKbps: 0,
            uptimeSeconds: 0,
            lastError: nil,
            reconnectAttempt: 0,
            maxReconnectAttempts: RTMPMultiStreamer.maxReconnectAttempts
        )
    }

    var currentStatus: StreamDestinationStatus {
        lock.withLock {
            var snap = status
            snap.droppedAudioFrames = audioRingBuffer.overwrittenFrameCount
            if snap.phase == .sending, let start = connectedAtDate {
                snap.uptimeSeconds = max(snap.uptimeSeconds, max(0, Date().timeIntervalSince(start)))
                snap.nextRetrySeconds = nil
            } else if snap.phase == .retrying, let retryAt = nextRetryDate {
                snap.nextRetrySeconds = max(0, Int(ceil(retryAt.timeIntervalSinceNow)))
            } else {
                snap.nextRetrySeconds = nil
            }
            return snap
        }
    }

    var isAudioActive: Bool {
        lock.withLock { isLiveAudio && status.phase != .failed && !isStoppedByUser }
    }

    func start(resetRetries: Bool = true) throws {
        lock.withLock {
            workerGeneration &+= 1
            isStoppedByUser = false
            isStopping = false
            reconnectWorkItem?.cancel()
            reconnectWorkItem = nil
            healthResetWorkItem?.cancel()
            healthResetWorkItem = nil
            if resetRetries {
                status.reconnectAttempt = 0
                audioRingBuffer.clear(resetCounters: true)
            }
            status.isLive = false
            status.phase = .connecting
            status.bitrateKbps = 0
            status.uptimeSeconds = 0
            status.lastError = nil
            connectedAtDate = nil
        }
        notifyStatus()
        try launchProcess()
    }

    /// Serializes old FFmpeg teardown BEFORE launching the replacement process so two FFmpeg
    /// instances can never connect concurrently to the same RTMP ingest key (`FIX-05`).
    func restartManually() {
        let gen: UInt64 = lock.withLock {
            workerGeneration &+= 1
            isStoppedByUser = false
            isStopping = true
            reconnectWorkItem?.cancel()
            reconnectWorkItem = nil
            healthResetWorkItem?.cancel()
            healthResetWorkItem = nil
            status.isLive = false
            status.phase = .connecting
            status.bitrateKbps = 0
            status.uptimeSeconds = 0
            status.lastError = nil
            status.reconnectAttempt = 0
            connectedAtDate = nil
            return workerGeneration
        }
        notifyStatus()

        stopProcessOnly(gracefulDrain: false, generation: gen) { [weak self] in
            guard let self else { return }
            let stillCurrent = self.lock.withLock {
                guard !self.isStoppedByUser && self.workerGeneration == gen else { return false }
                self.isStopping = false
                self.audioRingBuffer.clear(resetCounters: true)
                return true
            }
            guard stillCurrent else { return }
            do {
                try self.launchProcess()
                self.requestKeyframe()
            } catch {
                self.lock.withLock {
                    guard self.workerGeneration == gen else { return }
                    self.status.isLive = false
                    self.status.phase = .failed
                    self.status.lastError = StudioProject.redactCredentialsInLogLine(error.localizedDescription)
                }
                self.notifyStatus()
            }
        }
    }

    func enqueueEncodedVideo(_ packet: EncodedFLVVideoPacket, fallbackSequenceHeader: Data?) {
        let (shouldQueue, didDrop): (Bool, Bool) = lock.withLock {
            guard !isStoppedByUser, !isStopping, process != nil else { return (false, false) }
            if queuedVideoCount >= Self.maxQueuedVideoPackets {
                // This destination is severely backpressured/stalled — drop cleanly rather than blocking encoder!
                return (false, true)
            }
            queuedVideoCount += 1
            return (true, false)
        }
        if didDrop {
            onFrameDropped()
        }
        guard shouldQueue else { return }

        writerQueue.async { [weak self] in
            guard let self else { return }
            defer {
                self.lock.withLock {
                    self.queuedVideoCount = max(0, self.queuedVideoCount - 1)
                }
            }

            let writeCtx: (handle: FileHandle, needHeader: Bool, baseMs: UInt32?)? = self.lock.withLock {
                guard !self.isStoppedByUser, !self.isStopping,
                      let handle = self.stdinPipe?.fileHandleForWriting else {
                    return nil
                }
                if !self.hasSentHeader {
                    // Always start/reconnect a destination cleanly on an IDR keyframe!
                    guard packet.isKeyframe else { return nil }
                    self.hasSentHeader = true
                    self.baseTimestampMs = packet.timestampMs
                    self.lastSentTimestampMs = 0
                    // Retain audio overlapping this keyframe (preserving t=0 startup PCM instead of clearing it,
                    // while discarding stale pre-keyframe audio on late/reconnecting destinations) (FIX-04).
                    let encodeAgeSec = max(0.0, min(0.25, CACurrentMediaTime() - packet.captureHostTimeSec))
                    let keepFrames: Int = packet.timestampMs == 0
                        ? max(Int(round((encodeAgeSec + 0.08) * 48_000.0)), 4800)
                        : Int(round(encodeAgeSec * 48_000.0))
                    self.audioRingBuffer.trimToRetainRecent(frames: keepFrames, anchorHostSec: packet.captureHostTimeSec)
                    return (handle, true, packet.timestampMs)
                }
                return (handle, false, self.baseTimestampMs)
            }
            guard let ctx = writeCtx else { return }

            let relMs: UInt32 = self.lock.withLock {
                let raw = packet.timestampMs >= (ctx.baseMs ?? 0) ? (packet.timestampMs - (ctx.baseMs ?? 0)) : 0
                let monotonic = ctx.needHeader ? 0 : max(raw, self.lastSentTimestampMs &+ 1)
                self.lastSentTimestampMs = monotonic
                return monotonic
            }

            let tag = RTMPMultiStreamer.wrapFLVTag(tagType: 0x09, timestampMs: relMs, payload: packet.avcBody)
            do {
                var totalBytes = 0
                if ctx.needHeader {
                    var preamble = RTMPMultiStreamer.makeFLVHeader()
                    if let seq = packet.sequenceHeaderTag ?? fallbackSequenceHeader {
                        preamble.append(seq)
                    }
                    try ctx.handle.write(contentsOf: preamble)
                    totalBytes += preamble.count
                }
                try ctx.handle.write(contentsOf: tag)
                totalBytes += tag.count
                self.lock.withLock {
                    self.status.bytesSent += Int64(totalBytes)
                }
            } catch {
                self.handlePipeWriteFailure(error)
            }
        }
    }

    func enqueueRawBGRA(_ data: Data) {
        let (shouldQueue, didDrop): (Bool, Bool) = lock.withLock {
            guard !isStoppedByUser, !isStopping, process != nil else { return (false, false) }
            if isWritingRawFrame { return (false, true) }
            isWritingRawFrame = true
            return (true, false)
        }
        if didDrop {
            onFrameDropped()
        }
        guard shouldQueue else { return }

        writerQueue.async { [weak self] in
            guard let self else { return }
            defer {
                self.lock.withLock { self.isWritingRawFrame = false }
            }
            let handle: FileHandle? = self.lock.withLock {
                guard !self.isStoppedByUser, !self.isStopping else { return nil }
                return self.stdinPipe?.fileHandleForWriting
            }
            guard let handle else { return }
            do {
                try handle.write(contentsOf: data)
                self.lock.withLock { self.status.bytesSent += Int64(data.count) }
            } catch {
                self.handlePipeWriteFailure(error)
            }
        }
    }

    func stopGracefully(completion: (() -> Void)? = nil) {
        let gen: UInt64 = lock.withLock {
            workerGeneration &+= 1
            isStoppedByUser = true
            isStopping = true
            reconnectWorkItem?.cancel()
            reconnectWorkItem = nil
            healthResetWorkItem?.cancel()
            healthResetWorkItem = nil
            status.isLive = false
            status.phase = .idle
            isLiveAudio = false
            return workerGeneration
        }
        notifyStatus()
        onLiveAudioChanged()
        stopProcessOnly(gracefulDrain: true, generation: gen, completion: completion)
    }

    private func launchProcess() throws {
        let candidateFIFOPath = FileManager.default.temporaryDirectory
            .appendingPathComponent("prismcam_rtmp_audio_\(destination.id.uuidString)_\(UUID().uuidString).fifo").path
        Darwin.unlink(candidateFIFOPath)
        let fifoCreated = Darwin.mkfifo(candidateFIFOPath, 0o600) == 0
        let activeFIFOPath: String? = fifoCreated ? candidateFIFOPath : nil

        let arguments = RTMPMultiStreamer.buildFFmpegArguments(
            width: resolution.width,
            height: resolution.height,
            fps: fps,
            destinations: [destination],
            audioInputPath: activeFIFOPath,
            usePreEncodedH264: usePreEncodedH264
        )
        guard !arguments.isEmpty else {
            if let path = activeFIFOPath { Darwin.unlink(path) }
            throw RTMPStreamerError.invalidDestinationURL(destination.name)
        }

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: ffmpegPath)
        proc.arguments = arguments

        let inPipe = Pipe()
        let errPipe = Pipe()
        let outPipe = Pipe()
        proc.standardInput = inPipe
        proc.standardError = errPipe
        proc.standardOutput = outPipe

        audioRingBuffer.clear(resetCounters: false)
        let fifoSession: RTMPAudioFIFOSession? = activeFIFOPath.map { path in
            RTMPAudioFIFOSession(
                fifoPath: path,
                audioQueue: audioQueue,
                ringBuffer: audioRingBuffer,
                onLiveStateChanged: { [weak self] active in
                    guard let self else { return }
                    self.lock.withLock {
                        self.isLiveAudio = active && !self.isStoppedByUser
                    }
                    self.onLiveAudioChanged()
                }
            )
        }

        lock.withLock {
            self.process = proc
            self.stdinPipe = inPipe
            self.stderrPipe = errPipe
            self.stderrLineBuffer = ""
            self.audioFIFOSession = fifoSession
            self.hasSentHeader = false
            self.baseTimestampMs = nil
            self.lastSentTimestampMs = 0
            self.queuedVideoCount = 0
            self.isWritingRawFrame = false
        }

        errPipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            if data.isEmpty {
                handle.readabilityHandler = nil
                return
            }
            guard let self, let chunk = String(data: data, encoding: .utf8) else { return }
            self.statsQueue.async { [weak self] in
                self?.consumeStderrChunk(chunk)
            }
        }

        outPipe.fileHandleForReading.readabilityHandler = { handle in
            if handle.availableData.isEmpty {
                handle.readabilityHandler = nil
            }
        }

        proc.terminationHandler = { [weak self] terminatedProc in
            guard let self else { return }
            errPipe.fileHandleForReading.readabilityHandler = nil
            outPipe.fileHandleForReading.readabilityHandler = nil
            self.handleProcessTerminated(terminatedProc)
        }

        do {
            try proc.run()
        } catch {
            errPipe.fileHandleForReading.readabilityHandler = nil
            outPipe.fileHandleForReading.readabilityHandler = nil
            lock.withLock {
                self.process = nil
                self.stdinPipe = nil
                self.stderrPipe = nil
                self.audioFIFOSession = nil
                self.status.isLive = false
                self.status.phase = .failed
                self.status.lastError = StudioProject.redactCredentialsInLogLine(error.localizedDescription)
            }
            fifoSession?.stopAndCleanup()
            notifyStatus()
            throw RTMPStreamerError.failedToLaunchFFmpeg(error.localizedDescription)
        }

        fifoSession?.start(process: proc)
        requestKeyframe()
    }

    private func handlePipeWriteFailure(_ error: Error) {
        let shouldTerminate: Process? = lock.withLock {
            guard !isStoppedByUser, !isStopping else { return nil }
            status.lastError = StudioProject.redactCredentialsInLogLine("Pipe write error: \(error.localizedDescription)")
            status.isLive = false
            return process
        }
        notifyStatus()
        if let proc = shouldTerminate, proc.isRunning {
            proc.terminate()
        }
    }

    private func handleProcessTerminated(_ terminatedProc: Process) {
        let exitCode = terminatedProc.terminationStatus
        var nextRetry: (DispatchWorkItem, TimeInterval)?
        let fifoToClose: RTMPAudioFIFOSession? = lock.withLock {
            guard self.process === terminatedProc else { return nil }
            self.process = nil
            self.stdinPipe = nil
            self.stderrPipe = nil
            self.isLiveAudio = false
            self.healthResetWorkItem?.cancel()
            self.healthResetWorkItem = nil
            let fifo = self.audioFIFOSession
            self.audioFIFOSession = nil

            if isStoppedByUser || isStopping {
                status.isLive = false
                status.phase = .idle
                return fifo
            }

            if status.reconnectAttempt < RTMPMultiStreamer.maxReconnectAttempts {
                status.reconnectAttempt += 1
                let attempt = status.reconnectAttempt
                let delay = RTMPMultiStreamer.reconnectBackoffSeconds(attempt: attempt)
                status.isLive = false
                status.phase = .retrying
                status.bitrateKbps = 0
                status.lastError = "Disconnected (exit \(exitCode)) — retrying (\(attempt)/\(RTMPMultiStreamer.maxReconnectAttempts)) in \(Int(delay))s"
                nextRetryDate = Date().addingTimeInterval(delay)
                status.nextRetrySeconds = Int(ceil(delay))
                reconnectWorkItem?.cancel()
                let item = DispatchWorkItem { [weak self] in
                    self?.attemptReconnect()
                }
                reconnectWorkItem = item
                nextRetry = (item, delay)
            } else {
                status.isLive = false
                status.phase = .failed
                status.bitrateKbps = 0
                nextRetryDate = nil
                status.nextRetrySeconds = nil
                status.lastError = "Failed after \(RTMPMultiStreamer.maxReconnectAttempts) reconnect attempts (exit \(exitCode))."
            }
            return fifo
        }

        fifoToClose?.stopAndCleanup()
        notifyStatus()
        onLiveAudioChanged()

        if let (item, delay) = nextRetry {
            reconnectQueue.asyncAfter(deadline: .now() + delay, execute: item)
        }
    }

    private func attemptReconnect() {
        let shouldProceed: Bool = lock.withLock {
            guard !isStoppedByUser, !isStopping else { return false }
            reconnectWorkItem = nil
            status.phase = .connecting
            status.isLive = false
            return true
        }
        guard shouldProceed else { return }
        notifyStatus()

        do {
            try launchProcess()
            // Reset retry counter only after staying in `.sending` for 30 continuous seconds
            let resetItem = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.lock.withLock {
                    if !self.isStoppedByUser && self.status.phase == .sending {
                        self.status.reconnectAttempt = 0
                    }
                }
                self.notifyStatus()
            }
            lock.withLock {
                healthResetWorkItem?.cancel()
                healthResetWorkItem = resetItem
            }
            reconnectQueue.asyncAfter(deadline: .now() + 30.0, execute: resetItem)
        } catch {
            var nextRetry: (DispatchWorkItem, TimeInterval)?
            lock.withLock {
                guard !isStoppedByUser, !isStopping else { return }
                if status.reconnectAttempt < RTMPMultiStreamer.maxReconnectAttempts {
                    status.reconnectAttempt += 1
                    let attempt = status.reconnectAttempt
                    let delay = RTMPMultiStreamer.reconnectBackoffSeconds(attempt: attempt)
                    status.phase = .retrying
                    status.isLive = false
                    nextRetryDate = Date().addingTimeInterval(delay)
                    status.nextRetrySeconds = Int(ceil(delay))
                    status.lastError = StudioProject.redactCredentialsInLogLine(error.localizedDescription)
                    let item = DispatchWorkItem { [weak self] in self?.attemptReconnect() }
                    reconnectWorkItem = item
                    nextRetry = (item, delay)
                } else {
                    status.phase = .failed
                    status.isLive = false
                    nextRetryDate = nil
                    status.nextRetrySeconds = nil
                    status.lastError = StudioProject.redactCredentialsInLogLine(error.localizedDescription)
                }
            }
            notifyStatus()
            if let (item, delay) = nextRetry {
                reconnectQueue.asyncAfter(deadline: .now() + delay, execute: item)
            }
        }
    }

    private func stopProcessOnly(gracefulDrain: Bool, generation: UInt64, completion: (() -> Void)? = nil) {
        let snap: (proc: Process?, inPipe: Pipe?, errPipe: Pipe?, fifo: RTMPAudioFIFOSession?) = lock.withLock {
            let result = (process, stdinPipe, stderrPipe, audioFIFOSession)
            audioFIFOSession = nil
            return result
        }
        snap.errPipe?.fileHandleForReading.readabilityHandler = nil

        let closeAndWaitVideoPipe = {
            self.writerQueue.async {
                try? snap.inPipe?.fileHandleForWriting.close()
                if let proc = snap.proc, proc.isRunning {
                    let deadline = Date().addingTimeInterval(gracefulDrain ? 0.90 : 0.25)
                    while proc.isRunning && Date() < deadline {
                        Thread.sleep(forTimeInterval: 0.02)
                    }
                    if proc.isRunning {
                        proc.terminate()
                        let termDeadline = Date().addingTimeInterval(0.25)
                        while proc.isRunning && Date() < termDeadline {
                            Thread.sleep(forTimeInterval: 0.02)
                        }
                    }
                }
                self.lock.withLock {
                    if self.process === snap.proc {
                        self.process = nil
                        self.stdinPipe = nil
                        self.stderrPipe = nil
                    }
                    // Only clear isStopping if no newer restart/start generation superseded this teardown.
                    if self.workerGeneration == generation {
                        self.isStopping = false
                    }
                }
                completion?()
            }
        }

        if gracefulDrain, let fifo = snap.fifo {
            // Drain queued PCM to FFmpeg before closing video EOF so the final audio tail is muxed cleanly (FIX-04).
            fifo.drainAndStop(maxWaitSeconds: 0.75) {
                closeAndWaitVideoPipe()
            }
        } else {
            snap.fifo?.stopAndCleanup()
            closeAndWaitVideoPipe()
        }
    }

    private func consumeStderrChunk(_ chunk: String) {
        let normalized = chunk.replacingOccurrences(of: "\r", with: "\n")
        stderrLineBuffer.append(normalized)
        var lines = stderrLineBuffer.components(separatedBy: "\n")
        if !stderrLineBuffer.hasSuffix("\n") {
            stderrLineBuffer = lines.popLast() ?? ""
        } else {
            stderrLineBuffer = ""
        }

        var didChange = false
        for line in lines where !line.isEmpty {
            let parsed = RTMPMultiStreamer.parseFFmpegStatsLine(line)
            if parsed.bitrateKbps == nil && parsed.uptimeSeconds == nil && parsed.errorMessage == nil {
                continue
            }
            lock.withLock {
                guard !isStoppedByUser, !isStopping else { return }
                let updated = RTMPMultiStreamer.applyParsedStats(
                    to: status,
                    bitrateKbps: parsed.bitrateKbps,
                    uptimeSeconds: parsed.uptimeSeconds,
                    errorMessage: parsed.errorMessage
                )
                if updated != status {
                    if updated.phase == .sending && connectedAtDate == nil {
                        connectedAtDate = Date()
                    }
                    status = updated
                    didChange = true
                }
            }
        }
        if didChange {
            notifyStatus()
        }
    }

    private func notifyStatus() {
        onStatusChanged(currentStatus)
    }
}

// MARK: - RTMP Multi-Destination Streamer

/// Hardware-accelerated Apple Silicon (`VTCompressionSession` H.264) simultaneous multi-destination
/// RTMP/RTMPS streamer with per-destination isolated `-c:v copy` muxer workers (FIX-04 & FIX-05).
public final class RTMPMultiStreamer: @unchecked Sendable {

    /// Standard Homebrew Apple Silicon and fallback search paths for FFmpeg.
    public static let defaultFFmpegSearchPaths: [String] = [
        "/opt/homebrew/bin/ffmpeg",
        "/usr/local/bin/ffmpeg",
        "/usr/bin/ffmpeg"
    ]

    /// Ensures broken pipe writes return EPIPE errors rather than terminating the host process.
    private static let installSIGPIPEIgnore: Void = {
        signal(SIGPIPE, SIG_IGN)
    }()

    // MARK: - Public Properties

    /// Custom FFmpeg executable path override (defaults to locating `/opt/homebrew/bin/ffmpeg`).
    public var ffmpegExecutablePath: String?

    /// Whether an RTMP streaming session is currently active.
    public var isStreaming: Bool {
        stateLock.withLock { _isStreaming }
    }

    /// Number of RTMP destinations actually verified as `.sending` (FIX-05: never counts connecting/failed outputs!).
    public var activeStreamCount: Int {
        stateLock.withLock {
            destinationStatuses.values.filter { $0.phase == .sending }.count
        }
    }

    /// Total number of enabled RTMP destinations in the active session.
    public var enabledDestinationCount: Int {
        stateLock.withLock { activeDestinations.count }
    }

    /// Effective shared video bitrate (kbps) used by the single hardware encoder across all destinations.
    public var effectiveSharedVideoBitrateKbps: Int {
        stateLock.withLock { _effectiveSharedVideoBitrateKbps }
    }

    /// Total PCM audio frames overwritten across destination ring buffers since stream start (0 = zero audio loss).
    public var totalOverwrittenAudioFrames: Int64 {
        let workerList = stateLock.withLock { Array(workers.values) }
        return workerList.reduce(0) { $0 + $1.audioRingBuffer.overwrittenFrameCount }
    }

    /// Number of video frames dropped due to pipe backpressure since stream start.
    public var droppedFrameCount: Int64 {
        stateLock.withLock { _droppedFrameCount }
    }

    /// Whether live mixed stereo 48 kHz PCM audio is actively streaming into at least one FFmpeg worker.
    public var isLiveAudioActive: Bool {
        stateLock.withLock { _isLiveAudioActive }
    }

    // MARK: - Private State

    /// Maximum number of automatic reconnect attempts per destination after an unexpected disconnect.
    public static let maxReconnectAttempts: Int = 5

    /// Exponential backoff schedule (in seconds) for RTMP auto-reconnect attempts `1...5`.
    public static func reconnectBackoffSeconds(attempt: Int) -> TimeInterval {
        let schedule: [TimeInterval] = [2, 4, 8, 15, 30]
        let index = max(0, min(schedule.count - 1, attempt - 1))
        return schedule[index]
    }

    private static let pcmAudioFormat = AVAudioFormat(
        standardFormatWithSampleRate: 48_000,
        channels: 2
    )!

    private let stateLock = NSLock()
    private let converterLock = NSLock()

    private var _isStreaming: Bool = false
    private var _isStopping: Bool = false
    private var _isLiveAudioActive: Bool = false
    private var _droppedFrameCount: Int64 = 0
    private var _effectiveSharedVideoBitrateKbps: Int = 6000
    private var targetWidth: Int = 0
    private var targetHeight: Int = 0
    private var activeDestinations: [RTMPDestination] = []
    private var destinationStatuses: [UUID: StreamDestinationStatus] = [:]
    private var workers: [UUID: RTMPDestinationWorker] = [:]

    private var compressionSession: VTCompressionSession?
    private var isUsingPreEncodedH264: Bool = false
    private var vtFPS: Int = 30
    private var vtFirstFrameHostTime: CFTimeInterval = 0
    private var vtLastFLVTimestampMs: UInt32 = 0
    private var forceNextKeyframe: Bool = false
    private var latestSequenceHeaderTag: Data?
    private var packedFrameBuffer: [UInt8] = []
    private var cachedAudioConverter: AVAudioConverter?
    private var cachedAudioConverterSourceFormat: AVAudioFormat?

    // MARK: - Lifecycle

    public init(ffmpegExecutablePath: String? = nil) {
        self.ffmpegExecutablePath = ffmpegExecutablePath
    }

    deinit {
        stopStreaming()
    }

    // MARK: - Pure, Unit-Testable Helpers

    /// Preserves all unwritten bytes on `EAGAIN` — including when `totalWritten == 0` (FIX-04).
    public static func retainUnwrittenBytes(
        from base: UnsafeRawPointer,
        byteCount: Int,
        totalWritten: Int
    ) -> [UInt8] {
        let clampedWritten = max(0, min(byteCount, totalWritten))
        let remaining = byteCount - clampedWritten
        guard remaining > 0 else { return [] }
        let tailPtr = base.advanced(by: clampedWritten).assumingMemoryBound(to: UInt8.self)
        return Array(UnsafeBufferPointer(start: tailPtr, count: remaining))
    }

    /// Updates a single destination's delivery status strictly from FFmpeg progress/error telemetry (FIX-05).
    public static func applyParsedStats(
        to current: StreamDestinationStatus,
        bitrateKbps: Double?,
        uptimeSeconds: Double?,
        errorMessage: String?
    ) -> StreamDestinationStatus {
        var next = current
        if let kbps = bitrateKbps {
            next.bitrateKbps = kbps
        }
        if let uptime = uptimeSeconds {
            next.uptimeSeconds = uptime
        }
        let hasVerifiedProgress = (bitrateKbps ?? 0) > 0 || (uptimeSeconds ?? 0) > 0
        if hasVerifiedProgress {
            next.phase = .sending
            next.isLive = true
            next.lastError = nil
        }
        if let err = errorMessage {
            next.lastError = StudioProject.redactCredentialsInLogLine(err)
            if !hasVerifiedProgress {
                next.isLive = false
                if next.phase == .sending {
                    next.phase = .retrying
                }
            }
        }
        return next
    }

    /// Builds hardware-accelerated Apple Silicon (`h264_videotoolbox` or `-c:v copy`) FFmpeg CLI arguments.
    /// Includes `-analyzeduration 100000 -probesize 32768` before the known FLV pipe (FIX-04) so audio
    /// FIFO reading starts immediately without 4+ seconds of startup PCM overflow.
    public static func buildFFmpegArguments(
        width: Int,
        height: Int,
        fps: Int,
        destinations: [RTMPDestination],
        audioInputPath: String? = nil,
        usePreEncodedH264: Bool = false
    ) -> [String] {
        let enabled = destinations.filter {
            $0.enabled && !$0.fullRTMPURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        guard !enabled.isEmpty else { return [] }

        let safeWidth = max(16, width)
        let safeHeight = max(16, height)
        let safeFPS = max(1, min(120, fps))
        let gopSize = safeFPS * 2

        let videoBitrateKbps = max(500, enabled.map(\.videoBitrateKbps).max() ?? 6000)
        let audioBitrateKbps = max(64, min(320, enabled.map(\.audioBitrateKbps).max() ?? 160))

        var args: [String] = [
            "-hide_banner",
            "-loglevel", "info",
            "-stats"
        ]

        if usePreEncodedH264 {
            // FIX-04: Known FLV H.264 pipe — keep startup analysis brief (100 ms / 32 KB) so FFmpeg
            // opens and drains the audio FIFO immediately instead of overflowing 4+ seconds of PCM.
            args.append(contentsOf: [
                "-analyzeduration", "100000",
                "-probesize", "32768",
                "-f", "flv",
                "-i", "pipe:0"
            ])
        } else {
            args.append(contentsOf: [
                "-f", "rawvideo",
                "-pix_fmt", "bgra",
                "-s", "\(safeWidth)x\(safeHeight)",
                "-r", "\(safeFPS)",
                "-i", "pipe:0"
            ])
        }

        if let audioPath = audioInputPath?.trimmingCharacters(in: .whitespacesAndNewlines),
           !audioPath.isEmpty {
            args.append(contentsOf: [
                "-thread_queue_size", "512",
                "-f", "f32le",
                "-ar", "48000",
                "-ac", "2",
                "-i", audioPath
            ])
        } else {
            args.append(contentsOf: [
                "-f", "lavfi",
                "-i", "anullsrc=channel_layout=stereo:sample_rate=48000"
            ])
        }

        if usePreEncodedH264 {
            args.append(contentsOf: [
                "-c:v", "copy",
                "-c:a", "aac",
                "-b:a", "\(audioBitrateKbps)k",
                "-ar", "48000",
                "-ac", "2",
                "-shortest"
            ])
        } else {
            args.append(contentsOf: [
                "-c:v", "h264_videotoolbox",
                "-realtime", "true",
                "-allow_sw", "1",
                "-profile:v", "high",
                "-pix_fmt", "yuv420p",
                "-b:v", "\(videoBitrateKbps)k",
                "-maxrate", "\(videoBitrateKbps)k",
                "-bufsize", "\(videoBitrateKbps * 2)k",
                "-g", "\(gopSize)",
                "-c:a", "aac",
                "-b:a", "\(audioBitrateKbps)k",
                "-ar", "48000",
                "-ac", "2",
                "-shortest"
            ])
        }

        if enabled.count == 1 {
            args.append(contentsOf: [
                "-flvflags", "no_duration_filesize",
                "-f", "flv",
                enabled[0].fullRTMPURL
            ])
        } else {
            let teeOutputs = enabled.map { dest -> String in
                let escaped = escapeTeeDestinationURL(dest.fullRTMPURL)
                return "[f=flv:onfail=ignore:flvflags=no_duration_filesize]\(escaped)"
            }.joined(separator: "|")

            args.append(contentsOf: [
                "-flags", "+global_header",
                "-map", "0:v",
                "-map", "1:a",
                "-f", "tee",
                teeOutputs
            ])
        }

        return args
    }

    /// Parses a single FFmpeg stderr status or diagnostic line for live bitrate (kbps),
    /// stream uptime (seconds), and any transport/connection error message.
    public static func parseFFmpegStatsLine(
        _ line: String
    ) -> (bitrateKbps: Double?, uptimeSeconds: Double?, errorMessage: String?) {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return (nil, nil, nil) }

        var bitrateKbps: Double?
        var uptimeSeconds: Double?
        var errorMessage: String?

        if let bitrateRange = trimmed.range(of: #"bitrate=\s*([0-9]+(?:\.[0-9]+)?)\s*kbits/s"#, options: .regularExpression) {
            let match = String(trimmed[bitrateRange])
            if let numRange = match.range(of: #"[0-9]+(?:\.[0-9]+)?"#, options: .regularExpression),
               let value = Double(match[numRange]) {
                bitrateKbps = value
            }
        }

        if let timeRange = trimmed.range(of: #"time=\s*(\d{2}):(\d{2}):(\d{2}(?:\.\d+)?)"#, options: .regularExpression) {
            let match = String(trimmed[timeRange])
            if let valuePart = match.split(separator: "=").last {
                let parts = valuePart.trimmingCharacters(in: .whitespaces).split(separator: ":")
                if parts.count == 3,
                   let hours = Double(parts[0]),
                   let minutes = Double(parts[1]),
                   let seconds = Double(parts[2]) {
                    uptimeSeconds = hours * 3600.0 + minutes * 60.0 + seconds
                }
            }
        }

        let lower = trimmed.lowercased()
        let errorIndicators = [
            "connection refused",
            "input/output error",
            "i/o error",
            "broken pipe",
            "failed to connect",
            "unable to open",
            "server returned",
            "error opening output",
            "conversion failed",
            "invalid data found",
            "operation timed out",
            "rtmp_readpacket"
        ]
        if errorIndicators.contains(where: { lower.contains($0) }) || lower.hasPrefix("error") {
            errorMessage = trimmed
        }

        return (bitrateKbps, uptimeSeconds, errorMessage)
    }

    private static func isSafeExecutableBinary(at path: String) -> Bool {
        let resolved = URL(fileURLWithPath: path).resolvingSymlinksInPath().standardizedFileURL.path
        guard !resolved.hasPrefix("/tmp/"),
              !resolved.hasPrefix("/private/tmp/"),
              !resolved.hasPrefix("/var/tmp/") else {
            return false
        }
        var st = stat()
        let currentUID = getuid()
        guard stat(resolved, &st) == 0,
              (st.st_mode & S_IFMT) == S_IFREG,
              (st.st_mode & (S_IWGRP | S_IWOTH)) == 0,
              (st.st_uid == 0 || st.st_uid == currentUID),
              FileManager.default.isExecutableFile(atPath: resolved) else {
            return false
        }
        var parentURL = URL(fileURLWithPath: resolved).deletingLastPathComponent()
        while parentURL.path != "/" && !parentURL.path.isEmpty {
            var dirSt = stat()
            if stat(parentURL.path, &dirSt) == 0 {
                if (dirSt.st_mode & S_IWOTH) != 0 {
                    return false
                }
            }
            let next = parentURL.deletingLastPathComponent()
            if next.path == parentURL.path { break }
            parentURL = next
        }
        return true
    }

    /// Resolves the FFmpeg executable path if installed on the system.
    public static func locateFFmpeg(preferredPath: String? = nil) -> String? {
        if let preferred = preferredPath, isSafeExecutableBinary(at: preferred) {
            return preferred
        }
        for path in defaultFFmpegSearchPaths {
            if isSafeExecutableBinary(at: path) {
                return path
            }
        }
        return nil
    }

    // MARK: - Streaming Control

    /// Starts streaming simultaneously to all enabled `destinations` using one shared hardware H.264
    /// `VTCompressionSession` feeding an isolated `-c:v copy` FFmpeg muxer worker per destination (FIX-05).
    public func startStreaming(
        destinations: [RTMPDestination],
        resolution: OutputResolution,
        fps: Int
    ) throws {
        _ = Self.installSIGPIPEIgnore

        let alreadyActive = stateLock.withLock { _isStreaming }
        if alreadyActive {
            throw RTMPStreamerError.alreadyStreaming
        }

        let enabled = destinations.filter(\.enabled)
        guard !enabled.isEmpty else {
            throw RTMPStreamerError.noEnabledDestinations
        }
        for dest in enabled {
            let url = dest.fullRTMPURL.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !url.isEmpty,
                  (url.lowercased().hasPrefix("rtmp://") || url.lowercased().hasPrefix("rtmps://")) else {
                throw RTMPStreamerError.invalidDestinationURL(dest.name)
            }
        }

        guard let ffmpegPath = Self.locateFFmpeg(preferredPath: ffmpegExecutablePath) else {
            throw RTMPStreamerError.ffmpegNotFound(
                (ffmpegExecutablePath.map { [$0] } ?? []) + Self.defaultFFmpegSearchPaths
            )
        }

        let clampedFPS = max(15, min(60, fps))
        let sharedVideoBitrateKbps = max(500, enabled.map(\.videoBitrateKbps).max() ?? 6000)
        let vtSession = createHardwareH264Session(
            width: resolution.width,
            height: resolution.height,
            fps: clampedFPS,
            bitrateKbps: sharedVideoBitrateKbps
        )
        let usePreEncoded = (vtSession != nil)

        var createdWorkers: [UUID: RTMPDestinationWorker] = [:]
        var initialStatuses: [UUID: StreamDestinationStatus] = [:]
        for dest in destinations where !dest.enabled {
            initialStatuses[dest.id] = StreamDestinationStatus(
                destinationID: dest.id,
                isLive: false,
                phase: .idle
            )
        }

        for dest in enabled {
            let worker = RTMPDestinationWorker(
                destination: dest,
                ffmpegPath: ffmpegPath,
                resolution: resolution,
                fps: clampedFPS,
                usePreEncodedH264: usePreEncoded,
                requestKeyframe: { [weak self] in
                    self?.stateLock.withLock {
                        self?.forceNextKeyframe = true
                    }
                },
                onStatusChanged: { [weak self] updatedStatus in
                    self?.stateLock.withLock {
                        self?.destinationStatuses[updatedStatus.destinationID] = updatedStatus
                    }
                },
                onLiveAudioChanged: { [weak self] in
                    self?.refreshLiveAudioFlag()
                },
                onFrameDropped: { [weak self] in
                    self?.stateLock.withLock {
                        self?._droppedFrameCount += 1
                    }
                }
            )
            createdWorkers[dest.id] = worker
            initialStatuses[dest.id] = worker.currentStatus
        }

        stateLock.withLock {
            self.targetWidth = resolution.width
            self.targetHeight = resolution.height
            self.activeDestinations = enabled
            self.destinationStatuses = initialStatuses
            self.workers = createdWorkers
            self.compressionSession = vtSession
            self.isUsingPreEncodedH264 = usePreEncoded
            self.vtFPS = clampedFPS
            self.vtFirstFrameHostTime = 0
            self.vtLastFLVTimestampMs = 0
            self.forceNextKeyframe = true
            self.latestSequenceHeaderTag = nil
            self._droppedFrameCount = 0
            self._effectiveSharedVideoBitrateKbps = sharedVideoBitrateKbps
            self._isStopping = false
            self._isLiveAudioActive = false
            self._isStreaming = true
        }

        var startedAny = false
        var firstError: Error?
        for dest in enabled {
            if let worker = createdWorkers[dest.id] {
                do {
                    try worker.start(resetRetries: true)
                    startedAny = true
                } catch {
                    if firstError == nil { firstError = error }
                }
            }
        }

        if !startedAny, let firstError {
            stopStreaming()
            throw firstError
        }
    }

    /// Manually restarts a single failed/retrying destination without interrupting other live destinations (FIX-05).
    public func restartDestination(_ destinationID: UUID) {
        let worker = stateLock.withLock { _isStreaming ? workers[destinationID] : nil }
        worker?.restartManually()
    }

    /// Pushes mixed stereo PCM audio into every active destination worker's independent ring buffer.
    public func pushAudioBuffer(_ buffer: AVAudioPCMBuffer, captureHostTime: Double? = nil) {
        let workerList: [RTMPDestinationWorker] = stateLock.withLock {
            guard _isStreaming && !_isStopping else { return [] }
            return Array(workers.values)
        }
        guard !workerList.isEmpty, buffer.frameLength > 0 else { return }

        let nowSec = CACurrentMediaTime()
        let format = buffer.format
        let frameCount = Int(buffer.frameLength)

        if format.sampleRate == 48_000 && format.commonFormat == .pcmFormatFloat32 && !format.isInterleaved,
           let channelData = buffer.floatChannelData {
            if format.channelCount >= 2 {
                for w in workerList {
                    w.audioRingBuffer.writePlanar(
                        left: channelData[0],
                        right: channelData[1],
                        frameCount: frameCount,
                        captureHostTime: captureHostTime,
                        nowSec: nowSec
                    )
                }
                return
            } else if format.channelCount == 1 {
                for w in workerList {
                    w.audioRingBuffer.writePlanar(
                        left: channelData[0],
                        right: channelData[0],
                        frameCount: frameCount,
                        captureHostTime: captureHostTime,
                        nowSec: nowSec
                    )
                }
                return
            }
        }

        if format.sampleRate == 48_000 && format.commonFormat == .pcmFormatFloat32 &&
            format.isInterleaved && format.channelCount == 2 {
            let abl = UnsafeMutableAudioBufferListPointer(buffer.mutableAudioBufferList)
            if let first = abl.first,
               let rawPtr = first.mData?.assumingMemoryBound(to: Float.self) {
                for w in workerList {
                    w.audioRingBuffer.writeInterleaved(
                        samples: rawPtr,
                        frameCount: frameCount,
                        captureHostTime: captureHostTime,
                        nowSec: nowSec
                    )
                }
                return
            }
        }

        if let converted = convertTo48kStereoFloat(buffer),
           let channelData = converted.floatChannelData,
           converted.frameLength > 0 {
            let count = Int(converted.frameLength)
            for w in workerList {
                w.audioRingBuffer.writePlanar(
                    left: channelData[0],
                    right: channelData[1],
                    frameCount: count,
                    captureHostTime: captureHostTime,
                    nowSec: nowSec
                )
            }
        }
    }

    /// Pushes a BGRA/NV12 `CVPixelBuffer` once into Apple Silicon's hardware `VTCompressionSession`
    /// and fans out the compressed H.264 FLV payload to every isolated destination worker.
    public func pushVideoFrame(_ pixelBuffer: CVPixelBuffer) {
        let state: (width: Int, height: Int, vt: VTCompressionSession?, fps: Int, forceIDR: Bool)? = stateLock.withLock {
            guard _isStreaming && !_isStopping else { return nil }
            let forceIDR = forceNextKeyframe
            forceNextKeyframe = false
            if let vt = compressionSession, isUsingPreEncodedH264 {
                return (targetWidth, targetHeight, vt, vtFPS, forceIDR)
            }
            return (targetWidth, targetHeight, nil, vtFPS, false)
        }
        guard let target = state else { return }

        if let vt = target.vt {
            let nowHost = CACurrentMediaTime()
            let elapsedMs: UInt32 = stateLock.withLock {
                if vtFirstFrameHostTime == 0 {
                    vtFirstFrameHostTime = nowHost
                    vtLastFLVTimestampMs = 0
                    return 0
                }
                let rawMs = UInt32(max(0, Int((nowHost - vtFirstFrameHostTime) * 1000.0)))
                let monotonicMs = max(rawMs, vtLastFLVTimestampMs &+ 1)
                vtLastFLVTimestampMs = monotonicMs
                return monotonicMs
            }
            let pts = CMTime(value: Int64(elapsedMs), timescale: 1000)
            let dur = CMTime(value: 1, timescale: CMTimeScale(max(1, target.fps)))
            let frameProps: CFDictionary? = target.forceIDR
                ? ([kVTEncodeFrameOptionKey_ForceKeyFrame: kCFBooleanTrue] as CFDictionary)
                : nil
            var flags: VTEncodeInfoFlags = []
            _ = VTCompressionSessionEncodeFrame(
                vt,
                imageBuffer: pixelBuffer,
                presentationTimeStamp: pts,
                duration: dur,
                frameProperties: frameProps,
                infoFlagsOut: &flags
            ) { [weak self] status, _, sampleBuffer in
                guard status == noErr, let sb = sampleBuffer, let self else { return }
                let tsMs = UInt32(max(0, Int(CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(sb)) * 1000.0)))
                let seqHeader = Self.makeFLVVideoSequenceHeader(from: sb)
                guard let (avcBody, isKeyframe) = Self.makeFLVVideoBody(from: sb) else { return }

                let (workerList, cachedSeq): ([RTMPDestinationWorker], Data?) = self.stateLock.withLock {
                    guard self._isStreaming && !self._isStopping else { return ([], nil) }
                    if let seqHeader {
                        self.latestSequenceHeaderTag = seqHeader
                    }
                    return (Array(self.workers.values), self.latestSequenceHeaderTag)
                }
                let packet = EncodedFLVVideoPacket(
                    timestampMs: tsMs,
                    captureHostTimeSec: nowHost,
                    isKeyframe: isKeyframe,
                    avcBody: avcBody,
                    sequenceHeaderTag: seqHeader
                )
                for worker in workerList {
                    worker.enqueueEncodedVideo(packet, fallbackSequenceHeader: cachedSeq)
                }
            }
            return
        }

        // Software fallback when VideoToolbox hardware session unavailable
        guard let frameData = extractPackedBGRAFrame(
            from: pixelBuffer,
            expectedWidth: target.width,
            expectedHeight: target.height
        ) else { return }
        let workerList = stateLock.withLock { Array(workers.values) }
        for worker in workerList {
            worker.enqueueRawBGRA(frameData)
        }
    }

    /// Gracefully drains queued audio & video buffers and stops all RTMP destination workers cleanly.
    public func stopStreaming() {
        let snapshot: (workerList: [RTMPDestinationWorker], vt: VTCompressionSession?) = stateLock.withLock {
            guard _isStreaming || !workers.isEmpty || compressionSession != nil else {
                return ([], nil)
            }
            _isStopping = true
            _isStreaming = false
            _isLiveAudioActive = false
            let list = Array(workers.values)
            workers.removeAll()
            for id in destinationStatuses.keys {
                destinationStatuses[id]?.isLive = false
                destinationStatuses[id]?.phase = .idle
            }
            let vt = compressionSession
            compressionSession = nil
            isUsingPreEncodedH264 = false
            latestSequenceHeaderTag = nil
            return (list, vt)
        }

        if let vt = snapshot.vt {
            VTCompressionSessionCompleteFrames(vt, untilPresentationTimeStamp: .invalid)
            VTCompressionSessionInvalidate(vt)
        }
        let stopGroup = DispatchGroup()
        for worker in snapshot.workerList {
            stopGroup.enter()
            worker.stopGracefully {
                stopGroup.leave()
            }
        }
        // Bounded wait so rapid Stop -> Start or app quit never launches overlapping FFmpeg connections
        // against the same RTMP stream key while previous teardown is still closing pipes (FIX-05).
        _ = stopGroup.wait(timeout: .now() + 1.5)
        stateLock.withLock {
            _isStopping = false
        }
    }

    /// Returns a snapshot of per-destination streaming telemetry (`phase`, `isLive`, `bitrateKbps`, `uptimeSeconds`, `lastError`).
    public func statuses() -> [UUID: StreamDestinationStatus] {
        let (workerMap, fallbackMap) = stateLock.withLock { (workers, destinationStatuses) }
        var snapshot = fallbackMap
        for (id, worker) in workerMap {
            snapshot[id] = worker.currentStatus
        }
        return snapshot
    }

    private func refreshLiveAudioFlag() {
        let workerList = stateLock.withLock { Array(workers.values) }
        let anyAudio = workerList.contains { $0.isAudioActive }
        stateLock.withLock {
            _isLiveAudioActive = anyAudio && _isStreaming
        }
    }

    // MARK: - Hardware VideoToolbox H.264 Encoder (Zero-Copy IOSurface)

    private func createHardwareH264Session(width: Int, height: Int, fps: Int, bitrateKbps: Int) -> VTCompressionSession? {
        var sessionOpt: VTCompressionSession?
        let encoderSpec: [CFString: Any] = [
            kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder: true
        ]
        let status = VTCompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            width: Int32(max(2, width)),
            height: Int32(max(2, height)),
            codecType: kCMVideoCodecType_H264,
            encoderSpecification: encoderSpec as CFDictionary,
            imageBufferAttributes: nil,
            compressedDataAllocator: nil,
            outputCallback: nil,
            refcon: nil,
            compressionSessionOut: &sessionOpt
        )
        guard status == noErr, let session = sessionOpt else { return nil }

        let bps = max(500_000, bitrateKbps * 1000)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_ProfileLevel, value: kVTProfileLevel_H264_High_AutoLevel)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AllowFrameReordering, value: kCFBooleanFalse)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AverageBitRate, value: NSNumber(value: bps))
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_MaxKeyFrameInterval, value: NSNumber(value: fps * 2))
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration, value: NSNumber(value: 2.0))
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_ExpectedFrameRate, value: NSNumber(value: fps))
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_DataRateLimits, value: [bps / 8 * 2, 1] as CFArray)

        guard VTCompressionSessionPrepareToEncodeFrames(session) == noErr else {
            VTCompressionSessionInvalidate(session)
            return nil
        }
        return session
    }

    public static func extractAnnexBH264Bytes(from sampleBuffer: CMSampleBuffer) -> Data? {
        guard let blockBuffer = CMSampleBufferGetDataBuffer(sampleBuffer) else { return nil }
        let startCode: [UInt8] = [0x00, 0x00, 0x00, 0x01]
        var output = Data()

        var isKeyframe = true
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[CFString: Any]],
           let first = attachments.first,
           let notSync = first[kCMSampleAttachmentKey_NotSync] as? Bool, notSync {
            isKeyframe = false
        }

        if isKeyframe, let formatDesc = CMSampleBufferGetFormatDescription(sampleBuffer) {
            var paramCount: Int = 0
            if CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
                formatDesc,
                parameterSetIndex: 0,
                parameterSetPointerOut: nil,
                parameterSetSizeOut: nil,
                parameterSetCountOut: &paramCount,
                nalUnitHeaderLengthOut: nil
            ) == noErr {
                for idx in 0..<paramCount {
                    var ptr: UnsafePointer<UInt8>?
                    var size: Int = 0
                    if CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
                        formatDesc,
                        parameterSetIndex: idx,
                        parameterSetPointerOut: &ptr,
                        parameterSetSizeOut: &size,
                        parameterSetCountOut: nil,
                        nalUnitHeaderLengthOut: nil
                    ) == noErr, let validPtr = ptr, size > 0 {
                        output.append(contentsOf: startCode)
                        output.append(validPtr, count: size)
                    }
                }
            }
        }

        var totalLength: Int = 0
        var dataPointer: UnsafeMutablePointer<Int8>?
        guard CMBlockBufferGetDataPointer(
            blockBuffer,
            atOffset: 0,
            lengthAtOffsetOut: nil,
            totalLengthOut: &totalLength,
            dataPointerOut: &dataPointer
        ) == kCMBlockBufferNoErr, let basePtr = dataPointer, totalLength > 4 else {
            return nil
        }

        let raw = UnsafeRawPointer(basePtr)
        var offset = 0
        while offset + 4 <= totalLength {
            var naluLenBE: UInt32 = 0
            memcpy(&naluLenBE, raw.advanced(by: offset), 4)
            let naluLen = Int(UInt32(bigEndian: naluLenBE))
            offset += 4
            guard naluLen > 0, offset + naluLen <= totalLength else { break }
            output.append(contentsOf: startCode)
            output.append(raw.advanced(by: offset).assumingMemoryBound(to: UInt8.self), count: naluLen)
            offset += naluLen
        }

        return output.isEmpty ? nil : output
    }

    public static func makeFLVHeader() -> Data {
        Data([0x46, 0x4C, 0x56, 0x01, 0x01, 0x00, 0x00, 0x00, 0x09, 0x00, 0x00, 0x00, 0x00])
    }

    public static func makeFLVVideoSequenceHeader(from sampleBuffer: CMSampleBuffer) -> Data? {
        guard let formatDesc = CMSampleBufferGetFormatDescription(sampleBuffer),
              let extAtoms = CMFormatDescriptionGetExtension(
                formatDesc,
                extensionKey: kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms
              ) as? [String: Any],
              let avcC = extAtoms["avcC"] as? Data,
              !avcC.isEmpty else {
            return nil
        }
        var body = Data(capacity: 5 + avcC.count)
        body.append(contentsOf: [0x17, 0x00, 0x00, 0x00, 0x00])
        body.append(avcC)
        return wrapFLVTag(tagType: 0x09, timestampMs: 0, payload: body)
    }

    public static func makeFLVVideoBody(from sampleBuffer: CMSampleBuffer) -> (body: Data, isKeyframe: Bool)? {
        guard let blockBuffer = CMSampleBufferGetDataBuffer(sampleBuffer) else { return nil }
        var totalLength: Int = 0
        var dataPointer: UnsafeMutablePointer<Int8>?
        guard CMBlockBufferGetDataPointer(
            blockBuffer,
            atOffset: 0,
            lengthAtOffsetOut: nil,
            totalLengthOut: &totalLength,
            dataPointerOut: &dataPointer
        ) == kCMBlockBufferNoErr, let basePtr = dataPointer, totalLength > 0 else {
            return nil
        }

        var isKeyframe = true
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[CFString: Any]],
           let first = attachments.first,
           let notSync = first[kCMSampleAttachmentKey_NotSync] as? Bool, notSync {
            isKeyframe = false
        }

        var body = Data(capacity: 5 + totalLength)
        body.append(contentsOf: [isKeyframe ? 0x17 : 0x27, 0x01, 0x00, 0x00, 0x00])
        body.append(UnsafeRawPointer(basePtr).assumingMemoryBound(to: UInt8.self), count: totalLength)
        return (body, isKeyframe)
    }

    public static func makeFLVVideoFrameTag(from sampleBuffer: CMSampleBuffer, timestampMs: UInt32) -> Data? {
        guard let (body, _) = makeFLVVideoBody(from: sampleBuffer) else { return nil }
        return wrapFLVTag(tagType: 0x09, timestampMs: timestampMs, payload: body)
    }

    public static func wrapFLVTag(tagType: UInt8, timestampMs: UInt32, payload: Data) -> Data {
        let size = UInt32(payload.count)
        var tag = Data(capacity: 11 + payload.count + 4)
        tag.append(tagType)
        tag.append(UInt8((size >> 16) & 0xFF))
        tag.append(UInt8((size >> 8) & 0xFF))
        tag.append(UInt8(size & 0xFF))
        tag.append(UInt8((timestampMs >> 16) & 0xFF))
        tag.append(UInt8((timestampMs >> 8) & 0xFF))
        tag.append(UInt8(timestampMs & 0xFF))
        tag.append(UInt8((timestampMs >> 24) & 0xFF))
        tag.append(contentsOf: [0x00, 0x00, 0x00])
        tag.append(payload)
        let prevTagSize = UInt32(11 + payload.count)
        tag.append(UInt8((prevTagSize >> 24) & 0xFF))
        tag.append(UInt8((prevTagSize >> 16) & 0xFF))
        tag.append(UInt8((prevTagSize >> 8) & 0xFF))
        tag.append(UInt8(prevTagSize & 0xFF))
        return tag
    }

    // MARK: - Private Helpers

    private func convertTo48kStereoFloat(_ source: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        converterLock.lock()
        defer { converterLock.unlock() }

        let targetFormat = Self.pcmAudioFormat
        if cachedAudioConverter == nil || cachedAudioConverterSourceFormat != source.format {
            cachedAudioConverter = AVAudioConverter(from: source.format, to: targetFormat)
            cachedAudioConverterSourceFormat = source.format
        }
        guard let converter = cachedAudioConverter else { return nil }

        let ratio = targetFormat.sampleRate / max(1.0, source.format.sampleRate)
        let estimatedFrames = AVAudioFrameCount(ceil(Double(source.frameLength) * ratio)) + 16
        guard let output = AVAudioPCMBuffer(
            pcmFormat: targetFormat,
            frameCapacity: max(64, estimatedFrames)
        ) else {
            return nil
        }

        var consumed = false
        var error: NSError?
        let status = converter.convert(to: output, error: &error) { _, outStatus in
            if consumed {
                outStatus.pointee = .noDataNow
                return nil
            }
            consumed = true
            outStatus.pointee = .haveData
            return source
        }
        if status == .error || error != nil || output.frameLength == 0 {
            return nil
        }
        return output
    }

    private func extractPackedBGRAFrame(
        from pixelBuffer: CVPixelBuffer,
        expectedWidth: Int,
        expectedHeight: Int
    ) -> Data? {
        let width = CVPixelBufferGetWidth(pixelBuffer)
        let height = CVPixelBufferGetHeight(pixelBuffer)
        guard width == expectedWidth, height == expectedHeight else {
            return nil
        }

        let packedRowBytes = width * 4
        let totalBytes = packedRowBytes * height
        let pixelFormat = CVPixelBufferGetPixelFormatType(pixelBuffer)

        if pixelFormat != kCVPixelFormatType_32BGRA {
            var cgOpt: CGImage?
            guard VTCreateCGImageFromCVPixelBuffer(pixelBuffer, options: nil, imageOut: &cgOpt) == noErr,
                  let cgImage = cgOpt else {
                return nil
            }
            if packedFrameBuffer.count != totalBytes {
                packedFrameBuffer = [UInt8](repeating: 0, count: totalBytes)
            }
            let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
            let bitmapInfo = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
            let rendered = packedFrameBuffer.withUnsafeMutableBytes { raw -> Bool in
                guard let base = raw.baseAddress,
                      let ctx = CGContext(
                        data: base,
                        width: width,
                        height: height,
                        bitsPerComponent: 8,
                        bytesPerRow: packedRowBytes,
                        space: colorSpace,
                        bitmapInfo: bitmapInfo
                      ) else { return false }
                ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))
                return true
            }
            return rendered ? Data(packedFrameBuffer) : nil
        }

        let lockResult = CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
        guard lockResult == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }

        guard let baseAddress = CVPixelBufferGetBaseAddress(pixelBuffer) else { return nil }
        let bytesPerRow = CVPixelBufferGetBytesPerRow(pixelBuffer)

        if bytesPerRow == packedRowBytes {
            return Data(bytes: baseAddress, count: totalBytes)
        }

        if packedFrameBuffer.count != totalBytes {
            packedFrameBuffer = [UInt8](repeating: 0, count: totalBytes)
        }
        packedFrameBuffer.withUnsafeMutableBytes { dstRaw in
            guard let dstBase = dstRaw.baseAddress else { return }
            for row in 0..<height {
                let srcRow = baseAddress.advanced(by: row * bytesPerRow)
                let dstRow = dstBase.advanced(by: row * packedRowBytes)
                memcpy(dstRow, srcRow, packedRowBytes)
            }
        }
        return Data(packedFrameBuffer)
    }

    private static func escapeTeeDestinationURL(_ url: String) -> String {
        url
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "|", with: "\\|")
    }
}
