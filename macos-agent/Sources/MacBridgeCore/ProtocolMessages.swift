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
    public static let opLANPing = "lan_ping"
    public static let opLANPong = "lan_pong"
    public static let opPairRequest = "pair_request"
    public static let opPairPending = "pair_pending"
    public static let opPairResponse = "pair_response"

    public static let msgTypeClipboard = "clipboard_sync"
    public static let msgTypeSMS = "sms_received"
    public static let msgTypeCall = "call_event"
    public static let msgTypeDoNotDisturb = "dnd_state"
    public static let msgTypeRulesGet = "rules_get"
    public static let msgTypeRulesPut = "rules_put"
    public static let msgTypeRulesState = "rules_state"
    public static let msgTypeLANEndpoints = "lan_endpoints"
    public static let msgTypeHistoryList = "history_list"
    public static let msgTypeHistoryListResp = "history_list_resp"
    public static let msgTypeHistoryAction = "history_action"
    public static let msgTypeHistoryActionResp = "history_action_resp"
    public static let msgTypePeerInfo = "peer_info"

    public static let clipKindText = "text"
    public static let clipKindRTF = "rtf"
    public static let clipKindImage = "image"
    public static let clipKindFiles = "files"

    public static let maxClipboardBytes = 10 * 1024 * 1024
    public static let defaultLANMaxClipBytes = 50 * 1024 * 1024
    public static let maxLANFrameBytes = 64 * 1024 * 1024
    public static let maxWSMessageBytes = 64 * 1024 * 1024
    public static let maxDecompressedBytes = 128 * 1024 * 1024
    public static let binaryCompressMin = 512
    public static let binaryFrameVersion: UInt8 = 0x02
    public static let mimeClipboardPlain = "text/plain;charset=utf-8"
    public static let mimeClipboardHTML = "text/html"
    public static let mimeClipboardFiles = "application/x-macbridge-files"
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
    public var peer_pub: String?
    public var peer_name: String?
    public var approved: Bool?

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
        error_msg: String? = nil,
        peer_pub: String? = nil,
        peer_name: String? = nil,
        approved: Bool? = nil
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
        self.peer_pub = peer_pub
        self.peer_name = peer_name
        self.approved = approved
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
    public var lan_endpoints: LANEndpoints?
    public var history_list: HistoryListReq?
    public var history_list_resp: HistoryListResp?
    public var history_action: HistoryAction?
    public var history_action_resp: HistoryActionResp?
    /// 在端到端通道内附带发送端主机名，让两端设置页显示真实设备名而非十六进制短 ID。
    public var peer_name: String?

    public init(
        type: String,
        ts: Int64 = Int64(Date().timeIntervalSince1970),
        clipboard: ClipboardSync? = nil,
        sms: SMSReceived? = nil,
        call: CallEvent? = nil,
        dnd: DoNotDisturbState? = nil,
        settings: SharedSettings? = nil,
        lan_endpoints: LANEndpoints? = nil,
        history_list: HistoryListReq? = nil,
        history_list_resp: HistoryListResp? = nil,
        history_action: HistoryAction? = nil,
        history_action_resp: HistoryActionResp? = nil,
        peer_name: String? = nil
    ) {
        self.type = type
        self.ts = ts
        self.clipboard = clipboard
        self.sms = sms
        self.call = call
        self.dnd = dnd
        self.settings = settings
        self.lan_endpoints = lan_endpoints
        self.history_list = history_list
        self.history_list_resp = history_list_resp
        self.history_action = history_action
        self.history_action_resp = history_action_resp
        self.peer_name = peer_name
    }
}

/// 历史列表里的一条摘要。正文留在 Mac，图片另附不超过 16 KiB 的 PNG 缩略图。
public struct HistorySummary: Codable, Sendable, Equatable {
    public var id: String
    public var kind: String
    public var mime: String
    public var preview: String
    public var size: Int64
    public var pinned: Bool
    public var created_at: Int64
    public var file_names: [String]?
    public var thumb_b64: String?

    public init(
        id: String,
        kind: String,
        mime: String,
        preview: String,
        size: Int64,
        pinned: Bool,
        created_at: Int64,
        file_names: [String]? = nil,
        thumb_b64: String? = nil
    ) {
        self.id = id
        self.kind = kind
        self.mime = mime
        self.preview = preview
        self.size = size
        self.pinned = pinned
        self.created_at = created_at
        self.file_names = file_names
        self.thumb_b64 = thumb_b64
    }
}

public struct HistoryListReq: Codable, Sendable, Equatable {
    public var req_id: String
    public var query: String?
    public var limit: Int?
    public var offset: Int?

    public init(req_id: String, query: String? = nil, limit: Int? = nil, offset: Int? = nil) {
        self.req_id = req_id
        self.query = query
        self.limit = limit
        self.offset = offset
    }
}

public struct HistoryListResp: Codable, Sendable, Equatable {
    public var req_id: String
    public var items: [HistorySummary]

    public init(req_id: String, items: [HistorySummary]) {
        self.req_id = req_id
        self.items = items
    }
}

public struct HistoryAction: Codable, Sendable, Equatable {
    public var req_id: String
    public var action: String
    public var id: String?

    public init(req_id: String, action: String, id: String? = nil) {
        self.req_id = req_id
        self.action = action
        self.id = id
    }
}

public struct HistoryActionResp: Codable, Sendable, Equatable {
    public var req_id: String
    public var ok: Bool
    public var error: String?

    public init(req_id: String, ok: Bool, error: String? = nil) {
        self.req_id = req_id
        self.ok = ok
        self.error = error
    }
}

/// 历史条数默认 100，夹在 10…1000。容量默认 200 MiB，夹在 20…2048。非正数视为没写。
public enum HistoryLimits {
    public static let defaultItems = 100
    public static let defaultMegabytes = 200

    public static func items(_ raw: Int) -> Int {
        guard raw > 0 else { return defaultItems }
        return min(1000, max(10, raw))
    }

    public static func megabytes(_ raw: Int) -> Int {
        guard raw > 0 else { return defaultMegabytes }
        return min(2048, max(20, raw))
    }
}

public struct LANEndpoints: Codable, Sendable, Equatable {
    public var port: UInt16
    public var ips: [String]

    public init(port: UInt16, ips: [String]) {
        self.port = port
        self.ips = ips
    }
}

public struct ClipboardSync: Codable, Sendable {
    public var origin_device_id: String
    public var mime: String
    public var sha256: String
    public var text: String?
    public var data_b64: String?
    public var source_app: String?
    public var text_fallback: String?
    public var file_names: [String]?

    public init(
        origin_device_id: String,
        mime: String,
        sha256: String,
        text: String? = nil,
        data_b64: String? = nil,
        source_app: String? = nil,
        text_fallback: String? = nil,
        file_names: [String]? = nil
    ) {
        self.origin_device_id = origin_device_id
        self.mime = mime
        self.sha256 = sha256
        self.text = text
        self.data_b64 = data_b64
        self.source_app = source_app
        self.text_fallback = text_fallback
        self.file_names = file_names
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
    public var clip_text: Bool
    public var clip_rtf: Bool
    public var clip_image: Bool
    public var clip_files: Bool
    public var lan_direct_enabled: Bool
    public var lan_max_clip_bytes: Int
    public var history_enabled: Bool
    public var history_max_items: Int
    public var history_max_mb: Int

    public init(
        enable_clipboard: Bool,
        enable_sms: Bool,
        enable_calls: Bool,
        enable_focus: Bool = true,
        max_clip_bytes: Int,
        otp_keywords: [String]?,
        otp_patterns: [String],
        otp_excluded_numbers: [String],
        clip_text: Bool = true,
        clip_rtf: Bool = true,
        clip_image: Bool = true,
        clip_files: Bool = true,
        lan_direct_enabled: Bool = true,
        lan_max_clip_bytes: Int = ProtocolConst.defaultLANMaxClipBytes,
        history_enabled: Bool = false,
        history_max_items: Int = HistoryLimits.defaultItems,
        history_max_mb: Int = HistoryLimits.defaultMegabytes
    ) {
        self.enable_clipboard = enable_clipboard
        self.enable_sms = enable_sms
        self.enable_calls = enable_calls
        self.enable_focus = enable_focus
        self.max_clip_bytes = max_clip_bytes
        self.otp_keywords = otp_keywords
        self.otp_patterns = otp_patterns
        self.otp_excluded_numbers = otp_excluded_numbers
        self.clip_text = clip_text
        self.clip_rtf = clip_rtf
        self.clip_image = clip_image
        self.clip_files = clip_files
        self.lan_direct_enabled = lan_direct_enabled
        self.lan_max_clip_bytes = lan_max_clip_bytes
        self.history_enabled = history_enabled
        self.history_max_items = HistoryLimits.items(history_max_items)
        self.history_max_mb = HistoryLimits.megabytes(history_max_mb)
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
        case clip_text
        case clip_rtf
        case clip_image
        case clip_files
        case lan_direct_enabled
        case lan_max_clip_bytes
        case history_enabled
        case history_max_items
        case history_max_mb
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
        clip_text = try c.decodeIfPresent(Bool.self, forKey: .clip_text) ?? true
        clip_rtf = try c.decodeIfPresent(Bool.self, forKey: .clip_rtf) ?? true
        clip_image = try c.decodeIfPresent(Bool.self, forKey: .clip_image) ?? true
        clip_files = try c.decodeIfPresent(Bool.self, forKey: .clip_files) ?? true
        lan_direct_enabled = try c.decodeIfPresent(Bool.self, forKey: .lan_direct_enabled) ?? true
        lan_max_clip_bytes = try c.decodeIfPresent(Int.self, forKey: .lan_max_clip_bytes) ?? ProtocolConst.defaultLANMaxClipBytes
        history_enabled = try c.decodeIfPresent(Bool.self, forKey: .history_enabled) ?? false
        history_max_items = HistoryLimits.items(try c.decodeIfPresent(Int.self, forKey: .history_max_items) ?? 0)
        history_max_mb = HistoryLimits.megabytes(try c.decodeIfPresent(Int.self, forKey: .history_max_mb) ?? 0)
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
        let relay = relay_url.trimmingCharacters(in: .whitespacesAndNewlines)
        if !relay.isEmpty && !relay.hasPrefix("wss://") && !relay.hasPrefix("ws://") {
            throw CryptoEngineError.invalidPairingCode
        }
        guard !pair_id.isEmpty,
              peer_role == ProtocolConst.roleMac || peer_role == ProtocolConst.roleLinux else {
            throw CryptoEngineError.invalidPairingCode
        }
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
        let relay = bundle.relay_url.trimmingCharacters(in: .whitespacesAndNewlines)
        if !relay.isEmpty && !relay.hasPrefix("wss://") && !relay.hasPrefix("ws://") {
            throw CryptoEngineError.invalidPairingCode
        }
        guard !bundle.pair_id.isEmpty,
              bundle.peer_role == ProtocolConst.roleMac || bundle.peer_role == ProtocolConst.roleLinux else {
            throw CryptoEngineError.invalidPairingCode
        }
        return bundle
    }
}

public struct LinuxPeerInfo: Sendable, Equatable {
    public var deviceID: String
    public var name: String
    public var pub: String

    public init(deviceID: String, name: String, pub: String) {
        self.deviceID = deviceID
        self.name = name
        self.pub = pub
    }
}

public struct AgentConfig: Codable, Sendable, Equatable {
    public static let defaultIgnoredApps = [
        "com.1password.1password",
        "com.agilebits.onepassword7",
        "com.bitwarden.desktop",
        "com.apple.Passwords",
        "com.apple.keychainaccess"
    ]

    public var relay_url: String
    /// 关闭后只走局域网。旧配置没写这个字段时，有中继地址才视为开启。
    public var relay_enabled: Bool
    /// 0 表示自动选端口。大于 0 时局域网监听固定在这个 TCP 端口。
    public var lan_port: UInt16
    public var pair_id: String
    public var peer_pub: String
    /// 除第一台之外的 Linux 公钥。每把密钥单独一条端到端会话。
    public var linux_pubs: [String]
    /// 设备号到显示名。旧配置没有这个字段时当作空表。
    public var linux_names: [String: String]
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
    public var clip_text: Bool
    public var clip_rtf: Bool
    public var clip_image: Bool
    public var clip_files: Bool
    public var lan_direct_enabled: Bool
    public var lan_max_clip_bytes: Int
    public var history_enabled: Bool
    public var history_max_items: Int
    public var history_max_mb: Int

    public init(
        relay_url: String,
        pair_id: String,
        peer_pub: String,
        relay_enabled: Bool? = nil,
        lan_port: UInt16 = 0,
        linux_pubs: [String] = [],
        linux_names: [String: String] = [:],
        ignored_apps: [String] = AgentConfig.defaultIgnoredApps,
        max_clip_bytes: Int = ProtocolConst.maxClipboardBytes,
        enable_clipboard: Bool = true,
        enable_sms: Bool = true,
        enable_calls: Bool = true,
        enable_focus: Bool = true,
        otp_keywords: [String]? = nil,
        otp_patterns: [String] = [],
        otp_excluded_numbers: [String] = [],
        clip_text: Bool = true,
        clip_rtf: Bool = true,
        clip_image: Bool = true,
        clip_files: Bool = true,
        lan_direct_enabled: Bool = true,
        lan_max_clip_bytes: Int = ProtocolConst.defaultLANMaxClipBytes,
        history_enabled: Bool = false,
        history_max_items: Int = HistoryLimits.defaultItems,
        history_max_mb: Int = HistoryLimits.defaultMegabytes
    ) {
        self.relay_url = relay_url
        if let relay_enabled {
            self.relay_enabled = relay_enabled
        } else {
            self.relay_enabled = !relay_url.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        self.lan_port = lan_port
        self.pair_id = pair_id
        self.peer_pub = peer_pub
        self.linux_pubs = linux_pubs
        self.linux_names = linux_names
        self.ignored_apps = ignored_apps
        self.max_clip_bytes = max_clip_bytes
        self.enable_clipboard = enable_clipboard
        self.enable_sms = enable_sms
        self.enable_calls = enable_calls
        self.enable_focus = enable_focus
        self.otp_keywords = otp_keywords
        self.otp_patterns = otp_patterns
        self.otp_excluded_numbers = otp_excluded_numbers
        self.clip_text = clip_text
        self.clip_rtf = clip_rtf
        self.clip_image = clip_image
        self.clip_files = clip_files
        self.lan_direct_enabled = lan_direct_enabled
        self.lan_max_clip_bytes = lan_max_clip_bytes
        self.history_enabled = history_enabled
        self.history_max_items = HistoryLimits.items(history_max_items)
        self.history_max_mb = HistoryLimits.megabytes(history_max_mb)
    }

    private enum CodingKeys: String, CodingKey {
        case relay_url
        case relay_enabled
        case lan_port
        case pair_id
        case peer_pub
        case linux_pubs
        case linux_names
        case ignored_apps
        case max_clip_bytes
        case enable_clipboard
        case enable_sms
        case enable_calls
        case enable_focus
        case otp_keywords
        case otp_patterns
        case otp_excluded_numbers
        case clip_text
        case clip_rtf
        case clip_image
        case clip_files
        case lan_direct_enabled
        case lan_max_clip_bytes
        case history_enabled
        case history_max_items
        case history_max_mb
    }

    /// 省略的可选字段使用默认值，便于手写的 config.json 只填配对信息。
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        relay_url = try container.decode(String.self, forKey: .relay_url)
        if container.contains(.relay_enabled) {
            relay_enabled = try container.decode(Bool.self, forKey: .relay_enabled)
        } else {
            relay_enabled = !relay_url.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        lan_port = try container.decodeIfPresent(UInt16.self, forKey: .lan_port) ?? 0
        pair_id = try container.decode(String.self, forKey: .pair_id)
        peer_pub = try container.decode(String.self, forKey: .peer_pub)
        linux_pubs = try container.decodeIfPresent([String].self, forKey: .linux_pubs) ?? []
        linux_names = try container.decodeIfPresent([String: String].self, forKey: .linux_names) ?? [:]
        ignored_apps = try container.decodeIfPresent([String].self, forKey: .ignored_apps) ?? Self.defaultIgnoredApps
        max_clip_bytes = try container.decodeIfPresent(Int.self, forKey: .max_clip_bytes) ?? ProtocolConst.maxClipboardBytes
        enable_clipboard = try container.decodeIfPresent(Bool.self, forKey: .enable_clipboard) ?? true
        enable_sms = try container.decodeIfPresent(Bool.self, forKey: .enable_sms) ?? true
        enable_calls = try container.decodeIfPresent(Bool.self, forKey: .enable_calls) ?? true
        enable_focus = try container.decodeIfPresent(Bool.self, forKey: .enable_focus) ?? true
        otp_keywords = try container.decodeIfPresent([String].self, forKey: .otp_keywords)
        otp_patterns = try container.decodeIfPresent([String].self, forKey: .otp_patterns) ?? []
        otp_excluded_numbers = try container.decodeIfPresent([String].self, forKey: .otp_excluded_numbers) ?? []
        clip_text = try container.decodeIfPresent(Bool.self, forKey: .clip_text) ?? true
        clip_rtf = try container.decodeIfPresent(Bool.self, forKey: .clip_rtf) ?? true
        clip_image = try container.decodeIfPresent(Bool.self, forKey: .clip_image) ?? true
        clip_files = try container.decodeIfPresent(Bool.self, forKey: .clip_files) ?? true
        lan_direct_enabled = try container.decodeIfPresent(Bool.self, forKey: .lan_direct_enabled) ?? true
        lan_max_clip_bytes = try container.decodeIfPresent(Int.self, forKey: .lan_max_clip_bytes) ?? ProtocolConst.defaultLANMaxClipBytes
        history_enabled = try container.decodeIfPresent(Bool.self, forKey: .history_enabled) ?? false
        history_max_items = HistoryLimits.items(try container.decodeIfPresent(Int.self, forKey: .history_max_items) ?? 0)
        history_max_mb = HistoryLimits.megabytes(try container.decodeIfPresent(Int.self, forKey: .history_max_mb) ?? 0)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(relay_url, forKey: .relay_url)
        try container.encode(relay_enabled, forKey: .relay_enabled)
        try container.encode(lan_port, forKey: .lan_port)
        try container.encode(pair_id, forKey: .pair_id)
        try container.encode(peer_pub, forKey: .peer_pub)
        try container.encode(linux_pubs, forKey: .linux_pubs)
        try container.encode(linux_names, forKey: .linux_names)
        try container.encode(ignored_apps, forKey: .ignored_apps)
        try container.encode(max_clip_bytes, forKey: .max_clip_bytes)
        try container.encode(enable_clipboard, forKey: .enable_clipboard)
        try container.encode(enable_sms, forKey: .enable_sms)
        try container.encode(enable_calls, forKey: .enable_calls)
        try container.encode(enable_focus, forKey: .enable_focus)
        try container.encodeIfPresent(otp_keywords, forKey: .otp_keywords)
        try container.encode(otp_patterns, forKey: .otp_patterns)
        try container.encode(otp_excluded_numbers, forKey: .otp_excluded_numbers)
        try container.encode(clip_text, forKey: .clip_text)
        try container.encode(clip_rtf, forKey: .clip_rtf)
        try container.encode(clip_image, forKey: .clip_image)
        try container.encode(clip_files, forKey: .clip_files)
        try container.encode(lan_direct_enabled, forKey: .lan_direct_enabled)
        try container.encode(lan_max_clip_bytes, forKey: .lan_max_clip_bytes)
        try container.encode(history_enabled, forKey: .history_enabled)
        try container.encode(history_max_items, forKey: .history_max_items)
        try container.encode(history_max_mb, forKey: .history_max_mb)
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
            otp_excluded_numbers: otp_excluded_numbers,
            clip_text: clip_text,
            clip_rtf: clip_rtf,
            clip_image: clip_image,
            clip_files: clip_files,
            lan_direct_enabled: lan_direct_enabled,
            lan_max_clip_bytes: lan_max_clip_bytes,
            history_enabled: history_enabled,
            history_max_items: history_max_items,
            history_max_mb: history_max_mb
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
        next.clip_text = shared.clip_text
        next.clip_rtf = shared.clip_rtf
        next.clip_image = shared.clip_image
        next.clip_files = shared.clip_files
        next.lan_direct_enabled = shared.lan_direct_enabled
        next.lan_max_clip_bytes = shared.lan_max_clip_bytes > 0 ? shared.lan_max_clip_bytes : next.lan_max_clip_bytes
        next.history_enabled = shared.history_enabled
        next.history_max_items = HistoryLimits.items(shared.history_max_items)
        next.history_max_mb = HistoryLimits.megabytes(shared.history_max_mb)
        return next
    }

    public func lanClipLimit() -> Int {
        lan_max_clip_bytes > 0 ? lan_max_clip_bytes : ProtocolConst.defaultLANMaxClipBytes
    }

    public func pinnedLinuxKeys() -> [String] {
        var keys: [String] = []
        for key in [peer_pub] + linux_pubs {
            let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty || keys.contains(trimmed) { continue }
            keys.append(trimmed)
        }
        return keys
    }

    /// 已配对 Linux 的设备号、显示名和公钥。名字缺失时为空字符串。
    public func linuxPeers() -> [LinuxPeerInfo] {
        var peers: [LinuxPeerInfo] = []
        for key in pinnedLinuxKeys() {
            guard let pub = try? IdentityKeyPair.parsePublicKey(base64: key) else { continue }
            let deviceID = IdentityKeyPair.deviceID(fromPublicKey: pub.rawRepresentation)
            peers.append(LinuxPeerInfo(deviceID: deviceID, name: linux_names[deviceID] ?? "", pub: key))
        }
        return peers
    }

    /// 记下新的 Linux 公钥和显示名。第一把有效公钥放在 peer_pub，其余追加到 linux_pubs。
    public func addingLinuxPeer(pub: String, name: String) -> AgentConfig {
        var next = self
        let trimmed = pub.trimmingCharacters(in: .whitespacesAndNewlines)
        let display = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if next.peer_pub.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            next.peer_pub = trimmed
        } else if next.peer_pub != trimmed && !next.linux_pubs.contains(trimmed) {
            next.linux_pubs.append(trimmed)
        }
        if let key = try? IdentityKeyPair.parsePublicKey(base64: trimmed) {
            let deviceID = IdentityKeyPair.deviceID(fromPublicKey: key.rawRepresentation)
            if !display.isEmpty {
                next.linux_names[deviceID] = display
            }
        }
        return next
    }

    /// 按设备号移除一台 Linux。删掉的是 peer_pub 时，用下一把公钥顶上。
    /// 最后一台也删掉后，公钥列表清空，其余配置仍保留。
    public func removingLinuxPeer(deviceID: String) -> AgentConfig {
        var next = self
        let target = deviceID.trimmingCharacters(in: .whitespacesAndNewlines)
        var kept: [String] = []
        for key in pinnedLinuxKeys() {
            guard let pub = try? IdentityKeyPair.parsePublicKey(base64: key) else {
                kept.append(key)
                continue
            }
            let id = IdentityKeyPair.deviceID(fromPublicKey: pub.rawRepresentation)
            if id == target { continue }
            kept.append(key)
        }
        if kept.isEmpty {
            next.peer_pub = ""
            next.linux_pubs = []
        } else {
            next.peer_pub = kept[0]
            next.linux_pubs = Array(kept.dropFirst())
        }
        next.linux_names.removeValue(forKey: target)
        return next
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
        let relayOn = !relayURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        if var current = existing, current.relay_url == relayURL, current.pair_id == pairID {
            if current.peer_pub != peerPub && !current.linux_pubs.contains(peerPub) {
                current.linux_pubs.append(peerPub)
            }
            current.relay_enabled = relayOn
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
