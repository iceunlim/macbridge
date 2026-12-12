import Foundation

public enum ProtocolConst {
    public static let version = 1
    public static let roleMac = "mac"
    public static let roleLinux = "linux"
    public static let dirMacToLinux = "mac2linux"
    public static let dirLinuxToMac = "linux2mac"

    public static let opAuthChallenge = "auth_challenge"
    public static let opAuthResponse = "auth_response"
    public static let opAuthOK = "auth_ok"
    public static let opPeerStatus = "peer_status"
    public static let opE2EEHello = "e2ee_hello"
    public static let opE2EEHelloAck = "e2ee_hello_ack"
    public static let opRelayData = "relay_data"
    public static let opError = "error"

    public static let msgTypeClipboard = "clipboard_sync"
    public static let msgTypeSMS = "sms_received"
    public static let msgTypeCall = "call_event"
    public static let msgTypeAppNotification = "app_notification"
    public static let msgTypeIconPayload = "icon_payload"

    public static let maxClipboardBytes = 10 * 1024 * 1024
    public static let pairCodePrefix = "macbridge1:"
    public static let authDomainPrefix = "macbridge-auth-v1\n"
    public static let handshakeDomainPrefix = "macbridge-hs-v1\n"
    public static let hkdfInfoMacToLinux = "macbridge-v1-mac-to-linux"
    public static let hkdfInfoLinuxToMac = "macbridge-v1-linux-to-mac"
    public static let aadPrefix = "macbridge-v1"
}

public struct Envelope: Codable, Sendable {
    public var v: Int
    public var op: String
    public var nonce: String?
    public var pair_id: String?
    public var device_id: String?
    public var role: String?
    public var ts: Int64?
    public var sig: String?
    public var peer_online: Bool?
    public var session_id: String?
    public var ek_pub: String?
    public var dir: String?
    public var seq: UInt64?
    public var ciphertext: String?
    public var error_code: String?
    public var error_msg: String?

    public init(
        v: Int = ProtocolConst.version,
        op: String,
        nonce: String? = nil,
        pair_id: String? = nil,
        device_id: String? = nil,
        role: String? = nil,
        ts: Int64? = nil,
        sig: String? = nil,
        peer_online: Bool? = nil,
        session_id: String? = nil,
        ek_pub: String? = nil,
        dir: String? = nil,
        seq: UInt64? = nil,
        ciphertext: String? = nil,
        error_code: String? = nil,
        error_msg: String? = nil
    ) {
        self.v = v
        self.op = op
        self.nonce = nonce
        self.pair_id = pair_id
        self.device_id = device_id
        self.role = role
        self.ts = ts
        self.sig = sig
        self.peer_online = peer_online
        self.session_id = session_id
        self.ek_pub = ek_pub
        self.dir = dir
        self.seq = seq
        self.ciphertext = ciphertext
        self.error_code = error_code
        self.error_msg = error_msg
    }
}

public struct Payload: Codable, Sendable {
    public var type: String
    public var ts: Int64
    public var clipboard: ClipboardSync?
    public var sms: SMSReceived?
    public var call: CallEvent?
    public var app_notification: AppNotification?
    public var icon: IconPayload?

    public init(
        type: String,
        ts: Int64 = Int64(Date().timeIntervalSince1970),
        clipboard: ClipboardSync? = nil,
        sms: SMSReceived? = nil,
        call: CallEvent? = nil,
        app_notification: AppNotification? = nil,
        icon: IconPayload? = nil
    ) {
        self.type = type
        self.ts = ts
        self.clipboard = clipboard
        self.sms = sms
        self.call = call
        self.app_notification = app_notification
        self.icon = icon
    }
}

public struct ClipboardSync: Codable, Sendable {
    public var origin_device_id: String
    public var mime: String
    public var sha256: String
    public var text: String?
    public var data_b64: String?
    public var source_app: String?

    public init(
        origin_device_id: String,
        mime: String,
        sha256: String,
        text: String? = nil,
        data_b64: String? = nil,
        source_app: String? = nil
    ) {
        self.origin_device_id = origin_device_id
        self.mime = mime
        self.sha256 = sha256
        self.text = text
        self.data_b64 = data_b64
        self.source_app = source_app
    }
}

/// 采集模块健康状态。权限缺失或数据源不可用时进入 standby，恢复后回到 active。
public enum ModuleHealth: Sendable, Equatable {
    case active
    case standby(String)
}

public struct SMSReceived: Codable, Sendable {
    public var msg_id: String
    public var sender_name: String?
    public var sender_handle: String
    public var body: String
    public var otp_code: String?

    public init(
        msg_id: String,
        sender_name: String? = nil,
        sender_handle: String,
        body: String,
        otp_code: String? = nil
    ) {
        self.msg_id = msg_id
        self.sender_name = sender_name
        self.sender_handle = sender_handle
        self.body = body
        self.otp_code = otp_code
    }
}

public struct CallEvent: Codable, Sendable {
    public var call_id: String
    public var state: String
    public var caller_name: String?
    public var caller_handle: String?
    public var service: String?

    public init(
        call_id: String,
        state: String,
        caller_name: String? = nil,
        caller_handle: String? = nil,
        service: String? = nil
    ) {
        self.call_id = call_id
        self.state = state
        self.caller_name = caller_name
        self.caller_handle = caller_handle
        self.service = service
    }
}

public struct AppNotification: Codable, Sendable {
    public var notif_id: String
    public var bundle_id: String
    public var app_name: String
    public var title: String?
    public var subtitle: String?
    public var body: String?
    public var icon_hash: String?

    public init(
        notif_id: String,
        bundle_id: String,
        app_name: String,
        title: String? = nil,
        subtitle: String? = nil,
        body: String? = nil,
        icon_hash: String? = nil
    ) {
        self.notif_id = notif_id
        self.bundle_id = bundle_id
        self.app_name = app_name
        self.title = title
        self.subtitle = subtitle
        self.body = body
        self.icon_hash = icon_hash
    }
}

public struct IconPayload: Codable, Sendable {
    public var icon_hash: String
    public var mime: String
    public var data_b64: String

    public init(icon_hash: String, mime: String, data_b64: String) {
        self.icon_hash = icon_hash
        self.mime = mime
        self.data_b64 = data_b64
    }
}

public struct PairBundle: Codable, Sendable, Equatable {
    public var v: Int
    public var relay_url: String
    public var pair_id: String
    public var peer_role: String
    public var peer_pub: String

    public init(
        v: Int = ProtocolConst.version,
        relay_url: String,
        pair_id: String,
        peer_role: String,
        peer_pub: String
    ) {
        self.v = v
        self.relay_url = relay_url
        self.pair_id = pair_id
        self.peer_role = peer_role
        self.peer_pub = peer_pub
    }

    public func encodePairingString() throws -> String {
        let data = try JSONEncoder().encode(self)
        let b64 = data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        return ProtocolConst.pairCodePrefix + b64
    }

    public static func decodePairingString(_ rawCode: String) throws -> PairBundle {
        let trimmed = rawCode.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix(ProtocolConst.pairCodePrefix) else {
            throw CryptoEngineError.invalidPairingCode
        }
        var b64 = String(trimmed.dropFirst(ProtocolConst.pairCodePrefix.count))
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        let rem = b64.count % 4
        if rem > 0 {
            b64 += String(repeating: "=", count: 4 - rem)
        }
        guard let data = Data(base64Encoded: b64) else {
            throw CryptoEngineError.invalidPairingCode
        }
        let bundle = try JSONDecoder().decode(PairBundle.self, from: data)
        guard bundle.relay_url.hasPrefix("wss://") || bundle.relay_url.hasPrefix("ws://"),
              !bundle.pair_id.isEmpty,
              bundle.peer_role == ProtocolConst.roleMac || bundle.peer_role == ProtocolConst.roleLinux else {
            throw CryptoEngineError.invalidPairingCode
        }
        return bundle
    }
}

public struct AgentConfig: Codable, Sendable {
    public static let defaultIgnoredApps = [
        "com.1password.1password",
        "com.agilebits.onepassword7",
        "com.bitwarden.desktop",
        "com.apple.Passwords",
        "com.apple.keychainaccess"
    ]
    public static let defaultBlockedNotificationBundles = ["com.apple.MobileSMS"]

    public var relay_url: String
    public var pair_id: String
    public var peer_pub: String
    public var ignored_apps: [String]
    public var max_clip_bytes: Int
    public var enable_clipboard: Bool
    public var enable_sms: Bool
    public var enable_calls: Bool
    public var enable_notifications: Bool
    public var only_iphone_notifications: Bool
    public var blocked_notification_bundles: [String]
    public var allowed_notification_bundles: [String]?
    public var app_name_overrides: [String: String]
    /// 为 nil 时使用内置核心词；配置后追加到核心词，不删除核心词。
    public var otp_keywords: [String]?
    public var otp_patterns: [String]
    public var otp_excluded_numbers: [String]

    public init(
        relay_url: String,
        pair_id: String,
        peer_pub: String,
        ignored_apps: [String] = AgentConfig.defaultIgnoredApps,
        max_clip_bytes: Int = ProtocolConst.maxClipboardBytes,
        enable_clipboard: Bool = true,
        enable_sms: Bool = true,
        enable_calls: Bool = true,
        enable_notifications: Bool = true,
        only_iphone_notifications: Bool = true,
        blocked_notification_bundles: [String] = AgentConfig.defaultBlockedNotificationBundles,
        allowed_notification_bundles: [String]? = nil,
        app_name_overrides: [String: String] = [:],
        otp_keywords: [String]? = nil,
        otp_patterns: [String] = [],
        otp_excluded_numbers: [String] = []
    ) {
        self.relay_url = relay_url
        self.pair_id = pair_id
        self.peer_pub = peer_pub
        self.ignored_apps = ignored_apps
        self.max_clip_bytes = max_clip_bytes
        self.enable_clipboard = enable_clipboard
        self.enable_sms = enable_sms
        self.enable_calls = enable_calls
        self.enable_notifications = enable_notifications
        self.only_iphone_notifications = only_iphone_notifications
        self.blocked_notification_bundles = blocked_notification_bundles
        self.allowed_notification_bundles = allowed_notification_bundles
        self.app_name_overrides = app_name_overrides
        self.otp_keywords = otp_keywords
        self.otp_patterns = otp_patterns
        self.otp_excluded_numbers = otp_excluded_numbers
    }

    private enum CodingKeys: String, CodingKey {
        case relay_url
        case pair_id
        case peer_pub
        case ignored_apps
        case max_clip_bytes
        case enable_clipboard
        case enable_sms
        case enable_calls
        case enable_notifications
        case only_iphone_notifications
        case blocked_notification_bundles
        case allowed_notification_bundles
        case app_name_overrides
        case otp_keywords
        case otp_patterns
        case otp_excluded_numbers
    }

    /// 省略的可选字段使用默认值，便于手写的 config.json 只填配对信息。
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        relay_url = try container.decode(String.self, forKey: .relay_url)
        pair_id = try container.decode(String.self, forKey: .pair_id)
        peer_pub = try container.decode(String.self, forKey: .peer_pub)
        ignored_apps = try container.decodeIfPresent([String].self, forKey: .ignored_apps) ?? Self.defaultIgnoredApps
        max_clip_bytes = try container.decodeIfPresent(Int.self, forKey: .max_clip_bytes) ?? ProtocolConst.maxClipboardBytes
        enable_clipboard = try container.decodeIfPresent(Bool.self, forKey: .enable_clipboard) ?? true
        enable_sms = try container.decodeIfPresent(Bool.self, forKey: .enable_sms) ?? true
        enable_calls = try container.decodeIfPresent(Bool.self, forKey: .enable_calls) ?? true
        enable_notifications = try container.decodeIfPresent(Bool.self, forKey: .enable_notifications) ?? true
        only_iphone_notifications = try container.decodeIfPresent(Bool.self, forKey: .only_iphone_notifications) ?? true
        blocked_notification_bundles = try container.decodeIfPresent([String].self, forKey: .blocked_notification_bundles)
            ?? Self.defaultBlockedNotificationBundles
        allowed_notification_bundles = try container.decodeIfPresent([String].self, forKey: .allowed_notification_bundles)
        app_name_overrides = try container.decodeIfPresent([String: String].self, forKey: .app_name_overrides) ?? [:]
        otp_keywords = try container.decodeIfPresent([String].self, forKey: .otp_keywords)
        otp_patterns = try container.decodeIfPresent([String].self, forKey: .otp_patterns) ?? []
        otp_excluded_numbers = try container.decodeIfPresent([String].self, forKey: .otp_excluded_numbers) ?? []
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(relay_url, forKey: .relay_url)
        try container.encode(pair_id, forKey: .pair_id)
        try container.encode(peer_pub, forKey: .peer_pub)
        try container.encode(ignored_apps, forKey: .ignored_apps)
        try container.encode(max_clip_bytes, forKey: .max_clip_bytes)
        try container.encode(enable_clipboard, forKey: .enable_clipboard)
        try container.encode(enable_sms, forKey: .enable_sms)
        try container.encode(enable_calls, forKey: .enable_calls)
        try container.encode(enable_notifications, forKey: .enable_notifications)
        try container.encode(only_iphone_notifications, forKey: .only_iphone_notifications)
        try container.encode(blocked_notification_bundles, forKey: .blocked_notification_bundles)
        try container.encodeIfPresent(allowed_notification_bundles, forKey: .allowed_notification_bundles)
        try container.encode(app_name_overrides, forKey: .app_name_overrides)
        try container.encodeIfPresent(otp_keywords, forKey: .otp_keywords)
        try container.encode(otp_patterns, forKey: .otp_patterns)
        try container.encode(otp_excluded_numbers, forKey: .otp_excluded_numbers)
    }
}
