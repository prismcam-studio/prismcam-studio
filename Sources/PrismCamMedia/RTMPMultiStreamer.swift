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

/// Bounded, real-time-safe stereo 48 kHz Float32 interleaved PCM ring buffer used to feed
/// FFmpeg's named audio FIFO at a constant 20 ms cadence without ever stalling or overflowing.
private final class InterleavedStereoPCMRingBuffer: @unchecked Sendable {
    private struct Storage {
        var samples: [Float] // interleaved [L0, R0, L1, R1, ...]
        var readFrame: Int = 0
        var writeFrame: Int = 0
        var availableFrames: Int = 0
    }

    private let capacityFrames: Int
    private let state: OSAllocatedUnfairLock<Storage>

    init(capacityFrames: Int = 48_000) {
        let cap = max(4096, capacityFrames)
        self.capacityFrames = cap
        self.state = OSAllocatedUnfairLock(initialState: Storage(samples: [Float](repeating: 0, count: cap * 2)))
    }

    func clear() {
        state.withLock { s in
            s.readFrame = 0
            s.writeFrame = 0
            s.availableFrames = 0
        }
    }

    func writePlanar(left: UnsafePointer<Float>, right: UnsafePointer<Float>, frameCount: Int) {
        guard frameCount > 0 else { return }
        let cap = capacityFrames
        state.withLockUnchecked { s in
            let framesToWrite = min(frameCount, cap)
            let sourceOffset = frameCount - framesToWrite

            if s.availableFrames + framesToWrite > cap {
                let overflow = (s.availableFrames + framesToWrite) - cap
                s.readFrame = (s.readFrame + overflow) % cap
                s.availableFrames -= overflow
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
        }
    }

    func writeInterleaved(samples: UnsafePointer<Float>, frameCount: Int) {
        guard frameCount > 0 else { return }
        let cap = capacityFrames
        state.withLockUnchecked { s in
            let framesToWrite = min(frameCount, cap)
            let sourceOffsetFrames = frameCount - framesToWrite

            if s.availableFrames + framesToWrite > cap {
                let overflow = (s.availableFrames + framesToWrite) - cap
                s.readFrame = (s.readFrame + overflow) % cap
                s.availableFrames -= overflow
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
        }
    }

    /// Reads exactly `frameCount` stereo frames (`frameCount * 2` Float32 samples) into `destination`,
    /// padding any shortfall with zero silence so FFmpeg always receives steady real-time PCM.
    @discardableResult
    func readInterleaved(into destination: UnsafeMutablePointer<Float>, frameCount: Int) -> Int {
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
            return count
        }

        if toRead < frameCount {
            let silentFloats = (frameCount - toRead) * 2
            memset(destination.advanced(by: toRead * 2), 0, silentFloats * MemoryLayout<Float>.size)
        }

        return toRead
    }
}

// MARK: - Per-Stream Named Audio FIFO Session

/// Owns the lifecycle of a single streaming session's temporary POSIX named FIFO (`/tmp/prismcam_rtmp_audio_<uuid>.fifo`)
/// and its 20 ms `DispatchSourceTimer` PCM pump, ensuring safe non-blocking open, frame-aligned writes,
/// and deterministic fd close + `unlink` cleanup even across rapid restart or `deinit`.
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

        // Open FIFO non-blocking once FFmpeg has opened the read side (avoids deadlock!)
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
                    // FFmpeg has not opened the read end yet; retry on next 20 ms tick
                    return
                }
                teardownOnAudioQueue()
                return
            }
        }

        // Flush any frame-alignment remainder from a prior EAGAIN partial write first
        if !pendingBytes.isEmpty {
            let writeOK = writeAllOrQueueTail(pendingBytes)
            if !writeOK {
                return
            }
            if !pendingBytes.isEmpty {
                // Still backpressured; wait until next tick without growing backlog
                return
            }
        }

        // Pull 960 stereo frames (7680 bytes) from the ring buffer, zero-padded with silence when empty
        chunkFloats.withUnsafeMutableBufferPointer { buf in
            guard let base = buf.baseAddress else { return }
            _ = ringBuffer.readInterleaved(into: base, frameCount: Self.chunkStereoFrames)
        }

        let writeOK = chunkFloats.withUnsafeBytes { rawBuf -> Bool in
            guard let base = rawBuf.baseAddress else { return true }
            return writeRawChunk(base: base, byteCount: Self.chunkByteCount)
        }
        if !writeOK {
            return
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
                if totalWritten > 0 {
                    // Preserve exact unwritten tail to keep 8-byte f32le stereo frame alignment intact
                    let remainingCount = byteCount - totalWritten
                    let tailPtr = base.advanced(by: totalWritten).assumingMemoryBound(to: UInt8.self)
                    pendingBytes = Array(UnsafeBufferPointer(start: tailPtr, count: remainingCount))
                }
                return true
            } else {
                // EPIPE or closed reader: stop pumping cleanly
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

// MARK: - RTMP Multi-Destination Streamer

/// Hardware-accelerated Apple Silicon (`h264_videotoolbox`) simultaneous multi-destination RTMP/RTMPS streamer.
/// Uses FFmpeg's native `-f flv` output for single destinations and `-f tee` muxer (with `onfail=ignore`)
/// for simultaneous streaming to unlimited destinations (YouTube, Twitch, Facebook, Kick, LinkedIn, Custom).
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

    /// Whether an FFmpeg streaming process is currently active.
    public var isStreaming: Bool {
        stateLock.withLock { _isStreaming }
    }

    /// Number of currently live RTMP destinations.
    public var activeStreamCount: Int {
        stateLock.withLock {
            destinationStatuses.values.filter(\.isLive).count
        }
    }

    /// Number of video frames dropped due to pipe backpressure since stream start.
    public var droppedFrameCount: Int64 {
        stateLock.withLock { _droppedFrameCount }
    }

    /// Whether live mixed stereo 48 kHz PCM audio is actively streaming into FFmpeg via the named FIFO.
    public var isLiveAudioActive: Bool {
        stateLock.withLock { _isLiveAudioActive }
    }

    // MARK: - Private State

    /// Maximum number of automatic reconnect attempts after an unexpected FFmpeg disconnect.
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
    private let writerQueue = DispatchQueue(label: "com.prismcam.rtmp.writer", qos: .userInitiated)
    private let audioQueue = DispatchQueue(label: "com.prismcam.rtmp.audio", qos: .userInitiated)
    private let statsQueue = DispatchQueue(label: "com.prismcam.rtmp.stats", qos: .utility)
    private let reconnectQueue = DispatchQueue(label: "com.prismcam.rtmp.reconnect", qos: .utility)

    private var _isStreaming: Bool = false
    private var _isStopping: Bool = false
    private var _isWritingFrame: Bool = false
    private var _isLiveAudioActive: Bool = false
    private var _droppedFrameCount: Int64 = 0
    private var userRequestedStop: Bool = false
    private var reconnectAttemptCount: Int = 0
    private var reconnectWorkItem: DispatchWorkItem?
    private var healthResetWorkItem: DispatchWorkItem?
    private var lastStreamDestinations: [RTMPDestination] = []
    private var lastStreamResolution: OutputResolution?
    private var lastStreamFPS: Int = 30
    private var streamStartDate: Date?
    private var targetWidth: Int = 0
    private var targetHeight: Int = 0
    private var activeDestinations: [RTMPDestination] = []
    private var destinationStatuses: [UUID: StreamDestinationStatus] = [:]

    private var process: Process?
    private var stdinPipe: Pipe?
    private var stderrPipe: Pipe?
    private var stderrLineBuffer: String = ""
    private var packedFrameBuffer: [UInt8] = []

    private let audioRingBuffer = InterleavedStereoPCMRingBuffer(capacityFrames: 48_000)
    private var audioFIFOSession: RTMPAudioFIFOSession?
    private var compressionSession: VTCompressionSession?
    private var isUsingPreEncodedH264: Bool = false
    private var vtFrameIndex: Int64 = 0
    private var vtFPS: Int = 30
    private var vtFirstFrameHostTime: CFTimeInterval = 0
    private var vtLastFLVTimestampMs: UInt32 = 0
    private var hasSentFLVHeader: Bool = false
    private var cachedAudioConverter: AVAudioConverter?
    private var cachedAudioConverterSourceFormat: AVAudioFormat?

    // MARK: - Lifecycle

    public init(ffmpegExecutablePath: String? = nil) {
        self.ffmpegExecutablePath = ffmpegExecutablePath
    }

    deinit {
        stopStreaming()
    }

    // MARK: - Pure, Unit-Testable FFmpeg Argument Builder

    /// Builds hardware-accelerated Apple Silicon (`h264_videotoolbox`) FFmpeg CLI arguments
    /// for 1 destination (`-f flv`) or 2+ simultaneous destinations (`-f tee` with `onfail=ignore`).
    /// When `audioInputPath` is provided, ingests live interleaved stereo 48 kHz `f32le` PCM from that FIFO;
    /// otherwise falls back to a compliant silent stereo `anullsrc` stream.
    /// When `usePreEncodedH264` is `true`, FFmpeg ingests an Annex-B H.264 bitstream pre-encoded
    /// in-process on Apple Silicon's hardware Media Engine (`VTCompressionSession`) and stream-copies
    /// with `-c:v copy` (330x less pipe bandwidth than raw BGRA).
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

        // Use the highest requested video/audio bitrate among enabled destinations for the shared encode pass.
        let videoBitrateKbps = max(500, enabled.map(\.videoBitrateKbps).max() ?? 6000)
        let audioBitrateKbps = max(64, min(320, enabled.map(\.audioBitrateKbps).max() ?? 160))

        var args: [String] = [
            "-hide_banner",
            "-loglevel", "info",
            "-stats"
        ]

        if usePreEncodedH264 {
            // In-process VideoToolbox AVCC H.264 muxed into lightweight FLV tags with exact ms PTS
            args.append(contentsOf: [
                "-f", "flv",
                "-i", "pipe:0"
            ])
        } else {
            args.append(contentsOf: [
                // Raw BGRA video input piped from PrismCam render engine
                "-f", "rawvideo",
                "-pix_fmt", "bgra",
                "-s", "\(safeWidth)x\(safeHeight)",
                "-r", "\(safeFPS)",
                "-i", "pipe:0"
            ])
        }

        if let audioPath = audioInputPath?.trimmingCharacters(in: .whitespacesAndNewlines),
           !audioPath.isEmpty {
            // Live mixed stereo 48 kHz Float32 PCM audio piped from AudioMixerEngine via named FIFO
            args.append(contentsOf: [
                "-thread_queue_size", "512",
                "-f", "f32le",
                "-ar", "48000",
                "-ac", "2",
                "-i", audioPath
            ])
        } else {
            // Compliant stereo 48 kHz silent audio fallback stream so RTMP platforms never reject video-only FLV
            args.append(contentsOf: [
                "-f", "lavfi",
                "-i", "anullsrc=channel_layout=stereo:sample_rate=48000"
            ])
        }

        if usePreEncodedH264 {
            args.append(contentsOf: [
                "-c:v", "copy",
                // AAC broadcast audio
                "-c:a", "aac",
                "-b:a", "\(audioBitrateKbps)k",
                "-ar", "48000",
                "-ac", "2",
                "-shortest"
            ])
        } else {
            args.append(contentsOf: [
                // Apple Silicon hardware H.264 encoder (VideoToolbox)
                "-c:v", "h264_videotoolbox",
                "-realtime", "true",
                "-allow_sw", "1",
                "-profile:v", "high",
                "-pix_fmt", "yuv420p",
                "-b:v", "\(videoBitrateKbps)k",
                "-maxrate", "\(videoBitrateKbps)k",
                "-bufsize", "\(videoBitrateKbps * 2)k",
                "-g", "\(gopSize)",
                // AAC broadcast audio
                "-c:a", "aac",
                "-b:a", "\(audioBitrateKbps)k",
                "-ar", "48000",
                "-ac", "2",
                // Terminate cleanly once stdin video pipe closes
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

        // Example: "frame=  180 fps= 30 q=-0.0 size= 2560KiB time=00:00:06.00 bitrate=3495.3kbits/s speed=1.00x"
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

        // Detect FFmpeg RTMP/network/encoder error diagnostics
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

    /// Starts streaming simultaneously to all enabled `destinations` at `resolution` and `fps`.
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

        stateLock.withLock {
            self.reconnectWorkItem?.cancel()
            self.reconnectWorkItem = nil
            self.healthResetWorkItem?.cancel()
            self.healthResetWorkItem = nil
            self.userRequestedStop = false
            self.reconnectAttemptCount = 0
            self.lastStreamDestinations = destinations
            self.lastStreamResolution = resolution
            self.lastStreamFPS = fps
        }

        try launchFFmpegSession(
            destinations: destinations,
            resolution: resolution,
            fps: fps,
            ffmpegPath: ffmpegPath
        )
    }

    private func launchFFmpegSession(
        destinations: [RTMPDestination],
        resolution: OutputResolution,
        fps: Int,
        ffmpegPath: String
    ) throws {
        let enabled = destinations.filter(\.enabled)
        guard !enabled.isEmpty else {
            throw RTMPStreamerError.noEnabledDestinations
        }

        // Create temporary named FIFO in per-user private temp directory for live stereo 48 kHz Float32 PCM audio piping
        let candidateFIFOPath = FileManager.default.temporaryDirectory
            .appendingPathComponent("prismcam_rtmp_audio_\(UUID().uuidString).fifo").path
        Darwin.unlink(candidateFIFOPath)
        let fifoCreated = Darwin.mkfifo(candidateFIFOPath, 0o600) == 0
        let activeFIFOPath: String? = fifoCreated ? candidateFIFOPath : nil

        // Prefer zero-copy in-process Apple Silicon VideoToolbox H.264 hardware encoder -> FFmpeg `-c:v copy`
        // (eliminates 250 MB/s - 1 GB/s uncompressed BGRA pipe copies; falls back cleanly to raw pipe if unavailable).
        let videoBitrateKbps = max(500, enabled.map(\.videoBitrateKbps).max() ?? 6000)
        let vtSession = createHardwareH264Session(
            width: resolution.width,
            height: resolution.height,
            fps: max(15, min(60, fps)),
            bitrateKbps: videoBitrateKbps
        )
        let usePreEncoded = (vtSession != nil)

        let arguments = Self.buildFFmpegArguments(
            width: resolution.width,
            height: resolution.height,
            fps: fps,
            destinations: enabled,
            audioInputPath: activeFIFOPath,
            usePreEncodedH264: usePreEncoded
        )
        guard !arguments.isEmpty else {
            if let vt = vtSession { VTCompressionSessionInvalidate(vt) }
            if let path = activeFIFOPath { Darwin.unlink(path) }
            throw RTMPStreamerError.noEnabledDestinations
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

        audioRingBuffer.clear()
        let fifoSession: RTMPAudioFIFOSession? = activeFIFOPath.map { path in
            RTMPAudioFIFOSession(
                fifoPath: path,
                audioQueue: audioQueue,
                ringBuffer: audioRingBuffer,
                onLiveStateChanged: { [weak self] active in
                    self?.stateLock.withLock {
                        self?._isLiveAudioActive = active && (self?._isStreaming ?? false)
                    }
                }
            )
        }

        let startDate = Date()
        var initialStatuses: [UUID: StreamDestinationStatus] = [:]
        for dest in destinations {
            initialStatuses[dest.id] = StreamDestinationStatus(
                destinationID: dest.id,
                isLive: dest.enabled,
                bitrateKbps: 0,
                uptimeSeconds: 0,
                lastError: nil
            )
        }

        stateLock.withLock {
            self.process = proc
            self.stdinPipe = inPipe
            self.stderrPipe = errPipe
            self.stderrLineBuffer = ""
            self.targetWidth = resolution.width
            self.targetHeight = resolution.height
            self.activeDestinations = enabled
            self.destinationStatuses = initialStatuses
            self.streamStartDate = startDate
            self._droppedFrameCount = 0
            self._isWritingFrame = false
            self._isStopping = false
            self._isLiveAudioActive = false
            self.audioFIFOSession = fifoSession
            self.compressionSession = vtSession
            self.isUsingPreEncodedH264 = usePreEncoded
            self.vtFrameIndex = 0
            self.vtFPS = max(15, min(60, fps))
            self.vtFirstFrameHostTime = 0
            self.vtLastFLVTimestampMs = 0
            self.hasSentFLVHeader = false
            self._isStreaming = true
        }

        // Parse FFmpeg stderr asynchronously for bitrate, uptime, and error reporting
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

        // Discard stdout cleanly so it never fills OS pipe buffer
        outPipe.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            if data.isEmpty {
                handle.readabilityHandler = nil
            }
        }

        proc.terminationHandler = { [weak self] terminatedProcess in
            guard let self else { return }
            errPipe.fileHandleForReading.readabilityHandler = nil
            outPipe.fileHandleForReading.readabilityHandler = nil

            let exitCode = terminatedProcess.terminationStatus
            var workItemToSchedule: (item: DispatchWorkItem, delay: TimeInterval)?
            var vtToInvalidate: VTCompressionSession?
            let sessionToClose: RTMPAudioFIFOSession? = self.stateLock.withLock {
                // Only mutate state if this termination corresponds to the currently tracked process
                guard self.process === terminatedProcess || self.process == nil else {
                    return nil
                }
                let wasUserStop = self._isStopping || self.userRequestedStop
                self._isStopping = false
                self._isWritingFrame = false
                self._isLiveAudioActive = false
                self.process = nil
                self.stdinPipe = nil
                self.stderrPipe = nil
                let session = self.audioFIFOSession
                self.audioFIFOSession = nil
                vtToInvalidate = self.compressionSession
                self.compressionSession = nil
                self.isUsingPreEncodedH264 = false
                self.healthResetWorkItem?.cancel()
                self.healthResetWorkItem = nil

                let canReconnect = !wasUserStop
                    && exitCode != 0
                    && self.reconnectAttemptCount < Self.maxReconnectAttempts
                    && !self.lastStreamDestinations.isEmpty

                if canReconnect {
                    self.reconnectAttemptCount += 1
                    let attempt = self.reconnectAttemptCount
                    let delay = Self.reconnectBackoffSeconds(attempt: attempt)
                    self._isStreaming = true

                    for id in self.destinationStatuses.keys {
                        self.destinationStatuses[id]?.isLive = false
                        self.destinationStatuses[id]?.lastError =
                            "Connection lost — reconnecting (\(attempt)/\(Self.maxReconnectAttempts)) in \(Int(delay))s..."
                    }

                    self.reconnectWorkItem?.cancel()
                    let workItem = DispatchWorkItem { [weak self] in
                        self?.attemptReconnect()
                    }
                    self.reconnectWorkItem = workItem
                    workItemToSchedule = (workItem, delay)
                } else {
                    self._isStreaming = false
                    for id in self.destinationStatuses.keys {
                        self.destinationStatuses[id]?.isLive = false
                        if !wasUserStop && exitCode != 0 {
                            if self.reconnectAttemptCount >= Self.maxReconnectAttempts {
                                self.destinationStatuses[id]?.lastError =
                                    "FFmpeg stream exited with status \(exitCode) (reconnect limit reached)"
                            } else if self.destinationStatuses[id]?.lastError == nil {
                                self.destinationStatuses[id]?.lastError = "FFmpeg stream exited with status \(exitCode)"
                            }
                        }
                    }
                }
                return session
            }
            if let vt = vtToInvalidate {
                VTCompressionSessionInvalidate(vt)
            }
            sessionToClose?.stopAndCleanup()
            if let scheduled = workItemToSchedule {
                self.reconnectQueue.asyncAfter(deadline: .now() + scheduled.delay, execute: scheduled.item)
            }
        }

        do {
            try proc.run()
        } catch {
            errPipe.fileHandleForReading.readabilityHandler = nil
            outPipe.fileHandleForReading.readabilityHandler = nil
            let sessionToClose: RTMPAudioFIFOSession? = stateLock.withLock {
                self._isStreaming = false
                self._isLiveAudioActive = false
                self.process = nil
                self.stdinPipe = nil
                self.stderrPipe = nil
                let session = self.audioFIFOSession
                self.audioFIFOSession = nil
                for id in self.destinationStatuses.keys {
                    self.destinationStatuses[id]?.isLive = false
                    self.destinationStatuses[id]?.lastError = error.localizedDescription
                }
                return session
            }
            sessionToClose?.stopAndCleanup()
            throw RTMPStreamerError.failedToLaunchFFmpeg(error.localizedDescription)
        }

        // Launch non-blocking FIFO writer & 20 ms PCM pump AFTER FFmpeg starts so open() never deadlocks
        fifoSession?.start(process: proc)
    }

    private func attemptReconnect() {
        let context: (destinations: [RTMPDestination], resolution: OutputResolution, fps: Int)? = stateLock.withLock {
            guard !userRequestedStop,
                  _isStreaming,
                  !lastStreamDestinations.isEmpty,
                  let res = lastStreamResolution else {
                return nil
            }
            reconnectWorkItem = nil
            return (lastStreamDestinations, res, lastStreamFPS)
        }
        guard let ctx = context,
              let ffmpegPath = Self.locateFFmpeg(preferredPath: ffmpegExecutablePath) else {
            stateLock.withLock {
                _isStreaming = false
                for id in destinationStatuses.keys {
                    destinationStatuses[id]?.isLive = false
                    if destinationStatuses[id]?.lastError == nil {
                        destinationStatuses[id]?.lastError = "Unable to reconnect: FFmpeg unavailable."
                    }
                }
            }
            return
        }

        do {
            try launchFFmpegSession(
                destinations: ctx.destinations,
                resolution: ctx.resolution,
                fps: ctx.fps,
                ffmpegPath: ffmpegPath
            )

            // If the reconnected stream stays healthy for >= 30s, reset the attempt counter.
            let resetItem = DispatchWorkItem { [weak self] in
                self?.stateLock.withLock {
                    guard let self, self._isStreaming, !self.userRequestedStop, self.process != nil else { return }
                    self.reconnectAttemptCount = 0
                }
            }
            stateLock.withLock {
                self.healthResetWorkItem?.cancel()
                self.healthResetWorkItem = resetItem
            }
            reconnectQueue.asyncAfter(deadline: .now() + 30.0, execute: resetItem)
        } catch {
            var nextRetry: (item: DispatchWorkItem, delay: TimeInterval)?
            stateLock.withLock {
                guard !userRequestedStop else {
                    _isStreaming = false
                    return
                }
                if reconnectAttemptCount < Self.maxReconnectAttempts {
                    reconnectAttemptCount += 1
                    let attempt = reconnectAttemptCount
                    let delay = Self.reconnectBackoffSeconds(attempt: attempt)
                    for id in destinationStatuses.keys {
                        destinationStatuses[id]?.isLive = false
                        destinationStatuses[id]?.lastError =
                            "Connection lost — reconnecting (\(attempt)/\(Self.maxReconnectAttempts)) in \(Int(delay))s..."
                    }
                    let workItem = DispatchWorkItem { [weak self] in
                        self?.attemptReconnect()
                    }
                    reconnectWorkItem = workItem
                    nextRetry = (workItem, delay)
                } else {
                    _isStreaming = false
                    for id in destinationStatuses.keys {
                        destinationStatuses[id]?.isLive = false
                        destinationStatuses[id]?.lastError = error.localizedDescription
                    }
                }
            }
            if let nextRetry {
                reconnectQueue.asyncAfter(deadline: .now() + nextRetry.delay, execute: nextRetry.item)
            }
        }
    }

    /// Pushes a mixed stereo PCM audio buffer (typically 48 kHz Float32 from `AudioMixerEngine`)
    /// into the thread-safe audio ring buffer feeding FFmpeg's live RTMP audio FIFO.
    public func pushAudioBuffer(_ buffer: AVAudioPCMBuffer) {
        let shouldAccept = stateLock.withLock { _isStreaming && !_isStopping && audioFIFOSession != nil }
        guard shouldAccept, buffer.frameLength > 0 else { return }

        let format = buffer.format
        let frameCount = Int(buffer.frameLength)

        // Fast path: 48 kHz Float32 non-interleaved (matches AudioMixerEngine.processingFormat)
        if format.sampleRate == 48_000 && format.commonFormat == .pcmFormatFloat32 && !format.isInterleaved,
           let channelData = buffer.floatChannelData {
            if format.channelCount >= 2 {
                audioRingBuffer.writePlanar(left: channelData[0], right: channelData[1], frameCount: frameCount)
                return
            } else if format.channelCount == 1 {
                audioRingBuffer.writePlanar(left: channelData[0], right: channelData[0], frameCount: frameCount)
                return
            }
        }

        // Fast path: 48 kHz Float32 interleaved stereo
        if format.sampleRate == 48_000 && format.commonFormat == .pcmFormatFloat32 &&
            format.isInterleaved && format.channelCount == 2 {
            let abl = UnsafeMutableAudioBufferListPointer(buffer.mutableAudioBufferList)
            if let first = abl.first,
               let rawPtr = first.mData?.assumingMemoryBound(to: Float.self) {
                audioRingBuffer.writeInterleaved(samples: rawPtr, frameCount: frameCount)
                return
            }
        }

        // Fallback conversion to 48 kHz stereo Float32 non-interleaved
        if let converted = convertTo48kStereoFloat(buffer),
           let channelData = converted.floatChannelData,
           converted.frameLength > 0 {
            audioRingBuffer.writePlanar(
                left: channelData[0],
                right: channelData[1],
                frameCount: Int(converted.frameLength)
            )
        }
    }

    /// Pushes a BGRA/NV12 `CVPixelBuffer` asynchronously to the stream pipeline.
    /// Uses Apple Silicon's in-process `VTCompressionSession` hardware encoder when active (zero CPU pixel copy,
    /// ~0.75 MB/s Annex-B H.264 pipe), falling back cleanly to packed BGRA if unavailable.
    public func pushVideoFrame(_ pixelBuffer: CVPixelBuffer) {
        let state: (width: Int, height: Int, vt: VTCompressionSession?, frameIdx: Int64, fps: Int)? = stateLock.withLock {
            guard _isStreaming && !_isStopping else { return nil }
            if let vt = compressionSession, isUsingPreEncodedH264 {
                let idx = vtFrameIndex
                vtFrameIndex &+= 1
                return (targetWidth, targetHeight, vt, idx, vtFPS)
            }
            if _isWritingFrame {
                _droppedFrameCount += 1
                return nil
            }
            _isWritingFrame = true
            return (targetWidth, targetHeight, nil, 0, vtFPS)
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
            var flags: VTEncodeInfoFlags = []
            _ = VTCompressionSessionEncodeFrame(
                vt,
                imageBuffer: pixelBuffer,
                presentationTimeStamp: pts,
                duration: dur,
                frameProperties: nil,
                infoFlagsOut: &flags
            ) { [weak self] status, _, sampleBuffer in
                guard status == noErr, let sb = sampleBuffer, let self else { return }
                let tsMs = UInt32(max(0, Int(CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(sb)) * 1000.0)))
                let seqHeader = Self.makeFLVVideoSequenceHeader(from: sb)
                guard let frameTag = Self.makeFLVVideoFrameTag(from: sb, timestampMs: tsMs) else { return }
                self.writerQueue.async { [weak self] in
                    guard let self else { return }
                    let writeContext: (handle: FileHandle, needHeader: Bool)? = self.stateLock.withLock {
                        guard self._isStreaming && !self._isStopping,
                              let handle = self.stdinPipe?.fileHandleForWriting else { return nil }
                        let need = !self.hasSentFLVHeader
                        if need { self.hasSentFLVHeader = true }
                        return (handle, need)
                    }
                    guard let ctx = writeContext else { return }
                    do {
                        if ctx.needHeader {
                            var preamble = Self.makeFLVHeader()
                            if let seq = seqHeader {
                                preamble.append(seq)
                            }
                            try ctx.handle.write(contentsOf: preamble)
                        }
                        try ctx.handle.write(contentsOf: frameTag)
                    } catch {
                        self.stateLock.withLock {
                            if !self._isStopping {
                                for id in self.destinationStatuses.keys where self.destinationStatuses[id]?.isLive == true {
                                    self.destinationStatuses[id]?.lastError = "Pipe write error: \(error.localizedDescription)"
                                }
                            }
                        }
                    }
                }
            }
            return
        }

        writerQueue.async { [weak self] in
            guard let self else { return }
            defer {
                self.stateLock.withLock { self._isWritingFrame = false }
            }

            let pipeHandle: FileHandle? = self.stateLock.withLock {
                guard self._isStreaming && !self._isStopping else { return nil }
                return self.stdinPipe?.fileHandleForWriting
            }
            guard let writeHandle = pipeHandle else { return }

            guard let frameData = self.extractPackedBGRAFrame(
                from: pixelBuffer,
                expectedWidth: target.width,
                expectedHeight: target.height
            ) else {
                return
            }

            do {
                try writeHandle.write(contentsOf: frameData)
            } catch {
                self.stateLock.withLock {
                    if !self._isStopping {
                        for id in self.destinationStatuses.keys where self.destinationStatuses[id]?.isLive == true {
                            self.destinationStatuses[id]?.lastError = "Pipe write error: \(error.localizedDescription)"
                        }
                    }
                }
            }
        }
    }

    /// Gracefully closes the video pipe and live audio FIFO, unlinks the FIFO, and terminates FFmpeg cleanly.
    public func stopStreaming() {
        let snapshot: (proc: Process?, inPipe: Pipe?, errPipe: Pipe?, audioSession: RTMPAudioFIFOSession?, vt: VTCompressionSession?) = stateLock.withLock {
            userRequestedStop = true
            reconnectWorkItem?.cancel()
            reconnectWorkItem = nil
            healthResetWorkItem?.cancel()
            healthResetWorkItem = nil
            reconnectAttemptCount = 0

            guard _isStreaming || process != nil || audioFIFOSession != nil || compressionSession != nil else {
                return (nil, nil, nil, nil, nil)
            }
            _isStopping = true
            _isStreaming = false
            _isLiveAudioActive = false
            for id in destinationStatuses.keys {
                destinationStatuses[id]?.isLive = false
            }
            let session = audioFIFOSession
            audioFIFOSession = nil
            let vt = compressionSession
            compressionSession = nil
            isUsingPreEncodedH264 = false
            return (process, stdinPipe, stderrPipe, session, vt)
        }

        if let vt = snapshot.vt {
            VTCompressionSessionCompleteFrames(vt, untilPresentationTimeStamp: .invalid)
            VTCompressionSessionInvalidate(vt)
        }
        snapshot.audioSession?.stopAndCleanup()
        guard snapshot.proc != nil || snapshot.inPipe != nil else { return }

        snapshot.errPipe?.fileHandleForReading.readabilityHandler = nil

        // Close stdin on writerQueue so any in-flight write completes cleanly before EOF.
        writerQueue.async { [weak self] in
            try? snapshot.inPipe?.fileHandleForWriting.close()

            if let proc = snapshot.proc, proc.isRunning {
                // Allow FFmpeg brief window to flush RTMP trailer on EOF before sending SIGTERM.
                let deadline = Date().addingTimeInterval(0.35)
                while proc.isRunning && Date() < deadline {
                    Thread.sleep(forTimeInterval: 0.02)
                }
                if proc.isRunning {
                    proc.terminate()
                }
            }

            self?.stateLock.withLock {
                if self?.process === snapshot.proc {
                    self?.process = nil
                    self?.stdinPipe = nil
                    self?.stderrPipe = nil
                    self?._isStopping = false
                    self?._isWritingFrame = false
                    self?._isLiveAudioActive = false
                }
            }
        }
    }

    /// Returns a snapshot of per-destination streaming telemetry (live state, bitrate kbps, uptime, last error).
    public func statuses() -> [UUID: StreamDestinationStatus] {
        stateLock.withLock {
            var snapshot = destinationStatuses
            if _isStreaming, let start = streamStartDate {
                let wallUptime = max(0, Date().timeIntervalSince(start))
                for (id, var status) in snapshot where status.isLive {
                    status.uptimeSeconds = max(status.uptimeSeconds, wallUptime)
                    snapshot[id] = status
                }
            }
            return snapshot
        }
    }

    // MARK: - Hardware VideoToolbox H.264 Annex-B Encoder (Zero-Copy IOSurface)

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

    /// Converts a length-prefixed AVCC H.264 `CMSampleBuffer` from `VTCompressionSession`
    /// into an Annex-B (`00 00 00 01`) byte stream (prepending SPS/PPS before keyframes).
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

    /// 13-byte FLV v1 video-only container header + initial PreviousTagSize0 (0).
    public static func makeFLVHeader() -> Data {
        Data([0x46, 0x4C, 0x56, 0x01, 0x01, 0x00, 0x00, 0x00, 0x09, 0x00, 0x00, 0x00, 0x00])
    }

    /// Builds an FLV AVC Sequence Header tag (avcC extradata) from a `VTCompressionSession` H.264 sample.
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
        body.append(contentsOf: [0x17, 0x00, 0x00, 0x00, 0x00]) // keyframe AVC seq header, cts=0
        body.append(avcC)
        return wrapFLVTag(tagType: 0x09, timestampMs: 0, payload: body)
    }

    /// Wraps an AVCC H.264 `CMSampleBuffer` directly into a timestamped FLV video tag (zero Annex-B copy!).
    public static func makeFLVVideoFrameTag(from sampleBuffer: CMSampleBuffer, timestampMs: UInt32) -> Data? {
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
        body.append(contentsOf: [isKeyframe ? 0x17 : 0x27, 0x01, 0x00, 0x00, 0x00]) // AVC NALU, cts=0
        body.append(UnsafeRawPointer(basePtr).assumingMemoryBound(to: UInt8.self), count: totalLength)
        return wrapFLVTag(tagType: 0x09, timestampMs: timestampMs, payload: body)
    }

    private static func wrapFLVTag(tagType: UInt8, timestampMs: UInt32, payload: Data) -> Data {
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
        tag.append(contentsOf: [0x00, 0x00, 0x00]) // StreamID = 0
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
            // Software fallback when VideoToolbox is unavailable and compositor delivers NV12 (420v/420f):
            // convert cleanly via VideoToolbox -> CGImage -> packed BGRA instead of dropping frames.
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

        // Strip CVPixelBuffer row alignment padding into reusable contiguous BGRA buffer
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

    private func consumeStderrChunk(_ chunk: String) {
        // FFmpeg updates live progress using carriage returns (\r) as well as newlines (\n).
        let normalized = chunk.replacingOccurrences(of: "\r", with: "\n")
        stderrLineBuffer.append(normalized)

        var lines = stderrLineBuffer.components(separatedBy: "\n")
        if !stderrLineBuffer.hasSuffix("\n") {
            stderrLineBuffer = lines.popLast() ?? ""
        } else {
            stderrLineBuffer = ""
        }

        for line in lines where !line.isEmpty {
            let parsed = Self.parseFFmpegStatsLine(line)
            if parsed.bitrateKbps == nil && parsed.uptimeSeconds == nil && parsed.errorMessage == nil {
                continue
            }

            stateLock.withLock {
                // Check if error references a specific destination URL
                var matchedSpecificDestination = false
                if let errMsg = parsed.errorMessage {
                    let safeErr = StudioProject.redactCredentialsInLogLine(errMsg)
                    for dest in activeDestinations {
                        if errMsg.contains(dest.serverURL) || errMsg.contains(dest.fullRTMPURL) {
                            destinationStatuses[dest.id]?.lastError = safeErr
                            if activeDestinations.count == 1 {
                                destinationStatuses[dest.id]?.isLive = false
                            }
                            matchedSpecificDestination = true
                        }
                    }
                }

                for dest in activeDestinations {
                    if let kbps = parsed.bitrateKbps {
                        destinationStatuses[dest.id]?.bitrateKbps = kbps
                    }
                    if let uptime = parsed.uptimeSeconds {
                        destinationStatuses[dest.id]?.uptimeSeconds = uptime
                    }
                    if let errMsg = parsed.errorMessage, !matchedSpecificDestination {
                        destinationStatuses[dest.id]?.lastError = StudioProject.redactCredentialsInLogLine(errMsg)
                    }
                }
            }
        }
    }

    private static func escapeTeeDestinationURL(_ url: String) -> String {
        url
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "|", with: "\\|")
    }
}
