package protocol

import (
	"encoding/json"
	"errors"
	"fmt"
)

const (
	ProtocolVersion = 1

	RoleMac   = "mac"
	RoleLinux = "linux"

	DirMacToLinux = "mac2linux"
	DirLinuxToMac = "linux2mac"

	OpAuthChallenge = "auth_challenge"
	OpAuthResponse  = "auth_response"
	OpAuthOK        = "auth_ok"
	OpPeerStatus    = "peer_status"
	OpE2EEHello     = "e2ee_hello"
	OpE2EEHelloAck  = "e2ee_hello_ack"
	OpRelayData     = "relay_data"
	OpError         = "error"
	OpLANPing       = "lan_ping"
	OpLANPong       = "lan_pong"

	MsgTypeClipboard         = "clipboard_sync"
	MsgTypeSMS               = "sms_received"
	MsgTypeCall              = "call_event"
	MsgTypeDoNotDisturb      = "dnd_state"
	MsgTypeRulesGet          = "rules_get"
	MsgTypeRulesPut          = "rules_put"
	MsgTypeRulesState        = "rules_state"
	MsgTypeLANEndpoints      = "lan_endpoints"
	MsgTypeClipOffer         = "clip_offer"
	MsgTypeClipPull          = "clip_pull"
	MsgTypeClipChunk         = "clip_chunk"
	MsgTypeClipPullErr       = "clip_pull_err"
	MsgTypeHistoryList       = "history_list"
	MsgTypeHistoryListResp   = "history_list_resp"
	MsgTypeHistoryAction     = "history_action"
	MsgTypeHistoryActionResp = "history_action_resp"

	ClipKindText  = "text"
	ClipKindRTF   = "rtf"
	ClipKindImage = "image"
	ClipKindFiles = "files"

	MaxClipboardBytes      = 10 * 1024 * 1024  // 10 MiB，中继直接同步默认上限
	DefaultLANMaxClipBytes = 50 * 1024 * 1024  // 50 MiB，局域网直接同步默认上限（超此大小走不设总上限的 Lazy Pull）
	LazyPullThreshold      = 256 * 1024        // OfferStore/OfferPuller 落盘阈值
	ClipChunkSize          = 64 * 1024         // clip_chunk 正文上限
	MaxLANFrameBytes       = 64 * 1024 * 1024  // 局域网 TCP 单帧上限
	NoClipLimit            = -1                // 局域网 Lazy Pull 不设总上限
	MaxEnvelopeBytes       = 16 * 1024 * 1024  // 旧 JSON 信封上限，仅作兼容参考
	MaxWSMessageBytes      = 64 * 1024 * 1024  // WebSocket 单帧上限，容纳二进制剪贴板
	MaxDecompressedBytes   = 128 * 1024 * 1024 // 解压后硬上限，挡住 zip bomb
	BinaryCompressMin      = 512

	MIMEClipboardPlain = "text/plain;charset=utf-8"
	MIMEClipboardHTML  = "text/html"
	MIMEClipboardFiles = "application/x-macbridge-files"
)

// Envelope 是 WebSocket 上所有消息的外层信封，Relay 仅检查路由与鉴权字段，无法解密 Ciphertext。
type Envelope struct {
	Version    int    `json:"v"`
	Op         string `json:"op"`
	Nonce      string `json:"nonce,omitempty"`
	PairID     string `json:"pair_id,omitempty"`
	DeviceID   string `json:"device_id,omitempty"`
	To         string `json:"to,omitempty"`
	Role       string `json:"role,omitempty"`
	Timestamp  int64  `json:"ts,omitempty"`
	Signature  string `json:"sig,omitempty"`
	PeerOnline *bool  `json:"peer_online,omitempty"`
	SessionID  string `json:"session_id,omitempty"`
	Ephemeral  string `json:"ek_pub,omitempty"`
	Direction  string `json:"dir,omitempty"`
	Seq        uint64 `json:"seq,omitempty"`
	Ciphertext string `json:"ciphertext,omitempty"`
	ErrorCode  string `json:"error_code,omitempty"`
	ErrorMsg   string `json:"error_msg,omitempty"`
}

// Payload 是端到端加密后内部明文的统一容器。
type Payload struct {
	Type              string             `json:"type"`
	Timestamp         int64              `json:"ts"`
	Clipboard         *ClipboardSync     `json:"clipboard,omitempty"`
	SMS               *SMSReceived       `json:"sms,omitempty"`
	Call              *CallEvent         `json:"call,omitempty"`
	DND               *DoNotDisturbState `json:"dnd,omitempty"`
	Settings          *SharedSettings    `json:"settings,omitempty"`
	LAN               *LANEndpoints      `json:"lan_endpoints,omitempty"`
	ClipOffer         *ClipOffer         `json:"clip_offer,omitempty"`
	ClipPull          *ClipPull          `json:"clip_pull,omitempty"`
	ClipChunk         *ClipChunk         `json:"clip_chunk,omitempty"`
	ClipPullErr       *ClipPullErr       `json:"clip_pull_err,omitempty"`
	HistoryList       *HistoryListReq    `json:"history_list,omitempty"`
	HistoryListResp   *HistoryListResp   `json:"history_list_resp,omitempty"`
	HistoryAction     *HistoryAction     `json:"history_action,omitempty"`
	HistoryActionResp *HistoryActionResp `json:"history_action_resp,omitempty"`
}

// DoNotDisturbState 是 Mac 静音状态。true 表示勿扰或睡眠专注打开。
type DoNotDisturbState struct {
	Enabled bool `json:"enabled"`
}

// SharedSettings 是 Mac（主端）保存并下发的规则与主开关状态。明文只留在 Mac 和 Linux，中继看不到。
// Enable* 表示 Mac 主开关是否开启；Linux 自身的从开关保存在本机 config.json，不走这里回写。
type SharedSettings struct {
	EnableClipboard    bool     `json:"enable_clipboard"`
	EnableSMS          bool     `json:"enable_sms"`
	EnableCalls        bool     `json:"enable_calls"`
	EnableFocus        bool     `json:"enable_focus"`
	MaxClipBytes       int      `json:"max_clip_bytes"`
	OTPKeywords        []string `json:"otp_keywords,omitempty"`
	OTPPatterns        []string `json:"otp_patterns"`
	OTPExcludedNumbers []string `json:"otp_excluded_numbers"`
	// 四类剪贴板开关。nil 表示旧配置没写该字段，按开启处理。
	ClipText  *bool `json:"clip_text,omitempty"`
	ClipRTF   *bool `json:"clip_rtf,omitempty"`
	ClipImage *bool `json:"clip_image,omitempty"`
	ClipFiles *bool `json:"clip_files,omitempty"`
	// 局域网直连与懒拉取。nil / 非正数表示沿用默认：直连开启、上限 200 MiB、标记临时内容。
	LANDirectEnabled *bool `json:"lan_direct_enabled,omitempty"`
	LANMaxClipBytes  int   `json:"lan_max_clip_bytes,omitempty"`
	MarkTransient    *bool `json:"mark_transient,omitempty"`
	// 剪贴板历史默认关闭。省略 history_enabled 时为 false。条数和容量在读取时夹紧。
	HistoryEnabled  bool `json:"history_enabled"`
	HistoryMaxItems int  `json:"history_max_items"`
	HistoryMaxMB    int  `json:"history_max_mb"`
}

func boolEnabled(v *bool) bool {
	return v == nil || *v
}

// ClipTextEnabled 报告纯文本是否同步。字段省略时为 true。
func (s SharedSettings) ClipTextEnabled() bool { return boolEnabled(s.ClipText) }

// ClipRTFEnabled 报告富文本是否同步。字段省略时为 true（读取时纯文本优先于富文本，确保终端兼容）。
func (s SharedSettings) ClipRTFEnabled() bool { return boolEnabled(s.ClipRTF) }

// ClipImageEnabled 报告图片是否同步。字段省略时为 true。
func (s SharedSettings) ClipImageEnabled() bool { return boolEnabled(s.ClipImage) }

// ClipFilesEnabled 报告文件是否同步。字段省略时为 true。
func (s SharedSettings) ClipFilesEnabled() bool { return boolEnabled(s.ClipFiles) }

// LANDirectEnabledValue 报告是否允许局域网直连。字段省略时为 true。
func (s SharedSettings) LANDirectEnabledValue() bool { return boolEnabled(s.LANDirectEnabled) }

// LANClipLimit 返回局域网单条上限。非正数时用 DefaultLANMaxClipBytes。
func (s SharedSettings) LANClipLimit() int {
	if s.LANMaxClipBytes <= 0 {
		return DefaultLANMaxClipBytes
	}
	return s.LANMaxClipBytes
}

// MarkTransientEnabled 报告大块剪贴板是否标记为临时内容，避免第三方历史工具自动拉取。省略时为 true。
func (s SharedSettings) MarkTransientEnabled() bool { return boolEnabled(s.MarkTransient) }

// NormalizeHistoryItems 把条数夹到 10…1000。非正数视为未设置，返回默认 100。
func NormalizeHistoryItems(n int) int {
	if n <= 0 {
		return 100
	}
	if n < 10 {
		return 10
	}
	if n > 1000 {
		return 1000
	}
	return n
}

// NormalizeHistoryMB 把缓存上限夹到 20…2048 MiB。非正数视为未设置，返回默认 200。
func NormalizeHistoryMB(n int) int {
	if n <= 0 {
		return 200
	}
	if n < 20 {
		return 20
	}
	if n > 2048 {
		return 2048
	}
	return n
}

// HistoryItemLimit 返回夹紧后的历史条数上限。
func (s SharedSettings) HistoryItemLimit() int { return NormalizeHistoryItems(s.HistoryMaxItems) }

// HistoryMegabytes 返回夹紧后的历史缓存上限，单位 MiB。
func (s SharedSettings) HistoryMegabytes() int { return NormalizeHistoryMB(s.HistoryMaxMB) }

// HistorySummary 是历史列表里的一条摘要。正文不在这里，缩略图用 PNG 的标准 Base64。
type HistorySummary struct {
	ID        string   `json:"id"`
	Kind      string   `json:"kind"`
	MIME      string   `json:"mime"`
	Preview   string   `json:"preview"`
	Size      int64    `json:"size"`
	Pinned    bool     `json:"pinned"`
	CreatedAt int64    `json:"created_at"`
	FileNames []string `json:"file_names,omitempty"`
	ThumbB64  string   `json:"thumb_b64,omitempty"`
}

// HistoryListReq 向 Mac 查询历史。query 为空表示不过滤。
type HistoryListReq struct {
	ReqID  string `json:"req_id"`
	Query  string `json:"query,omitempty"`
	Limit  int    `json:"limit,omitempty"`
	Offset int    `json:"offset,omitempty"`
}

// HistoryListResp 是单播给请求方的历史摘要。items 为空数组表示没有记录或历史未开启。
type HistoryListResp struct {
	ReqID string           `json:"req_id"`
	Items []HistorySummary `json:"items"`
}

// HistoryAction 修改或重新粘贴一条历史。clear 不需要 id。
type HistoryAction struct {
	ReqID  string `json:"req_id"`
	Action string `json:"action"`
	ID     string `json:"id,omitempty"`
}

// HistoryActionResp 表示这次历史操作是否被 Mac 接受。
type HistoryActionResp struct {
	ReqID string `json:"req_id"`
	OK    bool   `json:"ok"`
	Error string `json:"error,omitempty"`
}

// ValidHistoryAction 报告 action 是否是约定的五种操作之一。
func ValidHistoryAction(action string) bool {
	switch action {
	case "paste", "pin", "unpin", "delete", "clear":
		return true
	default:
		return false
	}
}

// LANEndpoints 是 Mac 通过中继告知 Linux 的局域网监听地址。port 为 0 或 ips 为空表示关闭直连。
type LANEndpoints struct {
	Port uint16   `json:"port"`
	IPs  []string `json:"ips"`
}

// ClipOffer 只携带元数据。正文留在发送方，对端真正读取时再 clip_pull。
type ClipOffer struct {
	OfferID        string   `json:"offer_id"`
	OriginDeviceID string   `json:"origin_device_id"`
	Kind           string   `json:"kind"`
	MIME           string   `json:"mime"`
	Size           int64    `json:"size"`
	SHA256         string   `json:"sha256"`
	FileNames      []string `json:"file_names,omitempty"`
	TextFallback   string   `json:"text_fallback,omitempty"`
	Transient      bool     `json:"transient"`
	ExpiresAt      int64    `json:"expires_at"`
}

// ClipPull 向 offer 的持有者请求正文。requester 供 Mac 在多台 Linux 之间转发时识别要回给谁。
type ClipPull struct {
	OfferID           string `json:"offer_id"`
	RequesterDeviceID string `json:"requester_device_id,omitempty"`
}

// ClipChunk 的正文不在 JSON 里，而在二进制内层的 body 中，单片不超过 ClipChunkSize。
type ClipChunk struct {
	OfferID   string `json:"offer_id"`
	Seq       uint32 `json:"seq"`
	TotalSize int64  `json:"total_size"`
	EOF       bool   `json:"eof"`
}

// ClipPullErr 表示 offer 不存在、已过期或校验失败。
type ClipPullErr struct {
	OfferID string `json:"offer_id"`
	Reason  string `json:"reason"`
}

// ValidClipKind 报告 kind 是否是协议约定的四种之一。
func ValidClipKind(kind string) bool {
	switch kind {
	case ClipKindText, ClipKindRTF, ClipKindImage, ClipKindFiles:
		return true
	default:
		return false
	}
}

// ClipboardSync 表示一次剪贴板同步。二进制帧里正文放在 body，此处不再带 text / data_b64。
type ClipboardSync struct {
	OriginDeviceID string   `json:"origin_device_id"`
	MIME           string   `json:"mime"`
	SHA256         string   `json:"sha256"`
	Text           string   `json:"text,omitempty"`
	DataB64        string   `json:"data_b64,omitempty"`
	SourceApp      string   `json:"source_app,omitempty"`
	TextFallback   string   `json:"text_fallback,omitempty"`
	FileNames      []string `json:"file_names,omitempty"`
}

// SMSReceived 表示 Mac 采集到的新入站短信。
type SMSReceived struct {
	MessageID    string `json:"msg_id"`
	SenderName   string `json:"sender_name,omitempty"`
	SenderHandle string `json:"sender_handle"`
	Body         string `json:"body"`
	OTPCode      string `json:"otp_code,omitempty"`
}

// CallEvent 表示从 iPhone 电话或 FaceTime 通知得到的来电。
// 只区分正在响和未接。接听和结束没有可发给普通程序的状态。
type CallEvent struct {
	CallID       string `json:"call_id"`
	State        string `json:"state"` // ringing | missed
	CallerName   string `json:"caller_name,omitempty"`
	CallerHandle string `json:"caller_handle,omitempty"`
	Service      string `json:"service,omitempty"` // cellular | facetime
}

// ValidateDirection 校验方向与发送角色的合法性。
func ValidateRole(role string) error {
	if role != RoleMac && role != RoleLinux {
		return fmt.Errorf("invalid role %q", role)
	}
	return nil
}

// ValidatePayload 检查业务明文载荷的基本完整性。
func ValidatePayload(p *Payload) error {
	if p == nil {
		return errors.New("nil payload")
	}
	switch p.Type {
	case MsgTypeClipboard:
		if p.Clipboard == nil {
			return errors.New("clipboard payload missing body")
		}
		if p.Clipboard.MIME == "" || p.Clipboard.SHA256 == "" {
			return errors.New("clipboard payload missing mime or sha256")
		}
	case MsgTypeSMS:
		if p.SMS == nil || p.SMS.MessageID == "" {
			return errors.New("sms payload invalid")
		}
	case MsgTypeCall:
		if p.Call == nil || p.Call.CallID == "" {
			return errors.New("call payload invalid")
		}
	case MsgTypeDoNotDisturb:
		if p.DND == nil {
			return errors.New("dnd payload missing body")
		}
	case MsgTypeRulesPut, MsgTypeRulesState:
		if p.Settings == nil {
			return errors.New("settings payload missing body")
		}
	case MsgTypeRulesGet:
	case MsgTypeLANEndpoints:
		if p.LAN == nil {
			return errors.New("lan endpoints missing")
		}
	case MsgTypeClipOffer:
		if p.ClipOffer == nil || p.ClipOffer.OfferID == "" || p.ClipOffer.OriginDeviceID == "" || p.ClipOffer.MIME == "" || p.ClipOffer.SHA256 == "" {
			return errors.New("clip offer invalid")
		}
		if !ValidClipKind(p.ClipOffer.Kind) || p.ClipOffer.Size < 0 {
			return errors.New("clip offer kind or size invalid")
		}
	case MsgTypeClipPull:
		if p.ClipPull == nil || p.ClipPull.OfferID == "" {
			return errors.New("clip pull invalid")
		}
	case MsgTypeClipChunk:
		if p.ClipChunk == nil || p.ClipChunk.OfferID == "" {
			return errors.New("clip chunk invalid")
		}
		if p.ClipChunk.TotalSize < 0 {
			return errors.New("clip chunk size invalid")
		}
	case MsgTypeClipPullErr:
		if p.ClipPullErr == nil || p.ClipPullErr.OfferID == "" || p.ClipPullErr.Reason == "" {
			return errors.New("clip pull error invalid")
		}
	case MsgTypeHistoryList:
		if p.HistoryList == nil || p.HistoryList.ReqID == "" {
			return errors.New("history list invalid")
		}
		if p.HistoryList.Limit < 0 || p.HistoryList.Offset < 0 {
			return errors.New("history list range invalid")
		}
	case MsgTypeHistoryListResp:
		if p.HistoryListResp == nil || p.HistoryListResp.ReqID == "" {
			return errors.New("history list response invalid")
		}
	case MsgTypeHistoryAction:
		if p.HistoryAction == nil || p.HistoryAction.ReqID == "" || !ValidHistoryAction(p.HistoryAction.Action) {
			return errors.New("history action invalid")
		}
		if p.HistoryAction.Action != "clear" && p.HistoryAction.ID == "" {
			return errors.New("history action missing id")
		}
	case MsgTypeHistoryActionResp:
		if p.HistoryActionResp == nil || p.HistoryActionResp.ReqID == "" {
			return errors.New("history action response invalid")
		}
	default:
		return fmt.Errorf("unknown payload type %q", p.Type)
	}
	return nil
}

// EncodePayload 将明文载荷序列化为紧凑 JSON。
func EncodePayload(p *Payload) ([]byte, error) {
	if err := ValidatePayload(p); err != nil {
		return nil, err
	}
	return json.Marshal(p)
}

// DecodePayload 解析并校验明文载荷。
func DecodePayload(raw []byte) (*Payload, error) {
	var p Payload
	if err := json.Unmarshal(raw, &p); err != nil {
		return nil, fmt.Errorf("unmarshal payload: %w", err)
	}
	if err := ValidatePayload(&p); err != nil {
		return nil, err
	}
	return &p, nil
}
