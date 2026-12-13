package linux

import (
	"testing"

	"github.com/iceunlim/macbridge/internal/protocol"
)

func TestClipTransferModeUsesThresholdAndCap(t *testing.T) {
	relay := int64(protocol.MaxClipboardBytes)
	lan := int64(protocol.DefaultLANMaxClipBytes)
	if ClipTransferMode(int64(protocol.LazyPullThreshold), relay) != "eager" {
		t.Fatal("256 KiB must stay on the eager path")
	}
	if ClipTransferMode(int64(protocol.LazyPullThreshold)+1, relay) != "offer" {
		t.Fatal("just over 256 KiB must be an offer when it still fits the relay cap")
	}
	if ClipTransferMode(relay+1, relay) != "drop" {
		t.Fatal("over relay cap must drop when the peer is not on LAN")
	}
	if ClipTransferMode(relay+1, lan) != "offer" {
		t.Fatal("content between the two caps is an offer on LAN")
	}
	if ClipTransferMode(0, relay) != "drop" {
		t.Fatal("empty content must drop")
	}
}

func TestExtractCapGrowsOnlyWhileLANIsUp(t *testing.T) {
	relay := int64(1024)
	lan := int64(4096)
	if ExtractCap(false, relay, lan) != relay {
		t.Fatal("without LAN, extraction stays at the relay cap")
	}
	if ExtractCap(true, relay, lan) != lan {
		t.Fatal("with LAN, extraction uses the larger cap")
	}
	if ExtractCap(true, lan, relay) != lan {
		t.Fatal("extraction uses the max of the two caps, not whichever is named LAN")
	}
	if RouteCap(true, relay, 0) != int64(protocol.DefaultLANMaxClipBytes) {
		t.Fatal("non-positive lan cap must fall back to the protocol default")
	}
}
