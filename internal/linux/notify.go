package linux

import (
	"context"
	"fmt"
	"log/slog"
	"sync"
	"time"

	"github.com/godbus/dbus/v5"

	"github.com/iceunlim/macbridge/internal/protocol"
)

const (
	dbusNotifDest = "org.freedesktop.Notifications"
	dbusNotifPath = "/org/freedesktop/Notifications"
	dbusNotifIfc  = "org.freedesktop.Notifications"

	// 响铃比短信醒目，到点由本进程关掉。桌面不一定遵守通知上的超时。
	callRingFor = 15 * time.Second
)

// Notifier 通过 FreeDesktop D-Bus 接口发送 GNOME 原生通知并处理按钮回调。
type Notifier struct {
	logger      *slog.Logger
	onCopyOTP   func(otp string)
	mu          sync.Mutex
	conn        *dbus.Conn
	otpActions  map[uint32]string
	activeCalls map[string]uint32
	callTimers  map[string]*time.Timer
	// ringFor 是响铃通知自动关闭的时间。为零时用 15 秒，测试可以改短。
	ringFor time.Duration
	// schedule 非空时替代 time.AfterFunc，供测试在重新振铃后手动触发旧计时器。
	schedule func(time.Duration, func()) *time.Timer
	// sendNotification 与 closeNotification 非空时替代 D-Bus，供测试注入。默认仍走会话总线。
	sendNotification  func(appName string, replacesID uint32, appIcon, summary, body string, actions []string, urgency byte, expireMS int32) (uint32, error)
	closeNotification func(id uint32)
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
		callTimers:  make(map[string]*time.Timer),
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
		n.forgetCallLocked(id)
		n.mu.Unlock()
	}
}

func (n *Notifier) ringDuration() time.Duration {
	if n.ringFor > 0 {
		return n.ringFor
	}
	return callRingFor
}

// SendRaw 发送一条原生 GNOME 通知并返回通知 ID。
func (n *Notifier) SendRaw(appName string, replacesID uint32, appIcon, summary, body string, actions []string, urgency byte, expireMS int32) (uint32, error) {
	if n.sendNotification != nil {
		return n.sendNotification(appName, replacesID, appIcon, summary, body, actions, urgency, expireMS)
	}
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

// CloseNotification 关闭指定 ID 的桌面通知。
func (n *Notifier) CloseNotification(id uint32) {
	if id == 0 {
		return
	}
	if n.closeNotification != nil {
		n.closeNotification(id)
		return
	}
	n.mu.Lock()
	conn := n.conn
	n.mu.Unlock()
	if conn == nil {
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
		sender = T("linux.notify.unknown_number")
	}
	summary = Tf("linux.notify.sms", sender)
	if sms.OTPCode != "" {
		actions = []string{"copy_otp", Tf("linux.notify.copy_otp", sms.OTPCode)}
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
	return T("linux.notify.unknown_caller")
}

func callServiceLabel(ev *protocol.CallEvent) string {
	if ev != nil && ev.Service == "facetime" {
		return T("linux.notify.facetime")
	}
	return T("linux.notify.incoming")
}

// NotifySMS 将短信渲染为 GNOME 原生通知，包含可选的「复制验证码」交互按钮。
func (n *Notifier) NotifySMS(sms *protocol.SMSReceived) {
	summary, actions, ok := smsSummary(sms)
	if !ok {
		return
	}
	id, err := n.SendRaw(T("linux.notify.messages"), 0, "mail-message-new-symbolic", summary, sms.Body, actions, 1, -1)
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

// NotifyCall 弹出醒目的来电通知，15 秒后关掉。未接是另一条普通通知。
func (n *Notifier) NotifyCall(ev *protocol.CallEvent) {
	if ev == nil || ev.CallID == "" {
		return
	}
	caller := callCaller(ev)
	switch ev.State {
	case "missed":
		n.stopRing(ev.CallID)
		if _, err := n.SendRaw(T("linux.notify.phone"), 0, "call-missed-symbolic", T("linux.notify.missed"), caller, nil, 1, -1); err != nil {
			n.logger.Warn("send missed call notification failed", "err", err)
		}
	case "ringing":
		n.stopRing(ev.CallID)
		id, err := n.SendRaw(T("linux.notify.phone"), 0, "call-start-symbolic", callServiceLabel(ev), caller, nil, 2, int32(n.ringDuration()/time.Millisecond))
		if err != nil {
			n.logger.Warn("send ringing notification failed", "err", err)
			return
		}
		n.armRing(ev.CallID, id)
	default:
		return
	}
}

// NotifyUpdate 在发现新版本时弹出 GNOME 桌面通知。
func (n *Notifier) NotifyUpdate(version string) {
	if version == "" {
		return
	}
	if _, err := n.SendRaw(
		"MacBridge",
		0,
		"software-update-available-symbolic",
		Tf("linux.notify.update_title", version),
		T("linux.notify.update_body"),
		nil,
		1,
		-1,
	); err != nil {
		n.logger.Warn("send update notification failed", "err", err)
	}
}

func (n *Notifier) armRing(callID string, id uint32) {
	n.mu.Lock()
	defer n.mu.Unlock()
	n.activeCalls[callID] = id
	fire := func() { n.closeRingIfCurrent(callID, id) }
	if n.schedule != nil {
		n.callTimers[callID] = n.schedule(n.ringDuration(), fire)
		return
	}
	n.callTimers[callID] = time.AfterFunc(n.ringDuration(), fire)
}

// closeRingIfCurrent 只关掉仍然对应该通知 ID 的响铃。旧计时器晚到时不能关掉新的一轮。
func (n *Notifier) closeRingIfCurrent(callID string, id uint32) {
	n.mu.Lock()
	current, ok := n.activeCalls[callID]
	if !ok || current != id {
		n.mu.Unlock()
		return
	}
	delete(n.activeCalls, callID)
	delete(n.callTimers, callID)
	n.mu.Unlock()
	n.CloseNotification(id)
}

func (n *Notifier) stopRing(callID string) {
	n.mu.Lock()
	id := n.activeCalls[callID]
	timer := n.callTimers[callID]
	delete(n.activeCalls, callID)
	delete(n.callTimers, callID)
	n.mu.Unlock()
	if timer != nil {
		timer.Stop()
	}
	if id != 0 {
		n.CloseNotification(id)
	}
}

// forgetCallLocked 在通知被用户关掉时取消对应的 15 秒计时。调用方需持有 n.mu。
func (n *Notifier) forgetCallLocked(id uint32) {
	for callID, nid := range n.activeCalls {
		if nid != id {
			continue
		}
		if timer := n.callTimers[callID]; timer != nil {
			timer.Stop()
		}
		delete(n.activeCalls, callID)
		delete(n.callTimers, callID)
	}
}
