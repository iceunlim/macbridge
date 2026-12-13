package linux

import (
	"context"
	"errors"
	"io"
	"log/slog"
	"os"
	"os/exec"
	"path/filepath"
	"testing"

	"github.com/godbus/dbus/v5"
	"github.com/zalando/go-keyring"
)

func TestIdentityUsesSecretServiceAndSkipsPlaintextFile(t *testing.T) {
	keyring.MockInit()
	dir := t.TempDir()
	ks := NewKeyStore(dir, slog.New(slog.NewTextHandler(io.Discard, nil)))

	id, created, err := ks.LoadOrCreateIdentity(context.Background())
	if err != nil || !created {
		t.Fatalf("create: created=%v err=%v", created, err)
	}
	if _, err := os.Stat(filepath.Join(dir, "identity.key")); !errors.Is(err, os.ErrNotExist) {
		t.Fatalf("plaintext fallback created despite Secret Service, stat err=%v", err)
	}
	stored, err := keyring.Get("macbridge", "linux-identity-seed")
	if err != nil {
		t.Fatalf("keyring get: %v", err)
	}
	if stored != id.SeedBase64() {
		t.Fatalf("stored seed = %q", stored)
	}

	again, created, err := ks.LoadOrCreateIdentity(context.Background())
	if err != nil || created || again.DeviceID() != id.DeviceID() {
		t.Fatalf("reload created=%v id=%s want=%s err=%v", created, again.DeviceID(), id.DeviceID(), err)
	}
}

func TestIdentityFallsBackTo0600FileWhenSecretServiceIsDown(t *testing.T) {
	keyring.MockInitWithError(errors.New("dbus: couldn't determine address of session bus"))
	dir := t.TempDir()
	ks := NewKeyStore(dir, slog.New(slog.NewTextHandler(io.Discard, nil)))

	id, created, err := ks.LoadOrCreateIdentity(context.Background())
	if err != nil || !created {
		t.Fatalf("create via file: created=%v err=%v", created, err)
	}
	info, err := os.Stat(filepath.Join(dir, "identity.key"))
	if err != nil {
		t.Fatal(err)
	}
	if info.Mode().Perm() != 0o600 {
		t.Fatalf("mode = %#o", info.Mode().Perm())
	}

	again, created, err := ks.LoadOrCreateIdentity(context.Background())
	if err != nil || created || again.DeviceID() != id.DeviceID() {
		t.Fatalf("reload created=%v id=%s want=%s err=%v", created, again.DeviceID(), id.DeviceID(), err)
	}
}

func TestIdentityDoesNotWriteFileWhenSecretServiceRejectsAccess(t *testing.T) {
	keyring.MockInitWithError(dbus.Error{Name: "org.freedesktop.DBus.Error.AccessDenied"})
	dir := t.TempDir()
	ks := NewKeyStore(dir, slog.New(slog.NewTextHandler(io.Discard, nil)))

	_, _, err := ks.LoadOrCreateIdentity(context.Background())
	if err == nil {
		t.Fatal("access denied should surface")
	}
	if _, statErr := os.Stat(filepath.Join(dir, "identity.key")); !errors.Is(statErr, os.ErrNotExist) {
		t.Fatal("access denied must not create a plaintext identity file")
	}
}

func TestMissingSecretIsNotTreatedAsUnavailableService(t *testing.T) {
	if secretServiceUnavailable(keyring.ErrNotFound) {
		t.Fatal("a missing item means the service answered")
	}
	if !secretServiceUnavailable(dbus.Error{Name: "org.freedesktop.DBus.Error.ServiceUnknown"}) {
		t.Fatal("unknown Secret Service should fall back")
	}
	if secretServiceUnavailable(dbus.Error{Name: "org.freedesktop.DBus.Error.AccessDenied"}) {
		t.Fatal("access denied must not fall back")
	}
	if !secretServiceUnavailable(&exec.Error{Name: "dbus-launch", Err: exec.ErrNotFound}) {
		t.Fatal("missing dbus-launch should fall back to the key file")
	}
}
