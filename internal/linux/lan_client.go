package linux

import (
	"context"
	"crypto/ed25519"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"log/slog"
	"net"
	"strconv"
	"sync"
	"time"

	"github.com/iceunlim/macbridge/internal/protocol"
)

// LANClient 在收到 Mac 的局域网地址后并发探测，采用第一条完成身份和会话握手的连接。
// 数据面优先走这条连接；断开后立刻回到中继。
type LANClient struct {
	pairID    string
	identity  *protocol.IdentityKeyPair
	peerPub   ed25519.PublicKey
	logger    *slog.Logger
	onPayload func(*protocol.Payload, []byte)
	onRoute   func(route string)

	pingEvery time.Duration
	readIdle  time.Duration

	mu            sync.Mutex
	writeMu       sync.Mutex
	conn          net.Conn
	cipher        *protocol.SessionCipher
	ready         bool
	generation    int
	endpoints     protocol.LANEndpoints
	probeCancel   context.CancelFunc
	sessionCancel context.CancelFunc
}

func NewLANClient(
	pairID string,
	identity *protocol.IdentityKeyPair,
	peerPub ed25519.PublicKey,
	logger *slog.Logger,
	onPayload func(*protocol.Payload, []byte),
	onRoute func(route string),
) *LANClient {
	if logger == nil {
		logger = slog.Default()
	}
	return &LANClient{
		pairID:    pairID,
		identity:  identity,
		peerPub:   peerPub,
		logger:    logger,
		onPayload: onPayload,
		onRoute:   onRoute,
		pingEvery: 15 * time.Second,
		readIdle:  45 * time.Second,
	}
}

// Ready 报告当前是否已有可用的局域网会话。
func (c *LANClient) Ready() bool {
	c.mu.Lock()
	defer c.mu.Unlock()
	return c.ready
}

// SetRoute 在直连打开且端点有效时开始探测。关闭或空地址会拆掉现有会话。
func (c *LANClient) SetRoute(enabled bool, ep protocol.LANEndpoints) {
	if !enabled || ep.Port == 0 || len(ep.IPs) == 0 {
		c.failActive()
		return
	}
	c.mu.Lock()
	if c.ready && sameEndpoints(c.endpoints, ep) {
		c.mu.Unlock()
		return
	}
	c.generation++
	gen := c.generation
	if c.probeCancel != nil {
		c.probeCancel()
	}
	ctx, cancel := context.WithCancel(context.Background())
	c.probeCancel = cancel
	c.mu.Unlock()
	go c.probe(ctx, gen, ep)
}

// SendPayload 把业务载荷加密后写入局域网连接。会话还没建立时返回错误，调用方再走中继。
func (c *LANClient) SendPayload(p *protocol.Payload, body []byte) error {
	raw, err := protocol.EncodeInner(p, body)
	if err != nil {
		return err
	}
	c.mu.Lock()
	conn := c.conn
	cipher := c.cipher
	ready := c.ready
	c.mu.Unlock()
	if !ready || conn == nil || cipher == nil {
		return errors.New("lan not ready")
	}
	frame, err := cipher.SealBinary(raw, "", c.identity.DeviceID())
	if err != nil {
		return err
	}
	return c.writeFrame(conn, frame)
}

// Close 停止探测并关闭连接。进程退出时调用，不再切换路由。
func (c *LANClient) Close() {
	c.mu.Lock()
	if c.probeCancel != nil {
		c.probeCancel()
		c.probeCancel = nil
	}
	cancel := c.sessionCancel
	c.sessionCancel = nil
	conn := c.conn
	c.conn = nil
	c.cipher = nil
	c.ready = false
	c.generation++
	c.mu.Unlock()
	if cancel != nil {
		cancel()
	}
	if conn != nil {
		_ = conn.Close()
	}
}

type pendingHandshake struct {
	conn   net.Conn
	cipher *protocol.SessionCipher
	ack    []byte
}

func (c *LANClient) probe(ctx context.Context, gen int, ep protocol.LANEndpoints) {
	got := make(chan *pendingHandshake, 1)
	var wg sync.WaitGroup
	for _, ip := range ep.IPs {
		wg.Add(1)
		go func(ip string) {
			defer wg.Done()
			if ctx.Err() != nil {
				return
			}
			dialer := net.Dialer{Timeout: 1500 * time.Millisecond}
			conn, err := dialer.DialContext(ctx, "tcp", net.JoinHostPort(ip, strconv.Itoa(int(ep.Port))))
			if err != nil {
				return
			}
			hs, err := c.prepare(conn)
			if err != nil {
				_ = conn.Close()
				return
			}
			select {
			case got <- hs:
			default:
				_ = conn.Close()
			}
		}(ip)
	}
	done := make(chan struct{})
	go func() {
		wg.Wait()
		close(done)
	}()

	select {
	case <-ctx.Done():
		go func() {
			<-done
			c.drainLost(got)
		}()
		return
	case <-done:
		select {
		case hs := <-got:
			c.commit(ctx, gen, ep, hs)
		default:
		}
		return
	case hs := <-got:
		c.commit(ctx, gen, ep, hs)
		go func() {
			<-done
			c.drainLost(got)
		}()
	}
}

func (c *LANClient) drainLost(got <-chan *pendingHandshake) {
	for {
		select {
		case hs := <-got:
			if hs != nil && hs.conn != nil {
				_ = hs.conn.Close()
			}
		default:
			return
		}
	}
}

func (c *LANClient) commit(ctx context.Context, gen int, ep protocol.LANEndpoints, hs *pendingHandshake) {
	if ctx.Err() != nil {
		_ = hs.conn.Close()
		return
	}
	c.mu.Lock()
	current := gen == c.generation
	c.mu.Unlock()
	if !current {
		_ = hs.conn.Close()
		return
	}
	if err := c.writeFrame(hs.conn, hs.ack); err != nil {
		_ = hs.conn.Close()
		return
	}
	c.adopt(gen, hs, ep)
}

func (c *LANClient) adopt(gen int, hs *pendingHandshake, ep protocol.LANEndpoints) {
	sessionCtx, cancel := context.WithCancel(context.Background())
	c.mu.Lock()
	if gen != c.generation {
		c.mu.Unlock()
		cancel()
		_ = hs.conn.Close()
		return
	}
	old := c.conn
	oldCancel := c.sessionCancel
	c.conn = hs.conn
	c.cipher = hs.cipher
	c.ready = true
	c.endpoints = ep
	c.sessionCancel = cancel
	c.mu.Unlock()
	if oldCancel != nil {
		oldCancel()
	}
	if old != nil && old != hs.conn {
		_ = old.Close()
	}
	c.logger.Info("lan session ready", "port", ep.Port)
	if c.onRoute != nil {
		c.onRoute("lan")
	}
	go c.readLoop(hs.conn, hs.cipher)
	go c.pingLoop(sessionCtx, hs.conn)
}

func (c *LANClient) prepare(conn net.Conn) (*pendingHandshake, error) {
	_ = conn.SetDeadline(time.Now().Add(5 * time.Second))
	defer conn.SetDeadline(time.Time{})

	frame, err := protocol.ReadLANFrame(conn)
	if err != nil {
		return nil, err
	}
	var challenge protocol.Envelope
	if err := json.Unmarshal(frame, &challenge); err != nil || challenge.Op != protocol.OpAuthChallenge {
		return nil, errors.New("expected auth_challenge")
	}
	nonce, err := base64.StdEncoding.DecodeString(challenge.Nonce)
	if err != nil || len(nonce) != 32 {
		return nil, errors.New("auth challenge nonce")
	}
	ts := time.Now().Unix()
	resp := protocol.Envelope{
		Version:   protocol.ProtocolVersion,
		Op:        protocol.OpAuthResponse,
		PairID:    c.pairID,
		DeviceID:  c.identity.DeviceID(),
		Timestamp: ts,
		Signature: c.identity.SignAuthChallenge(nonce, c.pairID, ts),
	}
	raw, err := json.Marshal(resp)
	if err != nil {
		return nil, err
	}
	if err := c.writeFrame(conn, raw); err != nil {
		return nil, err
	}

	var hello protocol.Envelope
	sawOK := false
	for i := 0; i < 2 && (hello.Op == "" || !sawOK); i++ {
		frame, err = protocol.ReadLANFrame(conn)
		if err != nil {
			return nil, err
		}
		var env protocol.Envelope
		if err := json.Unmarshal(frame, &env); err != nil {
			return nil, err
		}
		switch env.Op {
		case protocol.OpAuthOK:
			sawOK = true
		case protocol.OpE2EEHello:
			hello = env
		case protocol.OpError:
			return nil, errors.New("auth rejected")
		default:
			return nil, fmt.Errorf("unexpected lan op %q", env.Op)
		}
	}
	if !sawOK || hello.Op != protocol.OpE2EEHello || hello.Role != protocol.RoleMac || hello.SessionID == "" {
		return nil, errors.New("incomplete lan handshake")
	}
	peerEK, err := base64.StdEncoding.DecodeString(hello.Ephemeral)
	if err != nil {
		return nil, err
	}
	if err := protocol.VerifyHandshake(c.peerPub, hello.SessionID, hello.Role, peerEK, hello.Signature); err != nil {
		return nil, err
	}
	myEK, err := protocol.GenerateEphemeralKey()
	if err != nil {
		return nil, err
	}
	kM2L, kL2M, err := protocol.DeriveSessionKeys(myEK, peerEK, hello.SessionID)
	if err != nil {
		return nil, err
	}
	cipher, err := protocol.NewSessionCipher(hello.SessionID, protocol.RoleLinux, kM2L, kL2M)
	if err != nil {
		return nil, err
	}
	ack := protocol.Envelope{
		Version:   protocol.ProtocolVersion,
		Op:        protocol.OpE2EEHelloAck,
		SessionID: hello.SessionID,
		Role:      protocol.RoleLinux,
		Ephemeral: base64.StdEncoding.EncodeToString(myEK.PublicKey().Bytes()),
		Signature: c.identity.SignHandshake(hello.SessionID, protocol.RoleLinux, myEK.PublicKey().Bytes()),
		DeviceID:  c.identity.DeviceID(),
	}
	ackRaw, err := json.Marshal(ack)
	if err != nil {
		return nil, err
	}
	return &pendingHandshake{conn: conn, cipher: cipher, ack: ackRaw}, nil
}

func (c *LANClient) readLoop(conn net.Conn, cipher *protocol.SessionCipher) {
	defer c.dropIfConn(conn)
	for {
		idle := c.readIdle
		if idle <= 0 {
			idle = 45 * time.Second
		}
		_ = conn.SetReadDeadline(time.Now().Add(idle))
		payload, err := protocol.ReadLANFrame(conn)
		if err != nil {
			return
		}
		if protocol.LANFrameIsJSON(payload) {
			continue
		}
		if !protocol.LANFrameIsBinary(payload) {
			return
		}
		plain, err := cipher.OpenBinary(payload)
		if err != nil {
			c.logger.Warn("lan decrypt failed", "err", err)
			return
		}
		msg, body, err := protocol.DecodeInner(plain)
		if err != nil {
			c.logger.Warn("lan payload invalid", "err", err)
			continue
		}
		if c.onPayload != nil {
			c.onPayload(msg, body)
		}
	}
}

func (c *LANClient) pingLoop(ctx context.Context, conn net.Conn) {
	every := c.pingEvery
	if every <= 0 {
		every = 15 * time.Second
	}
	ticker := time.NewTicker(every)
	defer ticker.Stop()
	for {
		select {
		case <-ctx.Done():
			return
		case <-ticker.C:
			raw, err := json.Marshal(protocol.Envelope{Version: protocol.ProtocolVersion, Op: protocol.OpLANPing})
			if err != nil {
				return
			}
			if err := c.writeFrame(conn, raw); err != nil {
				c.dropIfConn(conn)
				return
			}
		}
	}
}

func (c *LANClient) writeFrame(conn net.Conn, payload []byte) error {
	c.writeMu.Lock()
	defer c.writeMu.Unlock()
	_ = conn.SetWriteDeadline(time.Now().Add(10 * time.Second))
	return protocol.WriteLANFrame(conn, payload)
}

func (c *LANClient) dropIfConn(conn net.Conn) {
	c.mu.Lock()
	if c.conn != conn {
		c.mu.Unlock()
		return
	}
	cancel := c.sessionCancel
	c.sessionCancel = nil
	c.conn = nil
	c.cipher = nil
	was := c.ready
	c.ready = false
	c.mu.Unlock()
	if cancel != nil {
		cancel()
	}
	_ = conn.Close()
	if was {
		c.logger.Info("lan session dropped")
		if c.onRoute != nil {
			c.onRoute("relay")
		}
	}
}

func (c *LANClient) failActive() {
	c.mu.Lock()
	if c.probeCancel != nil {
		c.probeCancel()
		c.probeCancel = nil
	}
	c.generation++
	conn := c.conn
	cancel := c.sessionCancel
	c.sessionCancel = nil
	c.conn = nil
	c.cipher = nil
	was := c.ready
	c.ready = false
	c.endpoints = protocol.LANEndpoints{}
	c.mu.Unlock()
	if cancel != nil {
		cancel()
	}
	if conn != nil {
		_ = conn.Close()
	}
	if was && c.onRoute != nil {
		c.onRoute("relay")
	}
}

func sameEndpoints(a, b protocol.LANEndpoints) bool {
	if a.Port != b.Port || len(a.IPs) != len(b.IPs) {
		return false
	}
	for i := range a.IPs {
		if a.IPs[i] != b.IPs[i] {
			return false
		}
	}
	return true
}
