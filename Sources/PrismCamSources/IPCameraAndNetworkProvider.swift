import Foundation
import CoreGraphics
import CoreImage
import Darwin
import PrismCamCore

public final class IPCameraAndNetworkProvider: NSObject, VideoFrameProvider, URLSessionDataDelegate {
    public let sourceID: UUID

    private static let ffmpegFrameWidth: Int = 1280
    private static let ffmpegFrameHeight: Int = 720
    private static let ffmpegBytesPerPixel: Int = 4
    private static let ffmpegFrameByteCount: Int = ffmpegFrameWidth * ffmpegFrameHeight * ffmpegBytesPerPixel
    private static let maxMJPEGBufferBytes: Int = 8 * 1024 * 1024

    private static let jpegSOI = Data([0xFF, 0xD8])
    private static let jpegEOI = Data([0xFF, 0xD9])
    private static let headerTerminator = Data([0x0D, 0x0A, 0x0D, 0x0A])

    private let stateLock = NSLock()
    private let controlQueue = DispatchQueue(label: "com.prismcam.sources.ipcam.control", qos: .userInitiated)
    private let ffmpegReadQueue = DispatchQueue(label: "com.prismcam.sources.ipcam.ffmpeg.read", qos: .userInitiated)
    private let ffmpegStderrQueue = DispatchQueue(label: "com.prismcam.sources.ipcam.ffmpeg.stderr", qos: .utility)

    private var _config: VideoSourceConfig
    private var _isRunning: Bool = false
    private var _statusText: String = "Idle"
    private var _latestImage: CIImage?
    private var _desiredRunning: Bool = false
    private var _generation: UInt64 = 0

    // MJPEG state (mutated on delegateQueue / controlQueue)
    private var urlSession: URLSession?
    private var dataTask: URLSessionDataTask?
    private var mjpegBuffer = Data()
    private var mjpegBoundary: Data?
    private var mjpegFallbackTriggered: Bool = false
    private var activeRawURLString: String = ""
    private var frameCounter: UInt64 = 0

    // FFmpeg state
    private var ffmpegProcess: Process?
    private var ffmpegStdoutPipe: Pipe?
    private var ffmpegStderrPipe: Pipe?
    private var lastFFmpegError: String = ""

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

    public init(config: VideoSourceConfig) {
        self.sourceID = config.id
        self._config = config
        super.init()
    }

    deinit {
        urlSession?.invalidateAndCancel()
        if let proc = ffmpegProcess, proc.isRunning {
            proc.terminate()
        }
    }

    // MARK: - VideoFrameProvider

    public func start() {
        controlQueue.async { [weak self] in
            guard let self else { return }
            self.startOnControlQueue()
        }
    }

    public func stop() {
        controlQueue.async { [weak self] in
            guard let self else { return }
            self.stopOnControlQueue(status: "Stopped", clearFrame: true)
        }
    }

    public func updateConfig(_ newConfig: VideoSourceConfig) {
        controlQueue.async { [weak self] in
            guard let self else { return }
            self.stateLock.lock()
            let old = self._config
            let shouldRun = self._desiredRunning
            self._config = newConfig
            self.stateLock.unlock()

            let changed =
                old.streamURL != newConfig.streamURL ||
                old.streamUsername != newConfig.streamUsername ||
                old.streamPassword != newConfig.streamPassword ||
                old.kind != newConfig.kind

            if changed && shouldRun {
                self.startOnControlQueue()
            }
        }
    }

    public func latestImage() -> CIImage? {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _latestImage
    }

    // MARK: - Connection Orchestration

    public static let allowedStreamSchemes: Set<String> = [
        "rtsp", "rtsps", "http", "https", "rtmp", "rtmps", "srt"
    ]

    public static func isAllowedStreamURL(_ rawURL: String) -> Bool {
        let trimmed = rawURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let parsed = URL(string: trimmed),
              let scheme = parsed.scheme?.lowercased(),
              allowedStreamSchemes.contains(scheme),
              let host = parsed.host,
              !host.isEmpty else {
            return false
        }
        return true
    }

    private func startOnControlQueue() {
        teardownActivePipelinesOnControlQueue()

        stateLock.lock()
        _desiredRunning = true
        _generation &+= 1
        let generation = _generation
        let cfg = _config
        stateLock.unlock()

        let rawURL = (cfg.streamURL ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !rawURL.isEmpty, let parsedURL = URL(string: rawURL), let scheme = parsedURL.scheme?.lowercased() else {
            setState(running: false, status: "Enter a valid RTSP / MJPEG / LAN stream URL", generation: generation)
            return
        }
        guard Self.allowedStreamSchemes.contains(scheme), let host = parsedURL.host, !host.isEmpty else {
            setState(running: false, status: "Blocked unsupported stream scheme '\(scheme)' (use rtsp/http/https/rtmp/srt)", generation: generation)
            return
        }

        activeRawURLString = rawURL
        frameCounter = 0

        if Self.shouldAttemptNativeMJPEG(url: parsedURL, scheme: scheme) {
            startMJPEGOnControlQueue(url: parsedURL, config: cfg, generation: generation)
        } else {
            startFFmpegOnControlQueue(rawURL: rawURL, scheme: scheme, config: cfg, generation: generation)
        }
    }

    private func stopOnControlQueue(status: String, clearFrame: Bool) {
        stateLock.lock()
        _desiredRunning = false
        _generation &+= 1
        _isRunning = false
        _statusText = status
        if clearFrame {
            _latestImage = nil
        }
        stateLock.unlock()

        teardownActivePipelinesOnControlQueue()
    }

    private func teardownActivePipelinesOnControlQueue() {
        dataTask?.cancel()
        dataTask = nil
        urlSession?.invalidateAndCancel()
        urlSession = nil
        mjpegBuffer.removeAll(keepingCapacity: false)
        mjpegBoundary = nil
        mjpegFallbackTriggered = false

        terminateFFmpegProcessOnControlQueue()
    }

    private static func shouldAttemptNativeMJPEG(url: URL, scheme: String) -> Bool {
        guard scheme == "http" || scheme == "https" else { return false }
        let lower = url.absoluteString.lowercased()
        let ext = url.pathExtension.lowercased()

        // Definite non-MJPEG HTTP streams go straight to ffmpeg
        let ffmpegExts: Set<String> = ["m3u8", "ts", "mp4", "mkv", "flv", "webm", "mov"]
        if ffmpegExts.contains(ext) || lower.contains(".m3u8") {
            return false
        }

        // Definite MJPEG indicators or general HTTP stream probe (will fall back to ffmpeg if Content-Type isn't MJPEG)
        if lower.contains(".mjpg") || lower.contains("mjpeg") || lower.contains("live.mjpg") || lower.contains("mjpg") {
            return true
        }
        return true
    }

    // MARK: - Native HTTP MJPEG Pipeline

    private func startMJPEGOnControlQueue(url: URL, config: VideoSourceConfig, generation: UInt64) {
        setState(running: true, status: "Connecting MJPEG stream...", generation: generation)

        mjpegBuffer.removeAll(keepingCapacity: true)
        mjpegBoundary = nil
        mjpegFallbackTriggered = false

        let sessionConfig = URLSessionConfiguration.ephemeral
        sessionConfig.timeoutIntervalForRequest = 15
        sessionConfig.timeoutIntervalForResource = 0
        sessionConfig.requestCachePolicy = .reloadIgnoringLocalCacheData

        let delegateQueue = OperationQueue()
        delegateQueue.maxConcurrentOperationCount = 1
        delegateQueue.name = "com.prismcam.sources.ipcam.mjpeg"

        let session = URLSession(configuration: sessionConfig, delegate: self, delegateQueue: delegateQueue)
        var request = URLRequest(url: url)
        request.setValue("multipart/x-mixed-replace, image/jpeg, */*", forHTTPHeaderField: "Accept")

        if let user = config.streamUsername, !user.isEmpty {
            let pass = config.streamPassword ?? ""
            let token = Data("\(user):\(pass)".utf8).base64EncodedString()
            request.setValue("Basic \(token)", forHTTPHeaderField: "Authorization")
        }

        let task = session.dataTask(with: request)
        self.urlSession = session
        self.dataTask = task
        task.resume()
    }

    public func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        guard let http = response as? HTTPURLResponse else {
            completionHandler(.allow)
            return
        }

        if http.statusCode >= 400 {
            setStatus("HTTP \(http.statusCode) from stream")
            completionHandler(.cancel)
            return
        }

        let contentType = (http.value(forHTTPHeaderField: "Content-Type") ?? "").lowercased()
        if contentType.contains("multipart/x-mixed-replace") {
            if let boundary = Self.extractBoundary(from: http.value(forHTTPHeaderField: "Content-Type") ?? "") {
                mjpegBoundary = Data("--\(boundary)".utf8)
            }
            setStatus("MJPEG Live")
            completionHandler(.allow)
            return
        }

        if contentType.contains("image/jpeg") || contentType.contains("image/jpg") {
            mjpegBoundary = nil
            setStatus("JPEG Live")
            completionHandler(.allow)
            return
        }

        // Not an MJPEG / JPEG response — fall back cleanly to ffmpeg
        let lowerURL = activeRawURLString.lowercased()
        let explicitlyMJPEG = lowerURL.contains(".mjpg") || lowerURL.contains("mjpeg") || lowerURL.contains("live.mjpg")
        if !explicitlyMJPEG {
            mjpegFallbackTriggered = true
            completionHandler(.cancel)
            controlQueue.async { [weak self] in
                guard let self else { return }
                self.stateLock.lock()
                let gen = self._generation
                let desired = self._desiredRunning
                let cfg = self._config
                self.stateLock.unlock()
                guard desired else { return }
                self.dataTask?.cancel()
                self.dataTask = nil
                self.urlSession?.invalidateAndCancel()
                self.urlSession = nil
                let raw = (cfg.streamURL ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                let scheme = URL(string: raw)?.scheme?.lowercased() ?? "http"
                self.startFFmpegOnControlQueue(rawURL: raw, scheme: scheme, config: cfg, generation: gen)
            }
            return
        }

        setStatus("MJPEG Live")
        completionHandler(.allow)
    }

    public func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard !data.isEmpty else { return }
        mjpegBuffer.append(data)

        if mjpegBuffer.count > Self.maxMJPEGBufferBytes {
            if let lastSOI = mjpegBuffer.range(of: Self.jpegSOI, options: .backwards) {
                mjpegBuffer.removeSubrange(mjpegBuffer.startIndex..<lastSOI.lowerBound)
            } else {
                mjpegBuffer.removeAll(keepingCapacity: true)
            }
        }

        extractMJPEGFramesFromBuffer()
    }

    public func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        let method = challenge.protectionSpace.authenticationMethod
        if method == NSURLAuthenticationMethodHTTPBasic || method == NSURLAuthenticationMethodHTTPDigest {
            let cfg = config
            if let user = cfg.streamUsername, !user.isEmpty, challenge.previousFailureCount == 0 {
                let cred = URLCredential(user: user, password: cfg.streamPassword ?? "", persistence: .forSession)
                completionHandler(.useCredential, cred)
                return
            }
        }
        completionHandler(.performDefaultHandling, nil)
    }

    public func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if mjpegFallbackTriggered {
            return
        }

        let currentGen: UInt64
        let shouldReconnect: Bool
        stateLock.lock()
        currentGen = _generation
        shouldReconnect = _desiredRunning
        stateLock.unlock()

        guard shouldReconnect else { return }

        let desc = error?.localizedDescription ?? "Stream ended"
        setStatus("MJPEG disconnected (\(desc)) — reconnecting...")

        controlQueue.asyncAfter(deadline: .now() + 2.0) { [weak self] in
            guard let self else { return }
            self.stateLock.lock()
            let stillSame = self._desiredRunning && self._generation == currentGen
            self.stateLock.unlock()
            if stillSame {
                self.startOnControlQueue()
            }
        }
    }

    private func extractMJPEGFramesFromBuffer() {
        if let boundary = mjpegBoundary, !boundary.isEmpty {
            while true {
                guard let firstRange = mjpegBuffer.range(of: boundary) else { break }
                let searchStart = firstRange.upperBound
                guard searchStart < mjpegBuffer.endIndex,
                      let secondRange = mjpegBuffer.range(of: boundary, options: [], in: searchStart..<mjpegBuffer.endIndex) else {
                    // Trim garbage before first boundary so buffer stays compact
                    if firstRange.lowerBound > mjpegBuffer.startIndex {
                        mjpegBuffer.removeSubrange(mjpegBuffer.startIndex..<firstRange.lowerBound)
                    }
                    break
                }

                let partSlice = mjpegBuffer[searchStart..<secondRange.lowerBound]
                let bodyRange: Range<Data.Index>
                if let hdrEnd = partSlice.range(of: Self.headerTerminator) {
                    bodyRange = hdrEnd.upperBound..<secondRange.lowerBound
                } else {
                    bodyRange = searchStart..<secondRange.lowerBound
                }

                if let soi = mjpegBuffer.range(of: Self.jpegSOI, options: [], in: bodyRange),
                   let eoi = mjpegBuffer.range(of: Self.jpegEOI, options: .backwards, in: soi.lowerBound..<bodyRange.upperBound) {
                    let jpegData = mjpegBuffer.subdata(in: soi.lowerBound..<eoi.upperBound)
                    decodeAndPublishJPEG(jpegData)
                }

                mjpegBuffer.removeSubrange(mjpegBuffer.startIndex..<secondRange.lowerBound)
            }
            return
        }

        // Boundary-less / raw JPEG stream fallback: scan SOI..EOI
        while true {
            guard let soi = mjpegBuffer.range(of: Self.jpegSOI) else {
                if mjpegBuffer.count > 1024 {
                    mjpegBuffer.removeAll(keepingCapacity: true)
                }
                break
            }
            if soi.lowerBound > mjpegBuffer.startIndex {
                mjpegBuffer.removeSubrange(mjpegBuffer.startIndex..<soi.lowerBound)
            }
            guard mjpegBuffer.count > 4 else { break }
            let searchStart = mjpegBuffer.index(mjpegBuffer.startIndex, offsetBy: 2)
            guard let eoi = mjpegBuffer.range(of: Self.jpegEOI, options: [], in: searchStart..<mjpegBuffer.endIndex) else {
                break
            }

            let jpegData = mjpegBuffer.subdata(in: mjpegBuffer.startIndex..<eoi.upperBound)
            mjpegBuffer.removeSubrange(mjpegBuffer.startIndex..<eoi.upperBound)
            decodeAndPublishJPEG(jpegData)
        }
    }

    private func decodeAndPublishJPEG(_ data: Data) {
        guard let image = CIImage(data: data, options: [.applyOrientationProperty: true]) else { return }
        frameCounter &+= 1
        stateLock.lock()
        _latestImage = image
        _isRunning = true
        if frameCounter == 1 || frameCounter % 30 == 0 {
            _statusText = "MJPEG Live · \(Int(image.extent.width))×\(Int(image.extent.height))"
        }
        stateLock.unlock()
    }

    private static func extractBoundary(from contentType: String) -> String? {
        let parts = contentType.components(separatedBy: ";")
        for part in parts {
            let trimmed = part.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.lowercased().hasPrefix("boundary=") {
                var val = String(trimmed.dropFirst("boundary=".count))
                    .trimmingCharacters(in: CharacterSet(charactersIn: "\"' "))
                while val.hasPrefix("--") {
                    val.removeFirst(2)
                }
                return val.isEmpty ? nil : val
            }
        }
        return nil
    }

    // MARK: - FFmpeg Pipeline (RTSP / RTMP / HLS / H.264 / H.265 / Fallback)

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
        // Reject binaries sitting inside any world- or group-writable parent directory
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

    private static func locateFFmpegExecutable() -> URL? {
        let candidates = [
            "/opt/homebrew/bin/ffmpeg",
            "/usr/local/bin/ffmpeg",
            "/usr/bin/ffmpeg"
        ]
        for path in candidates {
            if isSafeExecutableBinary(at: path) {
                return URL(fileURLWithPath: path)
            }
        }
        return nil
    }

    public static func injectCredentials(into rawURL: String, username: String?, password: String?) -> String {
        guard let username, !username.isEmpty else { return rawURL }
        guard var components = URLComponents(string: rawURL) else { return rawURL }
        if components.user == nil || components.user?.isEmpty == true {
            components.user = username
            if let password, !password.isEmpty {
                components.password = password
            }
        }
        return components.string ?? rawURL
    }

    private func startFFmpegOnControlQueue(
        rawURL: String,
        scheme: String,
        config: VideoSourceConfig,
        generation: UInt64
    ) {
        guard let ffmpegURL = Self.locateFFmpegExecutable() else {
            setState(
                running: false,
                status: "ffmpeg not found at /opt/homebrew/bin/ffmpeg",
                generation: generation
            )
            return
        }

        let effectiveURL = Self.injectCredentials(
            into: rawURL,
            username: config.streamUsername,
            password: config.streamPassword
        )

        var args: [String] = [
            "-hide_banner",
            "-loglevel", "error",
            "-nostdin"
        ]

        if scheme == "rtsp" || scheme == "rtsps" {
            args += ["-rtsp_transport", "tcp"]
        }

        args += [
            "-i", effectiveURL,
            "-an", "-sn", "-dn",
            "-f", "rawvideo",
            "-pix_fmt", "bgra",
            "-vf", "scale=\(Self.ffmpegFrameWidth):\(Self.ffmpegFrameHeight)",
            "pipe:1"
        ]

        let process = Process()
        process.executableURL = ffmpegURL
        process.arguments = args

        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe

        lastFFmpegError = ""

        do {
            try process.run()
        } catch {
            setState(
                running: false,
                status: "Failed to launch ffmpeg: \(error.localizedDescription)",
                generation: generation
            )
            return
        }

        self.ffmpegProcess = process
        self.ffmpegStdoutPipe = stdoutPipe
        self.ffmpegStderrPipe = stderrPipe

        setState(running: true, status: "Connecting \(scheme.uppercased()) stream via ffmpeg...", generation: generation)

        // Drain stderr so ffmpeg never blocks and capture diagnostics
        let stderrHandle = stderrPipe.fileHandleForReading
        ffmpegStderrQueue.async { [weak self] in
            var collected = ""
            while true {
                let chunk = stderrHandle.availableData
                if chunk.isEmpty { break }
                if let text = String(data: chunk, encoding: .utf8) {
                    collected += text
                    let lines = collected
                        .split(whereSeparator: \.isNewline)
                        .map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }
                        .filter { !$0.isEmpty }
                    if let lastLine = lines.last {
                        let safeLine = StudioProject.redactCredentialsInLogLine(lastLine)
                        self?.controlQueue.async {
                            self?.lastFFmpegError = safeLine
                        }
                    }
                    if collected.count > 4096 {
                        collected = String(collected.suffix(1024))
                    }
                }
            }
        }

        // Read continuous raw 1280x720 BGRA frames from stdout (retain stdoutPipe for the duration of the loop)
        ffmpegReadQueue.async { [weak self] in
            self?.readFFmpegFramesLoop(stdoutPipe: stdoutPipe, process: process, generation: generation)
        }
    }

    private func readFFmpegFramesLoop(stdoutPipe: Pipe, process: Process, generation: UInt64) {
        let readHandle = stdoutPipe.fileHandleForReading
        let fileDescriptor = readHandle.fileDescriptor
        defer {
            try? readHandle.close()
        }
        let frameSize = Self.ffmpegFrameByteCount
        let width = Self.ffmpegFrameWidth
        let height = Self.ffmpegFrameHeight
        let bytesPerRow = width * Self.ffmpegBytesPerPixel
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo(rawValue: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.noneSkipFirst.rawValue)

        var framesDecoded: UInt64 = 0

        while isGenerationCurrent(generation) {
            var frameData = Data(count: frameSize)
            var bytesReadTotal = 0
            var eofOrError = false

            frameData.withUnsafeMutableBytes { rawBuffer in
                guard let basePtr = rawBuffer.baseAddress else {
                    eofOrError = true
                    return
                }
                while bytesReadTotal < frameSize && isGenerationCurrent(generation) {
                    let result = Darwin.read(
                        fileDescriptor,
                        basePtr.advanced(by: bytesReadTotal),
                        frameSize - bytesReadTotal
                    )
                    if result > 0 {
                        bytesReadTotal += result
                    } else if result == 0 {
                        eofOrError = true
                        break
                    } else {
                        if errno == EINTR {
                            continue
                        }
                        eofOrError = true
                        break
                    }
                }
            }

            if eofOrError || bytesReadTotal < frameSize || !isGenerationCurrent(generation) {
                break
            }

            if let provider = CGDataProvider(data: frameData as CFData),
               let cgImage = CGImage(
                   width: width,
                   height: height,
                   bitsPerComponent: 8,
                   bitsPerPixel: 32,
                   bytesPerRow: bytesPerRow,
                   space: colorSpace,
                   bitmapInfo: bitmapInfo,
                   provider: provider,
                   decode: nil,
                   shouldInterpolate: false,
                   intent: .defaultIntent
               ) {
                let ciImage = CIImage(cgImage: cgImage)
                framesDecoded &+= 1
                stateLock.lock()
                if _generation == generation {
                    _latestImage = ciImage
                    _isRunning = true
                    if framesDecoded == 1 || framesDecoded % 60 == 0 {
                        _statusText = "Stream Live · \(width)×\(height) (ffmpeg)"
                    }
                }
                stateLock.unlock()
            }
        }

        // Process ended or stopped
        controlQueue.async { [weak self] in
            guard let self else { return }
            if process.isRunning {
                process.terminate()
            }
            guard self.isGenerationCurrent(generation) else { return }

            let errDetail = self.lastFFmpegError.isEmpty ? "Stream closed" : self.lastFFmpegError
            self.setState(running: false, status: "Stream error: \(errDetail)", generation: generation)

            // Reconnect cleanly after 3 seconds if still desired
            self.controlQueue.asyncAfter(deadline: .now() + 3.0) { [weak self] in
                guard let self, self.isGenerationCurrent(generation) else { return }
                self.startOnControlQueue()
            }
        }
    }

    private func terminateFFmpegProcessOnControlQueue() {
        let proc = ffmpegProcess
        ffmpegProcess = nil
        ffmpegStdoutPipe = nil
        ffmpegStderrPipe = nil

        if let proc {
            let pid = proc.processIdentifier
            if proc.isRunning {
                proc.terminate()
                controlQueue.asyncAfter(deadline: .now() + 0.35) {
                    if proc.isRunning && pid > 0 {
                        Darwin.kill(pid, SIGKILL)
                    }
                }
            }
        }
    }

    // MARK: - Helpers

    private func isGenerationCurrent(_ generation: UInt64) -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _desiredRunning && _generation == generation
    }

    private func setState(running: Bool, status: String, generation: UInt64) {
        stateLock.lock()
        if _generation == generation {
            _isRunning = running
            _statusText = status
        }
        stateLock.unlock()
    }

    private func setStatus(_ status: String) {
        stateLock.lock()
        _statusText = status
        stateLock.unlock()
    }
}
