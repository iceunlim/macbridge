package linux

import (
	"crypto/rand"
	"encoding/hex"
	"errors"
	"io"
	"os"
	"path/filepath"
	"sync"
	"time"

	"github.com/iceunlim/macbridge/internal/protocol"
)

const (
	offerKeep = 3
	offerTTL  = 5 * time.Minute
)

var ErrOfferMissing = errors.New("clipboard offer missing or expired")

type offerItem struct {
	id      string
	expires time.Time
	size    int64
	mem     []byte
	path    string
	readers int
	dead    bool
}

// OfferStore 保留最近 3 条本机发出的懒拉取内容，5 分钟后失效。
// 大于懒拉取阈值的正文写到磁盘，避免大图和大文件常驻内存。
type OfferStore struct {
	dir   string
	now   func() time.Time
	ttl   time.Duration
	keep  int
	mu    sync.Mutex
	items []*offerItem
}

func NewOfferStore(dir string) *OfferStore {
	if dir == "" {
		dir = filepath.Join(os.TempDir(), "macbridge-offers")
	}
	return &OfferStore{
		dir:  dir,
		now:  time.Now,
		ttl:  offerTTL,
		keep: offerKeep,
	}
}

func (s *OfferStore) lock() {
	s.mu.Lock()
}

func (s *OfferStore) unlock() {
	s.mu.Unlock()
}

// Put 保存一份待拉取的正文。调用方仍可继续使用 body。
func (s *OfferStore) Put(offer protocol.ClipOffer, body []byte) error {
	if offer.OfferID == "" {
		return errors.New("offer id required")
	}
	item := &offerItem{
		id:      offer.OfferID,
		expires: time.Unix(offer.ExpiresAt, 0),
		size:    int64(len(body)),
	}
	if item.expires.IsZero() || offer.ExpiresAt == 0 {
		item.expires = s.now().Add(s.ttl)
	}
	if len(body) > protocol.LazyPullThreshold {
		if err := os.MkdirAll(s.dir, 0o700); err != nil {
			return err
		}
		name := make([]byte, 16)
		if _, err := rand.Read(name); err != nil {
			return err
		}
		path := filepath.Join(s.dir, hex.EncodeToString(name))
		if err := os.WriteFile(path, body, 0o600); err != nil {
			return err
		}
		item.path = path
	} else {
		item.mem = append([]byte(nil), body...)
	}
	s.lock()
	defer s.unlock()
	s.dropIDLocked(offer.OfferID)
	s.pruneLocked()
	s.items = append(s.items, item)
	for len(s.items) > s.keep {
		s.killLocked(s.items[0])
		s.items = s.items[1:]
	}
	return nil
}

// Stream 按 64 KiB 顺序吐出正文。最后一片 eof 为 true。缺失或过期返回 ErrOfferMissing。
func (s *OfferStore) Stream(id string, emit func(seq uint32, chunk []byte, eof bool, total int64) error) error {
	s.lock()
	s.pruneLocked()
	item := s.findLocked(id)
	if item == nil {
		s.unlock()
		return ErrOfferMissing
	}
	item.readers++
	mem := item.mem
	path := item.path
	total := item.size
	s.unlock()

	defer func() {
		s.lock()
		item.readers--
		if item.dead && item.readers == 0 {
			s.removeFile(item)
		}
		s.unlock()
	}()

	if mem != nil {
		return emitChunks(mem, total, emit)
	}
	f, err := os.Open(path)
	if err != nil {
		return ErrOfferMissing
	}
	defer f.Close()
	return emitFile(f, total, emit)
}

func (s *OfferStore) findLocked(id string) *offerItem {
	for _, item := range s.items {
		if item.id == id && !item.dead {
			return item
		}
	}
	return nil
}

func (s *OfferStore) dropIDLocked(id string) {
	kept := s.items[:0]
	for _, item := range s.items {
		if item.id == id {
			s.killLocked(item)
			continue
		}
		kept = append(kept, item)
	}
	s.items = kept
}

func (s *OfferStore) pruneLocked() {
	now := s.now()
	kept := s.items[:0]
	for _, item := range s.items {
		if !item.expires.After(now) {
			s.killLocked(item)
			continue
		}
		kept = append(kept, item)
	}
	s.items = kept
}

func (s *OfferStore) killLocked(item *offerItem) {
	item.dead = true
	if item.readers == 0 {
		s.removeFile(item)
	}
}

func (s *OfferStore) removeFile(item *offerItem) {
	if item.path != "" {
		_ = os.Remove(item.path)
		item.path = ""
	}
	item.mem = nil
}

func emitChunks(data []byte, total int64, emit func(seq uint32, chunk []byte, eof bool, total int64) error) error {
	if total == 0 {
		total = int64(len(data))
	}
	if len(data) == 0 {
		return emit(0, nil, true, total)
	}
	var seq uint32
	for off := 0; off < len(data); {
		end := off + protocol.ClipChunkSize
		if end > len(data) {
			end = len(data)
		}
		chunk := append([]byte(nil), data[off:end]...)
		off = end
		if err := emit(seq, chunk, off == len(data), total); err != nil {
			return err
		}
		seq++
	}
	return nil
}

func emitFile(r io.Reader, total int64, emit func(seq uint32, chunk []byte, eof bool, total int64) error) error {
	buf := make([]byte, protocol.ClipChunkSize)
	var seq uint32
	var pending []byte
	for {
		n, err := r.Read(buf)
		if n > 0 {
			if pending != nil {
				if e := emit(seq, pending, false, total); e != nil {
					return e
				}
				seq++
			}
			pending = append([]byte(nil), buf[:n]...)
		}
		if errors.Is(err, io.EOF) {
			if pending == nil {
				return emit(seq, nil, true, total)
			}
			return emit(seq, pending, true, total)
		}
		if err != nil {
			return err
		}
	}
}
