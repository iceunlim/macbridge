package protocol

import (
	"bytes"
	"crypto/cipher"
	"crypto/ecdh"
	"crypto/ed25519"
	"crypto/rand"
	"crypto/sha256"
	"encoding/base64"
	"encoding/binary"
	"encoding/hex"
	"errors"
	"fmt"
	"io"
	"strconv"
	"sync"

	"golang.org/x/crypto/chacha20poly1305"
	"golang.org/x/crypto/hkdf"
)

const (
	authDomainPrefix      = "macbridge-auth-v1\n"
	handshakeDomainPrefix = "macbridge-hs-v1\n"
	pairRequestDomain     = "macbridge-pair-req-v1\n"
	pairPendingDomain     = "macbridge-pair-pending-v1\n"
	hkdfInfoMacToLinux    = "macbridge-v1-mac-to-linux"
	hkdfInfoLinuxToMac    = "macbridge-v1-linux-to-mac"
)

var (
	ErrInvalidSignature = errors.New("invalid ed25519 signature")
	ErrReplayDetected   = errors.New("replay or out-of-order sequence detected")
	ErrSessionMismatch  = errors.New("session id mismatch")
	ErrDirectionInvalid = errors.New("unexpected encryption direction")
)

// IdentityKeyPair 封装设备的长期 Ed25519 身份密钥对。
type IdentityKeyPair struct {
	Private ed25519.PrivateKey
	Public  ed25519.PublicKey
}

// GenerateIdentityKey 生成新的 Ed25519 身份密钥对。
func GenerateIdentityKey() (*IdentityKeyPair, error) {
	pub, priv, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		return nil, fmt.Errorf("generate ed25519 key: %w", err)
	}
	return &IdentityKeyPair{Private: priv, Public: pub}, nil
}

// IdentityKeyFromSeed 从 32 字节种子重建 Ed25519 身份密钥对（兼容 Swift CryptoKit rawRepresentation）。
func IdentityKeyFromSeed(seed []byte) (*IdentityKeyPair, error) {
	if len(seed) != ed25519.SeedSize {
		return nil, fmt.Errorf("invalid ed25519 seed size: %d", len(seed))
	}
	priv := ed25519.NewKeyFromSeed(seed)
	pub := priv.Public().(ed25519.PublicKey)
	return &IdentityKeyPair{Private: priv, Public: pub}, nil
}

// SeedBase64 返回 32 字节私钥种子的标准 Base64 编码，与 Swift Curve25519.Signing.PrivateKey.rawRepresentation 对齐。
func (k *IdentityKeyPair) SeedBase64() string {
	return base64.StdEncoding.EncodeToString(k.Private.Seed())
}

// PublicBase64 返回 32 字节公钥的标准 Base64 编码。
func (k *IdentityKeyPair) PublicBase64() string {
	return base64.StdEncoding.EncodeToString(k.Public)
}

// DeviceID 计算确定性设备标识：hex(SHA256(pub)[:16])。
func DeviceIDFromPublicKey(pub ed25519.PublicKey) string {
	sum := sha256.Sum256(pub)
	return hex.EncodeToString(sum[:16])
}

// DeviceID 返回当前身份密钥对应的设备标识。
func (k *IdentityKeyPair) DeviceID() string {
	return DeviceIDFromPublicKey(k.Public)
}

// ParsePublicKeyBase64 解码并校验 32 字节 Ed25519 公钥。
func ParsePublicKeyBase64(b64 string) (ed25519.PublicKey, error) {
	raw, err := base64.StdEncoding.DecodeString(b64)
	if err != nil {
		return nil, fmt.Errorf("decode public key: %w", err)
	}
	if len(raw) != ed25519.PublicKeySize {
		return nil, fmt.Errorf("unexpected ed25519 public key length: %d", len(raw))
	}
	return ed25519.PublicKey(raw), nil
}

// PairFingerprint 对双端公钥做字典序排序后生成 6 位人工核对指纹（如 "482-910"）。
func PairFingerprint(pubA, pubB ed25519.PublicKey) string {
	first, second := pubA, pubB
	if bytes.Compare(pubA, pubB) > 0 {
		first, second = pubB, pubA
	}
	h := sha256.New()
	h.Write(first)
	h.Write(second)
	sum := h.Sum(nil)
	code := binary.BigEndian.Uint32(sum[:4]) % 1000000
	return fmt.Sprintf("%03d-%03d", code/1000, code%1000)
}

// BuildAuthSignBytes 构造 Relay Challenge-Response 的待签名字节。
func BuildAuthSignBytes(nonce []byte, pairID, deviceID string, ts int64) []byte {
	var buf bytes.Buffer
	buf.WriteString(authDomainPrefix)
	buf.Write(nonce)
	buf.WriteString(pairID)
	buf.WriteByte('\n')
	buf.WriteString(deviceID)
	buf.WriteByte('\n')
	buf.WriteString(strconv.FormatInt(ts, 10))
	return buf.Bytes()
}

// SignAuthChallenge 使用长期身份私钥对 Relay 挑战签名。
func (k *IdentityKeyPair) SignAuthChallenge(nonce []byte, pairID string, ts int64) string {
	msg := BuildAuthSignBytes(nonce, pairID, k.DeviceID(), ts)
	sig := ed25519.Sign(k.Private, msg)
	return base64.StdEncoding.EncodeToString(sig)
}

// PairRequestSignBytes 是 Linux 用身份私钥对挑战 nonce 的签名原文。
// 域前缀避免和中继鉴权签名混用。时间戳由调用方另行核对，不放进原文。
func PairRequestSignBytes(nonce []byte) []byte {
	out := make([]byte, 0, len(pairRequestDomain)+len(nonce))
	out = append(out, pairRequestDomain...)
	return append(out, nonce...)
}

// PairPendingSignBytes 是 Mac 对同一挑战 nonce 和 Linux 设备号的签名原文。
func PairPendingSignBytes(nonce []byte, linuxDeviceID string) []byte {
	out := make([]byte, 0, len(pairPendingDomain)+len(nonce)+len(linuxDeviceID))
	out = append(out, pairPendingDomain...)
	out = append(out, nonce...)
	return append(out, linuxDeviceID...)
}

// SignPairRequest 证明这把私钥持有 pair_request 里的公钥。
func (k *IdentityKeyPair) SignPairRequest(nonce []byte) string {
	sig := ed25519.Sign(k.Private, PairRequestSignBytes(nonce))
	return base64.StdEncoding.EncodeToString(sig)
}

// VerifyPairRequest 用 Linux 公布的公钥校验配对请求签名。
func VerifyPairRequest(pub ed25519.PublicKey, nonce []byte, sigB64 string) error {
	return verifySig(pub, PairRequestSignBytes(nonce), sigB64)
}

// SignPairPending 证明这把私钥持有 pair_pending 里的 Mac 公钥。
func (k *IdentityKeyPair) SignPairPending(nonce []byte, linuxDeviceID string) string {
	sig := ed25519.Sign(k.Private, PairPendingSignBytes(nonce, linuxDeviceID))
	return base64.StdEncoding.EncodeToString(sig)
}

// VerifyPairPending 用 Mac 公布的公钥校验 pair_pending 签名。
func VerifyPairPending(pub ed25519.PublicKey, nonce []byte, linuxDeviceID, sigB64 string) error {
	return verifySig(pub, PairPendingSignBytes(nonce, linuxDeviceID), sigB64)
}

func verifySig(pub ed25519.PublicKey, msg []byte, sigB64 string) error {
	sig, err := base64.StdEncoding.DecodeString(sigB64)
	if err != nil || len(sig) != ed25519.SignatureSize {
		return ErrInvalidSignature
	}
	if !ed25519.Verify(pub, msg, sig) {
		return ErrInvalidSignature
	}
	return nil
}

// VerifyAuthChallenge 校验客户端针对 Relay 挑战的 Ed25519 签名。
func VerifyAuthChallenge(pub ed25519.PublicKey, nonce []byte, pairID, deviceID string, ts int64, sigB64 string) error {
	sig, err := base64.StdEncoding.DecodeString(sigB64)
	if err != nil || len(sig) != ed25519.SignatureSize {
		return ErrInvalidSignature
	}
	msg := BuildAuthSignBytes(nonce, pairID, deviceID, ts)
	if !ed25519.Verify(pub, msg, sig) {
		return ErrInvalidSignature
	}
	return nil
}

// BuildHandshakeSignBytes 构造 E2EE 临时 X25519 公钥的待签名字节。
func BuildHandshakeSignBytes(sessionID, role string, ekPub []byte) []byte {
	var buf bytes.Buffer
	buf.WriteString(handshakeDomainPrefix)
	buf.WriteString(sessionID)
	buf.WriteByte('\n')
	buf.WriteString(role)
	buf.WriteByte('\n')
	buf.Write(ekPub)
	return buf.Bytes()
}

// GenerateEphemeralKey 生成一次性 X25519 密钥对用于前向安全会话协商。
func GenerateEphemeralKey() (*ecdh.PrivateKey, error) {
	key, err := ecdh.X25519().GenerateKey(rand.Reader)
	if err != nil {
		return nil, fmt.Errorf("generate x25519 ephemeral key: %w", err)
	}
	return key, nil
}

// SignHandshake 使用长期身份私钥对本次会话临时 X25519 公钥签名。
func (k *IdentityKeyPair) SignHandshake(sessionID, role string, ekPub []byte) string {
	msg := BuildHandshakeSignBytes(sessionID, role, ekPub)
	sig := ed25519.Sign(k.Private, msg)
	return base64.StdEncoding.EncodeToString(sig)
}

// VerifyHandshake 使用对端长期公钥验证临时 X25519 公钥，防中间人攻击。
func VerifyHandshake(peerPub ed25519.PublicKey, sessionID, role string, ekPub []byte, sigB64 string) error {
	sig, err := base64.StdEncoding.DecodeString(sigB64)
	if err != nil || len(sig) != ed25519.SignatureSize {
		return ErrInvalidSignature
	}
	msg := BuildHandshakeSignBytes(sessionID, role, ekPub)
	if !ed25519.Verify(peerPub, msg, sig) {
		return ErrInvalidSignature
	}
	return nil
}

// DeriveSessionKeys 使用 X25519 共享密钥 + HKDF-SHA256 派生双向独立 32 字节对称密钥。
func DeriveSessionKeys(myEphemeral *ecdh.PrivateKey, peerEphemeralPubBytes []byte, sessionID string) (macToLinux []byte, linuxToMac []byte, err error) {
	peerPub, err := ecdh.X25519().NewPublicKey(peerEphemeralPubBytes)
	if err != nil {
		return nil, nil, fmt.Errorf("parse peer x25519 pubkey: %w", err)
	}
	shared, err := myEphemeral.ECDH(peerPub)
	if err != nil {
		return nil, nil, fmt.Errorf("x25519 ecdh: %w", err)
	}
	return DeriveKeysFromSharedSecret(shared, sessionID)
}

// DeriveKeysFromSharedSecret 从原始 32 字节 X25519 共享密钥派生双向对称密钥（也用于跨语言确定性测试向量）。
func DeriveKeysFromSharedSecret(sharedSecret []byte, sessionID string) (macToLinux []byte, linuxToMac []byte, err error) {
	salt := []byte(sessionID)

	r1 := hkdf.New(sha256.New, sharedSecret, salt, []byte(hkdfInfoMacToLinux))
	macToLinux = make([]byte, chacha20poly1305.KeySize)
	if _, err := io.ReadFull(r1, macToLinux); err != nil {
		return nil, nil, fmt.Errorf("hkdf mac->linux: %w", err)
	}

	r2 := hkdf.New(sha256.New, sharedSecret, salt, []byte(hkdfInfoLinuxToMac))
	linuxToMac = make([]byte, chacha20poly1305.KeySize)
	if _, err := io.ReadFull(r2, linuxToMac); err != nil {
		return nil, nil, fmt.Errorf("hkdf linux->mac: %w", err)
	}
	return macToLinux, linuxToMac, nil
}

// BuildNonce 构造 ChaCha20-Poly1305 的 12 字节 Nonce（4 字节全 0 + 8 字节大端 seq）。
func BuildNonce(seq uint64) []byte {
	nonce := make([]byte, chacha20poly1305.NonceSize)
	binary.BigEndian.PutUint64(nonce[4:], seq)
	return nonce
}

// BuildAAD 构造 AEAD 关联认证数据，防止外层会话 ID、方向或序号被篡改。
func BuildAAD(sessionID, dir string, seq uint64) []byte {
	return []byte("macbridge-v1|" + sessionID + "|" + dir + "|" + strconv.FormatUint(seq, 10))
}

// SessionCipher 管理单个 E2EE 会话的并发安全加密、解密与防重放状态。
type SessionCipher struct {
	mu          sync.Mutex
	sessionID   string
	sendDir     string
	recvDir     string
	sendAEAD    cipher.AEAD
	recvAEAD    cipher.AEAD
	sendSeq     uint64
	lastRecvSeq uint64
}

// NewSessionCipher 根据本地角色和派生密钥构建会话加解密器。
func NewSessionCipher(sessionID, localRole string, macToLinuxKey, linuxToMacKey []byte) (*SessionCipher, error) {
	if err := ValidateRole(localRole); err != nil {
		return nil, err
	}
	m2l, err := chacha20poly1305.New(macToLinuxKey)
	if err != nil {
		return nil, fmt.Errorf("init mac->linux aead: %w", err)
	}
	l2m, err := chacha20poly1305.New(linuxToMacKey)
	if err != nil {
		return nil, fmt.Errorf("init linux->mac aead: %w", err)
	}

	sc := &SessionCipher{sessionID: sessionID}
	if localRole == RoleMac {
		sc.sendDir = DirMacToLinux
		sc.recvDir = DirLinuxToMac
		sc.sendAEAD = m2l
		sc.recvAEAD = l2m
	} else {
		sc.sendDir = DirLinuxToMac
		sc.recvDir = DirMacToLinux
		sc.sendAEAD = l2m
		sc.recvAEAD = m2l
	}
	return sc, nil
}

// SessionID 返回当前会话标识。
func (s *SessionCipher) SessionID() string {
	return s.sessionID
}

// SealBinary 用与 Seal 相同的 nonce 和 AAD 加密内层明文，返回完整二进制帧。
// to 是 Mac 指定的目标 Linux；deviceID 由 Linux 填写，中继会改写成已认证的设备 ID。
func (s *SessionCipher) SealBinary(plaintext []byte, to, deviceID string) ([]byte, error) {
	s.mu.Lock()
	defer s.mu.Unlock()

	s.sendSeq++
	seq := s.sendSeq
	nonce := BuildNonce(seq)
	aad := BuildAAD(s.sessionID, s.sendDir, seq)
	combined := s.sendAEAD.Seal(nil, nonce, plaintext, aad)
	return EncodeBinaryFrame(BinaryRouteHeader{
		To:        to,
		DeviceID:  deviceID,
		SessionID: s.sessionID,
		Dir:       s.sendDir,
		Seq:       seq,
	}, combined)
}

// OpenBinary 校验会话、方向和序号后解密二进制帧，返回内层明文。失败不推进防重放序号。
func (s *SessionCipher) OpenBinary(frame []byte) ([]byte, error) {
	header, ciphertext, err := DecodeBinaryFrame(frame)
	if err != nil {
		return nil, err
	}

	s.mu.Lock()
	defer s.mu.Unlock()

	if header.SessionID != s.sessionID {
		return nil, ErrSessionMismatch
	}
	if header.Dir != s.recvDir {
		return nil, ErrDirectionInvalid
	}
	if header.Seq == 0 || header.Seq <= s.lastRecvSeq {
		return nil, ErrReplayDetected
	}
	nonce := BuildNonce(header.Seq)
	aad := BuildAAD(s.sessionID, header.Dir, header.Seq)
	plaintext, err := s.recvAEAD.Open(nil, nonce, ciphertext, aad)
	if err != nil {
		return nil, fmt.Errorf("aead open failed: %w", err)
	}
	s.lastRecvSeq = header.Seq
	return plaintext, nil
}

// Seal 加密明文并生成可直接发送给 Relay 的外层 Envelope。
func (s *SessionCipher) Seal(plaintext []byte) (Envelope, error) {
	s.mu.Lock()
	defer s.mu.Unlock()

	s.sendSeq++
	seq := s.sendSeq
	nonce := BuildNonce(seq)
	aad := BuildAAD(s.sessionID, s.sendDir, seq)
	combined := s.sendAEAD.Seal(nil, nonce, plaintext, aad)

	return Envelope{
		Version:    ProtocolVersion,
		Op:         OpRelayData,
		SessionID:  s.sessionID,
		Direction:  s.sendDir,
		Seq:        seq,
		Ciphertext: base64.StdEncoding.EncodeToString(combined),
	}, nil
}

// Open 校验会话 ID、方向与防重放序号后解密密文帧。
func (s *SessionCipher) Open(env Envelope) ([]byte, error) {
	s.mu.Lock()
	defer s.mu.Unlock()

	if env.SessionID != s.sessionID {
		return nil, ErrSessionMismatch
	}
	if env.Direction != s.recvDir {
		return nil, ErrDirectionInvalid
	}
	if env.Seq == 0 || env.Seq <= s.lastRecvSeq {
		return nil, ErrReplayDetected
	}
	raw, err := base64.StdEncoding.DecodeString(env.Ciphertext)
	if err != nil {
		return nil, fmt.Errorf("decode ciphertext: %w", err)
	}
	nonce := BuildNonce(env.Seq)
	aad := BuildAAD(s.sessionID, env.Direction, env.Seq)
	plaintext, err := s.recvAEAD.Open(nil, nonce, raw, aad)
	if err != nil {
		return nil, fmt.Errorf("aead open failed: %w", err)
	}
	s.lastRecvSeq = env.Seq
	return plaintext, nil
}

// RandomNonce 生成指定字节数的密码学安全随机数。
func RandomNonce(n int) ([]byte, error) {
	buf := make([]byte, n)
	if _, err := io.ReadFull(rand.Reader, buf); err != nil {
		return nil, fmt.Errorf("random bytes: %w", err)
	}
	return buf, nil
}

// SHA256Hex 返回字节切片的小写 SHA-256 十六进制摘要。
func SHA256Hex(data []byte) string {
	sum := sha256.Sum256(data)
	return hex.EncodeToString(sum[:])
}
