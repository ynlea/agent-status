package server

import (
	"bufio"
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"os"
	"path/filepath"
	"regexp"
	"sort"
	"strings"
	"sync"
	"time"

	"github.com/ynlea/agent-status/pkg/apitypes"
)

const (
	defaultReleaseRepo   = "ynlea/agent-status"
	releaseMetaCacheTTL  = 15 * time.Minute
	maxReleaseAssetBytes = 256 << 20 // 256 MiB 上限，兼顾监测端与 Android/Windows 安装包
)

var releaseTagPattern = regexp.MustCompile(`^[vV]?[0-9A-Za-z][0-9A-Za-z._-]{0,63}$`)

type releaseProxy struct {
	repo          string
	cacheDir      string
	baseURL       string
	githubAPIBase string
	githubWebBase string
	httpClient    *http.Client

	metaMu     sync.Mutex
	cachedMeta *apitypes.ReleaseInfoResponse
	cachedAt   time.Time
	// tag -> filename -> download URL（GitHub 模式下记录资产直链）
	assetURLs map[string]map[string]string
	// tag -> filename -> sha256 hex
	checksums map[string]map[string]string

	dlMu sync.Mutex // 串行化单资产缓存落盘，防止并发写冲突
}

func newReleaseProxy(repo, cacheDir, baseURL string) *releaseProxy {
	repo = strings.TrimSpace(repo)
	if repo == "" {
		repo = defaultReleaseRepo
	}
	cacheDir = strings.TrimSpace(cacheDir)
	if cacheDir == "" {
		cacheDir = filepath.Join(os.TempDir(), "agent-status-release-cache")
	}
	return &releaseProxy{
		repo:          repo,
		cacheDir:      cacheDir,
		baseURL:       strings.TrimRight(strings.TrimSpace(baseURL), "/"),
		githubAPIBase: "https://api.github.com",
		githubWebBase: "https://github.com",
		httpClient:    &http.Client{Timeout: 180 * time.Second},
		assetURLs:     make(map[string]map[string]string),
		checksums:     make(map[string]map[string]string),
	}
}

func (s *Server) getReleaseProxy() *releaseProxy {
	s.releaseOnce.Do(func() {
		s.releases = newReleaseProxy(s.ReleaseRepo, s.ReleaseCacheDir, s.ReleaseBaseURL)
	})
	return s.releases
}

func validReleaseTag(tag string) bool {
	if tag == "" || strings.Contains(tag, "..") || strings.ContainsAny(tag, `/\`) {
		return false
	}
	return releaseTagPattern.MatchString(tag)
}

func validTargetOS(goos string) bool {
	return goos == "linux" || goos == "windows"
}

func validTargetArch(goarch string) bool {
	return goarch == "amd64" || goarch == "arm64"
}

func validComponent(comp string) bool {
	return comp == "monitor" || comp == "server" || comp == "app"
}

func validReleaseTarget(component, goos, goarch string) bool {
	switch component {
	case "monitor", "server":
		return validTargetOS(goos) && validTargetArch(goarch)
	case "app":
		if goos == "android" {
			return goarch == "" || goarch == "universal" || goarch == "arm64"
		}
		if goos == "windows" {
			return goarch == "" || goarch == "amd64"
		}
		return false
	default:
		return false
	}
}

func releaseAssetName(component, goos, goarch string) string {
	if component == "app" {
		if goos == "android" {
			return "qingya-android-release.apk"
		}
		if goos == "windows" {
			return "qingya-windows-setup.exe"
		}
	}
	ext := ""
	if goos == "windows" {
		ext = ".exe"
	}
	return fmt.Sprintf("agent-status-%s-%s-%s%s", component, goos, goarch, ext)
}

func parseAppAssetName(name string) (osName, arch string, ok bool) {
	switch name {
	case "qingya-android-release.apk":
		return "android", "universal", true
	case "qingya-windows-setup.exe":
		return "windows", "amd64", true
	default:
		return "", "", false
	}
}

func parseMonitorAssetName(name string) (osName, arch string, ok bool) {
	if !strings.HasPrefix(name, "agent-status-monitor-") {
		return "", "", false
	}
	rest := strings.TrimPrefix(name, "agent-status-monitor-")
	rest = strings.TrimSuffix(rest, ".exe")
	parts := strings.Split(rest, "-")
	if len(parts) != 2 {
		return "", "", false
	}
	if !validTargetOS(parts[0]) || !validTargetArch(parts[1]) {
		return "", "", false
	}
	return parts[0], parts[1], true
}

func parseSHA256Sums(r io.Reader) map[string]string {
	out := make(map[string]string)
	sc := bufio.NewScanner(r)
	for sc.Scan() {
		line := strings.TrimSpace(sc.Text())
		if line == "" || strings.HasPrefix(line, "#") {
			continue
		}
		fields := strings.Fields(line)
		if len(fields) < 2 {
			continue
		}
		sum := strings.ToLower(strings.TrimSpace(fields[0]))
		if len(sum) != 64 {
			continue
		}
		if _, err := hex.DecodeString(sum); err != nil {
			continue
		}
		fname := strings.TrimPrefix(fields[1], "*")
		fname = strings.TrimPrefix(fname, "./")
		fname = filepath.Base(fname)
		if fname != "" && fname != "." {
			out[fname] = sum
		}
	}
	return out
}

func (p *releaseProxy) localDir() (string, bool) {
	if p.baseURL == "" {
		return "", false
	}
	if strings.HasPrefix(p.baseURL, "http://") || strings.HasPrefix(p.baseURL, "https://") {
		return "", false
	}
	if strings.HasPrefix(p.baseURL, "file://") {
		u, err := url.Parse(p.baseURL)
		if err == nil && u.Path != "" {
			return u.Path, true
		}
	}
	return p.baseURL, true
}

func (p *releaseProxy) Latest(ctx context.Context, forceRefresh bool) (apitypes.ReleaseInfoResponse, error) {
	// 本地目录模式下直接读盘（微秒级），确保工作流同步最新包后立即生效，不受 15 分钟内存缓存延迟影响。
	_, isLocal := p.localDir()
	p.metaMu.Lock()
	if !forceRefresh && !isLocal && p.cachedMeta != nil && time.Since(p.cachedAt) < releaseMetaCacheTTL {
		cp := *p.cachedMeta
		cp.Assets = append([]apitypes.ReleaseAsset(nil), p.cachedMeta.Assets...)
		cp.AppAssets = append([]apitypes.ReleaseAsset(nil), p.cachedMeta.AppAssets...)
		p.metaMu.Unlock()
		return cp, nil
	}
	p.metaMu.Unlock()

	info, urls, sums, err := p.fetchLatest(ctx)
	if err != nil {
		return apitypes.ReleaseInfoResponse{}, err
	}

	p.metaMu.Lock()
	p.cachedMeta = &info
	p.cachedAt = time.Now()
	if info.Tag != "" {
		if len(urls) > 0 {
			p.assetURLs[info.Tag] = urls
		}
		if len(sums) > 0 {
			p.checksums[info.Tag] = sums
		}
	}
	cp := info
	cp.Assets = append([]apitypes.ReleaseAsset(nil), info.Assets...)
	cp.AppAssets = append([]apitypes.ReleaseAsset(nil), info.AppAssets...)
	p.metaMu.Unlock()
	return cp, nil
}

func (p *releaseProxy) fetchLatest(ctx context.Context) (apitypes.ReleaseInfoResponse, map[string]string, map[string]string, error) {
	if dir, ok := p.localDir(); ok {
		return p.fetchLatestLocal(dir)
	}
	if p.baseURL != "" {
		return p.fetchLatestCustomHTTP(ctx, p.baseURL)
	}
	return p.fetchLatestGitHub(ctx)
}

func (p *releaseProxy) fetchLatestLocal(dir string) (apitypes.ReleaseInfoResponse, map[string]string, map[string]string, error) {
	var meta struct {
		Tag         string    `json:"tag"`
		Version     string    `json:"version"`
		PublishedAt time.Time `json:"published_at"`
		Notes       string    `json:"notes"`
	}
	if b, err := os.ReadFile(filepath.Join(dir, "latest.json")); err == nil {
		_ = json.Unmarshal(b, &meta)
	}
	tag := strings.TrimSpace(meta.Tag)
	if tag == "" {
		tag = strings.TrimSpace(meta.Version)
	}
	if tag == "" {
		if b, err := os.ReadFile(filepath.Join(dir, "version.txt")); err == nil {
			tag = strings.TrimSpace(string(b))
		}
	}
	if tag == "" {
		tag = "local"
	}
	if !validReleaseTag(tag) {
		return apitypes.ReleaseInfoResponse{}, nil, nil, fmt.Errorf("invalid local release tag %q", tag)
	}

	// 支持平铺目录 <dir>/... 或按 tag 分层目录 <dir>/<tag>/...
	assetDir := dir
	if st, err := os.Stat(filepath.Join(dir, tag)); err == nil && st.IsDir() {
		assetDir = filepath.Join(dir, tag)
	}

	notes := strings.TrimSpace(meta.Notes)
	if notes == "" {
		for _, pth := range []string{
			filepath.Join(assetDir, "release-notes.md"),
			filepath.Join(dir, "release-notes.md"),
		} {
			if b, err := os.ReadFile(pth); err == nil && len(bytesTrimSpace(b)) > 0 {
				notes = strings.TrimSpace(string(b))
				break
			}
		}
	}

	sums := map[string]string{}
	if f, err := os.Open(filepath.Join(assetDir, "sha256sums.txt")); err == nil {
		sums = parseSHA256Sums(f)
		_ = f.Close()
	}

	entries, err := os.ReadDir(assetDir)
	if err != nil {
		return apitypes.ReleaseInfoResponse{}, nil, nil, fmt.Errorf("read local release dir: %w", err)
	}
	assets := make([]apitypes.ReleaseAsset, 0)
	appAssets := make([]apitypes.ReleaseAsset, 0)
	for _, e := range entries {
		if e.IsDir() {
			continue
		}
		fi, _ := e.Info()
		var sz int64
		if fi != nil {
			sz = fi.Size()
		}
		if osName, arch, ok := parseMonitorAssetName(e.Name()); ok {
			assets = append(assets, apitypes.ReleaseAsset{
				Name:      e.Name(),
				OS:        osName,
				Arch:      arch,
				Size:      sz,
				SHA256:    sums[e.Name()],
				ProxyPath: fmt.Sprintf("/api/v1/releases/download?version=%s&os=%s&arch=%s", url.QueryEscape(tag), osName, arch),
			})
			continue
		}
		if osName, arch, ok := parseAppAssetName(e.Name()); ok {
			appAssets = append(appAssets, apitypes.ReleaseAsset{
				Name:      e.Name(),
				OS:        osName,
				Arch:      arch,
				Size:      sz,
				SHA256:    sums[e.Name()],
				ProxyPath: fmt.Sprintf("/api/v1/releases/download?version=%s&component=app&os=%s&arch=%s", url.QueryEscape(tag), osName, arch),
			})
		}
	}
	sort.Slice(assets, func(i, j int) bool { return assets[i].Name < assets[j].Name })
	sort.Slice(appAssets, func(i, j int) bool { return appAssets[i].Name < appAssets[j].Name })
	info := apitypes.ReleaseInfoResponse{
		Version:     strings.TrimPrefix(tag, "v"),
		Tag:         tag,
		PublishedAt: meta.PublishedAt,
		Notes:       notes,
		Assets:      assets,
		AppAssets:   appAssets,
	}
	return info, nil, sums, nil
}

func bytesTrimSpace(b []byte) []byte {
	return []byte(strings.TrimSpace(string(b)))
}

func (p *releaseProxy) fetchLatestCustomHTTP(ctx context.Context, base string) (apitypes.ReleaseInfoResponse, map[string]string, map[string]string, error) {
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, base+"/latest.json", nil)
	if err != nil {
		return apitypes.ReleaseInfoResponse{}, nil, nil, err
	}
	resp, err := p.httpClient.Do(req)
	if err != nil {
		return apitypes.ReleaseInfoResponse{}, nil, nil, err
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		return apitypes.ReleaseInfoResponse{}, nil, nil, fmt.Errorf("custom release metadata status %d", resp.StatusCode)
	}
	var meta struct {
		Tag         string    `json:"tag"`
		Version     string    `json:"version"`
		PublishedAt time.Time `json:"published_at"`
	}
	if err := json.NewDecoder(resp.Body).Decode(&meta); err != nil {
		return apitypes.ReleaseInfoResponse{}, nil, nil, err
	}
	tag := strings.TrimSpace(meta.Tag)
	if tag == "" {
		tag = strings.TrimSpace(meta.Version)
	}
	if !validReleaseTag(tag) {
		return apitypes.ReleaseInfoResponse{}, nil, nil, fmt.Errorf("invalid release tag %q", tag)
	}
	sums, _ := p.fetchSHA256URL(ctx, fmt.Sprintf("%s/%s/sha256sums.txt", base, url.PathEscape(tag)))
	assets := make([]apitypes.ReleaseAsset, 0, len(sums))
	urls := make(map[string]string, len(sums))
	for name, sum := range sums {
		osName, arch, ok := parseMonitorAssetName(name)
		if !ok {
			continue
		}
		urls[name] = fmt.Sprintf("%s/%s/%s", base, url.PathEscape(tag), url.PathEscape(name))
		assets = append(assets, apitypes.ReleaseAsset{
			Name:      name,
			OS:        osName,
			Arch:      arch,
			SHA256:    sum,
			ProxyPath: fmt.Sprintf("/api/v1/releases/download?version=%s&os=%s&arch=%s", url.QueryEscape(tag), osName, arch),
		})
	}
	sort.Slice(assets, func(i, j int) bool { return assets[i].Name < assets[j].Name })
	info := apitypes.ReleaseInfoResponse{
		Version:     strings.TrimPrefix(tag, "v"),
		Tag:         tag,
		PublishedAt: meta.PublishedAt,
		Assets:      assets,
	}
	return info, urls, sums, nil
}

func parseGitHubAssetSHA256Digest(raw string) string {
	s := strings.ToLower(strings.TrimSpace(raw))
	if !strings.HasPrefix(s, "sha256:") {
		return ""
	}
	sum := strings.TrimSpace(strings.TrimPrefix(s, "sha256:"))
	if len(sum) != 64 {
		return ""
	}
	if _, err := hex.DecodeString(sum); err != nil {
		return ""
	}
	return sum
}

func (p *releaseProxy) fetchLatestGitHub(ctx context.Context) (apitypes.ReleaseInfoResponse, map[string]string, map[string]string, error) {
	apiBase := strings.TrimRight(strings.TrimSpace(p.githubAPIBase), "/")
	if apiBase == "" {
		apiBase = "https://api.github.com"
	}
	apiURL := fmt.Sprintf("%s/repos/%s/releases/latest", apiBase, p.repo)
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, apiURL, nil)
	if err != nil {
		return apitypes.ReleaseInfoResponse{}, nil, nil, err
	}
	req.Header.Set("Accept", "application/vnd.github+json")
	req.Header.Set("User-Agent", "agent-status-server")
	if tok := strings.TrimSpace(os.Getenv("GITHUB_TOKEN")); tok != "" {
		req.Header.Set("Authorization", "Bearer "+tok)
	}
	resp, err := p.httpClient.Do(req)
	if err != nil {
		return apitypes.ReleaseInfoResponse{}, nil, nil, err
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		return apitypes.ReleaseInfoResponse{}, nil, nil, fmt.Errorf("github release api returned %d", resp.StatusCode)
	}
	var gh struct {
		TagName     string    `json:"tag_name"`
		Body        string    `json:"body"`
		PublishedAt time.Time `json:"published_at"`
		Assets      []struct {
			Name               string `json:"name"`
			Size               int64  `json:"size"`
			Digest             string `json:"digest"`
			BrowserDownloadURL string `json:"browser_download_url"`
		} `json:"assets"`
	}
	if err := json.NewDecoder(resp.Body).Decode(&gh); err != nil {
		return apitypes.ReleaseInfoResponse{}, nil, nil, err
	}
	tag := strings.TrimSpace(gh.TagName)
	if !validReleaseTag(tag) {
		return apitypes.ReleaseInfoResponse{}, nil, nil, fmt.Errorf("invalid github tag %q", tag)
	}

	urls := make(map[string]string, len(gh.Assets))
	sums := make(map[string]string, len(gh.Assets))
	var sumsURL string
	missingDigest := false
	for _, a := range gh.Assets {
		urls[a.Name] = a.BrowserDownloadURL
		if a.Name == "sha256sums.txt" {
			sumsURL = a.BrowserDownloadURL
			continue
		}
		if d := parseGitHubAssetSHA256Digest(a.Digest); d != "" {
			sums[a.Name] = d
		} else {
			_, _, isMon := parseMonitorAssetName(a.Name)
			_, _, isApp := parseAppAssetName(a.Name)
			if isMon || isApp {
				missingDigest = true
			}
		}
	}
	// 仅在 GitHub API 资产元数据缺少 digest 时，才尝试以短超时回退拉取 sha256sums.txt，避免阻塞版本查询。
	if missingDigest && sumsURL != "" {
		sumCtx, cancel := context.WithTimeout(ctx, 15*time.Second)
		fallbackSums, _ := p.fetchSHA256URL(sumCtx, sumsURL)
		cancel()
		for k, v := range fallbackSums {
			if sums[k] == "" {
				sums[k] = v
			}
		}
	}
	assets := make([]apitypes.ReleaseAsset, 0)
	appAssets := make([]apitypes.ReleaseAsset, 0)
	for _, a := range gh.Assets {
		if osName, arch, ok := parseMonitorAssetName(a.Name); ok {
			assets = append(assets, apitypes.ReleaseAsset{
				Name:        a.Name,
				OS:          osName,
				Arch:        arch,
				Size:        a.Size,
				SHA256:      sums[a.Name],
				ProxyPath:   fmt.Sprintf("/api/v1/releases/download?version=%s&os=%s&arch=%s", url.QueryEscape(tag), osName, arch),
				DownloadURL: a.BrowserDownloadURL,
			})
			continue
		}
		if osName, arch, ok := parseAppAssetName(a.Name); ok {
			appAssets = append(appAssets, apitypes.ReleaseAsset{
				Name:        a.Name,
				OS:          osName,
				Arch:        arch,
				Size:        a.Size,
				SHA256:      sums[a.Name],
				ProxyPath:   fmt.Sprintf("/api/v1/releases/download?version=%s&component=app&os=%s&arch=%s", url.QueryEscape(tag), osName, arch),
				DownloadURL: a.BrowserDownloadURL,
			})
		}
	}
	sort.Slice(assets, func(i, j int) bool { return assets[i].Name < assets[j].Name })
	sort.Slice(appAssets, func(i, j int) bool { return appAssets[i].Name < appAssets[j].Name })
	info := apitypes.ReleaseInfoResponse{
		Version:     strings.TrimPrefix(tag, "v"),
		Tag:         tag,
		PublishedAt: gh.PublishedAt,
		Notes:       strings.TrimSpace(gh.Body),
		Assets:      assets,
		AppAssets:   appAssets,
	}
	return info, urls, sums, nil
}

func (p *releaseProxy) fetchSHA256URL(ctx context.Context, targetURL string) (map[string]string, error) {
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, targetURL, nil)
	if err != nil {
		return nil, err
	}
	req.Header.Set("User-Agent", "agent-status-server")
	resp, err := p.httpClient.Do(req)
	if err != nil {
		return nil, err
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		return nil, fmt.Errorf("sha256sums status %d", resp.StatusCode)
	}
	return parseSHA256Sums(io.LimitReader(resp.Body, 1<<20)), nil
}

func (p *releaseProxy) expectedSHA256(ctx context.Context, tag, filename string) (string, error) {
	p.metaMu.Lock()
	if m, ok := p.checksums[tag]; ok {
		sum := m[filename]
		p.metaMu.Unlock()
		return sum, nil
	}
	p.metaMu.Unlock()

	var sums map[string]string
	var err error
	if dir, ok := p.localDir(); ok {
		for _, candidate := range []string{
			filepath.Join(dir, tag, "sha256sums.txt"),
			filepath.Join(dir, "sha256sums.txt"),
		} {
			if f, ferr := os.Open(candidate); ferr == nil {
				sums = parseSHA256Sums(f)
				_ = f.Close()
				break
			}
		}
	} else {
		var sumURL string
		if p.baseURL != "" {
			sumURL = fmt.Sprintf("%s/%s/sha256sums.txt", p.baseURL, url.PathEscape(tag))
		} else {
			webBase := strings.TrimRight(strings.TrimSpace(p.githubWebBase), "/")
			if webBase == "" {
				webBase = "https://github.com"
			}
			sumURL = fmt.Sprintf("%s/%s/releases/download/%s/sha256sums.txt", webBase, p.repo, url.PathEscape(tag))
		}
		sums, err = p.fetchSHA256URL(ctx, sumURL)
		if err != nil {
			return "", err
		}
	}

	if len(sums) > 0 {
		p.metaMu.Lock()
		p.checksums[tag] = sums
		p.metaMu.Unlock()
	}
	return sums[filename], nil
}

func fileSHA256(path string) (string, error) {
	f, err := os.Open(path)
	if err != nil {
		return "", err
	}
	defer f.Close()
	h := sha256.New()
	if _, err := io.Copy(h, f); err != nil {
		return "", err
	}
	return hex.EncodeToString(h.Sum(nil)), nil
}

// ResolveDirectDownload 在 GitHub Releases 模式下直接解析上游直链（不经服务端拉取和缓存二进制），
// 让监测端/客户端自行下载；若服务端配置了本地目录或自定义镜像源，则返回 isDirect=false 走原有转发逻辑。
func (p *releaseProxy) ResolveDirectDownload(ctx context.Context, version, component, goos, goarch string) (directURL, resolvedTag, sum string, isDirect bool, err error) {
	if p.baseURL != "" {
		return "", "", "", false, nil
	}
	component = strings.ToLower(strings.TrimSpace(component))
	if component == "" {
		component = "monitor"
	}
	goos = strings.ToLower(strings.TrimSpace(goos))
	goarch = strings.ToLower(strings.TrimSpace(goarch))
	if !validReleaseTarget(component, goos, goarch) {
		return "", "", "", false, fmt.Errorf("invalid component/os/arch")
	}

	tag := strings.TrimSpace(version)
	if tag == "" || strings.EqualFold(tag, "latest") {
		info, lerr := p.Latest(ctx, false)
		if lerr != nil {
			return "", "", "", false, fmt.Errorf("resolve latest release: %w", lerr)
		}
		tag = info.Tag
	}
	if !validReleaseTag(tag) {
		return "", "", "", false, fmt.Errorf("invalid version tag")
	}

	filename := releaseAssetName(component, goos, goarch)
	p.metaMu.Lock()
	if m, ok := p.assetURLs[tag]; ok {
		directURL = strings.TrimSpace(m[filename])
	}
	if m, ok := p.checksums[tag]; ok {
		sum = strings.TrimSpace(m[filename])
	}
	p.metaMu.Unlock()

	if directURL == "" {
		webBase := strings.TrimRight(strings.TrimSpace(p.githubWebBase), "/")
		if webBase == "" {
			webBase = "https://github.com"
		}
		directURL = fmt.Sprintf("%s/%s/releases/download/%s/%s", webBase, p.repo, url.PathEscape(tag), url.PathEscape(filename))
	}
	return directURL, tag, sum, true, nil
}

// EnsureAsset downloads (if not yet cached) and SHA256-verifies a release binary,
// returning its local cache file path, resolved tag, filename, and verified sha256.
func (p *releaseProxy) EnsureAsset(ctx context.Context, version, component, goos, goarch string) (localPath, resolvedTag, filename, sum string, err error) {
	component = strings.ToLower(strings.TrimSpace(component))
	if component == "" {
		component = "monitor"
	}
	goos = strings.ToLower(strings.TrimSpace(goos))
	goarch = strings.ToLower(strings.TrimSpace(goarch))
	if !validReleaseTarget(component, goos, goarch) {
		return "", "", "", "", fmt.Errorf("invalid component/os/arch")
	}

	tag := strings.TrimSpace(version)
	if tag == "" || strings.EqualFold(tag, "latest") {
		info, lerr := p.Latest(ctx, false)
		if lerr != nil {
			return "", "", "", "", fmt.Errorf("resolve latest release: %w", lerr)
		}
		tag = info.Tag
	}
	if !validReleaseTag(tag) {
		return "", "", "", "", fmt.Errorf("invalid version tag")
	}

	filename = releaseAssetName(component, goos, goarch)
	cachePath := filepath.Join(p.cacheDir, tag, filename)

	p.dlMu.Lock()
	defer p.dlMu.Unlock()

	expected, _ := p.expectedSHA256(ctx, tag, filename)
	if _, statErr := os.Stat(cachePath); statErr == nil {
		got, herr := fileSHA256(cachePath)
		if herr == nil && (expected == "" || got == expected) {
			return cachePath, tag, filename, got, nil
		}
		// 缓存文件损坏或哈希不符，移除后重拉。
		_ = os.Remove(cachePath)
	}

	if err := os.MkdirAll(filepath.Dir(cachePath), 0o755); err != nil {
		return "", "", "", "", err
	}
	tmpPath := cachePath + ".tmp"
	_ = os.Remove(tmpPath)

	var gotHash string
	if dir, ok := p.localDir(); ok {
		src := filepath.Join(dir, tag, filename)
		if _, serr := os.Stat(src); serr != nil {
			src = filepath.Join(dir, filename)
		}
		gotHash, err = copyAndHash(src, tmpPath)
		if err != nil {
			_ = os.Remove(tmpPath)
			return "", "", "", "", fmt.Errorf("read local release asset %s: %w", filename, err)
		}
	} else {
		var dlURL string
		p.metaMu.Lock()
		if m, ok := p.assetURLs[tag]; ok {
			dlURL = m[filename]
		}
		p.metaMu.Unlock()
		if dlURL == "" {
			if p.baseURL != "" {
				dlURL = fmt.Sprintf("%s/%s/%s", p.baseURL, url.PathEscape(tag), url.PathEscape(filename))
			} else {
				webBase := strings.TrimRight(strings.TrimSpace(p.githubWebBase), "/")
				if webBase == "" {
					webBase = "https://github.com"
				}
				dlURL = fmt.Sprintf("%s/%s/releases/download/%s/%s", webBase, p.repo, url.PathEscape(tag), url.PathEscape(filename))
			}
		}
		gotHash, err = p.downloadAndHash(ctx, dlURL, tmpPath)
		if err != nil {
			_ = os.Remove(tmpPath)
			return "", "", "", "", err
		}
	}

	if expected != "" && !strings.EqualFold(gotHash, expected) {
		_ = os.Remove(tmpPath)
		return "", "", "", "", fmt.Errorf("sha256 mismatch for %s: expected %s got %s", filename, expected, gotHash)
	}
	if err := os.Rename(tmpPath, cachePath); err != nil {
		_ = os.Remove(tmpPath)
		return "", "", "", "", err
	}
	return cachePath, tag, filename, gotHash, nil
}

func copyAndHash(srcPath, dstPath string) (string, error) {
	in, err := os.Open(srcPath)
	if err != nil {
		return "", err
	}
	defer in.Close()
	out, err := os.OpenFile(dstPath, os.O_CREATE|os.O_WRONLY|os.O_TRUNC, 0o644)
	if err != nil {
		return "", err
	}
	defer out.Close()
	h := sha256.New()
	if _, err := io.Copy(io.MultiWriter(out, h), io.LimitReader(in, maxReleaseAssetBytes)); err != nil {
		return "", err
	}
	if err := out.Sync(); err != nil {
		return "", err
	}
	return hex.EncodeToString(h.Sum(nil)), nil
}

func (p *releaseProxy) downloadAndHash(ctx context.Context, dlURL, dstPath string) (string, error) {
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, dlURL, nil)
	if err != nil {
		return "", err
	}
	req.Header.Set("User-Agent", "agent-status-server")
	if tok := strings.TrimSpace(os.Getenv("GITHUB_TOKEN")); tok != "" && strings.Contains(dlURL, "github.com") {
		req.Header.Set("Authorization", "Bearer "+tok)
	}
	resp, err := p.httpClient.Do(req)
	if err != nil {
		return "", err
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		return "", fmt.Errorf("upstream download returned %d", resp.StatusCode)
	}
	out, err := os.OpenFile(dstPath, os.O_CREATE|os.O_WRONLY|os.O_TRUNC, 0o644)
	if err != nil {
		return "", err
	}
	defer out.Close()
	h := sha256.New()
	n, err := io.Copy(io.MultiWriter(out, h), io.LimitReader(resp.Body, maxReleaseAssetBytes+1))
	if err != nil {
		return "", err
	}
	if n > maxReleaseAssetBytes {
		return "", fmt.Errorf("release asset exceeds %d bytes limit", maxReleaseAssetBytes)
	}
	if err := out.Sync(); err != nil {
		return "", err
	}
	return hex.EncodeToString(h.Sum(nil)), nil
}

func (s *Server) handleReleaseLatest(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodGet {
		writeErr(w, http.StatusMethodNotAllowed, "method_not_allowed", "GET required")
		return
	}
	refresh := r.URL.Query().Get("refresh") == "1" || strings.EqualFold(r.URL.Query().Get("refresh"), "true")
	info, err := s.getReleaseProxy().Latest(r.Context(), refresh)
	if err != nil {
		s.log().Warn("查询最新版本元数据失败", "错误", err)
		writeErr(w, http.StatusBadGateway, "release_upstream_error", err.Error())
		return
	}
	writeJSON(w, http.StatusOK, info)
}

func (s *Server) handleReleaseDownload(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodGet && r.Method != http.MethodHead {
		writeErr(w, http.StatusMethodNotAllowed, "method_not_allowed", "GET required")
		return
	}
	q := r.URL.Query()
	version := strings.TrimSpace(q.Get("version"))
	if version == "" {
		version = "latest"
	}
	component := strings.TrimSpace(q.Get("component"))
	if component == "" {
		component = "monitor"
	}
	goos := strings.ToLower(strings.TrimSpace(q.Get("os")))
	goarch := strings.ToLower(strings.TrimSpace(q.Get("arch")))
	if !validReleaseTarget(component, goos, goarch) {
		writeErr(w, http.StatusBadRequest, "invalid_query", "invalid component/os/arch")
		return
	}
	if !strings.EqualFold(version, "latest") && !validReleaseTag(version) {
		writeErr(w, http.StatusBadRequest, "invalid_query", "invalid version tag")
		return
	}

	proxy := s.getReleaseProxy()
	directURL, directTag, directSum, isDirect, err := proxy.ResolveDirectDownload(r.Context(), version, component, goos, goarch)
	if err != nil {
		s.log().Warn("解析版本直链失败", "版本", version, "平台", goos+"/"+goarch, "错误", err)
		writeErr(w, http.StatusBadGateway, "release_download_error", err.Error())
		return
	}
	if isDirect {
		w.Header().Set("X-Release-Version", directTag)
		if directSum != "" {
			w.Header().Set("X-Content-SHA256", directSum)
		}
		w.Header().Set("Cache-Control", "no-store")
		http.Redirect(w, r, directURL, http.StatusFound)
		return
	}

	cachePath, resolvedTag, filename, sum, err := proxy.EnsureAsset(r.Context(), version, component, goos, goarch)
	if err != nil {
		s.log().Warn("拉取或校验版本二进制失败", "版本", version, "平台", goos+"/"+goarch, "错误", err)
		writeErr(w, http.StatusBadGateway, "release_download_error", err.Error())
		return
	}
	f, err := os.Open(cachePath)
	if err != nil {
		writeErr(w, http.StatusInternalServerError, "release_cache_error", "failed to open cached binary")
		return
	}
	defer f.Close()
	fi, err := f.Stat()
	if err != nil {
		writeErr(w, http.StatusInternalServerError, "release_cache_error", "failed to stat cached binary")
		return
	}

	w.Header().Set("Content-Type", "application/octet-stream")
	w.Header().Set("Content-Disposition", fmt.Sprintf("attachment; filename=%q", filename))
	w.Header().Set("X-Content-SHA256", sum)
	w.Header().Set("X-Release-Version", resolvedTag)
	http.ServeContent(w, r, filename, fi.ModTime(), f)
}
