package linux

import (
	"testing"

	"github.com/iceunlim/macbridge/internal/protocol"
)

func TestClipTransferModeMatchesRelayAndLANRules(t *testing.T) {
	relay := int64(10 * 1024 * 1024)
	lan := int64(50 * 1024 * 1024)

	// 中继：上限内直接同步，超限丢弃（不走公网 Lazy Pull）。
	if ClipTransferMode(relay, false, relay, lan) != "eager" {
		t.Fatal("within relay direct cap must eager-push")
	}
	if ClipTransferMode(relay+1, false, relay, lan) != "drop" {
		t.Fatal("over relay direct cap must drop when not on LAN")
	}

	// 局域网：上限内直接同步，超限走不设总上限的 Lazy Pull。
	if ClipTransferMode(lan, true, relay, lan) != "eager" {
		t.Fatal("within LAN direct cap must eager-push")
	}
	if ClipTransferMode(lan+1, true, relay, lan) != "offer" {
		t.Fatal("over LAN direct cap must use Lazy Pull")
	}
	if ClipTransferMode(5*1024*1024*1024, true, relay, lan) != "offer" {
		t.Fatal("LAN Lazy Pull must not enforce an upper total cap")
	}
	if ClipTransferMode(0, true, relay, lan) != "drop" {
		t.Fatal("empty content must drop")
	}
}

func TestExtractCapIsUnboundedOnLANAndBoundedOnRelay(t *testing.T) {
	relay := int64(1024)
	lan := int64(4096)
	if ExtractCap(false, relay, lan) != relay {
		t.Fatal("without LAN, extraction stays at the relay cap")
	}
	if ExtractCap(true, relay, lan) != protocol.NoClipLimit {
		t.Fatal("with LAN, extraction must be unbounded for Lazy Pull")
	}
	if RouteCap(true, relay, 0) != int64(protocol.DefaultLANMaxClipBytes) {
		t.Fatal("non-positive lan cap must fall back to the protocol default")
	}
}
