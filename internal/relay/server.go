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

// PairAllowlist 定义一对合法互信设备的长期 Ed25519 公钥。
type PairAllowlist struct {
	MacPubB64   string `json:"mac"`
	LinuxPubB64 string `json:"linux"`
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

type clientConn struct {
	pairID   string
	role     string
	deviceID string
	conn     *websocket.Conn
	sendCh   chan protocol.Envelope
	cancel   context.CancelFunc
}

// Server 是无状态零信任 WebSocket 中继路由器，不持久化任何用户数据。
type Server struct {
	logger  *slog.Logger
	allowed map[string]map[string]allowedDevice // pair_id -> device_id -> allowedDevice

	mu    sync.RWMutex
	rooms map[string]map[string]*clientConn // pair_id -> role -> active clientConn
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
		devs := make(map[string]allowedDevice, 2)
		if pair.MacPubB64 != "" {
			pub, err := protocol.ParsePublicKeyBase64(pair.MacPubB64)
			if err != nil {
				return nil, fmt.Errorf("pair %q mac pubkey: %w", pairID, err)
			}
			did := protocol.DeviceIDFromPublicKey(pub)
			devs[did] = allowedDevice{pairID: pairID, role: protocol.RoleMac, deviceID: did, pubKey: pub}
		}
		if pair.LinuxPubB64 != "" {
			pub, err := protocol.ParsePublicKeyBase64(pair.LinuxPubB64)
			if err != nil {
				return nil, fmt.Errorf("pair %q linux pubkey: %w", pairID, err)
			}
			did := protocol.DeviceIDFromPublicKey(pub)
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
	conn.SetReadLimit(protocol.MaxEnvelopeBytes)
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
		sendCh:   make(chan protocol.Envelope, sendQueueSize),
		cancel:   cancel,
	}

	peerOnline := s.registerClient(client)
	defer s.unregisterClient(client)

	s.logger.Info("client connected", "pair_id", client.pairID, "role", client.role, "peer_online", peerOnline)

	// 通知当前客户端鉴权通过与对端在线状态
	onlineCopy := peerOnline
	if !enqueue(client.sendCh, protocol.Envelope{
		Version:    protocol.ProtocolVersion,
		Op:         protocol.OpAuthOK,
		Role:       client.role,
		PeerOnline: &onlineCopy,
	}) {
		return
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

func peerRoleOf(role string) string {
	if role == protocol.RoleMac {
		return protocol.RoleLinux
	}
	return protocol.RoleMac
}

func (s *Server) registerClient(c *clientConn) bool {
	s.mu.Lock()
	room, ok := s.rooms[c.pairID]
	if !ok {
		room = make(map[string]*clientConn, 2)
		s.rooms[c.pairID] = room
	}
	old := room[c.role]
	room[c.role] = c
	peer := room[peerRoleOf(c.role)]
	peerOnline := peer != nil
	s.mu.Unlock()

	if old != nil {
		old.cancel()
		_ = old.conn.Close(websocket.StatusGoingAway, "replaced by new session")
	}
	if peer != nil {
		online := true
		enqueue(peer.sendCh, protocol.Envelope{
			Version:    protocol.ProtocolVersion,
			Op:         protocol.OpPeerStatus,
			PeerOnline: &online,
		})
	}
	return peerOnline
}

func (s *Server) unregisterClient(c *clientConn) {
	s.mu.Lock()
	room := s.rooms[c.pairID]
	var peer *clientConn
	if room != nil && room[c.role] == c {
		delete(room, c.role)
		peer = room[peerRoleOf(c.role)]
		if len(room) == 0 {
			delete(s.rooms, c.pairID)
		}
	}
	s.mu.Unlock()

	if peer != nil {
		online := false
		enqueue(peer.sendCh, protocol.Envelope{
			Version:    protocol.ProtocolVersion,
			Op:         protocol.OpPeerStatus,
			PeerOnline: &online,
		})
	}
}

func (s *Server) readLoop(ctx context.Context, c *clientConn) {
	for {
		var env protocol.Envelope
		if err := wsjson.Read(ctx, c.conn, &env); err != nil {
			return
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
	}
}

func (s *Server) forwardToPeer(sender *clientConn, env protocol.Envelope) {
	s.mu.RLock()
	room := s.rooms[sender.pairID]
	var peer *clientConn
	if room != nil {
		peer = room[peerRoleOf(sender.role)]
	}
	s.mu.RUnlock()

	if peer == nil {
		return
	}
	if !enqueue(peer.sendCh, env) {
		s.logger.Warn("peer send queue full, dropping frame", "pair_id", sender.pairID, "target_role", peer.role)
	}
}

func (s *Server) writeLoop(ctx context.Context, c *clientConn) {
	ticker := time.NewTicker(pingInterval)
	defer ticker.Stop()

	for {
		select {
		case <-ctx.Done():
			return
		case env := <-c.sendCh:
			wctx, cancel := context.WithTimeout(ctx, writeTimeout)
			raw, err := json.Marshal(env)
			if err == nil {
				err = c.conn.Write(wctx, websocket.MessageText, raw)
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

func enqueue(ch chan protocol.Envelope, env protocol.Envelope) bool {
	select {
	case ch <- env:
		return true
	default:
		return false
	}
}
