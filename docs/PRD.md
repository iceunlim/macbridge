# 需求

产品行为以 [design.md](design.md) 为准。勿扰锁存在 [focus-sync.md](focus-sync.md)。

## 目标

把一台常开的 Mac 当作 iPhone 连续互通的桥，让 GNOME 上的剪贴板、短信、来电和勿扰跟这台 Mac 走。一台 Mac 可以接多台 Linux，默认走局域网直连，中继只是可选备用。Linux 端只支持 GNOME Shell 51。

## 要求

- 任意一台已连接设备上的复制，可以在其他已连接设备上粘贴。后写入的内容覆盖前面的。
- 新短信和新来电发给每一台在线 Linux，同一条不重复。离线期间的不补发。
- 来电在 Linux 上显示 15 秒后消失。未接来电另发一条普通通知。
- Mac 进入勿扰或睡眠专注时，GNOME 进入勿扰。其他专注不管。Linux 不回写 Mac。
- 验证码规则和剪贴板上限只由 Mac 保存。Linux 经局域网或已启用的中继向 Mac 读取和修改。中继不保存规则。
- 同一局域网默认直连。Mac 用 mDNS 公告，Linux 只连接已配对的那一台。中继可关，关掉后仍可同步。
- 剪贴板整包发送。超过当前通道上限的内容丢弃，不再分片拉取。
- 中继只转发密文。

## 不做

- 不推送 iPhone 的其他应用通知。
- 不在 Linux 上回复短信或接听电话。
- 不支持 GNOME Shell 51 以外的桌面。
- 不同步休眠、锁屏、日历、正在播放、电量和文件。

## 运行环境

- Mac：macOS 15 及以上，菜单栏程序。
- Linux：GNOME Shell 51，Wayland。剪贴板由 Shell 扩展经 `Meta.Selection` 和 `St.Clipboard` 完成。通知和勿扰由守护进程完成。
- 部署物是 Mac 应用、Linux 静态二进制和扩展目录。Linux 上不需要安装 Go 或 Swift。
