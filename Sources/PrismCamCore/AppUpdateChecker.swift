import Foundation

/// Metadata for a newer public PrismCam Studio release on GitHub Releases.
public struct AppReleaseInfo: Equatable, Sendable, Identifiable {
    public var id: String { tagName }
    public let version: String
    public let tagName: String
    public let releasePageURL: URL
    public let dmgDownloadURL: URL?
    public let releaseNotes: String

    public init(
        version: String,
        tagName: String,
        releasePageURL: URL,
        dmgDownloadURL: URL?,
        releaseNotes: String
    ) {
        self.version = version
        self.tagName = tagName
        self.releasePageURL = releasePageURL
        self.dmgDownloadURL = dmgDownloadURL
        self.releaseNotes = releaseNotes
    }

    /// Best URL to open when the user clicks Download Update (prefers direct notarized `.dmg`).
    public var preferredDownloadURL: URL {
        dmgDownloadURL ?? releasePageURL
    }
}

/// Zero-dependency, privacy-respecting GitHub Releases update checker for PrismCam Studio.
/// Queries only the public GitHub Releases endpoint with zero telemetry, cookies, or tracking.
public enum AppUpdateChecker {
    public static let releasesAPIURL = URL(string: "https://api.github.com/repos/prismcam-studio/prismcam-studio/releases/latest")!
    public static let releasesWebURL = URL(string: "https://github.com/prismcam-studio/prismcam-studio/releases/latest")!
    public static let homebrewUpgradeCommand = "brew upgrade --cask prismcam-studio"

    /// Current marketing version from `Info.plist` (e.g. `"1.2.1"`).
    public static func currentAppVersion(bundle: Bundle = .main) -> String {
        if let short = bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String,
           !short.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return short.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return "1.2.1"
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

    private struct GitHubReleasePayload: Decodable {
        struct Asset: Decodable {
            let name: String
            let browser_download_url: String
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
        let dmgURL = payload.assets?
            .first(where: { $0.name.lowercased().hasSuffix(".dmg") })
            .flatMap { URL(string: $0.browser_download_url) }

        return AppReleaseInfo(
            version: normalizedVersion,
            tagName: tag,
            releasePageURL: pageURL,
            dmgDownloadURL: dmgURL,
            releaseNotes: (payload.body ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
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
        request.setValue("PrismCamStudio/\(localVersion)", forHTTPHeaderField: "User-Agent")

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
}
