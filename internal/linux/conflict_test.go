package linux

import "testing"

func TestMatchClipboardExtensionsFindsKnownIDsOnly(t *testing.T) {
	out := "['apps-menu@gnome-shell-extensions.gcampax.github.com', 'clipboard-indicator@tudmotu.com', 'pano@elhan.io']"
	got := MatchClipboardExtensions(out)
	if len(got) != 2 || got[0] != "clipboard-indicator@tudmotu.com" || got[1] != "pano@elhan.io" {
		t.Fatalf("matches = %#v", got)
	}
	if len(MatchClipboardExtensions("['clipboard-indicator@tudmotu.com.fork']")) != 0 {
		t.Fatal("a longer id must not match as a prefix")
	}
	if len(MatchClipboardExtensions("@as []")) != 0 {
		t.Fatal("empty extension list must not match")
	}
}
