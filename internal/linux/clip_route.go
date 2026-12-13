package linux

import "github.com/iceunlim/macbridge/internal/protocol"

// maxSingleFrameBody 预留 1 MiB 给路由头与元数据，单帧正文不超过 63 MiB。
const maxSingleFrameBody = int64(protocol.MaxLANFrameBytes - 1024*1024)

// ClipTransferMode 决定直接同步还是放弃。
// 正文必须大于 0，并且不超过当前通道上限与单帧上限中的较小值，否则丢弃。
func ClipTransferMode(size int64, onLAN bool, relayCap, lanCap int64) string {
	if size <= 0 {
		return "drop"
	}
	if size <= ExtractCap(onLAN, relayCap, lanCap) {
		return "eager"
	}
	return "drop"
}

// RouteCap 返回对应通道的直接同步上限。非正数时用协议默认值。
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

// ExtractCap 返回读取和发送剪贴板时的实际上限，不超过单帧正文上限。
func ExtractCap(onLAN bool, relayCap, lanCap int64) int64 {
	cap := RouteCap(onLAN, relayCap, lanCap)
	if cap > maxSingleFrameBody {
		return maxSingleFrameBody
	}
	return cap
}
