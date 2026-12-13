package linux

import (
	"context"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"net"
	"strconv"
	"strings"
	"time"
	"unicode/utf8"

	"github.com/iceunlim/macbridge/internal/protocol"
)

// ErrPairRejected 表示 Mac 用户拒绝了这次配对，或在确认窗口超时前没有允许。
var ErrPairRejected = errors.New("rejected")

// PairOverLAN 连上 Mac 的局域网端口，完成 6 位安全码确认，返回可写入白名单的 Mac。
// onCode 在 Mac 签名校验通过后立刻调用，设置页用它显示核对码。随后最多再等 65 秒。
func PairOverLAN(ctx context.Context, host string, port int, identity *protocol.IdentityKeyPair, localName string, onCode func(code, macName string)) (TrustedPeer, error) {
	if identity == nil {
		return TrustedPeer{}, errors.New("missing identity")
	}
	host = strings.Trim(strings.TrimSpace(host), "[]")
	if host == "" || port <= 0 || port > 65535 {
		return TrustedPeer{}, errors.New("invalid lan address")
	}
	dialer := net.Dialer{Timeout: 5 * time.Second}
	conn, err := dialer.DialContext(ctx, "tcp", net.JoinHostPort(host, strconv.Itoa(port)))
	if err != nil {
		return TrustedPeer{}, fmt.Errorf("dial mac: %w", err)
	}
	defer conn.Close()
	done := make(chan struct{})
	defer close(done)
	go func() {
		select {
		case <-ctx.Done():
			_ = conn.Close()
		case <-done:
		}
	}()

	challenge, err := readLANEnvelope(conn, time.Now().Add(5*time.Second))
	if err != nil {
		return TrustedPeer{}, err
	}
	if challenge.Op != protocol.OpAuthChallenge {
		return TrustedPeer{}, errors.New("expected auth_challenge")
	}
	nonce, err := base64.StdEncoding.DecodeString(challenge.Nonce)
	if err != nil || len(nonce) != 32 {
		return TrustedPeer{}, errors.New("auth challenge nonce")
	}
	ts := time.Now().Unix()
	req := protocol.Envelope{
		Version:   protocol.ProtocolVersion,
		Op:        protocol.OpPairRequest,
		PairID:    "default",
		DeviceID:  identity.DeviceID(),
		Timestamp: ts,
		Signature: identity.SignPairRequest(nonce),
		PeerPub:   identity.PublicBase64(),
		PeerName:  clipUTF8(localName, 48),
	}
	if err := writeLANEnvelope(conn, req); err != nil {
		return TrustedPeer{}, err
	}

	pending, err := readLANEnvelope(conn, time.Now().Add(10*time.Second))
	if err != nil {
		return TrustedPeer{}, err
	}
	if pending.Op != protocol.OpPairPending {
		return TrustedPeer{}, fmt.Errorf("expected pair_pending, got %q", pending.Op)
	}
	macPub, err := protocol.ParsePublicKeyBase64(pending.PeerPub)
	if err != nil {
		return TrustedPeer{}, err
	}
	if pending.DeviceID == "" || pending.DeviceID != protocol.DeviceIDFromPublicKey(macPub) {
		return TrustedPeer{}, errors.New("mac device id mismatch")
	}
	if err := protocol.VerifyPairPending(macPub, nonce, identity.DeviceID(), pending.Signature); err != nil {
		return TrustedPeer{}, err
	}
	macName := strings.TrimSpace(pending.PeerName)
	if macName == "" {
		macName = pending.DeviceID
		if len(macName) > 8 {
			macName = macName[:8]
		}
	}
	if onCode != nil {
		onCode(protocol.PairFingerprint(macPub, identity.Public), macName)
	}

	wait := 65 * time.Second
	if deadline, ok := ctx.Deadline(); ok {
		if remain := time.Until(deadline); remain < wait {
			wait = remain
		}
	}
	if wait <= 0 {
		return TrustedPeer{}, context.DeadlineExceeded
	}
	resp, err := readLANEnvelope(conn, time.Now().Add(wait))
	if err != nil {
		if ctx.Err() != nil {
			return TrustedPeer{}, ctx.Err()
		}
		return TrustedPeer{}, err
	}
	if resp.Op != protocol.OpPairResponse {
		return TrustedPeer{}, fmt.Errorf("expected pair_response, got %q", resp.Op)
	}
	if resp.Approved == nil || !*resp.Approved {
		if resp.ErrorMsg == "" || resp.ErrorMsg == ErrPairRejected.Error() {
			return TrustedPeer{}, ErrPairRejected
		}
		return TrustedPeer{}, errors.New(resp.ErrorMsg)
	}
	if resp.PeerPub != "" && resp.PeerPub != pending.PeerPub {
		return TrustedPeer{}, errors.New("mac key changed during pairing")
	}
	pairID := strings.TrimSpace(resp.PairID)
	if pairID == "" {
		pairID = strings.TrimSpace(pending.PairID)
	}
	if pairID == "" {
		pairID = "default"
	}
	name := strings.TrimSpace(resp.PeerName)
	if name == "" {
		name = strings.TrimSpace(pending.PeerName)
	}
	return TrustedPeer{
		DeviceID: pending.DeviceID,
		PairID:   pairID,
		Name:     name,
		PubB64:   pending.PeerPub,
	}, nil
}

func readLANEnvelope(conn net.Conn, deadline time.Time) (protocol.Envelope, error) {
	_ = conn.SetReadDeadline(deadline)
	frame, err := protocol.ReadLANFrame(conn)
	if err != nil {
		return protocol.Envelope{}, err
	}
	var env protocol.Envelope
	if err := json.Unmarshal(frame, &env); err != nil {
		return protocol.Envelope{}, err
	}
	return env, nil
}

func writeLANEnvelope(conn net.Conn, env protocol.Envelope) error {
	raw, err := json.Marshal(env)
	if err != nil {
		return err
	}
	_ = conn.SetWriteDeadline(time.Now().Add(10 * time.Second))
	return protocol.WriteLANFrame(conn, raw)
}

func clipUTF8(s string, maxBytes int) string {
	s = strings.TrimSpace(s)
	if s == "" {
		return "Linux"
	}
	if len(s) <= maxBytes {
		return s
	}
	buf := []byte(s)[:maxBytes]
	for len(buf) > 0 && !utf8.Valid(buf) {
		buf = buf[:len(buf)-1]
	}
	if len(buf) == 0 {
		return "Linux"
	}
	return string(buf)
}
