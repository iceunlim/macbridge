package linux

import (
	"archive/tar"
	"bytes"
	"compress/gzip"
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func TestCompareVersions(t *testing.T) {
	cases := []struct {
		a, b string
		want int
	}{
		{"0.2.0", "0.1.0", 1},
		{"v0.1.0", "0.1.0", 0},
		{"0.1.9", "0.1.10", -1},
		{"1.0.0", "0.9.9", 1},
		{"0.2.0", "0.2.0-rc.1", 1},
		{"0.2.0-rc.1", "0.2.0", -1},
	}
	for _, tc := range cases {
		if got := CompareVersions(tc.a, tc.b); got != tc.want {
			t.Fatalf("CompareVersions(%q, %q) = %d, want %d", tc.a, tc.b, got, tc.want)
		}
	}
}

func TestParseSHA256Sums(t *testing.T) {
	sum := strings.Repeat("a", 64)
	body := sum + "  macbridge-linux_0.2.0_linux_amd64.tar.gz\n"
	got, ok := ParseSHA256Sums(strings.NewReader(body), "macbridge-linux_0.2.0_linux_amd64.tar.gz")
	if !ok || got != sum {
		t.Fatalf("ParseSHA256Sums = (%q, %v), want (%q, true)", got, ok, sum)
	}
	if _, ok := ParseSHA256Sums(strings.NewReader(body), "other.tar.gz"); ok {
		t.Fatal("should not match other filename")
	}
}

func makeTestReleaseTarGz(t *testing.T, files map[string]string) ([]byte, string) {
	t.Helper()
	var buf bytes.Buffer
	gz := gzip.NewWriter(&buf)
	tw := tar.NewWriter(gz)
	for name, content := range files {
		hdr := &tar.Header{
			Name: name,
			Mode: 0o755,
			Size: int64(len(content)),
		}
		if err := tw.WriteHeader(hdr); err != nil {
			t.Fatal(err)
		}
		if _, err := tw.Write([]byte(content)); err != nil {
			t.Fatal(err)
		}
	}
	if err := tw.Close(); err != nil {
		t.Fatal(err)
	}
	if err := gz.Close(); err != nil {
		t.Fatal(err)
	}
	raw := buf.Bytes()
	h := sha256.Sum256(raw)
	return raw, hex.EncodeToString(h[:])
}

func TestUpdaterCheckAndInstallAtomic(t *testing.T) {
	archive, sum := makeTestReleaseTarGz(t, map[string]string{
		"macbridge-linux":         "#!/bin/sh\necho new\n",
		"macbridge-linux.service": "[Unit]\nDescription=New\n",
		"gnome-extension/macbridge@iceunlim.github.io/metadata.json": `{"uuid":"macbridge@iceunlim.github.io","version":2}`,
		"gnome-extension/macbridge@iceunlim.github.io/extension.js":  "export default class {}",
	})

	assetName := ExpectedLinuxAssetName("0.2.0", "amd64")
	var srv *httptest.Server
	srv = httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/repos/iceunlim/macbridge/releases":
			_ = json.NewEncoder(w).Encode([]map[string]any{
				{
					"tag_name": "mac-v0.9.0",
					"html_url": srv.URL + "/releases/mac-v0.9.0",
					"assets": []map[string]any{
						{"name": "MacBridge_0.9.0_macos_arm64.zip", "browser_download_url": srv.URL + "/download/mac.zip"},
					},
				},
				{
					"tag_name": "relay-v0.9.0",
					"html_url": srv.URL + "/releases/relay-v0.9.0",
					"assets":   []map[string]any{},
				},
				{
					"tag_name": "linux-v0.2.0",
					"html_url": srv.URL + "/releases/linux-v0.2.0",
					"assets": []map[string]any{
						{
							"name":                 assetName,
							"browser_download_url": srv.URL + "/download/" + assetName,
							"digest":               "sha256:" + sum,
						},
					},
				},
			})
		case "/download/" + assetName:
			_, _ = w.Write(archive)
		default:
			http.NotFound(w, r)
		}
	}))
	defer srv.Close()

	root := t.TempDir()
	binPath := filepath.Join(root, "bin", "macbridge-linux")
	svcPath := filepath.Join(root, "systemd", "macbridge-linux.service")
	extDir := filepath.Join(root, "extensions", "macbridge@iceunlim.github.io")
	if err := os.MkdirAll(extDir, 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(extDir, "metadata.json"), []byte(`{"version":1}`), 0o644); err != nil {
		t.Fatal(err)
	}

	reloaded := false
	updater := &Updater{
		Repository:     DefaultUpdateRepo,
		CurrentVersion: "0.1.0",
		Arch:           "amd64",
		APIBaseURL:     srv.URL,
		HTTPClient:     srv.Client(),
		BinPath:        binPath,
		ServicePath:    svcPath,
		ExtDir:         extDir,
		ReloadSystemdFn: func(context.Context) error {
			reloaded = true
			return nil
		},
	}

	info, err := updater.Check(context.Background())
	if err != nil {
		t.Fatalf("Check failed: %v", err)
	}
	if !info.Available || info.LatestVersion != "0.2.0" || info.SHA256 != sum {
		t.Fatalf("unexpected info: %+v", info)
	}

	res, err := updater.Install(context.Background(), info)
	if err != nil {
		t.Fatalf("Install failed: %v", err)
	}
	if !res.ServiceChanged || !reloaded || !res.NeedsLogout {
		t.Fatalf("unexpected result: %+v reloaded=%v", res, reloaded)
	}

	gotBin, err := os.ReadFile(binPath)
	if err != nil || !strings.Contains(string(gotBin), "echo new") {
		t.Fatalf("binary not installed: %q err=%v", string(gotBin), err)
	}
	gotMeta, err := os.ReadFile(filepath.Join(extDir, "metadata.json"))
	if err != nil || !strings.Contains(string(gotMeta), `"version":2`) {
		t.Fatalf("extension not swapped: %q err=%v", string(gotMeta), err)
	}
}

func TestUpdaterRejectsBadChecksum(t *testing.T) {
	archive, _ := makeTestReleaseTarGz(t, map[string]string{
		"macbridge-linux": "bin",
	})
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		_, _ = w.Write(archive)
	}))
	defer srv.Close()

	root := t.TempDir()
	updater := &Updater{
		CurrentVersion: "0.1.0",
		HTTPClient:     srv.Client(),
		BinPath:        filepath.Join(root, "bin", "macbridge-linux"),
		ExtDir:         filepath.Join(root, "ext"),
	}
	_, err := updater.Install(context.Background(), UpdateInfo{
		LatestVersion: "0.2.0",
		AssetURL:      srv.URL + "/bad.tar.gz",
		SHA256:        strings.Repeat("0", 64),
	})
	if err == nil || !strings.Contains(err.Error(), "SHA256 mismatch") {
		t.Fatalf("expected checksum mismatch error, got %v", err)
	}
}
