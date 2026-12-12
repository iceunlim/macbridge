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

	MsgTypeClipboard       = "clipboard_sync"
	MsgTypeSMS             = "sms_received"
	MsgTypeCall            = "call_event"
	MsgTypeAppNotification = "app_notification"
	MsgTypeIconPayload     = "icon_payload"

	MaxClipboardBytes = 10 * 1024 * 1024 // 10 MiB
	MaxEnvelopeBytes  = 16 * 1024 * 1024 // 含 Base64 膨胀与 JSON 信封
)

// Envelope 是 WebSocket 上所有消息的外层信封，Relay 仅检查路由与鉴权字段，无法解密 Ciphertext。
type Envelope struct {
	Version    int    `json:"v"`
	Op         string `json:"op"`
	Nonce      string `json:"nonce,omitempty"`
	PairID     string `json:"pair_id,omitempty"`
	DeviceID   string `json:"device_id,omitempty"`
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
	Type            string           `json:"type"`
	Timestamp       int64            `json:"ts"`
	Clipboard       *ClipboardSync   `json:"clipboard,omitempty"`
	SMS             *SMSReceived     `json:"sms,omitempty"`
	Call            *CallEvent       `json:"call,omitempty"`
	AppNotification *AppNotification `json:"app_notification,omitempty"`
	Icon            *IconPayload     `json:"icon,omitempty"`
}

// ClipboardSync 表示一次剪贴板同步内容（文本或图片）。
type ClipboardSync struct {
	OriginDeviceID string `json:"origin_device_id"`
	MIME           string `json:"mime"`
	SHA256         string `json:"sha256"`
	Text           string `json:"text,omitempty"`
	DataB64        string `json:"data_b64,omitempty"`
	SourceApp      string `json:"source_app,omitempty"`
}

// SMSReceived 表示 Mac 采集到的新入站短信（Phase 2 使用）。
type SMSReceived struct {
	MessageID    string `json:"msg_id"`
	SenderName   string `json:"sender_name,omitempty"`
	SenderHandle string `json:"sender_handle"`
	Body         string `json:"body"`
	OTPCode      string `json:"otp_code,omitempty"`
}

// CallEvent 表示 Mac 采集到的实时来电状态变更（Phase 2 使用）。
type CallEvent struct {
	CallID       string `json:"call_id"`
	State        string `json:"state"` // ringing | answered | ended | missed
	CallerName   string `json:"caller_name,omitempty"`
	CallerHandle string `json:"caller_handle,omitempty"`
	Service      string `json:"service,omitempty"` // cellular | facetime
}

// AppNotification 表示 Mac 采集到的 iPhone/远程 App 通知（Phase 3 使用）。
type AppNotification struct {
	NotifID  string `json:"notif_id"`
	BundleID string `json:"bundle_id"`
	AppName  string `json:"app_name"`
	Title    string `json:"title,omitempty"`
	Subtitle string `json:"subtitle,omitempty"`
	Body     string `json:"body,omitempty"`
	IconHash string `json:"icon_hash,omitempty"`
}

// IconPayload 按需同步应用图标二进制内容。
type IconPayload struct {
	IconHash string `json:"icon_hash"`
	MIME     string `json:"mime"`
	DataB64  string `json:"data_b64"`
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
	case MsgTypeAppNotification:
		if p.AppNotification == nil || p.AppNotification.NotifID == "" {
			return errors.New("app notification payload invalid")
		}
	case MsgTypeIconPayload:
		if p.Icon == nil || p.Icon.IconHash == "" {
			return errors.New("icon payload invalid")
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
