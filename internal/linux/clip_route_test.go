package linux

import (
	"testing"

	"github.com/iceunlim/macbridge/internal/protocol"
)

func TestClipTransferModeIsEagerOrDrop(t *testing.T) {
	relay := int64(10 * 1024 * 1024)
	lan := int64(50 * 1024 * 1024)
	frame := int64(protocol.MaxLANFrameBytes - 1024*1024)

	if ClipTransferMode(relay, false, relay, lan) != "eager" {
		t.Fatal("within relay cap must eager-push")
	}
	if ClipTransferMode(relay+1, false, relay, lan) != "drop" {
		t.Fatal("over relay cap must drop")
	}
	if ClipTransferMode(lan, true, relay, lan) != "eager" {
		t.Fatal("within LAN cap must eager-push")
	}
	if ClipTransferMode(lan+1, true, relay, lan) != "drop" {
		t.Fatal("over LAN cap must drop")
	}
	if ClipTransferMode(frame, true, relay, 80*1024*1024) != "eager" {
		t.Fatal("a body that fills the single frame must still be eager")
	}
	if ClipTransferMode(frame+1, true, relay, 80*1024*1024) != "drop" {
		t.Fatal("a body past the single frame must drop even when the LAN cap is higher")
	}
	if ClipTransferMode(0, true, relay, lan) != "drop" {
		t.Fatal("empty content must drop")
	}
}

func TestExtractCapFollowsRouteAndFrame(t *testing.T) {
	relay := int64(1024)
	lan := int64(4096)
	if ExtractCap(false, relay, lan) != relay {
		t.Fatal("without LAN, extraction stays at the relay cap")
	}
	if ExtractCap(true, relay, lan) != lan {
		t.Fatal("on LAN, extraction uses the LAN cap")
	}
	if ExtractCap(true, relay, 80*1024*1024) != int64(protocol.MaxLANFrameBytes-1024*1024) {
		t.Fatal("extraction must not exceed one LAN frame body")
	}
	if RouteCap(true, relay, 0) != int64(protocol.DefaultLANMaxClipBytes) {
		t.Fatal("non-positive lan cap must fall back to the protocol default")
	}
}
