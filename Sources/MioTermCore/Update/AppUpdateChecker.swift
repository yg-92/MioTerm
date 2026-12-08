import CryptoKit
import Foundation

/// 语义化版本号比较（支持 `v0.1.160`、`0.1.160` 等格式）。
public struct SemanticVersion: Comparable, Equatable, Sendable {
    public let major: Int
    public let minor: Int
    public let patch: Int

    public init?(parsing raw: String) {
        var trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("v") || trimmed.hasPrefix("V") {
            trimmed.removeFirst()
        }
        if let dash = trimmed.firstIndex(of: "-") {
            trimmed = String(trimmed[..<dash])
        }
        let parts = trimmed.split(separator: ".").compactMap { Int($0) }
        guard !parts.isEmpty else { return nil }
        self.major = parts[0]
        self.minor = parts.count > 1 ? parts[1] : 0
        self.patch = parts.count > 2 ? parts[2] : 0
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

public enum UpdateSource: String, Sendable {
    case gitee = "Gitee"
    case github = "GitHub"
}

public struct UpdateReleaseInfo: Equatable, Sendable {
    public let version: String
    public let tagName: String
    public let releaseNotes: String
    public let htmlURL: URL
    public let assetName: String
    public let downloadURL: URL
    public let fallbackDownloadURL: URL?
    public let checksumURL: URL?
    public let fallbackChecksumURL: URL?
    public let source: UpdateSource

    public init(
        version: String,
        tagName: String,
        releaseNotes: String,
        htmlURL: URL,
        assetName: String,
        downloadURL: URL,
        fallbackDownloadURL: URL? = nil,
        checksumURL: URL? = nil,
        fallbackChecksumURL: URL? = nil,
        source: UpdateSource
    ) {
        self.version = version
        self.tagName = tagName
        self.releaseNotes = releaseNotes
        self.htmlURL = htmlURL
        self.assetName = assetName
        self.downloadURL = downloadURL
        self.fallbackDownloadURL = fallbackDownloadURL
        self.checksumURL = checksumURL
        self.fallbackChecksumURL = fallbackChecksumURL
        self.source = source
    }
}

public enum AppUpdateCheckResult: Equatable, Sendable {
    case upToDate(currentVersion: String)
    case updateAvailable(UpdateReleaseInfo)
}

public enum AppUpdateError: LocalizedError, Equatable {
    case allSourcesFailed(String)
    case noMatchingAsset(version: String, arch: String)
    case downloadFailed(String)
    case checksumMismatch(expected: String, actual: String)
    case extractionFailed(String)
    case invalidAppBundle(String)
    case installFailed(String)

    public var errorDescription: String? {
        switch self {
        case .allSourcesFailed(let detail):
            return "无法连接到 Gitee 或 GitHub 更新源：\(detail)"
        case .noMatchingAsset(let version, let arch):
            return "版本 v\(version) 尚未上传适配 \(arch) 架构的安装包"
        case .downloadFailed(let detail):
            return "下载更新包失败：\(detail)"
        case .checksumMismatch(let expected, let actual):
            return "安装包 SHA-256 校验失败（期望 \(expected.prefix(12))…，实际 \(actual.prefix(12))…）"
        case .extractionFailed(let detail):
            return "解压更新包失败：\(detail)"
        case .invalidAppBundle(let detail):
            return "更新包中未找到有效的 MioTerm.app：\(detail)"
        case .installFailed(let detail):
            return "安装更新失败：\(detail)"
        }
    }
}

/// 依托 Gitee + GitHub Releases 的双源应用更新检查、校验与安装器。
public final class AppUpdateChecker: Sendable {
    public static let giteeLatestReleaseURL = URL(string: "https://gitee.com/api/v5/repos/yg92/mio-term/releases/latest")!
    public static let githubLatestReleaseURL = URL(string: "https://api.github.com/repos/yg-92/MioTerm/releases/latest")!
    public static let giteeReleasesPageURL = URL(string: "https://gitee.com/yg92/mio-term/releases")!
    public static let githubReleasesPageURL = URL(string: "https://github.com/yg-92/MioTerm/releases")!

    private let session: URLSession

    public init(session: URLSession? = nil) {
        if let session {
            self.session = session
        } else {
            let config = URLSessionConfiguration.ephemeral
            config.timeoutIntervalForRequest = 12
            config.timeoutIntervalForResource = 300
            self.session = URLSession(configuration: config)
        }
    }

    public static var currentArch: String {
        #if arch(arm64)
        return "arm64"
        #elseif arch(x86_64)
        return "x86_64"
        #else
        return "arm64"
        #endif
    }

    public static var currentBundleVersion: String {
        (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "0.0.0"
    }

    /// 并发查询 Gitee（国内优先）与 GitHub Releases，自动选取可用且版本最高的发行版。
    public func checkForUpdates(
        currentVersion: String = AppUpdateChecker.currentBundleVersion,
        arch: String = AppUpdateChecker.currentArch
    ) async throws -> AppUpdateCheckResult {
        guard let currentSemver = SemanticVersion(parsing: currentVersion) else {
            return .upToDate(currentVersion: currentVersion)
        }

        async let giteeAttempt = fetchLatest(from: Self.giteeLatestReleaseURL, source: .gitee, arch: arch)
        async let githubAttempt = fetchLatest(from: Self.githubLatestReleaseURL, source: .github, arch: arch)

        let (giteeResult, githubResult) = await (giteeAttempt, githubAttempt)

        var candidates: [ParsedRelease] = []
        var errors: [String] = []
        switch giteeResult {
        case .success(let rel): candidates.append(rel)
        case .failure(let err): errors.append("Gitee: \(err.localizedDescription)")
        }
        switch githubResult {
        case .success(let rel): candidates.append(rel)
        case .failure(let err): errors.append("GitHub: \(err.localizedDescription)")
        }

        guard !candidates.isEmpty else {
            throw AppUpdateError.allSourcesFailed(errors.joined(separator: "；"))
        }

        // 优先取版本号最高者；同版本号优先 Gitee（国内直连下载快）。
        let sorted = candidates.sorted { lhs, rhs in
            if lhs.semver != rhs.semver {
                return lhs.semver > rhs.semver
            }
            return lhs.source == .gitee && rhs.source != .gitee
        }

        guard let best = sorted.first else {
            return .upToDate(currentVersion: currentSemver.stringValue)
        }

        guard best.semver > currentSemver else {
            return .upToDate(currentVersion: currentSemver.stringValue)
        }

        guard let primaryAsset = best.matchedAsset else {
            throw AppUpdateError.noMatchingAsset(version: best.semver.stringValue, arch: arch)
        }

        // 若另一源也有同版本的匹配包，作为下载失败时的自动回退地址。
        let sibling = candidates.first { $0.source != best.source && $0.semver == best.semver }
        let fallbackAsset = sibling?.matchedAsset

        let info = UpdateReleaseInfo(
            version: best.semver.stringValue,
            tagName: best.tagName,
            releaseNotes: best.body,
            htmlURL: best.htmlURL,
            assetName: primaryAsset.name,
            downloadURL: primaryAsset.downloadURL,
            fallbackDownloadURL: fallbackAsset?.downloadURL,
            checksumURL: best.checksumAsset?.downloadURL,
            fallbackChecksumURL: sibling?.checksumAsset?.downloadURL,
            source: best.source
        )
        return .updateAvailable(info)
    }

    /// 流式下载更新包到本地临时目录，并在存在 checksums.txt 时自动执行 SHA-256 校验。
    public func downloadUpdate(
        _ info: UpdateReleaseInfo,
        progress: @escaping @Sendable (_ receivedBytes: Int64, _ totalBytes: Int64) -> Void
    ) async throws -> URL {
        let stagingDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("MioTermUpdate", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: stagingDir, withIntermediateDirectories: true)
        let destURL = stagingDir.appendingPathComponent(info.assetName)

        let downloadURLs = [info.downloadURL, info.fallbackDownloadURL].compactMap { $0 }
        var lastError: Error?
        var downloaded = false

        for url in downloadURLs {
            do {
                try await streamDownload(from: url, to: destURL, progress: progress)
                downloaded = true
                break
            } catch {
                lastError = error
                try? FileManager.default.removeItem(at: destURL)
            }
        }

        guard downloaded else {
            try? FileManager.default.removeItem(at: stagingDir)
            throw AppUpdateError.downloadFailed(lastError?.localizedDescription ?? "未知网络错误")
        }

        // 若 Release 中提供了 checksums.txt，则校验 SHA-256。
        let checksumURLs = [info.checksumURL, info.fallbackChecksumURL].compactMap { $0 }
        if !checksumURLs.isEmpty {
            if let expectedHash = await fetchExpectedSHA256(forAsset: info.assetName, from: checksumURLs) {
                let actualHash = try Self.sha256Hex(of: destURL)
                if actualHash.lowercased() != expectedHash.lowercased() {
                    try? FileManager.default.removeItem(at: stagingDir)
                    throw AppUpdateError.checksumMismatch(expected: expectedHash, actual: actualHash)
                }
            }
        }

        return destURL
    }

    /// 解压并替换当前运行中的 `.app`，随后自动重启新版应用。
    public static func installAndRelaunch(
        zipURL: URL,
        targetBundleURL: URL = Bundle.main.bundleURL,
        currentPID: Int32 = ProcessInfo.processInfo.processIdentifier
    ) throws {
        let workDir = zipURL.deletingLastPathComponent()
        let extractDir = workDir.appendingPathComponent("extracted", isDirectory: true)
        try FileManager.default.createDirectory(at: extractDir, withIntermediateDirectories: true)

        let ditto = Process()
        ditto.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        ditto.arguments = ["-xk", zipURL.path, extractDir.path]
        let errPipe = Pipe()
        ditto.standardError = errPipe
        try ditto.run()
        ditto.waitUntilExit()
        guard ditto.terminationStatus == 0 else {
            let errText = String(data: errPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            throw AppUpdateError.extractionFailed(errText.trimmingCharacters(in: .whitespacesAndNewlines))
        }

        guard let newAppURL = findAppBundle(in: extractDir) else {
            throw AppUpdateError.invalidAppBundle("压缩包中缺少 MioTerm.app")
        }

        let plistURL = newAppURL.appendingPathComponent("Contents/Info.plist")
        guard FileManager.default.fileExists(atPath: plistURL.path) else {
            throw AppUpdateError.invalidAppBundle("新版缺少 Info.plist")
        }

        let parentDir = targetBundleURL.deletingLastPathComponent()
        let needsElevation = !FileManager.default.isWritableFile(atPath: parentDir.path)

        let scriptURL = workDir.appendingPathComponent("apply_update.sh")
        let trashBackup = NSHomeDirectory() + "/.Trash/MioTerm-old-\(Int(Date().timeIntervalSince1970)).app"

        let quotedTarget = shellQuote(targetBundleURL.path)
        let quotedNewApp = shellQuote(newAppURL.path)
        let quotedBackup = shellQuote(trashBackup)
        let quotedWorkDir = shellQuote(workDir.path)

        let coreReplaceCommands = """
        if [ -e \(quotedTarget) ]; then
          mv \(quotedTarget) \(quotedBackup) || rm -rf \(quotedTarget)
        fi
        /usr/bin/ditto \(quotedNewApp) \(quotedTarget)
        /usr/bin/xattr -cr \(quotedTarget) 2>/dev/null || true
        """

        let replaceBlock: String
        if needsElevation {
            let escapedForAppleScript = coreReplaceCommands
                .replacingOccurrences(of: "\\", with: "\\\\")
                .replacingOccurrences(of: "\"", with: "\\\"")
                .replacingOccurrences(of: "\n", with: "; ")
            replaceBlock = """
            /usr/bin/osascript -e "do shell script \\"\(escapedForAppleScript)\\" with administrator privileges"
            """
        } else {
            replaceBlock = coreReplaceCommands
        }

        let script = """
        #!/bin/sh
        PID=\(currentPID)
        TRIES=0
        while kill -0 "$PID" 2>/dev/null && [ $TRIES -lt 100 ]; do
          sleep 0.1
          TRIES=$((TRIES + 1))
        done
        \(replaceBlock)
        /usr/bin/open -n \(quotedTarget)
        rm -rf \(quotedWorkDir)
        """

        try script.write(to: scriptURL, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: scriptURL.path)

        let launcher = Process()
        launcher.executableURL = URL(fileURLWithPath: "/bin/sh")
        launcher.arguments = ["-c", "nohup \(shellQuote(scriptURL.path)) >/dev/null 2>&1 &"]
        try launcher.run()
        launcher.waitUntilExit()
    }

    // MARK: - 内部解析与下载

    struct ParsedAsset: Equatable {
        let name: String
        let downloadURL: URL
    }

    struct ParsedRelease: Equatable {
        let source: UpdateSource
        let tagName: String
        let semver: SemanticVersion
        let body: String
        let htmlURL: URL
        let matchedAsset: ParsedAsset?
        let checksumAsset: ParsedAsset?
    }

    private func fetchLatest(from url: URL, source: UpdateSource, arch: String) async -> Result<ParsedRelease, Error> {
        var req = URLRequest(url: url)
        req.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        req.setValue("MioTerm/\(Self.currentBundleVersion)", forHTTPHeaderField: "User-Agent")
        do {
            let (data, response) = try await session.data(for: req)
            if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                return .failure(NSError(domain: "MioTermUpdate", code: http.statusCode, userInfo: [
                    NSLocalizedDescriptionKey: "HTTP \(http.statusCode)"
                ]))
            }
            guard let parsed = Self.parseReleaseJSON(data, source: source, arch: arch) else {
                return .failure(NSError(domain: "MioTermUpdate", code: -1, userInfo: [
                    NSLocalizedDescriptionKey: "返回格式无效"
                ]))
            }
            return .success(parsed)
        } catch {
            return .failure(error)
        }
    }

    static func parseReleaseJSON(_ data: Data, source: UpdateSource, arch: String) -> ParsedRelease? {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let tagName = obj["tag_name"] as? String,
              let semver = SemanticVersion(parsing: tagName) else {
            return nil
        }

        let body = (obj["body"] as? String) ?? ""
        let defaultPage = source == .gitee ? giteeReleasesPageURL : githubReleasesPageURL
        let htmlURL = (obj["html_url"] as? String).flatMap(URL.init(string:)) ?? defaultPage

        let rawAssets = (obj["assets"] as? [[String: Any]]) ?? []
        let assets: [ParsedAsset] = rawAssets.compactMap { item in
            guard let name = item["name"] as? String,
                  let urlString = item["browser_download_url"] as? String,
                  let url = URL(string: urlString) else { return nil }
            return ParsedAsset(name: name, downloadURL: url)
        }

        let matched = selectMatchingAsset(from: assets, arch: arch)
        let checksum = assets.first {
            let lower = $0.name.lowercased()
            return lower == "checksums.txt" || lower == "sha256sums.txt" || lower.hasSuffix(".sha256")
        }

        return ParsedRelease(
            source: source,
            tagName: tagName,
            semver: semver,
            body: body,
            htmlURL: htmlURL,
            matchedAsset: matched,
            checksumAsset: checksum
        )
    }

    static func selectMatchingAsset(from assets: [ParsedAsset], arch: String) -> ParsedAsset? {
        let zipAssets = assets.filter { $0.name.lowercased().hasSuffix(".zip") }
        let normalizedArch = arch.lowercased()
        if let exact = zipAssets.first(where: { $0.name.lowercased().contains("-\(normalizedArch).zip") }) {
            return exact
        }
        if let contains = zipAssets.first(where: { $0.name.lowercased().contains(normalizedArch) }) {
            return contains
        }
        if let universal = zipAssets.first(where: { $0.name.lowercased().contains("universal") }) {
            return universal
        }
        return zipAssets.first
    }

    private func streamDownload(
        from url: URL,
        to destURL: URL,
        progress: @escaping @Sendable (_ receivedBytes: Int64, _ totalBytes: Int64) -> Void
    ) async throws {
        var req = URLRequest(url: url)
        req.setValue("MioTerm/\(Self.currentBundleVersion)", forHTTPHeaderField: "User-Agent")
        let (bytes, response) = try await session.bytes(for: req)
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw NSError(domain: "MioTermUpdate", code: http.statusCode, userInfo: [
                NSLocalizedDescriptionKey: "HTTP \(http.statusCode)"
            ])
        }

        let expectedTotal = response.expectedContentLength
        FileManager.default.createFile(atPath: destURL.path, contents: nil)
        let handle = try FileHandle(forWritingTo: destURL)
        defer { try? handle.close() }

        var buffer = Data()
        buffer.reserveCapacity(65_536)
        var received: Int64 = 0
        var lastReported: Int64 = 0

        for try await byte in bytes {
            try Task.checkCancellation()
            buffer.append(byte)
            if buffer.count >= 65_536 {
                try handle.write(contentsOf: buffer)
                received += Int64(buffer.count)
                buffer.removeAll(keepingCapacity: true)
                if received - lastReported >= 131_072 {
                    lastReported = received
                    progress(received, expectedTotal)
                }
            }
        }
        if !buffer.isEmpty {
            try handle.write(contentsOf: buffer)
            received += Int64(buffer.count)
        }
        progress(received, expectedTotal)
    }

    private func fetchExpectedSHA256(forAsset assetName: String, from urls: [URL]) async -> String? {
        for url in urls {
            var req = URLRequest(url: url)
            req.setValue("MioTerm/\(Self.currentBundleVersion)", forHTTPHeaderField: "User-Agent")
            guard let (data, response) = try? await session.data(for: req) else { continue }
            if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) { continue }
            guard let text = String(data: data, encoding: .utf8) else { continue }
            if let hash = Self.parseSHA256(forAsset: assetName, in: text) {
                return hash
            }
        }
        return nil
    }

    static func parseSHA256(forAsset assetName: String, in checksumsText: String) -> String? {
        for rawLine in checksumsText.split(separator: "\n") {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if line.isEmpty { continue }
            let parts = line.split(whereSeparator: { $0 == " " || $0 == "\t" })
            guard parts.count >= 2 else { continue }
            let hash = String(parts[0])
            let fileToken = String(parts[1]).trimmingCharacters(in: CharacterSet(charactersIn: "*"))
            let fileBase = (fileToken as NSString).lastPathComponent
            if fileBase == assetName, hash.count == 64 {
                return hash
            }
        }
        return nil
    }

    static func sha256Hex(of fileURL: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: fileURL)
        defer { try? handle.close() }
        var hasher = SHA256()
        while true {
            let chunk = try handle.read(upToCount: 1024 * 1024) ?? Data()
            if chunk.isEmpty { break }
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private static func findAppBundle(in directory: URL) -> URL? {
        guard let enumerator = FileManager.default.enumerator(
            at: directory,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else { return nil }
        for case let url as URL in enumerator {
            if url.lastPathComponent == "MioTerm.app" {
                return url
            }
        }
        return nil
    }

    private static func shellQuote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}
