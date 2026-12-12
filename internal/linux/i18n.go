package linux

import (
	"fmt"
	"os"
	"strings"
	"sync"
)

var (
	localeMu     sync.RWMutex
	localeForced bool
	localeValue  string
)

// effectiveLocale 读取注入值，否则按 LC_ALL、LC_MESSAGES、LANG 的优先级取第一个非空值。
func effectiveLocale() string {
	localeMu.RLock()
	forced, value := localeForced, localeValue
	localeMu.RUnlock()
	if forced {
		return value
	}
	for _, key := range []string{"LC_ALL", "LC_MESSAGES", "LANG"} {
		if v := strings.TrimSpace(os.Getenv(key)); v != "" {
			return v
		}
	}
	return ""
}

func useChinese() bool {
	return strings.Contains(strings.ToLower(effectiveLocale()), "zh")
}

// Tr 按当前 locale 返回文案。locale 含 zh 时用中文，否则用英文。
func Tr(en, zh string) string {
	if useChinese() {
		return zh
	}
	return en
}

// Trf 按当前 locale 格式化文案。
func Trf(enFmt, zhFmt string, args ...any) string {
	if useChinese() {
		return fmt.Sprintf(zhFmt, args...)
	}
	return fmt.Sprintf(enFmt, args...)
}

// setLocaleOverride 注入 locale，供测试覆盖进程环境。返回的函数恢复原先设置。
func setLocaleOverride(locale string) func() {
	localeMu.Lock()
	prevForced, prevValue := localeForced, localeValue
	localeForced = true
	localeValue = locale
	localeMu.Unlock()
	return func() {
		localeMu.Lock()
		localeForced = prevForced
		localeValue = prevValue
		localeMu.Unlock()
	}
}

func clearLocaleForce() func() {
	localeMu.Lock()
	prevForced, prevValue := localeForced, localeValue
	localeForced = false
	localeValue = ""
	localeMu.Unlock()
	return func() {
		localeMu.Lock()
		localeForced = prevForced
		localeValue = prevValue
		localeMu.Unlock()
	}
}
