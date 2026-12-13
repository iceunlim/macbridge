package linux

import (
	"encoding/json"
	"fmt"
	"os"
	"strings"
	"sync"

	"github.com/nicksnyder/go-i18n/v2/i18n"
	"golang.org/x/text/language"

	"github.com/iceunlim/macbridge/locales"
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

// T 按 key 取当前语言的模板。缺 key 时回退英文，再缺则返回 key。
func T(key string) string {
	return lookup(key, nil)
}

// Tf 把 Arg0、Arg1 填进模板。
func Tf(key string, args ...any) string {
	data := make(map[string]any, len(args))
	for i, arg := range args {
		data[fmt.Sprintf("Arg%d", i)] = arg
	}
	return lookup(key, data)
}

func lookup(key string, data map[string]any) string {
	bundle := translations()
	if bundle == nil {
		return key
	}
	tag := "en"
	if useChinese() {
		tag = "zh"
	}
	localizer := i18n.NewLocalizer(bundle, tag)
	msg, err := localizer.Localize(&i18n.LocalizeConfig{
		MessageID:    key,
		TemplateData: data,
	})
	if err != nil || msg == "" {
		return key
	}
	return msg
}

var (
	bundleOnce sync.Once
	bundle     *i18n.Bundle
)

func translations() *i18n.Bundle {
	bundleOnce.Do(func() {
		loaded := i18n.NewBundle(language.English)
		loaded.RegisterUnmarshalFunc("json", json.Unmarshal)
		for _, name := range []string{"en.json", "zh.json"} {
			raw, err := locales.Files.ReadFile("linux/" + name)
			if err != nil {
				return
			}
			if _, err := loaded.ParseMessageFileBytes(raw, name); err != nil {
				return
			}
		}
		bundle = loaded
	})
	return bundle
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
