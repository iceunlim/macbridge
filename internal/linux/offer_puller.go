package linux

import (
	"bytes"
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"io"
	"os"
	"sync"
	"time"

	"github.com/iceunlim/macbridge/internal/protocol"
)

var errPullTimeout = errors.New("clipboard pull timed out")

// OfferPuller 把 clip_chunk 按序写入内存或临时文件，收齐后校验摘要。
// 文件类 offer 先安全解包，再比对规范化文件哈希，而不是 tar 字节本身。
type OfferPuller struct {
	mu       sync.Mutex
	pending  map[string]*pullState
	timeout  time.Duration
	maxBytes func() int64
}

type pullState struct {
	offer    protocol.ClipOffer
	buf      *bytes.Buffer
	file     *os.File
	path     string
	next     uint32
	got      int64
	data     []byte
	err      error
	done     chan struct{}
	finished bool
	writeMu  sync.Mutex
}

func NewOfferPuller(maxBytes func() int64) *OfferPuller {
	if maxBytes == nil {
		maxBytes = func() int64 { return protocol.MaxClipboardBytes }
	}
	return &OfferPuller{
		pending:  map[string]*pullState{},
		timeout:  20 * time.Second,
		maxBytes: maxBytes,
	}
}

// Begin 登记一次拉取并调用 start 发出 clip_pull。同一 offer 已在拉取时，后来的调用只等待，不再发第二次请求。
func (p *OfferPuller) Begin(offer protocol.ClipOffer, start func() error) ([]byte, error) {
	p.mu.Lock()
	if st, ok := p.pending[offer.OfferID]; ok {
		p.mu.Unlock()
		return p.wait(offer.OfferID, st)
	}
	limit := p.maxBytes()
	if limit > 0 && offer.Size > limit {
		p.mu.Unlock()
		return nil, ErrClipboardTooLarge
	}
	st, err := newPullState(offer)
	if err != nil {
		p.mu.Unlock()
		return nil, err
	}
	p.pending[offer.OfferID] = st
	p.mu.Unlock()
	if start != nil {
		if err := start(); err != nil {
			p.finish(offer.OfferID, st, nil, err)
			return nil, err
		}
	}
	return p.wait(offer.OfferID, st)
}

// AcceptChunk 在网络读循环里调用，不能再跳回会阻塞拉取的线程。
func (p *OfferPuller) AcceptChunk(chunk *protocol.ClipChunk, body []byte) {
	if chunk == nil {
		return
	}
	p.mu.Lock()
	st := p.pending[chunk.OfferID]
	limit := p.maxBytes()
	p.mu.Unlock()
	if st == nil {
		return
	}
	data, done, err := st.take(chunk, body, limit)
	if !done {
		return
	}
	if err == nil {
		err = verifyPulled(st.offer, data, limit)
	}
	if err != nil {
		p.finish(chunk.OfferID, st, nil, err)
		return
	}
	p.finish(chunk.OfferID, st, data, nil)
}

// Fail 用对端的 clip_pull_err 或本地超时结束等待。
func (p *OfferPuller) Fail(offerID, reason string) {
	p.mu.Lock()
	st := p.pending[offerID]
	p.mu.Unlock()
	if st == nil {
		return
	}
	if reason == "" {
		reason = "pull failed"
	}
	p.finish(offerID, st, nil, errors.New(reason))
}

func (p *OfferPuller) wait(id string, st *pullState) ([]byte, error) {
	timer := time.NewTimer(p.timeout)
	defer timer.Stop()
	select {
	case <-st.done:
		return append([]byte(nil), st.data...), st.err
	case <-timer.C:
		p.finish(id, st, nil, errPullTimeout)
		return nil, errPullTimeout
	}
}

func (p *OfferPuller) finish(id string, st *pullState, data []byte, err error) {
	st.writeMu.Lock()
	if st.finished {
		st.writeMu.Unlock()
		return
	}
	st.finished = true
	st.data = data
	st.err = err
	close(st.done)
	st.writeMu.Unlock()
	p.mu.Lock()
	if p.pending[id] == st {
		delete(p.pending, id)
	}
	p.mu.Unlock()
	st.cleanup()
}

func newPullState(offer protocol.ClipOffer) (*pullState, error) {
	st := &pullState{offer: offer, done: make(chan struct{})}
	if offer.Size > int64(protocol.LazyPullThreshold) {
		f, err := os.CreateTemp("", "macbridge-pull-*")
		if err != nil {
			return nil, err
		}
		st.file = f
		st.path = f.Name()
		return st, nil
	}
	st.buf = &bytes.Buffer{}
	return st, nil
}

func (st *pullState) take(chunk *protocol.ClipChunk, body []byte, limit int64) ([]byte, bool, error) {
	st.writeMu.Lock()
	defer st.writeMu.Unlock()
	if st.finished {
		return nil, false, nil
	}
	if chunk.Seq != st.next {
		return nil, true, errors.New("chunk sequence gap")
	}
	if limit > 0 && (chunk.TotalSize > limit || st.offer.Size > limit) {
		return nil, true, ErrClipboardTooLarge
	}
	if st.offer.Size > 0 && chunk.TotalSize != st.offer.Size {
		return nil, true, errors.New("chunk total does not match offer")
	}
	if (limit > 0 && st.got+int64(len(body)) > limit) || (chunk.TotalSize > 0 && st.got+int64(len(body)) > chunk.TotalSize) {
		return nil, true, ErrClipboardTooLarge
	}
	if err := st.write(body); err != nil {
		return nil, true, err
	}
	st.got += int64(len(body))
	st.next++
	if !chunk.EOF {
		return nil, false, nil
	}
	if chunk.TotalSize > 0 && st.got != chunk.TotalSize {
		return nil, true, errors.New("short clipboard pull")
	}
	data, err := st.snapshot()
	if err != nil {
		return nil, true, err
	}
	return data, true, nil
}

func (st *pullState) write(body []byte) error {
	if st.buf != nil {
		_, err := st.buf.Write(body)
		return err
	}
	_, err := st.file.Write(body)
	return err
}

func (st *pullState) snapshot() ([]byte, error) {
	if st.buf != nil {
		return append([]byte(nil), st.buf.Bytes()...), nil
	}
	if _, err := st.file.Seek(0, io.SeekStart); err != nil {
		return nil, err
	}
	return io.ReadAll(st.file)
}

func (st *pullState) cleanup() {
	if st.file != nil {
		_ = st.file.Close()
		_ = os.Remove(st.path)
	}
}

func verifyPulled(offer protocol.ClipOffer, data []byte, maxBytes int64) error {
	if offer.Size > 0 && int64(len(data)) != offer.Size {
		return errors.New("pulled size mismatch")
	}
	if offer.Kind == protocol.ClipKindFiles || offer.MIME == protocol.MIMEClipboardFiles {
		dest, err := os.MkdirTemp("", "macbridge-verify-*")
		if err != nil {
			return err
		}
		defer os.RemoveAll(dest)
		items, err := ExtractClipboardTar(data, dest, maxBytes)
		if err != nil {
			return err
		}
		if canonicalFileHash(items) != offer.SHA256 {
			return ErrClipboardHash
		}
		return nil
	}
	sum := sha256.Sum256(data)
	if hex.EncodeToString(sum[:]) != offer.SHA256 {
		return ErrClipboardHash
	}
	return nil
}
