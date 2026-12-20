import Foundation
import Security

/// Native macOS Keychain storage for sensitive PrismCam Studio credentials
/// (RTMP stream keys, IP camera passwords, and persistent LAN broadcast token)
/// so secrets are never written in plaintext to `workspace.prismcam.json` or
/// leaked inside exported `.prismcam.json` project files.
public enum KeychainSecretStore {
    public static let serviceName = "dev.aimickyj.prismcam.secrets"
    public static let lanBroadcastTokenAccount = "lan-broadcast-access-token"

    public static func rtmpStreamKeyAccount(for destinationID: UUID) -> String {
        "rtmp-stream-key-\(destinationID.uuidString.lowercased())"
    }

    public static func sourcePasswordAccount(for sourceID: UUID) -> String {
        "source-password-\(sourceID.uuidString.lowercased())"
    }

    /// Saves or updates a non-empty secret in the user's login Keychain.
    /// Never deletes an existing Keychain item when `value` is empty (prevents accidental
    /// credential loss on transient Keychain read failures or untrusted imports reusing an ID).
    @discardableResult
    public static func saveSecret(_ value: String, account: String) -> Bool {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let data = trimmed.data(using: .utf8) else {
            return false
        }

        let baseQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: serviceName,
            kSecAttrAccount as String: account
        ]

        let updateAttrs: [String: Any] = [
            kSecValueData as String: data
        ]

        let updateStatus = SecItemUpdate(baseQuery as CFDictionary, updateAttrs as CFDictionary)
        if updateStatus == errSecSuccess {
            return true
        }

        if updateStatus == errSecItemNotFound {
            var addQuery = baseQuery
            addQuery[kSecValueData as String] = data
            addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            let addStatus = SecItemAdd(addQuery as CFDictionary, nil)
            return addStatus == errSecSuccess
        }
        return false
    }

    /// Loads a secret from the user's login Keychain, returning `nil` if absent or unavailable.
    public static func loadSecret(account: String) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: serviceName,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess,
              let data = result as? Data,
              let str = String(data: data, encoding: .utf8),
              !str.isEmpty else {
            return nil
        }
        return str
    }

    /// Explicitly deletes a stored secret from the user's login Keychain (call only when a source
    /// or destination is deliberately deleted or the user explicitly clears/rotates a secret).
    @discardableResult
    public static func deleteSecret(account: String) -> Bool {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: serviceName,
            kSecAttrAccount as String: account
        ]
        let status = SecItemDelete(query as CFDictionary)
        return status == errSecSuccess || status == errSecItemNotFound
    }

    @discardableResult
    public static func deleteRTMPStreamKey(for destinationID: UUID) -> Bool {
        deleteSecret(account: rtmpStreamKeyAccount(for: destinationID))
    }

    @discardableResult
    public static func deleteSourcePassword(for sourceID: UUID) -> Bool {
        deleteSecret(account: sourcePasswordAccount(for: sourceID))
    }

    /// Loads the persisted LAN broadcast token from Keychain, or generates and stores one if absent.
    public static func loadOrCreateLANBroadcastToken() -> String {
        if let existing = loadSecret(account: lanBroadcastTokenAccount), existing.count >= 24 {
            return existing
        }
        var bytes = [UInt8](repeating: 0, count: 16)
        if SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) != errSecSuccess {
            for i in bytes.indices { bytes[i] = UInt8.random(in: 0...255) }
        }
        let generated = bytes.map { String(format: "%02x", $0) }.joined()
        _ = saveSecret(generated, account: lanBroadcastTokenAccount)
        return generated
    }

    @discardableResult
    public static func saveLANBroadcastToken(_ token: String) -> Bool {
        saveSecret(token, account: lanBroadcastTokenAccount)
    }
}

// MARK: - StudioProject Security Helpers (Redaction, Keychain Persistence & Untrusted Import Guard)

public extension StudioProject {
    /// Strips any embedded `user:password@` credentials from a URL string (including scheme-less
    /// `user:pass@host` forms and passwords containing `@`, `#`, or `%`).
    static func strippingURLCredentials(_ rawURL: String?) -> String? {
        guard let rawURL, !rawURL.isEmpty else { return rawURL }
        let trimmed = rawURL.trimmingCharacters(in: .whitespacesAndNewlines)

        // Separate scheme prefix if present
        let schemeRange = trimmed.range(of: "://")
        let prefix = schemeRange.map { String(trimmed[..<$0.upperBound]) } ?? ""
        let remainder = schemeRange.map { String(trimmed[$0.upperBound...]) } ?? trimmed

        // Split at the first `/` so path/query/fragment after path stays untouched
        let slashIndex = remainder.firstIndex(of: "/") ?? remainder.endIndex
        var authorityCandidate = String(remainder[..<slashIndex])
        var suffix = String(remainder[slashIndex...])

        // Check if `?` or `#` starts a real query/fragment rather than sitting inside a password:
        // Only allow `?`/`#` inside the authority when the prefix before it contains a non-port `:`
        // (i.e. `user:pass...`) AND does NOT already end with a complete `@host` (containing `.` or `localhost`).
        if let delimIdx = authorityCandidate.firstIndex(where: { $0 == "?" || $0 == "#" }) {
            let beforeDelim = String(authorityCandidate[..<delimIdx])
            let hasNonPortColon: Bool = {
                guard let colonIdx = beforeDelim.firstIndex(of: ":") else { return false }
                let afterColon = beforeDelim[beforeDelim.index(after: colonIdx)...]
                return afterColon.isEmpty || !afterColon.allSatisfy(\.isNumber)
            }()
            let alreadyHasHostAfterAt: Bool = {
                guard let atIdx = beforeDelim.lastIndex(of: "@") else { return false }
                let maybeHost = beforeDelim[beforeDelim.index(after: atIdx)...].lowercased()
                return maybeHost.contains(".") || maybeHost == "localhost" || maybeHost.hasPrefix("localhost:")
            }()
            if !hasNonPortColon || alreadyHasHostAfterAt {
                suffix = String(authorityCandidate[delimIdx...]) + suffix
                authorityCandidate = beforeDelim
            }
        }

        // Strip everything up to and including the LAST `@` inside the authority candidate
        // (safely handles passwords containing `@`, `#`, or `%` while preserving query/fragment `@`).
        if let lastAt = authorityCandidate.lastIndex(of: "@") {
            let hostPart = String(authorityCandidate[authorityCandidate.index(after: lastAt)...])
            return prefix + hostPart + suffix
        }

        if var comps = URLComponents(string: rawURL), comps.user != nil || comps.password != nil {
            comps.user = nil
            comps.password = nil
            return comps.string ?? rawURL
        }
        return rawURL
    }

    /// Redacts embedded `user:pass@` URL credentials (even when password contains `@`)
    /// and RTMP/RTMPS stream keys (both 1-segment `rtmp://host/KEY` and multi-segment paths) from logs.
    static func redactCredentialsInLogLine(_ line: String) -> String {
        var out = line
        // 1. Redact scheme://...@host greedily within the authority segment (stops before `/` or whitespace)
        if let regex = try? NSRegularExpression(pattern: "([a-zA-Z][a-zA-Z0-9+.-]*://)([^/\\s]+)@", options: []) {
            let range = NSRange(out.startIndex..<out.endIndex, in: out)
            out = regex.stringByReplacingMatches(in: out, options: [], range: range, withTemplate: "$1***@")
        }
        // 2. Redact final path segment on rtmp/rtmps URLs (handles both rtmp://host/KEY and rtmp://host/app/KEY)
        if let regex = try? NSRegularExpression(pattern: "(rtmps?://[^\\s\"'\\]]+/)([^\\s/\"'\\]]+)", options: [.caseInsensitive]) {
            let range = NSRange(out.startIndex..<out.endIndex, in: out)
            out = regex.stringByReplacingMatches(in: out, options: [], range: range, withTemplate: "$1<redacted>")
        }
        return out
    }

    /// Returns a share-safe copy with all secrets, embedded URL credentials, webhooks, and active network broadcast flags stripped.
    func redactedForExport() -> StudioProject {
        var copy = self
        for idx in copy.rtmpDestinations.indices {
            copy.rtmpDestinations[idx].streamKey = ""
            copy.rtmpDestinations[idx].serverURL = Self.strippingURLCredentials(copy.rtmpDestinations[idx].serverURL) ?? ""
        }
        for idx in copy.sources.indices {
            copy.sources[idx].streamPassword = nil
            copy.sources[idx].streamURL = Self.strippingURLCredentials(copy.sources[idx].streamURL)
            copy.sources[idx].webURL = Self.strippingURLCredentials(copy.sources[idx].webURL)
        }
        copy.motionDetection.webhookURL = nil
        copy.motionDetection.alertEmailAddress = nil
        copy.lanBroadcastEnabled = false
        copy.lanBroadcastAllowRemoteNetwork = false
        copy.ndiOutputEnabled = false
        copy.mcpServerEnabled = false
        return copy
    }

    /// Persists all non-empty RTMP stream keys and IP camera passwords into macOS Keychain,
    /// returning a disk-safe copy whose plaintext secrets and embedded URL credentials have been stripped.
    /// Never deletes Keychain entries just because an in-memory field is empty.
    func persistingSecretsToKeychainAndRedactingForDisk() -> StudioProject {
        var copy = self
        for idx in copy.rtmpDestinations.indices {
            let dest = copy.rtmpDestinations[idx]
            let account = KeychainSecretStore.rtmpStreamKeyAccount(for: dest.id)
            let trimmedKey = dest.streamKey.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmedKey.isEmpty, KeychainSecretStore.saveSecret(trimmedKey, account: account) {
                copy.rtmpDestinations[idx].streamKey = ""
            }
            copy.rtmpDestinations[idx].serverURL = Self.strippingURLCredentials(dest.serverURL) ?? dest.serverURL
        }
        for idx in copy.sources.indices {
            let src = copy.sources[idx]
            let account = KeychainSecretStore.sourcePasswordAccount(for: src.id)
            let pwd = (src.streamPassword ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if !pwd.isEmpty, KeychainSecretStore.saveSecret(pwd, account: account) {
                copy.sources[idx].streamPassword = nil
            }
            copy.sources[idx].streamURL = Self.strippingURLCredentials(src.streamURL)
            copy.sources[idx].webURL = Self.strippingURLCredentials(src.webURL)
        }
        return copy
    }

    /// Hydrates RTMP stream keys and IP camera passwords from macOS Keychain,
    /// transparently migrating any legacy plaintext secrets found in older workspace JSON files.
    mutating func hydrateSecretsFromKeychain() -> Bool {
        var migratedPlaintext = false
        for idx in rtmpDestinations.indices {
            let account = KeychainSecretStore.rtmpStreamKeyAccount(for: rtmpDestinations[idx].id)
            let existing = rtmpDestinations[idx].streamKey.trimmingCharacters(in: .whitespacesAndNewlines)
            if !existing.isEmpty {
                if KeychainSecretStore.saveSecret(existing, account: account) {
                    migratedPlaintext = true
                }
            } else if let saved = KeychainSecretStore.loadSecret(account: account) {
                rtmpDestinations[idx].streamKey = saved
            }
        }
        for idx in sources.indices {
            let account = KeychainSecretStore.sourcePasswordAccount(for: sources[idx].id)
            let existing = (sources[idx].streamPassword ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if !existing.isEmpty {
                if KeychainSecretStore.saveSecret(existing, account: account) {
                    migratedPlaintext = true
                }
            } else if let saved = KeychainSecretStore.loadSecret(account: account) {
                sources[idx].streamPassword = saved
            }
        }
        return migratedPlaintext
    }

    /// Returns whether a source kind initiates outbound network traffic or opens a local server listener.
    static func isNetworkActiveSourceKind(_ kind: VideoSourceKind) -> Bool {
        switch kind {
        case .ipCamera, .lanStream, .webPage, .mobileCompanion, .ndiSource:
            return true
        case .webcam, .screenDisplay, .appWindow, .screenRegion, .mediaFile, .mediaPlaylist, .solidColor, .whiteboard, .testPattern:
            return false
        }
    }

    /// Sanitizes an externally imported `.prismcam.json` project before loading:
    /// - Forces LAN broadcast, remote LAN access, and NDI output OFF.
    /// - Disables every imported RTMP streaming destination (`enabled = false`).
    /// - Drops any modifier-less keyboard shortcuts (cannot hijack single-key presses).
    /// - Clears untrusted webhook URLs and legacy email alert fields.
    /// - Resets any recording output directory outside the user's home directory or containing traversal segments.
    /// - Marks every network-active source with persisted `requiresConnectionConfirmation = true` so
    ///   paused untrusted sources stay paused even across app restarts until explicitly approved.
    func sanitizedForUntrustedImport(
        homeDirectory: String = NSHomeDirectory(),
        defaultRecordingDirectory: String = RecordingConfig().outputDirectory
    ) -> (project: StudioProject, deferredNetworkSourceIDs: Set<UUID>) {
        var sanitized = self
        sanitized.lanBroadcastEnabled = false
        sanitized.lanBroadcastAllowRemoteNetwork = false
        sanitized.ndiOutputEnabled = false
        sanitized.mcpServerEnabled = false
        sanitized.mcpServerPort = 8901
        sanitized.motionDetection.webhookURL = nil
        sanitized.motionDetection.alertEmailAddress = nil

        // Regenerate destination UUIDs and clear keys so imported files can never collide with user Keychain items
        for idx in sanitized.rtmpDestinations.indices {
            sanitized.rtmpDestinations[idx].id = UUID()
            sanitized.rtmpDestinations[idx].enabled = false
            sanitized.rtmpDestinations[idx].streamKey = ""
            sanitized.rtmpDestinations[idx].serverURL = Self.strippingURLCredentials(sanitized.rtmpDestinations[idx].serverURL) ?? ""
        }

        // Require Command or Control for imported hotkeys (blocks bare, Shift-only, and Option-only hijacks)
        sanitized.hotkeys = sanitized.hotkeys.filter { binding in
            binding.command || binding.control
        }

        let rawDir = sanitized.recording.outputDirectory.trimmingCharacters(in: .whitespacesAndNewlines)
        let expandedDir = (rawDir as NSString).expandingTildeInPath
        let standardizedDir = URL(fileURLWithPath: expandedDir).standardizedFileURL.path
        let standardizedHome = URL(fileURLWithPath: homeDirectory).standardizedFileURL.path
        let isInsideHome = (standardizedDir == standardizedHome) || standardizedDir.hasPrefix(standardizedHome + "/")
        let hasTraversal = rawDir.contains("..")
        if rawDir.isEmpty || !isInsideHome || hasTraversal {
            sanitized.recording.outputDirectory = defaultRecordingDirectory
        }

        // Regenerate all imported source UUIDs (remapping layers & whiteboard strokes) and clear passwords
        // so imported sources can never inherit existing Keychain passwords from matching UUIDs.
        var sourceIDMap: [UUID: UUID] = [:]
        var networkIDs = Set<UUID>()
        for idx in sanitized.sources.indices {
            let oldID = sanitized.sources[idx].id
            let newID = UUID()
            sourceIDMap[oldID] = newID
            sanitized.sources[idx].id = newID
            sanitized.sources[idx].streamPassword = nil
            sanitized.sources[idx].streamURL = Self.strippingURLCredentials(sanitized.sources[idx].streamURL)
            sanitized.sources[idx].webURL = Self.strippingURLCredentials(sanitized.sources[idx].webURL)
            if Self.isNetworkActiveSourceKind(sanitized.sources[idx].kind) {
                sanitized.sources[idx].requiresConnectionConfirmation = true
                networkIDs.insert(newID)
            }
        }
        for pIdx in sanitized.presets.indices {
            for lIdx in sanitized.presets[pIdx].layers.indices {
                if let mapped = sourceIDMap[sanitized.presets[pIdx].layers[lIdx].sourceID] {
                    sanitized.presets[pIdx].layers[lIdx].sourceID = mapped
                }
            }
        }
        for gIdx in sanitized.globalLayers.indices {
            if let mapped = sourceIDMap[sanitized.globalLayers[gIdx].sourceID] {
                sanitized.globalLayers[gIdx].sourceID = mapped
            }
        }
        var remappedStrokes: [UUID: [DrawingStroke]] = [:]
        for (oldID, strokes) in sanitized.whiteboardStrokes {
            remappedStrokes[sourceIDMap[oldID] ?? oldID] = strokes
        }
        sanitized.whiteboardStrokes = remappedStrokes
        return (sanitized, networkIDs)
    }
}
