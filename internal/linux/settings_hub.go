package linux

import (
	"bytes"
	"encoding/json"
	"os"
	"sync"

	"github.com/iceunlim/macbridge/internal/protocol"
)

// SettingsHub 记住 Linux 看到的共享设置。
// Mac 离线期间的本地修改会标成 dirty，会话恢复后先提交，避免被 Mac 上的旧设置盖掉。
type SettingsHub struct {
	mu      sync.Mutex
	current protocol.SharedSettings
	have    bool
	dirty   bool
}

type storedSharedSettings struct {
	Dirty    bool                    `json:"dirty"`
	Have     bool                    `json:"have"`
	Settings protocol.SharedSettings `json:"settings"`
}

func (h *SettingsHub) OnMac(settings protocol.SharedSettings) (apply bool, sendLocal bool) {
	h.mu.Lock()
	defer h.mu.Unlock()
	if h.dirty {
		if sharedSettingsEqual(h.current, settings) {
			h.dirty = false
			h.current = settings
			h.have = true
			return true, false
		}
		return false, true
	}
	h.current = settings
	h.have = true
	return true, false
}

func (h *SettingsHub) OnLocal(settings protocol.SharedSettings) {
	h.mu.Lock()
	h.current = settings
	h.have = true
	h.dirty = true
	h.mu.Unlock()
}

func (h *SettingsHub) Current() (protocol.SharedSettings, bool) {
	h.mu.Lock()
	defer h.mu.Unlock()
	return h.current, h.have
}

func (h *SettingsHub) Pending() (protocol.SharedSettings, bool) {
	h.mu.Lock()
	defer h.mu.Unlock()
	if !h.dirty {
		return protocol.SharedSettings{}, false
	}
	return h.current, true
}

func (h *SettingsHub) Load(path string) {
	raw, err := os.ReadFile(path)
	if err != nil {
		return
	}
	var stored storedSharedSettings
	if err := json.Unmarshal(raw, &stored); err != nil || !stored.Have {
		return
	}
	h.mu.Lock()
	h.current = stored.Settings
	h.have = true
	h.dirty = stored.Dirty
	h.mu.Unlock()
}

func (h *SettingsHub) Save(path string) {
	h.mu.Lock()
	stored := storedSharedSettings{Dirty: h.dirty, Settings: h.current, Have: h.have}
	h.mu.Unlock()
	if !stored.Have {
		return
	}
	raw, err := json.MarshalIndent(stored, "", "  ")
	if err != nil {
		return
	}
	_ = os.WriteFile(path, append(raw, '\n'), 0o600)
}

func sharedSettingsEqual(a, b protocol.SharedSettings) bool {
	left, errA := json.Marshal(a)
	right, errB := json.Marshal(b)
	if errA != nil || errB != nil {
		return false
	}
	return bytes.Equal(left, right)
}
