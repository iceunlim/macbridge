# 勿扰单向同步

Mac 的勿扰或睡眠专注打开时，Linux 打开勿扰。Linux 只有这一个开关，不区分 Mac 上的专注名称。Linux 自己的勿扰不会回写到 Mac。

工作、个人和其他自定专注不改变 Linux。

## 状态

Mac 从 `~/Library/DoNotDisturb/DB/Assertions.json` 读取当前断言。下面两个模式标识任一存在，视为静音：

- `com.apple.donotdisturb.mode.default`
- `com.apple.sleep.sleep-mode`

文件写坏或暂时读不到时，保持上一次成功读到的值，不发事件。只有这个布尔值发生变化才发送。会话刚建立时再发一次当前值，让后上线的 Linux 对齐；同一次会话里相同的值不重复发。

Linux 用 `org.gnome.desktop.notifications` 的 `show-banners`。`false` 表示勿扰打开。守护进程调用 `gsettings`，不经过 Shell 扩展，扩展重载时勿扰仍然有效。

## 锁存

Linux 把锁存记在配置目录的 `focus-latch.json`，避免守护进程重启后忘掉是谁打开的勿扰。

| 收到的 Mac 状态 | 锁存 | Linux 动作 |
|---|---|---|
| 打开 | 未被用户压下 | 打开勿扰，记为 MacBridge 打开 |
| 打开 | 已被用户压下 | 不动。等 Mac 先退出再进入，才再次打开 |
| 关闭 | 当前是 MacBridge 打开的 | 关掉勿扰，清掉锁存 |
| 关闭 | 不是 MacBridge 打开的 | 不动，保留用户自己打开的勿扰 |

用户在 Mac 仍静音时手动关掉 Linux 勿扰：锁存改为压下，不再拥有这次开关。之后 Mac 退出不会再关一次。Mac 下次重新进入勿扰或睡眠，Linux 再次打开。

用户在 Mac 未静音时自己打开 Linux 勿扰：锁存不拥有它。Mac 之后的退出不会把它关掉。

守护进程自己写入 `gsettings` 触发的变更不算用户操作。

## 不做的事

- 不把 Linux 勿扰写回 Mac。系统的 `donotdisturbd` 拒绝没有私有权限的连接，无障碍点击控制中心会弹出界面且随系统版本断开。
- 不跟随 Mac 的休眠、睡眠或锁屏。
- 两端分别通过「同步勿扰」开关控制：Mac 关闭则所有 Linux 不再跟随；单台 Linux 关闭则仅该台不跟随。

## 实现位置

- 协议字段：`dnd_state`，正文 `dnd.enabled`。Mac 发送，Linux 接收。
- Mac 解析与监听：`FocusSilence`、`FocusWatcher`。
- Linux 锁存与 `gsettings`：`internal/linux/focus.go`。
