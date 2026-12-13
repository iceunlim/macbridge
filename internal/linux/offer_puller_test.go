package linux

import (
	"bytes"
	"os"
	"path/filepath"
	"sync"
	"testing"
	"time"

	"github.com/iceunlim/macbridge/internal/protocol"
)

func TestOfferPullerReassemblesChunksFromAnotherGoroutine(t *testing.T) {
	body := bytes.Repeat([]byte("clip"), 20_000)
	offer := protocol.ClipOffer{
		OfferID: "p1",
		Kind:    protocol.ClipKindText,
		MIME:    protocol.MIMEClipboardPlain,
		Size:    int64(len(body)),
		SHA256:  protocol.SHA256Hex(body),
	}
	puller := NewOfferPuller(func() int64 { return 8 * 1024 * 1024 })
	puller.timeout = 3 * time.Second
	started := make(chan struct{})
	var once sync.Once
	go func() {
		<-started
		feedChunks(puller, offer.OfferID, body)
	}()
	got, err := puller.Begin(offer, func() error {
		once.Do(func() { close(started) })
		return nil
	})
	if err != nil {
		t.Fatal(err)
	}
	if !bytes.Equal(got, body) {
		t.Fatalf("reassembled %d bytes, want %d", len(got), len(body))
	}
}

func TestOfferPullerChecksFileHashAfterExtract(t *testing.T) {
	dir := t.TempDir()
	path := filepath.Join(dir, "note.txt")
	if err := os.WriteFile(path, []byte("hello-file"), 0o600); err != nil {
		t.Fatal(err)
	}
	tarBytes, names, sum, err := PackClipboardFiles([]string{path}, 1024*1024)
	if err != nil {
		t.Fatal(err)
	}
	offer := protocol.ClipOffer{
		OfferID:   "files",
		Kind:      protocol.ClipKindFiles,
		MIME:      protocol.MIMEClipboardFiles,
		Size:      int64(len(tarBytes)),
		SHA256:    sum,
		FileNames: names,
	}
	puller := NewOfferPuller(func() int64 { return 1024 * 1024 })
	got, err := puller.Begin(offer, func() error {
		feedChunks(puller, offer.OfferID, tarBytes)
		return nil
	})
	if err != nil {
		t.Fatal(err)
	}
	if !bytes.Equal(got, tarBytes) {
		t.Fatal("file offer bytes changed")
	}

	bad := offer
	bad.OfferID = "files-bad"
	bad.SHA256 = protocol.SHA256Hex(tarBytes)
	if _, err := puller.Begin(bad, func() error {
		feedChunks(puller, bad.OfferID, tarBytes)
		return nil
	}); err == nil {
		t.Fatal("file offer must fail when the hash is of the tar bytes instead of the file contents")
	}
}

func TestOfferPullerTimesOutAndJoinsInflight(t *testing.T) {
	puller := NewOfferPuller(func() int64 { return 1024 })
	puller.timeout = 150 * time.Millisecond
	offer := protocol.ClipOffer{
		OfferID: "slow",
		Kind:    protocol.ClipKindText,
		MIME:    protocol.MIMEClipboardPlain,
		Size:    4,
		SHA256:  protocol.SHA256Hex([]byte("abcd")),
	}
	if _, err := puller.Begin(offer, func() error { return nil }); err == nil {
		t.Fatal("missing chunks must time out")
	}

	body := []byte("abcd")
	live := protocol.ClipOffer{
		OfferID: "join",
		Kind:    protocol.ClipKindText,
		MIME:    protocol.MIMEClipboardPlain,
		Size:    int64(len(body)),
		SHA256:  protocol.SHA256Hex(body),
	}
	puller.timeout = 3 * time.Second
	starts := 0
	var mu sync.Mutex
	release := make(chan struct{})
	var wg sync.WaitGroup
	wg.Add(2)
	var first, second []byte
	var err1, err2 error
	go func() {
		defer wg.Done()
		first, err1 = puller.Begin(live, func() error {
			mu.Lock()
			starts++
			mu.Unlock()
			<-release
			return nil
		})
	}()
	time.Sleep(30 * time.Millisecond)
	go func() {
		defer wg.Done()
		second, err2 = puller.Begin(live, func() error {
			mu.Lock()
			starts++
			mu.Unlock()
			return nil
		})
	}()
	time.Sleep(30 * time.Millisecond)
	close(release)
	feedChunks(puller, live.OfferID, body)
	wg.Wait()
	mu.Lock()
	gotStarts := starts
	mu.Unlock()
	if gotStarts != 1 {
		t.Fatalf("start calls = %d, want 1", gotStarts)
	}
	if err1 != nil || err2 != nil || !bytes.Equal(first, body) || !bytes.Equal(second, body) {
		t.Fatalf("join results %q %v / %q %v", first, err1, second, err2)
	}
}

func TestOfferPullerRejectsOverCap(t *testing.T) {
	puller := NewOfferPuller(func() int64 { return 8 })
	offer := protocol.ClipOffer{
		OfferID: "big",
		Kind:    protocol.ClipKindText,
		MIME:    protocol.MIMEClipboardPlain,
		Size:    32,
		SHA256:  protocol.SHA256Hex(bytes.Repeat([]byte{1}, 32)),
	}
	if _, err := puller.Begin(offer, func() error { return nil }); err == nil {
		t.Fatal("offer larger than the cap must fail before pulling")
	}
}

func feedChunks(puller *OfferPuller, id string, body []byte) {
	var seq uint32
	for off := 0; off < len(body); {
		end := off + protocol.ClipChunkSize
		if end > len(body) {
			end = len(body)
		}
		puller.AcceptChunk(&protocol.ClipChunk{
			OfferID:   id,
			Seq:       seq,
			TotalSize: int64(len(body)),
			EOF:       end == len(body),
		}, body[off:end])
		off = end
		seq++
	}
}
