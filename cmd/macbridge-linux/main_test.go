package main

import (
	"os"
	"path/filepath"
	"testing"

	"github.com/iceunlim/macbridge/internal/linux"
)

func TestMissingConfigStartsUnpaired(t *testing.T) {
	cfg, err := loadRunConfig(filepath.Join(t.TempDir(), "config.json"))
	if err != nil {
		t.Fatal(err)
	}
	if cfg.PairID != "default" || cfg.PeerPubB64 != "" || len(cfg.EffectiveTrustedMacs()) != 0 {
		t.Fatalf("unpaired config = %+v", cfg)
	}
}

func TestFirstSettingsWriteCreatesPrivateConfig(t *testing.T) {
	path := filepath.Join(t.TempDir(), "macbridge", "config.json")
	if err := updateClientConfig(path, func(c *linux.ClientConfig) {
		c.RelayURL = "wss://relay.example/ws"
	}); err != nil {
		t.Fatal(err)
	}
	info, err := os.Stat(path)
	if err != nil {
		t.Fatal(err)
	}
	if info.Mode().Perm() != 0o600 {
		t.Fatalf("config mode = %o", info.Mode().Perm())
	}
	dirInfo, err := os.Stat(filepath.Dir(path))
	if err != nil {
		t.Fatal(err)
	}
	if dirInfo.Mode().Perm() != 0o700 {
		t.Fatalf("dir mode = %o", dirInfo.Mode().Perm())
	}
	cfg, err := loadRunConfig(path)
	if err != nil {
		t.Fatal(err)
	}
	if cfg.PairID != "default" || cfg.RelayURL != "wss://relay.example/ws" {
		t.Fatalf("saved = %+v", cfg)
	}
}
