package linux

import (
	"context"
	"encoding/base64"
	"encoding/json"
	"errors"
	"net"
	"testing"
	"time"

	"github.com/iceunlim/macbridge/internal/protocol"
)

func TestPairOverLANReturnsTheMacAfterTheUserAllows(t *testing.T) {
	mac, linuxID := testPairIdentities(t)
	ln := listenLocal(t)
	defer ln.Close()
	go servePairDecision(ln, mac, true, false, true)
	var code, name string
	peer, err := PairOverLAN(context.Background(), "127.0.0.1", ln.Addr().(*net.TCPAddr).Port, linuxID, "fedora-thinkpad", func(gotCode, gotName string) {
		code, name = gotCode, gotName
	})
	if err != nil {
		t.Fatal(err)
	}
	if peer.DeviceID != mac.DeviceID() || peer.PubB64 != mac.PublicBase64() || peer.PairID != "studio" || peer.Name != "Studio" {
		t.Fatalf("peer = %+v", peer)
	}
	if code != protocol.PairFingerprint(mac.Public, linuxID.Public) || name != "Studio" {
		t.Fatalf("shown code %q name %q", code, name)
	}
}

func TestPairOverLANReportsRejectionAfterShowingTheCode(t *testing.T) {
	mac, linuxID := testPairIdentities(t)
	ln := listenLocal(t)
	defer ln.Close()
	go servePairDecision(ln, mac, false, false, true)
	shown := false
	_, err := PairOverLAN(context.Background(), "127.0.0.1", ln.Addr().(*net.TCPAddr).Port, linuxID, "linux", func(string, string) {
		shown = true
	})
	if !errors.Is(err, ErrPairRejected) {
		t.Fatalf("err = %v", err)
	}
	if !shown {
		t.Fatal("the safety code must be shown before the Mac answers")
	}
}

func TestPairOverLANRejectsAMacThatCannotProveItsKey(t *testing.T) {
	mac, linuxID := testPairIdentities(t)
	ln := listenLocal(t)
	defer ln.Close()
	go servePairDecision(ln, mac, true, true, true)
	shown := false
	_, err := PairOverLAN(context.Background(), "127.0.0.1", ln.Addr().(*net.TCPAddr).Port, linuxID, "linux", func(string, string) {
		shown = true
	})
	if err == nil {
		t.Fatal("forged mac signature was accepted")
	}
	if shown {
		t.Fatal("safety code must wait until the mac signature verifies")
	}
}

func TestPairOverLANStopsWhenTheMacNeverAnswers(t *testing.T) {
	mac, linuxID := testPairIdentities(t)
	ln := listenLocal(t)
	defer ln.Close()
	go servePairDecision(ln, mac, true, false, false)
	ctx, cancel := context.WithTimeout(context.Background(), 500*time.Millisecond)
	defer cancel()
	shown := false
	_, err := PairOverLAN(ctx, "127.0.0.1", ln.Addr().(*net.TCPAddr).Port, linuxID, "linux", func(string, string) {
		shown = true
	})
	if err == nil {
		t.Fatal("hanging mac must not pair")
	}
	if !shown {
		t.Fatal("safety code is shown as soon as the mac signature checks out")
	}
}

func testPairIdentities(t *testing.T) (*protocol.IdentityKeyPair, *protocol.IdentityKeyPair) {
	t.Helper()
	mac, err := protocol.GenerateIdentityKey()
	if err != nil {
		t.Fatal(err)
	}
	linuxID, err := protocol.GenerateIdentityKey()
	if err != nil {
		t.Fatal(err)
	}
	return mac, linuxID
}

func listenLocal(t *testing.T) net.Listener {
	t.Helper()
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	return ln
}

func servePairDecision(ln net.Listener, mac *protocol.IdentityKeyPair, approve, forge, answer bool) {
	conn, err := ln.Accept()
	if err != nil {
		return
	}
	defer conn.Close()
	_ = conn.SetDeadline(time.Now().Add(3 * time.Second))
	nonce := make([]byte, 32)
	for i := range nonce {
		nonce[i] = byte(i + 3)
	}
	challenge, _ := json.Marshal(protocol.Envelope{
		Version: protocol.ProtocolVersion,
		Op:      protocol.OpAuthChallenge,
		Nonce:   base64.StdEncoding.EncodeToString(nonce),
	})
	if err := protocol.WriteLANFrame(conn, challenge); err != nil {
		return
	}
	raw, err := protocol.ReadLANFrame(conn)
	if err != nil {
		return
	}
	var req protocol.Envelope
	if json.Unmarshal(raw, &req) != nil || req.Op != protocol.OpPairRequest {
		return
	}
	pub, err := protocol.ParsePublicKeyBase64(req.PeerPub)
	if err != nil || protocol.VerifyPairRequest(pub, nonce, req.Signature) != nil {
		return
	}
	if req.DeviceID != protocol.DeviceIDFromPublicKey(pub) || req.PeerName == "" {
		return
	}
	signer := mac
	if forge {
		other, err := protocol.GenerateIdentityKey()
		if err != nil {
			return
		}
		signer = other
	}
	pending, _ := json.Marshal(protocol.Envelope{
		Version:   protocol.ProtocolVersion,
		Op:        protocol.OpPairPending,
		PairID:    "studio",
		DeviceID:  mac.DeviceID(),
		PeerPub:   mac.PublicBase64(),
		PeerName:  "Studio",
		Timestamp: time.Now().Unix(),
		Signature: signer.SignPairPending(nonce, req.DeviceID),
	})
	if err := protocol.WriteLANFrame(conn, pending); err != nil {
		return
	}
	if forge || !answer {
		time.Sleep(2 * time.Second)
		return
	}
	approved := approve
	resp := protocol.Envelope{
		Version:  protocol.ProtocolVersion,
		Op:       protocol.OpPairResponse,
		PairID:   "studio",
		PeerPub:  mac.PublicBase64(),
		PeerName: "Studio",
		Approved: &approved,
	}
	if !approve {
		resp.ErrorMsg = "rejected"
	}
	raw, _ = json.Marshal(resp)
	_ = protocol.WriteLANFrame(conn, raw)
}
