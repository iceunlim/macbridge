package linux

import (
	"crypto/rand"
	"encoding/hex"
	"sync"
	"time"

	"github.com/iceunlim/macbridge/internal/protocol"
)

// HistoryResult 是一次历史请求的结果。Error 为空表示 Mac 已回答。
type HistoryResult struct {
	Items []protocol.HistorySummary
	OK    bool
	Error string
}

// HistoryBroker 把扩展的历史请求配对到 Mac 的单播响应。
// 未连接时立刻返回 mac_offline，不等待超时。
type HistoryBroker struct {
	mu      sync.Mutex
	wait    map[string]chan HistoryResult
	timeout time.Duration
}

func NewHistoryBroker() *HistoryBroker {
	return &HistoryBroker{
		wait:    make(map[string]chan HistoryResult),
		timeout: 5 * time.Second,
	}
}

// List 向 Mac 查询历史，最多等待超时时间。
func (b *HistoryBroker) List(query string, limit, offset int, online bool, send func(*protocol.Payload, []byte) error) HistoryResult {
	return b.roundTrip(online, func(reqID string) *protocol.Payload {
		req := &protocol.HistoryListReq{ReqID: reqID, Limit: limit, Offset: offset}
		if query != "" {
			req.Query = query
		}
		return &protocol.Payload{
			Type:        protocol.MsgTypeHistoryList,
			Timestamp:   time.Now().Unix(),
			HistoryList: req,
		}
	}, send)
}

// Action 向 Mac 发送 pin、unpin、delete、clear 或 paste。
func (b *HistoryBroker) Action(action, id string, online bool, send func(*protocol.Payload, []byte) error) HistoryResult {
	return b.roundTrip(online, func(reqID string) *protocol.Payload {
		act := &protocol.HistoryAction{ReqID: reqID, Action: action}
		if id != "" {
			act.ID = id
		}
		return &protocol.Payload{
			Type:          protocol.MsgTypeHistoryAction,
			Timestamp:     time.Now().Unix(),
			HistoryAction: act,
		}
	}, send)
}

// Deliver 把 Mac 的历史响应交给正在等待的请求。没有匹配的 req_id 时返回 false。
func (b *HistoryBroker) Deliver(p *protocol.Payload) bool {
	if p == nil {
		return false
	}
	var reqID string
	var result HistoryResult
	switch p.Type {
	case protocol.MsgTypeHistoryListResp:
		if p.HistoryListResp == nil || p.HistoryListResp.ReqID == "" {
			return false
		}
		reqID = p.HistoryListResp.ReqID
		items := p.HistoryListResp.Items
		if items == nil {
			items = []protocol.HistorySummary{}
		}
		result = HistoryResult{OK: true, Items: items}
	case protocol.MsgTypeHistoryActionResp:
		if p.HistoryActionResp == nil || p.HistoryActionResp.ReqID == "" {
			return false
		}
		reqID = p.HistoryActionResp.ReqID
		result = HistoryResult{OK: p.HistoryActionResp.OK, Error: p.HistoryActionResp.Error}
	default:
		return false
	}
	b.mu.Lock()
	ch := b.wait[reqID]
	b.mu.Unlock()
	if ch == nil {
		return false
	}
	select {
	case ch <- result:
	default:
	}
	return true
}

func (b *HistoryBroker) roundTrip(online bool, build func(reqID string) *protocol.Payload, send func(*protocol.Payload, []byte) error) HistoryResult {
	if !online || send == nil {
		return HistoryResult{Error: "mac_offline"}
	}
	reqID, err := newHistoryReqID()
	if err != nil {
		return HistoryResult{Error: "mac_offline"}
	}
	ch := make(chan HistoryResult, 1)
	b.mu.Lock()
	b.wait[reqID] = ch
	b.mu.Unlock()
	defer func() {
		b.mu.Lock()
		delete(b.wait, reqID)
		b.mu.Unlock()
	}()
	if err := send(build(reqID), nil); err != nil {
		return HistoryResult{Error: "mac_offline"}
	}
	timer := time.NewTimer(b.timeout)
	defer timer.Stop()
	select {
	case result := <-ch:
		if result.Items == nil {
			result.Items = []protocol.HistorySummary{}
		}
		return result
	case <-timer.C:
		return HistoryResult{Error: "timeout"}
	}
}

func newHistoryReqID() (string, error) {
	var buf [16]byte
	if _, err := rand.Read(buf[:]); err != nil {
		return "", err
	}
	return hex.EncodeToString(buf[:]), nil
}
