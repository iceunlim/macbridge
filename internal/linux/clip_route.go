package linux

import "github.com/iceunlim/macbridge/internal/protocol"

// maxSingleFrameBody 预留 1 MiB 给路由头与元数据，避免单帧 Eager Push 超过帧上限。
const maxSingleFrameBody = int64(protocol.MaxLANFrameBytes - 1024*1024)

// ClipTransferMode 按通道决定直接同步、懒拉取还是跳过：
// - 中继通道：不超过中继直接同步上限时直接推送，超过则跳过（不走公网懒拉取大文件）。
// - 局域网通道：不超过局域网直接同步上限（且放得进单帧）时直接推送，超过全部走不设总上限的 Lazy Pull。
func ClipTransferMode(size int64, onLAN bool, relayDirectCap, lanDirectCap int64) string {
	if size <= 0 {
		return "drop"
	}
	if !onLAN {
		cap := RouteCap(false, relayDirectCap, 0)
		if cap > maxSingleFrameBody {
			cap = maxSingleFrameBody
		}
		if size <= cap {
			return "eager"
		}
		return "drop"
	}
	eagerCap := RouteCap(true, 0, lanDirectCap)
	if eagerCap > maxSingleFrameBody {
		eagerCap = maxSingleFrameBody
	}
	if size <= eagerCap {
		return "eager"
	}
	return "offer"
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

// ExtractCap 返回读取本机剪贴板时的上限。
// 局域网在线时返回 NoClipLimit（不设总上限，超直接同步上限走 Lazy Pull）；仅中继时返回中继上限。
func ExtractCap(onLAN bool, relayCap, _ int64) int64 {
	if onLAN {
		return protocol.NoClipLimit
	}
	return RouteCap(false, relayCap, 0)
}
