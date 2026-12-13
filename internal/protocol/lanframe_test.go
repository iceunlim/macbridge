package protocol

import (
	"bytes"
	"errors"
	"io"
	"testing"
)

func TestLANFrameRoundTripAndKind(t *testing.T) {
	jsonFrame := []byte(`{"v":1,"op":"lan_ping"}`)
	binFrame := append([]byte{BinaryFrameVersion}, bytes.Repeat([]byte{0x11}, 20)...)
	var buf bytes.Buffer
	if err := WriteLANFrame(&buf, jsonFrame); err != nil {
		t.Fatal(err)
	}
	if err := WriteLANFrame(&buf, binFrame); err != nil {
		t.Fatal(err)
	}
	first, err := ReadLANFrame(&buf)
	if err != nil {
		t.Fatal(err)
	}
	second, err := ReadLANFrame(&buf)
	if err != nil {
		t.Fatal(err)
	}
	if !bytes.Equal(first, jsonFrame) || !LANFrameIsJSON(first) || LANFrameIsBinary(first) {
		t.Fatalf("json frame = %q", first)
	}
	if !bytes.Equal(second, binFrame) || !LANFrameIsBinary(second) || LANFrameIsJSON(second) {
		t.Fatalf("binary frame kind mismatch")
	}
	if _, err := ReadLANFrame(&buf); !errors.Is(err, io.EOF) {
		t.Fatalf("trailing read = %v", err)
	}
}

func TestLANFrameRejectsEmptyAndOverCap(t *testing.T) {
	if err := WriteLANFrame(&bytes.Buffer{}, nil); !errors.Is(err, ErrLANFrame) {
		t.Fatalf("empty write = %v", err)
	}
	var hdr [4]byte
	hdr[0] = 0x01 // 16 MiB + 部分高位，至少大于上限
	// 16 MiB + 1 = 0x01000001
	hdr[0], hdr[1], hdr[2], hdr[3] = 0x01, 0x00, 0x00, 0x01
	_, err := ReadLANFrame(bytes.NewReader(hdr[:]))
	if !errors.Is(err, ErrLANFrame) {
		t.Fatalf("over cap = %v", err)
	}
	var zero [4]byte
	_, err = ReadLANFrame(bytes.NewReader(zero[:]))
	if !errors.Is(err, ErrLANFrame) {
		t.Fatalf("zero length = %v", err)
	}
}

func TestClipChunkBodySurvivesInnerFrame(t *testing.T) {
	chunk := bytes.Repeat([]byte{0xab}, 1000)
	payload := &Payload{
		Type: MsgTypeClipChunk,
		ClipChunk: &ClipChunk{
			OfferID:   "off-1",
			Seq:       0,
			TotalSize: int64(len(chunk)),
			EOF:       true,
		},
	}
	raw, err := EncodeInner(payload, chunk)
	if err != nil {
		t.Fatal(err)
	}
	decoded, body, err := DecodeInner(raw)
	if err != nil {
		t.Fatal(err)
	}
	if decoded.ClipChunk == nil || decoded.ClipChunk.OfferID != "off-1" || !decoded.ClipChunk.EOF {
		t.Fatalf("chunk meta = %+v", decoded.ClipChunk)
	}
	if !bytes.Equal(body, chunk) {
		t.Fatal("clip_chunk body was dropped")
	}
}

func TestLANSettingsDefaultWhenOmitted(t *testing.T) {
	var settings SharedSettings
	if !settings.LANDirectEnabledValue() || !settings.MarkTransientEnabled() {
		t.Fatal("omitted lan toggles must default on")
	}
	if settings.LANClipLimit() != DefaultLANMaxClipBytes {
		t.Fatalf("lan limit = %d", settings.LANClipLimit())
	}
	off := false
	settings.LANDirectEnabled = &off
	settings.LANMaxClipBytes = 1024
	if settings.LANDirectEnabledValue() || settings.LANClipLimit() != 1024 {
		t.Fatal("explicit lan settings were not kept")
	}
}
