package linux

import (
	"context"
	"encoding/base64"
	"errors"
	"fmt"
	"log/slog"
	"os"
	"os/exec"
	"path/filepath"
	"strings"

	"github.com/godbus/dbus/v5"
	"github.com/zalando/go-keyring"

	"github.com/iceunlim/macbridge/internal/protocol"
)

const (
	keyringService = "macbridge"
	keyringAccount = "linux-identity-seed"
)

// KeyStore 把身份种子写入桌面 Secret Service；没有该服务时降级到 0600 本地文件。
type KeyStore struct {
	configDir string
	logger    *slog.Logger
}

func NewKeyStore(configDir string, logger *slog.Logger) *KeyStore {
	if logger == nil {
		logger = slog.Default()
	}
	return &KeyStore{configDir: configDir, logger: logger}
}

// LoadOrCreateIdentity 读取已有 Ed25519 身份密钥；若不存在则生成并持久化。
func (k *KeyStore) LoadOrCreateIdentity(ctx context.Context) (*protocol.IdentityKeyPair, bool, error) {
	if err := ctx.Err(); err != nil {
		return nil, false, err
	}
	seedB64, err := k.loadSeed()
	if err != nil {
		if !errors.Is(err, keyring.ErrNotFound) && !errors.Is(err, os.ErrNotExist) {
			return nil, false, err
		}
	} else {
		raw, err := base64.StdEncoding.DecodeString(seedB64)
		if err != nil {
			return nil, false, fmt.Errorf("decode stored identity seed: %w", err)
		}
		id, err := protocol.IdentityKeyFromSeed(raw)
		if err != nil {
			return nil, false, err
		}
		return id, false, nil
	}

	id, err := protocol.GenerateIdentityKey()
	if err != nil {
		return nil, false, err
	}
	if err := k.saveSeed(id.SeedBase64()); err != nil {
		return nil, false, err
	}
	return id, true, nil
}

func (k *KeyStore) fallbackKeyPath() string {
	return filepath.Join(k.configDir, "identity.key")
}

func (k *KeyStore) loadSeed() (string, error) {
	seed, err := keyring.Get(keyringService, keyringAccount)
	if err == nil {
		seed = strings.TrimSpace(seed)
		if seed == "" {
			return "", errors.New("empty identity seed in keyring")
		}
		return seed, nil
	}
	if !secretServiceUnavailable(err) {
		return "", err
	}
	return k.readFallbackSeed()
}

func (k *KeyStore) readFallbackSeed() (string, error) {
	raw, err := os.ReadFile(k.fallbackKeyPath())
	if err != nil {
		return "", err
	}
	seed := strings.TrimSpace(string(raw))
	if seed == "" {
		return "", errors.New("empty fallback identity seed")
	}
	return seed, nil
}

func (k *KeyStore) saveSeed(seedB64 string) error {
	err := keyring.Set(keyringService, keyringAccount, seedB64)
	if err == nil {
		k.logger.Info("identity seed stored in Secret Service")
		return nil
	}
	if !secretServiceUnavailable(err) {
		return fmt.Errorf("store identity seed: %w", err)
	}
	k.logger.Warn("Secret Service unavailable, falling back to 0600 key file", "err", err)
	if err := os.MkdirAll(k.configDir, 0o700); err != nil {
		return fmt.Errorf("create config dir: %w", err)
	}
	path := k.fallbackKeyPath()
	if err := os.WriteFile(path, []byte(seedB64+"\n"), 0o600); err != nil {
		return fmt.Errorf("write fallback identity key: %w", err)
	}
	if err := os.Chmod(path, 0o600); err != nil {
		return fmt.Errorf("chmod fallback identity key: %w", err)
	}
	return nil
}

// secretServiceUnavailable 只在会话总线或 org.freedesktop.secrets 不可用时为真。
// 条目不存在、权限拒绝或数据过大不得降级成明文文件。
func secretServiceUnavailable(err error) bool {
	if err == nil || errors.Is(err, keyring.ErrNotFound) || errors.Is(err, keyring.ErrSetDataTooBig) {
		return false
	}
	if errors.Is(err, keyring.ErrUnsupportedPlatform) {
		return true
	}
	// 没有会话总线时 godbus 会尝试 dbus-launch；可执行文件不存在等于服务起不来。
	var execErr *exec.Error
	if errors.As(err, &execErr) && errors.Is(execErr.Err, exec.ErrNotFound) {
		return true
	}
	var dbusErr dbus.Error
	if errors.As(err, &dbusErr) {
		switch dbusErr.Name {
		case "org.freedesktop.DBus.Error.ServiceUnknown",
			"org.freedesktop.DBus.Error.NameHasNoOwner",
			"org.freedesktop.DBus.Error.Spawn.ExecFailed",
			"org.freedesktop.DBus.Error.Spawn.ChildExited",
			"org.freedesktop.DBus.Error.Spawn.ChildSignaled",
			"org.freedesktop.DBus.Error.Spawn.Failed",
			"org.freedesktop.DBus.Error.NoServer",
			"org.freedesktop.DBus.Error.Disconnected",
			"org.freedesktop.DBus.Error.FileNotFound":
			return true
		default:
			return false
		}
	}
	msg := err.Error()
	switch {
	case strings.Contains(msg, "couldn't determine address of session bus"):
		return true
	case strings.Contains(msg, "dbus-launch") && strings.Contains(msg, "executable file not found"):
		return true
	case strings.Contains(msg, "org.freedesktop.secrets"):
		return true
	case strings.Contains(msg, "dbus") && strings.Contains(msg, "no such file or directory"):
		return true
	case strings.Contains(msg, "dbus") && strings.Contains(msg, "connection refused"):
		return true
	default:
		return false
	}
}
