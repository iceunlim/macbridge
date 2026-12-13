# MacBridge

Mac 菜单栏程序、Linux 用户级守护进程，以及 GNOME Shell 51 扩展。Mac 为主，经中继连接多台 Linux。剪贴板双向同步，短信、来电和勿扰由 Mac 单向发给 Linux。中继只转发密文。

## 构建与检查

- 三端独立版本号在仓库根目录 `versions.json`（`mac`、`linux`、`relay`），发布标签分别为 `mac-v*`、`linux-v*`、`relay-v*`。
- Mac 应用：`bash macos-agent/scripts/build_app.sh`。测试在 `macos-agent` 目录执行 `swift test`。
- Linux：`go test ./...`。
- GNOME 文案：`bash gnome-extension/scripts/compile-translations.sh`。

## 开关与文案

四个同步开关在两端同名：「同步剪贴板」「同步短信」「同步来电」「同步勿扰」。两端都不设单独的暂停按钮。

- Mac 是主开关：关掉表示这台 Mac 停止向所有 Linux 提供该项服务；Linux 菜单对应项显示「（Mac 已关闭）」并置灰，但保留 Linux 本机偏好。
- Linux 是从开关：关掉只表示这台 Linux 不参与该项同步，保存在本机 `config.json`，不影响 Mac 和其他 Linux。
- Linux 的「自动复制验证码」留在菜单里，在「同步短信」未生效时置灰。

状态用短标题：已连接、正在连接、未连接、未配对、配置异常。等待对端时 Mac 写「等待 Linux」，Linux 写「等待 Mac」。

规则（验证码正则、额外关键词、排除号码、剪贴板上限）只由 Mac 保存。Linux 经中继向 Mac 请求读写。Mac 不在线时无法保存。中继地址只属于各自本机。

剪贴板正文走二进制帧。文本和文件清单超过 512 字节时做 raw DEFLATE。同一局域网优先直连，断线后回到中继。超过 256 KiB 的内容先发要约，本机真正粘贴时再按 64 KiB 拉取。大块内容可以标成临时项，避免第三方剪贴板历史提前读走。剪贴板历史默认关闭；打开后只存在这台 Mac 上，Mac 和 Linux 都能浏览并重新粘贴，自动清理时保留置顶条目。已忽略的应用不会被记录。

Mac 和 GNOME 顶栏共用单色无限循环符号（Mac `MenuSymbol` 模板图，GNOME `icons/macbridge-symbolic.svg`）。

## 登录后启动

Mac 用 `SMAppService.mainApp`，开关在设置里的「登录时打开」。Linux 守护进程是绑定图形会话的用户级 systemd 服务。
