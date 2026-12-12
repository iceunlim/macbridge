package relay

import (
	"context"
	"encoding/base64"
	"io"
	"log/slog"
	"net/http/httptest"
	"strings"
	"testing"
	"time"

	"github.com/coder/websocket"
	"github.com/coder/websocket/wsjson"

	"github.com/iceunlim/macbridge/internal/protocol"
)

func dialAndAuth(t *testing.T, wsURL, pairID string, id *protocol.IdentityKeyPair) (*websocket.Conn, protocol.Envelope) {
	t.Helper()
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()

	conn, _, err := websocket.Dial(ctx, wsURL, nil)
	if err != nil {
		t.Fatalf("dial %s: %v", wsURL, err)
	}

	var ch protocol.Envelope
	if err := wsjson.Read(ctx, conn, &ch); err != nil {
		t.Fatalf("read challenge: %v", err)
	}
	if ch.Op != protocol.OpAuthChallenge {
		t.Fatalf("expected auth_challenge, got %q", ch.Op)
	}
	nonce, err := base64.StdEncoding.DecodeString(ch.Nonce)
	if err != nil {
		t.Fatalf("decode nonce: %v", err)
	}

	ts := time.Now().Unix()
	resp := protocol.Envelope{
		Version:   protocol.ProtocolVersion,
		Op:        protocol.OpAuthResponse,
		PairID:    pairID,
		DeviceID:  id.DeviceID(),
		Timestamp: ts,
		Signature: id.SignAuthChallenge(nonce, pairID, ts),
	}
	if err := wsjson.Write(ctx, conn, resp); err != nil {
		t.Fatalf("write auth response: %v", err)
	}

	var okEnv protocol.Envelope
	if err := wsjson.Read(ctx, conn, &okEnv); err != nil {
		t.Fatalf("read auth_ok: %v", err)
	}
	return conn, okEnv
}

func TestRelayEndToEndEncryptedForwardingAndAuthRejection(t *testing.T) {
	macID, err := protocol.GenerateIdentityKey()
	if err != nil {
		t.Fatalf("mac key: %v", err)
	}
	linuxID, err := protocol.GenerateIdentityKey()
	if err != nil {
		t.Fatalf("linux key: %v", err)
	}
	rogueID, err := protocol.GenerateIdentityKey()
	if err != nil {
		t.Fatalf("rogue key: %v", err)
	}

	srv, err := NewServer(Config{
		Pairs: map[string]PairAllowlist{
			"home": {
				MacPubB64:   macID.PublicBase64(),
				LinuxPubB64: linuxID.PublicBase64(),
			},
		},
	}, slog.New(slog.NewTextHandler(io.Discard, nil)))
	if err != nil {
		t.Fatalf("new server: %v", err)
	}

	ts := httptest.NewServer(srv.Handler())
	defer ts.Close()
	wsURL := "ws" + strings.TrimPrefix(ts.URL, "http") + "/ws"

	// 1. 未授权设备必须被拒绝
	ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
	defer cancel()
	rogueConn, _, err := websocket.Dial(ctx, wsURL, nil)
	if err != nil {
		t.Fatalf("rogue dial: %v", err)
	}
	var ch protocol.Envelope
	_ = wsjson.Read(ctx, rogueConn, &ch)
	nonce, _ := base64.StdEncoding.DecodeString(ch.Nonce)
	now := time.Now().Unix()
	_ = wsjson.Write(ctx, rogueConn, protocol.Envelope{
		Version:   protocol.ProtocolVersion,
		Op:        protocol.OpAuthResponse,
		PairID:    "home",
		DeviceID:  rogueID.DeviceID(),
		Timestamp: now,
		Signature: rogueID.SignAuthChallenge(nonce, "home", now),
	})
	var dummy protocol.Envelope
	if err := wsjson.Read(ctx, rogueConn, &dummy); err == nil {
		t.Fatal("expected rogue client to be disconnected")
	}
	_ = rogueConn.CloseNow()

	// 2. Mac 先连，peer_online 应为 false
	macConn, macAuthOK := dialAndAuth(t, wsURL, "home", macID)
	defer macConn.CloseNow()
	if macAuthOK.Op != protocol.OpAuthOK || macAuthOK.PeerOnline == nil || *macAuthOK.PeerOnline {
		t.Fatalf("unexpected mac auth_ok: %+v", macAuthOK)
	}

	// 3. Linux 后连，peer_online 应为 true，且 Mac 收到 peer_status=true
	linuxConn, linuxAuthOK := dialAndAuth(t, wsURL, "home", linuxID)
	defer linuxConn.CloseNow()
	if linuxAuthOK.Op != protocol.OpAuthOK || linuxAuthOK.PeerOnline == nil || !*linuxAuthOK.PeerOnline {
		t.Fatalf("unexpected linux auth_ok: %+v", linuxAuthOK)
	}

	var peerNotify protocol.Envelope
	if err := wsjson.Read(ctx, macConn, &peerNotify); err != nil {
		t.Fatalf("mac read peer_status: %v", err)
	}
	if peerNotify.Op != protocol.OpPeerStatus || peerNotify.PeerOnline == nil || !*peerNotify.PeerOnline {
		t.Fatalf("expected peer_online=true, got %+v", peerNotify)
	}

	// 4. 双方通过 Relay 完成 E2EE 握手并收发密文
	sessionID := "sess-relay-test"
	macEK, _ := protocol.GenerateEphemeralKey()
	linuxEK, _ := protocol.GenerateEphemeralKey()

	hello := protocol.Envelope{
		Version:   protocol.ProtocolVersion,
		Op:        protocol.OpE2EEHello,
		SessionID: sessionID,
		Role:      protocol.RoleMac,
		Ephemeral: base64.StdEncoding.EncodeToString(macEK.PublicKey().Bytes()),
		Signature: macID.SignHandshake(sessionID, protocol.RoleMac, macEK.PublicKey().Bytes()),
	}
	if err := wsjson.Write(ctx, macConn, hello); err != nil {
		t.Fatalf("mac write hello: %v", err)
	}

	var recvHello protocol.Envelope
	if err := wsjson.Read(ctx, linuxConn, &recvHello); err != nil {
		t.Fatalf("linux read hello: %v", err)
	}
	macEKPub, _ := base64.StdEncoding.DecodeString(recvHello.Ephemeral)
	if err := protocol.VerifyHandshake(macID.Public, recvHello.SessionID, recvHello.Role, macEKPub, recvHello.Signature); err != nil {
		t.Fatalf("linux verify mac hello: %v", err)
	}

	ack := protocol.Envelope{
		Version:   protocol.ProtocolVersion,
		Op:        protocol.OpE2EEHelloAck,
		SessionID: sessionID,
		Role:      protocol.RoleLinux,
		Ephemeral: base64.StdEncoding.EncodeToString(linuxEK.PublicKey().Bytes()),
		Signature: linuxID.SignHandshake(sessionID, protocol.RoleLinux, linuxEK.PublicKey().Bytes()),
	}
	if err := wsjson.Write(ctx, linuxConn, ack); err != nil {
		t.Fatalf("linux write ack: %v", err)
	}

	var recvAck protocol.Envelope
	if err := wsjson.Read(ctx, macConn, &recvAck); err != nil {
		t.Fatalf("mac read ack: %v", err)
	}
	linuxEKPub, _ := base64.StdEncoding.DecodeString(recvAck.Ephemeral)
	if err := protocol.VerifyHandshake(linuxID.Public, recvAck.SessionID, recvAck.Role, linuxEKPub, recvAck.Signature); err != nil {
		t.Fatalf("mac verify linux ack: %v", err)
	}

	kM2L1, kL2M1, _ := protocol.DeriveSessionKeys(macEK, linuxEKPub, sessionID)
	kM2L2, kL2M2, _ := protocol.DeriveSessionKeys(linuxEK, macEKPub, sessionID)
	macCipher, _ := protocol.NewSessionCipher(sessionID, protocol.RoleMac, kM2L1, kL2M1)
	linuxCipher, _ := protocol.NewSessionCipher(sessionID, protocol.RoleLinux, kM2L2, kL2M2)

	payloadBytes, _ := protocol.EncodePayload(&protocol.Payload{
		Type:      protocol.MsgTypeClipboard,
		Timestamp: time.Now().Unix(),
		Clipboard: &protocol.ClipboardSync{
			OriginDeviceID: macID.DeviceID(),
			MIME:           "text/plain;charset=utf-8",
			SHA256:         protocol.SHA256Hex([]byte("secret-clipboard")),
			Text:           "secret-clipboard",
		},
	})
	encFrame, _ := macCipher.Seal(payloadBytes)
	if err := wsjson.Write(ctx, macConn, encFrame); err != nil {
		t.Fatalf("mac write relay_data: %v", err)
	}

	var recvFrame protocol.Envelope
	if err := wsjson.Read(ctx, linuxConn, &recvFrame); err != nil {
		t.Fatalf("linux read relay_data: %v", err)
	}
	plain, err := linuxCipher.Open(recvFrame)
	if err != nil {
		t.Fatalf("linux decrypt failed: %v", err)
	}
	decoded, err := protocol.DecodePayload(plain)
	if err != nil {
		t.Fatalf("decode payload: %v", err)
	}
	if decoded.Clipboard.Text != "secret-clipboard" {
		t.Fatalf("unexpected clipboard text: %q", decoded.Clipboard.Text)
	}
}
