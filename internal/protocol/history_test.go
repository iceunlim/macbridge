package protocol

import (
	"bytes"
	"encoding/json"
	"testing"
)

func TestHistoryDefaultsOffAndClamped(t *testing.T) {
	var settings SharedSettings
	if err := json.Unmarshal([]byte(`{}`), &settings); err != nil {
		t.Fatal(err)
	}
	if settings.HistoryEnabled {
		t.Fatal("omitted history_enabled must stay off")
	}
	if settings.HistoryItemLimit() != 100 || settings.HistoryMegabytes() != 200 {
		t.Fatalf("defaults = %d items, %d MiB", settings.HistoryItemLimit(), settings.HistoryMegabytes())
	}

	raw := []byte(`{"history_enabled":true,"history_max_items":3,"history_max_mb":9}`)
	if err := json.Unmarshal(raw, &settings); err != nil {
		t.Fatal(err)
	}
	if !settings.HistoryEnabled || settings.HistoryItemLimit() != 10 || settings.HistoryMegabytes() != 20 {
		t.Fatalf("low clamp = enabled %v items %d mb %d", settings.HistoryEnabled, settings.HistoryItemLimit(), settings.HistoryMegabytes())
	}

	var high SharedSettings
	if err := json.Unmarshal([]byte(`{"history_max_items":5000,"history_max_mb":9000}`), &high); err != nil {
		t.Fatal(err)
	}
	if high.HistoryEnabled || high.HistoryItemLimit() != 1000 || high.HistoryMegabytes() != 2048 {
		t.Fatalf("high clamp = enabled %v items %d mb %d", high.HistoryEnabled, high.HistoryItemLimit(), high.HistoryMegabytes())
	}
	if NormalizeHistoryItems(100) != 100 || NormalizeHistoryMB(200) != 200 {
		t.Fatal("in-range history limits must be unchanged")
	}
}

func TestHistoryPayloadRoundTrip(t *testing.T) {
	list := &Payload{
		Type:      MsgTypeHistoryList,
		Timestamp: 10,
		HistoryList: &HistoryListReq{
			ReqID: "req-1",
			Query: "验证码",
			Limit: 20,
		},
	}
	raw, err := EncodePayload(list)
	if err != nil {
		t.Fatal(err)
	}
	decoded, err := DecodePayload(raw)
	if err != nil {
		t.Fatal(err)
	}
	if decoded.HistoryList == nil || decoded.HistoryList.ReqID != "req-1" || decoded.HistoryList.Query != "验证码" || decoded.HistoryList.Limit != 20 {
		t.Fatalf("list = %+v", decoded.HistoryList)
	}

	body, err := EncodeInner(list, []byte("should be dropped"))
	if err != nil {
		t.Fatal(err)
	}
	again, innerBody, err := DecodeInner(body)
	if err != nil {
		t.Fatal(err)
	}
	if again.Type != MsgTypeHistoryList || len(innerBody) != 0 {
		t.Fatalf("inner type %s body %d", again.Type, len(innerBody))
	}

	resp := &Payload{
		Type:      MsgTypeHistoryListResp,
		Timestamp: 11,
		HistoryListResp: &HistoryListResp{
			ReqID: "req-1",
			Items: []HistorySummary{{
				ID:        "h1",
				Kind:      ClipKindText,
				MIME:      MIMEClipboardPlain,
				Preview:   "hello",
				Size:      5,
				Pinned:    true,
				CreatedAt: 99,
				FileNames: []string{"a.txt"},
				ThumbB64:  "abc",
			}},
		},
	}
	respRaw, err := EncodePayload(resp)
	if err != nil {
		t.Fatal(err)
	}
	got, err := DecodePayload(respRaw)
	if err != nil {
		t.Fatal(err)
	}
	if len(got.HistoryListResp.Items) != 1 || !got.HistoryListResp.Items[0].Pinned || got.HistoryListResp.Items[0].Preview != "hello" {
		t.Fatalf("items = %+v", got.HistoryListResp.Items)
	}
	if !bytes.Contains(respRaw, []byte(`"thumb_b64":"abc"`)) || !bytes.Contains(respRaw, []byte(`"created_at":99`)) {
		t.Fatalf("summary json = %s", respRaw)
	}

	action := &Payload{
		Type:      MsgTypeHistoryAction,
		Timestamp: 12,
		HistoryAction: &HistoryAction{
			ReqID:  "req-2",
			Action: "paste",
			ID:     "h1",
		},
	}
	actionRaw, err := EncodePayload(action)
	if err != nil {
		t.Fatal(err)
	}
	actionGot, err := DecodePayload(actionRaw)
	if err != nil {
		t.Fatal(err)
	}
	if actionGot.HistoryAction.Action != "paste" || actionGot.HistoryAction.ID != "h1" {
		t.Fatalf("action = %+v", actionGot.HistoryAction)
	}

	ack := &Payload{
		Type:      MsgTypeHistoryActionResp,
		Timestamp: 13,
		HistoryActionResp: &HistoryActionResp{
			ReqID: "req-2",
			OK:    false,
			Error: "disabled",
		},
	}
	ackRaw, err := EncodePayload(ack)
	if err != nil {
		t.Fatal(err)
	}
	ackGot, err := DecodePayload(ackRaw)
	if err != nil {
		t.Fatal(err)
	}
	if ackGot.HistoryActionResp.OK || ackGot.HistoryActionResp.Error != "disabled" {
		t.Fatalf("ack = %+v", ackGot.HistoryActionResp)
	}
}

func TestHistoryPayloadRejectsBadActions(t *testing.T) {
	missing := &Payload{Type: MsgTypeHistoryList, Timestamp: 1, HistoryList: &HistoryListReq{}}
	if err := ValidatePayload(missing); err == nil {
		t.Fatal("history list without req_id must fail")
	}
	bad := &Payload{Type: MsgTypeHistoryAction, Timestamp: 1, HistoryAction: &HistoryAction{ReqID: "r", Action: "nope", ID: "1"}}
	if err := ValidatePayload(bad); err == nil {
		t.Fatal("unknown history action must fail")
	}
	noID := &Payload{Type: MsgTypeHistoryAction, Timestamp: 1, HistoryAction: &HistoryAction{ReqID: "r", Action: "delete"}}
	if err := ValidatePayload(noID); err == nil {
		t.Fatal("delete without id must fail")
	}
	clear := &Payload{Type: MsgTypeHistoryAction, Timestamp: 1, HistoryAction: &HistoryAction{ReqID: "r", Action: "clear"}}
	if err := ValidatePayload(clear); err != nil {
		t.Fatal(err)
	}
	negative := &Payload{Type: MsgTypeHistoryList, Timestamp: 1, HistoryList: &HistoryListReq{ReqID: "r", Limit: -1}}
	if err := ValidatePayload(negative); err == nil {
		t.Fatal("negative limit must fail")
	}
}
