import Foundation
import Security

public enum IdentityStoreError: Error, CustomStringConvertible {
    case keychain(OSStatus)

    public var description: String {
        switch self {
        case .keychain(let status):
            return "keychain status \(status)"
        }
    }
}

/// Mac 身份种子与 `config.json`。
/// 菜单栏程序的私钥在登录钥匙串（服务 `com.iceunlim.macbridge.identity`，账户 `identity-seed`）。
/// 若仍有旧的 `identity.key`，第一次读取时写入钥匙串并删除该文件，设备 ID 不变。
/// 传入 `configDir` 且不指定钥匙串账户时只使用该目录里的文件，供测试隔离。
public final class IdentityStore: Sendable {
    static let keychainService = "com.iceunlim.macbridge.identity"
    static let productionKeychainAccount = "identity-seed"

    private let configDir: URL
    private let keychainAccount: String?

    public init(configDir: URL? = nil, keychainAccount: String? = nil) {
        if let configDir {
            self.configDir = configDir
            self.keychainAccount = keychainAccount
        } else {
            let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support")
            self.configDir = base.appendingPathComponent("MacBridge", isDirectory: true)
            self.keychainAccount = keychainAccount ?? Self.productionKeychainAccount
        }
    }

    public var configFileURL: URL {
        configDir.appendingPathComponent("config.json")
    }

    private var identityFileURL: URL {
        configDir.appendingPathComponent("identity.key")
    }

    public func loadOrCreateIdentity() throws -> (identity: IdentityKeyPair, created: Bool) {
        if let account = keychainAccount {
            if let seed = try loadSeedFromKeychain(account) {
                try? FileManager.default.removeItem(at: identityFileURL)
                return (try IdentityKeyPair(seed: seed), false)
            }
            if let seed = loadSeedFromFile() {
                try saveSeedToKeychain(account, seed: seed)
                try? FileManager.default.removeItem(at: identityFileURL)
                return (try IdentityKeyPair(seed: seed), false)
            }
            let id = IdentityKeyPair()
            try saveSeedToKeychain(account, seed: id.privateKey.rawRepresentation)
            return (id, true)
        }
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

    private func loadSeedFromKeychain(_ account: String) throws -> Data? {
        let query = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: Self.keychainService,
            kSecAttrAccount: account,
            kSecReturnData: true,
            kSecMatchLimit: kSecMatchLimitOne,
        ] as CFDictionary
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query, &item)
        if status == errSecItemNotFound {
            return nil
        }
        guard status == errSecSuccess, let data = item as? Data, data.count == 32 else {
            throw IdentityStoreError.keychain(status)
        }
        return data
    }

    private func saveSeedToKeychain(_ account: String, seed: Data) throws {
        let query = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: Self.keychainService,
            kSecAttrAccount: account,
        ] as CFDictionary
        let attributes = [
            kSecValueData: seed,
            kSecAttrAccessible: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ] as CFDictionary
        let update = SecItemUpdate(query, attributes)
        if update == errSecSuccess {
            return
        }
        if update != errSecItemNotFound {
            throw IdentityStoreError.keychain(update)
        }
        let insert = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: Self.keychainService,
            kSecAttrAccount: account,
            kSecValueData: seed,
            kSecAttrAccessible: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ] as CFDictionary
        let status = SecItemAdd(insert, nil)
        guard status == errSecSuccess else {
            throw IdentityStoreError.keychain(status)
        }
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
