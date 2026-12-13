package linux

import (
	"bytes"
	"testing"
	"time"

	"github.com/iceunlim/macbridge/internal/protocol"
)

func TestEarlyPullWarnsOnlyInsideHalfSecond(t *testing.T) {
	svc := NewClipService(t.TempDir())
	start := time.Unix(1_700_000_000, 0)
	clock := start
	svc.now = func() time.Time { return clock }
	svc.conflicts = func() []string { return []string{"pano@elhan.io"} }
	var seen []string
	svc.WarnEarly = func(_ string, hits []string) {
		seen = append([]string{}, hits...)
	}
	svc.TakeOffer(protocol.ClipOffer{OfferID: "o1", Kind: protocol.ClipKindText, MIME: protocol.MIMEClipboardPlain})
	early, hits := svc.NoteEarlyPull("o1")
	if !early || len(hits) != 1 || hits[0] != "pano@elhan.io" || len(seen) != 1 {
		t.Fatalf("early=%v hits=%v seen=%v", early, hits, seen)
	}
	clock = start.Add(600 * time.Millisecond)
	early, hits = svc.NoteEarlyPull("o1")
	if early || hits != nil || len(seen) != 1 {
		t.Fatalf("late early=%v hits=%v seen=%d", early, hits, len(seen))
	}
}

func TestPublishOffersOnlyOverLANDirectLimit(t *testing.T) {
	svc := NewClipService(t.TempDir())
	var sent []*protocol.Payload
	var bodies [][]byte
	send := func(p *protocol.Payload, body []byte) error {
		sent = append(sent, p)
		bodies = append(bodies, append([]byte(nil), body...))
		return nil
	}
	small := bytes.Repeat([]byte("a"), 1024)
	clip := &protocol.ClipboardSync{OriginDeviceID: "linux", MIME: protocol.MIMEClipboardPlain, SHA256: protocol.SHA256Hex(small)}
	// 中继上限内直接同步（即使大于 256 KiB 也直接同步）
	medium := bytes.Repeat([]byte("m"), protocol.LazyPullThreshold+8)
	clip.SHA256 = protocol.SHA256Hex(medium)
	if err := svc.Publish("linux", clip, medium, false, int64(len(medium)), 4096, true, send); err != nil {
		t.Fatal(err)
	}
	// 超过中继上限且不在局域网 -> 丢弃
	if err := svc.Publish("linux", clip, medium, false, int64(len(medium))-1, 4096, true, send); err == nil {
		t.Fatal("over relay cap must drop when LAN is down")
	}
	// 局域网上超过局域网直接同步上限 -> Lazy Pull
	large := bytes.Repeat([]byte("b"), 4096+8)
	clip.SHA256 = protocol.SHA256Hex(large)
	if err := svc.Publish("linux", clip, large, true, 1024, 4096, true, send); err != nil {
		t.Fatal(err)
	}
	_ = small
	if len(sent) != 2 || sent[0].Type != protocol.MsgTypeClipboard || sent[1].Type != protocol.MsgTypeClipOffer {
		t.Fatalf("sent types = %s %s", sent[0].Type, sent[1].Type)
	}
	if !bytes.Equal(bodies[0], medium) || len(bodies[1]) != 0 || sent[1].ClipOffer == nil || !sent[1].ClipOffer.Transient {
		t.Fatal("offer must not inline the body")
	}
	if err := svc.Serve(sent[1].ClipOffer.OfferID, send); err != nil {
		t.Fatal(err)
	}
	var got []byte
	for _, p := range sent[2:] {
		if p.Type != protocol.MsgTypeClipChunk {
			t.Fatalf("serve type %s", p.Type)
		}
	}
	for i := 2; i < len(sent); i++ {
		got = append(got, bodies[i]...)
		if i == len(sent)-1 && (sent[i].ClipChunk == nil || !sent[i].ClipChunk.EOF) {
			t.Fatal("last served chunk must set eof")
		}
	}
	if !bytes.Equal(got, large) {
		t.Fatalf("served %d bytes, want %d", len(got), len(large))
	}
}
