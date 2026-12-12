import Foundation
import Testing
@testable import MacBridgeCore

@Test func reloadsTheSameIdentityAndKeepsKeyFilePrivate() throws {
    let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("macbridge-identity-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: dir) }

    let created = try IdentityStore(configDir: dir).loadOrCreateIdentity()
    let loaded = try IdentityStore(configDir: dir).loadOrCreateIdentity()

    #expect(created.created)
    #expect(!loaded.created)
    #expect(loaded.identity.seedBase64 == created.identity.seedBase64)
    #expect(loaded.identity.deviceID == created.identity.deviceID)

    let keyURL = dir.appendingPathComponent("identity.key")
    let keyText = try String(contentsOf: keyURL, encoding: .utf8)
        .trimmingCharacters(in: .whitespacesAndNewlines)
    #expect(keyText == created.identity.seedBase64)
    #expect(try permissionBits(keyURL.path) == 0o600)
    #expect(try permissionBits(dir.path) == 0o700)
}

@Test func savesAgentConfigAndReloadsTheSameFields() throws {
    let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("macbridge-config-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let store = IdentityStore(configDir: dir)

    let saved = AgentConfig(
        relay_url: "wss://relay.example/ws",
        pair_id: "pair-9",
        peer_pub: "cHVibGljLWtleQ==",
        ignored_apps: ["com.example.skip"],
        max_clip_bytes: 4096,
        enable_clipboard: false,
        enable_sms: false,
        enable_calls: true,
        enable_notifications: false,
        only_iphone_notifications: false,
        blocked_notification_bundles: ["com.example.block"],
        allowed_notification_bundles: ["com.example.allow"],
        app_name_overrides: ["com.example.App": "示例"],
        otp_keywords: ["暗语"],
        otp_patterns: ["标记([0-9]{4})"],
        otp_excluded_numbers: ["95588"]
    )
    try store.saveConfig(saved)
    let loaded = try store.loadConfig()

    #expect(loaded.relay_url == "wss://relay.example/ws")
    #expect(loaded.pair_id == "pair-9")
    #expect(loaded.peer_pub == "cHVibGljLWtleQ==")
    #expect(loaded.ignored_apps == ["com.example.skip"])
    #expect(loaded.max_clip_bytes == 4096)
    #expect(loaded.enable_clipboard == false)
    #expect(loaded.enable_sms == false)
    #expect(loaded.enable_calls == true)
    #expect(loaded.enable_notifications == false)
    #expect(loaded.only_iphone_notifications == false)
    #expect(loaded.blocked_notification_bundles == ["com.example.block"])
    #expect(loaded.allowed_notification_bundles == ["com.example.allow"])
    #expect(loaded.app_name_overrides == ["com.example.App": "示例"])
    #expect(loaded.otp_keywords == ["暗语"])
    #expect(loaded.otp_patterns == ["标记([0-9]{4})"])
    #expect(loaded.otp_excluded_numbers == ["95588"])
    #expect(try permissionBits(store.configFileURL.path) == 0o600)
}

@Test func decodesLegacyConfigThatOmitsFeatureFlags() throws {
    let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("macbridge-legacy-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let store = IdentityStore(configDir: dir)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

    let legacy = """
    {"pair_id":"legacy","peer_pub":"b2xk","relay_url":"wss://old.example/ws"}
    """
    try Data(legacy.utf8).write(to: store.configFileURL)
    let decoded = try store.loadConfig()

    #expect(decoded.relay_url == "wss://old.example/ws")
    #expect(decoded.pair_id == "legacy")
    #expect(decoded.peer_pub == "b2xk")
    #expect(decoded.enable_clipboard == true)
    #expect(decoded.enable_sms == true)
    #expect(decoded.enable_calls == true)
    #expect(decoded.enable_notifications == true)
    #expect(decoded.only_iphone_notifications == true)
    #expect(decoded.ignored_apps == AgentConfig.defaultIgnoredApps)
    #expect(decoded.blocked_notification_bundles == AgentConfig.defaultBlockedNotificationBundles)
    #expect(decoded.max_clip_bytes == ProtocolConst.maxClipboardBytes)
    #expect(decoded.allowed_notification_bundles == nil)
    #expect(decoded.app_name_overrides.isEmpty)
    #expect(decoded.otp_keywords == nil)
    #expect(decoded.otp_patterns == [])
    #expect(decoded.otp_excluded_numbers == [])
}

private func permissionBits(_ path: String) throws -> Int {
    let attrs = try FileManager.default.attributesOfItem(atPath: path)
    let value = try #require(attrs[.posixPermissions])
    let bits: Int
    if let number = value as? NSNumber {
        bits = number.intValue
    } else if let number = value as? Int {
        bits = number
    } else {
        Issue.record("posixPermissions 类型无法读取")
        return -1
    }
    return bits & 0o777
}
