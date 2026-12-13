package protocol

import (
	"encoding/binary"
	"errors"
	"io"
)

var ErrLANFrame = errors.New("invalid lan frame")

// WriteLANFrame 写出 4 字节大端长度和 payload。单帧不超过 MaxLANFrameBytes。
// 调用方保证 payload 以 '{' 开头时是 JSON Envelope，以 0x02 开头时是已有的 BinaryFrame。
func WriteLANFrame(w io.Writer, payload []byte) error {
	if len(payload) == 0 || len(payload) > MaxLANFrameBytes {
		return ErrLANFrame
	}
	buf := make([]byte, 4+len(payload))
	binary.BigEndian.PutUint32(buf[:4], uint32(len(payload)))
	copy(buf[4:], payload)
	return writeAll(w, buf)
}

// ReadLANFrame 读取一帧。长度为 0 或超过上限时直接拒绝，不会按声明的长度分配。
func ReadLANFrame(r io.Reader) ([]byte, error) {
	var hdr [4]byte
	if _, err := io.ReadFull(r, hdr[:]); err != nil {
		return nil, err
	}
	n := binary.BigEndian.Uint32(hdr[:])
	if n == 0 || n > MaxLANFrameBytes {
		return nil, ErrLANFrame
	}
	buf := make([]byte, n)
	if _, err := io.ReadFull(r, buf); err != nil {
		return nil, err
	}
	return buf, nil
}

// LANFrameIsJSON 判断去掉长度头之后的第一字节是不是 JSON 对象。
func LANFrameIsJSON(payload []byte) bool {
	return len(payload) > 0 && payload[0] == '{'
}

// LANFrameIsBinary 判断是不是现有的二进制加密帧（版本字节 0x02）。
func LANFrameIsBinary(payload []byte) bool {
	return len(payload) > 0 && payload[0] == BinaryFrameVersion
}

func writeAll(w io.Writer, b []byte) error {
	for len(b) > 0 {
		n, err := w.Write(b)
		if n > 0 {
			b = b[n:]
		}
		if err != nil {
			return err
		}
		if n == 0 {
			return io.ErrShortWrite
		}
	}
	return nil
}
