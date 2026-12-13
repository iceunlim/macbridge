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
	"sort"
	"strconv"
	"strings"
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
	activeDevice  string
	probeCancel   context.CancelFunc
	sessionCancel context.CancelFunc
	bySource      map[string][]LANDial
	probing       bool
}

// LANTarget 是一个可探测的 Mac 局域网地址。
type LANTarget struct {
	Host string
	Port uint16
}

// LANDial 是带对端身份的探测目标。不同 Mac 使用各自的公钥和配对号。
type LANDial struct {
	Host     string
	Port     uint16
	PairID   string
	PeerPub  ed25519.PublicKey
	DeviceID string
}

// ParseLANPeerAddr 解析手动填写的 host:port。空字符串不是错误，只是没有地址。
func ParseLANPeerAddr(raw string) (LANTarget, bool) {
	raw = strings.TrimSpace(raw)
	if raw == "" {
		return LANTarget{}, false
	}
	host, portText, err := net.SplitHostPort(raw)
	if err != nil || host == "" {
		return LANTarget{}, false
	}
	port, err := strconv.Atoi(portText)
	if err != nil || port <= 0 || port > 65535 {
		return LANTarget{}, false
	}
	return LANTarget{Host: host, Port: uint16(port)}, true
}

// TargetsFromEndpoints 把中继下发的地址表转成可探测目标。
func TargetsFromEndpoints(ep protocol.LANEndpoints) []LANTarget {
	if ep.Port == 0 {
		return nil
	}
	var targets []LANTarget
	for _, host := range ep.IPs {
		host = strings.TrimSpace(host)
		if host == "" {
			continue
		}
		targets = append(targets, LANTarget{Host: host, Port: ep.Port})
	}
	return normalizeTargets(targets)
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
	var pub ed25519.PublicKey
	if len(peerPub) == ed25519.PublicKeySize {
		pub = append(ed25519.PublicKey(nil), peerPub...)
	}
	return &LANClient{
		pairID:    pairID,
		identity:  identity,
		peerPub:   pub,
		logger:    logger,
		onPayload: onPayload,
		onRoute:   onRoute,
		pingEvery: 15 * time.Second,
		readIdle:  45 * time.Second,
	}
}

// SetPeer 更新中继和未标注来源的默认 Mac。已经建立的局域网会话保持不动。
func (c *LANClient) SetPeer(pairID string, peerPub ed25519.PublicKey) {
	c.mu.Lock()
	defer c.mu.Unlock()
	if pairID != "" {
		c.pairID = pairID
	}
	if len(peerPub) == ed25519.PublicKeySize {
		c.peerPub = append(ed25519.PublicKey(nil), peerPub...)
	}
}

// ActiveDeviceID 返回当前局域网会话对应的 Mac 设备号。还没连上时为空。
func (c *LANClient) ActiveDeviceID() string {
	c.mu.Lock()
	defer c.mu.Unlock()
	if !c.ready {
		return ""
	}
	return c.activeDevice
}

// DropIfDevice 只拆掉指定 Mac 的会话。其他探测目标留着，断线后的重试会跳过已经删掉的来源。
func (c *LANClient) DropIfDevice(deviceID string) {
	if deviceID == "" {
		return
	}
	c.mu.Lock()
	active := c.ready && c.activeDevice == deviceID
	c.mu.Unlock()
	if active {
		c.failActive()
	}
}

// Ready 报告当前是否已有可用的局域网会话。
func (c *LANClient) Ready() bool {
	c.mu.Lock()
	defer c.mu.Unlock()
	return c.ready
}

// ReplaceTargets 用当前默认 Mac 的公钥更新一个来源的地址。
func (c *LANClient) ReplaceTargets(source string, targets []LANTarget, forceProbe bool) {
	c.mu.Lock()
	pairID := c.pairID
	peer := append(ed25519.PublicKey(nil), c.peerPub...)
	c.mu.Unlock()
	deviceID := ""
	if len(peer) == ed25519.PublicKeySize {
		deviceID = protocol.DeviceIDFromPublicKey(peer)
	}
	dials := make([]LANDial, 0, len(targets))
	for _, target := range targets {
		dials = append(dials, LANDial{
			Host:     target.Host,
			Port:     target.Port,
			PairID:   pairID,
			PeerPub:  append(ed25519.PublicKey(nil), peer...),
			DeviceID: deviceID,
		})
	}
	c.ReplaceDials(source, dials, forceProbe)
}

// ReplaceDials 更新一个来源的探测目标。每个目标自带要连接的 Mac 公钥和配对号。
// 已经连上时只记住新地址，不断开当前会话。
func (c *LANClient) ReplaceDials(source string, dials []LANDial, forceProbe bool) {
	norm := normalizeDials(dials)
	c.mu.Lock()
	if c.bySource == nil {
		c.bySource = map[string][]LANDial{}
	}
	unchanged := sameDialList(c.bySource[source], norm)
	c.bySource[source] = norm
	if c.ready || (unchanged && (c.probing || !forceProbe)) {
		c.mu.Unlock()
		return
	}
	merged := mergeDials(c.bySource)
	c.startProbeLocked(merged)
}

// Reprobe 在还没连上时，用已经记下的地址再探一次。
func (c *LANClient) Reprobe() {
	c.mu.Lock()
	if c.ready || c.probing {
		c.mu.Unlock()
		return
	}
	merged := mergeDials(c.bySource)
	c.startProbeLocked(merged)
}

func (c *LANClient) startProbeLocked(merged []LANDial) {
	c.generation++
	gen := c.generation
	if c.probeCancel != nil {
		c.probeCancel()
	}
	if len(merged) == 0 {
		c.probeCancel = nil
		c.probing = false
		c.mu.Unlock()
		return
	}
	ctx, cancel := context.WithCancel(context.Background())
	c.probeCancel = cancel
	c.probing = true
	c.mu.Unlock()
	go func() {
		c.probeDials(ctx, gen, merged, nil)
		c.mu.Lock()
		if c.generation == gen {
			c.probing = false
			c.probeCancel = nil
		}
		c.mu.Unlock()
	}()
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
	c.activeDevice = ""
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
	conn     net.Conn
	cipher   *protocol.SessionCipher
	ack      []byte
	host     string
	port     uint16
	deviceID string
}

func (c *LANClient) probe(ctx context.Context, gen int, ep protocol.LANEndpoints) {
	c.mu.Lock()
	pairID := c.pairID
	peer := append(ed25519.PublicKey(nil), c.peerPub...)
	c.mu.Unlock()
	deviceID := ""
	if len(peer) == ed25519.PublicKeySize {
		deviceID = protocol.DeviceIDFromPublicKey(peer)
	}
	dials := make([]LANDial, 0, len(ep.IPs))
	for _, ip := range ep.IPs {
		dials = append(dials, LANDial{
			Host:     ip,
			Port:     ep.Port,
			PairID:   pairID,
			PeerPub:  append(ed25519.PublicKey(nil), peer...),
			DeviceID: deviceID,
		})
	}
	c.probeDials(ctx, gen, dials, &ep)
}

func (c *LANClient) probeDials(ctx context.Context, gen int, dials []LANDial, fixed *protocol.LANEndpoints) {
	got := make(chan *pendingHandshake, 1)
	var wg sync.WaitGroup
	for _, dial := range dials {
		wg.Add(1)
		go func(dial LANDial) {
			defer wg.Done()
			if ctx.Err() != nil || dial.Host == "" || dial.Port == 0 || dial.PairID == "" || len(dial.PeerPub) != ed25519.PublicKeySize {
				return
			}
			dialer := net.Dialer{Timeout: 1500 * time.Millisecond}
			conn, err := dialer.DialContext(ctx, "tcp", net.JoinHostPort(dial.Host, strconv.Itoa(int(dial.Port))))
			if err != nil {
				return
			}
			hs, err := c.prepare(conn, dial.PairID, dial.PeerPub)
			if err != nil {
				_ = conn.Close()
				return
			}
			hs.host = dial.Host
			hs.port = dial.Port
			hs.deviceID = dial.DeviceID
			if hs.deviceID == "" {
				hs.deviceID = protocol.DeviceIDFromPublicKey(dial.PeerPub)
			}
			select {
			case got <- hs:
			default:
				_ = conn.Close()
			}
		}(dial)
	}
	done := make(chan struct{})
	go func() {
		wg.Wait()
		close(done)
	}()
	take := func(hs *pendingHandshake) {
		ep := protocol.LANEndpoints{Port: hs.port, IPs: []string{hs.host}}
		if fixed != nil {
			ep = *fixed
		}
		c.commit(ctx, gen, ep, hs)
	}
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
			take(hs)
		default:
		}
		return
	case hs := <-got:
		take(hs)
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
	c.activeDevice = hs.deviceID
	c.sessionCancel = cancel
	c.mu.Unlock()
	if oldCancel != nil {
		oldCancel()
	}
	if old != nil && old != hs.conn {
		_ = old.Close()
	}
	c.logger.Info("lan session ready", "port", ep.Port, "device_id", hs.deviceID)
	if c.onRoute != nil {
		c.onRoute("lan")
	}
	go c.readLoop(hs.conn, hs.cipher)
	go c.pingLoop(sessionCtx, hs.conn)
}

func (c *LANClient) prepare(conn net.Conn, pairID string, peerPub ed25519.PublicKey) (*pendingHandshake, error) {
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
		PairID:    pairID,
		DeviceID:  c.identity.DeviceID(),
		Timestamp: ts,
		Signature: c.identity.SignAuthChallenge(nonce, pairID, ts),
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
	if err := protocol.VerifyHandshake(peerPub, hello.SessionID, hello.Role, peerEK, hello.Signature); err != nil {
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
	c.activeDevice = ""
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
	c.activeDevice = ""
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

func normalizeTargets(in []LANTarget) []LANTarget {
	seen := map[LANTarget]struct{}{}
	var out []LANTarget
	for _, target := range in {
		if target.Host == "" || target.Port == 0 {
			continue
		}
		if _, ok := seen[target]; ok {
			continue
		}
		seen[target] = struct{}{}
		out = append(out, target)
	}
	sort.Slice(out, func(i, j int) bool {
		if out[i].Host == out[j].Host {
			return out[i].Port < out[j].Port
		}
		return out[i].Host < out[j].Host
	})
	return out
}

func sameTargetList(a, b []LANTarget) bool {
	if len(a) != len(b) {
		return false
	}
	for i := range a {
		if a[i] != b[i] {
			return false
		}
	}
	return true
}

func normalizeDials(in []LANDial) []LANDial {
	seen := map[string]struct{}{}
	var out []LANDial
	for _, dial := range in {
		if dial.Host == "" || dial.Port == 0 {
			continue
		}
		key := dial.DeviceID + "\n" + dial.Host + "\n" + strconv.Itoa(int(dial.Port))
		if _, ok := seen[key]; ok {
			continue
		}
		seen[key] = struct{}{}
		out = append(out, dial)
	}
	sort.Slice(out, func(i, j int) bool {
		if out[i].Host == out[j].Host {
			if out[i].Port == out[j].Port {
				return out[i].DeviceID < out[j].DeviceID
			}
			return out[i].Port < out[j].Port
		}
		return out[i].Host < out[j].Host
	})
	return out
}

func sameDialList(a, b []LANDial) bool {
	if len(a) != len(b) {
		return false
	}
	for i := range a {
		if a[i].Host != b[i].Host || a[i].Port != b[i].Port || a[i].PairID != b[i].PairID || a[i].DeviceID != b[i].DeviceID {
			return false
		}
		if !ed25519.PublicKey(a[i].PeerPub).Equal(b[i].PeerPub) {
			return false
		}
	}
	return true
}

func mergeDials(sources map[string][]LANDial) []LANDial {
	var all []LANDial
	for _, dials := range sources {
		all = append(all, dials...)
	}
	return normalizeDials(all)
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
