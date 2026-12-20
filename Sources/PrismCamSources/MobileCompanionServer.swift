import Foundation
import Network
import Security
import CoreGraphics
import CoreImage
import CoreImage.CIFilterBuiltins
import Darwin
import PrismCamCore

public final class MobileCompanionServer: VideoFrameProvider {
    public let sourceID: UUID

    private let stateLock = NSLock()
    private let networkQueue = DispatchQueue(label: "com.prismcam.sources.mobilecompanion.net", qos: .userInitiated)

    private var _config: VideoSourceConfig
    private var _isRunning: Bool = false
    private var _statusText: String = "Idle"
    private var _latestImage: CIImage?
    private var _boundPort: UInt16
    private var _httpsBoundPort: UInt16?
    private var _pairingToken: String = MobileCompanionServer.generatePairingToken()
    private var _receivedFrames: UInt64 = 0
    private var _frameSequence: UInt64 = 0

    private static let maxActiveConnections = 8

    private var listener: NWListener?
    private var httpsListener: NWListener?
    private var activeConnections: [ObjectIdentifier: ConnectionSession] = [:]

    /// Optional frame-driven wakeup hook invoked whenever the phone delivers a JPEG frame.
    public var onNewFrame: (() -> Void)?

    private static let qrContext = CIContext(options: [.useSoftwareRenderer: false])
    private static let headerDelimiter = Data([0x0D, 0x0A, 0x0D, 0x0A])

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

    public var receivedFrameCount: UInt64 {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _receivedFrames
    }

    /// Per-session random pairing token required on all requests (`?token=` or `X-PrismCam-Token`).
    public var pairingToken: String {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _pairingToken
    }

    @discardableResult
    public func regeneratePairingToken() -> String {
        let next = Self.generatePairingToken()
        stateLock.lock()
        _pairingToken = next
        stateLock.unlock()
        return next
    }

    public static func generatePairingToken(byteCount: Int = 12) -> String {
        var bytes = [UInt8](repeating: 0, count: max(12, byteCount))
        let status = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        if status != errSecSuccess {
            for i in bytes.indices {
                bytes[i] = UInt8.random(in: 0...255)
            }
        }
        return bytes.map { String(format: "%02x", $0) }.joined()
    }

    private static func constantTimeEquals(_ lhs: String, _ rhs: String) -> Bool {
        let a = Array(lhs.utf8)
        let b = Array(rhs.utf8)
        guard a.count == b.count, !a.isEmpty else { return false }
        var diff: UInt8 = 0
        for i in 0..<a.count {
            diff |= a[i] ^ b[i]
        }
        return diff == 0
    }

    public var companionURL: String {
        stateLock.lock()
        let port = _boundPort
        let token = _pairingToken
        stateLock.unlock()
        let ip = Self.resolveLocalIPv4Address()
        return "http://\(ip):\(port)/?token=\(token)"
    }

    /// Secure HTTPS URL (`port + 1`) required by mobile Safari & Chrome to unlock `getUserMedia` over Wi-Fi.
    public var httpsCompanionURL: String? {
        stateLock.lock()
        let port = _httpsBoundPort
        let token = _pairingToken
        stateLock.unlock()
        guard let port else { return nil }
        let ip = Self.resolveLocalIPv4Address()
        return "https://\(ip):\(port)/?token=\(token)"
    }

    /// Best URL to encode in the pairing QR code (HTTPS when local TLS listener is ready, else HTTP).
    public var preferredCompanionURL: String {
        httpsCompanionURL ?? companionURL
    }

    public var latestFrameSequence: UInt64 {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _frameSequence
    }

    public init(config: VideoSourceConfig) {
        self.sourceID = config.id
        self._config = config
        self._boundPort = config.mobilePort == 0 ? 8765 : config.mobilePort
    }

    deinit {
        listener?.cancel()
        httpsListener?.cancel()
        for session in activeConnections.values {
            session.cancel()
        }
    }

    // MARK: - VideoFrameProvider

    public func start() {
        networkQueue.async { [weak self] in
            self?.startOnNetworkQueue()
        }
    }

    public func stop() {
        networkQueue.async { [weak self] in
            self?.stopOnNetworkQueue(status: "Stopped")
        }
    }

    public func updateConfig(_ newConfig: VideoSourceConfig) {
        networkQueue.async { [weak self] in
            guard let self else { return }
            self.stateLock.lock()
            let oldPort = self._config.mobilePort
            let wasRunning = self._isRunning || self.listener != nil
            self._config = newConfig
            let newPort = newConfig.mobilePort == 0 ? 8765 : newConfig.mobilePort
            self._boundPort = newPort
            self.stateLock.unlock()

            if oldPort != newConfig.mobilePort && wasRunning {
                self.stopOnNetworkQueue(status: "Restarting on port \(newPort)...")
                self.startOnNetworkQueue()
            }
        }
    }

    public func latestImage() -> CIImage? {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _latestImage
    }

    // MARK: - Network.framework Listener

    private func startOnNetworkQueue() {
        if listener != nil { return }

        stateLock.lock()
        let requestedPort = _config.mobilePort == 0 ? UInt16(8765) : _config.mobilePort
        _boundPort = requestedPort
        _statusText = "Starting Wi-Fi camera server on port \(requestedPort)..."
        stateLock.unlock()

        guard let nwPort = NWEndpoint.Port(rawValue: requestedPort) else {
            setState(running: false, status: "Invalid port \(requestedPort)")
            return
        }

        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true

        do {
            let newListener = try NWListener(using: params, on: nwPort)
            newListener.stateUpdateHandler = { [weak self] state in
                guard let self else { return }
                switch state {
                case .ready:
                    let actualPort = newListener.port?.rawValue ?? requestedPort
                    self.stateLock.lock()
                    self._boundPort = actualPort
                    self._isRunning = true
                    let urlStr = self._httpsBoundPort.map { "https://\(Self.resolveLocalIPv4Address()):\($0)" }
                        ?? self.companionURLUnlocked(port: actualPort)
                    self._statusText = "Waiting for phone at \(urlStr)"
                    self.stateLock.unlock()

                case .failed(let error):
                    self.setState(running: false, status: "Server error: \(error.localizedDescription)")
                    self.listener?.cancel()
                    self.listener = nil
                    self.httpsListener?.cancel()
                    self.httpsListener = nil
                    self.stateLock.lock()
                    self._httpsBoundPort = nil
                    self.stateLock.unlock()

                case .cancelled:
                    self.setState(running: false, status: "Stopped")

                default:
                    break
                }
            }

            newListener.newConnectionHandler = { [weak self] connection in
                self?.acceptConnection(connection)
            }

            self.listener = newListener
            newListener.start(queue: networkQueue)
            self.startHTTPSListenerOnNetworkQueue(httpPort: requestedPort)
        } catch {
            setState(running: false, status: "Failed to bind port \(requestedPort): \(error.localizedDescription)")
        }
    }

    private func startHTTPSListenerOnNetworkQueue(httpPort: UInt16) {
        guard httpsListener == nil else { return }
        let desiredHTTPSPort: UInt16 = (httpPort < 65535) ? (httpPort &+ 1) : (httpPort &- 1)
        guard let nwHTTPSPort = NWEndpoint.Port(rawValue: desiredHTTPSPort) else { return }

        let ip = Self.resolveLocalIPv4Address()
        guard let secIdentity = Self.loadOrCreateInMemoryTLSIdentity(forIP: ip) else {
            return
        }

        let tlsOptions = NWProtocolTLS.Options()
        sec_protocol_options_set_local_identity(tlsOptions.securityProtocolOptions, secIdentity)
        sec_protocol_options_set_min_tls_protocol_version(tlsOptions.securityProtocolOptions, .TLSv12)

        let params = NWParameters(tls: tlsOptions)
        params.allowLocalEndpointReuse = true

        do {
            let secureListener = try NWListener(using: params, on: nwHTTPSPort)
            secureListener.stateUpdateHandler = { [weak self] state in
                guard let self else { return }
                switch state {
                case .ready:
                    let actualPort = secureListener.port?.rawValue ?? desiredHTTPSPort
                    self.stateLock.lock()
                    self._httpsBoundPort = actualPort
                    if self._isRunning && self._receivedFrames == 0 {
                        self._statusText = "Waiting for phone at https://\(Self.resolveLocalIPv4Address()):\(actualPort)"
                    }
                    self.stateLock.unlock()
                case .failed, .cancelled:
                    self.stateLock.lock()
                    self._httpsBoundPort = nil
                    self.stateLock.unlock()
                    self.httpsListener?.cancel()
                    self.httpsListener = nil
                default:
                    break
                }
            }
            secureListener.newConnectionHandler = { [weak self] connection in
                self?.acceptConnection(connection)
            }
            self.httpsListener = secureListener
            secureListener.start(queue: networkQueue)
        } catch {
            stateLock.lock()
            _httpsBoundPort = nil
            stateLock.unlock()
        }
    }

    private func stopOnNetworkQueue(status: String) {
        listener?.stateUpdateHandler = nil
        listener?.newConnectionHandler = nil
        listener?.cancel()
        listener = nil

        httpsListener?.stateUpdateHandler = nil
        httpsListener?.newConnectionHandler = nil
        httpsListener?.cancel()
        httpsListener = nil

        let sessions = Array(activeConnections.values)
        activeConnections.removeAll()
        for session in sessions {
            session.cancel()
        }

        stateLock.lock()
        _isRunning = false
        _httpsBoundPort = nil
        _statusText = status
        stateLock.unlock()
    }

    private func acceptConnection(_ connection: NWConnection) {
        if activeConnections.count >= Self.maxActiveConnections {
            connection.cancel()
            return
        }
        let session = ConnectionSession(
            connection: connection,
            queue: networkQueue,
            requestHandler: { [weak self] method, path, headers, body in
                guard let self else {
                    return HTTPResponse(statusCode: 503, statusText: "Service Unavailable", contentType: "text/plain", body: Data("Unavailable".utf8))
                }
                return self.handleHTTPRequest(method: method, path: path, headers: headers, body: body)
            },
            onClose: { [weak self] sessionID in
                self?.activeConnections.removeValue(forKey: sessionID)
            }
        )
        activeConnections[session.id] = session
        session.start()
    }

    // MARK: - HTTP Routing

    private static func extractToken(from path: String, headers: [String: String]) -> String? {
        if let headerToken = headers["x-prismcam-token"], !headerToken.isEmpty {
            return headerToken.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if let auth = headers["authorization"] {
            let trimmed = auth.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.lowercased().hasPrefix("bearer ") {
                return String(trimmed.dropFirst(7)).trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        if let qMark = path.firstIndex(of: "?") {
            let query = path[path.index(after: qMark)...]
            for pair in query.split(separator: "&") {
                let kv = pair.split(separator: "=", maxSplits: 1)
                if kv.count == 2 && kv[0] == "token" {
                    let raw = String(kv[1])
                    return raw.removingPercentEncoding ?? raw
                }
            }
        }
        return nil
    }

    private static func hasSupportedImageMagic(_ data: Data) -> Bool {
        guard data.count >= 12 else { return false }
        let b = [UInt8](data.prefix(12))
        // JPEG: FF D8 FF
        if b[0] == 0xFF && b[1] == 0xD8 && b[2] == 0xFF { return true }
        // PNG: 89 50 4E 47
        if b[0] == 0x89 && b[1] == 0x50 && b[2] == 0x4E && b[3] == 0x47 { return true }
        // WebP: RIFF....WEBP
        if b[0] == 0x52 && b[1] == 0x49 && b[2] == 0x46 && b[3] == 0x46 &&
           b[8] == 0x57 && b[9] == 0x45 && b[10] == 0x42 && b[11] == 0x50 { return true }
        // HEIC/HEIF/AVIF ISO BMFF: ....ftyp
        if b[4] == 0x66 && b[5] == 0x74 && b[6] == 0x79 && b[7] == 0x70 { return true }
        return false
    }

    private func handleHTTPRequest(method: String, path: String, headers: [String: String], body: Data) -> HTTPResponse {
        let cleanPath = path.split(separator: "?").first.map(String.init) ?? path
        let upperMethod = method.uppercased()

        if upperMethod == "GET" && cleanPath == "/favicon.ico" {
            return HTTPResponse(statusCode: 204, statusText: "No Content", contentType: "text/plain", body: Data())
        }

        if upperMethod == "OPTIONS" {
            return HTTPResponse(statusCode: 405, statusText: "Method Not Allowed", contentType: "text/plain", body: Data())
        }

        stateLock.lock()
        let expectedToken = _pairingToken
        stateLock.unlock()

        guard let supplied = Self.extractToken(from: path, headers: headers),
              Self.constantTimeEquals(supplied, expectedToken) else {
            let isPage = upperMethod == "GET" && (cleanPath == "/" || cleanPath == "/index.html")
            if isPage {
                let html = """
                <!DOCTYPE html><html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1"><title>PrismCam Pairing Required</title></head>
                <body style="background:#0b0e14;color:#f2f5fa;font-family:-apple-system,sans-serif;display:flex;align-items:center;justify-content:center;min-height:100vh;padding:24px;text-align:center;">
                <div><h2 style="margin-bottom:10px;">Pairing Token Required</h2><p style="color:#8b95a8;max-width:340px;line-height:1.5;">Scan the QR code in PrismCam Studio (Sources → Mobile Camera) to connect this device.</p></div></body></html>
                """
                return HTTPResponse(statusCode: 401, statusText: "Unauthorized", contentType: "text/html; charset=utf-8", body: Data(html.utf8))
            }
            return HTTPResponse(
                statusCode: 401,
                statusText: "Unauthorized",
                contentType: "application/json",
                body: Data("{\"ok\":false,\"error\":\"unauthorized\"}".utf8)
            )
        }

        if upperMethod == "GET" && (cleanPath == "/" || cleanPath == "/index.html") {
            stateLock.lock()
            let httpsPortStr = _httpsBoundPort.map(String.init) ?? ""
            stateLock.unlock()
            let page = Self.companionHTMLPage
                .replacingOccurrences(of: "__HTTPS_PORT__", with: httpsPortStr)
                .replacingOccurrences(of: "__PAIRING_TOKEN__", with: expectedToken)
            let htmlData = Data(page.utf8)
            return HTTPResponse(
                statusCode: 200,
                statusText: "OK",
                contentType: "text/html; charset=utf-8",
                body: htmlData
            )
        }

        if upperMethod == "GET" && cleanPath == "/status" {
            stateLock.lock()
            let frames = _receivedFrames
            let port = _boundPort
            let httpsPort = _httpsBoundPort
            stateLock.unlock()
            let httpsField = httpsPort.map { ",\"httpsPort\":\($0)" } ?? ""
            let json = "{\"status\":\"ok\",\"frames\":\(frames),\"port\":\(port)\(httpsField)}"
            return HTTPResponse(
                statusCode: 200,
                statusText: "OK",
                contentType: "application/json",
                body: Data(json.utf8)
            )
        }

        if upperMethod == "POST" && cleanPath == "/frame" {
            guard !body.isEmpty, body.count <= ConnectionSession.maxBufferBytes else {
                return HTTPResponse(
                    statusCode: 400,
                    statusText: "Bad Request",
                    contentType: "application/json",
                    body: Data("{\"ok\":false,\"error\":\"invalid body size\"}".utf8)
                )
            }

            guard Self.hasSupportedImageMagic(body) else {
                return HTTPResponse(
                    statusCode: 415,
                    statusText: "Unsupported Media Type",
                    contentType: "application/json",
                    body: Data("{\"ok\":false,\"error\":\"unsupported image format\"}".utf8)
                )
            }

            if let ciImage = CIImage(data: body, options: [.applyOrientationProperty: true]) {
                stateLock.lock()
                _latestImage = ciImage
                _receivedFrames &+= 1
                _frameSequence &+= 1
                let count = _receivedFrames
                if count == 1 || count % 15 == 0 {
                    _statusText = "Phone Live · \(Int(ciImage.extent.width))×\(Int(ciImage.extent.height)) (\(count) frames)"
                }
                stateLock.unlock()
                onNewFrame?()

                return HTTPResponse(
                    statusCode: 200,
                    statusText: "OK",
                    contentType: "application/json",
                    body: Data("{\"ok\":true}".utf8)
                )
            } else {
                return HTTPResponse(
                    statusCode: 422,
                    statusText: "Unprocessable Entity",
                    contentType: "application/json",
                    body: Data("{\"ok\":false,\"error\":\"invalid jpeg\"}".utf8)
                )
            }
        }

        return HTTPResponse(
            statusCode: 404,
            statusText: "Not Found",
            contentType: "text/plain; charset=utf-8",
            body: Data("Not Found".utf8)
        )
    }

    private func setState(running: Bool, status: String) {
        stateLock.lock()
        _isRunning = running
        _statusText = status
        stateLock.unlock()
    }

    private func companionURLUnlocked(port: UInt16) -> String {
        "http://\(Self.resolveLocalIPv4Address()):\(port)"
    }

    // MARK: - LAN IPv4 & QR Code Helpers

    public static func resolveLocalIPv4Address() -> String {
        var ifaddrPointer: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddrPointer) == 0, let firstAddr = ifaddrPointer else {
            return "127.0.0.1"
        }
        defer { freeifaddrs(ifaddrPointer) }

        var preferredEn0: String?
        var preferredEn1: String?
        var otherEn: String?
        var otherLAN: String?
        var linkLocalFallback: String?

        var cursor: UnsafeMutablePointer<ifaddrs>? = firstAddr
        while let current = cursor {
            defer { cursor = current.pointee.ifa_next }

            let flags = Int32(current.pointee.ifa_flags)
            guard (flags & IFF_UP) != 0,
                  (flags & IFF_RUNNING) != 0,
                  (flags & IFF_LOOPBACK) == 0 else {
                continue
            }

            guard let addr = current.pointee.ifa_addr,
                  addr.pointee.sa_family == UInt8(AF_INET) else {
                continue
            }

            var hostname = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            let result = getnameinfo(
                addr,
                socklen_t(addr.pointee.sa_len),
                &hostname,
                socklen_t(hostname.count),
                nil,
                0,
                NI_NUMERICHOST
            )
            guard result == 0 else { continue }

            let ip = String(cString: hostname)
            guard !ip.isEmpty, ip != "127.0.0.1" else { continue }

            if ip.hasPrefix("169.254.") {
                if linkLocalFallback == nil { linkLocalFallback = ip }
                continue
            }

            let ifName = String(cString: current.pointee.ifa_name)
            if ifName == "en0" {
                preferredEn0 = ip
            } else if ifName == "en1" {
                preferredEn1 = ip
            } else if ifName.hasPrefix("en") && otherEn == nil {
                otherEn = ip
            } else if otherLAN == nil {
                otherLAN = ip
            }
        }

        return preferredEn0 ?? preferredEn1 ?? otherEn ?? otherLAN ?? linkLocalFallback ?? "127.0.0.1"
    }

    public static func generateQRCode(for string: String) -> CGImage? {
        guard !string.isEmpty else { return nil }
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(string.utf8)
        filter.correctionLevel = "M"

        guard let rawOutput = filter.outputImage else { return nil }
        let scale: CGFloat = 10.0
        let scaled = rawOutput
            .samplingNearest()
            .transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        return qrContext.createCGImage(scaled, from: scaled.extent)
    }

    // MARK: - Lightweight HTTP/1.1 Connection Session

    private struct HTTPResponse {
        let statusCode: Int
        let statusText: String
        let contentType: String
        let body: Data
    }

    private final class ConnectionSession {
        static let maxBufferBytes = 4 * 1024 * 1024
        static let idleTimeoutSeconds: TimeInterval = 30.0

        let id: ObjectIdentifier
        private let connection: NWConnection
        private let queue: DispatchQueue
        private let requestHandler: (String, String, [String: String], Data) -> HTTPResponse
        private let onClose: (ObjectIdentifier) -> Void

        private var buffer = Data()
        private var sentContinue = false
        private var isClosed = false
        private var peerClosedRead = false
        private var inFlightSends = 0
        private var idleTimeoutWork: DispatchWorkItem?

        init(
            connection: NWConnection,
            queue: DispatchQueue,
            requestHandler: @escaping (String, String, [String: String], Data) -> HTTPResponse,
            onClose: @escaping (ObjectIdentifier) -> Void
        ) {
            self.connection = connection
            self.queue = queue
            self.requestHandler = requestHandler
            self.onClose = onClose
            self.id = ObjectIdentifier(connection)
        }

        func start() {
            connection.stateUpdateHandler = { [weak self] state in
                switch state {
                case .failed, .cancelled:
                    self?.close()
                default:
                    break
                }
            }
            connection.start(queue: queue)
            resetIdleTimer()
            receiveNextChunk()
        }

        func cancel() {
            guard !isClosed else { return }
            isClosed = true
            idleTimeoutWork?.cancel()
            idleTimeoutWork = nil
            connection.stateUpdateHandler = nil
            connection.cancel()
        }

        private func close() {
            guard !isClosed else { return }
            isClosed = true
            idleTimeoutWork?.cancel()
            idleTimeoutWork = nil
            connection.stateUpdateHandler = nil
            connection.cancel()
            onClose(id)
        }

        private func resetIdleTimer() {
            idleTimeoutWork?.cancel()
            guard !isClosed else { return }
            let work = DispatchWorkItem { [weak self] in
                self?.close()
            }
            idleTimeoutWork = work
            queue.asyncAfter(deadline: .now() + Self.idleTimeoutSeconds, execute: work)
        }

        private func receiveNextChunk() {
            guard !isClosed else { return }
            connection.receive(minimumIncompleteLength: 1, maximumLength: 262_144) { [weak self] data, _, isComplete, error in
                guard let self, !self.isClosed else { return }
                self.resetIdleTimer()

                if let data, !data.isEmpty {
                    self.buffer.append(data)
                    if self.buffer.count > Self.maxBufferBytes {
                        self.close()
                        return
                    }
                    self.processBuffer()
                }

                if error != nil {
                    self.close()
                    return
                }

                if isComplete {
                    self.peerClosedRead = true
                    if self.inFlightSends == 0 {
                        self.close()
                    }
                    return
                }

                self.receiveNextChunk()
            }
        }

        private func processBuffer() {
            while !isClosed {
                guard let headerEndRange = buffer.range(of: MobileCompanionServer.headerDelimiter) else {
                    return
                }

                let headerData = buffer.subdata(in: buffer.startIndex..<headerEndRange.lowerBound)
                guard let headerString = String(data: headerData, encoding: .utf8) ?? String(data: headerData, encoding: .isoLatin1) else {
                    close()
                    return
                }

                let lines = headerString.components(separatedBy: "\r\n")
                guard let requestLine = lines.first else {
                    close()
                    return
                }
                let reqParts = requestLine.split(separator: " ", omittingEmptySubsequences: true)
                guard reqParts.count >= 2 else {
                    close()
                    return
                }

                let method = String(reqParts[0])
                let path = String(reqParts[1])

                var headers: [String: String] = [:]
                for line in lines.dropFirst() {
                    if let colon = line.firstIndex(of: ":") {
                        let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
                        let val = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                        headers[key] = val
                    }
                }

                if (headers["transfer-encoding"] ?? "").lowercased().contains("chunked") {
                    let resp = HTTPResponse(
                        statusCode: 411,
                        statusText: "Length Required",
                        contentType: "application/json",
                        body: Data("{\"ok\":false,\"error\":\"Content-Length required\"}".utf8)
                    )
                    sendResponse(resp, closeAfter: true)
                    return
                }

                let contentLength = Int(headers["content-length"] ?? "0") ?? 0
                if contentLength < 0 || contentLength > Self.maxBufferBytes {
                    close()
                    return
                }

                let bodyStart = headerEndRange.upperBound
                let availableBodyBytes = buffer.distance(from: bodyStart, to: buffer.endIndex)

                if availableBodyBytes < contentLength {
                    if !sentContinue, let expect = headers["expect"], expect.lowercased().contains("100-continue") {
                        sentContinue = true
                        let continueData = Data("HTTP/1.1 100 Continue\r\n\r\n".utf8)
                        connection.send(content: continueData, completion: .contentProcessed { _ in })
                    }
                    return
                }

                let bodyEnd = buffer.index(bodyStart, offsetBy: contentLength)
                let bodyData = contentLength > 0 ? buffer.subdata(in: bodyStart..<bodyEnd) : Data()

                buffer.removeSubrange(buffer.startIndex..<bodyEnd)
                sentContinue = false

                let clientWantsClose = (headers["connection"] ?? "").lowercased() == "close"
                let response = requestHandler(method, path, headers, bodyData)
                sendResponse(response, closeAfter: clientWantsClose)

                if clientWantsClose {
                    return
                }
            }
        }

        private func sendResponse(_ response: HTTPResponse, closeAfter: Bool) {
            let connectionHeader = closeAfter ? "close" : "keep-alive"
            let header =
                "HTTP/1.1 \(response.statusCode) \(response.statusText)\r\n" +
                "Content-Type: \(response.contentType)\r\n" +
                "Content-Length: \(response.body.count)\r\n" +
                "X-Content-Type-Options: nosniff\r\n" +
                "Referrer-Policy: no-referrer\r\n" +
                "Cache-Control: no-store\r\n" +
                "Connection: \(connectionHeader)\r\n\r\n"

            var payload = Data(header.utf8)
            payload.append(response.body)

            inFlightSends += 1
            connection.send(content: payload, completion: .contentProcessed { [weak self] error in
                guard let self else { return }
                self.inFlightSends = max(0, self.inFlightSends - 1)
                if error != nil || closeAfter || (self.peerClosedRead && self.inFlightSends == 0) {
                    self.close()
                }
            })
        }
    }

    // MARK: - In-Memory Self-Signed Local HTTPS Identity (Zero Keychain Prompts)

    private static let tlsCacheLock = NSLock()
    private static var cachedTLSIdentityIP: String?
    private static var cachedTLSIdentity: sec_identity_t?

    private static func loadOrCreateInMemoryTLSIdentity(forIP ip: String) -> sec_identity_t? {
        guard #available(macOS 15.0, *) else {
            return nil
        }
        tlsCacheLock.lock()
        if cachedTLSIdentityIP == ip, let existing = cachedTLSIdentity {
            tlsCacheLock.unlock()
            return existing
        }
        tlsCacheLock.unlock()

        let fm = FileManager.default
        let appSupportRoot = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? fm.temporaryDirectory
        let tlsRoot = appSupportRoot
            .appendingPathComponent("PrismCamStudio", isDirectory: true)
            .appendingPathComponent("tls", isDirectory: true)
        let workDir = tlsRoot.appendingPathComponent("session_\(UUID().uuidString)", isDirectory: true)

        do {
            try fm.createDirectory(at: workDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: tlsRoot.path)
            try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: workDir.path)
        } catch {
            return nil
        }

        // Remove all temporary private key material from disk as soon as the identity is imported into RAM.
        defer {
            try? fm.removeItem(at: workDir)
        }

        let p12URL = workDir.appendingPathComponent("prismcam_local.p12")
        let keyURL = workDir.appendingPathComponent("key.pem")
        let certURL = workDir.appendingPathComponent("cert.pem")
        let confURL = workDir.appendingPathComponent("openssl.cnf")
        let passURL = workDir.appendingPathComponent("pass.txt")
        let passphrase = Self.generatePairingToken(byteCount: 16)

        let cnf = """
        [req]
        distinguished_name = req_distinguished_name
        x509_extensions = v3_req
        prompt = no
        [req_distinguished_name]
        CN = PrismCam Studio Local Camera
        [v3_req]
        subjectAltName = @alt_names
        [alt_names]
        IP.1 = \(ip)
        IP.2 = 127.0.0.1
        DNS.1 = localhost
        """
        guard fm.createFile(atPath: confURL.path, contents: Data(cnf.utf8), attributes: [.posixPermissions: 0o600]),
              fm.createFile(atPath: passURL.path, contents: Data("\(passphrase)\n".utf8), attributes: [.posixPermissions: 0o600]) else {
            return nil
        }

        let genCert = Process()
        genCert.executableURL = URL(fileURLWithPath: "/usr/bin/openssl")
        genCert.arguments = [
            "req", "-x509", "-newkey", "rsa:2048", "-nodes",
            "-keyout", keyURL.path,
            "-out", certURL.path,
            "-days", "30",
            "-config", confURL.path
        ]
        genCert.standardOutput = FileHandle.nullDevice
        genCert.standardError = FileHandle.nullDevice
        do {
            try genCert.run()
            genCert.waitUntilExit()
        } catch {
            return nil
        }

        guard genCert.terminationStatus == 0 else { return nil }
        try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: keyURL.path)

        let exportP12 = Process()
        exportP12.executableURL = URL(fileURLWithPath: "/usr/bin/openssl")
        exportP12.arguments = [
            "pkcs12", "-export",
            "-out", p12URL.path,
            "-inkey", keyURL.path,
            "-in", certURL.path,
            "-passout", "file:\(passURL.path)"
        ]
        exportP12.standardOutput = FileHandle.nullDevice
        exportP12.standardError = FileHandle.nullDevice
        do {
            try exportP12.run()
            exportP12.waitUntilExit()
        } catch {
            return nil
        }

        guard exportP12.terminationStatus == 0 else { return nil }
        try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: p12URL.path)

        guard let p12Data = try? Data(contentsOf: p12URL) else { return nil }
        var items: CFArray?
        let options: [String: Any] = [
            kSecImportExportPassphrase as String: passphrase,
            kSecImportToMemoryOnly as String: true
        ]
        let status = SecPKCS12Import(p12Data as CFData, options as CFDictionary, &items)
        guard status == errSecSuccess,
              let array = items as? [[String: Any]],
              let rawIdentity = array.first?[kSecImportItemIdentity as String] else {
            return nil
        }

        let secID = rawIdentity as! SecIdentity
        guard let nwIdentity = sec_identity_create(secID) else { return nil }

        tlsCacheLock.lock()
        cachedTLSIdentityIP = ip
        cachedTLSIdentity = nwIdentity
        tlsCacheLock.unlock()
        return nwIdentity
    }

    // MARK: - Embedded Responsive HTML5 Mobile Camera Client

    private static let companionHTMLPage: String = """
    <!DOCTYPE html>
    <html lang="en">
    <head>
      <meta charset="utf-8">
      <meta name="viewport" content="width=device-width, initial-scale=1, maximum-scale=1, user-scalable=no">
      <title>PrismCam Studio · Mobile Camera</title>
      <style>
        :root {
          --bg: #0b0e14;
          --panel: #151a24;
          --border: rgba(255,255,255,0.10);
          --text: #f2f5fa;
          --muted: #8b95a8;
          --accent: #3d8bfd;
          --danger: #eb4742;
          --ok: #29c96f;
        }
        * { box-sizing: border-box; -webkit-tap-highlight-color: transparent; }
        body {
          margin: 0;
          min-height: 100dvh;
          background: var(--bg);
          color: var(--text);
          font-family: -apple-system, BlinkMacSystemFont, "SF Pro Display", "Segoe UI", Roboto, sans-serif;
          display: flex;
          flex-direction: column;
        }
        header {
          display: flex;
          align-items: center;
          justify-content: space-between;
          padding: 12px 16px;
          background: var(--panel);
          border-bottom: 1px solid var(--border);
        }
        .brand {
          display: flex;
          align-items: center;
          gap: 8px;
          font-weight: 700;
          font-size: 15px;
          letter-spacing: -0.01em;
        }
        .dot {
          width: 10px;
          height: 10px;
          border-radius: 50%;
          background: var(--muted);
          transition: background 0.2s ease, box-shadow 0.2s ease;
        }
        .dot.live {
          background: var(--danger);
          box-shadow: 0 0 10px var(--danger);
        }
        .stats {
          font-size: 12px;
          color: var(--muted);
          font-variant-numeric: tabular-nums;
        }
        main {
          flex: 1;
          display: flex;
          flex-direction: column;
          padding: 12px;
          gap: 12px;
          max-width: 720px;
          width: 100%;
          margin: 0 auto;
        }
        .stage {
          position: relative;
          width: 100%;
          aspect-ratio: 16 / 9;
          background: #000;
          border-radius: 14px;
          overflow: hidden;
          border: 1px solid var(--border);
        }
        video {
          width: 100%;
          height: 100%;
          object-fit: cover;
          display: block;
        }
        video.mirrored { transform: scaleX(-1); }
        .badge {
          position: absolute;
          top: 10px;
          left: 10px;
          background: rgba(0, 0, 0, 0.65);
          backdrop-filter: blur(8px);
          padding: 5px 10px;
          border-radius: 999px;
          font-size: 12px;
          font-weight: 600;
          border: 1px solid var(--border);
        }
        .controls {
          background: var(--panel);
          border: 1px solid var(--border);
          border-radius: 14px;
          padding: 14px;
          display: flex;
          flex-direction: column;
          gap: 12px;
        }
        .row {
          display: grid;
          grid-template-columns: repeat(3, 1fr);
          gap: 8px;
        }
        button, select {
          appearance: none;
          border: 1px solid var(--border);
          background: #1e2533;
          color: var(--text);
          border-radius: 10px;
          padding: 11px 12px;
          font-size: 14px;
          font-weight: 600;
          cursor: pointer;
          text-align: center;
        }
        button.active {
          border-color: var(--accent);
          background: rgba(61, 139, 253, 0.22);
        }
        button.primary {
          width: 100%;
          padding: 14px;
          font-size: 16px;
          background: var(--accent);
          border-color: transparent;
          color: #fff;
        }
        button.primary.streaming {
          background: var(--danger);
        }
        .notice {
          font-size: 12px;
          color: var(--muted);
          line-height: 1.45;
          text-align: center;
        }
        .error {
          color: #ff7b76;
          font-size: 13px;
          background: rgba(235, 71, 66, 0.12);
          border: 1px solid rgba(235, 71, 66, 0.35);
          border-radius: 10px;
          padding: 10px 12px;
          display: none;
        }
        canvas { display: none; }
      </style>
    </head>
    <body>
      <header>
        <div class="brand">
          <span id="liveDot" class="dot"></span>
          <span>PrismCam Mobile</span>
        </div>
        <div id="stats" class="stats">Standby · 0 fps</div>
      </header>

      <main>
        <div class="stage">
          <video id="preview" autoplay playsinline muted></video>
          <div id="resBadge" class="badge">720p · Back</div>
        </div>

        <div id="errorBox" class="error"></div>

        <div class="controls">
          <div class="row">
            <button id="flipBtn" type="button">Flip Camera</button>
            <select id="resSelect" aria-label="Resolution">
              <option value="720" selected>720p HD</option>
              <option value="1080">1080p FHD</option>
            </select>
            <button id="mirrorBtn" type="button">Mirror: Off</button>
          </div>

          <button id="httpsUpgradeBtn" class="primary" type="button" style="display:none;background:#0a84ff;">Switch to Secure HTTPS (Unlock Live Camera)</button>
          <button id="streamBtn" class="primary" type="button">Start Live Camera</button>
          <label id="snapFallbackLabel" style="display:none;text-align:center;background:#1e293b;border:1px solid #334155;border-radius:10px;padding:10px;font-size:13px;cursor:pointer;">
            Send Phone Photo (HTTP Fallback)
            <input id="snapFallbackInput" type="file" accept="image/*" capture="environment" style="display:none;">
          </label>
          <div class="notice">
            Keep this tab open on the same Wi-Fi network as PrismCam Studio.<br>
            JPEG frames stream directly to your Mac at low latency.
          </div>
        </div>
      </main>

      <canvas id="captureCanvas"></canvas>

      <script>
        (function () {
          const HTTPS_PORT = '__HTTPS_PORT__';
          const PAIRING_TOKEN = '__PAIRING_TOKEN__';
          const video = document.getElementById('preview');
          const canvas = document.getElementById('captureCanvas');
          const ctx = canvas.getContext('2d');
          const flipBtn = document.getElementById('flipBtn');
          const resSelect = document.getElementById('resSelect');
          const mirrorBtn = document.getElementById('mirrorBtn');
          const streamBtn = document.getElementById('streamBtn');
          const httpsUpgradeBtn = document.getElementById('httpsUpgradeBtn');
          const snapFallbackLabel = document.getElementById('snapFallbackLabel');
          const snapFallbackInput = document.getElementById('snapFallbackInput');
          const liveDot = document.getElementById('liveDot');
          const statsEl = document.getElementById('stats');
          const resBadge = document.getElementById('resBadge');
          const errorBox = document.getElementById('errorBox');

          let facingMode = 'environment';
          let mirrored = false;
          let streaming = false;
          let mediaStream = null;
          let sentCount = 0;
          let fpsWindowCount = 0;
          let lastFpsTime = performance.now();

          function showError(msg) {
            errorBox.textContent = msg;
            errorBox.style.display = 'block';
          }

          function clearError() {
            errorBox.style.display = 'none';
          }

          function updateBadges() {
            const label = resSelect.value === '1080' ? '1080p' : '720p';
            const cam = facingMode === 'user' ? 'Front' : 'Back';
            resBadge.textContent = label + ' · ' + cam;
            mirrorBtn.textContent = mirrored ? 'Mirror: On' : 'Mirror: Off';
            mirrorBtn.classList.toggle('active', mirrored);
            video.classList.toggle('mirrored', mirrored);
          }

          async function startCamera() {
            clearError();
            if (!navigator.mediaDevices || !navigator.mediaDevices.getUserMedia) {
              if (HTTPS_PORT && window.location.protocol !== 'https:') {
                const secureURL = 'https://' + window.location.hostname + ':' + HTTPS_PORT + '/?token=' + encodeURIComponent(PAIRING_TOKEN);
                httpsUpgradeBtn.style.display = 'block';
                httpsUpgradeBtn.onclick = () => { window.location.href = secureURL; };
                snapFallbackLabel.style.display = 'block';
                showError('Mobile browsers require HTTPS for live camera access over Wi-Fi. Tap the blue button below to switch to secure HTTPS (then tap Advanced / Show Details → Proceed once), or send a photo below.');
              } else {
                snapFallbackLabel.style.display = 'block';
                showError('Camera API unavailable in this browser context. Allow camera permission in browser settings, or use the photo fallback below.');
              }
              return false;
            }
            if (mediaStream) {
              mediaStream.getTracks().forEach(t => t.stop());
              mediaStream = null;
            }
            const is1080 = resSelect.value === '1080';
            const constraints = {
              audio: false,
              video: {
                facingMode: { ideal: facingMode },
                width: { ideal: is1080 ? 1920 : 1280 },
                height: { ideal: is1080 ? 1080 : 720 },
                frameRate: { ideal: 30, max: 30 }
              }
            };
            try {
              mediaStream = await navigator.mediaDevices.getUserMedia(constraints);
              video.srcObject = mediaStream;
              await video.play();
              updateBadges();
              return true;
            } catch (err) {
              showError('Camera error: ' + (err.message || err));
              return false;
            }
          }

          function captureBlob(quality) {
            return new Promise((resolve) => {
              const w = video.videoWidth || (resSelect.value === '1080' ? 1920 : 1280);
              const h = video.videoHeight || (resSelect.value === '1080' ? 1080 : 720);
              if (canvas.width !== w || canvas.height !== h) {
                canvas.width = w;
                canvas.height = h;
              }
              ctx.save();
              if (mirrored) {
                ctx.translate(w, 0);
                ctx.scale(-1, 1);
              }
              ctx.drawImage(video, 0, 0, w, h);
              ctx.restore();
              canvas.toBlob(resolve, 'image/jpeg', quality);
            });
          }

          async function streamLoop() {
            while (streaming) {
              const t0 = performance.now();
              try {
                if (video.readyState >= 2) {
                  const blob = await captureBlob(0.76);
                  if (blob && streaming) {
                    const resp = await fetch('/frame', {
                      method: 'POST',
                      headers: {
                        'Content-Type': 'image/jpeg',
                        'X-PrismCam-Token': PAIRING_TOKEN
                      },
                      body: blob
                    });
                    if (resp.ok) {
                      sentCount++;
                      fpsWindowCount++;
                    }
                  }
                }
              } catch (err) {
                statsEl.textContent = 'Reconnecting...';
                await new Promise(r => setTimeout(r, 400));
              }

              const now = performance.now();
              if (now - lastFpsTime >= 1000) {
                const fps = Math.round((fpsWindowCount * 1000) / (now - lastFpsTime));
                statsEl.textContent = 'LIVE · ' + fps + ' fps · ' + sentCount + 'f';
                fpsWindowCount = 0;
                lastFpsTime = now;
              }

              const elapsed = performance.now() - t0;
              const wait = Math.max(4, 33 - elapsed);
              await new Promise(r => setTimeout(r, wait));
            }
          }

          flipBtn.addEventListener('click', async () => {
            facingMode = facingMode === 'environment' ? 'user' : 'environment';
            mirrored = (facingMode === 'user');
            updateBadges();
            const ok = await startCamera();
            if (!ok && streaming) {
              streaming = false;
              liveDot.classList.remove('live');
              streamBtn.classList.remove('streaming');
              streamBtn.textContent = 'Start Live Camera';
            }
          });

          resSelect.addEventListener('change', async () => {
            updateBadges();
            await startCamera();
          });

          mirrorBtn.addEventListener('click', () => {
            mirrored = !mirrored;
            updateBadges();
          });

          streamBtn.addEventListener('click', async () => {
            if (streaming) {
              streaming = false;
              liveDot.classList.remove('live');
              streamBtn.classList.remove('streaming');
              streamBtn.textContent = 'Start Live Camera';
              statsEl.textContent = 'Standby · ' + sentCount + 'f sent';
            } else {
              if (!mediaStream) {
                const ok = await startCamera();
                if (!ok) return;
              }
              streaming = true;
              fpsWindowCount = 0;
              lastFpsTime = performance.now();
              liveDot.classList.add('live');
              streamBtn.classList.add('streaming');
              streamBtn.textContent = 'Stop Streaming';
              statsEl.textContent = 'Connecting...';
              streamLoop();
            }
          });

          snapFallbackInput.addEventListener('change', async (ev) => {
            const file = ev.target.files && ev.target.files[0];
            if (!file) return;
            try {
              const resp = await fetch('/frame', {
                method: 'POST',
                headers: {
                  'Content-Type': file.type || 'image/jpeg',
                  'X-PrismCam-Token': PAIRING_TOKEN
                },
                body: file
              });
              if (resp.ok) {
                sentCount++;
                statsEl.textContent = 'Sent photo #' + sentCount;
              } else {
                showError('Upload rejected (HTTP ' + resp.status + ')');
              }
            } catch (e) {
              showError('Upload failed: ' + (e.message || e));
            } finally {
              ev.target.value = '';
            }
          });

          updateBadges();
          startCamera();
        })();
      </script>
    </body>
    </html>
    """
}
