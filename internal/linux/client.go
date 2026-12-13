package linux

import (
	"context"
	"crypto/ed25519"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"log/slog"
	"sync"
	"time"

	"github.com/coder/websocket"
	"github.com/coder/websocket/wsjson"

	"github.com/iceunlim/macbridge/internal/protocol"
)

// ClientConfig 保存 Linux 守护进程持久化配置（不含私钥，私钥存 GNOME Keyring）。
// Sync* 为 nil 时默认开启；每个开关只决定本台 Linux 是否参与对应同步。
type ClientConfig struct {
	RelayURL         string `json:"relay_url"`
	PairID           string `json:"pair_id"`
	PeerPubB64       string `json:"peer_pub"`
	AutoCopyOTP      bool   `json:"auto_copy_otp"`
	MaxClipBytes     int    `json:"max_clip_bytes,omitempty"`
	SyncClipboard    *bool  `json:"sync_clipboard,omitempty"`
	SyncSMS          *bool  `json:"sync_sms,omitempty"`
	SyncCalls        *bool  `json:"sync_calls,omitempty"`
	SyncFocus        *bool  `json:"sync_focus,omitempty"`
	AutoCheckUpdates *bool  `json:"auto_check_updates,omitempty"`
}

func (c ClientConfig) AutoCheckUpdatesEnabled() bool {
	return c.AutoCheckUpdates == nil || *c.AutoCheckUpdates
}

func (c ClientConfig) ClipboardSyncEnabled() bool {
	return c.SyncClipboard == nil || *c.SyncClipboard
}

func (c ClientConfig) SMSSyncEnabled() bool {
	return c.SyncSMS == nil || *c.SyncSMS
}

func (c ClientConfig) CallsSyncEnabled() bool {
	return c.SyncCalls == nil || *c.SyncCalls
}

func (c ClientConfig) FocusSyncEnabled() bool {
	return c.SyncFocus == nil || *c.SyncFocus
}

// wireMessage 是发往中继的一条 WebSocket 帧。控制消息是 JSON，业务载荷是二进制帧。
type wireMessage struct {
	isBinary bool
	env      protocol.Envelope
	raw      []byte
}

// BridgeClient 管理 Fedora 端到公网 Relay 的 WSS 连接与端到端加密会话。
type BridgeClient struct {
	cfg      ClientConfig
	identity *protocol.IdentityKeyPair
	peerPub  ed25519.PublicKey
	logger   *slog.Logger

	onPayload      func(*protocol.Payload, []byte)
	onStatusChange func(connected, peerOnline bool)

	mu         sync.Mutex
	conn       *websocket.Conn
	sendCh     chan wireMessage
	cipher     *protocol.SessionCipher
	connected  bool
	peerOnline bool
}

func NewBridgeClient(
	cfg ClientConfig,
	identity *protocol.IdentityKeyPair,
	logger *slog.Logger,
	onPayload func(*protocol.Payload, []byte),
	onStatusChange func(connected, peerOnline bool),
) (*BridgeClient, error) {
	if logger == nil {
		logger = slog.Default()
	}
	peerPub, err := protocol.ParsePublicKeyBase64(cfg.PeerPubB64)
	if err != nil {
		return nil, fmt.Errorf("parse peer public key: %w", err)
	}
	return &BridgeClient{
		cfg:            cfg,
		identity:       identity,
		peerPub:        peerPub,
		logger:         logger,
		onPayload:      onPayload,
		onStatusChange: onStatusChange,
	}, nil
}

// Run 持续保持与 Relay 的连接，异常断线后按指数退避自动重连。
func (c *BridgeClient) Run(ctx context.Context) {
	backoffs := []time.Duration{time.Second, 2 * time.Second, 5 * time.Second, 10 * time.Second, 30 * time.Second}
	attempt := 0

	for {
		if ctx.Err() != nil {
			return
		}
		err := c.runOnce(ctx)
		c.setStatus(false, false)
		if ctx.Err() != nil {
			return
		}
		wait := backoffs[min(attempt, len(backoffs)-1)]
		attempt++
		c.logger.Warn("relay connection dropped, reconnecting", "err", err, "retry_in", wait)

		select {
		case <-ctx.Done():
			return
		case <-time.After(wait):
		}
	}
}

// UpdateRelayURL 改中继地址并断开当前连接，让重连循环用新地址继续。身份密钥不变。
func (c *BridgeClient) UpdateRelayURL(url string) {
	c.mu.Lock()
	c.cfg.RelayURL = url
	conn := c.conn
	c.mu.Unlock()
	if conn != nil {
		_ = conn.Close(websocket.StatusGoingAway, "relay changed")
	}
}

func (c *BridgeClient) currentRelayURL() string {
	c.mu.Lock()
	defer c.mu.Unlock()
	return c.cfg.RelayURL
}

func (c *BridgeClient) runOnce(ctx context.Context) error {
	dialCtx, cancel := context.WithTimeout(ctx, 15*time.Second)
	conn, _, err := websocket.Dial(dialCtx, c.currentRelayURL(), nil)
	cancel()
	if err != nil {
		return fmt.Errorf("dial relay: %w", err)
	}
	conn.SetReadLimit(protocol.MaxWSMessageBytes)
	defer conn.CloseNow()

	peerOnline, err := c.authenticate(ctx, conn)
	if err != nil {
		return fmt.Errorf("relay auth: %w", err)
	}

	sendCh := make(chan wireMessage, 64)
	connCtx, connCancel := context.WithCancel(ctx)
	defer connCancel()

	c.mu.Lock()
	c.conn = conn
	c.sendCh = sendCh
	c.cipher = nil
	c.mu.Unlock()
	c.setStatus(true, peerOnline)

	c.logger.Info("connected to relay", "pair_id", c.cfg.PairID, "peer_online", peerOnline)

	var wg sync.WaitGroup
	wg.Add(1)
	go func() {
		defer wg.Done()
		c.writeLoop(connCtx, conn, sendCh, connCancel)
	}()

	err = c.readLoop(connCtx, conn)
	connCancel()
	wg.Wait()

	c.mu.Lock()
	c.conn = nil
	c.sendCh = nil
	c.cipher = nil
	c.mu.Unlock()
	return err
}

func (c *BridgeClient) authenticate(ctx context.Context, conn *websocket.Conn) (bool, error) {
	actx, cancel := context.WithTimeout(ctx, 10*time.Second)
	defer cancel()

	var ch protocol.Envelope
	if err := wsjson.Read(actx, conn, &ch); err != nil {
		return false, err
	}
	if ch.Op != protocol.OpAuthChallenge {
		return false, fmt.Errorf("expected auth_challenge, got %q", ch.Op)
	}
	nonce, err := base64.StdEncoding.DecodeString(ch.Nonce)
	if err != nil {
		return false, fmt.Errorf("decode challenge nonce: %w", err)
	}

	ts := time.Now().Unix()
	resp := protocol.Envelope{
		Version:   protocol.ProtocolVersion,
		Op:        protocol.OpAuthResponse,
		PairID:    c.cfg.PairID,
		DeviceID:  c.identity.DeviceID(),
		Timestamp: ts,
		Signature: c.identity.SignAuthChallenge(nonce, c.cfg.PairID, ts),
	}
	if err := wsjson.Write(actx, conn, resp); err != nil {
		return false, err
	}

	var okEnv protocol.Envelope
	if err := wsjson.Read(actx, conn, &okEnv); err != nil {
		return false, err
	}
	if okEnv.Op != protocol.OpAuthOK {
		return false, fmt.Errorf("auth rejected: %s %s", okEnv.ErrorCode, okEnv.ErrorMsg)
	}
	return okEnv.PeerOnline != nil && *okEnv.PeerOnline, nil
}

func (c *BridgeClient) readLoop(ctx context.Context, conn *websocket.Conn) error {
	for {
		kind, data, err := conn.Read(ctx)
		if err != nil {
			return err
		}
		switch kind {
		case websocket.MessageText:
			var env protocol.Envelope
			if err := json.Unmarshal(data, &env); err != nil {
				continue
			}
			switch env.Op {
			case protocol.OpPeerStatus:
				online := env.PeerOnline != nil && *env.PeerOnline
				if !online {
					c.mu.Lock()
					c.cipher = nil
					c.mu.Unlock()
				}
				c.setStatus(true, online)
				c.logger.Info("peer status changed", "peer_online", online)

			case protocol.OpE2EEHello:
				if err := c.handleE2EEHello(env); err != nil {
					c.logger.Warn("rejected invalid e2ee_hello", "err", err)
				}

			case protocol.OpRelayData:
				c.handleRelayData(env)
			}
		case websocket.MessageBinary:
			c.handleBinaryFrame(data)
		}
	}
}

func (c *BridgeClient) handleE2EEHello(env protocol.Envelope) error {
	if env.SessionID == "" || env.Role != protocol.RoleMac {
		return errors.New("unexpected handshake initiator")
	}
	peerEKPub, err := base64.StdEncoding.DecodeString(env.Ephemeral)
	if err != nil {
		return fmt.Errorf("decode peer ek_pub: %w", err)
	}
	if err := protocol.VerifyHandshake(c.peerPub, env.SessionID, env.Role, peerEKPub, env.Signature); err != nil {
		return err
	}

	myEK, err := protocol.GenerateEphemeralKey()
	if err != nil {
		return err
	}
	kM2L, kL2M, err := protocol.DeriveSessionKeys(myEK, peerEKPub, env.SessionID)
	if err != nil {
		return err
	}
	cipher, err := protocol.NewSessionCipher(env.SessionID, protocol.RoleLinux, kM2L, kL2M)
	if err != nil {
		return err
	}

	ack := protocol.Envelope{
		Version:   protocol.ProtocolVersion,
		Op:        protocol.OpE2EEHelloAck,
		SessionID: env.SessionID,
		Role:      protocol.RoleLinux,
		Ephemeral: base64.StdEncoding.EncodeToString(myEK.PublicKey().Bytes()),
		Signature: c.identity.SignHandshake(env.SessionID, protocol.RoleLinux, myEK.PublicKey().Bytes()),
		DeviceID:  c.identity.DeviceID(),
	}

	c.mu.Lock()
	c.cipher = cipher
	sendCh := c.sendCh
	c.mu.Unlock()

	if sendCh == nil {
		return errors.New("connection closed")
	}
	select {
	case sendCh <- wireMessage{env: ack}:
		c.logger.Info("E2EE session established", "session_id", env.SessionID)
		return nil
	default:
		return errors.New("send queue full")
	}
}

func (c *BridgeClient) handleRelayData(env protocol.Envelope) {
	c.mu.Lock()
	cipher := c.cipher
	c.mu.Unlock()

	if cipher == nil {
		c.logger.Warn("received relay_data before E2EE session ready, dropping")
		return
	}
	plain, err := cipher.Open(env)
	if err != nil {
		c.logger.Warn("failed to decrypt relay_data", "err", err)
		return
	}
	payload, err := protocol.DecodePayload(plain)
	if err != nil {
		c.logger.Warn("invalid decrypted payload", "err", err)
		return
	}
	if c.onPayload != nil {
		c.onPayload(payload, nil)
	}
}

func (c *BridgeClient) handleBinaryFrame(frame []byte) {
	c.mu.Lock()
	cipher := c.cipher
	c.mu.Unlock()
	if cipher == nil {
		c.logger.Warn("received binary frame before E2EE session ready, dropping")
		return
	}
	plain, err := cipher.OpenBinary(frame)
	if err != nil {
		c.logger.Warn("failed to decrypt binary frame", "err", err)
		return
	}
	payload, body, err := protocol.DecodeInner(plain)
	if err != nil {
		c.logger.Warn("invalid binary payload", "err", err)
		return
	}
	if c.onPayload != nil {
		c.onPayload(payload, body)
	}
}

// SendPayload 把业务载荷打成二进制帧发给 Mac。body 只用于带原文的剪贴板，其它类型传 nil。
func (c *BridgeClient) SendPayload(p *protocol.Payload, body []byte) error {
	raw, err := protocol.EncodeInner(p, body)
	if err != nil {
		return err
	}

	c.mu.Lock()
	cipher := c.cipher
	sendCh := c.sendCh
	c.mu.Unlock()

	if cipher == nil || sendCh == nil {
		return errors.New("E2EE session not established")
	}
	frame, err := cipher.SealBinary(raw, "", c.identity.DeviceID())
	if err != nil {
		return err
	}
	select {
	case sendCh <- wireMessage{isBinary: true, raw: frame}:
		return nil
	default:
		return errors.New("outbound send queue full")
	}
}

func (c *BridgeClient) writeLoop(ctx context.Context, conn *websocket.Conn, sendCh <-chan wireMessage, cancel context.CancelFunc) {
	ticker := time.NewTicker(25 * time.Second)
	defer ticker.Stop()

	for {
		select {
		case <-ctx.Done():
			return
		case msg := <-sendCh:
			wctx, wcancel := context.WithTimeout(ctx, 10*time.Second)
			var err error
			if msg.isBinary {
				err = conn.Write(wctx, websocket.MessageBinary, msg.raw)
			} else {
				var raw []byte
				raw, err = json.Marshal(msg.env)
				if err == nil {
					err = conn.Write(wctx, websocket.MessageText, raw)
				}
			}
			wcancel()
			if err != nil {
				cancel()
				return
			}
		case <-ticker.C:
			pctx, pcancel := context.WithTimeout(ctx, 10*time.Second)
			err := conn.Ping(pctx)
			pcancel()
			if err != nil {
				cancel()
				return
			}
		}
	}
}

func (c *BridgeClient) setStatus(connected, peerOnline bool) {
	c.mu.Lock()
	changed := c.connected != connected || c.peerOnline != peerOnline
	c.connected = connected
	c.peerOnline = peerOnline
	c.mu.Unlock()

	if changed && c.onStatusChange != nil {
		c.onStatusChange(connected, peerOnline)
	}
}
