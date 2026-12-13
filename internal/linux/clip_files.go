package linux

import (
	"archive/tar"
	"bytes"
	"crypto/rand"
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"errors"
	"fmt"
	"io"
	"net/url"
	"os"
	"path"
	"path/filepath"
	"sort"
	"strings"
	"time"

	"github.com/iceunlim/macbridge/internal/protocol"
)

const (
	clipboardCacheKeep = 5
	clipboardCacheAge  = 30 * time.Minute
)

var (
	ErrClipboardSkipped    = errors.New("clipboard skipped")
	ErrClipboardTooLarge   = errors.New("clipboard exceeds size limit")
	ErrUnsafeClipboardPath = errors.New("unsafe clipboard path")
	ErrSymlinkEscape       = errors.New("symlink escapes clipboard root")
	ErrClipboardHash       = errors.New("clipboard hash mismatch")
)

// ClipKinds 是 Mac 下发的四类剪贴板开关。
type ClipKinds struct {
	Text  bool
	RTF   bool
	Image bool
	Files bool
}

func (k ClipKinds) allows(mime string) bool {
	switch clipboardClass(mime) {
	case clipFiles:
		return k.Files
	case clipImage:
		return k.Image
	case clipHTML:
		return k.RTF
	case clipText:
		return k.Text
	default:
		return false
	}
}

const (
	clipOther = iota
	clipText
	clipHTML
	clipImage
	clipFiles
)

func clipboardClass(mime string) int {
	m := strings.ToLower(strings.TrimSpace(mime))
	if i := strings.IndexByte(m, ';'); i >= 0 {
		m = strings.TrimSpace(m[:i])
	}
	switch {
	case m == protocol.MIMEClipboardFiles || m == "text/uri-list" || m == "x-special/gnome-copied-files":
		return clipFiles
	case m == protocol.MIMEClipboardHTML:
		return clipHTML
	case m == "image/png" || m == "image/jpeg" || m == "image/tiff":
		return clipImage
	case m == "text/plain" || strings.HasPrefix(m, "text/"):
		return clipText
	default:
		return clipOther
	}
}

// ParseClipboardFileList 从 text/uri-list 或 gnome-copied-files 里取出本地路径。
func ParseClipboardFileList(mime, text string) ([]string, error) {
	text = strings.ReplaceAll(text, "\r\n", "\n")
	text = strings.ReplaceAll(text, "\r", "\n")
	lines := strings.Split(text, "\n")
	if len(lines) > 0 && (lines[0] == "copy" || lines[0] == "cut") {
		lines = lines[1:]
	}
	var paths []string
	seen := map[string]struct{}{}
	for _, line := range lines {
		line = strings.TrimSpace(line)
		if line == "" || strings.HasPrefix(line, "#") {
			continue
		}
		if !strings.HasPrefix(strings.ToLower(line), "file://") {
			continue
		}
		p, err := fileURIToPath(line)
		if err != nil {
			return nil, err
		}
		if _, ok := seen[p]; ok {
			continue
		}
		seen[p] = struct{}{}
		paths = append(paths, p)
	}
	if len(paths) == 0 {
		return nil, fmt.Errorf("%w: no file uris", ErrClipboardSkipped)
	}
	return paths, nil
}

func fileURIToPath(raw string) (string, error) {
	u, err := url.Parse(raw)
	if err != nil || !strings.EqualFold(u.Scheme, "file") {
		return "", ErrUnsafeClipboardPath
	}
	if u.Host != "" && u.Host != "localhost" {
		return "", ErrUnsafeClipboardPath
	}
	if u.Path == "" {
		return "", ErrUnsafeClipboardPath
	}
	return path.Clean(u.Path), nil
}

func pathToFileURI(p string) string {
	return (&url.URL{Scheme: "file", Path: p}).String()
}

type tarItem struct {
	name string
	dir  bool
	data []byte
}

// PackClipboardFiles 把本地文件打成相对路径的 tar。sha256 用条目内容而不是 tar 头，避免两端打包差异。
// maxBytes 为 NoClipLimit（负数）时不设总大小上限；为 0 时使用中继默认上限。
func PackClipboardFiles(paths []string, maxBytes int64) (tarBytes []byte, names []string, sum string, err error) {
	if maxBytes == 0 {
		maxBytes = protocol.MaxClipboardBytes
	}
	bounded := maxBytes > 0
	var items []tarItem
	seenName := map[string]struct{}{}
	var total int64
	for _, p := range paths {
		fi, err := os.Lstat(p)
		if err != nil {
			return nil, nil, "", err
		}
		src := p
		if fi.Mode()&os.ModeSymlink != 0 {
			resolved, err := filepath.EvalSymlinks(p)
			if err != nil {
				return nil, nil, "", err
			}
			fi, err = os.Lstat(resolved)
			if err != nil {
				return nil, nil, "", err
			}
			if fi.Mode()&os.ModeSymlink != 0 {
				return nil, nil, "", ErrSymlinkEscape
			}
			src = resolved
		}
		base := filepath.Base(p)
		if !validTopName(base) {
			return nil, nil, "", ErrUnsafeClipboardPath
		}
		if _, ok := seenName[base]; ok {
			return nil, nil, "", fmt.Errorf("%w: duplicate %s", ErrUnsafeClipboardPath, base)
		}
		seenName[base] = struct{}{}
		names = append(names, base)
		if fi.IsDir() {
			budget := int64(protocol.NoClipLimit)
			if bounded {
				budget = maxBytes - total
			}
			collected, n, err := collectDir(src, base, budget)
			if err != nil {
				return nil, nil, "", err
			}
			total += n
			items = append(items, collected...)
			continue
		}
		if !fi.Mode().IsRegular() {
			return nil, nil, "", ErrUnsafeClipboardPath
		}
		data, err := os.ReadFile(src)
		if err != nil {
			return nil, nil, "", err
		}
		if bounded && int64(len(data)) > maxBytes-total {
			return nil, nil, "", ErrClipboardTooLarge
		}
		total += int64(len(data))
		items = append(items, tarItem{name: base, data: data})
	}
	if len(items) == 0 {
		return nil, nil, "", ErrClipboardSkipped
	}
	sort.Slice(items, func(i, j int) bool { return items[i].name < items[j].name })
	sum = canonicalFileHash(items)
	var buf bytes.Buffer
	tw := tar.NewWriter(&buf)
	for _, it := range items {
		if err := validateTarName(it.name); err != nil {
			return nil, nil, "", err
		}
		hdr := &tar.Header{
			Name:     it.name,
			Mode:     0o644,
			ModTime:  time.Unix(0, 0).UTC(),
			Typeflag: tar.TypeReg,
		}
		if it.dir {
			hdr.Typeflag = tar.TypeDir
			hdr.Mode = 0o755
			if !strings.HasSuffix(hdr.Name, "/") {
				hdr.Name += "/"
			}
		} else {
			hdr.Size = int64(len(it.data))
		}
		if err := tw.WriteHeader(hdr); err != nil {
			return nil, nil, "", err
		}
		if !it.dir {
			if _, err := tw.Write(it.data); err != nil {
				return nil, nil, "", err
			}
		}
	}
	if err := tw.Close(); err != nil {
		return nil, nil, "", err
	}
	if bounded && int64(buf.Len()) > maxBytes && total > maxBytes {
		return nil, nil, "", ErrClipboardTooLarge
	}
	return buf.Bytes(), names, sum, nil
}

func collectDir(root, base string, budget int64) ([]tarItem, int64, error) {
	var items []tarItem
	var total int64
	err := filepath.WalkDir(root, func(path string, d os.DirEntry, err error) error {
		if err != nil {
			return err
		}
		rel, err := filepath.Rel(root, path)
		if err != nil {
			return err
		}
		rel = filepath.ToSlash(rel)
		name := base
		if rel != "." {
			name = base + "/" + rel
		}
		info, err := d.Info()
		if err != nil {
			return err
		}
		if info.Mode()&os.ModeSymlink != 0 {
			target, err := os.Readlink(path)
			if err != nil {
				return err
			}
			abs := target
			if !filepath.IsAbs(target) {
				abs = filepath.Join(filepath.Dir(path), target)
			}
			if !pathInside(root, filepath.Clean(abs)) {
				return ErrSymlinkEscape
			}
			return nil
		}
		if info.IsDir() {
			items = append(items, tarItem{name: strings.TrimSuffix(name, "/"), dir: true})
			return nil
		}
		if !info.Mode().IsRegular() {
			return nil
		}
		data, err := os.ReadFile(path)
		if err != nil {
			return err
		}
		if budget >= 0 && int64(len(data)) > budget-total {
			return ErrClipboardTooLarge
		}
		total += int64(len(data))
		items = append(items, tarItem{name: name, data: data})
		return nil
	})
	return items, total, err
}

func validTopName(name string) bool {
	return name != "" && name != "." && name != ".." && !strings.Contains(name, "/") && !strings.Contains(name, "\\") && !strings.Contains(name, "\x00")
}

func pathInside(root, candidate string) bool {
	root = filepath.Clean(root)
	candidate = filepath.Clean(candidate)
	if candidate == root {
		return true
	}
	sep := string(os.PathSeparator)
	if !strings.HasSuffix(root, sep) {
		root += sep
	}
	return strings.HasPrefix(candidate, root)
}

func validateTarName(name string) error {
	clean := path.Clean(strings.TrimSuffix(name, "/"))
	if name == "" || strings.HasPrefix(name, "/") || strings.Contains(name, "\\") || strings.Contains(name, "\x00") {
		return ErrUnsafeClipboardPath
	}
	if clean == "." || clean == ".." || strings.HasPrefix(clean, "../") || path.IsAbs(clean) {
		return ErrUnsafeClipboardPath
	}
	for _, part := range strings.Split(clean, "/") {
		if part == "" || part == "." || part == ".." {
			return ErrUnsafeClipboardPath
		}
	}
	return nil
}

// canonicalFileHash 按文件名排序后哈希名字和内容，不包含 tar 头里的时间戳。
func canonicalFileHash(items []tarItem) string {
	sorted := append([]tarItem(nil), items...)
	sort.Slice(sorted, func(i, j int) bool { return sorted[i].name < sorted[j].name })
	h := sha256.New()
	for _, it := range sorted {
		name := strings.TrimSuffix(it.name, "/")
		_, _ = h.Write([]byte(name))
		_, _ = h.Write([]byte{0})
		if it.dir {
			_, _ = h.Write([]byte{1})
		} else {
			_, _ = h.Write([]byte{0})
			_, _ = h.Write(it.data)
		}
		_, _ = h.Write([]byte{0})
	}
	return hex.EncodeToString(h.Sum(nil))
}

// ExtractClipboardTar 把 tar 解到 dest。拒绝绝对路径、.. 和符号链接。maxBytes 为负数时不设大小上限。
func ExtractClipboardTar(tarBytes []byte, dest string, maxBytes int64) ([]tarItem, error) {
	if maxBytes == 0 {
		maxBytes = protocol.MaxClipboardBytes
	}
	bounded := maxBytes > 0
	if err := os.MkdirAll(dest, 0o700); err != nil {
		return nil, err
	}
	tr := tar.NewReader(bytes.NewReader(tarBytes))
	var items []tarItem
	var total int64
	for {
		hdr, err := tr.Next()
		if errors.Is(err, io.EOF) {
			break
		}
		if err != nil {
			return nil, err
		}
		switch hdr.Typeflag {
		case tar.TypeReg, tar.TypeRegA, tar.TypeDir:
		default:
			return nil, ErrUnsafeClipboardPath
		}
		if err := validateTarName(hdr.Name); err != nil {
			return nil, err
		}
		rel := strings.TrimSuffix(path.Clean(hdr.Name), "/")
		target := filepath.Join(dest, filepath.FromSlash(rel))
		if !pathInside(dest, target) {
			return nil, ErrUnsafeClipboardPath
		}
		if hdr.Typeflag == tar.TypeDir {
			if err := os.MkdirAll(target, 0o755); err != nil {
				return nil, err
			}
			items = append(items, tarItem{name: rel, dir: true})
			continue
		}
		if hdr.Size < 0 || (bounded && (hdr.Size > maxBytes || total > maxBytes-hdr.Size)) || len(items) > 10000 {
			return nil, ErrClipboardTooLarge
		}
		if err := os.MkdirAll(filepath.Dir(target), 0o755); err != nil {
			return nil, err
		}
		f, err := os.OpenFile(target, os.O_CREATE|os.O_EXCL|os.O_WRONLY, 0o644)
		if err != nil {
			return nil, err
		}
		n, copyErr := io.Copy(f, io.LimitReader(tr, hdr.Size))
		closeErr := f.Close()
		if copyErr != nil {
			return nil, copyErr
		}
		if closeErr != nil {
			return nil, closeErr
		}
		if n != hdr.Size {
			return nil, io.ErrUnexpectedEOF
		}
		total += n
		data, err := os.ReadFile(target)
		if err != nil {
			return nil, err
		}
		items = append(items, tarItem{name: rel, data: data})
	}
	if len(items) == 0 {
		return nil, ErrClipboardSkipped
	}
	return items, nil
}

// ClipboardCacheRoot 是解出来的文件批次目录，放在运行时目录里。
func ClipboardCacheRoot() string {
	if runtimeDir := os.Getenv("XDG_RUNTIME_DIR"); runtimeDir != "" {
		return filepath.Join(runtimeDir, "macbridge-cache")
	}
	return filepath.Join(os.TempDir(), fmt.Sprintf("macbridge-cache-%d", os.Getuid()))
}

// MaterializeClipboardFiles 解包并清理旧批次，返回 file:// 列表。
func MaterializeClipboardFiles(tarBytes []byte, maxBytes int64) (dir, uriText string, names []string, sum string, err error) {
	root := ClipboardCacheRoot()
	if err = os.MkdirAll(root, 0o700); err != nil {
		return "", "", nil, "", err
	}
	var id [16]byte
	if _, err = io.ReadFull(rand.Reader, id[:]); err != nil {
		return "", "", nil, "", err
	}
	dest := filepath.Join(root, hex.EncodeToString(id[:]))
	items, err := ExtractClipboardTar(tarBytes, dest, maxBytes)
	if err != nil {
		_ = os.RemoveAll(dest)
		return "", "", nil, "", err
	}
	sum = canonicalFileHash(items)
	_ = PruneCacheBatches(root, clipboardCacheKeep, clipboardCacheAge)
	entries, err := os.ReadDir(dest)
	if err != nil {
		return "", "", nil, "", err
	}
	sort.Slice(entries, func(i, j int) bool { return entries[i].Name() < entries[j].Name() })
	var uris []string
	for _, entry := range entries {
		names = append(names, entry.Name())
		uris = append(uris, pathToFileURI(filepath.Join(dest, entry.Name())))
	}
	return dest, strings.Join(uris, "\n"), names, sum, nil
}

// PruneCacheBatches 保留最新 keep 批，并删除超过 maxAge 的批次。
func PruneCacheBatches(root string, keep int, maxAge time.Duration) error {
	entries, err := os.ReadDir(root)
	if err != nil {
		if os.IsNotExist(err) {
			return nil
		}
		return err
	}
	type batch struct {
		path string
		mod  time.Time
	}
	var batches []batch
	for _, entry := range entries {
		if !entry.IsDir() {
			continue
		}
		info, err := entry.Info()
		if err != nil {
			continue
		}
		batches = append(batches, batch{path: filepath.Join(root, entry.Name()), mod: info.ModTime()})
	}
	sort.Slice(batches, func(i, j int) bool { return batches[i].mod.After(batches[j].mod) })
	now := time.Now()
	for i, b := range batches {
		if i >= keep || now.Sub(b.mod) > maxAge {
			_ = os.RemoveAll(b.path)
		}
	}
	return nil
}

// BuildOutgoingClipboard 把扩展上报的剪贴板变成可加密发送的元数据和正文。maxBytes 为负数时不设上限。
func BuildOutgoingClipboard(origin string, msg IPCMessage, maxBytes int64, kinds ClipKinds) (*protocol.ClipboardSync, []byte, error) {
	if maxBytes == 0 {
		maxBytes = protocol.MaxClipboardBytes
	}
	mime := msg.MIME
	var payload []byte
	var text string
	if msg.FilePath != "" {
		b, err := ConsumeIPCFile(msg.FilePath, maxBytes)
		if err != nil {
			return nil, nil, err
		}
		payload = b
		if clipboardClass(mime) != clipImage {
			text = string(b)
		}
	} else if msg.Text != "" {
		text = msg.Text
		payload = []byte(text)
	} else if msg.DataB64 != "" {
		b, err := base64.StdEncoding.DecodeString(msg.DataB64)
		if err != nil {
			return nil, nil, err
		}
		payload = b
		if clipboardClass(mime) != clipImage {
			text = string(b)
		}
	}
	if clipboardClass(mime) == clipFiles {
		if !kinds.Files {
			return nil, nil, ErrClipboardSkipped
		}
		paths, err := ParseClipboardFileList(mime, text)
		if err != nil {
			return nil, nil, err
		}
		tarBytes, names, sum, err := PackClipboardFiles(paths, maxBytes)
		if err != nil {
			return nil, nil, err
		}
		return &protocol.ClipboardSync{
			OriginDeviceID: origin,
			MIME:           protocol.MIMEClipboardFiles,
			SHA256:         sum,
			FileNames:      names,
		}, tarBytes, nil
	}
	if !kinds.allows(mime) {
		return nil, nil, ErrClipboardSkipped
	}
	if len(payload) == 0 || (maxBytes > 0 && int64(len(payload)) > maxBytes) {
		if len(payload) == 0 {
			return nil, nil, ErrClipboardSkipped
		}
		return nil, nil, ErrClipboardTooLarge
	}
	return &protocol.ClipboardSync{
		OriginDeviceID: origin,
		MIME:           normalizeOutgoingMIME(mime),
		SHA256:         protocol.SHA256Hex(payload),
		TextFallback:   msg.TextFallback,
	}, payload, nil
}

func normalizeOutgoingMIME(mime string) string {
	if clipboardClass(mime) == clipText && !strings.Contains(strings.ToLower(mime), "html") {
		return protocol.MIMEClipboardPlain
	}
	return mime
}

// PresentIncomingClipboard 把收到的剪贴板变成写给扩展的 IPC。大块内容走临时文件。
func PresentIncomingClipboard(clip *protocol.ClipboardSync, body []byte, maxBytes int64, kinds ClipKinds) (IPCMessage, error) {
	if clip == nil || !kinds.allows(clip.MIME) {
		return IPCMessage{}, ErrClipboardSkipped
	}
	if maxBytes == 0 {
		maxBytes = protocol.MaxClipboardBytes
	}
	raw := body
	if len(raw) == 0 {
		if clip.Text != "" && clipboardClass(clip.MIME) != clipImage && clip.MIME != protocol.MIMEClipboardFiles {
			raw = []byte(clip.Text)
		} else if clip.DataB64 != "" {
			b, err := base64.StdEncoding.DecodeString(clip.DataB64)
			if err != nil {
				return IPCMessage{}, err
			}
			raw = b
		}
	}
	if len(raw) == 0 {
		return IPCMessage{}, ErrClipboardSkipped
	}
	if maxBytes > 0 && int64(len(raw)) > maxBytes && clip.MIME != protocol.MIMEClipboardFiles {
		return IPCMessage{}, ErrClipboardTooLarge
	}
	if clip.MIME == protocol.MIMEClipboardFiles {
		dir, uriText, names, sum, err := MaterializeClipboardFiles(raw, maxBytes)
		if err != nil {
			return IPCMessage{}, err
		}
		if clip.SHA256 != "" && clip.SHA256 != sum {
			_ = os.RemoveAll(dir)
			return IPCMessage{}, ErrClipboardHash
		}
		if len(names) == 0 {
			names = clip.FileNames
		}
		return IPCMessage{
			Type:      "set_clip",
			MIME:      "text/uri-list",
			Text:      uriText,
			FileNames: names,
		}, nil
	}
	if clip.SHA256 != "" && protocol.SHA256Hex(raw) != clip.SHA256 {
		return IPCMessage{}, ErrClipboardHash
	}
	msg := IPCMessage{
		Type:         "set_clip",
		MIME:         clip.MIME,
		TextFallback: clip.TextFallback,
		FileNames:    clip.FileNames,
	}
	if len(raw) > IPCInlineLimit {
		path, err := SpillIPCBytes(raw)
		if err != nil {
			return IPCMessage{}, err
		}
		msg.FilePath = path
		return msg, nil
	}
	if strings.HasPrefix(clip.MIME, "text/") {
		msg.Text = string(raw)
		return msg, nil
	}
	msg.DataB64 = base64.StdEncoding.EncodeToString(raw)
	return msg, nil
}
