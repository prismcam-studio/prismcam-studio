import Foundation
import Security

/// Native macOS Keychain storage for sensitive PrismCam Studio credentials
/// (RTMP stream keys and IP camera passwords) so secrets are never written in plaintext
/// to `workspace.prismcam.json` or leaked inside exported `.prismcam.json` project files.
public enum KeychainSecretStore {
    public static let serviceName = "dev.aimickyj.prismcam.secrets"

    public static func rtmpStreamKeyAccount(for destinationID: UUID) -> String {
        "rtmp-stream-key-\(destinationID.uuidString.lowercased())"
    }

    public static func sourcePasswordAccount(for sourceID: UUID) -> String {
        "source-password-\(sourceID.uuidString.lowercased())"
    }

    /// Saves or updates a secret in the user's login Keychain. Deleting when `value` is empty.
    @discardableResult
    public static func saveSecret(_ value: String, account: String) -> Bool {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            deleteSecret(account: account)
            return true
        }
        guard let data = trimmed.data(using: .utf8) else { return false }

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

    /// Deletes a stored secret from the user's login Keychain.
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
}

// MARK: - StudioProject Security Helpers (Redaction, Keychain Persistence & Untrusted Import Guard)

public extension StudioProject {
    /// Strips any embedded `user:password@` credentials from a URL string.
    static func strippingURLCredentials(_ rawURL: String?) -> String? {
        guard let rawURL, !rawURL.isEmpty else { return rawURL }
        guard var comps = URLComponents(string: rawURL) else { return rawURL }
        if comps.user != nil || comps.password != nil {
            comps.user = nil
            comps.password = nil
            return comps.string ?? rawURL
        }
        return rawURL
    }

    /// Returns a share-safe copy with all secrets, credentials, webhooks, and active network broadcast flags stripped.
    func redactedForExport() -> StudioProject {
        var copy = self
        for idx in copy.rtmpDestinations.indices {
            copy.rtmpDestinations[idx].streamKey = ""
        }
        for idx in copy.sources.indices {
            copy.sources[idx].streamPassword = nil
            copy.sources[idx].streamURL = Self.strippingURLCredentials(copy.sources[idx].streamURL)
        }
        copy.motionDetection.webhookURL = nil
        copy.motionDetection.alertEmailAddress = nil
        copy.lanBroadcastEnabled = false
        copy.lanBroadcastAllowRemoteNetwork = false
        copy.ndiOutputEnabled = false
        return copy
    }

    /// Persists all non-empty RTMP stream keys and IP camera passwords into macOS Keychain,
    /// returning a disk-safe copy whose plaintext secrets have been cleared when Keychain save succeeded.
    func persistingSecretsToKeychainAndRedactingForDisk() -> StudioProject {
        var copy = self
        for idx in copy.rtmpDestinations.indices {
            let dest = copy.rtmpDestinations[idx]
            let account = KeychainSecretStore.rtmpStreamKeyAccount(for: dest.id)
            if dest.streamKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                KeychainSecretStore.deleteSecret(account: account)
            } else if KeychainSecretStore.saveSecret(dest.streamKey, account: account) {
                copy.rtmpDestinations[idx].streamKey = ""
            }
        }
        for idx in copy.sources.indices {
            let src = copy.sources[idx]
            let account = KeychainSecretStore.sourcePasswordAccount(for: src.id)
            let pwd = (src.streamPassword ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if pwd.isEmpty {
                KeychainSecretStore.deleteSecret(account: account)
                copy.sources[idx].streamPassword = nil
            } else if KeychainSecretStore.saveSecret(pwd, account: account) {
                copy.sources[idx].streamPassword = nil
            }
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
    /// - Clears untrusted webhook URLs and legacy email alert fields.
    /// - Resets any recording output directory outside the user's home directory or containing traversal segments.
    /// - Returns the IDs of any network-active sources so the host app can require explicit confirmation before starting them.
    func sanitizedForUntrustedImport(
        homeDirectory: String = NSHomeDirectory(),
        defaultRecordingDirectory: String = RecordingConfig().outputDirectory
    ) -> (project: StudioProject, deferredNetworkSourceIDs: Set<UUID>) {
        var sanitized = self
        sanitized.lanBroadcastEnabled = false
        sanitized.lanBroadcastAllowRemoteNetwork = false
        sanitized.ndiOutputEnabled = false
        sanitized.motionDetection.webhookURL = nil
        sanitized.motionDetection.alertEmailAddress = nil

        let rawDir = sanitized.recording.outputDirectory.trimmingCharacters(in: .whitespacesAndNewlines)
        let expandedDir = (rawDir as NSString).expandingTildeInPath
        let standardizedDir = URL(fileURLWithPath: expandedDir).standardizedFileURL.path
        let standardizedHome = URL(fileURLWithPath: homeDirectory).standardizedFileURL.path
        let isInsideHome = (standardizedDir == standardizedHome) || standardizedDir.hasPrefix(standardizedHome + "/")
        let hasTraversal = rawDir.contains("..")
        if rawDir.isEmpty || !isInsideHome || hasTraversal {
            sanitized.recording.outputDirectory = defaultRecordingDirectory
        }

        let networkIDs = Set(
            sanitized.sources
                .filter { Self.isNetworkActiveSourceKind($0.kind) }
                .map(\.id)
        )
        return (sanitized, networkIDs)
    }
}
