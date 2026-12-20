import Foundation
import CoreGraphics
import ImageIO
import Network
import Security
import UniformTypeIdentifiers
import Darwin
import PrismCamCore

// MARK: - Discovered LAN Stream Model

/// Represents a PrismCam LAN broadcast discovered on the local network via Bonjour (`_prismcam._tcp`).
public struct DiscoveredLANStream: Identifiable, Equatable, Hashable, Sendable {
    public var id: String
    public var name: String
    public var host: String
    public var port: UInt16
    public var streamURL: String

    public init(id: String? = nil, name: String, host: String, port: UInt16, path: String = "/live.mjpg") {
        let normalizedPath = path.hasPrefix("/") ? path : "/\(path)"
        self.name = name
        self.host = host
        self.port = port
        self.streamURL = "http://\(host):\(port)\(normalizedPath)"
        self.id = id ?? "\(name)@\(host):\(port)"
    }
}

// MARK: - LAN MJPEG / Bonjour Broadcaster

/// Local-network live video broadcast server powered by `Network.framework` (`NWListener`).
/// Advertises Bonjour service `_prismcam._tcp` and serves a standards-compliant multipart MJPEG stream
/// at `http://<local-ip>:<port>/live.mjpg` plus a built-in dark studio HTML viewer at `GET /`,
/// enabling instant viewing/ingestion by OBS, VLC, browsers, or another Mac on the LAN.
public final class LANBroadcaster: @unchecked Sendable {

    public static let bonjourServiceType = "_prismcam._tcp"
    private static let multipartBoundary = "prismcamframe"
    private static let maxPendingConnections = 32
    private static let maxStreamingClients = 16
    private static let requestReadTimeoutSeconds: TimeInterval = 10.0

    // MARK: - Internal Streaming Client

    private final class StreamingClient {
        let id = UUID()
        let connection: NWConnection
        var isSending: Bool = false

        init(connection: NWConnection) {
            self.connection = connection
        }
    }

    // MARK: - Public Thread-Safe Properties

    /// Direct authenticated MJPEG HTTP stream URL (e.g. `http://127.0.0.1:8900/live.mjpg?token=...`) when active.
    public var broadcastURL: String? {
        stateLock.withLock { _broadcastURL }
    }

    /// Built-in authenticated HTML viewer page URL (e.g. `http://127.0.0.1:8900/?token=...`) when active.
    public var viewerURL: String? {
        stateLock.withLock { _viewerURL }
    }

    /// Per-session cryptographic random token required on all HTTP endpoints (`?token=` or `X-PrismCam-Token`).
    public var accessToken: String {
        stateLock.withLock { _accessToken }
    }

    /// Whether the broadcaster is currently exposed on the LAN (false = loopback `127.0.0.1` only).
    public var isRemoteNetworkAllowed: Bool {
        stateLock.withLock { _allowRemoteNetwork }
    }

    /// Count of currently connected live MJPEG stream clients.
    public var connectedClientCount: Int {
        stateLock.withLock { _connectedClientCount }
    }

    /// Whether the LAN broadcaster listener is currently active.
    public var isRunning: Bool {
        stateLock.withLock { _isRunning }
    }

    /// Bound TCP port once listening.
    public var activePort: UInt16? {
        stateLock.withLock { _activePort }
    }

    /// JPEG compression quality (`0.1 ... 1.0`, default `0.78`).
    public var jpegQuality: CGFloat {
        get { stateLock.withLock { _jpegQuality } }
        set { stateLock.withLock { _jpegQuality = max(0.1, min(1.0, newValue)) } }
    }

    /// Advertised Bonjour service name.
    public var serviceName: String {
        get { stateLock.withLock { _serviceName } }
        set { stateLock.withLock { _serviceName = newValue } }
    }

    /// Last listener error message, if any.
    public var lastError: String? {
        stateLock.withLock { _lastError }
    }

    // MARK: - Private State

    private let networkQueue = DispatchQueue(label: "com.prismcam.lanbroadcaster.network", qos: .userInitiated)
    private let encodeQueue = DispatchQueue(label: "com.prismcam.lanbroadcaster.encode", qos: .userInitiated)
    private let stateLock = NSLock()

    // Protected by stateLock
    private var _broadcastURL: String?
    private var _viewerURL: String?
    private var _accessToken: String = LANBroadcaster.generateAccessToken()
    private var _allowRemoteNetwork: Bool = false
    private var _connectedClientCount: Int = 0
    private var _isRunning: Bool = false
    private var _activePort: UInt16?
    private var _jpegQuality: CGFloat = 0.78
    private var _serviceName: String
    private var _lastError: String?
    private var _isEncodingFrame: Bool = false
    private var _lastCachedFrameTime: CFAbsoluteTime = 0
    private var _lastSnapshotPollTime: CFAbsoluteTime = 0
    private var _frameSequence: UInt64 = 0
    private var _latestJPEGData: Data?

    // Accessed on networkQueue
    private var listener: NWListener?
    private var streamingClients: [UUID: StreamingClient] = [:]
    private var pendingConnections: [ObjectIdentifier: NWConnection] = [:]
    private var pendingTimeouts: [ObjectIdentifier: DispatchWorkItem] = [:]
    private var resolvedHostIP: String = "127.0.0.1"
    private var listenerAllowsRemoteNetwork: Bool = false

    // MARK: - Lifecycle

    public init(serviceName: String? = nil, jpegQuality: CGFloat = 0.78) {
        let hostName = Host.current().localizedName ?? "PrismCam Studio"
        self._serviceName = serviceName ?? "PrismCam (\(hostName))"
        self._jpegQuality = max(0.1, min(1.0, jpegQuality))
    }

    deinit {
        stop()
    }

    /// Rotates the access token immediately, disconnects all existing live MJPEG viewers
    /// (so previously authenticated streams cannot stay open on the revoked token), and updates URLs.
    @discardableResult
    public func regenerateAccessToken() -> String {
        let newToken = Self.generateAccessToken()
        stateLock.withLock {
            _accessToken = newToken
            _connectedClientCount = 0
            if _isRunning, let port = _activePort {
                let ip = _allowRemoteNetwork ? (Self.localIPv4Address() ?? "127.0.0.1") : "127.0.0.1"
                _broadcastURL = "http://\(ip):\(port)/live.mjpg?token=\(newToken)"
                _viewerURL = "http://\(ip):\(port)/?token=\(newToken)"
            }
        }
        networkQueue.async { [weak self] in
            guard let self else { return }
            for client in self.streamingClients.values {
                client.connection.stateUpdateHandler = nil
                client.connection.cancel()
            }
            self.streamingClients.removeAll()
        }
        return newToken
    }

    public static func generateAccessToken(byteCount: Int = 16) -> String {
        var bytes = [UInt8](repeating: 0, count: max(16, byteCount))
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

    // MARK: - Start / Stop

    /// Starts the local MJPEG HTTP server on `port`.
    /// Defaults to loopback (`127.0.0.1`) with no Bonjour broadcast unless `allowRemoteNetwork` is explicitly `true`.
    /// Passing `0` requests an ephemeral OS-assigned port.
    /// When `accessToken` is supplied (e.g. persisted in Keychain), reuses it; otherwise generates a fresh random token.
    public func start(port: UInt16 = 8900, allowRemoteNetwork: Bool = false, accessToken: String? = nil) {
        stop()

        let token: String
        if let provided = accessToken?.trimmingCharacters(in: .whitespacesAndNewlines), provided.count >= 24 {
            token = provided
        } else {
            token = Self.generateAccessToken()
        }
        let hostIP = allowRemoteNetwork ? (Self.localIPv4Address() ?? "127.0.0.1") : "127.0.0.1"
        let currentServiceName = stateLock.withLock {
            _accessToken = token
            _allowRemoteNetwork = allowRemoteNetwork
            return _serviceName
        }

        let parameters = NWParameters.tcp
        parameters.allowLocalEndpointReuse = true
        parameters.includePeerToPeer = false

        let newListener: NWListener
        do {
            if !allowRemoteNetwork {
                let bindPort: NWEndpoint.Port
                if port == 0 {
                    bindPort = .any
                } else if let nwPort = NWEndpoint.Port(rawValue: port) {
                    bindPort = nwPort
                } else {
                    stateLock.withLock {
                        _lastError = "Invalid TCP port: \(port)"
                    }
                    return
                }
                parameters.requiredLocalEndpoint = NWEndpoint.hostPort(host: .ipv4(.loopback), port: bindPort)
                newListener = try NWListener(using: parameters)
            } else if port == 0 {
                newListener = try NWListener(using: parameters)
            } else if let nwPort = NWEndpoint.Port(rawValue: port) {
                newListener = try NWListener(using: parameters, on: nwPort)
            } else {
                stateLock.withLock {
                    _lastError = "Invalid TCP port: \(port)"
                }
                return
            }
        } catch {
            stateLock.withLock {
                _lastError = "Failed to initialize local broadcast listener: \(error.localizedDescription)"
            }
            return
        }

        // Only advertise Bonjour `_prismcam._tcp` when remote LAN sharing is explicitly opted in.
        // Never place the secret access token inside public Bonjour TXT records.
        if allowRemoteNetwork {
            var txtRecord = NWTXTRecord()
            txtRecord["path"] = "/live.mjpg"
            txtRecord["viewer"] = "/"
            txtRecord["version"] = "2"
            txtRecord["auth"] = "token"
            txtRecord["host"] = hostIP
            if port > 0 {
                txtRecord["port"] = "\(port)"
            }
            newListener.service = NWListener.Service(
                name: currentServiceName,
                type: Self.bonjourServiceType,
                domain: nil,
                txtRecord: txtRecord
            )
        }

        networkQueue.sync {
            self.resolvedHostIP = hostIP
            self.listenerAllowsRemoteNetwork = allowRemoteNetwork
            self.listener = newListener
        }

        stateLock.withLock {
            _isRunning = true
            _lastError = nil
            if port > 0 {
                _activePort = port
                _broadcastURL = "http://\(hostIP):\(port)/live.mjpg?token=\(token)"
                _viewerURL = "http://\(hostIP):\(port)/?token=\(token)"
            }
        }

        newListener.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                let boundPort = newListener.port?.rawValue ?? port
                let ip = self.resolvedHostIP
                if allowRemoteNetwork && port == 0 && boundPort > 0 {
                    var updatedTXT = NWTXTRecord()
                    updatedTXT["path"] = "/live.mjpg"
                    updatedTXT["viewer"] = "/"
                    updatedTXT["version"] = "2"
                    updatedTXT["auth"] = "token"
                    updatedTXT["host"] = ip
                    updatedTXT["port"] = "\(boundPort)"
                    newListener.service = NWListener.Service(
                        name: self.serviceName,
                        type: Self.bonjourServiceType,
                        domain: nil,
                        txtRecord: updatedTXT
                    )
                }
                self.stateLock.withLock {
                    let activeTok = self._accessToken
                    self._isRunning = true
                    self._activePort = boundPort
                    self._broadcastURL = "http://\(ip):\(boundPort)/live.mjpg?token=\(activeTok)"
                    self._viewerURL = "http://\(ip):\(boundPort)/?token=\(activeTok)"
                    self._lastError = nil
                }
            case .failed(let error):
                self.stateLock.withLock {
                    self._isRunning = false
                    self._activePort = nil
                    self._broadcastURL = nil
                    self._viewerURL = nil
                    self._lastError = error.localizedDescription
                }
                newListener.cancel()
            case .cancelled:
                self.stateLock.withLock {
                    self._isRunning = false
                    self._activePort = nil
                    self._broadcastURL = nil
                    self._viewerURL = nil
                }
            default:
                break
            }
        }

        newListener.newConnectionHandler = { [weak self] connection in
            self?.handleIncomingConnection(connection)
        }

        newListener.start(queue: networkQueue)
    }

    /// Stops the LAN broadcaster, unpublishes the Bonjour service, and disconnects all clients cleanly.
    public func stop() {
        networkQueue.sync {
            self.listener?.stateUpdateHandler = nil
            self.listener?.newConnectionHandler = nil
            self.listener?.cancel()
            self.listener = nil

            for client in self.streamingClients.values {
                client.connection.stateUpdateHandler = nil
                client.connection.cancel()
            }
            self.streamingClients.removeAll()

            for item in self.pendingTimeouts.values {
                item.cancel()
            }
            self.pendingTimeouts.removeAll()

            for conn in self.pendingConnections.values {
                conn.stateUpdateHandler = nil
                conn.cancel()
            }
            self.pendingConnections.removeAll()
        }

        stateLock.withLock {
            _isRunning = false
            _activePort = nil
            _broadcastURL = nil
            _viewerURL = nil
            _connectedClientCount = 0
            _isEncodingFrame = false
        }
    }

    /// Returns `true` only when the broadcaster is running, idle for encoding, and either
    /// has active MJPEG viewers / recent `/frame.jpg` pollers or still needs its first cached frame.
    /// Allows the studio render loop to completely skip `CGImage` conversion when nobody is watching.
    public var wantsFrameNow: Bool {
        let now = CFAbsoluteTimeGetCurrent()
        return stateLock.withLock {
            guard _isRunning, !_isEncodingFrame else { return false }
            let hasActiveSnapshotPoller = (now - _lastSnapshotPollTime) < 2.0
            if _connectedClientCount > 0 || hasActiveSnapshotPoller {
                return true
            }
            return _latestJPEGData == nil
        }
    }

    // MARK: - Frame Broadcast

    /// Encodes `cgImage` as JPEG on a background queue and broadcasts it to all connected MJPEG clients.
    /// Drops frames when the JPEG encoder is busy so the studio render pipeline never stalls.
    public func pushFrame(cgImage: CGImage) {
        let now = CFAbsoluteTimeGetCurrent()
        let qualityToEncode: CGFloat? = stateLock.withLock {
            guard _isRunning else { return nil }
            if _isEncodingFrame { return nil }

            // When no MJPEG clients or recent browser-extension /frame.jpg pollers are active,
            // refresh cached snapshot frame at ~2 fps so newly connecting viewers get an instant frame with minimal CPU.
            let hasActiveSnapshotPoller = (now - _lastSnapshotPollTime) < 2.0
            if _connectedClientCount == 0 && !hasActiveSnapshotPoller && (now - _lastCachedFrameTime) < 0.5 {
                return nil
            }
            _isEncodingFrame = true
            _lastCachedFrameTime = now
            return _jpegQuality
        }

        guard let quality = qualityToEncode else { return }

        encodeQueue.async { [weak self] in
            guard let self else { return }
            defer {
                self.stateLock.withLock { self._isEncodingFrame = false }
            }

            guard let jpegData = Self.encodeJPEG(cgImage: cgImage, quality: quality) else { return }

            let hasClients: Bool = self.stateLock.withLock {
                self._latestJPEGData = jpegData
                self._frameSequence &+= 1
                return self._isRunning && self._connectedClientCount > 0
            }
            guard hasClients else { return }

            let chunk = Self.makeMultipartChunk(jpegData: jpegData)
            self.networkQueue.async { [weak self] in
                self?.broadcastChunkLocked(chunk)
            }
        }
    }

    // MARK: - Local Network Utilities

    /// Discovers the best active non-loopback local IPv4 address (preferring Wi-Fi/Ethernet `en0`/`en1`).
    public static func localIPv4Address() -> String? {
        var ifaddrPointer: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddrPointer) == 0, let firstAddr = ifaddrPointer else {
            return nil
        }
        defer { freeifaddrs(firstAddr) }

        var preferredAddress: String?
        var fallbackAddress: String?
        var linkLocalAddress: String?

        var cursor: UnsafeMutablePointer<ifaddrs>? = firstAddr
        while let current = cursor {
            defer { cursor = current.pointee.ifa_next }

            let flags = Int32(current.pointee.ifa_flags)
            guard (flags & IFF_UP) != 0, (flags & IFF_LOOPBACK) == 0 else { continue }
            guard let addr = current.pointee.ifa_addr, addr.pointee.sa_family == UInt8(AF_INET) else { continue }

            var hostBuffer = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            let result = getnameinfo(
                addr,
                socklen_t(addr.pointee.sa_len),
                &hostBuffer,
                socklen_t(hostBuffer.count),
                nil,
                0,
                NI_NUMERICHOST
            )
            guard result == 0 else { continue }

            let ip = String(cString: hostBuffer)
            let ifName = String(cString: current.pointee.ifa_name)

            if ip.hasPrefix("169.254.") {
                if linkLocalAddress == nil { linkLocalAddress = ip }
                continue
            }

            if ifName == "en0" {
                return ip
            } else if ifName.hasPrefix("en") && preferredAddress == nil {
                preferredAddress = ip
            } else if fallbackAddress == nil {
                fallbackAddress = ip
            }
        }

        return preferredAddress ?? fallbackAddress ?? linkLocalAddress
    }

    // MARK: - HTTP Connection Handling (networkQueue only)

    private func handleIncomingConnection(_ connection: NWConnection) {
        if pendingConnections.count >= Self.maxPendingConnections {
            connection.cancel()
            return
        }

        let key = ObjectIdentifier(connection)
        pendingConnections[key] = connection

        let timeoutWork = DispatchWorkItem { [weak self, weak connection] in
            guard let self, let connection else { return }
            self.pendingTimeouts.removeValue(forKey: key)
            if self.pendingConnections.removeValue(forKey: key) != nil {
                connection.cancel()
            }
        }
        pendingTimeouts[key] = timeoutWork
        networkQueue.asyncAfter(deadline: .now() + Self.requestReadTimeoutSeconds, execute: timeoutWork)

        connection.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                self.receiveHTTPRequest(on: connection, accumulated: Data())
            case .failed, .cancelled:
                self.pendingTimeouts.removeValue(forKey: key)?.cancel()
                self.pendingConnections.removeValue(forKey: key)
            default:
                break
            }
        }
        connection.start(queue: networkQueue)
    }

    private func receiveHTTPRequest(on connection: NWConnection, accumulated: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 8192) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            let key = ObjectIdentifier(connection)

            if error != nil {
                self.pendingTimeouts.removeValue(forKey: key)?.cancel()
                self.pendingConnections.removeValue(forKey: key)
                connection.cancel()
                return
            }

            var buffer = accumulated
            if let data, !data.isEmpty {
                buffer.append(data)
            }

            // Look for end of HTTP headers or limit request size to 16 KB
            let headerTerminator = Data("\r\n\r\n".utf8)
            if buffer.range(of: headerTerminator) != nil || isComplete || buffer.count >= 16_384 {
                self.pendingTimeouts.removeValue(forKey: key)?.cancel()
                self.pendingConnections.removeValue(forKey: key)
                self.routeHTTPRequest(rawRequest: buffer, on: connection)
            } else {
                self.receiveHTTPRequest(on: connection, accumulated: buffer)
            }
        }
    }

    private func isAllowedHostHeader(_ rawHost: String?) -> Bool {
        guard let rawHost else { return false }
        let trimmed = rawHost.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !trimmed.isEmpty else { return false }

        let hostOnly: String
        if trimmed.hasPrefix("[") {
            if let closeBracket = trimmed.firstIndex(of: "]") {
                hostOnly = String(trimmed[trimmed.startIndex...closeBracket])
            } else {
                return false
            }
        } else if let colon = trimmed.firstIndex(of: ":") {
            hostOnly = String(trimmed[..<colon])
        } else {
            hostOnly = trimmed
        }

        if hostOnly == "127.0.0.1" || hostOnly == "localhost" || hostOnly == "[::1]" {
            return true
        }
        if listenerAllowsRemoteNetwork && hostOnly == resolvedHostIP.lowercased() {
            return true
        }
        return false
    }

    private func extractRequestToken(fullPath: String, headers: [String: String]) -> String? {
        if let headerToken = headers["x-prismcam-token"], !headerToken.isEmpty {
            return headerToken.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if let auth = headers["authorization"] {
            let trimmed = auth.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.lowercased().hasPrefix("bearer ") {
                return String(trimmed.dropFirst(7)).trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        if let qMark = fullPath.firstIndex(of: "?") {
            let query = fullPath[fullPath.index(after: qMark)...]
            for pair in query.split(separator: "&") {
                let kv = pair.split(separator: "=", maxSplits: 1)
                if kv.count == 2 && kv[0] == "token" {
                    let rawVal = String(kv[1])
                    return rawVal.removingPercentEncoding ?? rawVal
                }
            }
        }
        return nil
    }

    private func routeHTTPRequest(rawRequest: Data, on connection: NWConnection) {
        let requestText = String(data: rawRequest, encoding: .utf8) ?? ""
        let lines = requestText.components(separatedBy: "\r\n")
        let firstLine = lines.first ?? ""
        let parts = firstLine.split(separator: " ")
        let method = parts.count >= 1 ? String(parts[0]).uppercased() : "GET"
        let fullPath = parts.count >= 2 ? String(parts[1]) : "/"
        let path = fullPath.split(separator: "?").first.map(String.init) ?? "/"

        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            if line.isEmpty { break }
            if let colon = line.firstIndex(of: ":") {
                let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
                let val = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                headers[key] = val
            }
        }

        // Reject DNS-rebinding & unexpected Host headers
        guard isAllowedHostHeader(headers["host"]) else {
            sendHTTPResponse(
                on: connection,
                status: "403 Forbidden",
                contentType: "text/plain; charset=utf-8",
                body: Data("403 Forbidden — Invalid Host header.".utf8)
            )
            return
        }

        // Cross-origin preflights are not permitted
        if method == "OPTIONS" {
            sendHTTPResponse(
                on: connection,
                status: "405 Method Not Allowed",
                contentType: "text/plain; charset=utf-8",
                body: Data("Method Not Allowed".utf8)
            )
            return
        }

        // Require cryptographic per-session access token on all routes
        let expectedToken = stateLock.withLock { _accessToken }
        guard let suppliedToken = extractRequestToken(fullPath: fullPath, headers: headers),
              Self.constantTimeEquals(suppliedToken, expectedToken) else {
            sendHTTPResponse(
                on: connection,
                status: "401 Unauthorized",
                contentType: "text/plain; charset=utf-8",
                body: Data("401 Unauthorized — Provide a valid PrismCam access token (?token= or X-PrismCam-Token).".utf8)
            )
            return
        }

        switch path {
        case "/", "/index.html":
            let html = makeViewerHTML(token: expectedToken)
            sendHTTPResponse(
                on: connection,
                status: "200 OK",
                contentType: "text/html; charset=utf-8",
                body: Data(html.utf8)
            )

        case "/live.mjpg", "/stream.mjpg", "/mjpeg":
            if method == "HEAD" {
                let header = Self.makeMJPEGResponseHeader()
                connection.send(content: header, completion: .contentProcessed { _ in
                    connection.cancel()
                })
                return
            }
            if streamingClients.count >= Self.maxStreamingClients {
                sendHTTPResponse(
                    on: connection,
                    status: "503 Service Unavailable",
                    contentType: "text/plain; charset=utf-8",
                    body: Data("503 Service Unavailable — Maximum stream viewers reached.".utf8)
                )
                return
            }
            upgradeToMJPEGStream(connection: connection)

        case "/snapshot.jpg", "/frame.jpg":
            let (jpeg, seq): (Data?, UInt64) = stateLock.withLock {
                _lastSnapshotPollTime = CFAbsoluteTimeGetCurrent()
                return (_latestJPEGData, _frameSequence)
            }
            if let jpeg {
                sendHTTPResponse(
                    on: connection,
                    status: "200 OK",
                    contentType: "image/jpeg",
                    body: jpeg,
                    extraHeaders: ["X-Frame-Seq": "\(seq)"]
                )
            } else {
                sendHTTPResponse(
                    on: connection,
                    status: "503 Service Unavailable",
                    contentType: "text/plain; charset=utf-8",
                    body: Data("No video frame captured yet.".utf8)
                )
            }

        case "/status":
            let seq = stateLock.withLock { _frameSequence }
            let payload: [String: Any] = [
                "service": serviceName,
                "connectedClients": connectedClientCount,
                "frameSequence": seq,
                "running": isRunning,
                "remoteNetworkAllowed": isRemoteNetworkAllowed
            ]
            let body = (try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])) ?? Data("{}".utf8)
            sendHTTPResponse(on: connection, status: "200 OK", contentType: "application/json", body: body)

        default:
            sendHTTPResponse(
                on: connection,
                status: "404 Not Found",
                contentType: "text/plain; charset=utf-8",
                body: Data("404 Not Found — Use / for viewer or /live.mjpg for MJPEG stream.".utf8)
            )
        }
    }

    private func upgradeToMJPEGStream(connection: NWConnection) {
        let client = StreamingClient(connection: connection)
        streamingClients[client.id] = client
        updateClientCountLocked()

        connection.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .failed, .cancelled:
                self.removeStreamingClientLocked(id: client.id)
            default:
                break
            }
        }

        // Watch for client disconnect (EOF / socket close)
        watchClientDisconnect(client)

        let header = Self.makeMJPEGResponseHeader()
        client.isSending = true
        connection.send(content: header, completion: .contentProcessed { [weak self] error in
            guard let self else { return }
            if error != nil {
                self.removeStreamingClientLocked(id: client.id)
                return
            }
            client.isSending = false
            // Immediately deliver latest cached frame if available
            if let latest = self.stateLock.withLock({ self._latestJPEGData }) {
                let chunk = Self.makeMultipartChunk(jpegData: latest)
                self.sendChunkLocked(chunk, to: client)
            }
        })
    }

    private func watchClientDisconnect(_ client: StreamingClient) {
        client.connection.receive(minimumIncompleteLength: 1, maximumLength: 256) { [weak self] _, _, isComplete, error in
            guard let self else { return }
            if isComplete || error != nil {
                self.removeStreamingClientLocked(id: client.id)
            } else {
                self.watchClientDisconnect(client)
            }
        }
    }

    private func broadcastChunkLocked(_ chunk: Data) {
        for client in streamingClients.values {
            sendChunkLocked(chunk, to: client)
        }
    }

    private func sendChunkLocked(_ chunk: Data, to client: StreamingClient) {
        // Per-client backpressure: skip frame for a slow client rather than buffering infinitely
        guard !client.isSending else { return }
        client.isSending = true

        client.connection.send(content: chunk, completion: .contentProcessed { [weak self] error in
            guard let self else { return }
            if error != nil {
                self.removeStreamingClientLocked(id: client.id)
            } else {
                client.isSending = false
            }
        })
    }

    private func removeStreamingClientLocked(id: UUID) {
        guard let removed = streamingClients.removeValue(forKey: id) else { return }
        removed.connection.stateUpdateHandler = nil
        removed.connection.cancel()
        updateClientCountLocked()
    }

    private func updateClientCountLocked() {
        let count = streamingClients.count
        stateLock.withLock {
            _connectedClientCount = count
        }
    }

    private func sendHTTPResponse(
        on connection: NWConnection,
        status: String,
        contentType: String,
        body: Data,
        extraHeaders: [String: String] = [:]
    ) {
        var headerString = "HTTP/1.1 \(status)\r\n"
        headerString += "Content-Type: \(contentType)\r\n"
        headerString += "Content-Length: \(body.count)\r\n"
        headerString += "Cache-Control: no-cache, no-store, must-revalidate\r\n"
        headerString += "X-Content-Type-Options: nosniff\r\n"
        headerString += "Referrer-Policy: no-referrer\r\n"
        for (k, v) in extraHeaders {
            headerString += "\(k): \(v)\r\n"
        }
        headerString += "Connection: close\r\n"
        headerString += "\r\n"

        var response = Data(headerString.utf8)
        response.append(body)

        connection.send(content: response, completion: .contentProcessed { _ in
            connection.cancel()
        })
    }

    // MARK: - Formatting & JPEG Helpers

    private static func makeMJPEGResponseHeader() -> Data {
        let header =
            "HTTP/1.1 200 OK\r\n" +
            "Content-Type: multipart/x-mixed-replace; boundary=\(multipartBoundary)\r\n" +
            "Cache-Control: no-cache, no-store, must-revalidate\r\n" +
            "Pragma: no-cache\r\n" +
            "X-Content-Type-Options: nosniff\r\n" +
            "Referrer-Policy: no-referrer\r\n" +
            "Connection: keep-alive\r\n" +
            "\r\n"
        return Data(header.utf8)
    }

    private static func makeMultipartChunk(jpegData: Data) -> Data {
        let header =
            "--\(multipartBoundary)\r\n" +
            "Content-Type: image/jpeg\r\n" +
            "Content-Length: \(jpegData.count)\r\n" +
            "\r\n"
        var data = Data(capacity: header.utf8.count + jpegData.count + 2)
        data.append(contentsOf: header.utf8)
        data.append(jpegData)
        data.append(contentsOf: "\r\n".utf8)
        return data
    }

    private static func encodeJPEG(cgImage: CGImage, quality: CGFloat) -> Data? {
        let mutableData = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            mutableData as CFMutableData,
            UTType.jpeg.identifier as CFString,
            1,
            nil
        ) else {
            return nil
        }
        let options: [CFString: Any] = [
            kCGImageDestinationLossyCompressionQuality: quality
        ]
        CGImageDestinationAddImage(destination, cgImage, options as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return mutableData as Data
    }

    private func makeViewerHTML(token: String) -> String {
        let streamPath = "/live.mjpg?token=\(token)"
        let title = serviceName
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
        let scopeLabel = isRemoteNetworkAllowed ? "LAN Live Feed (Authenticated)" : "Localhost Live Feed (Authenticated)"

        return """
        <!DOCTYPE html>
        <html lang="en">
        <head>
          <meta charset="utf-8" />
          <meta name="viewport" content="width=device-width, initial-scale=1" />
          <title>\(title) — PrismCam LAN Feed</title>
          <style>
            :root { color-scheme: dark; }
            * { box-sizing: border-box; margin: 0; padding: 0; }
            body {
              background: #0b0d13;
              color: #eef2ff;
              font-family: -apple-system, BlinkMacSystemFont, "SF Pro Display", sans-serif;
              min-height: 100vh;
              display: flex;
              flex-direction: column;
            }
            header {
              display: flex;
              align-items: center;
              justify-content: space-between;
              padding: 14px 20px;
              background: rgba(18, 22, 32, 0.92);
              border-bottom: 1px solid rgba(255,255,255,0.08);
            }
            .brand { display: flex; align-items: center; gap: 10px; font-weight: 600; font-size: 15px; }
            .dot {
              width: 10px; height: 10px; border-radius: 50%;
              background: #ef4444; box-shadow: 0 0 10px rgba(239,68,68,0.85);
            }
            .url-chip {
              font-family: ui-monospace, SFMono-Regular, Menlo, monospace;
              font-size: 12px; color: #93c5fd;
              background: rgba(59,130,246,0.14);
              padding: 6px 10px; border-radius: 8px;
              border: 1px solid rgba(59,130,246,0.28);
            }
            main {
              flex: 1;
              display: flex;
              align-items: center;
              justify-content: center;
              padding: 20px;
            }
            .stage {
              max-width: 100%;
              max-height: calc(100vh - 96px);
              border-radius: 14px;
              overflow: hidden;
              background: #050608;
              box-shadow: 0 24px 60px rgba(0,0,0,0.65);
              border: 1px solid rgba(255,255,255,0.1);
            }
            img {
              display: block;
              max-width: 100%;
              max-height: calc(100vh - 98px);
              object-fit: contain;
            }
          </style>
        </head>
        <body>
          <header>
            <div class="brand"><span class="dot"></span><span>\(title) · \(scopeLabel)</span></div>
            <div class="url-chip">Token Protected</div>
          </header>
          <main>
            <div class="stage">
              <img src="\(streamPath)" alt="PrismCam Live Stream" />
            </div>
          </main>
        </body>
        </html>
        """
    }
}

// MARK: - Bonjour LAN Stream Discovery

/// Discovers active PrismCam LAN broadcasts (`_prismcam._tcp`) on the local network using `NWBrowser`.
public final class LANStreamDiscovery: NSObject, NetServiceDelegate, @unchecked Sendable {

    /// Callback fired whenever the list of discovered `_prismcam._tcp` LAN streams changes.
    public var onStreamsChanged: (([DiscoveredLANStream]) -> Void)? {
        get { stateLock.withLock { _onStreamsChanged } }
        set { stateLock.withLock { _onStreamsChanged = newValue } }
    }

    /// Snapshot of currently discovered PrismCam LAN streams.
    public var discoveredStreams: [DiscoveredLANStream] {
        stateLock.withLock { _discoveredStreams }
    }

    /// Whether Bonjour discovery is actively browsing.
    public var isBrowsing: Bool {
        stateLock.withLock { _isBrowsing }
    }

    private let browserQueue = DispatchQueue(label: "com.prismcam.landiscovery.browser", qos: .utility)
    private let stateLock = NSLock()

    private var browser: NWBrowser?
    private var _discoveredStreams: [DiscoveredLANStream] = []
    private var _isBrowsing: Bool = false
    private var _onStreamsChanged: (([DiscoveredLANStream]) -> Void)?

    // Keyed by service key ("name|type|domain")
    private var resolvedByKey: [String: DiscoveredLANStream] = [:]
    private var pendingResolvers: [String: NetService] = [:]

    public override init() {
        super.init()
    }

    deinit {
        stop()
    }

    /// Starts browsing the local network for `_prismcam._tcp` Bonjour services.
    public func start() {
        stop()

        let params = NWParameters.tcp
        params.includePeerToPeer = false
        let descriptor = NWBrowser.Descriptor.bonjourWithTXTRecord(
            type: LANBroadcaster.bonjourServiceType,
            domain: nil
        )
        let newBrowser = NWBrowser(for: descriptor, using: params)

        newBrowser.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                self.stateLock.withLock { self._isBrowsing = true }
            case .failed, .cancelled:
                self.stateLock.withLock { self._isBrowsing = false }
            default:
                break
            }
        }

        newBrowser.browseResultsChangedHandler = { [weak self] results, _ in
            self?.handleBrowseResults(results)
        }

        browserQueue.sync {
            self.browser = newBrowser
        }
        stateLock.withLock {
            _isBrowsing = true
        }
        newBrowser.start(queue: browserQueue)
    }

    /// Stops browsing and clears active resolvers.
    public func stop() {
        browserQueue.sync {
            self.browser?.stateUpdateHandler = nil
            self.browser?.browseResultsChangedHandler = nil
            self.browser?.cancel()
            self.browser = nil

            let resolvers = Array(self.pendingResolvers.values)
            self.pendingResolvers.removeAll()
            self.resolvedByKey.removeAll()

            if !resolvers.isEmpty {
                DispatchQueue.main.async {
                    for service in resolvers {
                        service.delegate = nil
                        service.stop()
                    }
                }
            }
        }

        let callback: (([DiscoveredLANStream]) -> Void)? = stateLock.withLock {
            _isBrowsing = false
            _discoveredStreams = []
            return _onStreamsChanged
        }
        callback?([])
    }

    // MARK: - Resolution Handling

    private func handleBrowseResults(_ results: Set<NWBrowser.Result>) {
        var activeKeys = Set<String>()

        for result in results {
            guard case .service(let name, let type, let domain, _) = result.endpoint else { continue }
            let key = "\(name)|\(type)|\(domain)"
            activeKeys.insert(key)

            // Fast path: extract host/port/path directly from Bonjour TXT record if published
            if case .bonjour(let txt) = result.metadata,
               let host = txt["host"], !host.isEmpty,
               let portStr = txt["port"], let port = UInt16(portStr), port > 0 {
                let path = txt["path"] ?? "/live.mjpg"
                resolvedByKey[key] = DiscoveredLANStream(
                    id: key,
                    name: name,
                    host: host,
                    port: port,
                    path: path
                )
                continue
            }

            // Fallback: resolve via NetService for endpoints without TXT host/port
            if resolvedByKey[key] == nil && pendingResolvers[key] == nil {
                let service = NetService(domain: domain, type: type, name: name)
                pendingResolvers[key] = service
                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    service.delegate = self
                    service.resolve(withTimeout: 5.0)
                }
            }
        }

        // Remove disappeared services
        for staleKey in Array(resolvedByKey.keys) where !activeKeys.contains(staleKey) {
            resolvedByKey.removeValue(forKey: staleKey)
        }
        for staleKey in Array(pendingResolvers.keys) where !activeKeys.contains(staleKey) {
            if let svc = pendingResolvers.removeValue(forKey: staleKey) {
                DispatchQueue.main.async {
                    svc.delegate = nil
                    svc.stop()
                }
            }
        }

        publishDiscoveredListLocked()
    }

    public func netServiceDidResolveAddress(_ sender: NetService) {
        let key = "\(sender.name)|\(sender.type)|\(sender.domain)"
        let port = sender.port > 0 ? UInt16(min(65535, sender.port)) : 8900
        let host = Self.extractIPv4(from: sender.addresses)
            ?? sender.hostName?.trimmingCharacters(in: CharacterSet(charactersIn: "."))
            ?? "localhost"

        var path = "/live.mjpg"
        if let txtData = sender.txtRecordData() {
            let dict = NetService.dictionary(fromTXTRecord: txtData)
            if let pathData = dict["path"], let p = String(data: pathData, encoding: .utf8), !p.isEmpty {
                path = p
            }
        }

        browserQueue.async { [weak self] in
            guard let self else { return }
            self.pendingResolvers.removeValue(forKey: key)
            self.resolvedByKey[key] = DiscoveredLANStream(
                id: key,
                name: sender.name,
                host: host,
                port: port,
                path: path
            )
            self.publishDiscoveredListLocked()
        }
    }

    public func netService(_ sender: NetService, didNotResolve errorDict: [String: NSNumber]) {
        let key = "\(sender.name)|\(sender.type)|\(sender.domain)"
        browserQueue.async { [weak self] in
            self?.pendingResolvers.removeValue(forKey: key)
        }
    }

    private func publishDiscoveredListLocked() {
        let sorted = resolvedByKey.values.sorted {
            $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
        }
        let callback: (([DiscoveredLANStream]) -> Void)? = stateLock.withLock {
            if _discoveredStreams == sorted { return nil }
            _discoveredStreams = sorted
            return _onStreamsChanged
        }
        callback?(sorted)
    }

    private static func extractIPv4(from addresses: [Data]?) -> String? {
        guard let addresses else { return nil }
        for addrData in addresses {
            var hostBuffer = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            let extracted: String? = addrData.withUnsafeBytes { rawBuffer in
                guard let base = rawBuffer.baseAddress?.assumingMemoryBound(to: sockaddr.self) else { return nil }
                guard base.pointee.sa_family == UInt8(AF_INET) else { return nil }
                let status = getnameinfo(
                    base,
                    socklen_t(addrData.count),
                    &hostBuffer,
                    socklen_t(hostBuffer.count),
                    nil,
                    0,
                    NI_NUMERICHOST
                )
                return status == 0 ? String(cString: hostBuffer) : nil
            }
            if let ip = extracted {
                return ip
            }
        }
        return nil
    }
}
