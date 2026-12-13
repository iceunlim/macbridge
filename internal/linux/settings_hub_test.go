package linux

import (
	"testing"

	"github.com/iceunlim/macbridge/internal/protocol"
)

func TestMasterAllowsDefaultsTrueBeforeSync(t *testing.T) {
	var hub SettingsHub
	clip, sms, calls, focus := hub.MasterAllows()
	if !clip || !sms || !calls || !focus {
		t.Fatalf("before master sync, want all true, got clip=%v sms=%v calls=%v focus=%v", clip, sms, calls, focus)
	}
	if _, ok := hub.Current(); ok {
		t.Fatal("Current() should be false before master sync")
	}
}

func TestApplyMasterStoresMasterSwitchesAndRules(t *testing.T) {
	var hub SettingsHub
	master := protocol.SharedSettings{
		EnableClipboard: false,
		EnableSMS:       true,
		EnableCalls:     false,
		EnableFocus:     true,
		MaxClipBytes:    2048,
		OTPPatterns:     []string{`码([0-9]{6})`},
	}
	hub.ApplyMaster(master)

	clip, sms, calls, focus := hub.MasterAllows()
	if clip || !sms || calls || !focus {
		t.Fatalf("MasterAllows = (%v,%v,%v,%v), want (false,true,false,true)", clip, sms, calls, focus)
	}
	got, ok := hub.Current()
	if !ok || got.MaxClipBytes != 2048 || len(got.OTPPatterns) != 1 {
		t.Fatalf("Current() = %+v ok=%v", got, ok)
	}
}

func TestClientConfigLocalSwitchDefaults(t *testing.T) {
	var cfg ClientConfig
	if !cfg.ClipboardSyncEnabled() || !cfg.SMSSyncEnabled() || !cfg.CallsSyncEnabled() || !cfg.FocusSyncEnabled() {
		t.Fatal("omitted local sync switches should default to true")
	}
	off := false
	cfg.SyncClipboard = &off
	cfg.SyncFocus = &off
	if cfg.ClipboardSyncEnabled() || cfg.FocusSyncEnabled() {
		t.Fatal("explicit false switches should stay false")
	}
	if !cfg.SMSSyncEnabled() || !cfg.CallsSyncEnabled() {
		t.Fatal("untouched switches should remain true")
	}
}
