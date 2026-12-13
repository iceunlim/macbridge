package linux

import (
	"context"
	"encoding/json"
	"errors"
	"io"
	"log/slog"
	"os"
	"path/filepath"
	"sync"
	"testing"
	"time"
)

func TestFocusLatchTurnsLinuxOnAndOffOnlyWhenMacOwnsIt(t *testing.T) {
	var latch FocusLatch

	next, change := latch.OnMac(false)
	if change != nil {
		t.Fatal("mac idle should not clear a dnd it did not turn on")
	}
	latch = next

	next, change = latch.OnMac(true)
	if change == nil || !*change {
		t.Fatal("mac silence should turn linux dnd on")
	}
	latch = next
	if !latch.Owned || latch.Suppressed {
		t.Fatalf("latch after turn on: %+v", latch)
	}

	next, change = latch.OnMac(true)
	if change == nil || !*change || !next.Owned {
		t.Fatal("repeat on while owned should keep the assertion")
	}
	latch = next

	userOff := latch.OnUser(false)
	if userOff.Owned || !userOff.Suppressed {
		t.Fatalf("manual off while mac is silent: %+v", userOff)
	}
	if _, change = userOff.OnMac(true); change != nil {
		t.Fatal("mac still silent must not turn linux back on after a manual off")
	}
	left, change := userOff.OnMac(false)
	if change != nil || left.Owned || left.Suppressed {
		t.Fatalf("mac leaving after manual off: change=%v latch=%+v", change, left)
	}
	again, change := left.OnMac(true)
	if change == nil || !*change || !again.Owned {
		t.Fatal("next mac entry should turn linux dnd on again")
	}
}

func TestFocusLatchLeavesUserOwnedDNDAlone(t *testing.T) {
	latch := FocusLatch{}.OnUser(true)
	next, change := latch.OnMac(false)
	if change != nil || next.Owned {
		t.Fatal("mac exit must not turn off dnd the user enabled")
	}
}

func TestParseShowBanners(t *testing.T) {
	dnd, ok := ParseShowBanners("false\n")
	if !ok || !dnd {
		t.Fatalf("false banners should be dnd, ok=%v dnd=%v", ok, dnd)
	}
	dnd, ok = ParseShowBanners("show-banners: true")
	if !ok || dnd {
		t.Fatalf("true banners should not be dnd, ok=%v dnd=%v", ok, dnd)
	}
	if _, ok = ParseShowBanners("show-banners: maybe"); ok {
		t.Fatal("unknown value should not parse")
	}
}

// scriptedBanners 在测试里代替 gsettings。没有注册监听时，写入不会产生回吐。
type scriptedBanners struct {
	mu     sync.Mutex
	dnd    bool
	fail   bool
	sets   []bool
	setsCh chan bool
	during func(enabled bool)
}

func (f *scriptedBanners) Current(context.Context) (bool, bool) {
	f.mu.Lock()
	defer f.mu.Unlock()
	return f.dnd, true
}

func (f *scriptedBanners) SetDND(_ context.Context, enabled bool) error {
	f.mu.Lock()
	if f.fail {
		f.mu.Unlock()
		return errors.New("gsettings failed")
	}
	f.dnd = enabled
	f.sets = append(f.sets, enabled)
	hook := f.during
	ch := f.setsCh
	f.mu.Unlock()
	if hook != nil {
		hook(enabled)
	}
	if ch != nil {
		select {
		case ch <- enabled:
		default:
		}
	}
	return nil
}

func (f *scriptedBanners) Monitor(ctx context.Context, _ func(bool)) error {
	<-ctx.Done()
	return nil
}

func (f *scriptedBanners) setCount() int {
	f.mu.Lock()
	defer f.mu.Unlock()
	return len(f.sets)
}

func (f *scriptedBanners) enabled() bool {
	f.mu.Lock()
	defer f.mu.Unlock()
	return f.dnd
}

func (f *scriptedBanners) user(s *FocusSync, enabled bool) {
	f.mu.Lock()
	f.dnd = enabled
	f.mu.Unlock()
	s.observeUser(enabled)
}

func newTestFocus(t *testing.T, gnome bannerSettings) (*FocusSync, string) {
	t.Helper()
	path := filepath.Join(t.TempDir(), "focus-latch.json")
	s := &FocusSync{
		logger:    slog.New(slog.NewTextHandler(io.Discard, nil)),
		latchPath: path,
		gnome:     gnome,
	}
	return s, path
}

func latchOf(s *FocusSync) FocusLatch {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.latch
}

func TestFocusSyncAppliesMacSilenceAndClearsIt(t *testing.T) {
	ctx := context.Background()
	gnome := &scriptedBanners{}
	syncer, _ := newTestFocus(t, gnome)

	syncer.HandleMac(ctx, true)
	if !gnome.enabled() || !latchOf(syncer).Owned || latchOf(syncer).Suppressed {
		t.Fatalf("mac silence should turn do not disturb on, latch=%+v dnd=%v", latchOf(syncer), gnome.enabled())
	}

	syncer.HandleMac(ctx, false)
	got := latchOf(syncer)
	if gnome.enabled() || got.Owned || got.Suppressed {
		t.Fatalf("mac leaving should turn do not disturb off, latch=%+v dnd=%v", got, gnome.enabled())
	}
}

func TestFocusSyncKeepsManualOffUntilMacLeaves(t *testing.T) {
	ctx := context.Background()
	gnome := &scriptedBanners{}
	syncer, path := newTestFocus(t, gnome)

	syncer.HandleMac(ctx, true)
	sets := gnome.setCount()
	gnome.user(syncer, false)
	if !latchOf(syncer).Suppressed || latchOf(syncer).Owned {
		t.Fatalf("manual off should suppress, latch=%+v", latchOf(syncer))
	}

	syncer.HandleMac(ctx, true)
	if gnome.setCount() != sets || !latchOf(syncer).Suppressed {
		t.Fatal("mac still silent must not turn do not disturb back on")
	}

	syncer.HandleMac(ctx, false)
	if gnome.setCount() != sets {
		t.Fatal("mac leaving after a manual off should not touch gsettings")
	}
	cleared := latchOf(syncer)
	if cleared.Owned || cleared.Suppressed {
		t.Fatalf("mac leaving should clear suppression, latch=%+v", cleared)
	}
	raw, err := os.ReadFile(path)
	if err != nil {
		t.Fatal(err)
	}
	var stored FocusLatch
	if err := json.Unmarshal(raw, &stored); err != nil {
		t.Fatal(err)
	}
	if stored.Owned || stored.Suppressed {
		t.Fatalf("cleared latch was not saved, file=%+v", stored)
	}

	syncer.HandleMac(ctx, true)
	if !gnome.enabled() || gnome.setCount() != sets+1 {
		t.Fatalf("next mac entry should turn do not disturb on again, sets=%d dnd=%v", gnome.setCount(), gnome.enabled())
	}
	again := latchOf(syncer)
	if !again.Owned || again.Suppressed {
		t.Fatalf("next mac entry latch=%+v", again)
	}
}

func TestFocusSyncPersistsLatchAndRestoresIt(t *testing.T) {
	ctx := context.Background()
	gnome := &scriptedBanners{}
	syncer, path := newTestFocus(t, gnome)
	syncer.HandleMac(ctx, true)

	raw, err := os.ReadFile(path)
	if err != nil {
		t.Fatal(err)
	}
	var stored FocusLatch
	if err := json.Unmarshal(raw, &stored); err != nil {
		t.Fatal(err)
	}
	if !stored.Owned || stored.Suppressed {
		t.Fatalf("saved latch = %+v", stored)
	}

	restored := &scriptedBanners{setsCh: make(chan bool, 1)}
	again := &FocusSync{
		logger:    slog.New(slog.NewTextHandler(io.Discard, nil)),
		latchPath: path,
		gnome:     restored,
	}
	runCtx, cancel := context.WithCancel(context.Background())
	done := make(chan error, 1)
	go func() { done <- again.Run(runCtx) }()

	select {
	case enabled := <-restored.setsCh:
		if !enabled {
			t.Fatal("restart should turn do not disturb back on")
		}
	case <-time.After(2 * time.Second):
		t.Fatal("restart did not restore do not disturb")
	}
	cancel()
	select {
	case err := <-done:
		if err != nil {
			t.Fatal(err)
		}
	case <-time.After(2 * time.Second):
		t.Fatal("focus sync did not stop")
	}
	if !latchOf(again).Owned || latchOf(again).Suppressed {
		t.Fatalf("restored latch = %+v", latchOf(again))
	}
}

func TestFocusSyncSetFailureDoesNotChangeTheLatch(t *testing.T) {
	ctx := context.Background()
	gnome := &scriptedBanners{}
	syncer, path := newTestFocus(t, gnome)
	syncer.HandleMac(ctx, true)

	gnome.mu.Lock()
	gnome.fail = true
	gnome.mu.Unlock()
	syncer.HandleMac(ctx, false)
	if !latchOf(syncer).Owned || latchOf(syncer).Suppressed || !gnome.enabled() {
		t.Fatalf("failed turn-off must keep ownership, latch=%+v dnd=%v", latchOf(syncer), gnome.enabled())
	}

	raw, err := os.ReadFile(path)
	if err != nil {
		t.Fatal(err)
	}
	var stored FocusLatch
	if err := json.Unmarshal(raw, &stored); err != nil {
		t.Fatal(err)
	}
	if !stored.Owned || stored.Suppressed {
		t.Fatalf("failed set rewrote latch file: %+v", stored)
	}

	gnome.mu.Lock()
	gnome.fail = false
	gnome.mu.Unlock()
	gnome.user(syncer, false)
	if !latchOf(syncer).Suppressed || latchOf(syncer).Owned {
		t.Fatalf("user off after a failed set was swallowed, latch=%+v", latchOf(syncer))
	}
}

func TestFocusSyncDoesNotOverwriteUserChangeDuringSet(t *testing.T) {
	ctx := context.Background()
	gnome := &scriptedBanners{}
	syncer, _ := newTestFocus(t, gnome)
	syncer.HandleMac(ctx, true)

	gnome.during = func(bool) {
		gnome.mu.Lock()
		gnome.dnd = false
		gnome.mu.Unlock()
		syncer.observeUser(false)
	}
	syncer.HandleMac(ctx, true)
	got := latchOf(syncer)
	if !got.Suppressed || got.Owned {
		t.Fatalf("user off during set was overwritten, latch=%+v", got)
	}
}

func TestFocusSyncUnchangedTargetDoesNotSwallowTheNextUserOn(t *testing.T) {
	ctx := context.Background()
	gnome := &scriptedBanners{dnd: true}
	syncer, _ := newTestFocus(t, gnome)
	syncer.HandleMac(ctx, true)

	// 目标值没变时不会有回吐。若仍留着期望，这次“重新打开”会被当成自己的回声。
	syncer.mu.Lock()
	syncer.latch = FocusLatch{Suppressed: true}
	syncer.mu.Unlock()
	syncer.observeUser(true)
	got := latchOf(syncer)
	if got.Suppressed || got.Owned {
		t.Fatalf("unchanged target left an expectation that swallowed the user, latch=%+v", got)
	}
}

func TestFocusSyncDropsAnEchoThatNeverArrived(t *testing.T) {
	ctx := context.Background()
	start := time.Unix(1_700_000_000, 0)
	now := start
	gnome := &scriptedBanners{}
	syncer, _ := newTestFocus(t, gnome)
	syncer.expectFor = time.Second
	syncer.now = func() time.Time { return now }

	syncer.HandleMac(ctx, true)
	syncer.mu.Lock()
	syncer.latch = FocusLatch{Suppressed: true}
	syncer.mu.Unlock()
	now = start.Add(1500 * time.Millisecond)
	syncer.observeUser(true)
	got := latchOf(syncer)
	if got.Suppressed || got.Owned {
		t.Fatalf("expired expectation swallowed the user turning do not disturb back on, latch=%+v", got)
	}
}
