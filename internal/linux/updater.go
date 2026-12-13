package linux

import (
	"archive/tar"
	"bufio"
	"compress/gzip"
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strconv"
	"strings"
	"time"
)

const (
	DefaultUpdateRepo = "iceunlim/macbridge"
	DefaultAPIBaseURL = "https://api.github.com"
	maxArchiveBytes   = 128 * 1024 * 1024
	maxExtractedFile  = 64 * 1024 * 1024
)

// UpdateStatus 描述 Linux 端更新器的当前状态，经 IPC 推给 GNOME 设置页。
type UpdateStatus struct {
	CurrentVersion string `json:"current_version"`
	State          string `json:"state"` // idle | checking | up_to_date | available | downloading | installing | installed | failed
	LatestVersion  string `json:"latest_version,omitempty"`
	PageURL        string `json:"page_url,omitempty"`
	Error          string `json:"error,omitempty"`
	LastCheck      int64  `json:"last_check,omitempty"`
	NeedsLogout    bool   `json:"needs_logout,omitempty"`
}

// UpdateInfo 是从 GitHub Releases 解析出的可下载版本信息。
type UpdateInfo struct {
	CurrentVersion string
	LatestVersion  string
	Available      bool
	PageURL        string
	AssetURL       string
	AssetName      string
	SHA256         string
	Notes          string
}

// InstallResult 描述一次 Linux 端本地更新替换的结果。
type InstallResult struct {
	Version        string
	ServiceChanged bool
	NeedsLogout    bool
}

// Updater 从 GitHub Releases 检查、校验并原子替换 Linux 守护进程、systemd 单元与 GNOME 扩展。
type Updater struct {
	Repository      string
	CurrentVersion  string
	Arch            string
	APIBaseURL      string
	HTTPClient      *http.Client
	BinPath         string
	ServicePath     string
	ExtDir          string
	ReloadSystemdFn func(ctx context.Context) error
}

// NewUpdater 使用当前用户主目录的标准安装路径构造更新器。
func NewUpdater(currentVersion string) *Updater {
	home, _ := os.UserHomeDir()
	return &Updater{
		Repository:     DefaultUpdateRepo,
		CurrentVersion: currentVersion,
		Arch:           runtime.GOARCH,
		APIBaseURL:     DefaultAPIBaseURL,
		HTTPClient:     &http.Client{Timeout: 60 * time.Second},
		BinPath:        filepath.Join(home, ".local", "bin", "macbridge-linux"),
		ServicePath:    filepath.Join(home, ".config", "systemd", "user", "macbridge-linux.service"),
		ExtDir:         filepath.Join(home, ".local", "share", "gnome-shell", "extensions", "macbridge@iceunlim.github.io"),
	}
}

func (u *Updater) httpClient() *http.Client {
	if u.HTTPClient != nil {
		return u.HTTPClient
	}
	return &http.Client{Timeout: 60 * time.Second}
}

func (u *Updater) apiBase() string {
	base := strings.TrimRight(u.APIBaseURL, "/")
	if base == "" {
		return DefaultAPIBaseURL
	}
	return base
}

func (u *Updater) repo() string {
	if u.Repository == "" {
		return DefaultUpdateRepo
	}
	return u.Repository
}

func (u *Updater) arch() string {
	if u.Arch == "" {
		return runtime.GOARCH
	}
	return u.Arch
}

type githubRelease struct {
	TagName    string        `json:"tag_name"`
	HTMLURL    string        `json:"html_url"`
	Body       string        `json:"body"`
	Draft      bool          `json:"draft"`
	Prerelease bool          `json:"prerelease"`
	Assets     []githubAsset `json:"assets"`
}

type githubAsset struct {
	Name               string `json:"name"`
	BrowserDownloadURL string `json:"browser_download_url"`
	Digest             string `json:"digest"`
}

// ParseReleaseTag 从 GitHub Release 标签提取对应组件的版本号。
// 支持新的组件前缀（如 "linux-v0.5.2"）以及历史统一前缀（如 "v0.5.1"），拒绝其他组件前缀（如 "mac-v*"、"relay-v*"）。
func ParseReleaseTag(tag, prefix string) (string, bool) {
	t := strings.TrimSpace(tag)
	if strings.HasPrefix(t, prefix) {
		v := strings.TrimSpace(strings.TrimPrefix(t, prefix))
		if len(v) > 0 && v[0] >= '0' && v[0] <= '9' {
			return v, true
		}
		return "", false
	}
	if (strings.HasPrefix(t, "v") || strings.HasPrefix(t, "V")) && len(t) > 1 && t[1] >= '0' && t[1] <= '9' {
		return strings.TrimSpace(t[1:]), true
	}
	return "", false
}

// Check 查询 GitHub Releases 中属于 Linux 客户端的最新正式版（linux-v*，兼容历史 v*），
// 忽略仅发布 Mac 或中继的 Release。
func (u *Updater) Check(ctx context.Context) (UpdateInfo, error) {
	url := fmt.Sprintf("%s/repos/%s/releases?per_page=30", u.apiBase(), u.repo())
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, url, nil)
	if err != nil {
		return UpdateInfo{}, err
	}
	req.Header.Set("Accept", "application/vnd.github+json")
	req.Header.Set("User-Agent", "MacBridge-Linux/"+u.CurrentVersion)

	resp, err := u.httpClient().Do(req)
	if err != nil {
		return UpdateInfo{}, err
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		return UpdateInfo{}, fmt.Errorf("GitHub API HTTP %d", resp.StatusCode)
	}

	var releases []githubRelease
	if err := json.NewDecoder(io.LimitReader(resp.Body, 4*1024*1024)).Decode(&releases); err != nil {
		return UpdateInfo{}, fmt.Errorf("decode releases: %w", err)
	}

	var bestRel *githubRelease
	var bestVer string
	var bestTarget *githubAsset
	var bestSums *githubAsset

	for i := range releases {
		rel := &releases[i]
		if rel.Draft || rel.Prerelease {
			continue
		}
		ver, ok := ParseReleaseTag(rel.TagName, "linux-v")
		if !ok {
			continue
		}
		wantName := ExpectedLinuxAssetName(ver, u.arch())
		var target, sums *githubAsset
		for j := range rel.Assets {
			switch rel.Assets[j].Name {
			case wantName:
				target = &rel.Assets[j]
			case "SHA256SUMS":
				sums = &rel.Assets[j]
			}
		}
		if target == nil || target.BrowserDownloadURL == "" {
			continue
		}
		if bestRel == nil || CompareVersions(ver, bestVer) > 0 {
			bestRel = rel
			bestVer = ver
			bestTarget = target
			bestSums = sums
		}
	}

	if bestRel == nil {
		return UpdateInfo{CurrentVersion: u.CurrentVersion, Available: false}, nil
	}

	info := UpdateInfo{
		CurrentVersion: u.CurrentVersion,
		LatestVersion:  bestVer,
		Available:      CompareVersions(bestVer, u.CurrentVersion) > 0,
		PageURL:        bestRel.HTMLURL,
		Notes:          bestRel.Body,
	}
	if !info.Available {
		return info, nil
	}

	info.AssetName = bestTarget.Name
	info.AssetURL = bestTarget.BrowserDownloadURL

	if strings.HasPrefix(strings.ToLower(bestTarget.Digest), "sha256:") {
		info.SHA256 = strings.ToLower(strings.TrimSpace(bestTarget.Digest[len("sha256:"):]))
	} else if bestSums != nil && bestSums.BrowserDownloadURL != "" {
		sum, err := u.fetchChecksum(ctx, bestSums.BrowserDownloadURL, bestTarget.Name)
		if err != nil {
			return UpdateInfo{}, err
		}
		info.SHA256 = sum
	}
	if !isSHA256Hex(info.SHA256) {
		return UpdateInfo{}, errors.New("missing SHA256 checksum for release asset")
	}
	return info, nil
}

func (u *Updater) fetchChecksum(ctx context.Context, sumsURL, assetName string) (string, error) {
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, sumsURL, nil)
	if err != nil {
		return "", err
	}
	req.Header.Set("User-Agent", "MacBridge-Linux/"+u.CurrentVersion)
	resp, err := u.httpClient().Do(req)
	if err != nil {
		return "", err
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		return "", fmt.Errorf("download SHA256SUMS HTTP %d", resp.StatusCode)
	}
	sum, ok := ParseSHA256Sums(io.LimitReader(resp.Body, 256*1024), assetName)
	if !ok {
		return "", fmt.Errorf("checksum not found for %s", assetName)
	}
	return sum, nil
}

// Install 下载、校验 SHA256 并原子替换二进制、systemd 单元与 GNOME 扩展。
// 调用方负责在广播完状态后重启 systemd 用户服务。
func (u *Updater) Install(ctx context.Context, info UpdateInfo) (InstallResult, error) {
	if info.AssetURL == "" || !isSHA256Hex(info.SHA256) {
		return InstallResult{}, errors.New("invalid update info or missing checksum")
	}

	tmpDir, err := os.MkdirTemp("", "macbridge-update-*")
	if err != nil {
		return InstallResult{}, err
	}
	defer os.RemoveAll(tmpDir)

	archivePath := filepath.Join(tmpDir, "release.tar.gz")
	if err := u.downloadAndVerify(ctx, info.AssetURL, archivePath, info.SHA256); err != nil {
		return InstallResult{}, err
	}

	stageDir := filepath.Join(tmpDir, "stage")
	if err := extractTarGzSafe(archivePath, stageDir); err != nil {
		return InstallResult{}, err
	}

	newBin := filepath.Join(stageDir, "macbridge-linux")
	if st, err := os.Stat(newBin); err != nil || st.IsDir() || st.Size() == 0 {
		return InstallResult{}, errors.New("archive missing macbridge-linux binary")
	}
	newExt := filepath.Join(stageDir, "gnome-extension", "macbridge@iceunlim.github.io")
	if _, err := os.Stat(filepath.Join(newExt, "metadata.json")); err != nil {
		return InstallResult{}, errors.New("archive missing gnome extension")
	}

	// 1. 原子替换守护进程二进制（Linux 上 rename 覆盖正在运行的进程是原子的）。
	if err := installFileAtomic(newBin, u.BinPath, 0o755); err != nil {
		return InstallResult{}, fmt.Errorf("install binary: %w", err)
	}

	// 2. 更新 GNOME Shell 扩展目录（先复制到同级临时目录再交换，失败回滚）。
	if err := swapDirectoryAtomic(newExt, u.ExtDir); err != nil {
		return InstallResult{}, fmt.Errorf("install gnome extension: %w", err)
	}

	// 3. 若 systemd 单元文件有变化则同步更新并 daemon-reload。
	serviceChanged := false
	newSvc := filepath.Join(stageDir, "macbridge-linux.service")
	if rawNew, err := os.ReadFile(newSvc); err == nil && len(rawNew) > 0 && u.ServicePath != "" {
		rawOld, _ := os.ReadFile(u.ServicePath)
		if string(rawOld) != string(rawNew) {
			if err := installFileAtomic(newSvc, u.ServicePath, 0o644); err != nil {
				return InstallResult{}, fmt.Errorf("install systemd unit: %w", err)
			}
			serviceChanged = true
			if err := u.reloadSystemd(ctx); err != nil {
				// daemon-reload 失败不回滚已装好的二进制，由上层记录日志
				_ = err
			}
		}
	}

	return InstallResult{
		Version:        info.LatestVersion,
		ServiceChanged: serviceChanged,
		NeedsLogout:    true,
	}, nil
}

func (u *Updater) reloadSystemd(ctx context.Context) error {
	if u.ReloadSystemdFn != nil {
		return u.ReloadSystemdFn(ctx)
	}
	return exec.CommandContext(ctx, "systemctl", "--user", "daemon-reload").Run()
}

// RestartUserService 重启当前用户的 macbridge-linux.service。
func RestartUserService(ctx context.Context) error {
	return exec.CommandContext(ctx, "systemctl", "--user", "restart", "macbridge-linux.service").Run()
}

func (u *Updater) downloadAndVerify(ctx context.Context, assetURL, destPath, wantSHA256 string) error {
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, assetURL, nil)
	if err != nil {
		return err
	}
	req.Header.Set("User-Agent", "MacBridge-Linux/"+u.CurrentVersion)
	resp, err := u.httpClient().Do(req)
	if err != nil {
		return err
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		return fmt.Errorf("download archive HTTP %d", resp.StatusCode)
	}

	out, err := os.OpenFile(destPath, os.O_CREATE|os.O_WRONLY|os.O_TRUNC, 0o600)
	if err != nil {
		return err
	}
	hasher := sha256.New()
	n, copyErr := io.Copy(io.MultiWriter(out, hasher), io.LimitReader(resp.Body, maxArchiveBytes+1))
	closeErr := out.Close()
	if copyErr != nil {
		return copyErr
	}
	if closeErr != nil {
		return closeErr
	}
	if n > maxArchiveBytes {
		return errors.New("archive exceeds size limit")
	}

	actual := hex.EncodeToString(hasher.Sum(nil))
	if !strings.EqualFold(actual, wantSHA256) {
		return fmt.Errorf("SHA256 mismatch: got %s, want %s", actual, wantSHA256)
	}
	return nil
}

func extractTarGzSafe(archivePath, destDir string) error {
	if err := os.MkdirAll(destDir, 0o700); err != nil {
		return err
	}
	f, err := os.Open(archivePath)
	if err != nil {
		return err
	}
	defer f.Close()

	gz, err := gzip.NewReader(f)
	if err != nil {
		return fmt.Errorf("gzip open: %w", err)
	}
	defer gz.Close()

	tr := tar.NewReader(gz)
	cleanRoot := filepath.Clean(destDir)
	prefix := cleanRoot + string(os.PathSeparator)

	for {
		hdr, err := tr.Next()
		if errors.Is(err, io.EOF) {
			break
		}
		if err != nil {
			return fmt.Errorf("tar read: %w", err)
		}
		name := filepath.Clean(hdr.Name)
		if name == "." {
			continue
		}
		if filepath.IsAbs(name) || strings.HasPrefix(name, "..") {
			return fmt.Errorf("unsafe archive path %q", hdr.Name)
		}
		target := filepath.Join(cleanRoot, name)
		if target != cleanRoot && !strings.HasPrefix(target, prefix) {
			return fmt.Errorf("archive path escapes root: %q", hdr.Name)
		}

		switch hdr.Typeflag {
		case tar.TypeDir:
			if err := os.MkdirAll(target, 0o755); err != nil {
				return err
			}
		case tar.TypeReg, tar.TypeRegA:
			if hdr.Size > maxExtractedFile {
				return fmt.Errorf("file %q exceeds size limit", hdr.Name)
			}
			if err := os.MkdirAll(filepath.Dir(target), 0o755); err != nil {
				return err
			}
			mode := os.FileMode(hdr.Mode) & 0o755
			if mode == 0 {
				mode = 0o644
			}
			out, err := os.OpenFile(target, os.O_CREATE|os.O_WRONLY|os.O_TRUNC, mode)
			if err != nil {
				return err
			}
			_, copyErr := io.Copy(out, io.LimitReader(tr, maxExtractedFile+1))
			closeErr := out.Close()
			if copyErr != nil {
				return copyErr
			}
			if closeErr != nil {
				return closeErr
			}
		default:
			// 拒绝符号链接和设备节点，避免解压越权。
			continue
		}
	}
	return nil
}

func installFileAtomic(srcPath, dstPath string, mode os.FileMode) error {
	dir := filepath.Dir(dstPath)
	if err := os.MkdirAll(dir, 0o755); err != nil {
		return err
	}
	tmp, err := os.CreateTemp(dir, ".macbridge-tmp-*")
	if err != nil {
		return err
	}
	tmpName := tmp.Name()
	cleanup := true
	defer func() {
		if cleanup {
			_ = os.Remove(tmpName)
		}
	}()

	src, err := os.Open(srcPath)
	if err != nil {
		_ = tmp.Close()
		return err
	}
	_, copyErr := io.Copy(tmp, src)
	_ = src.Close()
	chmodErr := tmp.Chmod(mode)
	closeErr := tmp.Close()
	if copyErr != nil {
		return copyErr
	}
	if chmodErr != nil {
		return chmodErr
	}
	if closeErr != nil {
		return closeErr
	}
	if err := os.Rename(tmpName, dstPath); err != nil {
		return err
	}
	cleanup = false
	return nil
}

func swapDirectoryAtomic(srcDir, dstDir string) error {
	parent := filepath.Dir(dstDir)
	if err := os.MkdirAll(parent, 0o755); err != nil {
		return err
	}
	stamp := fmt.Sprintf("%d-%d", os.Getpid(), time.Now().UnixNano())
	staged := filepath.Join(parent, ".macbridge-ext-new-"+stamp)
	backup := filepath.Join(parent, ".macbridge-ext-bak-"+stamp)

	if err := copyDir(srcDir, staged); err != nil {
		_ = os.RemoveAll(staged)
		return err
	}

	hadOld := false
	if _, err := os.Stat(dstDir); err == nil {
		if err := os.Rename(dstDir, backup); err != nil {
			_ = os.RemoveAll(staged)
			return err
		}
		hadOld = true
	}

	if err := os.Rename(staged, dstDir); err != nil {
		if hadOld {
			_ = os.Rename(backup, dstDir)
		}
		_ = os.RemoveAll(staged)
		return err
	}
	if hadOld {
		_ = os.RemoveAll(backup)
	}
	return nil
}

func copyDir(src, dst string) error {
	return filepath.Walk(src, func(path string, info os.FileInfo, err error) error {
		if err != nil {
			return err
		}
		rel, err := filepath.Rel(src, path)
		if err != nil {
			return err
		}
		target := filepath.Join(dst, rel)
		if info.IsDir() {
			return os.MkdirAll(target, 0o755)
		}
		return installFileAtomic(path, target, info.Mode()&0o755)
	})
}

// ExpectedLinuxAssetName 返回与 release.yml 一致的 Linux 产物文件名。
func ExpectedLinuxAssetName(version, arch string) string {
	return fmt.Sprintf("macbridge-linux_%s_linux_%s.tar.gz", version, arch)
}

// ParseSHA256Sums 从 sha256sum 输出中提取指定文件名的 64 位十六进制摘要。
func ParseSHA256Sums(r io.Reader, filename string) (string, bool) {
	scanner := bufio.NewScanner(r)
	for scanner.Scan() {
		fields := strings.Fields(scanner.Text())
		if len(fields) < 2 {
			continue
		}
		sum := strings.ToLower(strings.TrimSpace(fields[0]))
		name := strings.TrimPrefix(strings.TrimSpace(fields[1]), "*")
		if name == filename && isSHA256Hex(sum) {
			return sum, true
		}
	}
	return "", false
}

func isSHA256Hex(s string) bool {
	if len(s) != 64 {
		return false
	}
	_, err := hex.DecodeString(s)
	return err == nil
}

// CompareVersions 按语义化版本比较 a 与 b。a > b 返回 1，a < b 返回 -1，相等返回 0。
// 同一基础版本下，正式版大于预发布版（如 0.2.0 > 0.2.0-rc.1）。
func CompareVersions(a, b string) int {
	aBase, aPre := splitVersion(a)
	bBase, bPre := splitVersion(b)

	n := len(aBase)
	if len(bBase) > n {
		n = len(bBase)
	}
	for i := 0; i < n; i++ {
		var av, bv int
		if i < len(aBase) {
			av = aBase[i]
		}
		if i < len(bBase) {
			bv = bBase[i]
		}
		if av != bv {
			if av > bv {
				return 1
			}
			return -1
		}
	}
	if aPre == bPre {
		return 0
	}
	if aPre == "" {
		return 1
	}
	if bPre == "" {
		return -1
	}
	if aPre > bPre {
		return 1
	}
	return -1
}

func splitVersion(raw string) ([]int, string) {
	s := strings.TrimSpace(raw)
	s = strings.TrimPrefix(strings.TrimPrefix(s, "v"), "V")
	base := s
	pre := ""
	if idx := strings.IndexByte(s, '-'); idx >= 0 {
		base = s[:idx]
		pre = s[idx+1:]
	}
	parts := strings.Split(base, ".")
	nums := make([]int, len(parts))
	for i, p := range parts {
		n, _ := strconv.Atoi(p)
		nums[i] = n
	}
	return nums, pre
}
