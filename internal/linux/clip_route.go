package linux

import "github.com/iceunlim/macbridge/internal/protocol"

// ClipTransferMode 决定这次剪贴板走整包推送、懒拉取，还是因为超过当前通道上限而丢弃。
// cap 是这条通道的有效上限：对端在局域网上用 lan_max_clip_bytes，否则用 max_clip_bytes。
func ClipTransferMode(size, cap int64) string {
	if size <= 0 || cap <= 0 || size > cap {
		return "drop"
	}
	if size <= int64(protocol.LazyPullThreshold) {
		return "eager"
	}
	return "offer"
}

// RouteCap 返回当前通道允许的单条大小。非正数时用协议默认值。
func RouteCap(onLAN bool, relayCap, lanCap int64) int64 {
	if onLAN {
		if lanCap <= 0 {
			return int64(protocol.DefaultLANMaxClipBytes)
		}
		return lanCap
	}
	if relayCap <= 0 {
		return int64(protocol.MaxClipboardBytes)
	}
	return relayCap
}

// ExtractCap 是读取本机剪贴板时允许的最大字节数。
// 至少有一条局域网会话时取两条上限中的较大值，否则只用中继上限。
func ExtractCap(onLAN bool, relayCap, lanCap int64) int64 {
	relay := RouteCap(false, relayCap, 0)
	if !onLAN {
		return relay
	}
	lan := RouteCap(true, 0, lanCap)
	if lan > relay {
		return lan
	}
	return relay
}
