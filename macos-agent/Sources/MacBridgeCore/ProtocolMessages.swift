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
    public static let msgTypeDoNotDisturb = "dnd_state"
    public static let msgTypeRulesGet = "rules_get"
    public static let msgTypeRulesPut = "rules_put"
    public static let msgTypeRulesState = "rules_state"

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
    public var to: String?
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
        to: String? = nil,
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
        self.to = to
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
    public var dnd: DoNotDisturbState?
    public var settings: SharedSettings?

    public init(
        type: String,
        ts: Int64 = Int64(Date().timeIntervalSince1970),
        clipboard: ClipboardSync? = nil,
        sms: SMSReceived? = nil,
        call: CallEvent? = nil,
        dnd: DoNotDisturbState? = nil,
        settings: SharedSettings? = nil
    ) {
        self.type = type
        self.ts = ts
        self.clipboard = clipboard
        self.sms = sms
        self.call = call
        self.dnd = dnd
        self.settings = settings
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

/// 把客户端用的 `wss://主机/ws` 换成可探测的 `/healthz`。
public enum RelayEndpoint {
    public static func healthURL(from relayURL: String) -> URL? {
        guard var parts = URLComponents(string: relayURL) else { return nil }
        switch parts.scheme {
        case "wss": parts.scheme = "https"
        case "ws": parts.scheme = "http"
        case "https", "http": break
        default: return nil
        }
        if parts.path.hasSuffix("/ws") {
            parts.path = String(parts.path.dropLast(3)) + "/healthz"
        } else if parts.path.isEmpty || parts.path == "/" {
            parts.path = "/healthz"
        } else {
            return nil
        }
        return parts.url
    }

    /// 请求中继的 `/healthz`。地址不合法时 `detail` 为空。
    public static func checkHealth(relayURL: String) async -> RelayHealthReport {
        guard let url = healthURL(from: relayURL) else {
            return RelayHealthReport(ok: false, detail: "")
        }
        var request = URLRequest(url: url, timeoutInterval: 8)
        request.httpMethod = "GET"
        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            let code = (response as? HTTPURLResponse)?.statusCode ?? 0
            let body = String(data: data, encoding: .utf8) ?? ""
            if code == 200, body.contains("\"status\":\"ok\"") {
                return RelayHealthReport(ok: true, detail: "")
            }
            return RelayHealthReport(ok: false, detail: "HTTP \(code)")
        } catch {
            return RelayHealthReport(ok: false, detail: error.localizedDescription)
        }
    }
}

public struct RelayHealthReport: Sendable {
    public var ok: Bool
    public var detail: String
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

public struct CallEvent: Codable, Sendable, Equatable {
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

public struct DoNotDisturbState: Codable, Sendable, Equatable {
    public var enabled: Bool

    public init(enabled: Bool) {
        self.enabled = enabled
    }
}

/// Mac（主端）保存并下发的规则与主开关状态。服务器地址、密码管理器忽略列表和 Linux 本机从开关不在这里。
public struct SharedSettings: Codable, Sendable, Equatable {
    public var enable_clipboard: Bool
    public var enable_sms: Bool
    public var enable_calls: Bool
    public var enable_focus: Bool
    public var max_clip_bytes: Int
    public var otp_keywords: [String]?
    public var otp_patterns: [String]
    public var otp_excluded_numbers: [String]

    public init(
        enable_clipboard: Bool,
        enable_sms: Bool,
        enable_calls: Bool,
        enable_focus: Bool = true,
        max_clip_bytes: Int,
        otp_keywords: [String]?,
        otp_patterns: [String],
        otp_excluded_numbers: [String]
    ) {
        self.enable_clipboard = enable_clipboard
        self.enable_sms = enable_sms
        self.enable_calls = enable_calls
        self.enable_focus = enable_focus
        self.max_clip_bytes = max_clip_bytes
        self.otp_keywords = otp_keywords
        self.otp_patterns = otp_patterns
        self.otp_excluded_numbers = otp_excluded_numbers
    }

    private enum CodingKeys: String, CodingKey {
        case enable_clipboard
        case enable_sms
        case enable_calls
        case enable_focus
        case max_clip_bytes
        case otp_keywords
        case otp_patterns
        case otp_excluded_numbers
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        enable_clipboard = try c.decodeIfPresent(Bool.self, forKey: .enable_clipboard) ?? true
        enable_sms = try c.decodeIfPresent(Bool.self, forKey: .enable_sms) ?? true
        enable_calls = try c.decodeIfPresent(Bool.self, forKey: .enable_calls) ?? true
        enable_focus = try c.decodeIfPresent(Bool.self, forKey: .enable_focus) ?? true
        max_clip_bytes = try c.decodeIfPresent(Int.self, forKey: .max_clip_bytes) ?? ProtocolConst.maxClipboardBytes
        otp_keywords = try c.decodeIfPresent([String].self, forKey: .otp_keywords)
        otp_patterns = try c.decodeIfPresent([String].self, forKey: .otp_patterns) ?? []
        otp_excluded_numbers = try c.decodeIfPresent([String].self, forKey: .otp_excluded_numbers) ?? []
    }
}

public enum SettingsText {
    public static func lines(_ text: String) -> [String] {
        text.split(separator: "\n", omittingEmptySubsequences: false).map {
            $0.trimmingCharacters(in: .whitespaces)
        }.filter { !$0.isEmpty }
    }

    public static func render(lines: [String]) -> String {
        lines.joined(separator: "\n")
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

    public var relay_url: String
    public var pair_id: String
    public var peer_pub: String
    /// 除第一台之外的 Linux 公钥。每把密钥单独一条端到端会话。
    public var linux_pubs: [String]
    public var ignored_apps: [String]
    public var max_clip_bytes: Int
    public var enable_clipboard: Bool
    public var enable_sms: Bool
    public var enable_calls: Bool
    /// 打开后把这台 Mac 的勿扰状态发给所有 Linux。关闭后不再提供这项服务。
    public var enable_focus: Bool
    /// 为 nil 时使用内置核心词；配置后追加到核心词，不删除核心词。
    public var otp_keywords: [String]?
    public var otp_patterns: [String]
    public var otp_excluded_numbers: [String]

    public init(
        relay_url: String,
        pair_id: String,
        peer_pub: String,
        linux_pubs: [String] = [],
        ignored_apps: [String] = AgentConfig.defaultIgnoredApps,
        max_clip_bytes: Int = ProtocolConst.maxClipboardBytes,
        enable_clipboard: Bool = true,
        enable_sms: Bool = true,
        enable_calls: Bool = true,
        enable_focus: Bool = true,
        otp_keywords: [String]? = nil,
        otp_patterns: [String] = [],
        otp_excluded_numbers: [String] = []
    ) {
        self.relay_url = relay_url
        self.pair_id = pair_id
        self.peer_pub = peer_pub
        self.linux_pubs = linux_pubs
        self.ignored_apps = ignored_apps
        self.max_clip_bytes = max_clip_bytes
        self.enable_clipboard = enable_clipboard
        self.enable_sms = enable_sms
        self.enable_calls = enable_calls
        self.enable_focus = enable_focus
        self.otp_keywords = otp_keywords
        self.otp_patterns = otp_patterns
        self.otp_excluded_numbers = otp_excluded_numbers
    }

    private enum CodingKeys: String, CodingKey {
        case relay_url
        case pair_id
        case peer_pub
        case linux_pubs
        case ignored_apps
        case max_clip_bytes
        case enable_clipboard
        case enable_sms
        case enable_calls
        case enable_focus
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
        linux_pubs = try container.decodeIfPresent([String].self, forKey: .linux_pubs) ?? []
        ignored_apps = try container.decodeIfPresent([String].self, forKey: .ignored_apps) ?? Self.defaultIgnoredApps
        max_clip_bytes = try container.decodeIfPresent(Int.self, forKey: .max_clip_bytes) ?? ProtocolConst.maxClipboardBytes
        enable_clipboard = try container.decodeIfPresent(Bool.self, forKey: .enable_clipboard) ?? true
        enable_sms = try container.decodeIfPresent(Bool.self, forKey: .enable_sms) ?? true
        enable_calls = try container.decodeIfPresent(Bool.self, forKey: .enable_calls) ?? true
        enable_focus = try container.decodeIfPresent(Bool.self, forKey: .enable_focus) ?? true
        otp_keywords = try container.decodeIfPresent([String].self, forKey: .otp_keywords)
        otp_patterns = try container.decodeIfPresent([String].self, forKey: .otp_patterns) ?? []
        otp_excluded_numbers = try container.decodeIfPresent([String].self, forKey: .otp_excluded_numbers) ?? []
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(relay_url, forKey: .relay_url)
        try container.encode(pair_id, forKey: .pair_id)
        try container.encode(peer_pub, forKey: .peer_pub)
        try container.encode(linux_pubs, forKey: .linux_pubs)
        try container.encode(ignored_apps, forKey: .ignored_apps)
        try container.encode(max_clip_bytes, forKey: .max_clip_bytes)
        try container.encode(enable_clipboard, forKey: .enable_clipboard)
        try container.encode(enable_sms, forKey: .enable_sms)
        try container.encode(enable_calls, forKey: .enable_calls)
        try container.encode(enable_focus, forKey: .enable_focus)
        try container.encodeIfPresent(otp_keywords, forKey: .otp_keywords)
        try container.encode(otp_patterns, forKey: .otp_patterns)
        try container.encode(otp_excluded_numbers, forKey: .otp_excluded_numbers)
    }

    public func sharedSettings() -> SharedSettings {
        SharedSettings(
            enable_clipboard: enable_clipboard,
            enable_sms: enable_sms,
            enable_calls: enable_calls,
            enable_focus: enable_focus,
            max_clip_bytes: max_clip_bytes,
            otp_keywords: otp_keywords,
            otp_patterns: otp_patterns,
            otp_excluded_numbers: otp_excluded_numbers
        )
    }

    /// 写回共享规则。三个开关只属于这台 Mac，不用对端的值覆盖。配对地址和密码管理器忽略列表保持不动。
    public func applying(_ shared: SharedSettings) -> AgentConfig {
        var next = self
        next.max_clip_bytes = shared.max_clip_bytes
        let keywords = shared.otp_keywords ?? []
        next.otp_keywords = keywords.isEmpty ? nil : keywords
        next.otp_patterns = shared.otp_patterns
        next.otp_excluded_numbers = shared.otp_excluded_numbers
        return next
    }

    public func pinnedLinuxKeys() -> [String] {
        var keys = [peer_pub]
        for key in linux_pubs where !keys.contains(key) {
            keys.append(key)
        }
        return keys
    }

    /// 配对串的对端必须是 Linux。Mac 自己发出的配对串不能写回本机。
    public static func isLinuxPairingRole(_ role: String) -> Bool {
        role == ProtocolConst.roleLinux
    }

    /// 同一 `relay_url` 与 `pair_id` 下把新 Linux 公钥追加进 `linux_pubs`，并保留已有设置。
    /// 中继或 `pair_id` 不同，或还没有配置时，用这把公钥新建配置。
    /// 返回的指纹按本次 `peerPub` 计算，不用已经钉住的第一台公钥。
    public static func mergingLinuxPeer(
        existing: AgentConfig?,
        relayURL: String,
        pairID: String,
        peerPub: String,
        localPublicKey: Data
    ) throws -> (config: AgentConfig, fingerprint: String) {
        let peer = try IdentityKeyPair.parsePublicKey(base64: peerPub)
        let fingerprint = IdentityKeyPair.pairFingerprint(pubA: localPublicKey, pubB: peer.rawRepresentation)
        if var current = existing, current.relay_url == relayURL, current.pair_id == pairID {
            if current.peer_pub != peerPub && !current.linux_pubs.contains(peerPub) {
                current.linux_pubs.append(peerPub)
            }
            return (current, fingerprint)
        }
        return (
            AgentConfig(
                relay_url: relayURL,
                pair_id: pairID,
                peer_pub: peerPub
            ),
            fingerprint
        )
    }
}
