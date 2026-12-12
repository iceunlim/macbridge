package linux

import (
	"io"
	"log/slog"
	"testing"

	"github.com/iceunlim/macbridge/internal/protocol"
)

func TestNotifyWithoutDBusDoesNotPanic(t *testing.T) {
	n := NewNotifier(slog.New(slog.NewTextHandler(io.Discard, nil)), func(string) {})
	n.NotifySMS(nil)
	n.NotifyCall(nil)
	n.NotifyApp(nil)

	n.NotifySMS(&protocol.SMSReceived{
		MessageID:    "1",
		SenderHandle: "+8613800138000",
		Body:         "验证码 123456",
		OTPCode:      "123456",
	})
	n.NotifyCall(&protocol.CallEvent{CallID: "c1", State: "ringing", Service: "facetime"})
	n.NotifyCall(&protocol.CallEvent{CallID: "c1", State: "answered"})
	n.NotifyCall(&protocol.CallEvent{CallID: "c1", State: "ended"})
	n.NotifyCall(&protocol.CallEvent{CallID: "c2", State: "missed"})
	n.NotifyCall(&protocol.CallEvent{CallID: "c3", State: "busy"})
	n.NotifyApp(&protocol.AppNotification{NotifID: "n1", BundleID: "com.tencent.xin", AppName: "微信", Title: "你好"})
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
		missed         string
		dismiss        string
		emptyApp       string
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
			missed:         "Missed Call",
			dismiss:        "Dismiss",
			emptyApp:       "iPhone Notification",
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
			missed:         "未接来电",
			dismiss:        "忽略",
			emptyApp:       "iPhone 通知",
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
			if missedCallSummary() != tc.missed {
				t.Fatalf("missed summary = %q", missedCallSummary())
			}
			dismiss := dismissAction()
			if len(dismiss) != 2 || dismiss[0] != "dismiss" || dismiss[1] != tc.dismiss {
				t.Fatalf("dismiss action = %#v", dismiss)
			}

			appName, title, body, ok := appNoteText(&protocol.AppNotification{
				NotifID:  "n",
				BundleID: "com.tencent.xin",
				Subtitle: "副标题",
				Body:     "正文",
			})
			if !ok || appName != "com.tencent.xin" || title != "com.tencent.xin" || body != "副标题\n正文" {
				t.Fatalf("app text = %q %q %q", appName, title, body)
			}
			appName, title, body, ok = appNoteText(&protocol.AppNotification{NotifID: "n2", Subtitle: "只有副标题"})
			if !ok || appName != tc.emptyApp || title != tc.emptyApp || body != "只有副标题" {
				t.Fatalf("empty app text = %q %q %q", appName, title, body)
			}
			if _, _, _, ok := appNoteText(nil); ok {
				t.Fatal("nil app notification should not compose")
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

	noteRaw := []byte(`{"type":"app_notification","ts":1,"app_notification":{"notif_id":"n","bundle_id":"com.tencent.xin","app_name":"微信","title":"你好","subtitle":"副标题","body":"正文"}}`)
	notePayload, err := protocol.DecodePayload(noteRaw)
	if err != nil {
		t.Fatal(err)
	}
	appName, title, body, ok := appNoteText(notePayload.AppNotification)
	if !ok || appName != "微信" || title != "你好" || body != "副标题\n正文" {
		t.Fatalf("decoded app = %q %q %q", appName, title, body)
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
