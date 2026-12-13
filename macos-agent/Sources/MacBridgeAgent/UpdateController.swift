import AppKit
import CryptoKit
import Foundation
import MacBridgeCore

/// 从 GitHub Releases 检查并安装 macOS 客户端更新。
/// 不使用 Sparkle（ad-hoc 签名无 Developer ID）；直接读取 GitHub Releases API，
/// 校验 SHA256 与代码签名后交给独立脚本在应用退出后原地替换并回滚保护。
@MainActor
final class UpdateController: ObservableObject {
    enum State: Equatable {
        case idle
        case checking
        case upToDate
        case available(UpdateInfo)
        case downloading
        case installing
        case failed(String)
    }

    struct UpdateInfo: Equatable {
        let version: String
        let pageURL: URL
        let assetURL: URL
        let assetName: String
        let sha256: String
    }

    @Published private(set) var state: State = .idle
    @Published private(set) var lastCheck: Date?
    @Published var autoCheckUpdates: Bool {
        didSet {
            UserDefaults.standard.set(autoCheckUpdates, forKey: Self.autoCheckKey)
            if autoCheckUpdates {
                start()
            } else {
                stop()
            }
        }
    }

    let currentVersion: String

    var isBusy: Bool {
        switch state {
        case .checking, .downloading, .installing: return true
        default: return false
        }
    }

    private static let autoCheckKey = "autoCheckUpdates"
    private static let lastCheckKey = "lastUpdateCheck"
    private let repository = "iceunlim/macbridge"
    private let session: URLSession
    private var backgroundTask: Task<Void, Never>?

    init() {
        currentVersion = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.0.0"
        if UserDefaults.standard.object(forKey: Self.autoCheckKey) == nil {
            autoCheckUpdates = true
        } else {
            autoCheckUpdates = UserDefaults.standard.bool(forKey: Self.autoCheckKey)
        }
        lastCheck = UserDefaults.standard.object(forKey: Self.lastCheckKey) as? Date

        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 15
        cfg.timeoutIntervalForResource = 120
        cfg.waitsForConnectivity = false
        session = URLSession(configuration: cfg)
    }

    /// 启动后延迟 30 秒检查一次，之后每 24 小时检查一次。
    func start() {
        guard autoCheckUpdates else { return }
        backgroundTask?.cancel()
        backgroundTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 30_000_000_000)
            guard !Task.isCancelled else { return }
            await self?.check()

            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 86_400_000_000_000)
                guard !Task.isCancelled else { return }
                await self?.check()
            }
        }
    }

    func stop() {
        backgroundTask?.cancel()
        backgroundTask = nil
    }

    func check() async {
        guard !isBusy else { return }
        state = .checking
        do {
            let match = try await fetchLatestMacRelease()
            let now = Date()
            lastCheck = now
            UserDefaults.standard.set(now, forKey: Self.lastCheckKey)

            guard let match, ReleaseVersion.compare(match.version, currentVersion) > 0 else {
                state = .upToDate
                return
            }
            let sha256: String
            if let direct = ReleaseChecksum.extractDigest(match.asset.digest) {
                sha256 = direct
            } else if let sums = match.release.assets.first(where: { $0.name == "SHA256SUMS" }),
                      let parsed = try await fetchChecksum(from: sums.browserDownloadURL, filename: match.asset.name) {
                sha256 = parsed
            } else {
                throw UpdateError.missingChecksum
            }

            state = .available(UpdateInfo(
                version: match.version,
                pageURL: match.release.htmlURL,
                assetURL: match.asset.browserDownloadURL,
                assetName: match.asset.name,
                sha256: sha256
            ))
        } catch {
            state = .failed(error.localizedDescription)
        }
    }

    func installAvailable() async {
        guard case .available(let info) = state else { return }
        state = .downloading
        do {
            let archive = try await downloadAndVerify(info)
            defer { try? FileManager.default.removeItem(at: archive) }

            let staging = FileManager.default.temporaryDirectory
                .appendingPathComponent("MacBridge-update-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
            try await runProcess("/usr/bin/ditto", ["-x", "-k", archive.path, staging.path])

            let newApp = staging.appendingPathComponent("MacBridge.app")
            try await verifyBundle(newApp, expectedVersion: info.version)

            state = .installing
            try launchReplaceScript(newApp: newApp)
            NSApp.terminate(nil)
        } catch {
            state = .failed(error.localizedDescription)
        }
    }

    private var currentArch: String {
        #if arch(arm64)
        "arm64"
        #else
        "x86_64"
        #endif
    }

    /// 查询 GitHub Releases 列表并筛选 mac-v*（兼容历史 v*）且包含本机架构 zip 的最高正式版，忽略仅发布 Linux 或中继的 Release。
    private func fetchLatestMacRelease() async throws -> (release: GitHubRelease, version: String, asset: GitHubAsset)? {
        guard let url = URL(string: "https://api.github.com/repos/\(repository)/releases?per_page=30") else {
            throw UpdateError.noAsset
        }
        var req = URLRequest(url: url)
        req.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        req.setValue("MacBridge/\(currentVersion)", forHTTPHeaderField: "User-Agent")
        req.timeoutInterval = 15

        let (data, response) = try await session.data(for: req)
        guard let http = response as? HTTPURLResponse else {
            throw UpdateError.server(-1)
        }
        guard http.statusCode == 200 else {
            throw UpdateError.server(http.statusCode)
        }
        let releases = try JSONDecoder().decode([GitHubRelease].self, from: data)
        var best: (release: GitHubRelease, version: String, asset: GitHubAsset)?
        for rel in releases where !rel.draft && !rel.prerelease {
            guard let ver = ReleaseVersion.parseTag(rel.tagName, prefix: "mac-v") else { continue }
            let wantName = ReleaseChecksum.expectedMacAssetName(version: ver, arch: currentArch)
            guard let asset = rel.assets.first(where: { $0.name == wantName }) else { continue }
            if let currentBest = best {
                if ReleaseVersion.compare(ver, currentBest.version) > 0 {
                    best = (rel, ver, asset)
                }
            } else {
                best = (rel, ver, asset)
            }
        }
        return best
    }

    private func fetchChecksum(from url: URL, filename: String) async throws -> String? {
        var req = URLRequest(url: url)
        req.setValue("MacBridge/\(currentVersion)", forHTTPHeaderField: "User-Agent")
        let (data, response) = try await session.data(for: req)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
            return nil
        }
        guard let text = String(data: data, encoding: .utf8) else { return nil }
        return ReleaseChecksum.parseSHA256Sums(text, filename: filename)
    }

    private func downloadAndVerify(_ info: UpdateInfo) async throws -> URL {
        let (tmpURL, response) = try await session.download(from: info.assetURL)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
            throw UpdateError.server((response as? HTTPURLResponse)?.statusCode ?? -1)
        }
        let data = try Data(contentsOf: tmpURL)
        let actual = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        guard actual.caseInsensitiveCompare(info.sha256) == .orderedSame else {
            try? FileManager.default.removeItem(at: tmpURL)
            throw UpdateError.checksumMismatch
        }
        return tmpURL
    }

    private func verifyBundle(_ app: URL, expectedVersion: String) async throws {
        guard let bundle = Bundle(url: app),
              bundle.bundleIdentifier == "com.iceunlim.macbridge.agent",
              bundle.infoDictionary?["CFBundleShortVersionString"] as? String == expectedVersion else {
            throw UpdateError.invalidBundle
        }
        try await runProcess("/usr/bin/codesign", ["--verify", "--deep", "--strict", app.path])
    }

    /// 退出后由独立脚本替换 .app：等待进程退出、备份旧包、替换并校验，失败自动回滚并重新拉起。
    private func launchReplaceScript(newApp: URL) throws {
        let installed = Bundle.main.bundleURL
        guard installed.pathExtension == "app" else {
            throw UpdateError.notInstalled
        }
        let parent = installed.deletingLastPathComponent()
        let fm = FileManager.default
        guard fm.isWritableFile(atPath: parent.path), fm.isWritableFile(atPath: installed.path) else {
            throw UpdateError.notWritable
        }

        let backup = parent.appendingPathComponent(".MacBridge-backup-\(UUID().uuidString).app")
        let script = fm.temporaryDirectory
            .appendingPathComponent("MacBridge-install-\(UUID().uuidString).sh")
        let body = """
        #!/bin/bash
        set -euo pipefail
        APP="$1"
        NEW="$2"
        BACKUP="$3"
        trap 'rm -f "$0" 2>/dev/null || true; open "$APP" 2>/dev/null || true' EXIT

        for _ in $(seq 1 100); do
          pgrep -x MacBridgeAgent >/dev/null || break
          sleep 0.2
        done

        rm -rf "$(dirname "$APP")"/.MacBridge-backup-*.app
        mv "$APP" "$BACKUP"
        if ditto "$NEW" "$APP" && xattr -cr "$APP" && codesign --verify --deep --strict "$APP"; then
          rm -rf "$BACKUP" "$(dirname "$NEW")"
        else
          rm -rf "$APP"
          mv "$BACKUP" "$APP"
          rm -rf "$(dirname "$NEW")"
        fi
        """
        try body.write(to: script, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/bin/bash")
        proc.arguments = [script.path, installed.path, newApp.path, backup.path]
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        try proc.run()
    }

    private func runProcess(_ executable: String, _ arguments: [String]) async throws {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            DispatchQueue.global(qos: .userInitiated).async {
                let proc = Process()
                proc.executableURL = URL(fileURLWithPath: executable)
                proc.arguments = arguments
                let pipe = Pipe()
                proc.standardOutput = pipe
                proc.standardError = pipe
                do {
                    try proc.run()
                    let data = pipe.fileHandleForReading.readDataToEndOfFile()
                    proc.waitUntilExit()
                    guard proc.terminationStatus == 0 else {
                        let out = String(data: data, encoding: .utf8) ?? ""
                        throw UpdateError.command(String(out.prefix(300)))
                    }
                    cont.resume()
                } catch {
                    cont.resume(throwing: error)
                }
            }
        }
    }

    private struct GitHubRelease: Decodable {
        let tagName: String
        let htmlURL: URL
        let draft: Bool
        let prerelease: Bool
        let assets: [GitHubAsset]

        var version: String? {
            let trimmed = tagName.hasPrefix("v") || tagName.hasPrefix("V")
                ? String(tagName.dropFirst())
                : tagName
            return trimmed.isEmpty ? nil : trimmed
        }

        enum CodingKeys: String, CodingKey {
            case tagName = "tag_name"
            case htmlURL = "html_url"
            case draft, prerelease, assets
        }
    }

    private struct GitHubAsset: Decodable {
        let name: String
        let browserDownloadURL: URL
        let digest: String?

        enum CodingKeys: String, CodingKey {
            case name, digest
            case browserDownloadURL = "browser_download_url"
        }
    }

    private enum UpdateError: LocalizedError {
        case server(Int)
        case noRelease
        case noAsset
        case missingChecksum
        case checksumMismatch
        case invalidBundle
        case notInstalled
        case notWritable
        case command(String)

        var errorDescription: String? {
            switch self {
            case .server(let code): return L10n.format("update.err_server", [String(code)])
            case .noRelease: return L10n.text("update.err_no_release")
            case .noAsset: return L10n.text("update.err_no_asset")
            case .missingChecksum: return L10n.text("update.err_missing_checksum")
            case .checksumMismatch: return L10n.text("update.err_checksum")
            case .invalidBundle: return L10n.text("update.err_bundle")
            case .notInstalled: return L10n.text("update.err_not_installed")
            case .notWritable: return L10n.text("update.err_not_writable")
            case .command(let msg): return msg
            }
        }
    }
}
