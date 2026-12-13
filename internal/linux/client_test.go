package linux

import (
	"testing"
	"time"

	"github.com/iceunlim/macbridge/internal/protocol"
)

func TestRelaySyncEnabledFollowsFlagOrURL(t *testing.T) {
	off := false
	on := true
	if !(ClientConfig{RelayURL: "wss://relay.example/ws"}).RelaySyncEnabled() {
		t.Fatal("a legacy config with a relay URL must enable relay")
	}
	if (ClientConfig{RelayURL: "  "}).RelaySyncEnabled() {
		t.Fatal("blank relay URL must stay on LAN only")
	}
	if (ClientConfig{RelayURL: "wss://relay.example/ws", RelayEnabled: &off}).RelaySyncEnabled() {
		t.Fatal("explicit false must win over a stored URL")
	}
	if !(ClientConfig{RelayEnabled: &on}).RelaySyncEnabled() {
		t.Fatal("explicit true must enable relay")
	}
}

func TestLegacyConfigBecomesOneTrustedMac(t *testing.T) {
	mac, err := protocol.GenerateIdentityKey()
	if err != nil {
		t.Fatal(err)
	}
	cfg := ClientConfig{
		PairID:      "home",
		PeerPubB64:  mac.PublicBase64(),
		LANPeerAddr: "192.168.1.20:51234",
	}
	got := cfg.EffectiveTrustedMacs()
	if len(got) != 1 {
		t.Fatalf("trusted = %+v", got)
	}
	if got[0].DeviceID != mac.DeviceID() || got[0].PairID != "home" || got[0].PubB64 != mac.PublicBase64() {
		t.Fatalf("derived peer = %+v", got[0])
	}
	if got[0].ManualAddr != "192.168.1.20:51234" {
		t.Fatalf("manual addr = %q", got[0].ManualAddr)
	}
}

func TestExplicitTrustedMacsHideLegacyPeer(t *testing.T) {
	mac, err := protocol.GenerateIdentityKey()
	if err != nil {
		t.Fatal(err)
	}
	other, err := protocol.GenerateIdentityKey()
	if err != nil {
		t.Fatal(err)
	}
	cfg := ClientConfig{
		PairID:     "home",
		PeerPubB64: mac.PublicBase64(),
		TrustedMacs: []TrustedPeer{{
			DeviceID: other.DeviceID(),
			PairID:   "office",
			PubB64:   other.PublicBase64(),
			Name:     "office-mac",
		}},
	}
	got := cfg.EffectiveTrustedMacs()
	if len(got) != 1 || got[0].DeviceID != other.DeviceID() || got[0].PairID != "office" {
		t.Fatalf("explicit list must win, got %+v", got)
	}
}

func TestUpsertKeepsTheOriginalMacWhenAddingAnother(t *testing.T) {
	home, err := protocol.GenerateIdentityKey()
	if err != nil {
		t.Fatal(err)
	}
	office, err := protocol.GenerateIdentityKey()
	if err != nil {
		t.Fatal(err)
	}
	cfg := ClientConfig{PairID: "home", PeerPubB64: home.PublicBase64()}
	cfg.UpsertTrustedMac(TrustedPeer{
		DeviceID: office.DeviceID(),
		PairID:   "office",
		Name:     "work",
		PubB64:   office.PublicBase64(),
	})
	got := cfg.EffectiveTrustedMacs()
	if len(got) != 2 {
		t.Fatalf("trusted = %+v", got)
	}
	if got[0].DeviceID != home.DeviceID() || got[1].DeviceID != office.DeviceID() {
		t.Fatalf("order = %+v", got)
	}
	if cfg.PeerPubB64 != home.PublicBase64() || cfg.PairID != "home" {
		t.Fatalf("legacy relay peer changed: pair=%s pub=%s", cfg.PairID, cfg.PeerPubB64)
	}
}

func TestRemoveLastTrustedMacClearsLegacyKey(t *testing.T) {
	mac, err := protocol.GenerateIdentityKey()
	if err != nil {
		t.Fatal(err)
	}
	cfg := ClientConfig{PairID: "home", PeerPubB64: mac.PublicBase64(), RelayURL: "wss://relay.example/ws"}
	cfg.RemoveTrustedMac(mac.DeviceID())
	if cfg.PeerPubB64 != "" || len(cfg.EffectiveTrustedMacs()) != 0 {
		t.Fatalf("still trusted: pub=%q list=%+v", cfg.PeerPubB64, cfg.EffectiveTrustedMacs())
	}
	if cfg.RelayURL != "wss://relay.example/ws" || cfg.PairID != "home" {
		t.Fatalf("unrelated config changed: %+v", cfg)
	}
}

func TestClipboardGuardLoopPrevention(t *testing.T) {
	g := NewClipboardGuard(80 * time.Millisecond)

	if g.ShouldIgnoreLocalChange("hash-a") {
		t.Fatal("unmarked hash should not be ignored")
	}

	g.MarkInjected("hash-a")
	if !g.ShouldIgnoreLocalChange("hash-a") {
		t.Fatal("recently injected hash must be ignored to prevent loop")
	}
	if g.ShouldIgnoreLocalChange("hash-b") {
		t.Fatal("different hash must not be ignored")
	}

	time.Sleep(100 * time.Millisecond)
	if g.ShouldIgnoreLocalChange("hash-a") {
		t.Fatal("expired hash should no longer be ignored")
	}
}
