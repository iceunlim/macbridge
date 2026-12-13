package linux

import (
	"crypto/ed25519"
	"encoding/base64"
	"encoding/json"
	"io"
	"net"
	"sync"
	"testing"
	"time"

	"github.com/iceunlim/macbridge/internal/protocol"
)

func TestLANClientUsesFirstHandshakeAndFallsBackWhenItDrops(t *testing.T) {
	mac, err := protocol.GenerateIdentityKey()
	if err != nil {
		t.Fatal(err)
	}
	linuxID, err := protocol.GenerateIdentityKey()
	if err != nil {
		t.Fatal(err)
	}
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer ln.Close()
	port := ln.Addr().(*net.TCPAddr).Port

	type session struct {
		conn   net.Conn
		cipher *protocol.SessionCipher
	}
	readySess := make(chan session, 1)
	var accepted []net.Conn
	var accMu sync.Mutex
	go func() {
		c1, err := ln.Accept()
		if err != nil {
			return
		}
		accMu.Lock()
		accepted = append(accepted, c1)
		accMu.Unlock()
		_, _ = io.Copy(io.Discard, c1)
	}()
	go func() {
		c2, err := ln.Accept()
		if err != nil {
			return
		}
		accMu.Lock()
		accepted = append(accepted, c2)
		accMu.Unlock()
		conn, cipher, err := finishMacHandshake(c2, mac, linuxID.Public, "pair-lan")
		if err != nil {
			return
		}
		readySess <- session{conn: conn, cipher: cipher}
	}()

	var routes []string
	var routeMu sync.Mutex
	gotPayload := make(chan []byte, 1)
	client := NewLANClient("pair-lan", linuxID, mac.Public, nil, func(_ *protocol.Payload, body []byte) {
		gotPayload <- append([]byte(nil), body...)
	}, func(route string) {
		routeMu.Lock()
		routes = append(routes, route)
		routeMu.Unlock()
	})
	client.pingEvery = 80 * time.Millisecond
	client.readIdle = 2 * time.Second
	defer client.Close()
	client.SetRoute(true, protocol.LANEndpoints{Port: uint16(port), IPs: []string{"127.0.0.1", "127.0.0.1"}})

	var sess session
	select {
	case sess = <-readySess:
	case <-time.After(3 * time.Second):
		t.Fatal("handshake did not finish")
	}
	waitUntil(t, 2*time.Second, client.Ready)

	body := []byte("lan-clipboard")
	err = client.SendPayload(&protocol.Payload{
		Type:      protocol.MsgTypeClipboard,
		Timestamp: time.Now().Unix(),
		Clipboard: &protocol.ClipboardSync{
			OriginDeviceID: linuxID.DeviceID(),
			MIME:           protocol.MIMEClipboardPlain,
			SHA256:         protocol.SHA256Hex(body),
		},
	}, body)
	if err != nil {
		t.Fatal(err)
	}
	plain := readPlain(t, sess.conn, sess.cipher)
	if string(plain) != string(body) {
		t.Fatalf("mac got %q", plain)
	}

	reply := []byte("from-mac")
	inner, err := protocol.EncodeInner(&protocol.Payload{
		Type:      protocol.MsgTypeClipboard,
		Timestamp: time.Now().Unix(),
		Clipboard: &protocol.ClipboardSync{
			OriginDeviceID: mac.DeviceID(),
			MIME:           protocol.MIMEClipboardPlain,
			SHA256:         protocol.SHA256Hex(reply),
		},
	}, reply)
	if err != nil {
		t.Fatal(err)
	}
	frame, err := sess.cipher.SealBinary(inner, "", mac.DeviceID())
	if err != nil {
		t.Fatal(err)
	}
	if err := protocol.WriteLANFrame(sess.conn, frame); err != nil {
		t.Fatal(err)
	}
	select {
	case got := <-gotPayload:
		if string(got) != string(reply) {
			t.Fatalf("linux got %q", got)
		}
	case <-time.After(2 * time.Second):
		t.Fatal("linux did not receive lan payload")
	}

	if !waitForPing(t, sess.conn, sess.cipher) {
		t.Fatal("expected lan_ping")
	}
	_ = sess.conn.Close()
	waitUntil(t, 2*time.Second, func() bool {
		routeMu.Lock()
		defer routeMu.Unlock()
		for _, route := range routes {
			if route == "relay" {
				return true
			}
		}
		return false
	})
	if client.Ready() {
		t.Fatal("client stayed ready after the lan connection closed")
	}
}

func TestLANClientRejectsBadMacSignature(t *testing.T) {
	mac, err := protocol.GenerateIdentityKey()
	if err != nil {
		t.Fatal(err)
	}
	impostor, err := protocol.GenerateIdentityKey()
	if err != nil {
		t.Fatal(err)
	}
	linuxID, err := protocol.GenerateIdentityKey()
	if err != nil {
		t.Fatal(err)
	}
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer ln.Close()
	go func() {
		conn, err := ln.Accept()
		if err != nil {
			return
		}
		defer conn.Close()
		_, _, _ = finishMacHandshake(conn, impostor, linuxID.Public, "pair-lan")
	}()
	client := NewLANClient("pair-lan", linuxID, mac.Public, nil, nil, nil)
	defer client.Close()
	port := ln.Addr().(*net.TCPAddr).Port
	client.SetRoute(true, protocol.LANEndpoints{Port: uint16(port), IPs: []string{"127.0.0.1"}})
	time.Sleep(400 * time.Millisecond)
	if client.Ready() {
		t.Fatal("bad mac signature must not become a lan session")
	}
}

func finishMacHandshake(conn net.Conn, mac *protocol.IdentityKeyPair, linuxPub ed25519.PublicKey, pairID string) (net.Conn, *protocol.SessionCipher, error) {
	_ = conn.SetDeadline(time.Now().Add(4 * time.Second))
	defer conn.SetDeadline(time.Time{})
	nonce := bytes32(tNonce())
	challenge, _ := json.Marshal(protocol.Envelope{
		Version: protocol.ProtocolVersion,
		Op:      protocol.OpAuthChallenge,
		Nonce:   base64.StdEncoding.EncodeToString(nonce),
	})
	if err := protocol.WriteLANFrame(conn, challenge); err != nil {
		return nil, nil, err
	}
	raw, err := protocol.ReadLANFrame(conn)
	if err != nil {
		return nil, nil, err
	}
	var resp protocol.Envelope
	if err := json.Unmarshal(raw, &resp); err != nil {
		return nil, nil, err
	}
	if resp.Op != protocol.OpAuthResponse || resp.PairID != pairID {
		return nil, nil, io.ErrUnexpectedEOF
	}
	if err := protocol.VerifyAuthChallenge(linuxPub, nonce, pairID, resp.DeviceID, resp.Timestamp, resp.Signature); err != nil {
		return nil, nil, err
	}
	okRaw, _ := json.Marshal(protocol.Envelope{Version: protocol.ProtocolVersion, Op: protocol.OpAuthOK})
	if err := protocol.WriteLANFrame(conn, okRaw); err != nil {
		return nil, nil, err
	}
	ek, err := protocol.GenerateEphemeralKey()
	if err != nil {
		return nil, nil, err
	}
	sessionID := "lan-test-session"
	hello := protocol.Envelope{
		Version:   protocol.ProtocolVersion,
		Op:        protocol.OpE2EEHello,
		Role:      protocol.RoleMac,
		SessionID: sessionID,
		Ephemeral: base64.StdEncoding.EncodeToString(ek.PublicKey().Bytes()),
		Signature: mac.SignHandshake(sessionID, protocol.RoleMac, ek.PublicKey().Bytes()),
	}
	helloRaw, _ := json.Marshal(hello)
	if err := protocol.WriteLANFrame(conn, helloRaw); err != nil {
		return nil, nil, err
	}
	ackRaw, err := protocol.ReadLANFrame(conn)
	if err != nil {
		return nil, nil, err
	}
	var ack protocol.Envelope
	if err := json.Unmarshal(ackRaw, &ack); err != nil {
		return nil, nil, err
	}
	peerEK, err := base64.StdEncoding.DecodeString(ack.Ephemeral)
	if err != nil {
		return nil, nil, err
	}
	if err := protocol.VerifyHandshake(linuxPub, sessionID, protocol.RoleLinux, peerEK, ack.Signature); err != nil {
		return nil, nil, err
	}
	kM2L, kL2M, err := protocol.DeriveSessionKeys(ek, peerEK, sessionID)
	if err != nil {
		return nil, nil, err
	}
	cipher, err := protocol.NewSessionCipher(sessionID, protocol.RoleMac, kM2L, kL2M)
	if err != nil {
		return nil, nil, err
	}
	return conn, cipher, nil
}

func readPlain(t *testing.T, conn net.Conn, cipher *protocol.SessionCipher) []byte {
	t.Helper()
	deadline := time.Now().Add(2 * time.Second)
	for time.Now().Before(deadline) {
		_ = conn.SetReadDeadline(time.Now().Add(500 * time.Millisecond))
		frame, err := protocol.ReadLANFrame(conn)
		if err != nil {
			continue
		}
		if protocol.LANFrameIsJSON(frame) {
			continue
		}
		plain, err := cipher.OpenBinary(frame)
		if err != nil {
			t.Fatal(err)
		}
		_, body, err := protocol.DecodeInner(plain)
		if err != nil {
			t.Fatal(err)
		}
		return body
	}
	t.Fatal("timed out waiting for lan payload")
	return nil
}

func waitForPing(t *testing.T, conn net.Conn, _ *protocol.SessionCipher) bool {
	t.Helper()
	deadline := time.Now().Add(1500 * time.Millisecond)
	for time.Now().Before(deadline) {
		_ = conn.SetReadDeadline(time.Now().Add(400 * time.Millisecond))
		frame, err := protocol.ReadLANFrame(conn)
		if err != nil {
			continue
		}
		if !protocol.LANFrameIsJSON(frame) {
			continue
		}
		var env protocol.Envelope
		if json.Unmarshal(frame, &env) != nil {
			continue
		}
		if env.Op == protocol.OpLANPing {
			pong, _ := json.Marshal(protocol.Envelope{Version: protocol.ProtocolVersion, Op: protocol.OpLANPong})
			_ = protocol.WriteLANFrame(conn, pong)
			return true
		}
	}
	return false
}

func waitUntil(t *testing.T, d time.Duration, ok func() bool) {
	t.Helper()
	deadline := time.Now().Add(d)
	for time.Now().Before(deadline) {
		if ok() {
			return
		}
		time.Sleep(15 * time.Millisecond)
	}
	t.Fatal("condition not met")
}

func TestLANClientUsesTheDialedMacKeyRatherThanTheDefault(t *testing.T) {
	home, err := protocol.GenerateIdentityKey()
	if err != nil {
		t.Fatal(err)
	}
	office, err := protocol.GenerateIdentityKey()
	if err != nil {
		t.Fatal(err)
	}
	linuxID, err := protocol.GenerateIdentityKey()
	if err != nil {
		t.Fatal(err)
	}
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer ln.Close()
	ready := make(chan struct{}, 1)
	go func() {
		conn, err := ln.Accept()
		if err != nil {
			return
		}
		if _, _, err := finishMacHandshake(conn, office, linuxID.Public, "office"); err == nil {
			ready <- struct{}{}
		}
	}()
	client := NewLANClient("home", linuxID, home.Public, nil, nil, nil)
	defer client.Close()
	port := uint16(ln.Addr().(*net.TCPAddr).Port)
	client.ReplaceDials("mdns:"+office.DeviceID(), []LANDial{{
		Host:     "127.0.0.1",
		Port:     port,
		PairID:   "office",
		PeerPub:  office.Public,
		DeviceID: office.DeviceID(),
	}}, true)
	select {
	case <-ready:
	case <-time.After(3 * time.Second):
		t.Fatal("office mac handshake did not finish")
	}
	waitUntil(t, 2*time.Second, client.Ready)
	if client.ActiveDeviceID() != office.DeviceID() {
		t.Fatalf("active = %s", client.ActiveDeviceID())
	}
}

func bytes32(b []byte) []byte { return b }

func tNonce() []byte {
	var b [32]byte
	for i := range b {
		b[i] = byte(i + 1)
	}
	return b[:]
}
