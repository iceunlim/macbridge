package linux

import (
	"bufio"
	"context"
	"crypto/rand"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log/slog"
	"net"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"time"

	"github.com/iceunlim/macbridge/internal/protocol"
)

// IPCInlineLimit 以上的剪贴板不再塞进 NDJSON，改走运行时目录里的 0600 临时文件。
const IPCInlineLimit = 256 * 1024

// IPCMessage 是 Linux 守护进程与 GNOME Shell 扩展之间 NDJSON 本地通信的协议帧。
type IPCMessage struct {
	Type             string                    `json:"type"` // clip_changed | set_clip | status | control | config | config_update | rules_result
	MIME             string                    `json:"mime,omitempty"`
	DataB64          string                    `json:"data_b64,omitempty"`
	Text             string                    `json:"text,omitempty"`
	FilePath         string                    `json:"file_path,omitempty"`
	TextFallback     string                    `json:"text_fallback,omitempty"`
	FileNames        []string                  `json:"file_names,omitempty"`
	Error            string                    `json:"error,omitempty"`
	Transport        string                    `json:"transport,omitempty"`
	Action           string                    `json:"action,omitempty"`
	Connected        bool                      `json:"connected,omitempty"`
	PeerOnline       bool                      `json:"peer_online,omitempty"`
	RelayURL         string                    `json:"relay_url,omitempty"`
	RelayEnabled     *bool                     `json:"relay_enabled,omitempty"`
	LANPeerAddr      *string                   `json:"lan_peer_addr,omitempty"`
	SyncClipboard    *bool                     `json:"sync_clipboard,omitempty"`
	SyncSMS          *bool                     `json:"sync_sms,omitempty"`
	SyncCalls        *bool                     `json:"sync_calls,omitempty"`
	SyncFocus        *bool                     `json:"sync_focus,omitempty"`
	AutoCopyOTP      *bool                     `json:"auto_copy_otp,omitempty"`
	AutoCheckUpdates *bool                     `json:"auto_check_updates,omitempty"`
	Settings         *protocol.SharedSettings  `json:"settings,omitempty"`
	RulesOK          *bool                     `json:"rules_ok,omitempty"`
	RulesError       string                    `json:"rules_error,omitempty"`
	Update           *UpdateStatus             `json:"update,omitempty"`
	Query            string                    `json:"query,omitempty"`
	Limit            int                       `json:"limit,omitempty"`
	Offset           int                       `json:"offset,omitempty"`
	ID               string                    `json:"id,omitempty"`
	OK               *bool                     `json:"ok,omitempty"`
	Items            []protocol.HistorySummary `json:"items,omitempty"`
	DiscoveredPeers  []DiscoveredPeer          `json:"discovered_peers,omitempty"`
	TrustedPeers     []TrustedPeer             `json:"trusted_peers,omitempty"`
	ConnectedIDs     []string                  `json:"connected_ids,omitempty"`
	Host             string                    `json:"host,omitempty"`
	Port             int                       `json:"port,omitempty"`
	DeviceID         string                    `json:"device_id,omitempty"`
	PairState        string                    `json:"pair_state,omitempty"`
	PairCode         string                    `json:"pair_code,omitempty"`
	PeerName         string                    `json:"peer_name,omitempty"`
}

// IPCServer 管理本地 Unix Domain Socket（0600），服务 GNOME Shell 剪贴板扩展。
type IPCServer struct {
	socketPath string
	logger     *slog.Logger
	onMessage  func(IPCMessage)

	mu         sync.Mutex
	clients    map[net.Conn]struct{}
	lastStatus IPCMessage
	lastConfig *IPCMessage
	lastUpdate *IPCMessage
	lastLAN    *IPCMessage
}

func DefaultSocketPath() string {
	if runtimeDir := os.Getenv("XDG_RUNTIME_DIR"); runtimeDir != "" {
		return filepath.Join(runtimeDir, "macbridge-clip.sock")
	}
	return filepath.Join(os.TempDir(), fmt.Sprintf("macbridge-clip-%d.sock", os.Getuid()))
}

func NewIPCServer(socketPath string, logger *slog.Logger, onMessage func(IPCMessage)) *IPCServer {
	if logger == nil {
		logger = slog.Default()
	}
	if socketPath == "" {
		socketPath = DefaultSocketPath()
	}
	return &IPCServer{
		socketPath: socketPath,
		logger:     logger,
		onMessage:  onMessage,
		clients:    make(map[net.Conn]struct{}),
		lastStatus: IPCMessage{Type: "status"},
	}
}

func (s *IPCServer) SocketPath() string {
	return s.socketPath
}

// Run 启动监听并在 ctx 取消时优雅清理 socket 文件。
func (s *IPCServer) Run(ctx context.Context) error {
	_ = os.Remove(s.socketPath)
	if err := os.MkdirAll(filepath.Dir(s.socketPath), 0o700); err != nil {
		return fmt.Errorf("create socket dir: %w", err)
	}

	ln, err := net.Listen("unix", s.socketPath)
	if err != nil {
		return fmt.Errorf("listen unix socket %s: %w", s.socketPath, err)
	}
	if err := os.Chmod(s.socketPath, 0o600); err != nil {
		_ = ln.Close()
		return fmt.Errorf("chmod socket: %w", err)
	}
	s.logger.Info("local IPC socket listening", "path", s.socketPath)

	go func() {
		<-ctx.Done()
		_ = ln.Close()
		_ = os.Remove(s.socketPath)
	}()

	for {
		conn, err := ln.Accept()
		if err != nil {
			if ctx.Err() != nil || errors.Is(err, net.ErrClosed) {
				return nil
			}
			s.logger.Warn("ipc accept error", "err", err)
			continue
		}
		go s.handleConn(ctx, conn)
	}
}

func (s *IPCServer) handleConn(ctx context.Context, conn net.Conn) {
	defer func() {
		s.mu.Lock()
		delete(s.clients, conn)
		s.mu.Unlock()
		_ = conn.Close()
	}()

	s.mu.Lock()
	s.clients[conn] = struct{}{}
	status := s.lastStatus
	config := s.lastConfig
	update := s.lastUpdate
	lan := s.lastLAN
	s.mu.Unlock()

	s.logger.Info("GNOME extension connected to local IPC")
	_ = writeIPC(conn, status)
	if config != nil {
		_ = writeIPC(conn, *config)
	}
	if update != nil {
		_ = writeIPC(conn, *update)
	}
	if lan != nil {
		_ = writeIPC(conn, *lan)
	}

	go func() {
		<-ctx.Done()
		_ = conn.Close()
	}()

	scanner := bufio.NewScanner(conn)
	// 支持最大 15 MiB 单行 Base64 图片剪贴板消息
	scanner.Buffer(make([]byte, 64*1024), 15*1024*1024)
	for scanner.Scan() {
		line := scanner.Bytes()
		if len(line) == 0 {
			continue
		}
		var msg IPCMessage
		if err := json.Unmarshal(line, &msg); err != nil {
			s.logger.Warn("invalid IPC frame from extension", "err", err)
			continue
		}
		if s.onMessage != nil {
			s.onMessage(msg)
		}
	}
	s.logger.Info("GNOME extension disconnected from local IPC")
}

// Broadcast 向已连接的 GNOME 扩展推送消息（如写入剪贴板或更新状态栏）。
func (s *IPCServer) Broadcast(msg IPCMessage) {
	s.mu.Lock()
	if msg.Type == "status" {
		s.lastStatus = msg
	}
	if msg.Type == "config" {
		s.lastConfig = &msg
	}
	if msg.Type == "update_status" {
		s.lastUpdate = &msg
	}
	if msg.Type == "lan_peers" {
		s.lastLAN = &msg
	}
	conns := make([]net.Conn, 0, len(s.clients))
	for c := range s.clients {
		conns = append(conns, c)
	}
	s.mu.Unlock()

	for _, c := range conns {
		if err := writeIPC(c, msg); err != nil {
			_ = c.Close()
		}
	}
}

// IPCDir 是扩展和守护进程交换大块剪贴板的目录。
func IPCDir() string {
	if runtimeDir := os.Getenv("XDG_RUNTIME_DIR"); runtimeDir != "" {
		return filepath.Join(runtimeDir, "macbridge-ipc")
	}
	return filepath.Join(os.TempDir(), fmt.Sprintf("macbridge-ipc-%d", os.Getuid()))
}

// SpillIPCBytes 把超过内联上限的正文写成 0600 文件。未超过时 path 为空，调用方继续内联。
func SpillIPCBytes(payload []byte) (string, error) {
	if len(payload) <= IPCInlineLimit {
		return "", nil
	}
	dir := IPCDir()
	if err := os.MkdirAll(dir, 0o700); err != nil {
		return "", err
	}
	_ = pruneOldIPCFiles(dir, 10*time.Minute)
	var name [16]byte
	if _, err := io.ReadFull(rand.Reader, name[:]); err != nil {
		return "", err
	}
	path := filepath.Join(dir, hex.EncodeToString(name[:]))
	if err := os.WriteFile(path, payload, 0o600); err != nil {
		return "", err
	}
	return path, nil
}

// ConsumeIPCFile 读取并删除 IPC 临时文件。路径必须落在 IPCDir 内，且不能是符号链接。
func ConsumeIPCFile(path string, maxBytes int64) ([]byte, error) {
	abs, err := ipcPathInside(path)
	if err != nil {
		return nil, err
	}
	info, err := os.Lstat(abs)
	if err != nil {
		return nil, err
	}
	if info.Mode()&os.ModeSymlink != 0 || !info.Mode().IsRegular() {
		return nil, errors.New("ipc file is not a regular file")
	}
	if maxBytes > 0 && info.Size() > maxBytes {
		_ = os.Remove(abs)
		return nil, ErrClipboardTooLarge
	}
	data, err := os.ReadFile(abs)
	_ = os.Remove(abs)
	if err != nil {
		return nil, err
	}
	if maxBytes > 0 && int64(len(data)) > maxBytes {
		return nil, ErrClipboardTooLarge
	}
	return data, nil
}

func ipcPathInside(path string) (string, error) {
	dir, err := filepath.Abs(IPCDir())
	if err != nil {
		return "", err
	}
	abs, err := filepath.Abs(path)
	if err != nil {
		return "", err
	}
	rel, err := filepath.Rel(dir, abs)
	if err != nil || rel == "." || strings.HasPrefix(rel, "..") || filepath.IsAbs(rel) {
		return "", ErrUnsafeClipboardPath
	}
	return abs, nil
}

func pruneOldIPCFiles(dir string, maxAge time.Duration) error {
	entries, err := os.ReadDir(dir)
	if err != nil {
		return err
	}
	now := time.Now()
	for _, entry := range entries {
		info, err := entry.Info()
		if err != nil || now.Sub(info.ModTime()) <= maxAge {
			continue
		}
		_ = os.Remove(filepath.Join(dir, entry.Name()))
	}
	return nil
}

func writeIPC(conn net.Conn, msg IPCMessage) error {
	raw, err := json.Marshal(msg)
	if err != nil {
		return err
	}
	raw = append(raw, '\n')
	_, err = conn.Write(raw)
	return err
}
