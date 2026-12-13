package linux

import (
	"io"
	"log/slog"
	"sync"
	"testing"
	"time"

	"github.com/godbus/dbus/v5"

	"github.com/iceunlim/macbridge/internal/protocol"
)

func TestNotifyWithoutDBusDoesNotPanic(t *testing.T) {
	n := NewNotifier(slog.New(slog.NewTextHandler(io.Discard, nil)), func(string) {})
	n.NotifySMS(nil)
	n.NotifyCall(nil)

	n.NotifySMS(&protocol.SMSReceived{
		MessageID:    "1",
		SenderHandle: "+8613800138000",
		Body:         "验证码 123456",
		OTPCode:      "123456",
	})
	n.NotifyCall(&protocol.CallEvent{CallID: "c1", State: "ringing", Service: "facetime"})
	n.NotifyCall(&protocol.CallEvent{CallID: "c2", State: "missed"})
}

func TestSMSCallAndAppTextFallsBackWhenFieldsAreEmpty(t *testing.T) {
	cases := []struct {
		locale         string
		namedSummary   string
		otpAction      string
		handleSummary  string
		unknownSummary string
		unknownCaller  string
		faceTime       string
		incoming       string
	}{
		{
			locale:         "en_US.UTF-8",
			namedSummary:   "SMS · 张三",
			otpAction:      "Copy OTP (384291)",
			handleSummary:  "SMS · +8613800138000",
			unknownSummary: "SMS · Unknown Number",
			unknownCaller:  "Unknown Caller",
			faceTime:       "FaceTime Call",
			incoming:       "Incoming Call",
		},
		{
			locale:         "zh_CN.UTF-8",
			namedSummary:   "短信 · 张三",
			otpAction:      "复制验证码 (384291)",
			handleSummary:  "短信 · +8613800138000",
			unknownSummary: "短信 · 未知号码",
			unknownCaller:  "未知来电",
			faceTime:       "FaceTime 来电",
			incoming:       "iPhone 来电",
		},
	}

	for _, tc := range cases {
		t.Run(tc.locale, func(t *testing.T) {
			t.Cleanup(setLocaleOverride(tc.locale))

			summary, actions, ok := smsSummary(&protocol.SMSReceived{
				MessageID:    "9",
				SenderName:   "张三",
				SenderHandle: "+8613800138000",
				Body:         "验证码为384291",
				OTPCode:      "384291",
			})
			if !ok {
				t.Fatal("named sms should compose")
			}
			if summary != tc.namedSummary {
				t.Fatalf("summary = %q", summary)
			}
			if len(actions) != 2 || actions[0] != "copy_otp" || actions[1] != tc.otpAction {
				t.Fatalf("actions = %#v", actions)
			}

			handleOnly, noActions, ok := smsSummary(&protocol.SMSReceived{MessageID: "2", SenderHandle: "+8613800138000", Body: "你好"})
			if !ok || handleOnly != tc.handleSummary || noActions != nil {
				t.Fatalf("handle summary = %q actions=%#v ok=%v", handleOnly, noActions, ok)
			}

			unknown, _, ok := smsSummary(&protocol.SMSReceived{MessageID: "3"})
			if !ok || unknown != tc.unknownSummary {
				t.Fatalf("empty sender summary = %q", unknown)
			}
			if _, _, ok := smsSummary(nil); ok {
				t.Fatal("nil sms should not compose")
			}

			if callCaller(&protocol.CallEvent{CallerName: "李四", CallerHandle: "10086"}) != "李四" {
				t.Fatal("caller name should win")
			}
			if callCaller(&protocol.CallEvent{CallerHandle: "10086"}) != "10086" {
				t.Fatal("caller handle should be used when name is empty")
			}
			if callCaller(&protocol.CallEvent{}) != tc.unknownCaller || callCaller(nil) != "" {
				t.Fatal("empty caller fallback mismatch")
			}
			if callServiceLabel(&protocol.CallEvent{Service: "facetime"}) != tc.faceTime {
				t.Fatal("facetime label mismatch")
			}
			if callServiceLabel(&protocol.CallEvent{Service: "cellular"}) != tc.incoming {
				t.Fatal("cellular label mismatch")
			}
		})
	}
}

func TestPayloadFromMacMatchesNotifierFields(t *testing.T) {
	raw := []byte(`{"type":"sms_received","ts":1,"sms":{"msg_id":"9","sender_handle":"+8613800138000","body":"验证码为384291","otp_code":"384291"}}`)
	payload, err := protocol.DecodePayload(raw)
	if err != nil {
		t.Fatal(err)
	}
	if ShouldAutoCopyOTP(false, payload.SMS) != "" {
		t.Fatal("auto copy must stay off when disabled")
	}
	if ShouldAutoCopyOTP(true, payload.SMS) != "384291" {
		t.Fatal("auto copy should return the otp code")
	}
	if ShouldAutoCopyOTP(true, &protocol.SMSReceived{MessageID: "x"}) != "" {
		t.Fatal("empty otp must not be copied")
	}

	callRaw := []byte(`{"type":"call_event","ts":1,"call":{"call_id":"live-1","state":"ringing","caller_name":"赵六","service":"facetime"}}`)
	callPayload, err := protocol.DecodePayload(callRaw)
	if err != nil {
		t.Fatal(err)
	}

	locales := []struct {
		locale    string
		summary   string
		otpAction string
		faceTime  string
	}{
		{locale: "en_US.UTF-8", summary: "SMS · +8613800138000", otpAction: "Copy OTP (384291)", faceTime: "FaceTime Call"},
		{locale: "zh_CN.UTF-8", summary: "短信 · +8613800138000", otpAction: "复制验证码 (384291)", faceTime: "FaceTime 来电"},
	}
	for _, tc := range locales {
		t.Run(tc.locale, func(t *testing.T) {
			t.Cleanup(setLocaleOverride(tc.locale))
			summary, actions, ok := smsSummary(payload.SMS)
			if !ok || summary != tc.summary || len(actions) != 2 || actions[1] != tc.otpAction {
				t.Fatalf("decoded sms summary=%q actions=%#v", summary, actions)
			}
			if callCaller(callPayload.Call) != "赵六" || callServiceLabel(callPayload.Call) != tc.faceTime {
				t.Fatalf("decoded call label = %q", callServiceLabel(callPayload.Call))
			}
		})
	}
}

type notifProbe struct {
	mu     sync.Mutex
	next   uint32
	sent   []uint32
	closed []uint32
	signal chan uint32
}

func (p *notifProbe) send(string, uint32, string, string, string, []string, byte, int32) (uint32, error) {
	p.mu.Lock()
	defer p.mu.Unlock()
	p.next++
	p.sent = append(p.sent, p.next)
	return p.next, nil
}

func (p *notifProbe) close(id uint32) {
	p.mu.Lock()
	p.closed = append(p.closed, id)
	ch := p.signal
	p.mu.Unlock()
	if ch != nil {
		select {
		case ch <- id:
		default:
		}
	}
}

func newProbeNotifier(ring time.Duration) (*Notifier, *notifProbe) {
	p := &notifProbe{signal: make(chan uint32, 4)}
	n := NewNotifier(slog.New(slog.NewTextHandler(io.Discard, nil)), nil)
	n.ringFor = ring
	n.sendNotification = p.send
	n.closeNotification = p.close
	return n, p
}

func TestRingingCallClosesItself(t *testing.T) {
	n, p := newProbeNotifier(20 * time.Millisecond)
	n.NotifyCall(&protocol.CallEvent{CallID: "c1", State: "ringing", CallerName: "Ada"})
	select {
	case id := <-p.signal:
		if id == 0 {
			t.Fatal("ring timer closed a zero notification id")
		}
	case <-time.After(time.Second):
		t.Fatal("ringing notification was not closed")
	}
	n.mu.Lock()
	defer n.mu.Unlock()
	if len(n.activeCalls) != 0 || len(n.callTimers) != 0 {
		t.Fatal("ring timer should forget the call after closing it")
	}
}

func TestMissedCallClosesTheRingingNotification(t *testing.T) {
	n, p := newProbeNotifier(time.Hour)
	n.NotifyCall(&protocol.CallEvent{CallID: "c1", State: "ringing", CallerName: "Ada"})
	n.NotifyCall(&protocol.CallEvent{CallID: "c1", State: "missed", CallerName: "Ada"})

	p.mu.Lock()
	sent := len(p.sent)
	closed := append([]uint32(nil), p.closed...)
	p.mu.Unlock()
	if sent != 2 {
		t.Fatalf("ring and missed call should both be posted, sent %d", sent)
	}
	if len(closed) != 1 || closed[0] == 0 {
		t.Fatalf("missed call should close the ringing notification, closed %#v", closed)
	}
	n.mu.Lock()
	defer n.mu.Unlock()
	if _, ok := n.callTimers["c1"]; ok {
		t.Fatal("missed call should cancel the ring timer")
	}
	if _, ok := n.activeCalls["c1"]; ok {
		t.Fatal("missed call should forget the ringing notification")
	}
}

func TestClosingTheNotificationCancelsTheRingTimer(t *testing.T) {
	n, p := newProbeNotifier(150 * time.Millisecond)
	n.NotifyCall(&protocol.CallEvent{CallID: "c1", State: "ringing", CallerName: "Ada"})
	p.mu.Lock()
	if len(p.sent) != 1 {
		p.mu.Unlock()
		t.Fatal("expected one ringing notification")
	}
	id := p.sent[0]
	p.mu.Unlock()

	n.handleSignal(&dbus.Signal{
		Name: dbusNotifIfc + ".NotificationClosed",
		Body: []any{id},
	})
	n.mu.Lock()
	if len(n.callTimers) != 0 || len(n.activeCalls) != 0 {
		n.mu.Unlock()
		t.Fatal("closing the notification should cancel the ring timer")
	}
	n.mu.Unlock()

	select {
	case got := <-p.signal:
		t.Fatalf("cancelled ring timer still closed notification %d", got)
	case <-time.After(250 * time.Millisecond):
	}
}

func TestStaleRingTimerDoesNotCloseTheReplacement(t *testing.T) {
	n, p := newProbeNotifier(time.Hour)
	var armed []func()
	n.schedule = func(_ time.Duration, fn func()) *time.Timer {
		// 真正的回调由测试在重新振铃之后手动调用，模拟 Stop 没赶上的旧计时器。
		armed = append(armed, fn)
		timer := time.NewTimer(time.Hour)
		timer.Stop()
		return timer
	}
	n.NotifyCall(&protocol.CallEvent{CallID: "c1", State: "ringing", CallerName: "Ada"})
	n.NotifyCall(&protocol.CallEvent{CallID: "c1", State: "ringing", CallerName: "Ada"})
	if len(armed) != 2 {
		t.Fatalf("each ring should arm its own timer, got %d", len(armed))
	}
	armed[0]()

	p.mu.Lock()
	closed := append([]uint32(nil), p.closed...)
	sent := append([]uint32(nil), p.sent...)
	p.mu.Unlock()
	if len(sent) != 2 {
		t.Fatalf("expected two ringing notifications, sent %#v", sent)
	}
	if len(closed) != 1 || closed[0] != sent[0] {
		t.Fatalf("stale timer should only have closed the first ring via stopRing, closed %#v sent %#v", closed, sent)
	}
	n.mu.Lock()
	defer n.mu.Unlock()
	if n.activeCalls["c1"] != sent[1] {
		t.Fatalf("replacement ring should stay active, active=%d want %d", n.activeCalls["c1"], sent[1])
	}
}
