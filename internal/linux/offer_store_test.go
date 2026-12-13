package linux

import (
	"bytes"
	"os"
	"path/filepath"
	"testing"
	"time"

	"github.com/iceunlim/macbridge/internal/protocol"
)

func TestOfferStoreKeepsThreeAndDropsExpired(t *testing.T) {
	dir := t.TempDir()
	store := NewOfferStore(dir)
	start := time.Unix(1_700_000_000, 0)
	clock := start
	store.now = func() time.Time { return clock }

	put := func(id string, n int) {
		t.Helper()
		body := bytes.Repeat([]byte(id), n)
		err := store.Put(protocol.ClipOffer{
			OfferID:   id,
			ExpiresAt: clock.Add(time.Minute).Unix(),
			Size:      int64(len(body)),
		}, body)
		if err != nil {
			t.Fatal(err)
		}
	}
	put("a", 8)
	put("b", 8)
	put("c", 8)
	put("d", 8)
	if _, err := readOffer(store, "a"); err == nil {
		t.Fatal("oldest offer should be evicted once four are stored")
	}
	for _, id := range []string{"b", "c", "d"} {
		got, err := readOffer(store, id)
		if err != nil || string(got) != repeatID(id, 8) {
			t.Fatalf("offer %s: %v %q", id, err, got)
		}
	}

	clock = start.Add(2 * time.Minute)
	if _, err := readOffer(store, "d"); err == nil {
		t.Fatal("expired offer must not stream")
	}
}

func TestOfferStoreStreamsDiskBackedChunks(t *testing.T) {
	dir := t.TempDir()
	store := NewOfferStore(dir)
	size := protocol.LazyPullThreshold + 25
	body := bytes.Repeat([]byte{0x3c}, size)
	err := store.Put(protocol.ClipOffer{OfferID: "big", ExpiresAt: time.Now().Add(time.Minute).Unix()}, body)
	if err != nil {
		t.Fatal(err)
	}
	entries, err := os.ReadDir(dir)
	if err != nil || len(entries) != 1 {
		t.Fatalf("large offer should spill one file, entries=%v err=%v", entries, err)
	}
	if filepath.Dir(entries[0].Name()) != "." {
		t.Fatal("unexpected path")
	}
	var got []byte
	var seqs []uint32
	var eofs []bool
	err = store.Stream("big", func(seq uint32, chunk []byte, eof bool, total int64) error {
		if total != int64(size) {
			t.Fatalf("total %d", total)
		}
		got = append(got, chunk...)
		seqs = append(seqs, seq)
		eofs = append(eofs, eof)
		if !eof && len(chunk) != protocol.ClipChunkSize {
			t.Fatalf("full chunk length %d", len(chunk))
		}
		return nil
	})
	if err != nil {
		t.Fatal(err)
	}
	if !bytes.Equal(got, body) {
		t.Fatalf("streamed %d bytes, want %d", len(got), len(body))
	}
	if len(seqs) < 2 || seqs[0] != 0 || eofs[0] || !eofs[len(eofs)-1] {
		t.Fatalf("seqs=%v eofs=%v", seqs, eofs)
	}
	for i := 0; i < len(eofs)-1; i++ {
		if eofs[i] || seqs[i] != uint32(i) {
			t.Fatalf("chunk %d eof=%v seq=%d", i, eofs[i], seqs[i])
		}
	}
}

func readOffer(store *OfferStore, id string) ([]byte, error) {
	var got []byte
	err := store.Stream(id, func(_ uint32, chunk []byte, _ bool, _ int64) error {
		got = append(got, chunk...)
		return nil
	})
	return got, err
}

func repeatID(id string, n int) string {
	out := ""
	for i := 0; i < n; i++ {
		out += id
	}
	return out
}
