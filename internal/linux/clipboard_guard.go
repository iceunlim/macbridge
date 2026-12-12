package linux

import (
	"sync"
	"time"
)

// ClipboardGuard 通过内容 SHA-256 + 短时间窗防止双端剪贴板同步死循环。
type ClipboardGuard struct {
	mu       sync.Mutex
	ttl      time.Duration
	injected map[string]time.Time
}

// NewClipboardGuard 创建一个默认 TTL 为 3 秒的防回环守卫。
func NewClipboardGuard(ttl time.Duration) *ClipboardGuard {
	if ttl <= 0 {
		ttl = 3 * time.Second
	}
	return &ClipboardGuard{
		ttl:      ttl,
		injected: make(map[string]time.Time),
	}
}

// MarkInjected 在将远端剪贴板写入本地前登记其哈希。
func (g *ClipboardGuard) MarkInjected(sha256Hex string) {
	g.mu.Lock()
	defer g.mu.Unlock()

	now := time.Now()
	g.cleanupLocked(now)
	g.injected[sha256Hex] = now.Add(g.ttl)
}

// ShouldIgnoreLocalChange 检查本地剪贴板变更是否源自刚注入的远端内容。
func (g *ClipboardGuard) ShouldIgnoreLocalChange(sha256Hex string) bool {
	g.mu.Lock()
	defer g.mu.Unlock()

	now := time.Now()
	g.cleanupLocked(now)
	exp, ok := g.injected[sha256Hex]
	return ok && now.Before(exp)
}

func (g *ClipboardGuard) cleanupLocked(now time.Time) {
	for k, exp := range g.injected {
		if !now.Before(exp) {
			delete(g.injected, k)
		}
	}
}
