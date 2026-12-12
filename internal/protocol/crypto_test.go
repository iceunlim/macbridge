package protocol

import (
	"bytes"
	"crypto/ecdh"
	"encoding/base64"
	"encoding/json"
	"os"
	"path/filepath"
	"sync"
	"testing"
)

type crossLangVector struct {
	SessionID         string `json:"session_id"`
	PairID            string `json:"pair_id"`
	AuthNonceB64      string `json:"auth_nonce_b64"`
	AuthTimestamp     int64  `json:"auth_ts"`
	MacIKSeedB64      string `json:"mac_ik_seed_b64"`
	MacIKPubB64       string `json:"mac_ik_pub_b64"`
	MacDeviceID       string `json:"mac_device_id"`
	MacAuthSigB64     string `json:"mac_auth_sig_b64"`
	LinuxIKSeedB64    string `json:"linux_ik_seed_b64"`
	LinuxIKPubB64     string `json:"linux_ik_pub_b64"`
	LinuxDeviceID     string `json:"linux_device_id"`
	PairFingerprint   string `json:"pair_fingerprint"`
	MacEKPrivB64      string `json:"mac_ek_priv_b64"`
	MacEKPubB64       string `json:"mac_ek_pub_b64"`
	MacHSSigB64       string `json:"mac_hs_sig_b64"`
	LinuxEKPrivB64    string `json:"linux_ek_priv_b64"`
	LinuxEKPubB64     string `json:"linux_ek_pub_b64"`
	LinuxHSSigB64     string `json:"linux_hs_sig_b64"`
	SharedSecretB64   string `json:"shared_secret_b64"`
	KeyMacToLinuxB64  string `json:"key_mac_to_linux_b64"`
	KeyLinuxToMacB64  string `json:"key_linux_to_mac_b64"`
	PlaintextUTF8     string `json:"plaintext_utf8"`
	Seq               uint64 `json:"seq"`
	MacToLinuxCTB64   string `json:"mac_to_linux_ct_b64"`
	LinuxToMacCTB64   string `json:"linux_to_mac_ct_b64"`
	EncodedPairBundle string `json:"encoded_pair_bundle"`
}

func TestE2EEHandshakeAndBidirectionalCipher(t *testing.T) {
	macID, err := GenerateIdentityKey()
	if err != nil {
		t.Fatalf("mac key: %v", err)
	}
	linuxID, err := GenerateIdentityKey()
	if err != nil {
		t.Fatalf("linux key: %v", err)
	}

	// 指纹必须满足交换律（双端算出完全一致）
	if fp1, fp2 := PairFingerprint(macID.Public, linuxID.Public), PairFingerprint(linuxID.Public, macID.Public); fp1 != fp2 {
		t.Fatalf("fingerprint not symmetric: %s != %s", fp1, fp2)
	}

	sessionID := "550e8400-e29b-41d4-a716-446655440000"
	macEK, err := GenerateEphemeralKey()
	if err != nil {
		t.Fatalf("mac ek: %v", err)
	}
	linuxEK, err := GenerateEphemeralKey()
	if err != nil {
		t.Fatalf("linux ek: %v", err)
	}

	macSig := macID.SignHandshake(sessionID, RoleMac, macEK.PublicKey().Bytes())
	if err := VerifyHandshake(macID.Public, sessionID, RoleMac, macEK.PublicKey().Bytes(), macSig); err != nil {
		t.Fatalf("verify mac handshake failed: %v", err)
	}
	// 篡改角色必须验签失败
	if err := VerifyHandshake(macID.Public, sessionID, RoleLinux, macEK.PublicKey().Bytes(), macSig); err == nil {
		t.Fatal("expected handshake verification failure on role tampering")
	}

	linuxSig := linuxID.SignHandshake(sessionID, RoleLinux, linuxEK.PublicKey().Bytes())
	if err := VerifyHandshake(linuxID.Public, sessionID, RoleLinux, linuxEK.PublicKey().Bytes(), linuxSig); err != nil {
		t.Fatalf("verify linux handshake failed: %v", err)
	}

	m2lA, l2mA, err := DeriveSessionKeys(macEK, linuxEK.PublicKey().Bytes(), sessionID)
	if err != nil {
		t.Fatalf("mac derive keys: %v", err)
	}
	m2lB, l2mB, err := DeriveSessionKeys(linuxEK, macEK.PublicKey().Bytes(), sessionID)
	if err != nil {
		t.Fatalf("linux derive keys: %v", err)
	}
	if !bytes.Equal(m2lA, m2lB) || !bytes.Equal(l2mA, l2mB) {
		t.Fatal("derived session keys differ between peers")
	}
	if bytes.Equal(m2lA, l2mA) {
		t.Fatal("directional keys must be distinct")
	}

	macCipher, err := NewSessionCipher(sessionID, RoleMac, m2lA, l2mA)
	if err != nil {
		t.Fatalf("mac cipher: %v", err)
	}
	linuxCipher, err := NewSessionCipher(sessionID, RoleLinux, m2lB, l2mB)
	if err != nil {
		t.Fatalf("linux cipher: %v", err)
	}

	// Mac -> Linux
	msg1 := []byte(`{"type":"clipboard_sync","ts":1734000001}`)
	env1, err := macCipher.Seal(msg1)
	if err != nil {
		t.Fatalf("mac seal: %v", err)
	}
	got1, err := linuxCipher.Open(env1)
	if err != nil {
		t.Fatalf("linux open: %v", err)
	}
	if !bytes.Equal(got1, msg1) {
		t.Fatalf("plaintext mismatch: got %q want %q", got1, msg1)
	}

	// 重放攻击必须被拒绝
	if _, err := linuxCipher.Open(env1); err != ErrReplayDetected {
		t.Fatalf("expected ErrReplayDetected on replay, got %v", err)
	}

	// 篡改外层方向或 seq 必须失败
	env2, err := macCipher.Seal([]byte("second"))
	if err != nil {
		t.Fatalf("mac seal 2: %v", err)
	}
	tampered := env2
	tampered.Seq = env2.Seq + 1
	if _, err := linuxCipher.Open(tampered); err == nil {
		t.Fatal("expected AEAD failure when seq tampered")
	}
	// 原始未篡改帧仍应正常解密（失败的 Open 不得推进 lastRecvSeq）
	if _, err := linuxCipher.Open(env2); err != nil {
		t.Fatalf("valid frame after failed open should succeed: %v", err)
	}

	// Linux -> Mac 反向通信
	msgBack := []byte("hello from fedora")
	envBack, err := linuxCipher.Seal(msgBack)
	if err != nil {
		t.Fatalf("linux seal: %v", err)
	}
	gotBack, err := macCipher.Open(envBack)
	if err != nil {
		t.Fatalf("mac open: %v", err)
	}
	if !bytes.Equal(gotBack, msgBack) {
		t.Fatalf("reverse plaintext mismatch: got %q", gotBack)
	}
}

func TestSessionCipherConcurrentSeal(t *testing.T) {
	key1 := bytes.Repeat([]byte{0x11}, 32)
	key2 := bytes.Repeat([]byte{0x22}, 32)
	macCipher, err := NewSessionCipher("sess-concurrent", RoleMac, key1, key2)
	if err != nil {
		t.Fatalf("new cipher: %v", err)
	}

	const n = 50
	envs := make([]Envelope, n)
	var wg sync.WaitGroup
	wg.Add(n)
	for i := 0; i < n; i++ {
		i := i
		go func() {
			defer wg.Done()
			env, err := macCipher.Seal([]byte("concurrent-payload"))
			if err != nil {
				t.Errorf("seal %d: %v", i, err)
				return
			}
			envs[i] = env
		}()
	}
	wg.Wait()

	seen := make(map[uint64]bool, n)
	for _, env := range envs {
		if env.Seq == 0 || seen[env.Seq] {
			t.Fatalf("duplicate or zero seq detected: %d", env.Seq)
		}
		seen[env.Seq] = true
	}
}

func TestCrossLanguageDeterministicVectors(t *testing.T) {
	// 固定确定性种子，确保 Go 与 Swift CryptoKit 字节级对齐
	macSeed := bytes.Repeat([]byte{0x01}, 32)
	linuxSeed := bytes.Repeat([]byte{0x02}, 32)
	macEKBytes := bytes.Repeat([]byte{0x03}, 32)
	linuxEKBytes := bytes.Repeat([]byte{0x04}, 32)
	authNonce := bytes.Repeat([]byte{0x05}, 32)

	macID, err := IdentityKeyFromSeed(macSeed)
	if err != nil {
		t.Fatalf("mac seed: %v", err)
	}
	linuxID, err := IdentityKeyFromSeed(linuxSeed)
	if err != nil {
		t.Fatalf("linux seed: %v", err)
	}

	macEK, err := ecdh.X25519().NewPrivateKey(macEKBytes)
	if err != nil {
		t.Fatalf("mac ek: %v", err)
	}
	linuxEK, err := ecdh.X25519().NewPrivateKey(linuxEKBytes)
	if err != nil {
		t.Fatalf("linux ek: %v", err)
	}

	sessionID := "11111111-2222-3333-4444-555555555555"
	pairID := "pair-demo-001"
	authTS := int64(1765545600)

	macAuthSig := macID.SignAuthChallenge(authNonce, pairID, authTS)
	if err := VerifyAuthChallenge(macID.Public, authNonce, pairID, macID.DeviceID(), authTS, macAuthSig); err != nil {
		t.Fatalf("verify auth: %v", err)
	}

	macHSSig := macID.SignHandshake(sessionID, RoleMac, macEK.PublicKey().Bytes())
	linuxHSSig := linuxID.SignHandshake(sessionID, RoleLinux, linuxEK.PublicKey().Bytes())

	shared, err := macEK.ECDH(linuxEK.PublicKey())
	if err != nil {
		t.Fatalf("ecdh: %v", err)
	}
	kM2L, kL2M, err := DeriveKeysFromSharedSecret(shared, sessionID)
	if err != nil {
		t.Fatalf("derive: %v", err)
	}

	macCipher, err := NewSessionCipher(sessionID, RoleMac, kM2L, kL2M)
	if err != nil {
		t.Fatalf("mac cipher: %v", err)
	}
	linuxCipher, err := NewSessionCipher(sessionID, RoleLinux, kM2L, kL2M)
	if err != nil {
		t.Fatalf("linux cipher: %v", err)
	}

	plaintext := `{"type":"clipboard_sync","ts":1765545601,"clipboard":{"origin_device_id":"mac","mime":"text/plain;charset=utf-8","sha256":"abc","text":"你好 MacBridge!"}}`
	envM2L, err := macCipher.Seal([]byte(plaintext))
	if err != nil {
		t.Fatalf("seal m2l: %v", err)
	}
	envL2M, err := linuxCipher.Seal([]byte(plaintext))
	if err != nil {
		t.Fatalf("seal l2m: %v", err)
	}

	encodedPair, err := EncodePairBundle(PairBundle{
		RelayURL:   "wss://sync.example.com/ws",
		PairID:     pairID,
		PeerRole:   RoleMac,
		PeerPubB64: macID.PublicBase64(),
	})
	if err != nil {
		t.Fatalf("encode pair: %v", err)
	}
	decodedPair, err := DecodePairBundle(encodedPair)
	if err != nil {
		t.Fatalf("decode pair: %v", err)
	}
	if decodedPair.PairID != pairID || decodedPair.PeerPubB64 != macID.PublicBase64() {
		t.Fatalf("decoded pair mismatch: %+v", decodedPair)
	}

	vec := crossLangVector{
		SessionID:         sessionID,
		PairID:            pairID,
		AuthNonceB64:      base64.StdEncoding.EncodeToString(authNonce),
		AuthTimestamp:     authTS,
		MacIKSeedB64:      macID.SeedBase64(),
		MacIKPubB64:       macID.PublicBase64(),
		MacDeviceID:       macID.DeviceID(),
		MacAuthSigB64:     macAuthSig,
		LinuxIKSeedB64:    linuxID.SeedBase64(),
		LinuxIKPubB64:     linuxID.PublicBase64(),
		LinuxDeviceID:     linuxID.DeviceID(),
		PairFingerprint:   PairFingerprint(macID.Public, linuxID.Public),
		MacEKPrivB64:      base64.StdEncoding.EncodeToString(macEK.Bytes()),
		MacEKPubB64:       base64.StdEncoding.EncodeToString(macEK.PublicKey().Bytes()),
		MacHSSigB64:       macHSSig,
		LinuxEKPrivB64:    base64.StdEncoding.EncodeToString(linuxEK.Bytes()),
		LinuxEKPubB64:     base64.StdEncoding.EncodeToString(linuxEK.PublicKey().Bytes()),
		LinuxHSSigB64:     linuxHSSig,
		SharedSecretB64:   base64.StdEncoding.EncodeToString(shared),
		KeyMacToLinuxB64:  base64.StdEncoding.EncodeToString(kM2L),
		KeyLinuxToMacB64:  base64.StdEncoding.EncodeToString(kL2M),
		PlaintextUTF8:     plaintext,
		Seq:               1,
		MacToLinuxCTB64:   envM2L.Ciphertext,
		LinuxToMacCTB64:   envL2M.Ciphertext,
		EncodedPairBundle: encodedPair,
	}

	vecPath := filepath.Join("..", "..", "proto", "crypto_vectors.json")
	if os.Getenv("UPDATE_VECTORS") == "1" {
		if err := os.MkdirAll(filepath.Dir(vecPath), 0o755); err != nil {
			t.Fatalf("mkdir proto: %v", err)
		}
		out, err := json.MarshalIndent(vec, "", "  ")
		if err != nil {
			t.Fatalf("marshal vector: %v", err)
		}
		if err := os.WriteFile(vecPath, append(out, '\n'), 0o644); err != nil {
			t.Fatalf("write vector: %v", err)
		}
	} else if existing, err := os.ReadFile(vecPath); err == nil {
		var saved crossLangVector
		if err := json.Unmarshal(existing, &saved); err != nil {
			t.Fatalf("unmarshal existing vector: %v", err)
		}
		if saved != vec {
			t.Fatalf("crypto vector drift detected!\ngot:  %+v\nwant: %+v", vec, saved)
		}
	}
}
