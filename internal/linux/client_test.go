package linux

import (
	"testing"
	"time"
)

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
