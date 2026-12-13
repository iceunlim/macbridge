package linux

import (
	"crypto/rand"
	"encoding/base64"
	"encoding/hex"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"github.com/iceunlim/macbridge/internal/protocol"
)

const fastPullWindow = 500 * time.Millisecond

type cachedPull struct {
	data    []byte
	uriText string
	names   []string
}

// ClipService 管理本机发出的 offer、对端 offer 的拉取，以及过快读取的诊断。
type ClipService struct {
	store     *OfferStore
	puller    *OfferPuller
	maxBytes  atomic.Int64
	now       func() time.Time
	conflicts func() []string
	WarnEarly func(offerID string, hits []string)

	mu        sync.Mutex
	offers    map[string]protocol.ClipOffer
	offeredAt map[string]time.Time
	cache     map[string]cachedPull
}

func NewClipService(dir string) *ClipService {
	svc := &ClipService{
		store:     NewOfferStore(dir),
		offers:    map[string]protocol.ClipOffer{},
		offeredAt: map[string]time.Time{},
		cache:     map[string]cachedPull{},
		now:       time.Now,
		conflicts: ScanClipboardManagers,
	}
	svc.maxBytes.Store(protocol.DefaultLANMaxClipBytes)
	svc.puller = NewOfferPuller(func() int64 {
		n := svc.maxBytes.Load()
		if n <= 0 {
			return protocol.DefaultLANMaxClipBytes
		}
		return n
	})
	return svc
}

// SetMaxBytes 更新拉取时允许的最大字节数。非正数忽略。
func (s *ClipService) SetMaxBytes(n int64) {
	if n > 0 {
		s.maxBytes.Store(n)
	}
}

// TakeOffer 记下对端的懒拉取元数据，并返回给扩展展示的视图。
func (s *ClipService) TakeOffer(offer protocol.ClipOffer) ClipOfferView {
	s.mu.Lock()
	s.offers[offer.OfferID] = offer
	s.offeredAt[offer.OfferID] = s.now()
	s.mu.Unlock()
	return offerView(offer)
}

// NoteEarlyPull 在第一次拉取时调用。500ms 内返回 true，并附上冲突扫描结果。
func (s *ClipService) NoteEarlyPull(offerID string) (bool, []string) {
	s.mu.Lock()
	at, ok := s.offeredAt[offerID]
	now := s.now()
	s.mu.Unlock()
	if !ok || at.IsZero() || now.Sub(at) > fastPullWindow {
		return false, nil
	}
	var hits []string
	if s.conflicts != nil {
		hits = s.conflicts()
	}
	if s.WarnEarly != nil {
		s.WarnEarly(offerID, hits)
	}
	return true, hits
}

// Publish 按大小和通道上限选择整包推送或 clip_offer。
func (s *ClipService) Publish(origin string, clip *protocol.ClipboardSync, body []byte, onLAN bool, relayCap, lanCap int64, transient bool, send func(*protocol.Payload, []byte) error) error {
	switch ClipTransferMode(int64(len(body)), RouteCap(onLAN, relayCap, lanCap)) {
	case "drop":
		return ErrClipboardTooLarge
	case "eager":
		return send(&protocol.Payload{
			Type:      protocol.MsgTypeClipboard,
			Timestamp: time.Now().Unix(),
			Clipboard: clip,
		}, body)
	default:
		offer := protocol.ClipOffer{
			OfferID:        newOfferID(),
			OriginDeviceID: origin,
			Kind:           ClipKindOf(clip.MIME),
			MIME:           clip.MIME,
			Size:           int64(len(body)),
			SHA256:         clip.SHA256,
			FileNames:      clip.FileNames,
			TextFallback:   clip.TextFallback,
			Transient:      transient,
			ExpiresAt:      time.Now().Add(offerTTL).Unix(),
		}
		if err := s.store.Put(offer, body); err != nil {
			return err
		}
		s.mu.Lock()
		s.offers[offer.OfferID] = offer
		s.mu.Unlock()
		return send(&protocol.Payload{
			Type:      protocol.MsgTypeClipOffer,
			Timestamp: time.Now().Unix(),
			ClipOffer: &offer,
		}, nil)
	}
}

// Serve 把本机持有的 offer 按 64 KiB 推给请求方。没有这份内容时回 clip_pull_err。
func (s *ClipService) Serve(offerID string, send func(*protocol.Payload, []byte) error) error {
	err := s.store.Stream(offerID, func(seq uint32, chunk []byte, eof bool, total int64) error {
		return send(&protocol.Payload{
			Type:      protocol.MsgTypeClipChunk,
			Timestamp: time.Now().Unix(),
			ClipChunk: &protocol.ClipChunk{
				OfferID:   offerID,
				Seq:       seq,
				TotalSize: total,
				EOF:       eof,
			},
		}, chunk)
	})
	if err != nil {
		_ = send(&protocol.Payload{
			Type:      protocol.MsgTypeClipPullErr,
			Timestamp: time.Now().Unix(),
			ClipPullErr: &protocol.ClipPullErr{
				OfferID: offerID,
				Reason:  "missing",
			},
		}, nil)
	}
	return err
}

// Fulfill 响应扩展的 pull_offer：必要时向 Mac 拉取，再写成 offer_ready。
func (s *ClipService) Fulfill(offerID, mime string, send func(*protocol.Payload, []byte) error) IPCMessage {
	s.NoteEarlyPull(offerID)
	s.mu.Lock()
	offer, ok := s.offers[offerID]
	if cached, hit := s.cache[offerID]; hit {
		s.mu.Unlock()
		return readyMessage(offer, mime, cached)
	}
	s.mu.Unlock()
	if !ok {
		return IPCMessage{Type: "offer_ready", OfferID: offerID, MIME: mime, Error: "missing"}
	}
	data, err := s.puller.Begin(offer, func() error {
		return send(&protocol.Payload{
			Type:      protocol.MsgTypeClipPull,
			Timestamp: time.Now().Unix(),
			ClipPull:  &protocol.ClipPull{OfferID: offerID},
		}, nil)
	})
	if err != nil {
		return IPCMessage{Type: "offer_ready", OfferID: offerID, MIME: mime, Error: err.Error()}
	}
	cached := cachedPull{data: data}
	if offer.Kind == protocol.ClipKindFiles || offer.MIME == protocol.MIMEClipboardFiles {
		limit := offer.Size
		if limit < s.maxBytes.Load() {
			limit = s.maxBytes.Load()
		}
		_, uri, names, _, matErr := MaterializeClipboardFiles(data, limit)
		if matErr != nil {
			return IPCMessage{Type: "offer_ready", OfferID: offerID, MIME: mime, Error: matErr.Error()}
		}
		cached.uriText = uri
		cached.names = names
	}
	s.mu.Lock()
	if existing, hit := s.cache[offerID]; hit {
		cached = existing
	} else {
		s.cache[offerID] = cached
	}
	offer = s.offers[offerID]
	s.mu.Unlock()
	return readyMessage(offer, mime, cached)
}

func (s *ClipService) AcceptChunk(chunk *protocol.ClipChunk, body []byte) {
	s.puller.AcceptChunk(chunk, body)
}

func (s *ClipService) AcceptPullErr(err *protocol.ClipPullErr) {
	if err == nil {
		return
	}
	s.puller.Fail(err.OfferID, err.Reason)
}

// ClipKindOf 把 MIME 归成 offer 的 kind。
func ClipKindOf(mime string) string {
	switch {
	case mime == protocol.MIMEClipboardFiles:
		return protocol.ClipKindFiles
	case mime == protocol.MIMEClipboardHTML:
		return protocol.ClipKindRTF
	case strings.HasPrefix(mime, "image/"):
		return protocol.ClipKindImage
	default:
		return protocol.ClipKindText
	}
}

func offerView(offer protocol.ClipOffer) ClipOfferView {
	return ClipOfferView{
		OfferID:      offer.OfferID,
		Kind:         offer.Kind,
		MIME:         offer.MIME,
		Size:         offer.Size,
		FileNames:    offer.FileNames,
		TextFallback: offer.TextFallback,
		Transient:    offer.Transient,
	}
}

func readyMessage(offer protocol.ClipOffer, mime string, cached cachedPull) IPCMessage {
	msg := IPCMessage{Type: "offer_ready", OfferID: offer.OfferID, MIME: mime, TextFallback: offer.TextFallback, FileNames: cached.names}
	if cached.uriText != "" {
		msg.Text = cached.uriText
		if len(msg.FileNames) == 0 {
			msg.FileNames = offer.FileNames
		}
		return msg
	}
	if (strings.HasPrefix(mime, "text/") || mime == protocol.MIMEClipboardHTML) && len(cached.data) <= IPCInlineLimit {
		msg.Text = string(cached.data)
		return msg
	}
	path, err := SpillIPCBytes(cached.data)
	if err != nil {
		msg.Error = err.Error()
		return msg
	}
	if path != "" {
		msg.FilePath = path
		return msg
	}
	if strings.HasPrefix(mime, "text/") || strings.HasPrefix(offer.MIME, "text/") {
		msg.Text = string(cached.data)
		return msg
	}
	msg.DataB64 = base64.StdEncoding.EncodeToString(cached.data)
	return msg
}

func newOfferID() string {
	var buf [16]byte
	_, _ = rand.Read(buf[:])
	return hex.EncodeToString(buf[:])
}
