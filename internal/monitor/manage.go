package monitor

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/url"
	"os"
	"os/exec"
	"path"
	"path/filepath"
	"runtime"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"github.com/ynlea/agent-status/internal/mcp"
	"github.com/ynlea/agent-status/pkg/apitypes"
	"github.com/ynlea/agent-status/pkg/buildinfo"
)

const (
	maxSelfUpdateBytes           = 128 << 20 // 128 MiB
	defaultSelfUpdateReleaseRepo = "ynlea/agent-status"
	selfUpdateConnectTimeout     = 10 * time.Second
	selfUpdateHeaderTimeout      = 15 * time.Second
	selfUpdateServerProbeTimeout = 12 * time.Second
	selfUpdateStallTimeout       = 25 * time.Second
	selfUpdateTotalTimeout       = 180 * time.Second
)

// 与发版工作流及客户端更新服务保持一致的默认 GitHub 公共加速源列表。
var defaultSelfUpdateGHProxies = []string{
	"https://ghfast.top/",
	"https://gh-proxy.com/",
}

func (p *CommandController) runMonitorCommand(cmd apitypes.MachineCommand) (string, error) {
	switch cmd.Type {
	case apitypes.CommandTypeGetUsageConfig:
		snap := p.Cfg.UsageConfigSnapshot()
		raw, err := json.Marshal(snap)
		return string(raw), err

	case apitypes.CommandTypeUpdateUsageConfig:
		snap := p.Cfg.ApplyUsageUpdate(
			cmd.Payload.UsageDisabledAgents,
			cmd.Payload.UsageWSLMode,
			cmd.Payload.UsageDirs,
			cmd.Payload.ClearUsageDirs,
		)
		if cfgPath := strings.TrimSpace(p.Cfg.ConfigPath); cfgPath != "" {
			if err := persistUsageConfigToFile(cfgPath, snap); err != nil {
				return "", fmt.Errorf("persist monitor.json: %w", err)
			}
		}
		if p.Usage != nil {
			if cmd.Payload.ResetCursors {
				if _, err := p.Usage.ResetForRescan(); err != nil {
					return "", fmt.Errorf("reset cursors: %w", err)
				}
			} else {
				p.Usage.ForceDiscover()
			}
			if p.SyncRescanForTest {
				if err := p.Usage.SyncOnce(); err != nil {
					return "", fmt.Errorf("sync usage: %w", err)
				}
			} else {
				p.Usage.TriggerAsyncSync()
			}
		}
		raw, err := json.Marshal(snap)
		return string(raw), err

	case apitypes.CommandTypeRescanUsage:
		if p.Usage == nil {
			return "", fmt.Errorf("usage syncer is disabled on this monitor")
		}
		discovered, err := p.Usage.ResetForRescan()
		if err != nil {
			return "", fmt.Errorf("reset usage cursors: %w", err)
		}
		if p.SyncRescanForTest {
			if err := p.Usage.SyncOnce(); err != nil {
				return "", fmt.Errorf("rescan usage sync: %w", err)
			}
		} else {
			p.Usage.TriggerAsyncSync()
		}
		raw, err := json.Marshal(map[string]interface{}{
			"reset":            true,
			"files_discovered": discovered,
			"rescan_started":   true,
		})
		return string(raw), err

	case apitypes.CommandTypeGetStatusConfig:
		opts := SetupOptions{}
		if p.SetupOptsForTest != nil {
			opts = *p.SetupOptsForTest
		}
		snap := BuildStatusConfigSnapshot(p.Cfg, opts, nil)
		raw, err := json.Marshal(snap)
		return string(raw), err

	case apitypes.CommandTypeSetupStatusHooks:
		opts := SetupOptions{}
		if p.SetupOptsForTest != nil {
			opts = *p.SetupOptsForTest
		}
		if cmd.Payload.StatusDisabledAgents != nil || len(cmd.Payload.StatusModes) > 0 || cmd.Payload.ClearStatusModes {
			disabled, modes := p.Cfg.ApplyStatusUpdate(
				cmd.Payload.StatusDisabledAgents,
				cmd.Payload.StatusModes,
				cmd.Payload.ClearStatusModes,
			)
			if cfgPath := strings.TrimSpace(p.Cfg.ConfigPath); cfgPath != "" {
				if err := persistStatusConfigToFile(cfgPath, disabled, modes); err != nil {
					return "", fmt.Errorf("persist status config: %w", err)
				}
			}
		}
		var results []apitypes.MonitorStatusOpResult
		installSet := map[string]struct{}{}
		if cmd.Payload.InstallAll {
			for _, info := range DetectStatusAgents(p.Cfg, opts) {
				if info.Installed && info.SupportsHook && !info.Disabled {
					installSet[info.Agent] = struct{}{}
				}
			}
		}
		for _, a := range cmd.Payload.InstallAgents {
			if slug := sanitizeAgentSlug(a); slug != "unknown" {
				installSet[slug] = struct{}{}
			}
		}
		for _, spec := range allAgentSpecs {
			if _, ok := installSet[spec.Slug]; ok {
				results = append(results, SetupStatusAgent(spec.Slug, opts))
			}
		}
		for _, a := range cmd.Payload.UninstallAgents {
			if slug := sanitizeAgentSlug(a); slug != "unknown" {
				results = append(results, UninstallStatusAgent(slug, opts))
			}
		}
		if p.State != nil {
			p.State.Reload()
		}
		snap := BuildStatusConfigSnapshot(p.Cfg, opts, results)
		raw, err := json.Marshal(snap)
		return string(raw), err

	case apitypes.CommandTypeRefreshQuota:
		if p.Quota == nil {
			return "", fmt.Errorf("quota syncer is disabled on this monitor")
		}
		agent := strings.TrimSpace(cmd.Payload.QuotaAgent)
		if p.SyncRescanForTest {
			n, err := p.Quota.SyncOnce(context.Background(), agent, true)
			if err != nil {
				return "", fmt.Errorf("refresh quota: %w", err)
			}
			raw, err := json.Marshal(map[string]interface{}{
				"refreshed": true,
				"agent":     agent,
				"count":     n,
			})
			return string(raw), err
		}
		p.Quota.TriggerAsyncRefresh(agent)
		raw, err := json.Marshal(map[string]interface{}{
			"refreshed": true,
			"agent":     agent,
		})
		return string(raw), err

	case apitypes.CommandTypeGetQuotaConfig:
		var diags []apitypes.QuotaDiagnostic
		if p.Quota != nil {
			diags = p.Quota.Diagnostics()
		}
		snap := p.Cfg.QuotaConfigSnapshot(diags)
		raw, err := json.Marshal(snap)
		return string(raw), err

	case apitypes.CommandTypeUpdateQuotaConfig:
		snap := p.Cfg.ApplyQuotaUpdate(cmd.Payload.QuotaDisabledAgents, cmd.Payload.QuotaIntervalSec)
		if cfgPath := strings.TrimSpace(p.Cfg.ConfigPath); cfgPath != "" {
			if err := persistQuotaConfigToFile(cfgPath, snap); err != nil {
				return "", fmt.Errorf("persist quota config: %w", err)
			}
		}
		if p.Quota != nil {
			if p.SyncRescanForTest {
				_, _ = p.Quota.SyncOnce(context.Background(), "", true)
			} else {
				p.Quota.TriggerAsyncRefresh("")
			}
			snap.Diagnostics = p.Quota.Diagnostics()
		}
		raw, err := json.Marshal(snap)
		return string(raw), err

	case apitypes.CommandTypeSelfUpdate:
		res, _, _, err := p.executeSelfUpdate(cmd)
		return res, err

	default:
		if isMCPCommand(cmd.Type) {
			return p.runMCPCommand(cmd)
		}
		if isSkillCommand(cmd.Type) {
			return p.runSkillCommand(cmd)
		}
		return "", fmt.Errorf("unsupported monitor command: %s", cmd.Type)
	}
}

func persistUsageConfigToFile(cfgPath string, snap apitypes.MonitorUsageConfigSnapshot) error {
	rawMap := map[string]interface{}{}
	if data, err := os.ReadFile(cfgPath); err == nil {
		data = bytes.TrimPrefix(data, []byte{0xEF, 0xBB, 0xBF})
		_ = json.Unmarshal(data, &rawMap)
	}
	if len(snap.UsageDisabledAgents) == 0 {
		delete(rawMap, "usage_disabled_agents")
	} else {
		rawMap["usage_disabled_agents"] = snap.UsageDisabledAgents
	}
	if snap.UsageWSLMode == "" || snap.UsageWSLMode == WSLModeBoth {
		delete(rawMap, "usage_wsl_mode")
	} else {
		rawMap["usage_wsl_mode"] = snap.UsageWSLMode
	}
	if len(snap.UsageDirs) == 0 {
		delete(rawMap, "usage_dirs")
	} else {
		rawMap["usage_dirs"] = snap.UsageDirs
	}
	out, err := json.MarshalIndent(rawMap, "", "  ")
	if err != nil {
		return err
	}
	out = append(out, '\n')
	if err := os.MkdirAll(filepath.Dir(cfgPath), 0o755); err != nil {
		return err
	}
	tmp := cfgPath + ".tmp"
	if err := os.WriteFile(tmp, out, 0o600); err != nil {
		return err
	}
	return os.Rename(tmp, cfgPath)
}

func persistStatusConfigToFile(cfgPath string, disabled []string, modes map[string]string) error {
	rawMap := map[string]interface{}{}
	if data, err := os.ReadFile(cfgPath); err == nil {
		data = bytes.TrimPrefix(data, []byte{0xEF, 0xBB, 0xBF})
		_ = json.Unmarshal(data, &rawMap)
	}
	if len(disabled) == 0 {
		delete(rawMap, "status_disabled_agents")
	} else {
		rawMap["status_disabled_agents"] = disabled
	}
	if len(modes) == 0 {
		delete(rawMap, "status_modes")
	} else {
		rawMap["status_modes"] = modes
	}
	out, err := json.MarshalIndent(rawMap, "", "  ")
	if err != nil {
		return err
	}
	out = append(out, '\n')
	if err := os.MkdirAll(filepath.Dir(cfgPath), 0o755); err != nil {
		return err
	}
	tmp := cfgPath + ".tmp"
	if err := os.WriteFile(tmp, out, 0o600); err != nil {
		return err
	}
	return os.Rename(tmp, cfgPath)
}

func persistQuotaConfigToFile(cfgPath string, snap apitypes.MonitorQuotaConfigSnapshot) error {
	rawMap := map[string]interface{}{}
	if data, err := os.ReadFile(cfgPath); err == nil {
		data = bytes.TrimPrefix(data, []byte{0xEF, 0xBB, 0xBF})
		_ = json.Unmarshal(data, &rawMap)
	}
	if len(snap.QuotaDisabledAgents) == 0 {
		delete(rawMap, "quota_disabled_agents")
	} else {
		rawMap["quota_disabled_agents"] = snap.QuotaDisabledAgents
	}
	if snap.QuotaIntervalSec > 0 && snap.QuotaIntervalSec != 300 {
		rawMap["quota_interval_sec"] = snap.QuotaIntervalSec
	} else {
		delete(rawMap, "quota_interval_sec")
	}
	out, err := json.MarshalIndent(rawMap, "", "  ")
	if err != nil {
		return err
	}
	out = append(out, '\n')
	if err := os.MkdirAll(filepath.Dir(cfgPath), 0o755); err != nil {
		return err
	}
	tmp := cfgPath + ".tmp"
	if err := os.WriteFile(tmp, out, 0o600); err != nil {
		return err
	}
	return os.Rename(tmp, cfgPath)
}

func normalizedURLOrigin(u *url.URL) (scheme, host, port string, ok bool) {
	if u == nil {
		return "", "", "", false
	}
	scheme = strings.ToLower(strings.TrimSpace(u.Scheme))
	if scheme != "http" && scheme != "https" {
		return "", "", "", false
	}
	if u.User != nil {
		return "", "", "", false
	}
	host = strings.ToLower(strings.TrimSpace(u.Hostname()))
	if host == "" {
		return "", "", "", false
	}
	port = u.Port()
	if port == "" {
		if scheme == "https" {
			port = "443"
		} else {
			port = "80"
		}
	}
	return scheme, host, port, true
}

func isTrustedServerReleaseURL(baseU, targetU *url.URL) bool {
	bs, bh, bp, bok := normalizedURLOrigin(baseU)
	ts, th, tp, tok := normalizedURLOrigin(targetU)
	if !bok || !tok || bs != ts || bh != th || bp != tp {
		return false
	}
	if strings.Contains(targetU.Path, "..") || strings.Contains(strings.ToLower(targetU.RawPath), "%2e") {
		return false
	}
	basePrefix := strings.TrimSuffix(path.Clean("/"+strings.TrimPrefix(baseU.Path, "/")), "/")
	if basePrefix == "/" {
		basePrefix = ""
	}
	wantPath := basePrefix + "/api/v1/releases/download"
	cleanPath := path.Clean(targetU.Path)
	return cleanPath == wantPath || strings.HasPrefix(cleanPath, wantPath+"/")
}

// resolveSelfUpdateURL 解析升级下载地址，并返回是否严格属于同源服务端的 /api/v1/releases/download 接口。
// 非同源地址强制要求 https://，绝不携带 API Key，且不信任响应头中的 X-Content-SHA256。
func (p *CommandController) resolveSelfUpdateURL(payload apitypes.CommandPayload) (string, bool, error) {
	base, err := p.Rep.baseURL()
	if err != nil {
		return "", false, err
	}
	baseU, err := url.Parse(base)
	if err != nil {
		return "", false, fmt.Errorf("invalid server_url: %w", err)
	}
	dl := strings.TrimSpace(payload.DownloadURL)
	var rawURL string
	if dl != "" {
		if strings.HasPrefix(dl, "//") {
			return "", false, fmt.Errorf("invalid download_url: protocol-relative url not allowed")
		}
		if strings.HasPrefix(dl, "/") {
			rawURL = base + dl
		} else if strings.HasPrefix(strings.ToLower(dl), "http://") || strings.HasPrefix(strings.ToLower(dl), "https://") {
			rawURL = dl
		} else {
			return "", false, fmt.Errorf("invalid download_url scheme")
		}
	} else {
		ver := strings.TrimSpace(payload.TargetVersion)
		if ver == "" {
			ver = "latest"
		}
		q := url.Values{}
		q.Set("version", ver)
		q.Set("os", runtime.GOOS)
		q.Set("arch", runtime.GOARCH)
		q.Set("component", "monitor")
		rawURL = base + "/api/v1/releases/download?" + q.Encode()
	}
	targetU, err := url.Parse(rawURL)
	if err != nil {
		return "", false, fmt.Errorf("invalid download_url: %w", err)
	}
	scheme, _, _, ok := normalizedURLOrigin(targetU)
	if !ok {
		return "", false, fmt.Errorf("invalid download_url origin")
	}
	trusted := isTrustedServerReleaseURL(baseU, targetU)
	if !trusted && scheme != "https" {
		return "", false, fmt.Errorf("external download_url must use https scheme")
	}
	return targetU.String(), trusted, nil
}

// RunSelfCheck verifies monitor configuration and basic server reachability during upgrade preflight.
func RunSelfCheck(cfg *Config) error {
	if cfg == nil {
		return fmt.Errorf("empty monitor config")
	}
	if strings.TrimSpace(cfg.MachineID) == "" {
		return fmt.Errorf("machine_id is empty")
	}
	base := normalizeServerURL(cfg.ServerURL)
	if base == "" {
		return fmt.Errorf("server_url is empty")
	}
	if strings.TrimSpace(cfg.Key) == "" {
		return fmt.Errorf("api key is empty")
	}
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, base+"/healthz", nil)
	if err != nil {
		return fmt.Errorf("build health check request: %w", err)
	}
	client := &http.Client{Timeout: 5 * time.Second}
	resp, err := client.Do(req)
	if err != nil {
		return fmt.Errorf("server health check failed: %w", err)
	}
	defer resp.Body.Close()
	if resp.StatusCode >= 300 {
		return fmt.Errorf("server health check status %d", resp.StatusCode)
	}
	return nil
}

type downloadProgressWriter struct {
	total    int64
	written  int64
	lastPct  int
	lastSent time.Time
	onReport func(pct int, written, total int64)
}

func (w *downloadProgressWriter) Write(p []byte) (int, error) {
	n := len(p)
	w.written += int64(n)
	if w.onReport == nil {
		return n, nil
	}
	pct := 0
	if w.total > 0 {
		pct = int(w.written * 100 / w.total)
		if pct > 100 {
			pct = 100
		}
	}
	now := time.Now()
	if pct >= w.lastPct+10 || now.Sub(w.lastSent) >= 800*time.Millisecond {
		w.lastPct = pct
		w.lastSent = now
		w.onReport(pct, w.written, w.total)
	}
	return n, nil
}

func formatDownloadSize(n int64) string {
	const mb = 1024 * 1024
	if n >= mb {
		return fmt.Sprintf("%.1f MB", float64(n)/float64(mb))
	}
	return fmt.Sprintf("%.0f KB", float64(n)/1024.0)
}

func (p *CommandController) runSelfUpdatePrecheck(stagedPath string) error {
	if p.SelfUpdatePrecheckForTest != nil {
		return p.SelfUpdatePrecheckForTest(stagedPath)
	}
	if runtime.GOOS != "windows" {
		if err := os.Chmod(stagedPath, 0o755); err != nil {
			return fmt.Errorf("设置新程序执行权限失败: %w", err)
		}
	}
	args := []string{"-self-check"}
	if cfgPath := strings.TrimSpace(p.Cfg.ConfigPath); cfgPath != "" {
		args = append(args, "-config", cfgPath)
	}
	ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
	defer cancel()
	cmd := exec.CommandContext(ctx, stagedPath, args...)
	out, err := cmd.CombinedOutput()
	if err != nil {
		detail := strings.TrimSpace(string(out))
		if len(detail) > 220 {
			detail = detail[:220]
		}
		if detail != "" {
			return fmt.Errorf("新版本试跑自检失败: %s (%v)", detail, err)
		}
		return fmt.Errorf("新版本试跑自检失败: %w", err)
	}
	return nil
}

func (p *CommandController) reportProgressBestEffort(cmdID, stage, msg string, pct, extendSec int, resJSON string) {
	if p.Rep == nil || strings.TrimSpace(cmdID) == "" {
		return
	}
	if err := p.Rep.ReportCommandProgress(cmdID, stage, msg, pct, extendSec, resJSON); err != nil {
		p.log().Warn("上报升级进度失败", "命令标识", cmdID, "阶段", stage, "错误", err)
	}
}

func isValidSHA256Hex(s string) bool {
	if len(s) != 64 {
		return false
	}
	_, err := hex.DecodeString(s)
	return err == nil
}

func parseGitHubAssetDigestHex(raw string) string {
	s := strings.ToLower(strings.TrimSpace(raw))
	if !strings.HasPrefix(s, "sha256:") {
		return ""
	}
	sum := strings.TrimSpace(strings.TrimPrefix(s, "sha256:"))
	if !isValidSHA256Hex(sum) {
		return ""
	}
	return sum
}

func selfUpdateMonitorAssetName(goos, goarch string) string {
	ext := ""
	if goos == "windows" {
		ext = ".exe"
	}
	return fmt.Sprintf("agent-status-monitor-%s-%s%s", goos, goarch, ext)
}

func isValidSelfUpdateTag(tag string) bool {
	if tag == "" || len(tag) > 64 || strings.Contains(tag, "..") || strings.ContainsAny(tag, `/\`) {
		return false
	}
	for i := 0; i < len(tag); i++ {
		c := tag[i]
		ok := (c >= '0' && c <= '9') || (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || c == '.' || c == '_' || c == '-'
		if !ok {
			return false
		}
		if i == 0 && (c == '.' || c == '_' || c == '-') {
			return false
		}
	}
	return true
}

func isLoopbackURL(raw string) bool {
	u, err := url.Parse(strings.TrimSpace(raw))
	if err != nil {
		return false
	}
	host := strings.ToLower(strings.TrimSpace(u.Hostname()))
	if host == "localhost" {
		return true
	}
	ip := net.ParseIP(host)
	return ip != nil && ip.IsLoopback()
}

func (p *CommandController) effectiveReleaseRepo() string {
	if p != nil && strings.TrimSpace(p.SelfUpdateReleaseRepo) != "" {
		return strings.TrimSpace(p.SelfUpdateReleaseRepo)
	}
	if v := strings.TrimSpace(os.Getenv("AGENT_STATUS_RELEASE_REPO")); v != "" {
		return v
	}
	return defaultSelfUpdateReleaseRepo
}

func (p *CommandController) effectiveGitHubWebBase() string {
	if p != nil && strings.TrimSpace(p.SelfUpdateGitHubBaseForTest) != "" {
		return strings.TrimRight(strings.TrimSpace(p.SelfUpdateGitHubBaseForTest), "/")
	}
	return "https://github.com"
}

func (p *CommandController) effectiveGitHubAPIBase() string {
	if p != nil && strings.TrimSpace(p.SelfUpdateGitHubAPIBaseForTest) != "" {
		return strings.TrimRight(strings.TrimSpace(p.SelfUpdateGitHubAPIBaseForTest), "/")
	}
	return "https://api.github.com"
}

func (p *CommandController) resolveSelfUpdateProxy() mcp.ResolvedProxy {
	var proxyCfg *apitypes.MCPProxyConfig
	if p != nil && p.MCP != nil {
		if gw := p.MCP.Gateway(); gw != nil {
			if eff := gw.EffectiveConfig(); eff != nil {
				proxyCfg = eff.Proxy
			}
		}
	}
	return mcp.ResolveEffectiveProxy(proxyCfg)
}

func (p *CommandController) effectiveSelfUpdateGHProxies() []string {
	var rawList []string
	if p != nil && p.SelfUpdateGHProxiesForTest != nil {
		rawList = *p.SelfUpdateGHProxiesForTest
	} else if envVal, ok := os.LookupEnv("AGENT_STATUS_GH_PROXY"); ok {
		trimmed := strings.TrimSpace(envVal)
		switch strings.ToLower(trimmed) {
		case "", "off", "none", "direct", "0", "false":
			return nil
		default:
			rawList = strings.Split(trimmed, ",")
		}
	} else {
		rawList = defaultSelfUpdateGHProxies
	}
	out := make([]string, 0, len(rawList))
	seen := make(map[string]struct{}, len(rawList))
	for _, item := range rawList {
		px := strings.TrimSpace(item)
		if px == "" {
			continue
		}
		u, err := url.Parse(px)
		if err != nil {
			continue
		}
		scheme, _, _, ok := normalizedURLOrigin(u)
		if !ok || scheme != "https" {
			continue
		}
		if !strings.HasSuffix(px, "/") {
			px += "/"
		}
		if _, dup := seen[px]; dup {
			continue
		}
		seen[px] = struct{}{}
		out = append(out, px)
	}
	return out
}

type selfUpdateCandidate struct {
	label         string
	url           string
	useLocalProxy bool
}

func selfUpdateProxyLabel(prefix string) string {
	if u, err := url.Parse(prefix); err == nil && u.Hostname() != "" {
		return u.Hostname()
	}
	return "加速源"
}

func (p *CommandController) buildExternalDownloadCandidates(targetURL string) []selfUpdateCandidate {
	ghBase := p.effectiveGitHubWebBase()
	isGitHub := strings.HasPrefix(targetURL, ghBase+"/")
	firstLabel := "外部直连"
	if isGitHub {
		firstLabel = "GitHub 直连"
	}
	cands := []selfUpdateCandidate{{
		label:         firstLabel,
		url:           targetURL,
		useLocalProxy: true,
	}}
	if !isGitHub {
		return cands
	}
	for _, px := range p.effectiveSelfUpdateGHProxies() {
		cands = append(cands, selfUpdateCandidate{
			label:         selfUpdateProxyLabel(px),
			url:           px + targetURL,
			useLocalProxy: false,
		})
	}
	return cands
}

func parseGitHubReleaseAssetURL(rawURL, ghBase string) (ownerRepo, tag, assetName string, ok bool) {
	prefix := strings.TrimRight(strings.TrimSpace(ghBase), "/") + "/"
	if !strings.HasPrefix(rawURL, prefix) {
		return "", "", "", false
	}
	rest := strings.TrimPrefix(rawURL, prefix)
	if idx := strings.IndexAny(rest, "?#"); idx >= 0 {
		rest = rest[:idx]
	}
	parts := strings.Split(rest, "/")
	if len(parts) != 6 || parts[2] != "releases" || parts[3] != "download" {
		return "", "", "", false
	}
	owner, repo := parts[0], parts[1]
	tag, err1 := url.PathUnescape(parts[4])
	assetName, err2 := url.PathUnescape(parts[5])
	if err1 != nil || err2 != nil || owner == "" || repo == "" || !isValidSelfUpdateTag(tag) || assetName == "" {
		return "", "", "", false
	}
	return owner + "/" + repo, tag, assetName, true
}

func (p *CommandController) newSelfUpdateClient(
	proxyFn func(*http.Request) (*url.URL, error),
	headerTimeout time.Duration,
	checkRedirect func(*http.Request, []*http.Request) error,
) *http.Client {
	client := &http.Client{
		CheckRedirect: checkRedirect,
	}
	if p != nil && p.Rep != nil && p.Rep.Client != nil && p.Rep.Client.Transport != nil {
		if baseTr, ok := p.Rep.Client.Transport.(*http.Transport); ok {
			tr := baseTr.Clone()
			if headerTimeout > 0 {
				tr.ResponseHeaderTimeout = headerTimeout
			}
			if proxyFn != nil {
				tr.Proxy = proxyFn
			}
			client.Transport = tr
		} else {
			client.Transport = p.Rep.Client.Transport
		}
		return client
	}
	tr := &http.Transport{
		DialContext:           (&net.Dialer{Timeout: selfUpdateConnectTimeout, KeepAlive: 30 * time.Second}).DialContext,
		TLSHandshakeTimeout:   selfUpdateConnectTimeout,
		ResponseHeaderTimeout: headerTimeout,
		ForceAttemptHTTP2:     true,
		Proxy:                 proxyFn,
	}
	client.Transport = tr
	return client
}

// stallWatchReader 监控流式下载停滞：若连续 timeout 无任何字节到达，立即取消上下文以切换候选源。
type stallWatchReader struct {
	r       io.Reader
	timeout time.Duration
	timer   *time.Timer
}

func newStallWatchReader(r io.Reader, timeout time.Duration, cancel context.CancelFunc) *stallWatchReader {
	sw := &stallWatchReader{r: r, timeout: timeout}
	if timeout > 0 && cancel != nil {
		sw.timer = time.AfterFunc(timeout, cancel)
	}
	return sw
}

func (s *stallWatchReader) Read(b []byte) (int, error) {
	n, err := s.r.Read(b)
	if n > 0 && s.timer != nil {
		s.timer.Reset(s.timeout)
	}
	return n, err
}

func (s *stallWatchReader) Stop() {
	if s.timer != nil {
		s.timer.Stop()
	}
}

func (p *CommandController) fetchGitHubReleaseAssetMeta(
	ctx context.Context,
	ownerRepo, tag, assetName string,
	rp mcp.ResolvedProxy,
) (resolvedTag, assetURL, sha256Hex string, err error) {
	apiBase := p.effectiveGitHubAPIBase()
	var apiURL string
	if tag == "" || strings.EqualFold(tag, "latest") {
		apiURL = fmt.Sprintf("%s/repos/%s/releases/latest", apiBase, ownerRepo)
	} else {
		apiURL = fmt.Sprintf("%s/repos/%s/releases/tags/%s", apiBase, ownerRepo, url.PathEscape(tag))
	}
	reqCtx, cancel := context.WithTimeout(ctx, selfUpdateHeaderTimeout)
	defer cancel()
	req, err := http.NewRequestWithContext(reqCtx, http.MethodGet, apiURL, nil)
	if err != nil {
		return "", "", "", err
	}
	req.Header.Set("Accept", "application/vnd.github+json")
	req.Header.Set("User-Agent", "agent-status-monitor/"+buildinfo.Version)
	client := p.newSelfUpdateClient(mcp.BuildHTTPProxyFunc(rp), selfUpdateHeaderTimeout, nil)
	defer client.CloseIdleConnections()
	resp, err := client.Do(req)
	if err != nil {
		return "", "", "", err
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		return "", "", "", fmt.Errorf("github release api status %d", resp.StatusCode)
	}
	var gh struct {
		TagName string `json:"tag_name"`
		Assets  []struct {
			Name               string `json:"name"`
			Digest             string `json:"digest"`
			BrowserDownloadURL string `json:"browser_download_url"`
		} `json:"assets"`
	}
	if err := json.NewDecoder(io.LimitReader(resp.Body, 2<<20)).Decode(&gh); err != nil {
		return "", "", "", err
	}
	resolvedTag = strings.TrimSpace(gh.TagName)
	for _, a := range gh.Assets {
		if a.Name == assetName {
			assetURL = strings.TrimSpace(a.BrowserDownloadURL)
			sha256Hex = parseGitHubAssetDigestHex(a.Digest)
			break
		}
	}
	if assetURL == "" && isValidSelfUpdateTag(resolvedTag) {
		assetURL = fmt.Sprintf("%s/%s/releases/download/%s/%s",
			p.effectiveGitHubWebBase(), ownerRepo, url.PathEscape(resolvedTag), url.PathEscape(assetName))
	}
	return resolvedTag, assetURL, sha256Hex, nil
}

func (p *CommandController) streamBinaryToStaged(
	body io.Reader,
	contentLength int64,
	newPath string,
	cancelReq context.CancelFunc,
	onProgress func(pct int, written, total int64),
) (written int64, gotSHA string, err error) {
	_ = os.Remove(newPath)
	outFile, err := os.OpenFile(newPath, os.O_CREATE|os.O_WRONLY|os.O_TRUNC, 0o755)
	if err != nil {
		return 0, "", fmt.Errorf("create staged binary: %w", err)
	}
	hasher := sha256.New()
	progWriter := &downloadProgressWriter{
		total:    contentLength,
		lastSent: time.Now(),
		onReport: onProgress,
	}
	watch := newStallWatchReader(io.LimitReader(body, maxSelfUpdateBytes+1), selfUpdateStallTimeout, cancelReq)
	written, copyErr := io.Copy(io.MultiWriter(outFile, hasher, progWriter), watch)
	watch.Stop()
	syncErr := outFile.Sync()
	closeErr := outFile.Close()
	if copyErr != nil {
		_ = os.Remove(newPath)
		return 0, "", fmt.Errorf("write staged binary: %w", copyErr)
	}
	if syncErr != nil || closeErr != nil {
		_ = os.Remove(newPath)
		return 0, "", fmt.Errorf("flush staged binary: %v / %v", syncErr, closeErr)
	}
	if written == 0 || written > maxSelfUpdateBytes {
		_ = os.Remove(newPath)
		return 0, "", fmt.Errorf("invalid binary size: %d bytes", written)
	}
	return written, hex.EncodeToString(hasher.Sum(nil)), nil
}

func (p *CommandController) downloadFromExternalCandidate(
	cand selfUpdateCandidate,
	rp mcp.ResolvedProxy,
	newPath string,
	expectedSHA string,
	onProgress func(pct int, written, total int64),
) (written int64, gotSHA string, failedStage string, err error) {
	reqCtx, cancel := context.WithTimeout(context.Background(), selfUpdateTotalTimeout)
	defer cancel()

	req, err := http.NewRequestWithContext(reqCtx, http.MethodGet, cand.url, nil)
	if err != nil {
		return 0, "", apitypes.CommandStageDownloading, err
	}
	req.Header.Set("User-Agent", "agent-status-monitor/"+buildinfo.Version)

	var proxyFn func(*http.Request) (*url.URL, error)
	if cand.useLocalProxy {
		proxyFn = mcp.BuildHTTPProxyFunc(rp)
	}
	client := p.newSelfUpdateClient(proxyFn, selfUpdateHeaderTimeout, func(redirReq *http.Request, via []*http.Request) error {
		if len(via) >= 10 {
			return fmt.Errorf("stopped after 10 redirects")
		}
		scheme, _, _, ok := normalizedURLOrigin(redirReq.URL)
		if !ok {
			return fmt.Errorf("invalid redirect target")
		}
		redirReq.Header.Del("Authorization")
		if scheme != "https" {
			return fmt.Errorf("refusing redirect to non-https external url")
		}
		return nil
	})

	defer client.CloseIdleConnections()

	resp, err := client.Do(req)
	if err != nil {
		return 0, "", apitypes.CommandStageDownloading, fmt.Errorf("download update (%s): %w", cand.label, err)
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		body, _ := io.ReadAll(io.LimitReader(resp.Body, 512))
		return 0, "", apitypes.CommandStageDownloading, fmt.Errorf("download update (%s) status %d: %s", cand.label, resp.StatusCode, strings.TrimSpace(string(body)))
	}

	written, gotSHA, err = p.streamBinaryToStaged(resp.Body, resp.ContentLength, newPath, cancel, onProgress)
	if err != nil {
		return 0, "", apitypes.CommandStageDownloading, fmt.Errorf("%s: %w", cand.label, err)
	}
	if gotSHA != expectedSHA {
		_ = os.Remove(newPath)
		return 0, "", apitypes.CommandStageVerifying, fmt.Errorf("sha256 mismatch: expected %s got %s", expectedSHA, gotSHA)
	}
	return written, gotSHA, "", nil
}

func (p *CommandController) executeSelfUpdate(cmd apitypes.MachineCommand) (string, string, bool, error) {
	payload := cmd.Payload
	exePath := strings.TrimSpace(p.SelfUpdateExecPath)
	if exePath == "" {
		resolved, err := os.Executable()
		if err != nil {
			return "", apitypes.CommandStageDownloading, false, fmt.Errorf("resolve executable: %w", err)
		}
		if realPath, err := filepath.EvalSymlinks(resolved); err == nil {
			resolved = realPath
		}
		exePath = resolved
	}

	dlURL, trustedServer, err := p.resolveSelfUpdateURL(payload)
	if err != nil {
		return "", apitypes.CommandStageDownloading, false, err
	}

	payloadSHA := strings.ToLower(strings.TrimSpace(payload.SHA256))
	if payloadSHA != "" && !isValidSHA256Hex(payloadSHA) {
		return "", apitypes.CommandStageVerifying, false, fmt.Errorf("invalid sha256 checksum format")
	}
	if !trustedServer && payloadSHA == "" {
		return "", apitypes.CommandStageVerifying, false, fmt.Errorf("external download_url requires explicit sha256 checksum")
	}

	// 步骤 2：下载新版本安装包（节流上报进度并定时续期租约，避免等响应头或切源期间租约提前过期）
	hbCtx, cancelHB := context.WithCancel(context.Background())
	var lastReportUnix atomic.Int64
	var lastMsgMu sync.Mutex
	lastMsg := "正在准备下载新版本"
	reportDL := func(msg string, pct int) {
		lastReportUnix.Store(time.Now().Unix())
		lastMsgMu.Lock()
		lastMsg = msg
		lastMsgMu.Unlock()
		p.reportProgressBestEffort(cmd.ID, apitypes.CommandStageDownloading, msg, pct, 120, "")
	}
	reportDL("正在准备下载新版本", 0)
	go func() {
		ticker := time.NewTicker(30 * time.Second)
		defer ticker.Stop()
		for {
			select {
			case <-hbCtx.Done():
				return
			case <-ticker.C:
				if time.Now().Unix()-lastReportUnix.Load() >= 25 {
					lastMsgMu.Lock()
					msg := lastMsg
					lastMsgMu.Unlock()
					p.reportProgressBestEffort(cmd.ID, apitypes.CommandStageDownloading, msg, 0, 120, "")
					lastReportUnix.Store(time.Now().Unix())
				}
			}
		}
	}()
	defer cancelHB()

	baseStr, _ := p.Rep.baseURL()
	baseU, _ := url.Parse(baseStr)
	newPath := exePath + ".new"
	rp := p.resolveSelfUpdateProxy()

	var (
		externalURL string
		expectedSHA = payloadSHA
		toVer       = strings.TrimSpace(payload.TargetVersion)
		written     int64
		gotSHA      string
		downloaded  bool
	)

	if trustedServer {
		// 优先请求服务端发布入口（不自动跟随外部跳转）：
		// - GitHub 模式下服务端立即返回 302 直链，由监测端自行多源直连下载；
		// - 本地镜像 / 私有镜像模式下服务端返回 200 直接下发。
		curURL := dlURL
		probeClient := p.newSelfUpdateClient(http.ProxyFromEnvironment, selfUpdateServerProbeTimeout, func(*http.Request, []*http.Request) error {
			return http.ErrUseLastResponse
		})
		defer probeClient.CloseIdleConnections()
		var serverErr error
		serverFallbackEligible := false

		for hop := 0; hop < 5; hop++ {
			reqCtx, cancelReq := context.WithTimeout(context.Background(), selfUpdateTotalTimeout)
			req, rerr := http.NewRequestWithContext(reqCtx, http.MethodGet, curURL, nil)
			if rerr != nil {
				cancelReq()
				return "", apitypes.CommandStageDownloading, false, rerr
			}
			req.Header.Set("Authorization", "Bearer "+p.Cfg.Key)
			req.Header.Set("User-Agent", "agent-status-monitor/"+buildinfo.Version)

			resp, derr := probeClient.Do(req)
			if derr != nil {
				cancelReq()
				serverErr = fmt.Errorf("download update: %w", derr)
				serverFallbackEligible = true
				break
			}

			if resp.StatusCode == http.StatusMovedPermanently ||
				resp.StatusCode == http.StatusFound ||
				resp.StatusCode == http.StatusSeeOther ||
				resp.StatusCode == http.StatusTemporaryRedirect ||
				resp.StatusCode == http.StatusPermanentRedirect {
				loc := strings.TrimSpace(resp.Header.Get("Location"))
				hdrSHA := strings.ToLower(strings.TrimSpace(resp.Header.Get("X-Content-SHA256")))
				hdrVer := strings.TrimSpace(resp.Header.Get("X-Release-Version"))
				_ = resp.Body.Close()
				cancelReq()

				if loc == "" {
					return "", apitypes.CommandStageDownloading, false, fmt.Errorf("empty redirect location from server")
				}
				curU, _ := url.Parse(curURL)
				nextU, perr := curU.Parse(loc)
				if perr != nil {
					return "", apitypes.CommandStageDownloading, false, fmt.Errorf("invalid redirect target: %w", perr)
				}
				scheme, _, _, ok := normalizedURLOrigin(nextU)
				if !ok {
					return "", apitypes.CommandStageDownloading, false, fmt.Errorf("invalid redirect target")
				}
				if isTrustedServerReleaseURL(baseU, nextU) {
					curURL = nextU.String()
					continue
				}
				if scheme != "https" {
					return "", apitypes.CommandStageDownloading, false, fmt.Errorf("refusing redirect to non-https external url")
				}
				// 来自同源受信任服务端 302 响应的校验头可信，但必须与命令载荷中的 SHA256 一致。
				if hdrSHA != "" {
					if !isValidSHA256Hex(hdrSHA) {
						return "", apitypes.CommandStageVerifying, false, fmt.Errorf("invalid sha256 checksum format")
					}
					if payloadSHA != "" && payloadSHA != hdrSHA {
						return "", apitypes.CommandStageVerifying, false, fmt.Errorf("checksum mismatch between command payload and server header")
					}
					if expectedSHA == "" {
						expectedSHA = hdrSHA
					}
				}
				if hdrVer != "" {
					toVer = hdrVer
				}
				externalURL = nextU.String()
				break
			}

			if resp.StatusCode == http.StatusOK {
				hdrSHA := strings.ToLower(strings.TrimSpace(resp.Header.Get("X-Content-SHA256")))
				hdrVer := strings.TrimSpace(resp.Header.Get("X-Release-Version"))
				if payloadSHA != "" && hdrSHA != "" && payloadSHA != hdrSHA {
					_ = resp.Body.Close()
					cancelReq()
					return "", apitypes.CommandStageVerifying, false, fmt.Errorf("checksum mismatch between command payload and server header")
				}
				if expectedSHA == "" {
					expectedSHA = hdrSHA
				}
				if !isValidSHA256Hex(expectedSHA) {
					_ = resp.Body.Close()
					cancelReq()
					return "", apitypes.CommandStageVerifying, false, fmt.Errorf("missing valid sha256 checksum for self_update")
				}
				if hdrVer != "" {
					toVer = hdrVer
				}
				reportDL("正在从服务端下载安装包", 0)
				written, gotSHA, err = p.streamBinaryToStaged(resp.Body, resp.ContentLength, newPath, cancelReq, func(pct int, wBytes, total int64) {
					var msg string
					if total > 0 {
						msg = fmt.Sprintf("正在下载安装包（%s / %s）", formatDownloadSize(wBytes), formatDownloadSize(total))
					} else {
						msg = fmt.Sprintf("正在下载安装包（已下载 %s）", formatDownloadSize(wBytes))
					}
					reportDL(msg, pct)
				})
				_ = resp.Body.Close()
				cancelReq()
				if err != nil {
					return "", apitypes.CommandStageDownloading, false, err
				}
				downloaded = true
				break
			}

			body, _ := io.ReadAll(io.LimitReader(resp.Body, 1024))
			status := resp.StatusCode
			_ = resp.Body.Close()
			cancelReq()
			serverErr = fmt.Errorf("download update status %d: %s", status, strings.TrimSpace(string(body)))
			if status == http.StatusBadGateway || status == http.StatusServiceUnavailable || status == http.StatusGatewayTimeout {
				serverFallbackEligible = true
			}
			break
		}

		// 若旧版服务端尚未切为直链重定向并发生超时/502，且未强制锁定下载路径，则直接回退到监测端直连 GitHub Releases。
		if !downloaded && externalURL == "" {
			allowDirectFallback := serverFallbackEligible &&
				strings.TrimSpace(payload.DownloadURL) == "" &&
				(!isLoopbackURL(baseStr) || strings.TrimSpace(p.SelfUpdateGitHubBaseForTest) != "")
			if allowDirectFallback {
				repo := p.effectiveReleaseRepo()
				assetName := selfUpdateMonitorAssetName(runtime.GOOS, runtime.GOARCH)
				ver := strings.TrimSpace(payload.TargetVersion)
				if ver == "" || strings.EqualFold(ver, "latest") {
					if rTag, rURL, rSHA, metaErr := p.fetchGitHubReleaseAssetMeta(context.Background(), repo, "latest", assetName, rp); metaErr == nil && rURL != "" {
						externalURL = rURL
						if rTag != "" {
							toVer = rTag
						}
						if rSHA != "" {
							if payloadSHA != "" && payloadSHA != rSHA {
								return "", apitypes.CommandStageVerifying, false, fmt.Errorf("checksum mismatch between command payload and github release digest")
							}
							if expectedSHA == "" {
								expectedSHA = rSHA
							}
						}
					}
				} else if isValidSelfUpdateTag(ver) {
					externalURL = fmt.Sprintf("%s/%s/releases/download/%s/%s",
						p.effectiveGitHubWebBase(), repo, url.PathEscape(ver), url.PathEscape(assetName))
					toVer = ver
				}
				if externalURL != "" {
					p.log().Warn("服务端转发下载异常，切换为监测端直接下载", "错误", serverErr, "目标", externalURL)
				}
			}
			if externalURL == "" {
				if serverErr == nil {
					serverErr = fmt.Errorf("stopped after too many server redirects")
				}
				return "", apitypes.CommandStageDownloading, false, serverErr
			}
		}
	} else {
		externalURL = dlURL
	}

	if !downloaded {
		// 外部直链若缺失 SHA256，仅允许对官方 GitHub Release 资产查询 GitHub API digest 补全，绝不信任外部下载响应头。
		if expectedSHA == "" {
			if ownerRepo, tag, assetName, ok := parseGitHubReleaseAssetURL(externalURL, p.effectiveGitHubWebBase()); ok {
				if rTag, _, apiSHA, metaErr := p.fetchGitHubReleaseAssetMeta(context.Background(), ownerRepo, tag, assetName, rp); metaErr == nil && apiSHA != "" {
					expectedSHA = apiSHA
					if toVer == "" && rTag != "" {
						toVer = rTag
					}
				}
			}
		}
		if !isValidSHA256Hex(expectedSHA) {
			return "", apitypes.CommandStageVerifying, false, fmt.Errorf("missing valid sha256 checksum for self_update")
		}

		cands := p.buildExternalDownloadCandidates(externalURL)
		var lastErr error
		lastStage := apitypes.CommandStageDownloading
		for idx, cand := range cands {
			if idx == 0 {
				reportDL(fmt.Sprintf("正在直接下载安装包（%s）", cand.label), 0)
			} else {
				reportDL(fmt.Sprintf("切换下载源重试（%s）", cand.label), 0)
			}
			wBytes, shaHex, failStage, cerr := p.downloadFromExternalCandidate(cand, rp, newPath, expectedSHA, func(pct int, cur, total int64) {
				var msg string
				if total > 0 {
					msg = fmt.Sprintf("正在下载安装包（%s · %s / %s）", cand.label, formatDownloadSize(cur), formatDownloadSize(total))
				} else {
					msg = fmt.Sprintf("正在下载安装包（%s · 已下载 %s）", cand.label, formatDownloadSize(cur))
				}
				reportDL(msg, pct)
			})
			if cerr == nil {
				written = wBytes
				gotSHA = shaHex
				downloaded = true
				break
			}
			lastErr = cerr
			if failStage != "" {
				lastStage = failStage
			}
			if idx+1 < len(cands) {
				p.log().Warn("监测端直接下载候选源失败，将尝试下一个源", "来源", cand.label, "错误", cerr)
			}
		}
		if !downloaded {
			return "", lastStage, false, lastErr
		}
	}

	cancelHB()

	// 步骤 3：校验 SHA256 完整性并试跑新程序自检（失败绝不替换正在运行的旧版）
	p.reportProgressBestEffort(cmd.ID, apitypes.CommandStageVerifying, "正在校验文件完整性", 100, 90, "")
	if gotSHA != expectedSHA {
		_ = os.Remove(newPath)
		return "", apitypes.CommandStageVerifying, false, fmt.Errorf("sha256 mismatch: expected %s got %s", expectedSHA, gotSHA)
	}

	p.reportProgressBestEffort(cmd.ID, apitypes.CommandStageVerifying, "正在试跑新版本自检", 100, 90, "")
	if err := p.runSelfUpdatePrecheck(newPath); err != nil {
		_ = os.Remove(newPath)
		return "", apitypes.CommandStageVerifying, false, err
	}

	// 若本机启用了内嵌 MCP 网关，替换与重启前先优雅排空在途工具调用（默认最多 15 秒）并释放回环端口。
	if p.MCP != nil {
		activeSess := p.MCP.ActiveSessionCount()
		inFlight := p.MCP.InFlightCalls()
		drainTimeout := p.MCP.DrainTimeout()
		if activeSess > 0 || inFlight > 0 {
			msg := fmt.Sprintf("正在排空本地 MCP 网关（%d 个活跃会话，%d 个在途调用，最多等待 %d 秒）", activeSess, inFlight, int(drainTimeout.Seconds()))
			p.reportProgressBestEffort(cmd.ID, apitypes.CommandStageRestarting, msg, 100, 90, "")
		}
		if err := p.MCP.DrainForUpgrade(context.Background(), drainTimeout); err != nil {
			p.log().Warn("自更新前排空本地 MCP 网关超时，将继续替换与重启", "错误", err)
		}
	}

	// 步骤 4：写入升级事务标记，保留旧版备份并原子替换
	p.reportProgressBestEffort(cmd.ID, apitypes.CommandStageRestarting, "预检通过，正在备份旧版并替换程序", 100, 90, "")

	if toVer == "" {
		toVer = strings.TrimSpace(payload.TargetVersion)
	}
	fromSHA := currentBinarySHA256()
	restartScheduled := p.OnSelfUpdateRestart != nil || p.OnRequestRestart != nil

	if restartScheduled {
		marker := &UpgradeMarker{
			CommandID:   cmd.ID,
			MachineID:   p.Cfg.MachineID,
			FromVersion: buildinfo.Version,
			ToVersion:   toVer,
			FromSHA256:  fromSHA,
			ToSHA256:    gotSHA,
			BackupPath:  exePath + ".bak",
			StartedAt:   time.Now().UTC(),
		}
		if err := SaveUpgradeMarker(exePath, marker); err != nil {
			p.log().Warn("写入升级事务标记失败", "错误", err)
		}
	}

	if err := replaceBinaryWithRollback(exePath, newPath); err != nil {
		_ = os.Remove(newPath)
		RemoveUpgradeMarker(exePath)
		return "", apitypes.CommandStageRestarting, false, err
	}

	resRaw, err := json.Marshal(map[string]interface{}{
		"updated":           true,
		"from_version":      buildinfo.Version,
		"to_version":        toVer,
		"from_sha256":       fromSHA,
		"sha256":            gotSHA,
		"bytes":             written,
		"restart_scheduled": restartScheduled,
	})
	if err != nil {
		return "", apitypes.CommandStageRestarting, false, err
	}

	// 步骤 5：进入等待新版本上线阶段（不提前标记 succeeded，待新版本心跳上线由服务端确认）
	if restartScheduled {
		if err := p.Rep.ReportCommandProgress(
			cmd.ID,
			apitypes.CommandStageAwaitingOnline,
			"替换完成，正在重启并等待新版本上线",
			100,
			90,
			string(resRaw),
		); err != nil {
			p.log().Warn("上报等待上线阶段失败", "命令标识", cmd.ID, "错误", err)
		}
		return string(resRaw), "", true, nil
	}
	return string(resRaw), "", false, nil
}

// replaceBinaryWithRollback swaps exePath with newPath atomically, restoring backup on failure.
func replaceBinaryWithRollback(exePath, newPath string) error {
	if runtime.GOOS != "windows" {
		if err := os.Chmod(newPath, 0o755); err != nil {
			return fmt.Errorf("chmod staged binary: %w", err)
		}
	}
	bakPath := exePath + ".bak"
	_ = os.Remove(bakPath)
	hadOld := false
	if _, err := os.Stat(exePath); err == nil {
		if err := os.Rename(exePath, bakPath); err != nil {
			return fmt.Errorf("backup current binary: %w", err)
		}
		hadOld = true
	}
	if err := os.Rename(newPath, exePath); err != nil {
		if hadOld {
			// 自动回滚到原二进制，确保服务不会损坏。
			_ = os.Rename(bakPath, exePath)
		}
		return fmt.Errorf("activate new binary (rolled back): %w", err)
	}
	return nil
}

// ExchangePairingToken calls POST /api/v1/pairing/exchange using a single-use pairing token.
func ExchangePairingToken(serverURL, token, machineID, machineName string) (*apitypes.ExchangePairingTokenResponse, error) {
	base := normalizeServerURL(serverURL)
	if base == "" {
		return nil, fmt.Errorf("server_url is required")
	}
	token = strings.TrimSpace(token)
	if token == "" {
		return nil, fmt.Errorf("pairing token is required")
	}
	if strings.TrimSpace(machineName) == "" {
		if host, err := os.Hostname(); err == nil {
			machineName = host
		}
	}
	if strings.TrimSpace(machineID) == "" {
		machineID = machineName
	}
	plat := "linux"
	if runtime.GOOS == "windows" {
		plat = "windows"
	}

	reqPayload := apitypes.ExchangePairingTokenRequest{
		Token:       token,
		MachineID:   machineID,
		MachineName: machineName,
		Platform:    plat,
	}
	raw, err := json.Marshal(reqPayload)
	if err != nil {
		return nil, err
	}
	client := &http.Client{Timeout: 20 * time.Second}
	resp, err := client.Post(base+"/api/v1/pairing/exchange", "application/json", bytes.NewReader(raw))
	if err != nil {
		return nil, fmt.Errorf("pairing exchange request failed: %w", err)
	}
	defer resp.Body.Close()
	body, _ := io.ReadAll(io.LimitReader(resp.Body, 1<<20))
	if resp.StatusCode != http.StatusOK {
		return nil, fmt.Errorf("pairing exchange failed (HTTP %d): %s", resp.StatusCode, strings.TrimSpace(string(body)))
	}
	var out apitypes.ExchangePairingTokenResponse
	if err := json.Unmarshal(body, &out); err != nil {
		return nil, fmt.Errorf("decode pairing exchange response: %w", err)
	}
	if strings.TrimSpace(out.Key) == "" {
		return nil, fmt.Errorf("server returned empty key")
	}
	if strings.TrimSpace(out.ServerURL) == "" {
		out.ServerURL = base
	}
	if strings.TrimSpace(out.MachineID) == "" {
		out.MachineID = machineID
	}
	if strings.TrimSpace(out.MachineName) == "" {
		out.MachineName = machineName
	}
	return &out, nil
}

// PairAndWriteConfig exchanges a pairing token and atomically writes monitor.json (UTF-8 without BOM, 0600).
func PairAndWriteConfig(cfgPath, serverURL, token, machineID, machineName string) (*apitypes.ExchangePairingTokenResponse, error) {
	exchanged, err := ExchangePairingToken(serverURL, token, machineID, machineName)
	if err != nil {
		return nil, err
	}
	plat := "linux"
	if runtime.GOOS == "windows" {
		plat = "windows"
	}
	// 优先保留已有 monitor.json 中的自定义字段（如 usage_dirs / usage_disabled_agents）。
	doc := map[string]interface{}{}
	if old, err := os.ReadFile(cfgPath); err == nil {
		old = bytes.TrimPrefix(old, []byte{0xEF, 0xBB, 0xBF})
		_ = json.Unmarshal(old, &doc)
	}
	doc["server_url"] = normalizeServerURL(serverURL)
	doc["key"] = exchanged.Key
	if strings.TrimSpace(machineID) != "" || doc["machine_id"] == nil || doc["machine_id"] == "" {
		doc["machine_id"] = exchanged.MachineID
	}
	if strings.TrimSpace(machineName) != "" || doc["machine_name"] == nil || doc["machine_name"] == "" {
		doc["machine_name"] = exchanged.MachineName
	}
	if doc["platform"] == nil || doc["platform"] == "" {
		doc["platform"] = plat
	}
	out, err := json.MarshalIndent(doc, "", "  ")
	if err != nil {
		return nil, err
	}
	out = append(out, '\n')
	if err := os.MkdirAll(filepath.Dir(cfgPath), 0o755); err != nil {
		return nil, err
	}
	tmp := cfgPath + ".tmp"
	if err := os.WriteFile(tmp, out, 0o600); err != nil {
		return nil, err
	}
	if err := os.Rename(tmp, cfgPath); err != nil {
		_ = os.Remove(tmp)
		return nil, err
	}
	return exchanged, nil
}
