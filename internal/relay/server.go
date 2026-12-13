package relay

import (
	"context"
	"crypto/ed25519"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"log/slog"
	"math"
	"net/http"
	"sync"
	"time"

	"github.com/coder/websocket"
	"github.com/coder/websocket/wsjson"

	"github.com/iceunlim/macbridge/internal/protocol"
)

const (
	authTimeout      = 10 * time.Second
	writeTimeout     = 10 * time.Second
	pingInterval     = 25 * time.Second
	maxClockSkewSecs = 60
	sendQueueSize    = 64
)

// PairAllowlist 定义一对里允许接入的长期 Ed25519 公钥。mac 是一把公钥，linux 是公钥数组。
type PairAllowlist struct {
	MacPubB64 string   `json:"mac"`
	Linux     []string `json:"linux"`
}

// Config 定义 Relay 服务器的配置。
type Config struct {
	Listen string                   `json:"listen"`
	Pairs  map[string]PairAllowlist `json:"pairs"`
}

type allowedDevice struct {
	pairID   string
	role     string
	deviceID string
	pubKey   ed25519.PublicKey
}

// outbound 是写循环里的一条消息。控制帧走 JSON，业务帧走二进制且不解密。
type outbound struct {
	isBinary bool
	env      protocol.Envelope
	raw      []byte
}

type clientConn struct {
	pairID   string
	role     string
	deviceID string
	conn     *websocket.Conn
	sendCh   chan outbound
	cancel   context.CancelFunc
}

// Server 是无状态零信任 WebSocket 中继路由器，不持久化任何用户数据。
type Server struct {
	logger  *slog.Logger
	allowed map[string]map[string]allowedDevice // pair_id -> device_id -> allowedDevice

	mu    sync.RWMutex
	rooms map[string]map[string]*clientConn // pair_id -> device_id -> connection
}

// NewServer 校验并初始化白名单与路由表。
func NewServer(cfg Config, logger *slog.Logger) (*Server, error) {
	if logger == nil {
		logger = slog.Default()
	}
	allowed := make(map[string]map[string]allowedDevice, len(cfg.Pairs))
	for pairID, pair := range cfg.Pairs {
		if pairID == "" {
			return nil, errors.New("empty pair_id in config")
		}
		devs := make(map[string]allowedDevice, 1+len(pair.Linux))
		if pair.MacPubB64 != "" {
			pub, err := protocol.ParsePublicKeyBase64(pair.MacPubB64)
			if err != nil {
				return nil, fmt.Errorf("pair %q mac pubkey: %w", pairID, err)
			}
			did := protocol.DeviceIDFromPublicKey(pub)
			devs[did] = allowedDevice{pairID: pairID, role: protocol.RoleMac, deviceID: did, pubKey: pub}
		}
		for _, linuxKey := range pair.Linux {
			if linuxKey == "" {
				continue
			}
			pub, err := protocol.ParsePublicKeyBase64(linuxKey)
			if err != nil {
				return nil, fmt.Errorf("pair %q linux pubkey: %w", pairID, err)
			}
			did := protocol.DeviceIDFromPublicKey(pub)
			if prev, exists := devs[did]; exists {
				return nil, fmt.Errorf("pair %q reuses device %s for role %s", pairID, did, prev.role)
			}
			devs[did] = allowedDevice{pairID: pairID, role: protocol.RoleLinux, deviceID: did, pubKey: pub}
		}
		if len(devs) == 0 {
			return nil, fmt.Errorf("pair %q has no authorized device keys", pairID)
		}
		allowed[pairID] = devs
	}
	return &Server{
		logger:  logger,
		allowed: allowed,
		rooms:   make(map[string]map[string]*clientConn),
	}, nil
}

// Handler 返回挂载了 /ws 与 /healthz 的 HTTP 处理器。
func (s *Server) Handler() http.Handler {
	mux := http.NewServeMux()
	mux.HandleFunc("/healthz", func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		_, _ = w.Write([]byte(`{"status":"ok"}`))
	})
	mux.HandleFunc("/ws", s.handleWS)
	return mux
}

func (s *Server) handleWS(w http.ResponseWriter, r *http.Request) {
	conn, err := websocket.Accept(w, r, &websocket.AcceptOptions{
		InsecureSkipVerify: false,
	})
	if err != nil {
		s.logger.Warn("websocket accept failed", "err", err)
		return
	}
	conn.SetReadLimit(protocol.MaxWSMessageBytes)
	defer conn.CloseNow()

	ctx, cancel := context.WithCancel(r.Context())
	defer cancel()

	dev, err := s.authenticate(ctx, conn)
	if err != nil {
		s.logger.Warn("client auth rejected", "remote", r.RemoteAddr, "err", err)
		_ = conn.Close(websocket.StatusPolicyViolation, "unauthorized")
		return
	}

	client := &clientConn{
		pairID:   dev.pairID,
		role:     dev.role,
		deviceID: dev.deviceID,
		conn:     conn,
		sendCh:   make(chan outbound, sendQueueSize),
		cancel:   cancel,
	}

	peerOnline, already := s.registerClient(client)
	defer s.unregisterClient(client)

	s.logger.Info("client connected", "pair_id", client.pairID, "role", client.role, "peer_online", peerOnline)

	onlineCopy := peerOnline
	if !enqueueText(client.sendCh, protocol.Envelope{
		Version:    protocol.ProtocolVersion,
		Op:         protocol.OpAuthOK,
		Role:       client.role,
		PeerOnline: &onlineCopy,
	}) {
		return
	}
	online := true
	for _, deviceID := range already {
		if !enqueueText(client.sendCh, protocol.Envelope{
			Version:    protocol.ProtocolVersion,
			Op:         protocol.OpPeerStatus,
			DeviceID:   deviceID,
			PeerOnline: &online,
		}) {
			return
		}
	}

	// 启动写循环与心跳循环
	var wg sync.WaitGroup
	wg.Add(1)
	go func() {
		defer wg.Done()
		s.writeLoop(ctx, client)
	}()

	s.readLoop(ctx, client)
	cancel()
	wg.Wait()
	s.logger.Info("client disconnected", "pair_id", client.pairID, "role", client.role)
}

func (s *Server) authenticate(ctx context.Context, conn *websocket.Conn) (allowedDevice, error) {
	authCtx, cancel := context.WithTimeout(ctx, authTimeout)
	defer cancel()

	nonce, err := protocol.RandomNonce(32)
	if err != nil {
		return allowedDevice{}, err
	}
	challenge := protocol.Envelope{
		Version: protocol.ProtocolVersion,
		Op:      protocol.OpAuthChallenge,
		Nonce:   base64.StdEncoding.EncodeToString(nonce),
	}
	if err := wsjson.Write(authCtx, conn, challenge); err != nil {
		return allowedDevice{}, fmt.Errorf("write challenge: %w", err)
	}

	var resp protocol.Envelope
	if err := wsjson.Read(authCtx, conn, &resp); err != nil {
		return allowedDevice{}, fmt.Errorf("read auth response: %w", err)
	}
	if resp.Version != protocol.ProtocolVersion || resp.Op != protocol.OpAuthResponse {
		return allowedDevice{}, errors.New("unexpected auth message")
	}

	now := time.Now().Unix()
	if math.Abs(float64(now-resp.Timestamp)) > maxClockSkewSecs {
		return allowedDevice{}, errors.New("timestamp out of allowed skew window")
	}

	pairDevs, ok := s.allowed[resp.PairID]
	if !ok {
		return allowedDevice{}, errors.New("unknown pair_id")
	}
	dev, ok := pairDevs[resp.DeviceID]
	if !ok {
		return allowedDevice{}, errors.New("device not in pair allowlist")
	}
	if err := protocol.VerifyAuthChallenge(dev.pubKey, nonce, resp.PairID, resp.DeviceID, resp.Timestamp, resp.Signature); err != nil {
		return allowedDevice{}, err
	}
	return dev, nil
}

func (s *Server) registerClient(c *clientConn) (bool, []string) {
	s.mu.Lock()
	room, ok := s.rooms[c.pairID]
	if !ok {
		room = make(map[string]*clientConn)
		s.rooms[c.pairID] = room
	}
	old := room[c.deviceID]
	room[c.deviceID] = c
	var notify []*clientConn
	var already []string
	if c.role == protocol.RoleMac {
		for _, other := range room {
			if other.deviceID == c.deviceID || other.role != protocol.RoleLinux {
				continue
			}
			notify = append(notify, other)
			already = append(already, other.deviceID)
		}
	} else {
		for _, other := range room {
			if other.role == protocol.RoleMac {
				notify = append(notify, other)
				already = append(already, other.deviceID)
			}
		}
	}
	s.mu.Unlock()

	if old != nil && old != c {
		old.cancel()
		_ = old.conn.Close(websocket.StatusGoingAway, "replaced by new session")
	}
	online := true
	for _, peer := range notify {
		enqueueText(peer.sendCh, protocol.Envelope{
			Version:    protocol.ProtocolVersion,
			Op:         protocol.OpPeerStatus,
			DeviceID:   c.deviceID,
			PeerOnline: &online,
		})
	}
	return len(already) > 0, already
}

func (s *Server) unregisterClient(c *clientConn) {
	s.mu.Lock()
	room := s.rooms[c.pairID]
	var notify []*clientConn
	if room != nil && room[c.deviceID] == c {
		delete(room, c.deviceID)
		for _, other := range room {
			if c.role == protocol.RoleLinux && other.role == protocol.RoleMac {
				notify = append(notify, other)
			}
			if c.role == protocol.RoleMac && other.role == protocol.RoleLinux {
				notify = append(notify, other)
			}
		}
		if len(room) == 0 {
			delete(s.rooms, c.pairID)
		}
	}
	s.mu.Unlock()

	offline := false
	for _, peer := range notify {
		enqueueText(peer.sendCh, protocol.Envelope{
			Version:    protocol.ProtocolVersion,
			Op:         protocol.OpPeerStatus,
			DeviceID:   c.deviceID,
			PeerOnline: &offline,
		})
	}
}

func (s *Server) readLoop(ctx context.Context, c *clientConn) {
	for {
		kind, data, err := c.conn.Read(ctx)
		if err != nil {
			return
		}
		switch kind {
		case websocket.MessageText:
			var env protocol.Envelope
			if err := json.Unmarshal(data, &env); err != nil {
				continue
			}
			if env.Version != protocol.ProtocolVersion {
				continue
			}
			switch env.Op {
			case protocol.OpE2EEHello, protocol.OpE2EEHelloAck, protocol.OpRelayData:
				s.forwardToPeer(c, env)
			default:
				// 忽略未识别帧，不暴露内部状态
			}
		case websocket.MessageBinary:
			s.forwardBinary(c, data)
		}
	}
}

func (s *Server) forwardToPeer(sender *clientConn, env protocol.Envelope) {
	// Linux 发往 Mac 时写上真实 device_id，避免空头或伪造头选错会话。
	if sender.role == protocol.RoleLinux {
		env.DeviceID = sender.deviceID
	}
	s.mu.RLock()
	targets := s.targetsLocked(sender, env.To)
	s.mu.RUnlock()
	for _, peer := range targets {
		if !enqueueText(peer.sendCh, env) {
			s.logger.Warn("peer send queue full, dropping frame", "pair_id", sender.pairID, "target", peer.deviceID)
		}
	}
}

func (s *Server) forwardBinary(sender *clientConn, frame []byte) {
	header, ciphertext, err := protocol.DecodeBinaryFrame(frame)
	if err != nil {
		return
	}
	// 只改路由头。密文保持原样，避免中继碰到会话密钥。
	if sender.role == protocol.RoleLinux {
		header.DeviceID = sender.deviceID
	}
	repacked, err := protocol.EncodeBinaryFrame(header, ciphertext)
	if err != nil {
		return
	}
	s.mu.RLock()
	targets := s.targetsLocked(sender, header.To)
	s.mu.RUnlock()
	msg := outbound{isBinary: true, raw: repacked}
	for _, peer := range targets {
		if !enqueue(peer.sendCh, msg) {
			s.logger.Warn("peer send queue full, dropping binary frame", "pair_id", sender.pairID, "target", peer.deviceID)
		}
	}
}

func (s *Server) targetsLocked(sender *clientConn, to string) []*clientConn {
	room := s.rooms[sender.pairID]
	if room == nil {
		return nil
	}
	if sender.role == protocol.RoleLinux {
		for _, peer := range room {
			if peer.role == protocol.RoleMac {
				return []*clientConn{peer}
			}
		}
		return nil
	}
	if to != "" {
		peer := room[to]
		if peer == nil || peer.role != protocol.RoleLinux {
			return nil
		}
		return []*clientConn{peer}
	}
	var targets []*clientConn
	for _, peer := range room {
		if peer.role == protocol.RoleLinux {
			targets = append(targets, peer)
		}
	}
	return targets
}

func (s *Server) writeLoop(ctx context.Context, c *clientConn) {
	ticker := time.NewTicker(pingInterval)
	defer ticker.Stop()

	for {
		select {
		case <-ctx.Done():
			return
		case msg := <-c.sendCh:
			wctx, cancel := context.WithTimeout(ctx, writeTimeout)
			var err error
			if msg.isBinary {
				err = c.conn.Write(wctx, websocket.MessageBinary, msg.raw)
			} else {
				var raw []byte
				raw, err = json.Marshal(msg.env)
				if err == nil {
					err = c.conn.Write(wctx, websocket.MessageText, raw)
				}
			}
			cancel()
			if err != nil {
				c.cancel()
				return
			}
		case <-ticker.C:
			pctx, cancel := context.WithTimeout(ctx, writeTimeout)
			err := c.conn.Ping(pctx)
			cancel()
			if err != nil {
				c.cancel()
				return
			}
		}
	}
}

func enqueueText(ch chan outbound, env protocol.Envelope) bool {
	return enqueue(ch, outbound{env: env})
}

func enqueue(ch chan outbound, msg outbound) bool {
	select {
	case ch <- msg:
		return true
	default:
		return false
	}
}
