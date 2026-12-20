import Foundation
import CryptoKit
import Darwin
import Network
import Security
import PrismCamCore

/// Metadata identifying a local MCP client requesting session approval.
public struct MCPClientSessionInfo: Sendable, Equatable {
    public let sessionID: String
    public let clientName: String
    public let clientPath: String
    public let parentPID: Int32

    public init(sessionID: String, clientName: String, clientPath: String, parentPID: Int32) {
        self.sessionID = sessionID
        self.clientName = clientName
        self.clientPath = clientPath
        self.parentPID = parentPID
    }
}

/// Opt-in, loopback-only (`127.0.0.1`), Keychain-token-authenticated Model Context Protocol (MCP)
/// JSON-RPC 2.0 server built natively into PrismCam Studio.
///
/// Enables normal Claude Desktop, Cursor, Windsurf, and Antigravity subscribers to let their AI
/// see their live camera frame, inspect picture/lighting state, apply strictly clamped visual &
/// hardware camera looks, and switch scenes — with zero API keys, zero CORS, zero third-party SDKs,
/// and strict loopback + Host + constant-time Bearer token enforcement.
public final class LocalMCPServer: @unchecked Sendable {
    public struct ToolHandlers: Sendable {
        public let captureSnapshotJPEG: @Sendable () async -> Data?
        public let getPictureStateJSON: @Sendable () async -> [String: Any]
        public let applyPictureLook: @Sendable (AIStudioLookRecipe) async -> [String: Any]
        public let switchPreset: @Sendable (String) async -> [String: Any]

        public init(
            captureSnapshotJPEG: @escaping @Sendable () async -> Data?,
            getPictureStateJSON: @escaping @Sendable () async -> [String: Any],
            applyPictureLook: @escaping @Sendable (AIStudioLookRecipe) async -> [String: Any],
            switchPreset: @escaping @Sendable (String) async -> [String: Any]
        ) {
            self.captureSnapshotJPEG = captureSnapshotJPEG
            self.getPictureStateJSON = getPictureStateJSON
            self.applyPictureLook = applyPictureLook
            self.switchPreset = switchPreset
        }
    }

    public static let defaultPort: UInt16 = 8901
    private static let maxConnections = 16
    private static let maxRequestBytes = 256 * 1024

    private let networkQueue = DispatchQueue(label: "com.prismcam.mcp.server", qos: .userInitiated)
    private let stateLock = NSLock()

    private var listener: NWListener?
    private var activeConnections: [ObjectIdentifier: NWConnection] = [:]
    private var _isRunning: Bool = false
    private var _activePort: UInt16?
    private var _accessToken: String = ""
    private var _lastError: String?
    private var _requestCount: UInt64 = 0
    private var handlers: ToolHandlers?
    private var approvedSessions: [String: MCPClientSessionInfo] = [:]
    private var deniedSessions: Set<String> = []
    private var _activeClientSession: MCPClientSessionInfo?

    /// Invoked whenever the loopback listener transitions between ready and stopped/failed.
    public var onRunningStateChanged: (@Sendable (Bool) -> Void)?
    /// Optional per-session user approval hook. When set, every MCP session must be approved
    /// before any JSON-RPC tool call is executed.
    public var onApproveSession: (@Sendable (MCPClientSessionInfo) async -> Bool)?
    /// Invoked whenever the active approved MCP client session changes (or disconnects).
    public var onActiveSessionChanged: (@Sendable (MCPClientSessionInfo?) -> Void)?

    public var isRunning: Bool { stateLock.withLock { _isRunning } }
    public var activePort: UInt16? { stateLock.withLock { _activePort } }
    public var accessToken: String { stateLock.withLock { _accessToken } }
    public var lastError: String? { stateLock.withLock { _lastError } }
    public var requestCount: UInt64 { stateLock.withLock { _requestCount } }
    public var activeClientSession: MCPClientSessionInfo? { stateLock.withLock { _activeClientSession } }

    public var endpointURL: String? {
        stateLock.withLock {
            guard _isRunning, let port = _activePort else { return nil }
            return "http://127.0.0.1:\(port)/mcp"
        }
    }

    public init() {}

    deinit {
        stop()
    }

    public func configure(handlers: ToolHandlers) {
        stateLock.withLock {
            self.handlers = handlers
        }
    }

    /// Starts the loopback-only (`127.0.0.1`) MCP server on `port` (0 = ephemeral port for tests).
    public func start(port: UInt16 = LocalMCPServer.defaultPort, accessToken: String? = nil) {
        stop()

        let token: String
        if let provided = accessToken?.trimmingCharacters(in: .whitespacesAndNewlines), provided.count >= 24 {
            token = provided
        } else {
            token = KeychainSecretStore.loadOrCreateMCPBridgeToken()
        }

        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        params.includePeerToPeer = false

        let bindPort: NWEndpoint.Port
        if port == 0 {
            bindPort = .any
        } else if let nwPort = NWEndpoint.Port(rawValue: port) {
            bindPort = nwPort
        } else {
            stateLock.withLock { _lastError = "Invalid MCP port: \(port)" }
            return
        }
        params.requiredLocalEndpoint = NWEndpoint.hostPort(host: .ipv4(.loopback), port: bindPort)

        let newListener: NWListener
        do {
            newListener = try NWListener(using: params)
        } catch {
            stateLock.withLock { _lastError = "Failed to bind 127.0.0.1:\(port): \(error.localizedDescription)" }
            return
        }

        stateLock.withLock {
            _accessToken = token
            _lastError = nil
            _isRunning = false
            _activePort = nil
        }

        newListener.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                let actualPort = newListener.port?.rawValue ?? port
                let callback = self.stateLock.withLock { () -> (@Sendable (Bool) -> Void)? in
                    self._isRunning = true
                    self._activePort = actualPort
                    self._lastError = nil
                    return self.onRunningStateChanged
                }
                callback?(true)
            case .failed(let err):
                let callback = self.stateLock.withLock { () -> (@Sendable (Bool) -> Void)? in
                    self._isRunning = false
                    self._activePort = nil
                    self._lastError = err.localizedDescription
                    return self.onRunningStateChanged
                }
                callback?(false)
            case .cancelled:
                let callback = self.stateLock.withLock { () -> (@Sendable (Bool) -> Void)? in
                    self._isRunning = false
                    self._activePort = nil
                    return self.onRunningStateChanged
                }
                callback?(false)
            default:
                break
            }
        }

        newListener.newConnectionHandler = { [weak self] conn in
            self?.handleConnection(conn)
        }

        networkQueue.async {
            self.listener = newListener
            newListener.start(queue: self.networkQueue)
        }
    }

    public func stop() {
        networkQueue.sync {
            listener?.stateUpdateHandler = nil
            listener?.newConnectionHandler = nil
            listener?.cancel()
            listener = nil
            for conn in activeConnections.values {
                conn.cancel()
            }
            activeConnections.removeAll()
        }
        let (runCb, sessionCb) = stateLock.withLock { () -> ((@Sendable (Bool) -> Void)?, (@Sendable (MCPClientSessionInfo?) -> Void)?) in
            _isRunning = false
            _activePort = nil
            approvedSessions.removeAll()
            deniedSessions.removeAll()
            _activeClientSession = nil
            return (onRunningStateChanged, onActiveSessionChanged)
        }
        runCb?(false)
        sessionCb?(nil)
    }

    /// Revokes all currently approved MCP client sessions and drops active connections.
    public func disconnectAllSessions() {
        let sessionCb = stateLock.withLock { () -> (@Sendable (MCPClientSessionInfo?) -> Void)? in
            approvedSessions.removeAll()
            deniedSessions.removeAll()
            _activeClientSession = nil
            return onActiveSessionChanged
        }
        networkQueue.async { [weak self] in
            guard let self else { return }
            for conn in self.activeConnections.values {
                conn.cancel()
            }
            self.activeConnections.removeAll()
        }
        sessionCb?(nil)
    }

    @discardableResult
    public func rotateToken() -> String {
        let newToken = KeychainSecretStore.rotateMCPBridgeToken()
        let sessionCb = stateLock.withLock { () -> (@Sendable (MCPClientSessionInfo?) -> Void)? in
            _accessToken = newToken
            approvedSessions.removeAll()
            deniedSessions.removeAll()
            _activeClientSession = nil
            return onActiveSessionChanged
        }
        networkQueue.async { [weak self] in
            guard let self else { return }
            for conn in self.activeConnections.values {
                conn.cancel()
            }
            self.activeConnections.removeAll()
        }
        sessionCb?(nil)
        return newToken
    }

    // MARK: - HTTP + JSON-RPC 2.0 Handling

    private func handleConnection(_ connection: NWConnection) {
        let key = ObjectIdentifier(connection)
        if activeConnections.count >= Self.maxConnections {
            connection.cancel()
            return
        }
        activeConnections[key] = connection
        connection.stateUpdateHandler = { [weak self] state in
            if case .cancelled = state {
                self?.activeConnections.removeValue(forKey: key)
            } else if case .failed = state {
                self?.activeConnections.removeValue(forKey: key)
            }
        }
        connection.start(queue: networkQueue)
        receiveRequest(on: connection, buffer: Data())
    }

    private func receiveRequest(on connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            if error != nil {
                connection.cancel()
                return
            }
            var acc = buffer
            if let data { acc.append(data) }
            if acc.count > Self.maxRequestBytes {
                self.sendHTTP(on: connection, status: "413 Payload Too Large", body: Data("{\"error\":\"Payload too large\"}".utf8))
                return
            }

            let sep = Data("\r\n\r\n".utf8)
            if let headerEnd = acc.range(of: sep) {
                let headerData = acc.subdata(in: 0..<headerEnd.lowerBound)
                let bodyStart = headerEnd.upperBound
                let headerText = String(data: headerData, encoding: .utf8) ?? ""
                let contentLength = Self.parseContentLength(from: headerText)
                let bodyHave = acc.count - bodyStart
                if bodyHave >= contentLength {
                    let bodyData = acc.subdata(in: bodyStart..<(bodyStart + contentLength))
                    self.processHTTPRequest(headerText: headerText, bodyData: bodyData, on: connection)
                    return
                }
            }

            if isComplete {
                connection.cancel()
            } else {
                self.receiveRequest(on: connection, buffer: acc)
            }
        }
    }

    private func processHTTPRequest(headerText: String, bodyData: Data, on connection: NWConnection) {
        let lines = headerText.components(separatedBy: "\r\n")
        guard let requestLine = lines.first else {
            sendHTTP(on: connection, status: "400 Bad Request", body: Data())
            return
        }
        let parts = requestLine.split(separator: " ")
        guard parts.count >= 2 else {
            sendHTTP(on: connection, status: "400 Bad Request", body: Data())
            return
        }
        let method = String(parts[0]).uppercased()
        let path = String(parts[1])

        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            if let colon = line.firstIndex(of: ":") {
                let k = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
                let v = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                headers[k] = v
            }
        }

        // Strict Host header validation against DNS rebinding
        let hostHeader = (headers["host"] ?? "").lowercased()
        let hostOnly = hostHeader.split(separator: ":").first.map(String.init) ?? ""
        guard hostOnly == "127.0.0.1" || hostOnly == "localhost" || hostOnly == "[::1]" else {
            sendHTTP(on: connection, status: "403 Forbidden", body: Data("{\"error\":\"Forbidden host\"}".utf8))
            return
        }

        let expectedToken = stateLock.withLock { _accessToken }

        // Mutual server-identity challenge-response handshake (`GET /prismcam-handshake?nonce=<hex>`):
        // Lets `--mcp-bridge` verify it is speaking to the real PrismCam Studio process BEFORE ever transmitting the Bearer token.
        if method == "GET", path.hasPrefix("/prismcam-handshake") {
            let nonce = Self.extractQueryParam("nonce", from: path)
            guard nonce.count >= 16, nonce.count <= 128,
                  nonce.allSatisfy({ $0.isHexDigit }) else {
                sendHTTP(on: connection, status: "400 Bad Request", body: Data("{\"error\":\"Invalid nonce\"}".utf8))
                return
            }
            let proof = Self.computeHandshakeProof(nonce: nonce, token: expectedToken)
            let body = Data("{\"server\":\"prismcam-studio\",\"proof\":\"\(proof)\"}".utf8)
            sendHTTP(on: connection, status: "200 OK", body: body)
            return
        }

        // Constant-time Bearer token authentication
        let providedToken: String
        if let auth = headers["authorization"], auth.lowercased().hasPrefix("bearer ") {
            providedToken = String(auth.dropFirst(7)).trimmingCharacters(in: .whitespaces)
        } else {
            providedToken = headers["x-prismcam-mcp-token"] ?? ""
        }
        guard Self.constantTimeEquals(providedToken, expectedToken) else {
            sendHTTP(on: connection, status: "401 Unauthorized", body: Data("{\"error\":\"Unauthorized\"}".utf8))
            return
        }

        // Per-session client registration & approval (`POST /prismcam-session`):
        // Names the connecting parent process (e.g. Claude, Antigravity, Cursor) and asks the user once per session.
        if method == "POST", path == "/prismcam-session" {
            let obj = (try? JSONSerialization.jsonObject(with: bodyData) as? [String: Any]) ?? [:]
            let rawSessionID = (obj["sessionID"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard rawSessionID.count >= 16, rawSessionID.count <= 128,
                  rawSessionID.allSatisfy({ $0.isHexDigit || $0 == "-" || $0 == "_" }) else {
                sendHTTP(on: connection, status: "400 Bad Request", body: Data("{\"error\":\"Invalid sessionID\"}".utf8))
                return
            }
            let clientName = String(((obj["clientName"] as? String) ?? "Local AI Client").prefix(64))
            let clientPath = String(((obj["clientPath"] as? String) ?? "127.0.0.1").prefix(260))
            let parentPID = Int32((obj["parentPID"] as? Int) ?? 0)
            let info = MCPClientSessionInfo(sessionID: rawSessionID, clientName: clientName, clientPath: clientPath, parentPID: parentPID)

            let existingState: (approved: Bool, denied: Bool, hook: (@Sendable (MCPClientSessionInfo) async -> Bool)?) = stateLock.withLock {
                (approvedSessions[rawSessionID] != nil, deniedSessions.contains(rawSessionID), onApproveSession)
            }
            if existingState.approved {
                sendHTTP(on: connection, status: "200 OK", body: Data("{\"approved\":true}".utf8))
                return
            }
            if existingState.denied {
                sendHTTP(on: connection, status: "403 Forbidden", body: Data("{\"approved\":false,\"error\":\"Session denied by user\"}".utf8))
                return
            }

            Task { [weak self] in
                guard let self else { return }
                let allowed: Bool
                if let hook = existingState.hook {
                    allowed = await hook(info)
                } else {
                    allowed = true
                }
                let activeCb = self.stateLock.withLock { () -> (@Sendable (MCPClientSessionInfo?) -> Void)? in
                    if allowed {
                        self.approvedSessions[rawSessionID] = info
                        self._activeClientSession = info
                        return self.onActiveSessionChanged
                    } else {
                        self.deniedSessions.insert(rawSessionID)
                        return nil
                    }
                }
                if allowed {
                    activeCb?(info)
                }
                self.networkQueue.async {
                    if allowed {
                        self.sendHTTP(on: connection, status: "200 OK", body: Data("{\"approved\":true}".utf8))
                    } else {
                        self.sendHTTP(on: connection, status: "403 Forbidden", body: Data("{\"approved\":false,\"error\":\"Session denied by user\"}".utf8))
                    }
                }
            }
            return
        }

        guard method == "POST", path == "/mcp" || path == "/" else {
            sendHTTP(on: connection, status: "404 Not Found", body: Data("{\"error\":\"Not found\"}".utf8))
            return
        }

        // Enforce per-session user approval whenever `onApproveSession` is installed.
        let sessionHeader = (headers["x-prismcam-session"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let approvalCheck: (needsApproval: Bool, denied: Bool, hook: (@Sendable (MCPClientSessionInfo) async -> Bool)?) = stateLock.withLock {
            guard let hook = onApproveSession else { return (false, false, nil) }
            if !sessionHeader.isEmpty {
                if approvedSessions[sessionHeader] != nil {
                    return (false, false, nil)
                }
                if deniedSessions.contains(sessionHeader) {
                    return (true, true, nil)
                }
                // Unknown session header — client must register via POST /prismcam-session first
                return (true, false, nil)
            }
            // Direct HTTP client without `--mcp-bridge` session header: require approval under synthetic direct ID
            let directID = "direct-http-loopback"
            if approvedSessions[directID] != nil {
                return (false, false, nil)
            }
            if deniedSessions.contains(directID) {
                return (true, true, nil)
            }
            return (true, false, hook)
        }
        if approvalCheck.needsApproval {
            if approvalCheck.denied || approvalCheck.hook == nil {
                sendHTTP(on: connection, status: "403 Forbidden", body: Data("{\"error\":\"Session approval required\"}".utf8))
                return
            }
            let directInfo = MCPClientSessionInfo(
                sessionID: "direct-http-loopback",
                clientName: "Direct Local HTTP Client",
                clientPath: "127.0.0.1",
                parentPID: 0
            )
            Task { [weak self] in
                guard let self, let hook = approvalCheck.hook else { return }
                let allowed = await hook(directInfo)
                let activeCb = self.stateLock.withLock { () -> (@Sendable (MCPClientSessionInfo?) -> Void)? in
                    if allowed {
                        self.approvedSessions[directInfo.sessionID] = directInfo
                        self._activeClientSession = directInfo
                        return self.onActiveSessionChanged
                    } else {
                        self.deniedSessions.insert(directInfo.sessionID)
                        return nil
                    }
                }
                if !allowed {
                    self.networkQueue.async {
                        self.sendHTTP(on: connection, status: "403 Forbidden", body: Data("{\"error\":\"Session denied by user\"}".utf8))
                    }
                    return
                }
                activeCb?(directInfo)
                self.stateLock.withLock { self._requestCount &+= 1 }
                let respData = await self.handleJSONRPC(bodyData: bodyData)
                self.networkQueue.async {
                    if let respData {
                        self.sendHTTP(on: connection, status: "200 OK", body: respData)
                    } else {
                        self.sendHTTP(on: connection, status: "202 Accepted", body: Data())
                    }
                }
            }
            return
        }

        stateLock.withLock { _requestCount &+= 1 }

        Task { [weak self] in
            guard let self else { return }
            let respData = await self.handleJSONRPC(bodyData: bodyData)
            self.networkQueue.async {
                if let respData {
                    self.sendHTTP(on: connection, status: "200 OK", body: respData)
                } else {
                    self.sendHTTP(on: connection, status: "202 Accepted", body: Data())
                }
            }
        }
    }

    /// Processes a single MCP JSON-RPC 2.0 request payload and returns encoded JSON-RPC response bytes (or nil for notifications).
    public func handleJSONRPC(bodyData: Data) async -> Data? {
        guard let req = try? JSONSerialization.jsonObject(with: bodyData) as? [String: Any],
              let method = req["method"] as? String else {
            return Self.jsonRPCError(id: NSNull(), code: -32700, message: "Parse error")
        }
        let idValue = req["id"]
        let isNotification = (idValue == nil || idValue is NSNull)
        let params = req["params"] as? [String: Any] ?? [:]

        switch method {
        case "initialize":
            let result: [String: Any] = [
                "protocolVersion": "2024-11-05",
                "capabilities": [
                    "tools": [:],
                    "prompts": [:]
                ],
                "serverInfo": [
                    "name": "prismcam-studio",
                    "version": "1.6.0"
                ]
            ]
            return Self.jsonRPCResult(id: idValue ?? NSNull(), result: result)

        case "notifications/initialized":
            return nil

        case "ping":
            return isNotification ? nil : Self.jsonRPCResult(id: idValue!, result: [:])

        case "tools/list":
            return Self.jsonRPCResult(id: idValue ?? NSNull(), result: ["tools": Self.toolDefinitions])

        case "prompts/list":
            return Self.jsonRPCResult(id: idValue ?? NSNull(), result: ["prompts": Self.promptDefinitions])

        case "prompts/get":
            guard let promptName = params["name"] as? String else {
                return Self.jsonRPCError(id: idValue ?? NSNull(), code: -32602, message: "Missing prompt name")
            }
            let args = params["arguments"] as? [String: Any] ?? [:]
            guard let promptPayload = Self.buildPromptResponse(name: promptName, arguments: args) else {
                return Self.jsonRPCError(id: idValue ?? NSNull(), code: -32602, message: "Unknown prompt: \(promptName)")
            }
            return Self.jsonRPCResult(id: idValue ?? NSNull(), result: promptPayload)

        case "tools/call":
            guard let toolName = params["name"] as? String else {
                return Self.jsonRPCError(id: idValue ?? NSNull(), code: -32602, message: "Missing tool name")
            }
            let args = params["arguments"] as? [String: Any] ?? [:]
            let result = await executeTool(name: toolName, arguments: args)
            return Self.jsonRPCResult(id: idValue ?? NSNull(), result: result)

        default:
            if isNotification { return nil }
            return Self.jsonRPCError(id: idValue!, code: -32601, message: "Method not found: \(method)")
        }
    }

    private func executeTool(name: String, arguments: [String: Any]) async -> [String: Any] {
        guard let handlers = stateLock.withLock({ self.handlers }) else {
            return [
                "isError": true,
                "content": [["type": "text", "text": "PrismCam Studio engine is not ready."]]
            ]
        }

        switch name {
        case "prismcam_capture_snapshot":
            guard let jpeg = await handlers.captureSnapshotJPEG() else {
                return [
                    "isError": true,
                    "content": [["type": "text", "text": "No live video frame available yet."]]
                ]
            }
            return [
                "content": [
                    [
                        "type": "image",
                        "data": jpeg.base64EncodedString(),
                        "mimeType": "image/jpeg"
                    ],
                    [
                        "type": "text",
                        "text": "Captured live PrismCam Studio frame (\(jpeg.count) bytes JPEG)."
                    ]
                ]
            ]

        case "prismcam_get_picture_state":
            let state = await handlers.getPictureStateJSON()
            let jsonText = Self.prettyJSONString(state)
            return [
                "content": [["type": "text", "text": jsonText]]
            ]

        case "prismcam_apply_picture_look":
            guard let argData = try? JSONSerialization.data(withJSONObject: arguments),
                  let recipe = try? JSONDecoder().decode(AIStudioLookRecipe.self, from: argData) else {
                return [
                    "isError": true,
                    "content": [["type": "text", "text": "Invalid look parameters."]]
                ]
            }
            let applied = await handlers.applyPictureLook(recipe.clamped())
            return [
                "content": [["type": "text", "text": Self.prettyJSONString(applied)]]
            ]

        case "prismcam_switch_preset":
            let presetQuery = (arguments["preset"] as? String) ?? ""
            let result = await handlers.switchPreset(presetQuery)
            return [
                "content": [["type": "text", "text": Self.prettyJSONString(result)]]
            ]

        default:
            return [
                "isError": true,
                "content": [["type": "text", "text": "Unknown tool: \(name)"]]
            ]
        }
    }

    private func sendHTTP(on connection: NWConnection, status: String, body: Data) {
        let header = """
        HTTP/1.1 \(status)\r
        Content-Type: application/json\r
        Content-Length: \(body.count)\r
        X-Content-Type-Options: nosniff\r
        Referrer-Policy: no-referrer\r
        Cache-Control: no-store\r
        Connection: close\r
        \r\n
        """
        var response = Data(header.utf8)
        response.append(body)
        connection.send(content: response, completion: .contentProcessed { _ in
            connection.cancel()
        })
    }

    // MARK: - Built-in Zero-Dependency Stdio MCP Bridge (`PrismCam Studio --mcp-bridge`)

    public static func computeHandshakeProof(nonce: String, token: String) -> String {
        let key = SymmetricKey(data: Data(token.utf8))
        let mac = HMAC<SHA256>.authenticationCode(for: Data("prismcam-mcp-server:\(nonce)".utf8), using: key)
        return mac.map { String(format: "%02x", $0) }.joined()
    }

    private static func verifyServerIdentity(port: UInt16, token: String, session: URLSession) -> Bool {
        var nonceBytes = [UInt8](repeating: 0, count: 16)
        if SecRandomCopyBytes(kSecRandomDefault, nonceBytes.count, &nonceBytes) != errSecSuccess {
            for i in nonceBytes.indices { nonceBytes[i] = UInt8.random(in: 0...255) }
        }
        let nonce = nonceBytes.map { String(format: "%02x", $0) }.joined()
        guard let url = URL(string: "http://127.0.0.1:\(port)/prismcam-handshake?nonce=\(nonce)") else {
            return false
        }
        var req = URLRequest(url: url, timeoutInterval: 3)
        req.httpMethod = "GET"
        let sem = DispatchSemaphore(value: 0)
        var verified = false
        let expectedProof = computeHandshakeProof(nonce: nonce, token: token)
        let task = session.dataTask(with: req) { data, resp, error in
            if error == nil,
               let http = resp as? HTTPURLResponse, http.statusCode == 200,
               let data,
               let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let proof = obj["proof"] as? String {
                verified = constantTimeEquals(proof, expectedProof)
            }
            sem.signal()
        }
        task.resume()
        sem.wait()
        return verified
    }

    private static func extractQueryParam(_ name: String, from path: String) -> String {
        guard let qIdx = path.firstIndex(of: "?") else { return "" }
        let query = path[path.index(after: qIdx)...]
        for pair in query.split(separator: "&") {
            let kv = pair.split(separator: "=", maxSplits: 1)
            if kv.count == 2, String(kv[0]) == name {
                return String(kv[1])
            }
        }
        return ""
    }

    /// Resolves the friendly name and executable path of the parent process that spawned `--mcp-bridge`
    /// (e.g., Claude Desktop, Antigravity, Cursor, Windsurf) for transparent in-app user approval.
    public static func resolveParentClientInfo() -> (pid: Int32, name: String, path: String) {
        let ppid = getppid()
        var pathBuf = [CChar](repeating: 0, count: 4096)
        let len = proc_pidpath(ppid, &pathBuf, UInt32(pathBuf.count))
        let resolvedPath = (len > 0) ? String(cString: pathBuf) : "PID \(ppid)"
        let friendlyName = friendlyAppName(fromExecutablePath: resolvedPath)
        return (ppid, friendlyName, resolvedPath)
    }

    /// Extracts a human-readable macOS app name from an executable path (e.g., `.../Antigravity.app/...` -> `Antigravity`).
    public static func friendlyAppName(fromExecutablePath path: String) -> String {
        let components = URL(fileURLWithPath: path).pathComponents
        for comp in components {
            if comp.hasSuffix(".app") {
                return String(comp.dropLast(4))
            }
        }
        let last = URL(fileURLWithPath: path).lastPathComponent
        return last.isEmpty ? "Local AI Client" : last
    }

    private static func requestSessionApproval(
        port: UInt16,
        token: String,
        sessionID: String,
        parent: (pid: Int32, name: String, path: String),
        session: URLSession
    ) -> Bool {
        guard let url = URL(string: "http://127.0.0.1:\(port)/prismcam-session") else { return false }
        var req = URLRequest(url: url, timeoutInterval: 65)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        let payload: [String: Any] = [
            "sessionID": sessionID,
            "parentPID": Int(parent.pid),
            "clientName": parent.name,
            "clientPath": parent.path
        ]
        req.httpBody = try? JSONSerialization.data(withJSONObject: payload, options: [])
        let sem = DispatchSemaphore(value: 0)
        var approved = false
        let task = session.dataTask(with: req) { data, resp, error in
            if error == nil,
               let http = resp as? HTTPURLResponse, http.statusCode == 200,
               let data,
               let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let ok = obj["approved"] as? Bool {
                approved = ok
            }
            sem.signal()
        }
        task.resume()
        sem.wait()
        return approved
    }

    /// Runs a lightweight newline-delimited JSON-RPC stdio bridge for desktop MCP clients
    /// (Claude Desktop, Cursor, Windsurf, Antigravity). Reads the auth token directly from
    /// macOS Keychain so zero secrets ever sit inside `claude_desktop_config.json`,
    /// verifies the target listener via HMAC-SHA256 challenge-response before sending the token,
    /// and obtains one-time in-app user approval naming the parent app before forwarding calls.
    public static func runStdioBridge(port: UInt16 = LocalMCPServer.defaultPort) -> Never {
        let token = KeychainSecretStore.loadOrCreateMCPBridgeToken()
        let url = URL(string: "http://127.0.0.1:\(port)/mcp")!
        let session = URLSession(configuration: .ephemeral)
        var sidBytes = [UInt8](repeating: 0, count: 16)
        if SecRandomCopyBytes(kSecRandomDefault, sidBytes.count, &sidBytes) != errSecSuccess {
            for i in sidBytes.indices { sidBytes[i] = UInt8.random(in: 0...255) }
        }
        let sessionID = sidBytes.map { String(format: "%02x", $0) }.joined()
        let parentInfo = resolveParentClientInfo()
        var serverVerified = false
        var sessionApproved = false

        while let line = readLine(strippingNewline: true) {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty { continue }
            guard let body = trimmed.data(using: .utf8) else { continue }

            // Never send the Bearer token until the local listener proves it holds the PrismCam Keychain secret.
            if !serverVerified {
                serverVerified = verifyServerIdentity(port: port, token: token, session: session)
                sessionApproved = false
            }
            if !serverVerified {
                if let parsed = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
                   let idVal = parsed["id"], !(idVal is NSNull),
                   let errData = jsonRPCError(id: idVal, code: -32000, message: "PrismCam Studio Local AI Bridge is not running or failed identity handshake on 127.0.0.1:\(port)."),
                   let errText = String(data: errData, encoding: .utf8) {
                    print(errText.replacingOccurrences(of: "\n", with: ""))
                    fflush(stdout)
                }
                continue
            }

            // Obtain explicit one-time user approval naming the connecting parent app before any MCP tool runs.
            if !sessionApproved {
                sessionApproved = requestSessionApproval(
                    port: port,
                    token: token,
                    sessionID: sessionID,
                    parent: parentInfo,
                    session: session
                )
            }
            if !sessionApproved {
                if let parsed = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
                   let idVal = parsed["id"], !(idVal is NSNull),
                   let errData = jsonRPCError(id: idVal, code: -32001, message: "PrismCam Studio user denied or did not approve MCP connection for \(parentInfo.name)."),
                   let errText = String(data: errData, encoding: .utf8) {
                    print(errText.replacingOccurrences(of: "\n", with: ""))
                    fflush(stdout)
                }
                continue
            }

            var req = URLRequest(url: url, timeoutInterval: 15)
            req.httpMethod = "POST"
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            req.setValue(sessionID, forHTTPHeaderField: "X-PrismCam-Session")
            req.httpBody = body

            let sem = DispatchSemaphore(value: 0)
            var outData: Data?
            var errMsg: String?

            let task = session.dataTask(with: req) { data, resp, error in
                if let error {
                    serverVerified = false
                    sessionApproved = false
                    errMsg = error.localizedDescription
                } else if let http = resp as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                    if http.statusCode == 403 {
                        sessionApproved = false
                    } else {
                        serverVerified = false
                        sessionApproved = false
                    }
                    errMsg = "PrismCam Studio Local AI Bridge returned HTTP \(http.statusCode) (is Local AI Bridge enabled and approved in PrismCam Studio?)"
                } else {
                    outData = data
                }
                sem.signal()
            }
            task.resume()
            sem.wait()

            if let outData, !outData.isEmpty, let text = String(data: outData, encoding: .utf8) {
                let singleLine = text.replacingOccurrences(of: "\n", with: "")
                print(singleLine)
                fflush(stdout)
            } else if let errMsg {
                // Only emit an error response if the incoming JSON-RPC message carried an `id`
                if let parsed = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
                   let idVal = parsed["id"], !(idVal is NSNull),
                   let errData = jsonRPCError(id: idVal, code: -32000, message: errMsg),
                   let errText = String(data: errData, encoding: .utf8) {
                    print(errText.replacingOccurrences(of: "\n", with: ""))
                    fflush(stdout)
                }
            }
        }
        Foundation.exit(0)
    }

    /// Generates the ready-to-paste MCP server entry for Claude Desktop / Cursor / Antigravity
    /// (zero plaintext secrets — `--mcp-bridge` authenticates via macOS Keychain).
    public static func claudeDesktopConfigSnippet(executablePath: String = "/Applications/PrismCam Studio.app/Contents/MacOS/PrismCam Studio", port: UInt16 = defaultPort) -> String {
        let args: [String] = port == defaultPort ? ["--mcp-bridge"] : ["--mcp-bridge", "--mcp-port", "\(port)"]
        let obj: [String: Any] = [
            "mcpServers": [
                "prismcam-studio": [
                    "command": executablePath,
                    "args": args
                ]
            ]
        ]
        return prettyJSONString(obj)
    }

    // MARK: - Built-in MCP Director Prompts (Skills Exposed to Claude Desktop / Cursor / Antigravity)

    private static let promptDefinitions: [[String: Any]] = [
        [
            "name": "studio_picture_director",
            "description": "Closed-loop AI Cinematographer: inspects your live PrismCam frame, optimizes exposure/color/lighting/focus, verifies the updated image, and gives practical lighting coaching.",
            "arguments": [
                [
                    "name": "goal",
                    "description": "Desired look (e.g. Natural Studio Call, Crisp Presentation, Warm Cinematic, Low-Light Rescue)",
                    "required": false
                ]
            ]
        ],
        [
            "name": "podcast_cinema_look",
            "description": "Crafts a warm, cinematic podcast look with natural skin tones, gentle highlight rolloff, subtle depth blur, and locked focus — verified visually.",
            "arguments": []
        ],
        [
            "name": "low_light_rescue",
            "description": "Recovers a dark or backlit room cleanly without harsh noise or blown highlights, plus gives concrete desk-lighting tips.",
            "arguments": []
        ],
        [
            "name": "crisp_presentation_look",
            "description": "Bright, clean, neutral-white look optimized for executive video calls and screen-sharing presentations.",
            "arguments": []
        ]
    ]

    private static func buildPromptResponse(name: String, arguments: [String: Any]) -> [String: Any]? {
        let goalText: String
        switch name {
        case "studio_picture_director":
            let customGoal = (arguments["goal"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            goalText = customGoal.isEmpty ? "Natural Studio Call (balanced skin tones, clean exposure, natural contrast)" : customGoal
        case "podcast_cinema_look":
            goalText = "Warm Cinematic Podcast (warm flattering skin tones, gentle highlight rolloff, subtle vignette, optional light background blur)"
        case "low_light_rescue":
            goalText = "Low-Light Rescue (lift face shadows and exposure cleanly without blowing out highlights or oversaturating noise)"
        case "crisp_presentation_look":
            goalText = "Crisp Presentation (bright, clear facial visibility, neutral white balance, gentle sharpness)"
        default:
            return nil
        }

        let instruction = """
        Act as an expert studio cinematographer directing the user's live macOS camera in PrismCam Studio.
        Target look: \(goalText).

        Follow this exact closed-loop workflow:
        1. Call `prismcam_get_picture_state` and `prismcam_capture_snapshot` to inspect both the current settings and the live video image.
        2. Evaluate face exposure, backlighting, white balance/color cast, contrast, sharpness, focus stability, and camera framing.
        3. Call `prismcam_apply_picture_look` with subtle, natural, flattering adjustments (prefer realistic studio polish over extreme filters; set `lockAutoFocus: true` only if focus looks soft or unstable).
        4. Call `prismcam_capture_snapshot` a second time to visually verify your changes on the updated frame. If there is any residual tint, clipping, or darkness, do one quick refinement pass with `prismcam_apply_picture_look`.
        5. Finish with a concise 3-bullet summary of what you adjusted plus 2 practical real-world tips (lighting angle, backlight, or camera height) that would improve the shot even further.
        """

        return [
            "description": "PrismCam Studio AI Director workflow for \(goalText)",
            "messages": [
                [
                    "role": "user",
                    "content": [
                        "type": "text",
                        "text": instruction
                    ]
                ]
            ]
        ]
    }

    // MARK: - Tool Schemas & Helpers

    private static let toolDefinitions: [[String: Any]] = [
        [
            "name": "prismcam_capture_snapshot",
            "description": "Captures the current live video frame from PrismCam Studio as a JPEG image so you can visually inspect exposure, lighting, color cast, focus, and framing.",
            "inputSchema": [
                "type": "object",
                "properties": [:]
            ]
        ],
        [
            "name": "prismcam_get_picture_state",
            "description": "Returns the current PrismCam Studio color grading sliders, camera hardware settings, studio lighting, virtual background mode, and available scene presets.",
            "inputSchema": [
                "type": "object",
                "properties": [:]
            ]
        ],
        [
            "name": "prismcam_apply_picture_look",
            "description": "Applies strictly bounded visual color grading, studio lighting, background blur, or camera hardware focus/exposure adjustments to the active camera layer in PrismCam Studio. Always call prismcam_capture_snapshot afterwards to visually verify the result.",
            "inputSchema": [
                "type": "object",
                "properties": [
                    "exposure": ["type": "number", "description": "Exposure (-1.5 to 1.5, 0 neutral)"],
                    "brightness": ["type": "number", "description": "Brightness (-0.35 to 0.35, 0 neutral)"],
                    "contrast": ["type": "number", "description": "Contrast (0.6 to 1.5, 1.0 neutral)"],
                    "saturation": ["type": "number", "description": "Saturation (0.4 to 1.6, 1.0 neutral)"],
                    "gamma": ["type": "number", "description": "Midtone/shadow gamma (0.65 to 1.65, 1.0 neutral; >1.0 lifts shadows without clipping highlights)"],
                    "temperature": ["type": "number", "description": "White balance temperature shift (-0.85 to 0.85, 0 neutral; negative cooler, positive warmer)"],
                    "tint": ["type": "number", "description": "Green-magenta tint (-0.75 to 0.75, 0 neutral; negative removes green cast)"],
                    "sharpness": ["type": "number", "description": "Sharpness (0.0 to 1.2)"],
                    "vignette": ["type": "number", "description": "Subtle vignette (0.0 to 0.8)"],
                    "skinSmoothing": ["type": "number", "description": "Studio skin smoothing strength (0.0 to 0.75)"],
                    "backgroundBlurRadius": ["type": "number", "description": "AI background blur radius (0 to 28)"],
                    "lockAutoFocus": ["type": "boolean", "description": "Lock webcam autofocus to stop focus hunting"],
                    "summary": ["type": "string", "description": "Short summary of adjustments applied"],
                    "coachingTips": ["type": "array", "items": ["type": "string"], "description": "Short physical lighting or framing coaching tips"]
                ]
            ]
        ],
        [
            "name": "prismcam_switch_preset",
            "description": "Switches the active PrismCam Studio scene preset by name or UUID.",
            "inputSchema": [
                "type": "object",
                "properties": [
                    "preset": ["type": "string", "description": "Scene preset name or UUID"]
                ],
                "required": ["preset"]
            ]
        ]
    ]

    private static func parseContentLength(from headers: String) -> Int {
        for line in headers.components(separatedBy: "\r\n") {
            if line.lowercased().hasPrefix("content-length:") {
                let raw = line.dropFirst("content-length:".count).trimmingCharacters(in: .whitespaces)
                return max(0, Int(raw) ?? 0)
            }
        }
        return 0
    }

    private static func constantTimeEquals(_ lhs: String, _ rhs: String) -> Bool {
        let a = Array(lhs.utf8)
        let b = Array(rhs.utf8)
        guard a.count == b.count, !a.isEmpty else { return false }
        var diff: UInt8 = 0
        for i in 0..<a.count { diff |= a[i] ^ b[i] }
        return diff == 0
    }

    private static func jsonRPCResult(id: Any, result: Any) -> Data? {
        let obj: [String: Any] = ["jsonrpc": "2.0", "id": id, "result": result]
        return try? JSONSerialization.data(withJSONObject: obj, options: [.withoutEscapingSlashes])
    }

    private static func jsonRPCError(id: Any, code: Int, message: String) -> Data? {
        let obj: [String: Any] = ["jsonrpc": "2.0", "id": id, "error": ["code": code, "message": message]]
        return try? JSONSerialization.data(withJSONObject: obj, options: [.withoutEscapingSlashes])
    }

    private static func prettyJSONString(_ obj: Any) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]),
              let str = String(data: data, encoding: .utf8) else {
            return "{}"
        }
        return str
    }
}
