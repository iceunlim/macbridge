import Foundation

/// Mac 身份种子与 `config.json`。
/// 私钥写入 `~/Library/Application Support/MacBridge/identity.key`，目录 `0700`、文件 `0600`。
public final class IdentityStore: Sendable {
    private let configDir: URL

    public init(configDir: URL? = nil) {
        if let configDir {
            self.configDir = configDir
        } else {
            let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support")
            self.configDir = base.appendingPathComponent("MacBridge", isDirectory: true)
        }
    }

    public var configFileURL: URL {
        configDir.appendingPathComponent("config.json")
    }

    private var identityFileURL: URL {
        configDir.appendingPathComponent("identity.key")
    }

    public func loadOrCreateIdentity() throws -> (identity: IdentityKeyPair, created: Bool) {
        if let seed = loadSeedFromFile() {
            return (try IdentityKeyPair(seed: seed), false)
        }
        let id = IdentityKeyPair()
        try saveSeedToFile(id.privateKey.rawRepresentation)
        return (id, true)
    }

    public func saveConfig(_ config: AgentConfig) throws {
        try ensurePrivateDirectory()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(config)
        try data.write(to: configFileURL, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: configFileURL.path)
    }

    public func loadConfig() throws -> AgentConfig {
        let data = try Data(contentsOf: configFileURL)
        return try JSONDecoder().decode(AgentConfig.self, from: data)
    }

    private func saveSeedToFile(_ seed: Data) throws {
        try ensurePrivateDirectory()
        let encoded = Data((seed.base64EncodedString() + "\n").utf8)
        try encoded.write(to: identityFileURL, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: identityFileURL.path)
    }

    private func loadSeedFromFile() -> Data? {
        guard let raw = try? String(contentsOf: identityFileURL, encoding: .utf8) else {
            return nil
        }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let data = Data(base64Encoded: trimmed), data.count == 32 else {
            return nil
        }
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: identityFileURL.path)
        try? ensurePrivateDirectory()
        return data
    }

    private func ensurePrivateDirectory() throws {
        try FileManager.default.createDirectory(
            at: configDir,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: configDir.path)
    }
}
