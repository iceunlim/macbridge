package linux

import (
	"bufio"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log/slog"
	"os"
	"os/exec"
	"strings"
	"sync"
	"time"
)

const (
	gnomeNotificationsSchema = "org.gnome.desktop.notifications"
	gnomeShowBannersKey      = "show-banners"
)

// FocusLatch 记录 Linux 勿扰是不是 MacBridge 打开的，以及用户有没有在 Mac 仍静音时把它关掉。
type FocusLatch struct {
	Owned      bool `json:"owned"`
	Suppressed bool `json:"suppressed"`
}

// OnMac 根据 Mac 发来的静音状态决定要不要改 Linux 勿扰。
// 返回的指针为 nil 表示这次不要动 gsettings。
func (l FocusLatch) OnMac(enabled bool) (FocusLatch, *bool) {
	if enabled {
		if l.Suppressed {
			return l, nil
		}
		on := true
		return FocusLatch{Owned: true}, &on
	}
	if l.Owned {
		off := false
		return FocusLatch{}, &off
	}
	return FocusLatch{}, nil
}

// OnUser 处理用户自己拨动的勿扰。MacBridge 刚写进去的值不要传进来。
func (l FocusLatch) OnUser(enabled bool) FocusLatch {
	if l.Owned && !enabled {
		return FocusLatch{Suppressed: true}
	}
	if l.Suppressed && enabled {
		return FocusLatch{}
	}
	return l
}

// ParseShowBanners 解析 gsettings 的布尔输出。show-banners 为 false 时勿扰打开。
func ParseShowBanners(text string) (dnd bool, ok bool) {
	line := strings.TrimSpace(text)
	if line == "" {
		return false, false
	}
	if idx := strings.LastIndex(line, ":"); idx >= 0 {
		line = strings.TrimSpace(line[idx+1:])
	}
	line = strings.Trim(line, "'\"")
	switch line {
	case "true":
		return false, true
	case "false":
		return true, true
	default:
		return false, false
	}
}

const focusExpectWindow = 2 * time.Second

// armedExpect 记下本次写入的勿扰值，用来忽略 gsettings 回吐的同一事件。
// 过期后仍未回吐就作废，避免把之后的用户操作当成自己的回声。
type armedExpect struct {
	enabled bool
	until   time.Time
}

// FocusSync 把 Mac 的静音状态应用到 GNOME 勿扰，并记住锁存。
type FocusSync struct {
	logger    *slog.Logger
	latchPath string
	gnome     bannerSettings

	// opMu 串行化 HandleMac 和启动恢复。observeUser 不能拿这把锁，否则 SetDND 的同步回调会把自己卡死。
	opMu   sync.Mutex
	mu     sync.Mutex
	latch  FocusLatch
	expect *armedExpect

	// expectFor 与 now 供测试缩短期望窗口、固定时钟。为零或 nil 时走真实的 2 秒和 time.Now。
	expectFor time.Duration
	now       func() time.Time
}

type bannerSettings interface {
	SetDND(ctx context.Context, enabled bool) error
	// Current 读取当前勿扰。ok 为 false 表示读不到，调用方按“可能会回吐”处理。
	Current(ctx context.Context) (enabled bool, ok bool)
	Monitor(ctx context.Context, onChange func(bool)) error
}

// NewFocusSync 使用本机会话里的 gsettings。latchPath 是 focus-latch.json 的完整路径。
func NewFocusSync(latchPath string, logger *slog.Logger) *FocusSync {
	if logger == nil {
		logger = slog.Default()
	}
	return &FocusSync{
		logger:    logger,
		latchPath: latchPath,
		gnome:     gsettingsBanners{},
	}
}

// Run 启动时按锁存恢复 MacBridge 打开的勿扰，并监听用户随后的拨动。
func (s *FocusSync) Run(ctx context.Context) error {
	s.opMu.Lock()
	s.mu.Lock()
	s.latch = loadFocusLatch(s.latchPath)
	owned := s.latch.Owned && !s.latch.Suppressed
	s.mu.Unlock()
	var restoreErr error
	if owned {
		restoreErr = s.applyDND(ctx, true)
	}
	s.opMu.Unlock()
	if restoreErr != nil {
		s.logger.Warn("restore gnome do not disturb failed", "err", restoreErr)
	}
	return s.gnome.Monitor(ctx, func(enabled bool) {
		s.observeUser(enabled)
	})
}

// HandleMac 应用一条来自 Mac 的静音状态。
// SetDND 返回后若锁存已变，保留期间发生的用户操作，不用调用前算好的结果覆盖。
func (s *FocusSync) HandleMac(ctx context.Context, enabled bool) {
	s.opMu.Lock()
	defer s.opMu.Unlock()

	s.mu.Lock()
	before := s.latch
	next, change := before.OnMac(enabled)
	// 不改 gsettings 时也要写下锁存。Mac 退出静音会清掉用户压制，否则下次进入永远开不了勿扰。
	if change == nil {
		if next != before {
			s.latch = next
			s.persistLocked()
		}
		s.mu.Unlock()
		return
	}
	s.mu.Unlock()
	if err := s.applyDND(ctx, *change); err != nil {
		s.logger.Warn("set gnome do not disturb failed", "err", err)
		return
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.latch != before {
		return
	}
	s.latch = next
	s.persistLocked()
}

// applyDND 写入勿扰。目标值已经成立时 monitor 不会回吐，这时不能留下 expect。
func (s *FocusSync) applyDND(ctx context.Context, enabled bool) error {
	current, known := s.gnome.Current(ctx)
	if known && current == enabled {
		s.mu.Lock()
		s.expect = nil
		s.mu.Unlock()
	} else {
		s.armExpect(enabled)
	}
	if err := s.gnome.SetDND(ctx, enabled); err != nil {
		s.mu.Lock()
		s.expect = nil
		s.mu.Unlock()
		return err
	}
	return nil
}

func (s *FocusSync) armExpect(enabled bool) {
	window := s.expectFor
	if window <= 0 {
		window = focusExpectWindow
	}
	until := s.clock().Add(window)
	s.mu.Lock()
	s.expect = &armedExpect{enabled: enabled, until: until}
	s.mu.Unlock()
}

func (s *FocusSync) clock() time.Time {
	if s.now != nil {
		return s.now()
	}
	return time.Now()
}

// observeUser 处理用户拨动。不要在这里获取 opMu。
func (s *FocusSync) observeUser(enabled bool) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.expect != nil && s.clock().Before(s.expect.until) && s.expect.enabled == enabled {
		s.expect = nil
		return
	}
	s.expect = nil
	s.latch = s.latch.OnUser(enabled)
	s.persistLocked()
}

func (s *FocusSync) persistLocked() {
	raw, err := json.Marshal(s.latch)
	if err != nil {
		s.logger.Warn("encode focus latch failed", "err", err)
		return
	}
	if err := os.WriteFile(s.latchPath, append(raw, '\n'), 0o600); err != nil {
		s.logger.Warn("write focus latch failed", "path", s.latchPath, "err", err)
	}
}

func loadFocusLatch(path string) FocusLatch {
	raw, err := os.ReadFile(path)
	if err != nil {
		return FocusLatch{}
	}
	var latch FocusLatch
	if err := json.Unmarshal(raw, &latch); err != nil {
		return FocusLatch{}
	}
	return latch
}

type gsettingsBanners struct{}

func (gsettingsBanners) Current(ctx context.Context) (bool, bool) {
	cmd := exec.CommandContext(ctx, "gsettings", "get", gnomeNotificationsSchema, gnomeShowBannersKey)
	out, err := cmd.Output()
	if err != nil {
		return false, false
	}
	return ParseShowBanners(string(out))
}

func (gsettingsBanners) SetDND(ctx context.Context, enabled bool) error {
	value := "true"
	if enabled {
		value = "false"
	}
	cmd := exec.CommandContext(ctx, "gsettings", "set", gnomeNotificationsSchema, gnomeShowBannersKey, value)
	if out, err := cmd.CombinedOutput(); err != nil {
		return fmt.Errorf("gsettings set show-banners: %w (%s)", err, strings.TrimSpace(string(out)))
	}
	return nil
}

func (gsettingsBanners) Monitor(ctx context.Context, onChange func(bool)) error {
	cmd := exec.CommandContext(ctx, "gsettings", "monitor", gnomeNotificationsSchema, gnomeShowBannersKey)
	stdout, err := cmd.StdoutPipe()
	if err != nil {
		return err
	}
	cmd.Stderr = io.Discard
	if err := cmd.Start(); err != nil {
		if errors.Is(err, exec.ErrNotFound) {
			return fmt.Errorf("gsettings not found")
		}
		return err
	}
	go func() {
		<-ctx.Done()
		_ = cmd.Process.Kill()
	}()
	scanner := bufio.NewScanner(stdout)
	for scanner.Scan() {
		dnd, ok := ParseShowBanners(scanner.Text())
		if ok {
			onChange(dnd)
		}
	}
	_ = cmd.Wait()
	if ctx.Err() != nil {
		return nil
	}
	if err := scanner.Err(); err != nil {
		return err
	}
	return nil
}
