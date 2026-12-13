package linux

import (
	"os"
	"path/filepath"
	"testing"

	"github.com/iceunlim/macbridge/internal/protocol"
)

func TestSettingsHubKeepsLocalEditUntilMacEchoesIt(t *testing.T) {
	var hub SettingsHub
	local := protocol.SharedSettings{
		EnableClipboard: true,
		EnableSMS:       false,
		OTPPatterns:     []string{"码([0-9]{4})"},
	}
	hub.OnLocal(local)

	remote := protocol.SharedSettings{EnableClipboard: true, EnableSMS: true}
	apply, sendLocal := hub.OnMac(remote)
	if apply || !sendLocal {
		t.Fatalf("dirty local edit should be sent instead of applied, apply=%v send=%v", apply, sendLocal)
	}

	apply, sendLocal = hub.OnMac(local)
	if !apply || sendLocal {
		t.Fatalf("matching echo should apply and clear dirty, apply=%v send=%v", apply, sendLocal)
	}
}

func TestSettingsHubAppliesMacWhenNothingIsPending(t *testing.T) {
	var hub SettingsHub
	remote := protocol.SharedSettings{EnableCalls: true, MaxClipBytes: 1024}
	apply, sendLocal := hub.OnMac(remote)
	if !apply || sendLocal {
		t.Fatal("mac settings should apply when linux has no pending edit")
	}
	got, ok := hub.Current()
	if !ok || !got.EnableCalls || got.MaxClipBytes != 1024 {
		t.Fatalf("stored settings = %+v ok=%v", got, ok)
	}
}

func TestSettingsHubRestoresDirtyEditFromDisk(t *testing.T) {
	path := filepath.Join(t.TempDir(), "shared-settings.json")
	local := protocol.SharedSettings{
		EnableClipboard: false,
		EnableSMS:       true,
		EnableCalls:     true,
		MaxClipBytes:    4096,
		OTPPatterns:     []string{`码([0-9]{4})`},
	}
	var hub SettingsHub
	hub.OnLocal(local)
	hub.Save(path)

	info, err := os.Stat(path)
	if err != nil {
		t.Fatal(err)
	}
	if info.Mode().Perm() != 0o600 {
		t.Fatalf("shared settings mode = %o, want 0600", info.Mode().Perm())
	}

	var again SettingsHub
	again.Load(path)
	remote := protocol.SharedSettings{EnableClipboard: true, EnableSMS: true, EnableCalls: true}
	apply, sendLocal := again.OnMac(remote)
	if apply || !sendLocal {
		t.Fatalf("dirty edit should still be pending after restart, apply=%v send=%v", apply, sendLocal)
	}
	pending, ok := again.Pending()
	if !ok || pending.EnableClipboard || !pending.EnableSMS || pending.MaxClipBytes != 4096 {
		t.Fatalf("pending = %+v ok=%v", pending, ok)
	}
	if len(pending.OTPPatterns) != 1 || pending.OTPPatterns[0] != `码([0-9]{4})` {
		t.Fatalf("patterns were not restored: %#v", pending.OTPPatterns)
	}
}
