package locales

import "embed"

// Linux 守护进程的文案。Mac 用 Localizable.strings，GNOME 用 gettext。
//
//go:embed linux/*.json
var Files embed.FS
