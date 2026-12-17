import CryptoKit
import Foundation

public enum GitHubReleaseError: LocalizedError, Sendable {
    case httpStatus(Int)
    case responseTooLarge
    case invalidJSON
    case foreignDownloadURL(String)
    case invalidSize(String)
    case missingDigest(String)
    case missingAsset(String)
    case invalidRedirectHost
    case lengthMismatch
    case sha256Mismatch
    case invalidUpdateMetadata

    public var errorDescription: String? {
        switch self {
        case .httpStatus(let code):
            return "请求 GitHub 更新信息失败 (HTTP \(code))。"
        case .responseTooLarge:
            return "更新信息过大。"
        case .invalidJSON:
            return "更新信息格式无效。"
        case .foreignDownloadURL(let message):
            return message
        case .invalidSize(let message):
            return message
        case .missingDigest(let message):
            return message
        case .missingAsset(let message):
            return message
        case .invalidRedirectHost:
            return "更新下载重定向无效。"
        case .lengthMismatch:
            return "更新包长度不符。"
        case .sha256Mismatch:
            return "更新包 SHA-256 校验失败，已取消安装。"
        case .invalidUpdateMetadata:
            return "更新信息无效。"
        }
    }
}

public struct SemanticVersion: Comparable, Equatable, Sendable {
    public let major: Int
    public let minor: Int
    public let patch: Int

    public init?(string: String) {
        let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
        let stripped = trimmed.hasPrefix("v") || trimmed.hasPrefix("V")
            ? String(trimmed.dropFirst())
            : trimmed
        let parts = stripped.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3,
              let maj = Int(parts[0]), maj >= 0,
              let min = Int(parts[1]), min >= 0,
              let pat = Int(parts[2]), pat >= 0 else {
            return nil
        }
        self.major = maj
        self.minor = min
        self.patch = pat
    }

    public var stringValue: String {
        "\(major).\(minor).\(patch)"
    }

    public static func < (lhs: SemanticVersion, rhs: SemanticVersion) -> Bool {
        if lhs.major != rhs.major { return lhs.major < rhs.major }
        if lhs.minor != rhs.minor { return lhs.minor < rhs.minor }
        return lhs.patch < rhs.patch
    }
}

public final class GitHubReleaseClient: @unchecked Sendable {
    public static let repository = "DrivingGodJ/DormCast"
    public static let releasePageURL = URL(string: "https://github.com/\(repository)/releases/latest")!
    public static let releasesListPageURL = URL(string: "https://github.com/\(repository)/releases")!

    private static let apiLatestURL = URL(string: "https://api.github.com/repos/\(repository)/releases/latest")!
    private static let fallbackUpdateJSONURL = URL(string: "https://github.com/\(repository)/releases/latest/download/update.json")!

    private static let maximumMetadataBytes = 1024 * 1024
    private static let maximumInstallerSize: Int64 = 300 * 1024 * 1024
    private static let maximumApkSize: Int64 = 100 * 1024 * 1024

    private let session: URLSession
    private let ownsSession: Bool
    private let redirectDelegate: GitHubRedirectDelegate?

    public init(session: URLSession? = nil) {
        if let session {
            self.session = session
            self.ownsSession = false
            self.redirectDelegate = nil
        } else {
            let delegate = GitHubRedirectDelegate()
            let config = URLSessionConfiguration.ephemeral
            config.timeoutIntervalForRequest = 25
            config.timeoutIntervalForResource = 15 * 60
            self.session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
            self.ownsSession = true
            self.redirectDelegate = delegate
        }
    }

    deinit {
        if ownsSession {
            session.invalidateAndCancel()
        }
    }

    public func check(currentVersion: String) async throws -> ReleaseUpdateInfo? {
        let data = try await fetchLatestMetadata(currentVersion: currentVersion)
        return try Self.parse(data, currentVersion: currentVersion)
    }

    public func checkSilently(currentVersion: String) async -> ReleaseUpdateInfo? {
        do {
            return try await check(currentVersion: currentVersion)
        } catch {
            if !Task.isCancelled {
                AppLog.write("Silent update check failed", error: error, level: .debug, category: "GitHubReleaseClient")
            }
            return nil
        }
    }

    public func findLatestMacOSInstaller(currentVersion: String) async throws -> ReleaseAssetInfo {
        let data = try await fetchLatestMetadata(currentVersion: currentVersion)
        guard let asset = try Self.parseMacOSInstaller(data) else {
            throw GitHubReleaseError.missingAsset("最新发布版本中未包含 macOS 安装包，请前往官方 Release 页面查看。")
        }
        return asset
    }

    public func findLatestApk(currentVersion: String) async throws -> ReleaseAssetInfo {
        let data = try await fetchLatestMetadata(currentVersion: currentVersion)
        guard let asset = try Self.parseApk(data) else {
            throw GitHubReleaseError.missingAsset("最新发布版本中未包含安卓接收端 APK，请前往官方 Release 页面查看。")
        }
        return asset
    }

    public func findLatestWindowsInstaller(currentVersion: String) async throws -> ReleaseAssetInfo {
        let data = try await fetchLatestMetadata(currentVersion: currentVersion)
        guard let asset = try Self.parseWindowsInstaller(data) else {
            throw GitHubReleaseError.missingAsset("最新发布版本中未包含 Windows 安装包，请前往官方 Release 页面查看。")
        }
        return asset
    }

    public func download(
        update: ReleaseUpdateInfo,
        toDirectory directory: URL,
        progress: (@Sendable (Double) -> Void)? = nil
    ) async throws -> URL {
        guard let parsedVersion = SemanticVersion(string: update.version) else {
            throw GitHubReleaseError.invalidUpdateMetadata
        }
        let ver = parsedVersion.stringValue
        let dmgURL = "https://github.com/\(Self.repository)/releases/download/v\(ver)/DormCast-\(ver)-macOS-arm64.dmg"
        let zipURL = "https://github.com/\(Self.repository)/releases/download/v\(ver)/DormCast-\(ver)-macOS-arm64.zip"
        let actualURL = update.downloadURL.absoluteString
        let ext: String
        if actualURL == dmgURL {
            ext = "dmg"
        } else if actualURL == zipURL {
            ext = "zip"
        } else {
            throw GitHubReleaseError.invalidUpdateMetadata
        }

        guard update.size > 0,
              update.size <= Self.maximumInstallerSize,
              Self.isValidHexSHA256(update.sha256) else {
            throw GitHubReleaseError.invalidUpdateMetadata
        }

        let destination = directory.appendingPathComponent("DormCast-\(ver)-\(UUID().uuidString).\(ext)")
        let asset = ReleaseAssetInfo(
            name: "DormCast-\(ver)-macOS-arm64.\(ext)",
            version: ver,
            downloadURL: update.downloadURL,
            size: update.size,
            sha256: update.sha256.lowercased()
        )
        return try await downloadAsset(asset, to: destination, maxSize: Self.maximumInstallerSize, progress: progress)
    }

    public func downloadAsset(
        _ asset: ReleaseAssetInfo,
        to destinationURL: URL,
        progress: (@Sendable (Double) -> Void)? = nil
    ) async throws -> URL {
        let maxSize = asset.name.lowercased().hasSuffix(".apk")
            ? Self.maximumApkSize
            : Self.maximumInstallerSize
        return try await downloadAsset(asset, to: destinationURL, maxSize: maxSize, progress: progress)
    }

    // MARK: - Parsers

    public static func parse(_ data: Data, currentVersion: String) throws -> ReleaseUpdateInfo? {
        guard let currentSemver = SemanticVersion(string: currentVersion) else {
            throw GitHubReleaseError.invalidUpdateMetadata
        }
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw GitHubReleaseError.invalidJSON
        }

        if (root["draft"] as? Bool) == true || (root["prerelease"] as? Bool) == true {
            return nil
        }

        guard let tag = root["tag_name"] as? String,
              tag.range(of: #"^v[0-9]+\.[0-9]+\.[0-9]+$"#, options: .regularExpression) != nil,
              let releaseSemver = SemanticVersion(string: tag),
              releaseSemver > currentSemver else {
            return nil
        }

        let versionStr = releaseSemver.stringValue
        let preferredNames = [
            "DormCast-\(versionStr)-macOS-arm64.dmg",
            "DormCast-\(versionStr)-macOS-arm64.zip"
        ]

        let assets = (root["assets"] as? [[String: Any]]) ?? []
        for targetName in preferredNames {
            for asset in assets {
                guard let name = asset["name"] as? String, name == targetName else { continue }

                let expectedURL = "https://github.com/\(repository)/releases/download/\(tag)/\(name)"
                guard (asset["browser_download_url"] as? String) == expectedURL,
                      let downloadURL = URL(string: expectedURL) else {
                    throw GitHubReleaseError.foreignDownloadURL("更新包地址不属于官方仓库。")
                }

                let size = (asset["size"] as? NSNumber)?.int64Value ?? -1
                guard size > 0, size <= maximumInstallerSize else {
                    throw GitHubReleaseError.invalidSize("更新包大小无效。")
                }

                let digest = (asset["digest"] as? String) ?? ""
                guard let sha256 = extractSHA256Digest(digest) else {
                    throw GitHubReleaseError.missingDigest("该 Release 缺少 SHA-256 校验信息，请从官方 Release 页面手动下载。")
                }

                let notes = (root["body"] as? String) ?? ""
                let importance = resolveImportance(root: root, notes: notes)

                return ReleaseUpdateInfo(
                    version: versionStr,
                    notes: notes,
                    downloadURL: downloadURL,
                    size: size,
                    sha256: sha256,
                    importance: importance
                )
            }
        }

        throw GitHubReleaseError.missingAsset("新版本尚未提供 macOS arm64 安装包，请稍后再试。")
    }

    public static func parseMacOSInstaller(_ data: Data) throws -> ReleaseAssetInfo? {
        if let dmg = try parseAsset(
            data,
            namePattern: #"^DormCast-[0-9]+\.[0-9]+\.[0-9]+-macOS-arm64\.dmg$"#,
            maxSize: maximumInstallerSize,
            foreignMessage: "安装包地址不属于官方仓库。",
            sizeMessage: "安装包大小无效。",
            digestMessage: "该 Release 缺少安装包的 SHA-256 校验信息，请从官方 Release 页面手动下载。",
            extractVersion: { name in
                String(name.dropFirst("DormCast-".count).dropLast("-macOS-arm64.dmg".count))
            }
        ) {
            return dmg
        }

        return try parseAsset(
            data,
            namePattern: #"^DormCast-[0-9]+\.[0-9]+\.[0-9]+-macOS-arm64\.zip$"#,
            maxSize: maximumInstallerSize,
            foreignMessage: "安装包地址不属于官方仓库。",
            sizeMessage: "安装包大小无效。",
            digestMessage: "该 Release 缺少安装包的 SHA-256 校验信息，请从官方 Release 页面手动下载。",
            extractVersion: { name in
                String(name.dropFirst("DormCast-".count).dropLast("-macOS-arm64.zip".count))
            }
        )
    }

    public static func parseApk(_ data: Data) throws -> ReleaseAssetInfo? {
        try parseAsset(
            data,
            namePattern: #"^DormCast-Receiver-[0-9]+\.[0-9]+\.[0-9]+\.apk$"#,
            maxSize: maximumApkSize,
            foreignMessage: "APK 下载地址不属于官方仓库。",
            sizeMessage: "APK 安装包大小无效。",
            digestMessage: "该 Release 缺少 APK 的 SHA-256 校验信息，请从官方 Release 页面手动下载。",
            extractVersion: { name in
                String(name.dropFirst("DormCast-Receiver-".count).dropLast(".apk".count))
            }
        )
    }

    public static func parseWindowsInstaller(_ data: Data) throws -> ReleaseAssetInfo? {
        try parseAsset(
            data,
            namePattern: #"^DormCast-[0-9]+\.[0-9]+\.[0-9]+-Setup-x64\.exe$"#,
            maxSize: maximumInstallerSize,
            foreignMessage: "安装包地址不属于官方仓库。",
            sizeMessage: "安装包大小无效。",
            digestMessage: "该 Release 缺少安装包的 SHA-256 校验信息，请从官方 Release 页面手动下载。",
            extractVersion: { name in
                String(name.dropFirst("DormCast-".count).dropLast("-Setup-x64.exe".count))
            }
        )
    }

    private static func parseAsset(
        _ data: Data,
        namePattern: String,
        maxSize: Int64,
        foreignMessage: String,
        sizeMessage: String,
        digestMessage: String,
        extractVersion: (String) -> String
    ) throws -> ReleaseAssetInfo? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw GitHubReleaseError.invalidJSON
        }

        if (root["draft"] as? Bool) == true || (root["prerelease"] as? Bool) == true {
            return nil
        }

        guard let tag = root["tag_name"] as? String,
              tag.range(of: #"^v[0-9]+\.[0-9]+\.[0-9]+$"#, options: .regularExpression) != nil,
              let releaseSemver = SemanticVersion(string: tag) else {
            return nil
        }

        let assets = (root["assets"] as? [[String: Any]]) ?? []
        for asset in assets {
            let name = (asset["name"] as? String) ?? ""
            guard name.range(of: namePattern, options: .regularExpression) != nil else { continue }

            let expectedURL = "https://github.com/\(repository)/releases/download/\(tag)/\(name)"
            guard (asset["browser_download_url"] as? String) == expectedURL,
                  let downloadURL = URL(string: expectedURL) else {
                throw GitHubReleaseError.foreignDownloadURL(foreignMessage)
            }

            let size = (asset["size"] as? NSNumber)?.int64Value ?? -1
            guard size > 0, size <= maxSize else {
                throw GitHubReleaseError.invalidSize(sizeMessage)
            }

            let digest = (asset["digest"] as? String) ?? ""
            guard let sha256 = extractSHA256Digest(digest) else {
                throw GitHubReleaseError.missingDigest(digestMessage)
            }

            let parsedVersion = SemanticVersion(string: extractVersion(name))?.stringValue ?? releaseSemver.stringValue
            return ReleaseAssetInfo(
                name: name,
                version: parsedVersion,
                downloadURL: downloadURL,
                size: size,
                sha256: sha256
            )
        }

        return nil
    }

    // MARK: - Networking & Streaming Download

    private func fetchLatestMetadata(currentVersion: String) async throws -> Data {
        do {
            return try await readLatestJSON(url: Self.apiLatestURL, currentVersion: currentVersion, isGitHubAPI: true)
        } catch GitHubReleaseError.httpStatus(404) {
            throw GitHubReleaseError.httpStatus(404)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            // Fallback to update.json attached to latest release when anonymous REST API quota is exhausted or unreachable.
            return try await readLatestJSON(url: Self.fallbackUpdateJSONURL, currentVersion: currentVersion, isGitHubAPI: false)
        }
    }

    private func readLatestJSON(url: URL, currentVersion: String, isGitHubAPI: Bool) async throws -> Data {
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = 25
        request.setValue("DormCast/\(currentVersion)", forHTTPHeaderField: "User-Agent")
        request.setValue(isGitHubAPI ? "application/vnd.github+json" : "application/json", forHTTPHeaderField: "Accept")
        if isGitHubAPI {
            request.setValue("2026-03-10", forHTTPHeaderField: "X-GitHub-Api-Version")
        }

        let (bytes, response) = try await session.bytes(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw URLError(.badServerResponse)
        }
        guard (200...299).contains(http.statusCode) else {
            throw GitHubReleaseError.httpStatus(http.statusCode)
        }

        var collected = Data()
        var chunk = [UInt8]()
        chunk.reserveCapacity(16_384)
        for try await byte in bytes {
            chunk.append(byte)
            if chunk.count >= 16_384 {
                if collected.count + chunk.count > Self.maximumMetadataBytes {
                    throw GitHubReleaseError.responseTooLarge
                }
                collected.append(contentsOf: chunk)
                chunk.removeAll(keepingCapacity: true)
            }
        }
        if !chunk.isEmpty {
            if collected.count + chunk.count > Self.maximumMetadataBytes {
                throw GitHubReleaseError.responseTooLarge
            }
            collected.append(contentsOf: chunk)
        }
        return collected
    }

    private func downloadAsset(
        _ asset: ReleaseAssetInfo,
        to destinationURL: URL,
        maxSize: Int64,
        progress: (@Sendable (Double) -> Void)?
    ) async throws -> URL {
        let expectedPrefix = "https://github.com/\(Self.repository)/releases/download/v"
        guard asset.downloadURL.absoluteString.hasPrefix(expectedPrefix),
              asset.size > 0,
              asset.size <= maxSize,
              Self.isValidHexSHA256(asset.sha256) else {
            throw GitHubReleaseError.invalidUpdateMetadata
        }

        let directory = destinationURL.deletingLastPathComponent()
        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)

        let tempURL = directory.appendingPathComponent("\(destinationURL.lastPathComponent).\(UUID().uuidString).tmp")
        defer {
            if fm.fileExists(atPath: tempURL.path) {
                try? fm.removeItem(at: tempURL)
            }
        }

        var request = URLRequest(url: asset.downloadURL)
        request.httpMethod = "GET"
        request.timeoutInterval = 15 * 60
        request.setValue("DormCast-Updater/1.0", forHTTPHeaderField: "User-Agent")

        let (bytes, response) = try await session.bytes(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw URLError(.badServerResponse)
        }
        guard (200...299).contains(http.statusCode) else {
            throw GitHubReleaseError.httpStatus(http.statusCode)
        }
        guard Self.isAllowedGitHubURL(http.url) else {
            throw GitHubReleaseError.invalidRedirectHost
        }

        if http.expectedContentLength > 0, http.expectedContentLength != asset.size {
            throw GitHubReleaseError.lengthMismatch
        }

        fm.createFile(atPath: tempURL.path, contents: nil)
        let handle = try FileHandle(forWritingTo: tempURL)
        var handleClosed = false
        defer {
            if !handleClosed {
                try? handle.close()
            }
        }

        var hasher = SHA256()
        var total: Int64 = 0
        var chunk = [UInt8]()
        chunk.reserveCapacity(65_536)

        for try await byte in bytes {
            try Task.checkCancellation()
            chunk.append(byte)
            if chunk.count >= 65_536 {
                total += Int64(chunk.count)
                if total > asset.size {
                    throw GitHubReleaseError.invalidSize("文件超过声明大小。")
                }
                let dataChunk = Data(chunk)
                hasher.update(data: dataChunk)
                try handle.write(contentsOf: dataChunk)
                chunk.removeAll(keepingCapacity: true)
                progress?(Double(total) / Double(asset.size))
            }
        }

        if !chunk.isEmpty {
            total += Int64(chunk.count)
            if total > asset.size {
                throw GitHubReleaseError.invalidSize("文件超过声明大小。")
            }
            let dataChunk = Data(chunk)
            hasher.update(data: dataChunk)
            try handle.write(contentsOf: dataChunk)
            progress?(Double(total) / Double(asset.size))
        }

        try handle.close()
        handleClosed = true

        guard total == asset.size else {
            throw GitHubReleaseError.lengthMismatch
        }

        let digestHex = hasher.finalize().map { String(format: "%02x", $0) }.joined()
        guard constantTimeEqual(digestHex, asset.sha256.lowercased()) else {
            throw GitHubReleaseError.sha256Mismatch
        }

        if fm.fileExists(atPath: destinationURL.path) {
            _ = try fm.replaceItemAt(destinationURL, withItemAt: tempURL)
        } else {
            try fm.moveItem(at: tempURL, to: destinationURL)
        }
        return destinationURL
    }

    // MARK: - Validation Helpers

    private static func resolveImportance(root: [String: Any], notes: String) -> UpdateImportance {
        if let imp = root["importance"] as? String {
            return imp.trimmingCharacters(in: .whitespacesAndNewlines)
                .caseInsensitiveCompare("important") == .orderedSame
                ? .important
                : .normal
        }
        if notes.range(of: "<!-- dormcast-importance:important -->", options: .caseInsensitive) != nil
            || notes.range(of: "[重要更新]", options: .caseInsensitive) != nil
            || notes.range(of: "【重要更新】", options: .caseInsensitive) != nil {
            return .important
        }
        return .normal
    }

    private static func extractSHA256Digest(_ raw: String) -> String? {
        guard raw.range(of: #"^sha256:[a-fA-F0-9]{64}$"#, options: .regularExpression) != nil else {
            return nil
        }
        return String(raw.dropFirst("sha256:".count)).lowercased()
    }

    private static func isValidHexSHA256(_ raw: String) -> Bool {
        raw.range(of: #"^[a-fA-F0-9]{64}$"#, options: .regularExpression) != nil
    }

    fileprivate static func isAllowedGitHubURL(_ url: URL?) -> Bool {
        guard let url,
              url.scheme?.lowercased() == "https",
              let host = url.host?.lowercased() else {
            return false
        }
        return host == "github.com" || host.hasSuffix(".githubusercontent.com")
    }

    private func constantTimeEqual(_ a: String, _ b: String) -> Bool {
        let aBytes = Array(a.utf8)
        let bBytes = Array(b.utf8)
        guard aBytes.count == bBytes.count else { return false }
        var diff: UInt8 = 0
        for i in 0..<aBytes.count {
            diff |= aBytes[i] ^ bBytes[i]
        }
        return diff == 0
    }
}

private final class GitHubRedirectDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        if GitHubReleaseClient.isAllowedGitHubURL(request.url) {
            completionHandler(request)
        } else {
            completionHandler(nil)
        }
    }
}
