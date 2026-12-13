package linux

import (
	"context"
	"os/exec"
	"strings"
	"time"
)

// KnownClipboardExtensions 是会在剪贴板变化后立刻读取内容的 GNOME 扩展。
// 懒拉取如果在提供后 500ms 内被读走，多半是它们在自动记历史。
var KnownClipboardExtensions = []string{
	"clipboard-indicator@tudmotu.com",
	"pano@elhan.io",
	"clipboard-history@alexsaveau.dev",
	"gpaste@gnome-shell-extensions.gnome.org",
}

// MatchClipboardExtensions 从 `gsettings get org.gnome.shell enabled-extensions` 的输出里找出已知扩展。
func MatchClipboardExtensions(gsettingsOutput string) []string {
	var hits []string
	for _, id := range KnownClipboardExtensions {
		if strings.Contains(gsettingsOutput, "'"+id+"'") || strings.Contains(gsettingsOutput, "\""+id+"\"") {
			hits = append(hits, id)
		}
	}
	return hits
}

// ScanClipboardManagers 读取当前用户启用的 GNOME 扩展。命令不存在或超时则返回空列表。
func ScanClipboardManagers() []string {
	ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
	defer cancel()
	cmd := exec.CommandContext(ctx, "gsettings", "get", "org.gnome.shell", "enabled-extensions")
	out, err := cmd.Output()
	if err != nil {
		return nil
	}
	return MatchClipboardExtensions(string(out))
}
