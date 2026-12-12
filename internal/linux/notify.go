package linux

import (
	"context"
	"fmt"
	"log/slog"
	"sync"

	"github.com/godbus/dbus/v5"

	"github.com/iceunlim/macbridge/internal/protocol"
)

const (
	dbusNotifDest = "org.freedesktop.Notifications"
	dbusNotifPath = "/org/freedesktop/Notifications"
	dbusNotifIfc  = "org.freedesktop.Notifications"
)

// Notifier 通过 FreeDesktop D-Bus 接口发送 GNOME 原生通知并处理按钮回调。
type Notifier struct {
	logger       *slog.Logger
	onCopyOTP    func(otp string)
	mu           sync.Mutex
	conn         *dbus.Conn
	otpActions   map[uint32]string // notification_id -> otp_code
	activeCalls  map[string]uint32 // call_id -> notification_id
	closedSignal chan struct{}
}

// NewNotifier 创建 D-Bus 通知器；若当前会话无桌面总线，优雅降级且不中断守护进程。
func NewNotifier(logger *slog.Logger, onCopyOTP func(otp string)) *Notifier {
	if logger == nil {
		logger = slog.Default()
	}
	return &Notifier{
		logger:      logger,
		onCopyOTP:   onCopyOTP,
		otpActions:  make(map[uint32]string),
		activeCalls: make(map[string]uint32),
	}
}

// Start 连接 Session D-Bus 并监听 ActionInvoked / NotificationClosed 信号。
func (n *Notifier) Start(ctx context.Context) {
	conn, err := dbus.ConnectSessionBus()
	if err != nil {
		n.logger.Warn("session D-Bus unavailable, notifications degraded", "err", err)
		return
	}

	n.mu.Lock()
	n.conn = conn
	n.mu.Unlock()

	_ = conn.AddMatchSignal(
		dbus.WithMatchInterface(dbusNotifIfc),
		dbus.WithMatchMember("ActionInvoked"),
	)
	_ = conn.AddMatchSignal(
		dbus.WithMatchInterface(dbusNotifIfc),
		dbus.WithMatchMember("NotificationClosed"),
	)

	sigCh := make(chan *dbus.Signal, 32)
	conn.Signal(sigCh)

	go func() {
		defer func() {
			conn.RemoveSignal(sigCh)
			_ = conn.Close()
		}()
		for {
			select {
			case <-ctx.Done():
				return
			case sig, ok := <-sigCh:
				if !ok || sig == nil {
					return
				}
				n.handleSignal(sig)
			}
		}
	}()
}

func (n *Notifier) handleSignal(sig *dbus.Signal) {
	switch sig.Name {
	case dbusNotifIfc + ".ActionInvoked":
		if len(sig.Body) < 2 {
			return
		}
		id, ok1 := sig.Body[0].(uint32)
		actionKey, ok2 := sig.Body[1].(string)
		if !ok1 || !ok2 {
			return
		}
		if actionKey == "copy_otp" {
			n.mu.Lock()
			otp := n.otpActions[id]
			n.mu.Unlock()
			if otp != "" && n.onCopyOTP != nil {
				n.onCopyOTP(otp)
			}
		}
	case dbusNotifIfc + ".NotificationClosed":
		if len(sig.Body) < 1 {
			return
		}
		id, ok := sig.Body[0].(uint32)
		if !ok {
			return
		}
		n.mu.Lock()
		delete(n.otpActions, id)
		for cid, nid := range n.activeCalls {
			if nid == id {
				delete(n.activeCalls, cid)
			}
		}
		n.mu.Unlock()
	}
}

// SendRaw 发送一条原生 GNOME 通知并返回通知 ID。
func (n *Notifier) SendRaw(appName string, replacesID uint32, appIcon, summary, body string, actions []string, urgency byte, expireMS int32) (uint32, error) {
	n.mu.Lock()
	conn := n.conn
	n.mu.Unlock()

	if conn == nil {
		return 0, fmt.Errorf("session D-Bus not connected")
	}

	hints := map[string]dbus.Variant{
		"urgency": dbus.MakeVariant(urgency),
	}
	obj := conn.Object(dbusNotifDest, dbus.ObjectPath(dbusNotifPath))
	call := obj.Call(
		dbusNotifIfc+".Notify",
		0,
		appName,
		replacesID,
		appIcon,
		summary,
		body,
		actions,
		hints,
		expireMS,
	)
	if call.Err != nil {
		return 0, call.Err
	}
	var id uint32
	if err := call.Store(&id); err != nil {
		return 0, err
	}
	return id, nil
}

// CloseNotification 关闭指定 ID 的 GNOME 通知。
func (n *Notifier) CloseNotification(id uint32) {
	n.mu.Lock()
	conn := n.conn
	n.mu.Unlock()
	if conn == nil || id == 0 {
		return
	}
	obj := conn.Object(dbusNotifDest, dbus.ObjectPath(dbusNotifPath))
	_ = obj.Call(dbusNotifIfc+".CloseNotification", 0, id).Err
}

// ShouldAutoCopyOTP 在开启自动复制且短信带有验证码时返回应写入本地剪贴板的文本。
func ShouldAutoCopyOTP(enabled bool, sms *protocol.SMSReceived) string {
	if !enabled || sms == nil || sms.OTPCode == "" {
		return ""
	}
	return sms.OTPCode
}

func smsSummary(sms *protocol.SMSReceived) (summary string, actions []string, ok bool) {
	if sms == nil {
		return "", nil, false
	}
	sender := sms.SenderName
	if sender == "" {
		sender = sms.SenderHandle
	}
	if sender == "" {
		sender = Tr("Unknown Number", "未知号码")
	}
	summary = Trf("SMS · %s", "短信 · %s", sender)
	if sms.OTPCode != "" {
		actions = []string{"copy_otp", Trf("Copy OTP (%s)", "复制验证码 (%s)", sms.OTPCode)}
	}
	return summary, actions, true
}

func callCaller(ev *protocol.CallEvent) string {
	if ev == nil {
		return ""
	}
	if ev.CallerName != "" {
		return ev.CallerName
	}
	if ev.CallerHandle != "" {
		return ev.CallerHandle
	}
	return Tr("Unknown Caller", "未知来电")
}

func dismissAction() []string {
	return []string{"dismiss", Tr("Dismiss", "忽略")}
}

func missedCallSummary() string {
	return Tr("Missed Call", "未接来电")
}

func callServiceLabel(ev *protocol.CallEvent) string {
	if ev != nil && ev.Service == "facetime" {
		return Tr("FaceTime Call", "FaceTime 来电")
	}
	return Tr("Incoming Call", "iPhone 来电")
}

func appNoteText(an *protocol.AppNotification) (appName, summary, body string, ok bool) {
	if an == nil {
		return "", "", "", false
	}
	appName = an.AppName
	if appName == "" {
		appName = an.BundleID
	}
	if appName == "" {
		appName = Tr("iPhone Notification", "iPhone 通知")
	}
	summary = an.Title
	if summary == "" {
		summary = appName
	}
	body = an.Body
	if an.Subtitle != "" {
		if body != "" {
			body = an.Subtitle + "\n" + body
		} else {
			body = an.Subtitle
		}
	}
	return appName, summary, body, true
}

// NotifySMS 将短信渲染为 GNOME 原生通知，包含可选的「复制验证码」交互按钮。
func (n *Notifier) NotifySMS(sms *protocol.SMSReceived) {
	summary, actions, ok := smsSummary(sms)
	if !ok {
		return
	}
	id, err := n.SendRaw(Tr("Messages", "iPhone 信息"), 0, "mail-message-new-symbolic", summary, sms.Body, actions, 1, -1)
	if err != nil {
		n.logger.Warn("send sms notification failed", "err", err)
		return
	}
	if sms.OTPCode != "" {
		n.mu.Lock()
		n.otpActions[id] = sms.OTPCode
		n.mu.Unlock()
	}
}

// NotifyCall 根据来电状态弹出或关闭 GNOME 通知（振铃用 critical 持久显示，挂断自动关闭）。
func (n *Notifier) NotifyCall(ev *protocol.CallEvent) {
	if ev == nil {
		return
	}
	caller := callCaller(ev)
	n.mu.Lock()
	existingID := n.activeCalls[ev.CallID]
	n.mu.Unlock()

	switch ev.State {
	case "ringing":
		svc := callServiceLabel(ev)
		id, err := n.SendRaw(svc, existingID, "call-start-symbolic", svc, caller, dismissAction(), 2, 0)
		if err != nil {
			n.logger.Warn("send ringing notification failed", "err", err)
			return
		}
		n.mu.Lock()
		n.activeCalls[ev.CallID] = id
		n.mu.Unlock()
	case "answered", "ended":
		if existingID != 0 {
			n.CloseNotification(existingID)
		}
	case "missed":
		_, err := n.SendRaw(Tr("Phone", "iPhone 电话"), existingID, "call-missed-symbolic", missedCallSummary(), caller, nil, 1, -1)
		if err != nil {
			n.logger.Warn("send missed call notification failed", "err", err)
		}
		n.mu.Lock()
		delete(n.activeCalls, ev.CallID)
		n.mu.Unlock()
	}
}

// NotifyApp 将 iPhone 第三方 App 通知渲染为 GNOME 原生通知。
func (n *Notifier) NotifyApp(an *protocol.AppNotification) {
	appName, summary, body, ok := appNoteText(an)
	if !ok {
		return
	}
	if _, err := n.SendRaw(appName, 0, "phone-symbolic", summary, body, nil, 1, -1); err != nil {
		n.logger.Warn("send app notification failed", "app", appName, "err", err)
	}
}
