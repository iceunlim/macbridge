package protocol

import (
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"strings"
)

const pairCodePrefix = "macbridge1:"

// PairBundle 用于带外交换配对信息（例如 Mac 生成后粘贴到 Fedora CLI）。
type PairBundle struct {
	Version    int    `json:"v"`
	RelayURL   string `json:"relay_url"`
	PairID     string `json:"pair_id"`
	PeerRole   string `json:"peer_role"`
	PeerPubB64 string `json:"peer_pub"`
}

// EncodePairBundle 将配对信息编码为单行配对串。
func EncodePairBundle(b PairBundle) (string, error) {
	if err := ValidatePairBundle(b); err != nil {
		return "", err
	}
	b.Version = ProtocolVersion
	raw, err := json.Marshal(b)
	if err != nil {
		return "", fmt.Errorf("marshal pair bundle: %w", err)
	}
	return pairCodePrefix + base64.RawURLEncoding.EncodeToString(raw), nil
}

// DecodePairBundle 解析单行配对串并做字段校验。
func DecodePairBundle(code string) (PairBundle, error) {
	trimmed := strings.TrimSpace(code)
	if !strings.HasPrefix(trimmed, pairCodePrefix) {
		return PairBundle{}, errors.New("invalid pairing code prefix")
	}
	raw, err := base64.RawURLEncoding.DecodeString(strings.TrimPrefix(trimmed, pairCodePrefix))
	if err != nil {
		return PairBundle{}, fmt.Errorf("decode pairing code: %w", err)
	}
	var b PairBundle
	if err := json.Unmarshal(raw, &b); err != nil {
		return PairBundle{}, fmt.Errorf("unmarshal pairing code: %w", err)
	}
	if err := ValidatePairBundle(b); err != nil {
		return PairBundle{}, err
	}
	return b, nil
}

// ValidatePairBundle 验证配对包的必备字段和公钥长度。
func ValidatePairBundle(b PairBundle) error {
	if b.RelayURL == "" {
		return errors.New("pair bundle missing relay_url")
	}
	if !strings.HasPrefix(b.RelayURL, "wss://") && !strings.HasPrefix(b.RelayURL, "ws://") {
		return errors.New("relay_url must start with wss:// or ws://")
	}
	if b.PairID == "" {
		return errors.New("pair bundle missing pair_id")
	}
	if err := ValidateRole(b.PeerRole); err != nil {
		return err
	}
	if _, err := ParsePublicKeyBase64(b.PeerPubB64); err != nil {
		return fmt.Errorf("invalid peer_pub: %w", err)
	}
	return nil
}
