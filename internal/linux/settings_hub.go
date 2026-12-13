package linux

import (
	"sync"

	"github.com/iceunlim/macbridge/internal/protocol"
)

// SettingsHub 只缓存 Mac（主端）下发的规则与主开关状态。
// Linux 自身的从开关保存在本机 config.json，不存放在这里。
type SettingsHub struct {
	mu      sync.Mutex
	current protocol.SharedSettings
	have    bool
}

// ApplyMaster 用 Mac 下发的最新规则和主开关状态更新缓存。
func (h *SettingsHub) ApplyMaster(settings protocol.SharedSettings) protocol.SharedSettings {
	h.mu.Lock()
	defer h.mu.Unlock()
	h.current = settings
	h.have = true
	return h.current
}

// Current 返回最近一次从 Mac 收到的规则与主开关状态。未收到过时 ok 为 false。
func (h *SettingsHub) Current() (protocol.SharedSettings, bool) {
	h.mu.Lock()
	defer h.mu.Unlock()
	return h.current, h.have
}

// MasterAllows 返回 Mac 主端当前允许的四项同步能力。尚未收到 Mac 状态时默认允许。
func (h *SettingsHub) MasterAllows() (clipboard, sms, calls, focus bool) {
	h.mu.Lock()
	defer h.mu.Unlock()
	if !h.have {
		return true, true, true, true
	}
	return h.current.EnableClipboard, h.current.EnableSMS, h.current.EnableCalls, h.current.EnableFocus
}
