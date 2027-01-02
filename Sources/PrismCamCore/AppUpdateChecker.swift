import Foundation
import CryptoKit
import Security

/// Metadata for a newer public PrismCam Studio release on GitHub Releases.
public struct AppReleaseInfo: Equatable, Sendable, Identifiable {
    public var id: String { tagName }
    public let version: String
    public let tagName: String
    public let releasePageURL: URL
    public let dmgDownloadURL: URL?
    public let dmgFileName: String?
    public let dmgByteSize: Int64?
    public let checksumsDownloadURL: URL?
    public let releaseNotes: String

    public init(
        version: String,
        tagName: String,
        releasePageURL: URL,
        dmgDownloadURL: URL?,
        releaseNotes: String,
        dmgFileName: String? = nil,
        dmgByteSize: Int64? = nil,
        checksumsDownloadURL: URL? = nil
    ) {
        self.version = version
        self.tagName = tagName
        self.releasePageURL = releasePageURL
        self.dmgDownloadURL = dmgDownloadURL
        self.dmgFileName = dmgFileName ?? dmgDownloadURL?.lastPathComponent
        self.dmgByteSize = dmgByteSize
        self.checksumsDownloadURL = checksumsDownloadURL
        self.releaseNotes = releaseNotes
    }

    /// Best URL to open when the user clicks manual Download (prefers direct notarized `.dmg`).
    public var preferredDownloadURL: URL {
        dmgDownloadURL ?? releasePageURL
    }
}

/// Live UI state for the native 1-click in-app updater (download -> SHA-256 + signature verify -> relaunch).
public enum AppUpdateInstallState: Equatable, Sendable {
    case idle
    case downloading(progress: Double, downloadedBytes: Int64, totalBytes: Int64)
    case verifying(stage: String)
    case readyToRelaunch(stagedAppURL: URL, targetAppURL: URL, stagingDir: URL, version: String)
    case installing
    case failed(message: String)

    public var isBusy: Bool {
        switch self {
        case .downloading, .verifying, .installing:
            return true
        default:
            return false
        }
    }
}

/// Zero-dependency, privacy-respecting GitHub Releases update checker & native 1-click installer for PrismCam Studio.
/// Queries only the public GitHub Releases endpoint with zero telemetry, cookies, or tracking.
/// Verifies HTTPS origin, SHA-256 checksum, strict Apple Developer ID + Team ID signature, and Gatekeeper notarization
/// before replacing the installed `.app` bundle.
public enum AppUpdateChecker {
    public static let releasesAPIURL = URL(string: "https://api.github.com/repos/focalbay/focalbay/releases/latest")!
    public static let releasesWebURL = URL(string: "https://github.com/focalbay/focalbay/releases/latest")!
    public static let homebrewUpgradeCommand = "brew upgrade --cask focalbay"
    public static let expectedBundleIdentifier = "dev.aimickyj.prismcam"

    private static let allowedDownloadHosts: Set<String> = [
        "github.com",
        "objects.githubusercontent.com",
        "release-assets.githubusercontent.com",
        "github-releases.githubusercontent.com"
    ]

    /// Current marketing version from `Info.plist` (e.g. `"1.7.0"`).
    public static func currentAppVersion(bundle: Bundle = .main) -> String {
        if let short = bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String,
           !short.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return short.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return "1.2.1"
    }

    /// Strict HTTPS + official GitHub Releases host check for all update asset downloads.
    public static func isAllowedDownloadURL(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "https",
              let host = url.host?.lowercased(), !host.isEmpty else {
            return false
        }
        return allowedDownloadHosts.contains(host) || host.hasSuffix(".githubusercontent.com")
    }

    /// Compares semantic version strings (ignoring leading `"v"`/`"V"` and any `"-prerelease"` suffix).
    /// Returns `true` strictly when `candidate` is newer than `current`.
    public static func isNewerVersion(_ candidate: String, than current: String) -> Bool {
        let candParts = numericComponents(from: candidate)
        let currParts = numericComponents(from: current)
        guard !candParts.isEmpty else { return false }

        let count = max(candParts.count, currParts.count)
        for i in 0..<count {
            let a = i < candParts.count ? candParts[i] : 0
            let b = i < currParts.count ? currParts[i] : 0
            if a != b {
                return a > b
            }
        }
        return false
    }

    private static func numericComponents(from raw: String) -> [Int] {
        var cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if cleaned.hasPrefix("v") || cleaned.hasPrefix("V") {
            cleaned.removeFirst()
        }
        if let dashIdx = cleaned.firstIndex(of: "-") {
            cleaned = String(cleaned[..<dashIdx])
        }
        if let plusIdx = cleaned.firstIndex(of: "+") {
            cleaned = String(cleaned[..<plusIdx])
        }
        return cleaned
            .split(separator: ".")
            .compactMap { Int($0) }
    }

    /// Parses standard `shasum -a 256` output (`<64-hex>  <filename>`) for a specific release asset filename.
    public static func parseExpectedSHA256(from checksumsData: Data, fileName: String) -> String? {
        guard let text = String(data: checksumsData, encoding: .utf8) else { return nil }
        let targetName = fileName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !targetName.isEmpty else { return nil }

        for rawLine in text.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !line.isEmpty else { continue }
            let parts = line.split(maxSplits: 1, omittingEmptySubsequences: true, whereSeparator: { $0 == " " || $0 == "\t" })
            guard parts.count == 2 else { continue }
            let hash = String(parts[0]).lowercased()
            var candidateName = String(parts[1]).trimmingCharacters(in: .whitespaces)
            if candidateName.hasPrefix("*") {
                candidateName.removeFirst()
            }
            if candidateName == targetName,
               hash.count == 64,
               hash.allSatisfy({ ("0"..."9").contains($0) || ("a"..."f").contains($0) }) {
                return hash
            }
        }
        return nil
    }

    /// Streams `fileURL` in 256 KB chunks and returns its lowercase SHA-256 hex digest.
    public static func sha256Hex(of fileURL: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: fileURL)
        defer { try? handle.close() }
        var hasher = SHA256()
        while true {
            let chunk = try handle.read(upToCount: 262_144) ?? Data()
            if chunk.isEmpty { break }
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// Returns the Apple Developer Team ID (`subject.OU`) signing the currently running `.app`, or `nil` for unsigned dev builds.
    public static func currentBundleTeamID(bundleURL: URL = Bundle.main.bundleURL) -> String? {
        var staticCode: SecStaticCode?
        guard SecStaticCodeCreateWithPath(bundleURL as CFURL, [], &staticCode) == errSecSuccess,
              let code = staticCode else {
            return nil
        }
        var infoCF: CFDictionary?
        guard SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &infoCF) == errSecSuccess,
              let info = infoCF as? [String: Any],
              let teamID = info[kSecCodeInfoTeamIdentifier as String] as? String,
              !teamID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return nil
        }
        return teamID.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Cryptographically verifies an extracted `.app` bundle before installation:
    /// 1. Strict deep Apple `SecRequirement` matching Developer ID distribution OIDs + `dev.aimickyj.prismcam` + matching Team ID.
    /// 2. Gatekeeper notarization assessment (`spctl --assess`).
    /// 3. Strictly newer `CFBundleShortVersionString` than `currentVersion` (anti-downgrade).
    public static func verifyStagedUpdateBundle(
        at appURL: URL,
        expectedTeamID: String,
        currentVersion: String,
        expectedBundleID: String = expectedBundleIdentifier
    ) -> Result<String, Error> {
        let trimmedTeam = expectedTeamID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedTeam.isEmpty,
              trimmedTeam.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) }) else {
            return .failure(makeError("Cannot verify update signature: current app is not signed with an Apple Developer ID Team ID."))
        }

        // 1. Version anti-downgrade check from staged Info.plist
        let plistURL = appURL.appendingPathComponent("Contents/Info.plist")
        guard let plistData = try? Data(contentsOf: plistURL),
              let dict = try? PropertyListSerialization.propertyList(from: plistData, format: nil) as? [String: Any],
              let stagedBundleID = dict["CFBundleIdentifier"] as? String,
              stagedBundleID == expectedBundleID,
              let stagedVersion = dict["CFBundleShortVersionString"] as? String,
              isNewerVersion(stagedVersion, than: currentVersion) else {
            return .failure(makeError("Downloaded app bundle failed identifier or version verification."))
        }

        // 2. Deep Apple Developer ID SecRequirement verification (matches running app's exact Team ID)
        var staticCode: SecStaticCode?
        let createStatus = SecStaticCodeCreateWithPath(appURL as CFURL, [], &staticCode)
        guard createStatus == errSecSuccess, let code = staticCode else {
            return .failure(makeError("Could not read code signature of downloaded update (OSStatus \(createStatus))."))
        }

        let reqString = "anchor apple generic and identifier \"\(expectedBundleID)\" and certificate leaf[field.1.2.840.113635.100.6.1.13] and certificate 1[field.1.2.840.113635.100.6.2.6] and certificate leaf[subject.OU] = \"\(trimmedTeam)\""
        var requirement: SecRequirement?
        let reqStatus = SecRequirementCreateWithString(reqString as CFString, [], &requirement)
        guard reqStatus == errSecSuccess, let req = requirement else {
            return .failure(makeError("Could not compile update signature requirement (OSStatus \(reqStatus))."))
        }

        let checkFlags = SecCSFlags(rawValue: kSecCSCheckAllArchitectures | kSecCSCheckNestedCode | kSecCSStrictValidate)
        var cfError: Unmanaged<CFError>?
        let validStatus = SecStaticCodeCheckValidityWithErrors(code, checkFlags, req, &cfError)
        guard validStatus == errSecSuccess else {
            let detail = (cfError?.takeRetainedValue() as Error?)?.localizedDescription ?? "OSStatus \(validStatus)"
            return .failure(makeError("Downloaded update failed Developer ID signature verification: \(detail)"))
        }

        // 3. Gatekeeper notarization verification
        let spctl = runProcess("/usr/sbin/spctl", arguments: ["--assess", "--type", "execute", "--verbose", appURL.path])
        guard spctl.exitCode == 0 else {
            return .failure(makeError("Downloaded update failed macOS Gatekeeper / notarization verification."))
        }

        return .success(stagedVersion)
    }

    private struct GitHubReleasePayload: Decodable {
        struct Asset: Decodable {
            let name: String
            let browser_download_url: String
            let size: Int64?
        }
        let tag_name: String
        let html_url: String
        let body: String?
        let draft: Bool?
        let prerelease: Bool?
        let assets: [Asset]?
    }

    /// Parses a GitHub `/releases/latest` JSON payload and returns `AppReleaseInfo` ONLY if
    /// it is a non-draft, non-prerelease version strictly newer than `currentVersion`.
    public static func parseLatestRelease(from data: Data, currentVersion: String) -> AppReleaseInfo? {
        guard let payload = try? JSONDecoder().decode(GitHubReleasePayload.self, from: data) else {
            return nil
        }
        if payload.draft == true || payload.prerelease == true {
            return nil
        }
        let tag = payload.tag_name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !tag.isEmpty, isNewerVersion(tag, than: currentVersion) else {
            return nil
        }
        let normalizedVersion = (tag.hasPrefix("v") || tag.hasPrefix("V")) ? String(tag.dropFirst()) : tag
        let pageURL = URL(string: payload.html_url) ?? releasesWebURL

        let dmgAsset = payload.assets?.first(where: { $0.name.lowercased().hasSuffix(".dmg") })
        let dmgURL = dmgAsset.flatMap { URL(string: $0.browser_download_url) }.flatMap { isAllowedDownloadURL($0) ? $0 : nil }

        let checksumAsset = payload.assets?.first(where: { $0.name.uppercased() == "SHA256SUMS.TXT" })
        let checksumURL = checksumAsset.flatMap { URL(string: $0.browser_download_url) }.flatMap { isAllowedDownloadURL($0) ? $0 : nil }

        return AppReleaseInfo(
            version: normalizedVersion,
            tagName: tag,
            releasePageURL: pageURL,
            dmgDownloadURL: dmgURL,
            releaseNotes: (payload.body ?? "").trimmingCharacters(in: .whitespacesAndNewlines),
            dmgFileName: dmgAsset?.name,
            dmgByteSize: dmgAsset?.size,
            checksumsDownloadURL: checksumURL
        )
    }

    /// Queries GitHub's public latest-release API asynchronously.
    /// Returns `.success(AppReleaseInfo)` if an update is available, `.success(nil)` if already up to date,
    /// or `.failure(Error)` if offline / rate-limited.
    public static func fetchLatestRelease(currentVersion: String? = nil) async -> Result<AppReleaseInfo?, Error> {
        let localVersion = currentVersion ?? currentAppVersion()
        var request = URLRequest(url: releasesAPIURL)
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.timeoutInterval = 8.0
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("FocalBay/\(localVersion)", forHTTPHeaderField: "User-Agent")

        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
                return .failure(NSError(
                    domain: "dev.aimickyj.prismcam.updater",
                    code: http.statusCode,
                    userInfo: [NSLocalizedDescriptionKey: "GitHub Releases returned HTTP \(http.statusCode)."]
                ))
            }
            return .success(parseLatestRelease(from: data, currentVersion: localVersion))
        } catch {
            return .failure(error)
        }
    }

    // MARK: - Native Download, Cryptographic Verification & Staging

    /// Downloads the release DMG + `SHA256SUMS.txt` into a private `0700` staging directory,
    /// verifies exact SHA-256, extracts the `.app` bundle via `hdiutil` + `ditto`, and cryptographically
    /// verifies Developer ID signature, matching Team ID, Gatekeeper notarization, and newer version.
    public static func downloadAndVerifyUpdate(
        release: AppReleaseInfo,
        currentBundleURL: URL = Bundle.main.bundleURL,
        onState: @escaping @Sendable (AppUpdateInstallState) -> Void
    ) async -> AppUpdateInstallState {
        guard currentBundleURL.pathExtension.lowercased() == "app" else {
            let msg = "In-app install is available for installed FocalBay.app bundles."
            let st = AppUpdateInstallState.failed(message: msg)
            onState(st)
            return st
        }
        guard let teamID = currentBundleTeamID(bundleURL: currentBundleURL) else {
            let msg = "This build is not Developer ID signed — download updates manually from GitHub Releases."
            let st = AppUpdateInstallState.failed(message: msg)
            onState(st)
            return st
        }
        guard let dmgURL = release.dmgDownloadURL, isAllowedDownloadURL(dmgURL) else {
            let msg = "Release \(release.tagName) does not include a verifiable DMG download URL."
            let st = AppUpdateInstallState.failed(message: msg)
            onState(st)
            return st
        }

        let fm = FileManager.default
        let cachesBase = fm.urls(for: .cachesDirectory, in: .userDomainMask).first ?? fm.temporaryDirectory
        let stagingDir = cachesBase
            .appendingPathComponent("dev.aimickyj.prismcam", isDirectory: true)
            .appendingPathComponent("updates", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)

        do {
            try fm.createDirectory(at: stagingDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        } catch {
            let st = AppUpdateInstallState.failed(message: "Could not create update staging folder: \(error.localizedDescription)")
            onState(st)
            return st
        }

        let failAndCleanup: (String) -> AppUpdateInstallState = { msg in
            try? fm.removeItem(at: stagingDir)
            let st = AppUpdateInstallState.failed(message: msg)
            onState(st)
            return st
        }

        // 1. Download SHA256SUMS.txt (required for cryptographic digest verification)
        guard let checksumsURL = release.checksumsDownloadURL, isAllowedDownloadURL(checksumsURL) else {
            return failAndCleanup("Release \(release.tagName) is missing SHA256SUMS.txt — refusing automatic install.")
        }
        onState(.downloading(progress: 0.0, downloadedBytes: 0, totalBytes: release.dmgByteSize ?? 0))

        let expectedSHA256: String
        do {
            var req = URLRequest(url: checksumsURL)
            req.cachePolicy = .reloadIgnoringLocalCacheData
            req.timeoutInterval = 15.0
            let (sumData, sumResp) = try await URLSession.shared.data(for: req)
            if let http = sumResp as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
                return failAndCleanup("Could not download SHA256SUMS.txt (HTTP \(http.statusCode)).")
            }
            let expectedName = release.dmgFileName ?? dmgURL.lastPathComponent
            guard let parsed = parseExpectedSHA256(from: sumData, fileName: expectedName) else {
                return failAndCleanup("SHA256SUMS.txt does not contain a valid digest for \(expectedName).")
            }
            expectedSHA256 = parsed
        } catch {
            return failAndCleanup("Failed to download checksum file: \(error.localizedDescription)")
        }

        // 2. Stream-download the notarized .dmg with live progress updates
        let dmgFileName = release.dmgFileName ?? "FocalBay-\(release.version)-arm64.dmg"
        let localDMGURL = stagingDir.appendingPathComponent(dmgFileName)
        do {
            let downloader = UpdateFileDownloader(expectedBytes: release.dmgByteSize ?? 0) { progress, written, total in
                onState(.downloading(progress: progress, downloadedBytes: written, totalBytes: total))
            }
            try await downloader.download(from: dmgURL, to: localDMGURL)
        } catch {
            return failAndCleanup("Download failed: \(error.localizedDescription)")
        }

        // 3. Verify exact SHA-256 checksum
        onState(.verifying(stage: "Verifying SHA-256 checksum…"))
        do {
            let actualSHA256 = try sha256Hex(of: localDMGURL)
            guard actualSHA256 == expectedSHA256 else {
                return failAndCleanup("SHA-256 checksum mismatch — download may be corrupted or modified.")
            }
        } catch {
            return failAndCleanup("Could not compute SHA-256 checksum: \(error.localizedDescription)")
        }

        // 4. Mount DMG privately, copy .app out with ditto, and detach immediately
        onState(.verifying(stage: "Extracting FocalBay \(release.tagName)…"))
        let mountDir = stagingDir.appendingPathComponent("mnt", isDirectory: true)
        try? fm.createDirectory(at: mountDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])

        let attach = runProcess("/usr/bin/hdiutil", arguments: [
            "attach", "-nobrowse", "-readonly", "-quiet", "-mountpoint", mountDir.path, localDMGURL.path
        ])
        guard attach.exitCode == 0 else {
            return failAndCleanup("Could not mount downloaded disk image.")
        }
        defer {
            _ = runProcess("/usr/bin/hdiutil", arguments: ["detach", "-quiet", "-force", mountDir.path])
            try? fm.removeItem(at: localDMGURL)
            try? fm.removeItem(at: mountDir)
        }

        let mountedAppURL: URL
        let focalCandidate = mountDir.appendingPathComponent("FocalBay.app", isDirectory: true)
        let legacyCandidate = mountDir.appendingPathComponent("PrismCam Studio.app", isDirectory: true)
        if fm.fileExists(atPath: focalCandidate.path) {
            mountedAppURL = focalCandidate
        } else if fm.fileExists(atPath: legacyCandidate.path) {
            mountedAppURL = legacyCandidate
        } else {
            return failAndCleanup("Downloaded disk image does not contain FocalBay.app.")
        }
        let stagedAppURL = stagingDir.appendingPathComponent(mountedAppURL.lastPathComponent, isDirectory: true)
        let copyRes = runProcess("/usr/bin/ditto", arguments: [mountedAppURL.path, stagedAppURL.path])
        guard copyRes.exitCode == 0 else {
            return failAndCleanup("Could not extract updated application bundle.")
        }

        // 5. Verify Developer ID code signature, matching Team ID, Gatekeeper notarization & version
        onState(.verifying(stage: "Verifying Apple Developer ID & notarization…"))
        let verifyResult = verifyStagedUpdateBundle(
            at: stagedAppURL,
            expectedTeamID: teamID,
            currentVersion: currentAppVersion()
        )
        switch verifyResult {
        case .success(let verifiedVersion):
            let ready = AppUpdateInstallState.readyToRelaunch(
                stagedAppURL: stagedAppURL,
                targetAppURL: currentBundleURL,
                stagingDir: stagingDir,
                version: verifiedVersion
            )
            onState(ready)
            return ready
        case .failure(let err):
            return failAndCleanup(err.localizedDescription)
        }
    }

    /// Schedules an atomic replacement of `targetAppURL` with the cryptographically verified `stagedAppURL`
    /// once the current PID exits, then relaunches the updated app cleanly.
    /// Passes all paths strictly as positional arguments (zero shell interpolation).
    public static func launchAtomicReplaceAndRelaunchHelper(
        stagedAppURL: URL,
        targetAppURL: URL,
        stagingDir: URL,
        parentPID: Int32 = ProcessInfo.processInfo.processIdentifier
    ) throws {
        let fm = FileManager.default
        guard fm.fileExists(atPath: stagedAppURL.path) else {
            throw makeError("Staged update bundle is no longer available in caches — please download the update again.")
        }
        let targetParent = targetAppURL.deletingLastPathComponent()
        guard fm.isWritableFile(atPath: targetParent.path),
              (!fm.fileExists(atPath: targetAppURL.path) || fm.isWritableFile(atPath: targetAppURL.path)) else {
            throw makeError("Cannot write to \(targetParent.path). Move FocalBay.app to a writable /Applications folder or update via DMG.")
        }

        // Atomic swap with rollback on failure, zero interpolated variables (all paths passed as $1..$4).
        let script = """
        pid="$1"
        staged="$2"
        target="$3"
        staging_dir="$4"
        backup="$staging_dir/previous.app"
        i=0
        while [ "$i" -lt 150 ]; do
            if ! /bin/kill -0 "$pid" 2>/dev/null; then
                break
            fi
            /bin/sleep 0.1
            i=$((i + 1))
        done
        if [ -e "$target" ]; then
            if ! /bin/mv "$target" "$backup"; then
                exit 1
            fi
        fi
        if /bin/mv "$staged" "$target"; then
            /bin/rm -rf "$staging_dir"
            /usr/bin/open -n "$target"
            exit 0
        else
            if [ -e "$backup" ]; then
                /bin/mv "$backup" "$target"
            fi
            exit 1
        fi
        """

        let helper = Process()
        helper.executableURL = URL(fileURLWithPath: "/bin/sh")
        helper.arguments = ["-c", script, "prismcam-updater", "\(parentPID)", stagedAppURL.path, targetAppURL.path, stagingDir.path]
        helper.standardInput = FileHandle.nullDevice
        helper.standardOutput = FileHandle.nullDevice
        helper.standardError = FileHandle.nullDevice
        try helper.run()
    }

    private static func makeError(_ description: String) -> NSError {
        NSError(
            domain: "dev.aimickyj.prismcam.updater",
            code: 1,
            userInfo: [NSLocalizedDescriptionKey: description]
        )
    }

    private static func runProcess(_ path: String, arguments: [String]) -> (exitCode: Int32, stderr: String) {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: path)
        proc.arguments = arguments
        let errPipe = Pipe()
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = errPipe
        do {
            try proc.run()
            proc.waitUntilExit()
            let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
            return (proc.terminationStatus, String(data: errData, encoding: .utf8) ?? "")
        } catch {
            return (-1, error.localizedDescription)
        }
    }
}

/// Lightweight `URLSessionDownloadDelegate` bridging live byte progress into Swift concurrency.
private final class UpdateFileDownloader: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    private let expectedBytes: Int64
    private let onProgress: @Sendable (Double, Int64, Int64) -> Void
    private let lock = NSLock()
    private var destinationURL: URL?
    private var continuation: CheckedContinuation<Void, Error>?
    private var session: URLSession?

    init(expectedBytes: Int64, onProgress: @escaping @Sendable (Double, Int64, Int64) -> Void) {
        self.expectedBytes = expectedBytes
        self.onProgress = onProgress
    }

    func download(from sourceURL: URL, to destinationURL: URL) async throws {
        self.destinationURL = destinationURL
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 30
        config.timeoutIntervalForResource = 300
        let urlSession = URLSession(configuration: config, delegate: self, delegateQueue: nil)
        self.session = urlSession

        try await withCheckedThrowingContinuation { cont in
            lock.withLock {
                self.continuation = cont
            }
            var req = URLRequest(url: sourceURL)
            req.cachePolicy = .reloadIgnoringLocalCacheData
            let task = urlSession.downloadTask(with: req)
            task.resume()
        }
    }

    private func finish(with result: Result<Void, Error>) {
        let cont: CheckedContinuation<Void, Error>? = lock.withLock {
            let c = continuation
            continuation = nil
            return c
        }
        session?.finishTasksAndInvalidate()
        session = nil
        switch result {
        case .success:
            cont?.resume()
        case .failure(let err):
            cont?.resume(throwing: err)
        }
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        let total = totalBytesExpectedToWrite > 0 ? totalBytesExpectedToWrite : expectedBytes
        let pct = total > 0 ? min(1.0, max(0.0, Double(totalBytesWritten) / Double(total))) : 0.0
        onProgress(pct, totalBytesWritten, total)
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        if let http = downloadTask.response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            finish(with: .failure(NSError(
                domain: "dev.aimickyj.prismcam.updater",
                code: http.statusCode,
                userInfo: [NSLocalizedDescriptionKey: "Server returned HTTP \(http.statusCode) while downloading update."]
            )))
            return
        }
        if let finalURL = downloadTask.response?.url, !AppUpdateChecker.isAllowedDownloadURL(finalURL) {
            finish(with: .failure(NSError(
                domain: "dev.aimickyj.prismcam.updater",
                code: 403,
                userInfo: [NSLocalizedDescriptionKey: "Blocked redirect to untrusted update host."]
            )))
            return
        }
        guard let dest = destinationURL else {
            finish(with: .failure(NSError(
                domain: "dev.aimickyj.prismcam.updater",
                code: 2,
                userInfo: [NSLocalizedDescriptionKey: "Missing download destination."]
            )))
            return
        }
        do {
            try? FileManager.default.removeItem(at: dest)
            try FileManager.default.moveItem(at: location, to: dest)
            finish(with: .success(()))
        } catch {
            finish(with: .failure(error))
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let error {
            finish(with: .failure(error))
        }
    }
}
