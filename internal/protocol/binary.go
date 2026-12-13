package protocol

import (
	"bytes"
	"compress/flate"
	"encoding/binary"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"strings"
)

const (
	// BinaryFrameVersion 是 WebSocket 二进制帧的版本号。JSON 控制帧仍用 ProtocolVersion。
	BinaryFrameVersion  byte = 0x02
	innerFlagCompressed byte = 0x01
)

// RawDeflatePlaintext 与 RawDeflateVector 是 Go compress/flate 产出的共享样本。
// Apple Compression 的 COMPRESSION_ZLIB 是不带 zlib 头的 RFC 1951，必须解出同一明文。
const RawDeflatePlaintext = "MacBridge raw-deflate v1\nclipboard 剪贴板\n"

// RawDeflateVector 是 RawDeflatePlaintext 的 raw DEFLATE 字节（flate.DefaultCompression）。
// RawDeflateAppleVector 是同一明文经 Apple COMPRESSION_ZLIB 压出来的另一份合法 raw DEFLATE。
var RawDeflateVector = []byte{
	0xf2, 0x4d, 0x4c, 0x76, 0x2a, 0xca, 0x4c, 0x49, 0x4f, 0x55, 0x28, 0x4a, 0x2c, 0xd7, 0x4d, 0x49,
	0x4d, 0xcb, 0x49, 0x2c, 0x49, 0x55, 0x28, 0x33, 0xe4, 0x4a, 0xce, 0xc9, 0x2c, 0x48, 0xca, 0x4f,
	0x2c, 0x4a, 0x51, 0x78, 0xda, 0xb9, 0xea, 0xc5, 0x96, 0x2d, 0xcf, 0xe6, 0xee, 0xe7, 0x02, 0x04,
	0x00, 0x00, 0xff, 0xff,
}

// RawDeflateAppleVector 由 macOS Compression 框架对 RawDeflatePlaintext 编码得到。
var RawDeflateAppleVector = []byte{
	0xf3, 0x4d, 0x4c, 0x76, 0x2a, 0xca, 0x4c, 0x49, 0x4f, 0x55, 0x28, 0x4a, 0x2c, 0xd7, 0x4d, 0x49,
	0x4d, 0xcb, 0x49, 0x2c, 0x49, 0x55, 0x28, 0x33, 0xe4, 0x4a, 0xce, 0xc9, 0x2c, 0x48, 0xca, 0x4f,
	0x2c, 0x4a, 0x51, 0x78, 0xda, 0xb9, 0xea, 0xc5, 0x96, 0x2d, 0xcf, 0xe6, 0xee, 0xe7, 0x02, 0x00,
}

var (
	ErrBinaryFrame          = errors.New("invalid binary frame")
	ErrDecompressedTooLarge = errors.New("decompressed payload exceeds limit")
)

// BinaryRouteHeader 是二进制帧里中继能看到的路由头。密文本身不在这里。
type BinaryRouteHeader struct {
	To        string `json:"to,omitempty"`
	DeviceID  string `json:"device_id,omitempty"`
	SessionID string `json:"session_id"`
	Dir       string `json:"dir"`
	Seq       uint64 `json:"seq"`
}

// EncodeBinaryFrame 组装 version + 路由头长度 + JSON 路由头 + 原始密文。
func EncodeBinaryFrame(header BinaryRouteHeader, ciphertext []byte) ([]byte, error) {
	if header.SessionID == "" || header.Dir == "" || header.Seq == 0 {
		return nil, ErrBinaryFrame
	}
	raw, err := json.Marshal(header)
	if err != nil {
		return nil, err
	}
	if len(raw) > 0xffff {
		return nil, fmt.Errorf("%w: route header too large", ErrBinaryFrame)
	}
	if len(ciphertext) < 16 {
		return nil, fmt.Errorf("%w: ciphertext too short", ErrBinaryFrame)
	}
	frame := make([]byte, 3+len(raw)+len(ciphertext))
	frame[0] = BinaryFrameVersion
	binary.BigEndian.PutUint16(frame[1:3], uint16(len(raw)))
	copy(frame[3:], raw)
	copy(frame[3+len(raw):], ciphertext)
	return frame, nil
}

// DecodeBinaryFrame 只解析路由头，密文字节原样返回，供中继改写 device_id 后重打包。
func DecodeBinaryFrame(frame []byte) (BinaryRouteHeader, []byte, error) {
	if len(frame) < 3 || frame[0] != BinaryFrameVersion {
		return BinaryRouteHeader{}, nil, ErrBinaryFrame
	}
	n := int(binary.BigEndian.Uint16(frame[1:3]))
	if n == 0 || len(frame) < 3+n {
		return BinaryRouteHeader{}, nil, ErrBinaryFrame
	}
	var header BinaryRouteHeader
	if err := json.Unmarshal(frame[3:3+n], &header); err != nil {
		return BinaryRouteHeader{}, nil, fmt.Errorf("%w: %v", ErrBinaryFrame, err)
	}
	if header.SessionID == "" || header.Dir == "" || header.Seq == 0 {
		return BinaryRouteHeader{}, nil, ErrBinaryFrame
	}
	ciphertext := frame[3+n:]
	if len(ciphertext) < 16 {
		return BinaryRouteHeader{}, nil, ErrBinaryFrame
	}
	return header, ciphertext, nil
}

// MIMECompressible 判断正文是否允许做 raw DEFLATE。图片和未知类型保持原样。
func MIMECompressible(mime string) bool {
	m := strings.ToLower(strings.TrimSpace(mime))
	if i := strings.IndexByte(m, ';'); i >= 0 {
		m = strings.TrimSpace(m[:i])
	}
	if strings.HasPrefix(m, "text/") {
		return true
	}
	return m == "application/json" || m == MIMEClipboardFiles
}

// CompressRawDeflate 写出 RFC 1951 raw DEFLATE，与 Apple COMPRESSION_ZLIB 对齐。
func CompressRawDeflate(src []byte) ([]byte, error) {
	var buf bytes.Buffer
	w, err := flate.NewWriter(&buf, flate.DefaultCompression)
	if err != nil {
		return nil, err
	}
	if _, err := w.Write(src); err != nil {
		_ = w.Close()
		return nil, err
	}
	if err := w.Close(); err != nil {
		return nil, err
	}
	return buf.Bytes(), nil
}

// DecompressRawDeflate 解压并限制输出大小。超过 maxOut 时返回 ErrDecompressedTooLarge。
func DecompressRawDeflate(src []byte, maxOut int) ([]byte, error) {
	if maxOut <= 0 {
		maxOut = MaxDecompressedBytes
	}
	r := flate.NewReader(bytes.NewReader(src))
	defer r.Close()
	out, err := io.ReadAll(io.LimitReader(r, int64(maxOut)+1))
	if err != nil {
		return nil, err
	}
	if len(out) > maxOut {
		return nil, ErrDecompressedTooLarge
	}
	return out, nil
}

// carriesBinaryBody 表示这类载荷的原文放在内层 body，而不是 JSON。
// clipboard_sync 与 clip_chunk 都走这条路径；其它类型即使传入 body 也会丢掉。
func carriesBinaryBody(typ string) bool {
	return typ == MsgTypeClipboard || typ == MsgTypeClipChunk
}

// EncodeInner 把 Payload JSON 和可选 body 打成内层明文。
// 剪贴板带 body 时从 JSON 去掉 text 和 data_b64，避免和正文重复。
// clip_chunk 的分片字节同样放在 body，不能当成普通控制消息丢掉。
func EncodeInner(p *Payload, body []byte) ([]byte, error) {
	if p == nil {
		return nil, errors.New("nil payload")
	}
	meta := *p
	if !carriesBinaryBody(p.Type) {
		body = nil
	} else if p.Type == MsgTypeClipboard && p.Clipboard != nil && len(body) > 0 {
		clip := *p.Clipboard
		clip.Text = ""
		clip.DataB64 = ""
		meta.Clipboard = &clip
	}
	rawMeta, err := EncodePayload(&meta)
	if err != nil {
		return nil, err
	}
	if uint64(len(rawMeta)) > uint64(^uint32(0)) {
		return nil, errors.New("clipboard metadata too large")
	}
	flags := byte(0)
	payloadBody := body
	mime := ""
	if meta.Clipboard != nil {
		mime = meta.Clipboard.MIME
	}
	if len(body) >= BinaryCompressMin && MIMECompressible(mime) {
		compressed, err := CompressRawDeflate(body)
		if err == nil && len(compressed) > 0 && len(compressed) < len(body) {
			payloadBody = compressed
			flags = innerFlagCompressed
		}
	}
	out := make([]byte, 5+len(rawMeta)+len(payloadBody))
	out[0] = flags
	binary.BigEndian.PutUint32(out[1:5], uint32(len(rawMeta)))
	copy(out[5:], rawMeta)
	copy(out[5+len(rawMeta):], payloadBody)
	return out, nil
}

// DecodeInner 解析内层明文。压缩正文会先解压，并受 MaxDecompressedBytes 限制。
func DecodeInner(raw []byte) (*Payload, []byte, error) {
	if len(raw) < 5 {
		return nil, nil, ErrBinaryFrame
	}
	flags := raw[0]
	if flags&^innerFlagCompressed != 0 {
		return nil, nil, ErrBinaryFrame
	}
	metaLen := binary.BigEndian.Uint32(raw[1:5])
	if uint64(metaLen) > uint64(len(raw)-5) {
		return nil, nil, ErrBinaryFrame
	}
	metaBytes := raw[5 : 5+metaLen]
	body := append([]byte(nil), raw[5+metaLen:]...)
	if flags&innerFlagCompressed != 0 {
		var err error
		body, err = DecompressRawDeflate(body, MaxDecompressedBytes)
		if err != nil {
			return nil, nil, err
		}
	}
	payload, err := DecodePayload(metaBytes)
	if err != nil {
		return nil, nil, err
	}
	return payload, body, nil
}
