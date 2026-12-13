package linux

import (
	"archive/tar"
	"bytes"
	"encoding/base64"
	"errors"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/iceunlim/macbridge/internal/protocol"
)

func TestPackAndExtractFilesRoundTrip(t *testing.T) {
	root := t.TempDir()
	dir := filepath.Join(root, "notes")
	if err := os.Mkdir(dir, 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(dir, "a.txt"), []byte("hi"), 0o644); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(root, "alone.txt"), []byte("z"), 0o644); err != nil {
		t.Fatal(err)
	}
	outside := filepath.Join(root, "outside.txt")
	if err := os.WriteFile(outside, []byte("nope"), 0o644); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink(outside, filepath.Join(dir, "escape")); err != nil {
		t.Fatal(err)
	}

	_, _, _, err := PackClipboardFiles([]string{dir}, 1024)
	if !errors.Is(err, ErrSymlinkEscape) {
		t.Fatalf("escaping symlink error = %v", err)
	}
	_ = os.Remove(filepath.Join(dir, "escape"))

	tarBytes, names, sum, err := PackClipboardFiles([]string{dir, filepath.Join(root, "alone.txt")}, 1024)
	if err != nil {
		t.Fatal(err)
	}
	if len(names) != 2 || names[0] != "notes" || names[1] != "alone.txt" {
		t.Fatalf("names = %#v", names)
	}
	dest := filepath.Join(t.TempDir(), "out")
	items, err := ExtractClipboardTar(tarBytes, dest, 1024)
	if err != nil {
		t.Fatal(err)
	}
	if canonicalFileHash(items) != sum {
		t.Fatal("canonical hash changed after extract")
	}
	got, err := os.ReadFile(filepath.Join(dest, "notes", "a.txt"))
	if err != nil || string(got) != "hi" {
		t.Fatalf("extracted notes/a.txt = %q err %v", got, err)
	}
	got, err = os.ReadFile(filepath.Join(dest, "alone.txt"))
	if err != nil || string(got) != "z" {
		t.Fatalf("extracted alone.txt = %q err %v", got, err)
	}
}

func TestExtractRejectsPathEscapeAndSymlink(t *testing.T) {
	bad := tarWithHeaders(t, &tar.Header{Name: "../x", Mode: 0o644, Size: 1, Typeflag: tar.TypeReg}, []byte("x"))
	if _, err := ExtractClipboardTar(bad, t.TempDir(), 1024); !errors.Is(err, ErrUnsafeClipboardPath) {
		t.Fatalf("dotdot error = %v", err)
	}
	link := tarWithHeaders(t, &tar.Header{Name: "link", Mode: 0o777, Typeflag: tar.TypeSymlink, Linkname: "/tmp"}, nil)
	if _, err := ExtractClipboardTar(link, t.TempDir(), 1024); !errors.Is(err, ErrUnsafeClipboardPath) {
		t.Fatalf("symlink header error = %v", err)
	}
}

func TestSharedUSTARFixtureUnpacks(t *testing.T) {
	raw, err := base64.StdEncoding.DecodeString(sharedUSTARFixture)
	if err != nil {
		t.Fatal(err)
	}
	items, err := ExtractClipboardTar(raw, t.TempDir(), 1024)
	if err != nil {
		t.Fatal(err)
	}
	if len(items) != 1 || items[0].name != "a.txt" || string(items[0].data) != "hi" {
		t.Fatalf("fixture items = %#v", items)
	}
	if canonicalFileHash(items) != "3b28d9a344056750a53d79f9810686e36885638a50221d6f4811339167f10b3c" {
		t.Fatalf("hash = %s", canonicalFileHash(items))
	}
}

func TestParseFileListAndCachePrune(t *testing.T) {
	paths, err := ParseClipboardFileList("text/uri-list", "file:///tmp/a%20b\n# comment\nfile:///tmp/a%20b\n")
	if err != nil || len(paths) != 1 || paths[0] != "/tmp/a b" {
		t.Fatalf("paths = %#v err %v", paths, err)
	}
	paths, err = ParseClipboardFileList("x-special/gnome-copied-files", "copy\nfile:///var/a\nfile:///var/b\n")
	if err != nil || len(paths) != 2 {
		t.Fatalf("gnome paths = %#v err %v", paths, err)
	}

	root := t.TempDir()
	now := time.Now()
	for i, age := range []time.Duration{time.Minute, 2 * time.Minute, 40 * time.Minute} {
		dir := filepath.Join(root, string(rune('a'+i)))
		if err := os.Mkdir(dir, 0o755); err != nil {
			t.Fatal(err)
		}
		stamp := now.Add(-age)
		if err := os.Chtimes(dir, stamp, stamp); err != nil {
			t.Fatal(err)
		}
	}
	if err := PruneCacheBatches(root, 5, 30*time.Minute); err != nil {
		t.Fatal(err)
	}
	left, err := os.ReadDir(root)
	if err != nil {
		t.Fatal(err)
	}
	if len(left) != 2 {
		t.Fatalf("expected the 40min batch to be removed, left %d", len(left))
	}
}

func TestOutgoingClipboardUsesFileBodyAndSkipsDisabledKinds(t *testing.T) {
	dir := t.TempDir()
	file := filepath.Join(dir, "note.txt")
	if err := os.WriteFile(file, []byte("hello"), 0o644); err != nil {
		t.Fatal(err)
	}
	kinds := ClipKinds{Text: true, RTF: true, Image: true, Files: true}
	clip, body, err := BuildOutgoingClipboard("linux", IPCMessage{
		MIME: "text/uri-list",
		Text: "file://" + file,
	}, 1024*1024, kinds)
	if err != nil {
		t.Fatal(err)
	}
	if clip.MIME != protocol.MIMEClipboardFiles || clip.Text != "" || len(clip.FileNames) != 1 || clip.FileNames[0] != "note.txt" {
		t.Fatalf("clip = %+v", clip)
	}
	if len(body) == 0 || clip.SHA256 == "" {
		t.Fatal("expected tar body and canonical hash")
	}
	kinds.Files = false
	_, _, err = BuildOutgoingClipboard("linux", IPCMessage{MIME: "text/uri-list", Text: "file://" + file}, 1024, kinds)
	if !errors.Is(err, ErrClipboardSkipped) {
		t.Fatalf("disabled files error = %v", err)
	}

	html := strings.Repeat("<b>x</b>", 20)
	clip, body, err = BuildOutgoingClipboard("linux", IPCMessage{MIME: "text/html", Text: html, TextFallback: "x"}, 1024*1024, kinds)
	if err != nil {
		t.Fatal(err)
	}
	if clip.MIME != "text/html" || clip.TextFallback != "x" || string(body) != html || clip.Text != "" {
		t.Fatalf("html clip = %+v body %d", clip, len(body))
	}
}

func TestSpillIPCFileRoundTrip(t *testing.T) {
	t.Setenv("XDG_RUNTIME_DIR", t.TempDir())
	payload := bytes.Repeat([]byte("abc"), IPCInlineLimit)
	path, err := SpillIPCBytes(payload)
	if err != nil || path == "" {
		t.Fatalf("spill path %q err %v", path, err)
	}
	info, err := os.Stat(path)
	if err != nil {
		t.Fatal(err)
	}
	if info.Mode().Perm() != 0o600 {
		t.Fatalf("mode = %o", info.Mode().Perm())
	}
	got, err := ConsumeIPCFile(path, int64(len(payload)))
	if err != nil || !bytes.Equal(got, payload) {
		t.Fatalf("consume err %v len %d", err, len(got))
	}
	if _, err := os.Stat(path); !os.IsNotExist(err) {
		t.Fatal("ipc file should be removed after read")
	}
	if _, err := ConsumeIPCFile(filepath.Join(t.TempDir(), "nope"), 10); !errors.Is(err, ErrUnsafeClipboardPath) {
		t.Fatalf("outside path error = %v", err)
	}
}

func tarWithHeaders(t *testing.T, hdr *tar.Header, body []byte) []byte {
	t.Helper()
	var buf bytes.Buffer
	tw := tar.NewWriter(&buf)
	if err := tw.WriteHeader(hdr); err != nil {
		t.Fatal(err)
	}
	if len(body) > 0 {
		if _, err := tw.Write(body); err != nil {
			t.Fatal(err)
		}
	}
	if err := tw.Close(); err != nil {
		t.Fatal(err)
	}
	return buf.Bytes()
}

const sharedUSTARFixture = "YS50eHQAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAADAwMDA2NDQAMDAwMDAwMAAwMDAwMDAwADAwMDAwMDAwMDAyADAwMDAwMDAwMDAwADAxMDE1NgAgMAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAB1c3RhcgAwMAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAwMDAwMDAwADAwMDAwMDAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAABoaQAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA="
