import Foundation
import CryptoKit
import Darwin
import Security
import PrismCamCore

/// Evaluated Apple code-signing trust level of a local process inspecting PrismCam Studio's MCP bridge.
public enum MCPClientSigningTrust: Sendable, Equatable {
    /// Signed by Apple as a macOS platform binary (`anchor apple`), carrying its verified signing identifier.
    case applePlatform(signingID: String)
    /// Signed with an Apple-anchored Developer ID / distribution certificate (`anchor apple generic` + Team ID).
    case developerID(signerName: String, teamID: String)
    /// Signed with an Apple-anchored certificate without a separate Team ID.
    case appleAnchoredOther(summary: String)
    /// Unsigned, ad-hoc signed, self-signed, modified, or unverifiable.
    case untrusted(reason: String)
}

/// Process metadata identifying a local MCP client requesting session approval.
/// Every field is derived directly by PrismCam Studio from the macOS kernel
/// (`LOCAL_PEERTOKEN`, `LOCAL_PEERPID`, `proc_pidinfo`, `proc_pidpath`, and explicit
/// Apple `SecRequirement` checks) — never from client-supplied JSON.
public struct MCPClientSessionInfo: Sendable, Equatable {
    public let sessionID: String
    public let clientName: String
    public let clientPath: String
    public let parentPID: Int32
    public let signingIdentity: String
    public let signingTrust: MCPClientSigningTrust
    public let isInsideAppBundle: Bool
    public let processChain: [String]
    public let bridgePeerPID: Int32
    public let bridgeStartSec: UInt64
    public let bridgeStartUsec: UInt64
    public let isKernelVerifiedPeer: Bool

    public init(
        sessionID: String,
        clientName: String,
        clientPath: String,
        parentPID: Int32,
        signingIdentity: String = "Unverified",
        signingTrust: MCPClientSigningTrust = .untrusted(reason: "Unverified"),
        isInsideAppBundle: Bool = false,
        processChain: [String] = [],
        bridgePeerPID: Int32 = 0,
        bridgeStartSec: UInt64 = 0,
        bridgeStartUsec: UInt64 = 0,
        isKernelVerifiedPeer: Bool = false
    ) {
        self.sessionID = sessionID
        self.clientName = clientName
        self.clientPath = clientPath
        self.parentPID = parentPID
        self.signingIdentity = signingIdentity
        self.signingTrust = signingTrust
        self.isInsideAppBundle = isInsideAppBundle
        self.processChain = processChain
        self.bridgePeerPID = bridgePeerPID
        self.bridgeStartSec = bridgeStartSec
        self.bridgeStartUsec = bridgeStartUsec
        self.isKernelVerifiedPeer = isKernelVerifiedPeer
    }
}

/// Opt-in, private Unix-domain-socket-only, Keychain-token-authenticated Model Context Protocol (MCP)
/// JSON-RPC 2.0 server built natively into PrismCam Studio (zero open TCP ports).
///
/// Enables normal Claude Desktop, Cursor, Windsurf, and Antigravity subscribers to let their AI
/// see their live camera frame, inspect picture/lighting state, apply strictly clamped visual &
/// hardware camera looks, and switch scenes — with zero API keys, zero CORS, zero third-party SDKs,
/// mutual kernel peer verification (`LOCAL_PEERTOKEN` + `SecRequirement`), and safe-by-default approval.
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

    private static let unixQueueKey = DispatchSpecificKey<UInt8>()
    private let unixQueue = DispatchQueue(label: "com.prismcam.mcp.unix", qos: .userInitiated)
    private let stateLock = NSLock()

    private var unixListenFD: Int32 = -1
    private var unixAcceptSource: DispatchSourceRead?
    private var livenessTimer: DispatchSourceTimer?
    private var unixBoundPath: String?
    private var activeUnixConnections: Int = 0
    private var serverGeneration: UInt64 = 0
    private var sessionGeneration: UInt64 = 0
    private var _unixSocketPath: String?
    private var _isRunning: Bool = false
    private var _activePort: UInt16?
    private var _accessToken: String = ""
    private var _lastError: String?
    private var _requestCount: UInt64 = 0
    private var handlers: ToolHandlers?
    private var approvedSessions: [String: MCPClientSessionInfo] = [:]
    private var deniedClientPaths: Set<String> = []
    private var isApprovalPromptInFlight: Bool = false
    private var lastApprovalPromptTime: CFAbsoluteTime = 0
    private var _activeClientSession: MCPClientSessionInfo?

    /// Minimum interval between interactive approval prompts (blocks alert-storm spam).
    public var approvalPromptRateLimitSeconds: CFAbsoluteTime = 5.0

    /// Invoked whenever the Unix socket listener transitions between ready and stopped/failed.
    public var onRunningStateChanged: (@Sendable (Bool) -> Void)?
    /// Optional per-session user approval hook. When set, every MCP session must be approved
    /// before any JSON-RPC tool call is executed.
    public var onApproveSession: (@Sendable (MCPClientSessionInfo) async -> Bool)?
    /// Invoked whenever the active approved MCP client session changes (or disconnects/exits).
    public var onActiveSessionChanged: (@Sendable (MCPClientSessionInfo?) -> Void)?
    /// Invoked on every authenticated MCP JSON-RPC request.
    public var onActivity: (@Sendable () -> Void)?

    public var isRunning: Bool { stateLock.withLock { _isRunning } }
    public var activePort: UInt16? { stateLock.withLock { _activePort } }
    public var activeUnixSocketPath: String? { stateLock.withLock { _unixSocketPath } }
    public var accessToken: String { stateLock.withLock { _accessToken } }
    public var lastError: String? { stateLock.withLock { _lastError } }
    public var requestCount: UInt64 { stateLock.withLock { _requestCount } }
    public var activeClientSession: MCPClientSessionInfo? { stateLock.withLock { _activeClientSession } }

    public var endpointURL: String? {
        stateLock.withLock {
            guard _isRunning, let sock = _unixSocketPath else { return nil }
            return "unix://\(sock)"
        }
    }

    public init() {
        unixQueue.setSpecific(key: Self.unixQueueKey, value: 1)
    }

    deinit {
        stop()
    }

    public func configure(handlers: ToolHandlers) {
        stateLock.withLock {
            self.handlers = handlers
        }
    }

    /// Returns the private per-user Unix domain socket path for `--mcp-bridge` (kept under the 104-byte `sun_path` limit).
    public static func defaultUnixSocketPath(port: UInt16 = defaultPort) -> String {
        let dir = (NSHomeDirectory() as NSString).appendingPathComponent("Library/Caches/dev.aimickyj.prismcam")
        let candidate = (dir as NSString).appendingPathComponent("mcp-\(port).sock")
        if candidate.utf8.count < 100 {
            return candidate
        }
        let fallbackDir = (NSTemporaryDirectory() as NSString).appendingPathComponent("prismcam-mcp")
        return (fallbackDir as NSString).appendingPathComponent("mcp-\(port).sock")
    }

    /// Starts the private `0600` Unix domain socket MCP bridge (zero open TCP ports).
    /// `port` selects the socket slot (`mcp-<port>.sock`) and HMAC channel binding (0 uses `defaultPort`).
    public func start(port: UInt16 = LocalMCPServer.defaultPort, accessToken: String? = nil, unixSocketPath: String? = nil) {
        stop()

        let token: String
        if let provided = accessToken?.trimmingCharacters(in: .whitespacesAndNewlines), provided.count >= 24 {
            token = provided
        } else {
            token = KeychainSecretStore.loadOrCreateMCPBridgeToken()
        }

        let effectivePort: UInt16 = (port == 0) ? Self.defaultPort : port
        let sockPath = unixSocketPath ?? Self.defaultUnixSocketPath(port: effectivePort)

        let generation: UInt64 = stateLock.withLock {
            serverGeneration &+= 1
            sessionGeneration &+= 1
            _accessToken = token
            _lastError = nil
            _isRunning = false
            _activePort = nil
            _unixSocketPath = nil
            return serverGeneration
        }

        let boundSock = startUnixSocketListener(at: sockPath)
        let (stillCurrent, callback) = stateLock.withLock { () -> (Bool, (@Sendable (Bool) -> Void)?) in
            guard self.serverGeneration == generation else { return (false, nil) }
            guard let boundSock else {
                self._isRunning = false
                self._activePort = nil
                self._unixSocketPath = nil
                self._lastError = "Failed to bind private Unix domain socket at \(sockPath)"
                return (true, self.onRunningStateChanged)
            }
            self._isRunning = true
            self._activePort = effectivePort
            self._unixSocketPath = boundSock
            self._lastError = nil
            return (true, self.onRunningStateChanged)
        }
        if !stillCurrent {
            stopUnixSocketListener()
            return
        }
        callback?(boundSock != nil)
    }

    public func stop() {
        // Advance generations first so any pending approval Task aborts immediately.
        stateLock.withLock {
            serverGeneration &+= 1
            sessionGeneration &+= 1
        }
        stopLivenessTimer()
        stopUnixSocketListener()
        let (runCb, sessionCb) = stateLock.withLock { () -> ((@Sendable (Bool) -> Void)?, (@Sendable (MCPClientSessionInfo?) -> Void)?) in
            _isRunning = false
            _activePort = nil
            _unixSocketPath = nil
            approvedSessions.removeAll()
            deniedClientPaths.removeAll()
            isApprovalPromptInFlight = false
            _activeClientSession = nil
            return (onRunningStateChanged, onActiveSessionChanged)
        }
        runCb?(false)
        sessionCb?(nil)
    }

    /// Revokes all currently approved MCP client sessions without clearing remembered Deny paths
    /// (turn Local AI Bridge off and back on to reset the Deny list).
    public func disconnectAllSessions() {
        stopLivenessTimer()
        let sessionCb = stateLock.withLock { () -> (@Sendable (MCPClientSessionInfo?) -> Void)? in
            sessionGeneration &+= 1
            approvedSessions.removeAll()
            _activeClientSession = nil
            return onActiveSessionChanged
        }
        sessionCb?(nil)
    }

    @discardableResult
    public func rotateToken() -> String {
        stopLivenessTimer()
        let newToken = KeychainSecretStore.rotateMCPBridgeToken()
        let sessionCb = stateLock.withLock { () -> (@Sendable (MCPClientSessionInfo?) -> Void)? in
            sessionGeneration &+= 1
            _accessToken = newToken
            approvedSessions.removeAll()
            deniedClientPaths.removeAll()
            _activeClientSession = nil
            return onActiveSessionChanged
        }
        sessionCb?(nil)
        return newToken
    }

    // MARK: - Bridge Process Liveness Tracking (Clears Session & Toolbar Pill When AI App Quits)

    /// Returns `true` iff `pid` is still alive AND its kernel process start timestamp matches
    /// `(startSec, startUsec)` — detecting exited bridges cleanly without PID-reuse confusion.
    public static func isProcessAlive(pid: Int32, startSec: UInt64, startUsec: UInt64) -> Bool {
        guard pid > 1 else { return false }
        var bsd = proc_bsdinfo()
        let expectedSize = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &bsd, expectedSize) == expectedSize else {
            return false
        }
        return bsd.pbi_start_tvsec == startSec && bsd.pbi_start_tvusec == startUsec
    }

    /// Prunes any approved session whose `--mcp-bridge` process has exited, updating the active
    /// toolbar indicator automatically without ever clearing `deniedClientPaths`.
    public func pruneExitedSessions() {
        let sessionsToCheck = stateLock.withLock { Array(approvedSessions.values) }
        guard !sessionsToCheck.isEmpty else {
            stopLivenessTimer()
            return
        }

        var deadIDs: [String] = []
        for s in sessionsToCheck {
            if !Self.isProcessAlive(pid: s.bridgePeerPID, startSec: s.bridgeStartSec, startUsec: s.bridgeStartUsec) {
                deadIDs.append(s.sessionID)
            }
        }
        guard !deadIDs.isEmpty else { return }

        let (stillHasSessions, changed, newActive, sessionCb) = stateLock.withLock { () -> (Bool, Bool, MCPClientSessionInfo?, (@Sendable (MCPClientSessionInfo?) -> Void)?) in
            for id in deadIDs {
                approvedSessions.removeValue(forKey: id)
            }
            var activeChanged = false
            if let activeID = _activeClientSession?.sessionID, approvedSessions[activeID] == nil {
                _activeClientSession = approvedSessions.values.first
                activeChanged = true
            }
            return (!approvedSessions.isEmpty, activeChanged, _activeClientSession, onActiveSessionChanged)
        }
        if !stillHasSessions {
            stopLivenessTimer()
        }
        if changed {
            sessionCb?(newActive)
        }
    }

    /// Executes a liveness prune directly on the internal timer queue (`unixQueue`), matching the
    /// exact execution context of the 30-second background liveness timer.
    public func pruneExitedSessionsOnTimerQueue() {
        if DispatchQueue.getSpecific(key: Self.unixQueueKey) != nil {
            pruneExitedSessions()
        } else {
            unixQueue.sync {
                self.pruneExitedSessions()
            }
        }
    }

    private func startLivenessTimerIfNeeded() {
        unixQueue.async { [weak self] in
            guard let self else { return }
            guard self.livenessTimer == nil else { return }
            let hasActive = self.stateLock.withLock { !self.approvedSessions.isEmpty && self._isRunning }
            guard hasActive else { return }
            let timer = DispatchSource.makeTimerSource(queue: self.unixQueue)
            timer.schedule(deadline: .now() + .seconds(30), repeating: .seconds(30), leeway: .seconds(2))
            timer.setEventHandler { [weak self] in
                self?.pruneExitedSessions()
            }
            self.livenessTimer = timer
            timer.resume()
        }
    }

    private func stopLivenessTimer() {
        if DispatchQueue.getSpecific(key: Self.unixQueueKey) != nil {
            livenessTimer?.cancel()
            livenessTimer = nil
        } else {
            unixQueue.sync {
                livenessTimer?.cancel()
                livenessTimer = nil
            }
        }
    }

    // MARK: - Kernel-Verified Unix Domain Socket Listener (`LOCAL_PEERTOKEN` + `LOCAL_PEERPID`)

    /// RAII wrapper ensuring accepted Unix client FDs are always closed exactly once
    /// and the active connection slot is always released — even if `LocalMCPServer` deallocates
    /// before an async approval or JSON-RPC task finishes.
    private final class UnixClientConnection: @unchecked Sendable {
        private let lock = NSLock()
        private var fd: Int32
        private var onRelease: (@Sendable () -> Void)?

        init(fd: Int32, onRelease: @escaping @Sendable () -> Void) {
            self.fd = fd
            self.onRelease = onRelease
        }

        deinit {
            closeWithoutResponse()
        }

        var rawFD: Int32 {
            lock.withLock { fd }
        }

        func writeHTTPAndClose(status: String, body: Data) {
            let (fdToClose, release) = lock.withLock { () -> (Int32, (@Sendable () -> Void)?) in
                let f = self.fd
                let r = self.onRelease
                self.fd = -1
                self.onRelease = nil
                return (f, r)
            }
            defer { release?() }
            guard fdToClose >= 0 else { return }
            LocalMCPServer.writeHTTPAndClose(fd: fdToClose, status: status, body: body)
        }

        func closeWithoutResponse() {
            let (fdToClose, release) = lock.withLock { () -> (Int32, (@Sendable () -> Void)?) in
                let f = self.fd
                let r = self.onRelease
                self.fd = -1
                self.onRelease = nil
                return (f, r)
            }
            if fdToClose >= 0 {
                Darwin.close(fdToClose)
            }
            release?()
        }
    }

    private func startUnixSocketListener(at path: String) -> String? {
        stopUnixSocketListener()
        guard path.utf8.count < 103 else { return nil }

        let parentDir = (path as NSString).deletingLastPathComponent
        try? FileManager.default.createDirectory(atPath: parentDir, withIntermediateDirectories: true)
        var dirSt = stat()
        guard lstat(parentDir, &dirSt) == 0,
              (dirSt.st_mode & S_IFMT) == S_IFDIR,
              dirSt.st_uid == geteuid() else {
            return nil
        }
        _ = chmod(parentDir, 0o700)

        // Remove stale socket safely: refuse symlinks or non-socket files
        var st = stat()
        if lstat(path, &st) == 0 {
            guard (st.st_mode & S_IFMT) == S_IFSOCK else { return nil }
            _ = unlink(path)
        }

        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        var nosig: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &nosig, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        withUnsafeMutableBytes(of: &addr.sun_path) { rawBuf in
            for i in 0..<min(bytes.count, rawBuf.count - 1) {
                rawBuf[i] = bytes[i]
            }
            rawBuf[min(bytes.count, rawBuf.count - 1)] = 0
        }
        addr.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)

        let bindOK = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) == 0
            }
        }
        guard bindOK else {
            Darwin.close(fd)
            return nil
        }
        _ = chmod(path, 0o600)

        guard Darwin.listen(fd, Int32(Self.maxConnections)) == 0 else {
            Darwin.close(fd)
            _ = unlink(path)
            return nil
        }
        _ = fcntl(fd, F_SETFL, O_NONBLOCK)

        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: unixQueue)
        source.setEventHandler { [weak self] in
            self?.acceptPendingUnixConnections(listenFD: fd)
        }
        source.setCancelHandler {
            Darwin.close(fd)
        }

        unixQueue.sync {
            self.unixListenFD = fd
            self.unixAcceptSource = source
            self.unixBoundPath = path
        }
        source.resume()
        return path
    }

    private func stopUnixSocketListener() {
        var boundPathToUnlink: String?
        unixQueue.sync {
            unixAcceptSource?.cancel()
            unixAcceptSource = nil
            unixListenFD = -1
            boundPathToUnlink = unixBoundPath
            unixBoundPath = nil
        }
        if let oldPath = boundPathToUnlink {
            var st = stat()
            if lstat(oldPath, &st) == 0 && (st.st_mode & S_IFMT) == S_IFSOCK {
                _ = unlink(oldPath)
            }
        }
    }

    private func acceptPendingUnixConnections(listenFD: Int32) {
        while true {
            let clientFD = Darwin.accept(listenFD, nil, nil)
            if clientFD < 0 { break }

            // Enforce concurrent Unix connection cap (prevents local DoS / SecCode CPU exhaustion)
            let slotAcquired: Bool = stateLock.withLock {
                if activeUnixConnections >= Self.maxConnections {
                    return false
                }
                activeUnixConnections += 1
                return true
            }
            if !slotAcquired {
                Darwin.close(clientFD)
                continue
            }

            // CRITICAL on macOS/XNU: Darwin.accept() inherits O_NONBLOCK from listenFD.
            // Clear O_NONBLOCK immediately so blocking SO_RCVTIMEO/SO_SNDTIMEO apply and responses > 8 KB
            // (such as base64 JPEG snapshots) never truncate on EAGAIN!
            let flags = fcntl(clientFD, F_GETFL, 0)
            if flags >= 0 && (flags & O_NONBLOCK) != 0 {
                _ = fcntl(clientFD, F_SETFL, flags & ~O_NONBLOCK)
            }
            var nosig: Int32 = 1
            _ = setsockopt(clientFD, SOL_SOCKET, SO_NOSIGPIPE, &nosig, socklen_t(MemoryLayout<Int32>.size))
            var rcvTV = timeval(tv_sec: 5, tv_usec: 0)
            _ = setsockopt(clientFD, SOL_SOCKET, SO_RCVTIMEO, &rcvTV, socklen_t(MemoryLayout<timeval>.size))
            var sndTV = timeval(tv_sec: 10, tv_usec: 0)
            _ = setsockopt(clientFD, SOL_SOCKET, SO_SNDTIMEO, &sndTV, socklen_t(MemoryLayout<timeval>.size))

            let clientConn = UnixClientConnection(fd: clientFD) { [weak self] in
                self?.stateLock.withLock {
                    if let s = self, s.activeUnixConnections > 0 {
                        s.activeUnixConnections -= 1
                    }
                }
            }

            // Read peer PID and audit token straight from the macOS kernel before trusting any bytes
            var peerPID: pid_t = 0
            var pidLen = socklen_t(MemoryLayout<pid_t>.size)
            let gotPID = getsockopt(clientFD, 0, LOCAL_PEERPID, &peerPID, &pidLen) == 0

            var auditToken = audit_token_t()
            var tokLen = socklen_t(MemoryLayout<audit_token_t>.size)
            let gotTok = getsockopt(clientFD, 0, LOCAL_PEERTOKEN, &auditToken, &tokLen) == 0

            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                guard let self else {
                    clientConn.writeHTTPAndClose(status: "503 Service Unavailable", body: Data("{\"error\":\"Server stopped\"}".utf8))
                    return
                }
                guard gotPID, gotTok, Self.verifyBridgePeerSignature(auditToken: auditToken, peerPID: peerPID) else {
                    clientConn.writeHTTPAndClose(status: "403 Forbidden", body: Data("{\"error\":\"Unauthorized Unix socket peer\"}".utf8))
                    return
                }
                guard let kernelParent = Self.inspectParentProcess(ofPeerPID: peerPID) else {
                    clientConn.writeHTTPAndClose(status: "403 Forbidden", body: Data("{\"error\":\"Orphaned or unverifiable parent process\"}".utf8))
                    return
                }
                self.handleUnixClient(
                    connection: clientConn,
                    initialPeerPID: peerPID,
                    initialAuditToken: auditToken,
                    kernelParent: kernelParent
                )
            }
        }
    }

    private static func auditTokensEqual(_ a: audit_token_t, _ b: audit_token_t) -> Bool {
        a.val.0 == b.val.0 && a.val.1 == b.val.1 &&
        a.val.2 == b.val.2 && a.val.3 == b.val.3 &&
        a.val.4 == b.val.4 && a.val.5 == b.val.5 &&
        a.val.6 == b.val.6 && a.val.7 == b.val.7
    }

    private func handleUnixClient(
        connection: UnixClientConnection,
        initialPeerPID: pid_t,
        initialAuditToken: audit_token_t,
        kernelParent: InspectedParentChain
    ) {
        let fd = connection.rawFD
        guard let (headerText, bodyData) = Self.readHTTPRequest(from: fd, maxBytes: Self.maxRequestBytes) else {
            connection.writeHTTPAndClose(status: "400 Bad Request", body: Data("{\"error\":\"Malformed request\"}".utf8))
            return
        }

        // Post-recv `LOCAL_PEERTOKEN` + `LOCAL_PEERPID` re-verification:
        // On XNU, `LOCAL_PEERTOKEN` tracks the peer socket's `last_pid` (updated on send/recv).
        // Re-checking AFTER reading the request guarantees the actual sender of those bytes
        // matches the verified peer observed at accept() — closing FD-passing/exec races.
        var postPID: pid_t = 0
        var pidLen = socklen_t(MemoryLayout<pid_t>.size)
        var postToken = audit_token_t()
        var tokLen = socklen_t(MemoryLayout<audit_token_t>.size)
        guard getsockopt(fd, 0, LOCAL_PEERPID, &postPID, &pidLen) == 0,
              getsockopt(fd, 0, LOCAL_PEERTOKEN, &postToken, &tokLen) == 0,
              postPID == initialPeerPID,
              Self.auditTokensEqual(postToken, initialAuditToken),
              Self.verifyBridgePeerSignature(auditToken: postToken, peerPID: postPID) else {
            connection.writeHTTPAndClose(status: "403 Forbidden", body: Data("{\"error\":\"Unix socket peer changed during request\"}".utf8))
            return
        }

        processParsedHTTPRequest(
            headerText: headerText,
            bodyData: bodyData,
            kernelPeerParent: kernelParent
        ) { status, body in
            connection.writeHTTPAndClose(status: status, body: body)
        }
    }

    private static func readHTTPRequest(from fd: Int32, maxBytes: Int) -> (String, Data)? {
        guard fd >= 0 else { return nil }
        var acc = Data()
        var buf = [UInt8](repeating: 0, count: 8192)
        let sep = Data("\r\n\r\n".utf8)
        let deadline = CFAbsoluteTimeGetCurrent() + 5.0

        while acc.count <= maxBytes {
            if let headerEnd = acc.range(of: sep) {
                let headerData = acc.subdata(in: 0..<headerEnd.lowerBound)
                let bodyStart = headerEnd.upperBound
                let headerText = String(data: headerData, encoding: .utf8) ?? ""
                guard let contentLength = parseRequestContentLength(from: headerText),
                      contentLength >= 0,
                      contentLength <= maxBytes,
                      bodyStart <= maxBytes - contentLength else {
                    return nil
                }
                if acc.count - bodyStart >= contentLength {
                    return (headerText, acc.subdata(in: bodyStart..<(bodyStart + contentLength)))
                }
            }
            if CFAbsoluteTimeGetCurrent() > deadline {
                return nil
            }
            let n = Darwin.recv(fd, &buf, buf.count, 0)
            if n < 0 {
                if errno == EINTR { continue }
                break
            }
            if n == 0 { break }
            acc.append(buf, count: n)
        }
        if acc.count <= maxBytes, let headerEnd = acc.range(of: sep) {
            let headerData = acc.subdata(in: 0..<headerEnd.lowerBound)
            let bodyStart = headerEnd.upperBound
            let headerText = String(data: headerData, encoding: .utf8) ?? ""
            guard let contentLength = parseRequestContentLength(from: headerText),
                  contentLength >= 0,
                  contentLength <= maxBytes,
                  bodyStart <= maxBytes - contentLength else {
                return nil
            }
            if acc.count - bodyStart >= contentLength {
                return (headerText, acc.subdata(in: bodyStart..<(bodyStart + contentLength)))
            }
        }
        return nil
    }

    private static func writeHTTPAndClose(fd: Int32, status: String, body: Data) {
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
        response.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var sent = 0
            while sent < response.count {
                let n = Darwin.send(fd, base.advanced(by: sent), response.count - sent, 0)
                if n < 0 {
                    if errno == EINTR { continue }
                    break
                }
                if n == 0 { break }
                sent += n
            }
        }
        Darwin.close(fd)
    }

    // MARK: - Kernel Peer & Parent Code-Signing Inspection

    private static let selfCodeIdentity: (teamID: String?, signingID: String?, executablePath: String) = {
        var pathBuf = [CChar](repeating: 0, count: 4096)
        let len = proc_pidpath(getpid(), &pathBuf, UInt32(pathBuf.count))
        let execPath = (len > 0) ? String(cString: pathBuf) : (Bundle.main.executablePath ?? "")

        var selfCode: SecCode?
        guard SecCodeCopySelf([], &selfCode) == errSecSuccess, let code = selfCode else {
            return (nil, nil, execPath)
        }
        var staticCode: SecStaticCode?
        guard SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let sCode = staticCode else {
            return (nil, nil, execPath)
        }
        var infoCF: CFDictionary?
        guard SecCodeCopySigningInformation(sCode, SecCSFlags(rawValue: kSecCSSigningInformation), &infoCF) == errSecSuccess,
              let info = infoCF as? [String: Any] else {
            return (nil, nil, execPath)
        }
        let team = (info[kSecCodeInfoTeamIdentifier as String] as? String).flatMap { $0.isEmpty ? nil : $0 }
        let sid = (info[kSecCodeInfoIdentifier as String] as? String).flatMap { $0.isEmpty ? nil : $0 }
        return (team, sid, execPath)
    }()

    /// Verifies that the peer connected over the Unix domain socket is PrismCam Studio's own signed binary
    /// running under the same effective UID (strict Apple `SecRequirement` + Team ID + signing ID when signed,
    /// or exact executable path + EUID in unsigned local dev/test builds).
    public static func verifyBridgePeerSignature(auditToken: audit_token_t, peerPID: pid_t) -> Bool {
        // Strictly require valid peer PID (> 1), matching audit-token PID, and matching effective UID
        guard peerPID > 1,
              uid_t(auditToken.val.1) == geteuid(),
              pid_t(bitPattern: auditToken.val.5) == peerPID else {
            return false
        }

        var tokenCopy = auditToken
        let tokenData = Data(bytes: &tokenCopy, count: MemoryLayout<audit_token_t>.size)

        if let expectedTeam = selfCodeIdentity.teamID {
            guard let expectedSID = selfCodeIdentity.signingID,
                  !expectedTeam.isEmpty, !expectedSID.isEmpty,
                  expectedTeam.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) }),
                  expectedSID.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "." || $0 == "-" || $0 == "_") }) else {
                return false
            }
            let reqStr = "anchor apple generic and identifier \"\(expectedSID)\" and certificate leaf[subject.OU] = \"\(expectedTeam)\""
            var req: SecRequirement?
            guard SecRequirementCreateWithString(reqStr as CFString, [], &req) == errSecSuccess,
                  let requirement = req else {
                return false
            }
            let attrs: [String: Any] = [kSecGuestAttributeAudit as String: tokenData]
            var peerCode: SecCode?
            guard SecCodeCopyGuestWithAttributes(nil, attrs as CFDictionary, [], &peerCode) == errSecSuccess,
                  let code = peerCode,
                  SecCodeCheckValidity(code, [], requirement) == errSecSuccess else {
                return false
            }
            var staticCode: SecStaticCode?
            guard SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let sCode = staticCode else {
                return false
            }
            var infoCF: CFDictionary?
            guard SecCodeCopySigningInformation(sCode, SecCSFlags(rawValue: kSecCSSigningInformation), &infoCF) == errSecSuccess,
                  let info = infoCF as? [String: Any],
                  let peerTeam = info[kSecCodeInfoTeamIdentifier as String] as? String,
                  let peerSID = info[kSecCodeInfoIdentifier as String] as? String,
                  peerTeam == expectedTeam,
                  peerSID == expectedSID else {
                return false
            }
            return true
        }

        // Unsigned local dev / SwiftPM test build: require exact same binary path and same EUID
        guard !selfCodeIdentity.executablePath.isEmpty else { return false }
        var peerBuf = [CChar](repeating: 0, count: 4096)
        let peerLen = proc_pidpath(peerPID, &peerBuf, UInt32(peerBuf.count))
        guard peerLen > 0 else { return false }
        let peerPath = String(cString: peerBuf)
        return peerPath == selfCodeIdentity.executablePath
    }

    /// Result of walking the macOS process ancestry above the connecting `--mcp-bridge` peer.
    public struct InspectedParentChain: Sendable, Equatable {
        public let pid: Int32
        public let name: String
        public let path: String
        public let signingIdentity: String
        public let signingTrust: MCPClientSigningTrust
        public let isInsideAppBundle: Bool
        public let processChain: [String]
        public let bridgePeerPID: Int32
        public let bridgeStartSec: UInt64
        public let bridgeStartUsec: UInt64
    }

    private static let scriptInterpreterPrefixes: [String] = [
        "sh", "bash", "zsh", "dash", "csh", "tcsh", "fish", "ksh",
        "env", "osascript", "nohup", "xargs", "script", "caffeinate",
        "nice", "time", "timeout", "python", "perl", "ruby", "node", "deno", "bun", "php"
    ]

    private static func isScriptOrLauncherWrapper(executablePath: String) -> Bool {
        let base = URL(fileURLWithPath: executablePath).lastPathComponent.lowercased()
        for prefix in scriptInterpreterPrefixes {
            if base == prefix || base.hasPrefix(prefix + "3") || base.hasPrefix(prefix + "2") || base.hasPrefix(prefix + ".") {
                return true
            }
        }
        return false
    }

    /// Walks the kernel process table (`proc_pidinfo(PROC_PIDTBSDINFO)`) upward from the verified bridge peer PID
    /// past Apple platform utilities and script interpreters until reaching an `.app` bundle (or an untrusted/non-wrapper
    /// binary), recording the entire ancestry chain and evaluating every hop's Apple code-signing trust anchor.
    /// Returns `nil` (rejecting with 403) if the parent cannot be resolved or was reparented to PID 1 (`launchd`).
    public static func inspectParentProcess(ofPeerPID peerPID: pid_t) -> InspectedParentChain? {
        guard peerPID > 1 else { return nil }
        var peerBsd = proc_bsdinfo()
        let expectedSize = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(peerPID, PROC_PIDTBSDINFO, 0, &peerBsd, expectedSize) == expectedSize else { return nil }
        let bridgeStartSec = peerBsd.pbi_start_tvsec
        let bridgeStartUsec = peerBsd.pbi_start_tvusec

        let immediateParentPID = pid_t(peerBsd.pbi_ppid)
        // Reject PID 0/1 (orphaned or double-forked processes reparented to launchd)
        guard immediateParentPID > 1 else { return nil }

        struct Hop {
            let pid: pid_t
            let name: String
            let path: String
            let trust: MCPClientSigningTrust
            let sigText: String
            let isAppBundle: Bool
        }

        var hops: [Hop] = []
        var visited: Set<pid_t> = [peerPID]
        var curPID = immediateParentPID
        let maxHops = 10

        while hops.count < maxHops && curPID > 1 && !visited.contains(curPID) {
            visited.insert(curPID)
            var pathBuf = [CChar](repeating: 0, count: 4096)
            let len = proc_pidpath(curPID, &pathBuf, UInt32(pathBuf.count))
            guard len > 0 else { break }
            let path = String(cString: pathBuf)
            if path == "/sbin/launchd" { break }

            let name = friendlyAppName(fromExecutablePath: path)
            let (trust, sigText) = inspectCodeSigningDetails(pid: curPID)
            let isApplePlatform: Bool = {
                if case .applePlatform = trust { return true }
                return false
            }()
            let isWrapper = isScriptOrLauncherWrapper(executablePath: path)
            // Never treat a script/shell wrapper as an `.app` stopping point (even if copied into
            // `/tmp/Claude.app/Contents/MacOS/sh`), and for Apple platform binaries only recognize
            // SIP-protected macOS system app bundle roots (`/System/Applications/`, `/System/Library/`).
            let isAppBundle: Bool
            if isWrapper {
                isAppBundle = false
            } else if isApplePlatform {
                isAppBundle = path.contains(".app/Contents/") && (
                    path.hasPrefix("/System/Applications/") ||
                    path.hasPrefix("/System/Library/")
                )
            } else {
                isAppBundle = path.contains(".app/Contents/")
            }
            let hop = Hop(pid: curPID, name: name, path: path, trust: trust, sigText: sigText, isAppBundle: isAppBundle)
            hops.append(hop)

            // Stop once we reach a real `.app` bundle
            if isAppBundle {
                break
            }

            // Only keep walking upward through Apple Platform Binaries (e.g. /bin/sh, /usr/bin/xargs,
            // /usr/bin/caffeinate, /usr/bin/python3) or known script interpreters; stop immediately on
            // any untrusted/custom binary so an unsigned launcher is never hidden behind Terminal.app.
            let shouldContinueWalk = isApplePlatform || isWrapper
            guard shouldContinueWalk else {
                break
            }

            var curBsd = proc_bsdinfo()
            guard proc_pidinfo(curPID, PROC_PIDTBSDINFO, 0, &curBsd, expectedSize) == expectedSize else {
                break
            }
            let nextPID = pid_t(curBsd.pbi_ppid)
            guard nextPID > 1 else {
                // Direct parent was a shell/wrapper whose own parent was PID 1 (double-forked shell wrapper) -> reject!
                return nil
            }
            curPID = nextPID
        }

        guard let attributed = hops.last else { return nil }

        let chainLines = hops.map { hop in
            "\(hop.name) (PID \(hop.pid)) · \(hop.path) [\(hop.sigText)]"
        }

        // If any intermediate hop in the chain was untrusted (e.g. an ad-hoc script runtime),
        // propagate untrusted status so the approval alert displays a critical warning.
        var effectiveTrust = attributed.trust
        var effectiveSig = attributed.sigText
        if hops.count > 1, let untrustedHop = hops.first(where: {
            if case .untrusted = $0.trust { return true }
            return false
        }), case .untrusted(let reason) = untrustedHop.trust {
            effectiveTrust = .untrusted(reason: "Intermediate launcher '\(untrustedHop.name)' is \(reason)")
            effectiveSig = "\(attributed.sigText) (via untrusted \(untrustedHop.name): \(reason))"
        }

        // Build deny-cache key from the attributed launcher path (and full chain when wrapped)
        let effectivePath = hops.count == 1
            ? attributed.path
            : hops.reversed().map(\.path).joined(separator: " -> ")
        let displayName = hops.count == 1
            ? attributed.name
            : "\(attributed.name) (via \(hops.first!.name))"

        return InspectedParentChain(
            pid: Int32(attributed.pid),
            name: displayName,
            path: effectivePath,
            signingIdentity: effectiveSig,
            signingTrust: effectiveTrust,
            isInsideAppBundle: attributed.isAppBundle,
            processChain: chainLines,
            bridgePeerPID: Int32(peerPID),
            bridgeStartSec: bridgeStartSec,
            bridgeStartUsec: bridgeStartUsec
        )
    }

    /// Strips standard Apple certificate prefixes ("Developer ID Application: ", "Apple Distribution: ", etc.)
    /// and trailing " (TEAMID)" suffixes to surface a concise, verified signer organization name.
    public static func cleanSignerOrganization(fromCertSummary summary: String) -> String {
        var s = summary.trimmingCharacters(in: .whitespacesAndNewlines)
        for prefix in [
            "Developer ID Application: ",
            "Apple Distribution: ",
            "Apple Development: ",
            "Mac Developer: ",
            "3rd Party Mac Developer Application: "
        ] {
            if s.hasPrefix(prefix) {
                s = String(s.dropFirst(prefix.count))
                break
            }
        }
        if let openParen = s.lastIndex(of: "("), s.hasSuffix(")") {
            let inner = s[s.index(after: openParen)..<s.index(before: s.endIndex)]
            if inner.count == 10 && inner.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) }) {
                s = String(s[..<openParen]).trimmingCharacters(in: .whitespaces)
            }
        }
        return s.isEmpty ? summary : s
    }

    /// Computes a safe, anti-spoofing headline and alert severity for the native MCP approval dialog.
    /// The headline is built from the **verified Apple code signer** — never from an arbitrary folder name
    /// like `~/Downloads/Claude.app`. Unsigned, ad-hoc, invalid, or non-`.app` launchers trigger a `.critical` warning.
    public static func approvalDialogPresentation(for info: MCPClientSessionInfo) -> (headline: String, isCritical: Bool) {
        guard info.isKernelVerifiedPeer else {
            return ("Warning: Allow an unverified client to control PrismCam Studio?", true)
        }
        switch info.signingTrust {
        case .developerID(let signerName, _):
            if info.isInsideAppBundle {
                return ("Allow app signed by \"\(signerName)\" to control PrismCam Studio?", false)
            }
            return ("Warning: Allow a command-line tool signed by \"\(signerName)\" (outside an app bundle) to control PrismCam Studio?", true)
        case .applePlatform(let signingID):
            let verifiedLabel = signingID.isEmpty ? "Apple Platform Binary" : signingID
            if info.isInsideAppBundle {
                return ("Allow Apple system app (\(verifiedLabel)) to control PrismCam Studio?", false)
            }
            return ("Warning: Allow an Apple command-line tool (\(verifiedLabel), outside a system app bundle) to control PrismCam Studio?", true)
        case .appleAnchoredOther(let summary):
            if info.isInsideAppBundle {
                return ("Allow Apple-signed app (\(summary)) to control PrismCam Studio?", false)
            }
            return ("Warning: Allow an unbundled binary (\(summary)) to control PrismCam Studio?", true)
        case .untrusted:
            return ("Warning: Allow an UNSIGNED or UNVERIFIED program to control PrismCam Studio?", true)
        }
    }

    /// Evaluates a process's macOS code signature using explicit Apple `SecRequirement` trust anchors
    /// (`anchor apple` for Apple Platform Binaries, `anchor apple generic` for Developer ID / Mac App Store).
    public static func inspectCodeSigningDetails(pid: pid_t) -> (trust: MCPClientSigningTrust, description: String) {
        guard pid > 1 else {
            return (.untrusted(reason: "invalid PID"), "Rejected / invalid PID")
        }
        let attrs: [String: Any] = [kSecGuestAttributePid as String: NSNumber(value: pid)]
        var guestCode: SecCode?
        guard SecCodeCopyGuestWithAttributes(nil, attrs as CFDictionary, [], &guestCode) == errSecSuccess,
              let code = guestCode else {
            return (.untrusted(reason: "signature unreadable"), "Unable to verify signature")
        }
        guard SecCodeCheckValidity(code, [], nil) == errSecSuccess else {
            return (.untrusted(reason: "invalid or modified signature"), "Invalid or modified signature")
        }

        var appleReq: SecRequirement?
        var devIDReq: SecRequirement?
        let isAppleAnchored: Bool = {
            guard SecRequirementCreateWithString("anchor apple" as CFString, [], &appleReq) == errSecSuccess,
                  let req = appleReq else { return false }
            return SecCodeCheckValidity(code, [], req) == errSecSuccess
        }()
        let isAppleGenericAnchored: Bool = {
            if isAppleAnchored { return true }
            guard SecRequirementCreateWithString("anchor apple generic" as CFString, [], &devIDReq) == errSecSuccess,
                  let req = devIDReq else { return false }
            return SecCodeCheckValidity(code, [], req) == errSecSuccess
        }()

        var staticCode: SecStaticCode?
        guard SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let sCode = staticCode else {
            return (.untrusted(reason: "unsigned / ad-hoc"), "Unsigned / Ad-hoc (not Apple or Developer ID signed)")
        }
        var infoCF: CFDictionary?
        guard SecCodeCopySigningInformation(sCode, SecCSFlags(rawValue: kSecCSSigningInformation), &infoCF) == errSecSuccess,
              let info = infoCF as? [String: Any] else {
            return (.untrusted(reason: "unsigned / ad-hoc"), "Unsigned / Ad-hoc (not Apple or Developer ID signed)")
        }
        let teamID = (info[kSecCodeInfoTeamIdentifier as String] as? String) ?? ""
        let signingID = (info[kSecCodeInfoIdentifier as String] as? String) ?? ""
        var certSummary = ""
        if let certs = info[kSecCodeInfoCertificates as String] as? [SecCertificate], let leaf = certs.first {
            certSummary = (SecCertificateCopySubjectSummary(leaf) as String?) ?? ""
        }

        if isAppleAnchored {
            let desc = signingID.isEmpty ? "Apple Platform Binary" : "Apple Platform Binary (\(signingID))"
            return (.applePlatform(signingID: signingID), desc)
        }
        if isAppleGenericAnchored {
            if !teamID.isEmpty {
                let signerOrg = certSummary.isEmpty ? signingID : cleanSignerOrganization(fromCertSummary: certSummary)
                let desc = certSummary.isEmpty
                    ? "Apple-Anchored Signed: \(signingID) (Team \(teamID))"
                    : "\(certSummary) (Team \(teamID))"
                return (.developerID(signerName: signerOrg, teamID: teamID), desc)
            }
            if !certSummary.isEmpty {
                return (.appleAnchoredOther(summary: certSummary), "Apple-Anchored Signed: \(certSummary)")
            }
            return (.appleAnchoredOther(summary: signingID), "Apple-Anchored Signed (\(signingID))")
        }
        return (.untrusted(reason: "unsigned / ad-hoc"), "Unsigned / Ad-hoc (not Apple or Developer ID signed)")
    }

    /// Convenience description string for a process's Apple code-signing identity.
    public static func inspectCodeSigningIdentity(pid: pid_t) -> String {
        inspectCodeSigningDetails(pid: pid).description
    }

    // MARK: - HTTP + JSON-RPC 2.0 Handling (Private Unix Socket Only — Zero Open TCP Ports)

    private func processParsedHTTPRequest(
        headerText: String,
        bodyData: Data,
        kernelPeerParent: InspectedParentChain,
        respond: @escaping @Sendable (String, Data) -> Void
    ) {
        let lines = headerText.components(separatedBy: "\r\n")
        guard let requestLine = lines.first else {
            respond("400 Bad Request", Data())
            return
        }
        let parts = requestLine.split(separator: " ")
        guard parts.count >= 2 else {
            respond("400 Bad Request", Data())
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

        // Strict Host header validation (defense-in-depth even over Unix socket)
        let hostHeader = (headers["host"] ?? "").lowercased()
        let hostOnly = hostHeader.split(separator: ":").first.map(String.init) ?? ""
        guard hostOnly == "127.0.0.1" || hostOnly == "localhost" || hostOnly == "[::1]" else {
            respond("403 Forbidden", Data("{\"error\":\"Forbidden host\"}".utf8))
            return
        }

        let (expectedToken, listeningPort) = stateLock.withLock { (_accessToken, _activePort ?? Self.defaultPort) }

        // Mutual server-identity challenge-response handshake (`GET /prismcam-handshake?nonce=<hex>`):
        // Served strictly over the private Unix domain socket and bound to `"prismcam-mcp-unix:<port>:<nonce>"`.
        if method == "GET", path.hasPrefix("/prismcam-handshake") {
            let nonce = Self.extractQueryParam("nonce", from: path)
            guard nonce.count >= 16, nonce.count <= 128,
                  nonce.allSatisfy({ $0.isHexDigit }) else {
                respond("400 Bad Request", Data("{\"error\":\"Invalid nonce\"}".utf8))
                return
            }
            let proof = Self.computeHandshakeProof(port: listeningPort, nonce: nonce, token: expectedToken, transport: "unix")
            let body = Data("{\"server\":\"prismcam-studio\",\"transport\":\"unix\",\"port\":\(listeningPort),\"proof\":\"\(proof)\"}".utf8)
            respond("200 OK", body)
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
            respond("401 Unauthorized", Data("{\"error\":\"Unauthorized\"}".utf8))
            return
        }

        // Session registration (`POST /prismcam-session`):
        // Client-supplied name/path/PID fields are NEVER trusted; every metadata field comes
        // from PrismCam's own kernel process-chain & Apple SecRequirement inspection.
        if method == "POST", path == "/prismcam-session" {
            let obj = (try? JSONSerialization.jsonObject(with: bodyData) as? [String: Any]) ?? [:]
            let rawSessionID = (obj["sessionID"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard rawSessionID.count >= 16, rawSessionID.count <= 128,
                  rawSessionID.allSatisfy({ $0.isHexDigit || $0 == "-" || $0 == "_" }) else {
                respond("400 Bad Request", Data("{\"error\":\"Invalid sessionID\"}".utf8))
                return
            }
            let info = MCPClientSessionInfo(
                sessionID: rawSessionID,
                clientName: kernelPeerParent.name,
                clientPath: kernelPeerParent.path,
                parentPID: kernelPeerParent.pid,
                signingIdentity: kernelPeerParent.signingIdentity,
                signingTrust: kernelPeerParent.signingTrust,
                isInsideAppBundle: kernelPeerParent.isInsideAppBundle,
                processChain: kernelPeerParent.processChain,
                bridgePeerPID: kernelPeerParent.bridgePeerPID,
                bridgeStartSec: kernelPeerParent.bridgeStartSec,
                bridgeStartUsec: kernelPeerParent.bridgeStartUsec,
                isKernelVerifiedPeer: true
            )

            enum RegDecision {
                case alreadyApproved
                case deniedByPath
                case busyOrRateLimited
                case prompt(hook: (@Sendable (MCPClientSessionInfo) async -> Bool)?, generation: UInt64)
            }
            let now = CFAbsoluteTimeGetCurrent()
            let decision: RegDecision = stateLock.withLock {
                if let existing = approvedSessions[rawSessionID],
                   existing.clientPath == info.clientPath,
                   existing.bridgePeerPID == info.bridgePeerPID,
                   existing.bridgeStartSec == info.bridgeStartSec,
                   existing.bridgeStartUsec == info.bridgeStartUsec {
                    return .alreadyApproved
                }
                if deniedClientPaths.contains(info.clientPath) { return .deniedByPath }
                guard let hook = onApproveSession else { return .prompt(hook: nil, generation: sessionGeneration) }
                if isApprovalPromptInFlight { return .busyOrRateLimited }
                if approvalPromptRateLimitSeconds > 0 && lastApprovalPromptTime > 0 && (now - lastApprovalPromptTime) < approvalPromptRateLimitSeconds {
                    return .busyOrRateLimited
                }
                isApprovalPromptInFlight = true
                lastApprovalPromptTime = now
                return .prompt(hook: hook, generation: sessionGeneration)
            }

            switch decision {
            case .alreadyApproved:
                respond("200 OK", Data("{\"approved\":true}".utf8))
                return
            case .deniedByPath:
                respond("403 Forbidden", Data("{\"approved\":false,\"error\":\"Client path denied for this session\"}".utf8))
                return
            case .busyOrRateLimited:
                respond("429 Too Many Requests", Data("{\"approved\":false,\"error\":\"Approval prompt busy or rate-limited\"}".utf8))
                return
            case .prompt(let hook, let gen):
                Task { [weak self] in
                    guard let self else {
                        respond("503 Service Unavailable", Data("{\"approved\":false,\"error\":\"Server stopped\"}".utf8))
                        return
                    }
                    let didPrompt = (hook != nil)
                    defer {
                        if didPrompt {
                            self.stateLock.withLock {
                                self.isApprovalPromptInFlight = false
                                self.lastApprovalPromptTime = CFAbsoluteTimeGetCurrent()
                            }
                        }
                    }
                    let allowed: Bool
                    if let hook {
                        allowed = await hook(info)
                    } else {
                        allowed = true
                    }
                    let (stillValid, activeCb, activityCb) = self.stateLock.withLock { () -> (Bool, (@Sendable (MCPClientSessionInfo?) -> Void)?, (@Sendable () -> Void)?) in
                        guard self.sessionGeneration == gen, self._isRunning else {
                            return (false, nil, nil)
                        }
                        if allowed {
                            self.approvedSessions[rawSessionID] = info
                            self._activeClientSession = info
                            return (true, self.onActiveSessionChanged, self.onActivity)
                        } else {
                            self.deniedClientPaths.insert(info.clientPath)
                            return (true, nil, nil)
                        }
                    }
                    guard stillValid else {
                        respond("403 Forbidden", Data("{\"approved\":false,\"error\":\"Session invalidated while awaiting approval\"}".utf8))
                        return
                    }
                    if allowed {
                        self.startLivenessTimerIfNeeded()
                        activeCb?(info)
                        activityCb?()
                        respond("200 OK", Data("{\"approved\":true}".utf8))
                    } else {
                        respond("403 Forbidden", Data("{\"approved\":false,\"error\":\"Session denied by user\"}".utf8))
                    }
                }
                return
            }
        }

        guard method == "POST", path == "/mcp" || path == "/" else {
            respond("404 Not Found", Data("{\"error\":\"Not found\"}".utf8))
            return
        }

        // Prune any dead bridge processes before checking active sessions
        pruneExitedSessions()

        // Enforce approved session bound to this exact kernel-verified bridge process (PID + start time + parent path)
        let sessionHeader = (headers["x-prismcam-session"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        enum CallApproval {
            case allowed(MCPClientSessionInfo?)
            case denied
        }
        let callDecision: CallApproval = stateLock.withLock {
            guard onApproveSession != nil else { return .allowed(nil) }
            guard !sessionHeader.isEmpty,
                  let approved = approvedSessions[sessionHeader],
                  approved.isKernelVerifiedPeer,
                  approved.clientPath == kernelPeerParent.path,
                  approved.bridgePeerPID == kernelPeerParent.bridgePeerPID,
                  approved.bridgeStartSec == kernelPeerParent.bridgeStartSec,
                  approved.bridgeStartUsec == kernelPeerParent.bridgeStartUsec else {
                return .denied
            }
            return .allowed(approved)
        }

        switch callDecision {
        case .denied:
            respond("403 Forbidden", Data("{\"error\":\"Session approval required\"}".utf8))
            return
        case .allowed(let approvedSession):
            let (changedCb, activityCb) = stateLock.withLock { () -> ((@Sendable (MCPClientSessionInfo?) -> Void)?, (@Sendable () -> Void)?) in
                _requestCount &+= 1
                var sessionChangeCb: (@Sendable (MCPClientSessionInfo?) -> Void)? = nil
                if let approvedSession, _activeClientSession?.sessionID != approvedSession.sessionID {
                    _activeClientSession = approvedSession
                    sessionChangeCb = onActiveSessionChanged
                }
                return (sessionChangeCb, onActivity)
            }
            if let approvedSession {
                changedCb?(approvedSession)
            }
            activityCb?()
            Task { [weak self] in
                guard let self else {
                    respond("503 Service Unavailable", Data("{\"error\":\"Server stopped\"}".utf8))
                    return
                }
                let respData = await self.handleJSONRPC(bodyData: bodyData)
                if let respData {
                    respond("200 OK", respData)
                } else {
                    respond("202 Accepted", Data())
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
                    "version": "1.6.2"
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

    // MARK: - Built-in Zero-Dependency Stdio MCP Bridge (`PrismCam Studio --mcp-bridge`)

    /// Transport- and channel-bound HMAC-SHA256 server proof preventing cross-port and cross-transport relays.
    public static func computeHandshakeProof(port: UInt16, nonce: String, token: String, transport: String = "unix") -> String {
        let key = SymmetricKey(data: Data(token.utf8))
        let mac = HMAC<SHA256>.authenticationCode(for: Data("prismcam-mcp-\(transport):\(port):\(nonce)".utf8), using: key)
        return mac.map { String(format: "%02x", $0) }.joined()
    }

    /// Sends a single HTTP/1.1 request over the private `0600` Unix domain socket and returns `(statusCode, responseBody)`.
    /// Verifies the server's kernel peer identity via `LOCAL_PEERTOKEN` + `LOCAL_PEERPID` BOTH before sending any bytes
    /// (including any Bearer token) AND after receiving response bytes (closing XNU `last_pid` fd-passing races).
    public static func sendUnixSocketHTTP(
        socketPath: String,
        method: String,
        path: String,
        port: UInt16,
        headers: [String: String] = [:],
        body: Data = Data(),
        timeoutSeconds: Int = 15
    ) -> (statusCode: Int, body: Data)? {
        guard socketPath.utf8.count < 103 else { return nil }
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        defer { Darwin.close(fd) }

        var nosig: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &nosig, socklen_t(MemoryLayout<Int32>.size))
        var tv = timeval(tv_sec: timeoutSeconds, tv_usec: 0)
        _ = setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        _ = setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(socketPath.utf8)
        withUnsafeMutableBytes(of: &addr.sun_path) { rawBuf in
            for i in 0..<min(bytes.count, rawBuf.count - 1) {
                rawBuf[i] = bytes[i]
            }
            rawBuf[min(bytes.count, rawBuf.count - 1)] = 0
        }
        addr.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)

        let connected = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) == 0
            }
        }
        guard connected else { return nil }

        // Mutual kernel peer verification BEFORE sending any bytes or Bearer tokens
        var srvPID: pid_t = 0
        var pidLen = socklen_t(MemoryLayout<pid_t>.size)
        var srvToken = audit_token_t()
        var tokLen = socklen_t(MemoryLayout<audit_token_t>.size)
        guard getsockopt(fd, 0, LOCAL_PEERPID, &srvPID, &pidLen) == 0,
              getsockopt(fd, 0, LOCAL_PEERTOKEN, &srvToken, &tokLen) == 0,
              verifyBridgePeerSignature(auditToken: srvToken, peerPID: srvPID) else {
            return nil
        }

        var reqHeader = "\(method) \(path) HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\n"
        for (k, v) in headers {
            reqHeader += "\(k): \(v)\r\n"
        }
        if !body.isEmpty {
            reqHeader += "Content-Type: application/json\r\nContent-Length: \(body.count)\r\n"
        }
        reqHeader += "Connection: close\r\n\r\n"

        var reqData = Data(reqHeader.utf8)
        reqData.append(body)
        let writeOK: Bool = reqData.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return false }
            var sent = 0
            while sent < reqData.count {
                let n = Darwin.send(fd, base.advanced(by: sent), reqData.count - sent, 0)
                if n < 0 {
                    if errno == EINTR { continue }
                    return false
                }
                if n == 0 { return false }
                sent += n
            }
            return true
        }
        guard writeOK else { return nil }

        let maxResponseBytes = 4 * 1024 * 1024
        var respData = Data()
        var buf = [UInt8](repeating: 0, count: 16384)
        let deadline = CFAbsoluteTimeGetCurrent() + Double(max(1, timeoutSeconds)) + 2.0
        var postRecvChecked = false
        while respData.count < maxResponseBytes {
            if CFAbsoluteTimeGetCurrent() > deadline { return nil }
            let n = Darwin.recv(fd, &buf, buf.count, 0)
            if n < 0 {
                if errno == EINTR { continue }
                return nil
            }
            if n == 0 { break }
            respData.append(buf, count: n)
            // Re-verify `LOCAL_PEERTOKEN` once response bytes arrive (while socket peer cred is live)
            if !postRecvChecked {
                postRecvChecked = true
                var postPID: pid_t = 0
                var postPIDLen = socklen_t(MemoryLayout<pid_t>.size)
                var postTok = audit_token_t()
                var postTokLen = socklen_t(MemoryLayout<audit_token_t>.size)
                if getsockopt(fd, 0, LOCAL_PEERPID, &postPID, &postPIDLen) == 0 &&
                   getsockopt(fd, 0, LOCAL_PEERTOKEN, &postTok, &postTokLen) == 0 {
                    guard postPID == srvPID,
                          auditTokensEqual(postTok, srvToken),
                          verifyBridgePeerSignature(auditToken: postTok, peerPID: postPID) else {
                        return nil
                    }
                }
            }
        }
        let sep = Data("\r\n\r\n".utf8)
        guard let sepRange = respData.range(of: sep) else { return nil }
        let hdrText = String(data: respData.subdata(in: 0..<sepRange.lowerBound), encoding: .utf8) ?? ""
        let firstLine = hdrText.components(separatedBy: "\r\n").first ?? ""
        let parts = firstLine.split(separator: " ")
        guard parts.count >= 2, let code = Int(parts[1]) else { return nil }
        let rawBody = respData.subdata(in: sepRange.upperBound..<respData.count)
        if let expectedLen = parseOptionalContentLength(from: hdrText) {
            guard expectedLen >= 0, rawBody.count >= expectedLen else { return nil }
            return (code, rawBody.subdata(in: 0..<expectedLen))
        }
        return (code, rawBody)
    }

    private static func verifyServerIdentityOverUnixSocket(socketPath: String, port: UInt16, token: String) -> Bool {
        var nonceBytes = [UInt8](repeating: 0, count: 16)
        if SecRandomCopyBytes(kSecRandomDefault, nonceBytes.count, &nonceBytes) != errSecSuccess {
            for i in nonceBytes.indices { nonceBytes[i] = UInt8.random(in: 0...255) }
        }
        let nonce = nonceBytes.map { String(format: "%02x", $0) }.joined()
        let expectedProof = computeHandshakeProof(port: port, nonce: nonce, token: token, transport: "unix")
        guard let resp = sendUnixSocketHTTP(
            socketPath: socketPath,
            method: "GET",
            path: "/prismcam-handshake?nonce=\(nonce)",
            port: port,
            timeoutSeconds: 3
        ), resp.statusCode == 200,
              let obj = try? JSONSerialization.jsonObject(with: resp.body) as? [String: Any],
              let proof = obj["proof"] as? String else {
            return false
        }
        return constantTimeEquals(proof, expectedProof)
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

    public enum SessionApprovalOutcome: Sendable, Equatable {
        case approved
        case busyOrRateLimited
        case denied
        case unreachable
    }

    public static func requestSessionApprovalOverUnixSocket(
        socketPath: String,
        port: UInt16,
        token: String,
        sessionID: String
    ) -> SessionApprovalOutcome {
        // Send ONLY sessionID — server derives launcher chain and Apple code signature from the kernel.
        let payload = (try? JSONSerialization.data(withJSONObject: ["sessionID": sessionID], options: [])) ?? Data()
        guard let resp = sendUnixSocketHTTP(
            socketPath: socketPath,
            method: "POST",
            path: "/prismcam-session",
            port: port,
            headers: ["Authorization": "Bearer \(token)"],
            body: payload,
            timeoutSeconds: 65
        ) else {
            return .unreachable
        }
        if resp.statusCode == 429 {
            return .busyOrRateLimited
        }
        if resp.statusCode == 200,
           let obj = try? JSONSerialization.jsonObject(with: resp.body) as? [String: Any],
           let ok = obj["approved"] as? Bool, ok {
            return .approved
        }
        return .denied
    }

    /// Runs a lightweight newline-delimited JSON-RPC stdio bridge for desktop MCP clients
    /// (Claude Desktop, Cursor, Windsurf, Antigravity). Connects strictly over PrismCam Studio's
    /// private `0600` Unix domain socket (mutual `LOCAL_PEERTOKEN` + `SecRequirement` verification),
    /// verifies channel-bound HMAC-SHA256 challenge-response BEFORE transmitting the Keychain token,
    /// obtains explicit user approval, and transparently retries once if a session needs re-approval.
    public static func runStdioBridge(port: UInt16 = LocalMCPServer.defaultPort) -> Never {
        let token = KeychainSecretStore.loadOrCreateMCPBridgeToken()
        let socketPath = defaultUnixSocketPath(port: port)
        var sidBytes = [UInt8](repeating: 0, count: 16)
        if SecRandomCopyBytes(kSecRandomDefault, sidBytes.count, &sidBytes) != errSecSuccess {
            for i in sidBytes.indices { sidBytes[i] = UInt8.random(in: 0...255) }
        }
        let sessionID = sidBytes.map { String(format: "%02x", $0) }.joined()
        var serverVerified = false
        var sessionApproved = false

        func emitError(for body: Data, code: Int, message: String) {
            if let parsed = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
               let idVal = parsed["id"], !(idVal is NSNull),
               let errData = jsonRPCError(id: idVal, code: code, message: message),
               let errText = String(data: errData, encoding: .utf8) {
                print(errText.replacingOccurrences(of: "\n", with: ""))
                fflush(stdout)
            }
        }

        while let line = readLine(strippingNewline: true) {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty { continue }
            guard let body = trimmed.data(using: .utf8) else { continue }

            var retriedAfter403 = false
            while true {
                // 1. Never transmit the Bearer token until the server proves Unix-channel HMAC possession.
                if !serverVerified {
                    serverVerified = verifyServerIdentityOverUnixSocket(socketPath: socketPath, port: port, token: token)
                    sessionApproved = false
                }
                if !serverVerified {
                    emitError(for: body, code: -32000, message: "PrismCam Studio Local AI Bridge is not running or failed verified handshake (channel \(port)).")
                    break
                }

                // 2. Obtain explicit one-time user approval via kernel-inspected launcher chain.
                if !sessionApproved {
                    let outcome = requestSessionApprovalOverUnixSocket(
                        socketPath: socketPath,
                        port: port,
                        token: token,
                        sessionID: sessionID
                    )
                    switch outcome {
                    case .approved:
                        sessionApproved = true
                    case .busyOrRateLimited:
                        emitError(for: body, code: -32002, message: "PrismCam Studio approval dialog is busy or rate-limited — please try again in a few seconds.")
                        break
                    case .unreachable:
                        serverVerified = false
                        emitError(for: body, code: -32000, message: "Lost connection to PrismCam Studio Local AI Bridge during approval.")
                        break
                    case .denied:
                        emitError(for: body, code: -32001, message: "PrismCam Studio user denied or did not approve MCP connection.")
                        break
                    }
                    if !sessionApproved { break }
                }

                if let resp = sendUnixSocketHTTP(
                    socketPath: socketPath,
                    method: "POST",
                    path: "/mcp",
                    port: port,
                    headers: [
                        "Authorization": "Bearer \(token)",
                        "X-PrismCam-Session": sessionID
                    ],
                    body: body,
                    timeoutSeconds: 20
                ) {
                    if (200..<300).contains(resp.statusCode) {
                        if !resp.body.isEmpty, let text = String(data: resp.body, encoding: .utf8) {
                            print(text.replacingOccurrences(of: "\n", with: ""))
                            fflush(stdout)
                        }
                        break
                    } else if resp.statusCode == 403 && !retriedAfter403 {
                        // Session was revoked (e.g. user clicked Disconnect earlier): re-register & retry this message once.
                        retriedAfter403 = true
                        serverVerified = false
                        sessionApproved = false
                        continue
                    } else {
                        serverVerified = false
                        sessionApproved = false
                        emitError(for: body, code: -32000, message: "PrismCam Studio Local AI Bridge returned HTTP \(resp.statusCode).")
                        break
                    }
                } else {
                    serverVerified = false
                    sessionApproved = false
                    emitError(for: body, code: -32000, message: "Lost connection to PrismCam Studio Local AI Bridge.")
                    break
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

    /// Parses `Content-Length` for incoming HTTP requests: returns `0` if absent,
    /// or `nil` if present with a negative or non-integer value.
    private static func parseRequestContentLength(from headers: String) -> Int? {
        for line in headers.components(separatedBy: "\r\n") {
            if line.lowercased().hasPrefix("content-length:") {
                let raw = line.dropFirst("content-length:".count).trimmingCharacters(in: .whitespaces)
                guard let val = Int(raw), val >= 0 else { return nil }
                return val
            }
        }
        return 0
    }

    /// Parses an optional `Content-Length` header from HTTP responses: returns `nil` if absent,
    /// `-1` if malformed/negative, or the non-negative byte length if present and valid.
    private static func parseOptionalContentLength(from headers: String) -> Int? {
        for line in headers.components(separatedBy: "\r\n") {
            if line.lowercased().hasPrefix("content-length:") {
                let raw = line.dropFirst("content-length:".count).trimmingCharacters(in: .whitespaces)
                guard let val = Int(raw), val >= 0 else { return -1 }
                return val
            }
        }
        return nil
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
