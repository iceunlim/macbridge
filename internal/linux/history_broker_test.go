package linux

import (
	"encoding/json"
	"testing"
	"time"

	"github.com/iceunlim/macbridge/internal/protocol"
)

func TestHistoryListPairsResponse(t *testing.T) {
	broker := NewHistoryBroker()
	var sent *protocol.Payload
	result := broker.List("alpha", 20, 0, true, func(p *protocol.Payload, body []byte) error {
		sent = p
		if len(body) != 0 {
			t.Fatalf("history list must not carry a body, got %d", len(body))
		}
		broker.Deliver(&protocol.Payload{
			Type: protocol.MsgTypeHistoryListResp,
			HistoryListResp: &protocol.HistoryListResp{
				ReqID: p.HistoryList.ReqID,
				Items: []protocol.HistorySummary{{
					ID: "h1", Kind: protocol.ClipKindText, MIME: protocol.MIMEClipboardPlain,
					Preview: "alpha", Size: 5, CreatedAt: 10,
				}},
			},
		})
		return nil
	})
	if result.Error != "" || !result.OK || len(result.Items) != 1 || result.Items[0].Preview != "alpha" {
		t.Fatalf("result = %+v", result)
	}
	if sent == nil || sent.Type != protocol.MsgTypeHistoryList || sent.HistoryList.Query != "alpha" || sent.HistoryList.Limit != 20 {
		t.Fatalf("sent = %+v", sent)
	}
}

func TestHistoryActionOfflineDoesNotSend(t *testing.T) {
	broker := NewHistoryBroker()
	called := false
	result := broker.Action("paste", "h1", false, func(*protocol.Payload, []byte) error {
		called = true
		return nil
	})
	if called || result.Error != "mac_offline" || result.OK {
		t.Fatalf("called %v result %+v", called, result)
	}
}

func TestHistoryListTimesOut(t *testing.T) {
	broker := NewHistoryBroker()
	broker.timeout = 20 * time.Millisecond
	result := broker.List("", 10, 0, true, func(*protocol.Payload, []byte) error { return nil })
	if result.Error != "timeout" || result.OK {
		t.Fatalf("result = %+v", result)
	}
}

func TestHistorySendFailureIsOffline(t *testing.T) {
	broker := NewHistoryBroker()
	result := broker.Action("clear", "", true, func(*protocol.Payload, []byte) error {
		return errHistorySend
	})
	if result.Error != "mac_offline" {
		t.Fatalf("result = %+v", result)
	}
}

func TestHistoryIPCJSON(t *testing.T) {
	ok := false
	msg := IPCMessage{
		Type:  "history_action_resp",
		OK:    &ok,
		Error: "disabled",
		ID:    "h1",
	}
	raw, err := json.Marshal(msg)
	if err != nil {
		t.Fatal(err)
	}
	var decoded map[string]any
	if err := json.Unmarshal(raw, &decoded); err != nil {
		t.Fatal(err)
	}
	if decoded["type"] != "history_action_resp" || decoded["ok"] != false || decoded["error"] != "disabled" || decoded["id"] != "h1" {
		t.Fatalf("ipc json = %s", raw)
	}

	list := IPCMessage{
		Type:  "history_list_resp",
		Items: []protocol.HistorySummary{{ID: "h1", Kind: "text", MIME: "text/plain", Preview: "hi", Size: 2, CreatedAt: 3}},
	}
	raw, err = json.Marshal(list)
	if err != nil {
		t.Fatal(err)
	}
	if err := json.Unmarshal(raw, &decoded); err != nil {
		t.Fatal(err)
	}
	items, _ := decoded["items"].([]any)
	if len(items) != 1 {
		t.Fatalf("items json = %s", raw)
	}
}

var errHistorySend = historySendError("down")

type historySendError string

func (e historySendError) Error() string { return string(e) }
