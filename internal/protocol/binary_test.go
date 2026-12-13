package protocol

import (
	"bytes"
	"errors"
	"strings"
	"testing"
)

func TestRawDeflateKnownVectorRoundTrips(t *testing.T) {
	plain := []byte(RawDeflatePlaintext)
	got, err := DecompressRawDeflate(RawDeflateVector, MaxDecompressedBytes)
	if err != nil {
		t.Fatalf("decompress known vector: %v", err)
	}
	if !bytes.Equal(got, plain) {
		t.Fatalf("known vector plaintext mismatch: %q", got)
	}
	compressed, err := CompressRawDeflate(plain)
	if err != nil {
		t.Fatalf("compress: %v", err)
	}
	if !bytes.Equal(compressed, RawDeflateVector) {
		t.Fatalf("flate output drifted from shared vector:\n got %x\nwant %x", compressed, RawDeflateVector)
	}
	apple, err := DecompressRawDeflate(RawDeflateAppleVector, MaxDecompressedBytes)
	if err != nil {
		t.Fatalf("decompress Apple COMPRESSION_ZLIB output: %v", err)
	}
	if !bytes.Equal(apple, plain) {
		t.Fatalf("Apple vector plaintext mismatch: %q", apple)
	}
}

func TestInnerPlaintextCompressesOnlyUsefulBodies(t *testing.T) {
	text := []byte(strings.Repeat("clipboard text line\n", 40))
	if len(text) < BinaryCompressMin {
		t.Fatalf("fixture shorter than threshold: %d", len(text))
	}
	payload := &Payload{
		Type: MsgTypeClipboard,
		Clipboard: &ClipboardSync{
			OriginDeviceID: "mac",
			MIME:           MIMEClipboardPlain,
			SHA256:         SHA256Hex(text),
			Text:           "should-drop",
			DataB64:        "also-drop",
			TextFallback:   "",
			SourceApp:      "TextEdit",
		},
	}
	raw, err := EncodeInner(payload, text)
	if err != nil {
		t.Fatalf("encode: %v", err)
	}
	if raw[0]&0x01 == 0 {
		t.Fatal("repeated text should be stored compressed")
	}
	decoded, body, err := DecodeInner(raw)
	if err != nil {
		t.Fatalf("decode: %v", err)
	}
	if !bytes.Equal(body, text) {
		t.Fatal("decoded body mismatch")
	}
	if decoded.Clipboard.Text != "" || decoded.Clipboard.DataB64 != "" {
		t.Fatalf("text and data_b64 must be omitted when body is present: %+v", decoded.Clipboard)
	}
	if decoded.Clipboard.SourceApp != "TextEdit" {
		t.Fatalf("source_app = %q", decoded.Clipboard.SourceApp)
	}

	small := []byte("hi")
	smallRaw, err := EncodeInner(&Payload{
		Type:      MsgTypeClipboard,
		Clipboard: &ClipboardSync{OriginDeviceID: "mac", MIME: MIMEClipboardPlain, SHA256: SHA256Hex(small)},
	}, small)
	if err != nil {
		t.Fatal(err)
	}
	if smallRaw[0] != 0 {
		t.Fatal("short text must stay uncompressed")
	}

	image := bytes.Repeat([]byte{0x7f, 0x91}, 400)
	imageRaw, err := EncodeInner(&Payload{
		Type:      MsgTypeClipboard,
		Clipboard: &ClipboardSync{OriginDeviceID: "mac", MIME: "image/png", SHA256: SHA256Hex(image)},
	}, image)
	if err != nil {
		t.Fatal(err)
	}
	if imageRaw[0] != 0 {
		t.Fatal("png must not be compressed")
	}
	_, imageBody, err := DecodeInner(imageRaw)
	if err != nil {
		t.Fatal(err)
	}
	if !bytes.Equal(imageBody, image) {
		t.Fatal("png body changed")
	}
}

func TestDecompressRejectsOutputOverCap(t *testing.T) {
	src := bytes.Repeat([]byte{0}, 64*1024)
	compressed, err := CompressRawDeflate(src)
	if err != nil {
		t.Fatal(err)
	}
	if len(compressed) >= len(src) {
		t.Fatal("zeros should compress")
	}
	_, err = DecompressRawDeflate(compressed, 128)
	if !errors.Is(err, ErrDecompressedTooLarge) {
		t.Fatalf("expected cap error, got %v", err)
	}
}

func TestSealBinaryRoundTripRejectsReplay(t *testing.T) {
	key1 := bytes.Repeat([]byte{0x11}, 32)
	key2 := bytes.Repeat([]byte{0x22}, 32)
	mac, err := NewSessionCipher("sess-bin", RoleMac, key1, key2)
	if err != nil {
		t.Fatal(err)
	}
	linux, err := NewSessionCipher("sess-bin", RoleLinux, key1, key2)
	if err != nil {
		t.Fatal(err)
	}
	body := []byte(strings.Repeat("abc", 200))
	inner, err := EncodeInner(&Payload{
		Type: MsgTypeClipboard,
		Clipboard: &ClipboardSync{
			OriginDeviceID: "linux-1",
			MIME:           MIMEClipboardHTML,
			SHA256:         SHA256Hex(body),
			TextFallback:   "plain",
		},
	}, body)
	if err != nil {
		t.Fatal(err)
	}
	frame, err := linux.SealBinary(inner, "", "spoofed")
	if err != nil {
		t.Fatal(err)
	}
	header, ciphertext, err := DecodeBinaryFrame(frame)
	if err != nil {
		t.Fatal(err)
	}
	header.DeviceID = "real-linux"
	repacked, err := EncodeBinaryFrame(header, ciphertext)
	if err != nil {
		t.Fatal(err)
	}
	plain, err := mac.OpenBinary(repacked)
	if err != nil {
		t.Fatal(err)
	}
	decoded, gotBody, err := DecodeInner(plain)
	if err != nil {
		t.Fatal(err)
	}
	if decoded.Clipboard.TextFallback != "plain" || !bytes.Equal(gotBody, body) {
		t.Fatalf("opened payload = %+v body %d", decoded.Clipboard, len(gotBody))
	}
	if _, err := mac.OpenBinary(repacked); !errors.Is(err, ErrReplayDetected) {
		t.Fatalf("replay error = %v", err)
	}

	sms, err := EncodeInner(&Payload{Type: MsgTypeSMS, SMS: &SMSReceived{MessageID: "m1", SenderHandle: "+1", Body: "hi"}}, []byte("ignored"))
	if err != nil {
		t.Fatal(err)
	}
	if sms[0] != 0 || len(sms) < 5 {
		t.Fatal("non-clipboard body must be dropped")
	}
	smsPayload, smsBody, err := DecodeInner(sms)
	if err != nil {
		t.Fatal(err)
	}
	if smsPayload.SMS.MessageID != "m1" || len(smsBody) != 0 {
		t.Fatalf("sms payload = %+v body %d", smsPayload.SMS, len(smsBody))
	}
}

func TestBinaryFrameRejectsBadVersion(t *testing.T) {
	frame, err := EncodeBinaryFrame(BinaryRouteHeader{SessionID: "s", Dir: DirLinuxToMac, Seq: 1}, bytes.Repeat([]byte{1}, 16))
	if err != nil {
		t.Fatal(err)
	}
	frame[0] = 0x01
	if _, _, err := DecodeBinaryFrame(frame); !errors.Is(err, ErrBinaryFrame) {
		t.Fatalf("bad version error = %v", err)
	}
}

func TestClipTogglesDefaultOnWhenOmitted(t *testing.T) {
	var settings SharedSettings
	if !settings.ClipTextEnabled() || !settings.ClipRTFEnabled() || !settings.ClipImageEnabled() || !settings.ClipFilesEnabled() {
		t.Fatal("omitted clip toggles must default to enabled")
	}
	off := false
	settings.ClipFiles = &off
	if settings.ClipFilesEnabled() || !settings.ClipTextEnabled() {
		t.Fatal("explicit false must stay false and other toggles stay on")
	}
}
