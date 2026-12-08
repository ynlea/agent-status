package mcp

import (
	"bufio"
	"context"
	"crypto/sha256"
	"encoding/hex"
	"fmt"
	"net"
	"net/http"
	"net/url"
	"os"
	"runtime"
	"strings"
	"time"

	"github.com/ynlea/agent-status/pkg/apitypes"
)

const (
	// DefaultMCPProxyTestURL 是代理连通性测试的默认外部探针目标。
	DefaultMCPProxyTestURL = "https://mcp.context7.com"
	defaultLoopbackNoProxy = "localhost,127.0.0.1,::1"
)

type detectedSystemProxyRaw struct {
	Detected bool
	Source   string
	HTTPURL  string
	HTTPSURL string
	SOCKSURL string
	NoProxy  string
}

func (d detectedSystemProxyRaw) primaryURL() string {
	for _, u := range []string{d.HTTPSURL, d.HTTPURL, d.SOCKSURL} {
		if strings.TrimSpace(u) != "" {
			return strings.TrimSpace(u)
		}
	}
	return ""
}

// ResolvedProxy 描述网关在当前设备上解析生效后的代理运行策略。
type ResolvedProxy struct {
	Mode       string
	Source     string
	HTTPProxy  string
	HTTPSProxy string
	AllProxy   string
	NoProxy    string
	PrimaryURL string
}

// HasProxy 返回当前策略是否存在实际生效的代理地址。
func (r ResolvedProxy) HasProxy() bool {
	return strings.TrimSpace(r.PrimaryURL) != "" ||
		strings.TrimSpace(r.HTTPSProxy) != "" ||
		strings.TrimSpace(r.HTTPProxy) != "" ||
		strings.TrimSpace(r.AllProxy) != ""
}

// RedactedPrimaryURL 返回脱敏凭据后的主要代理地址（适合界面与日志展示）。
func (r ResolvedProxy) RedactedPrimaryURL() string {
	return RedactProxyURL(r.PrimaryURL)
}

// Fingerprint 计算代理策略摘要，用于驱动运行态配置漂移重启。
func (r ResolvedProxy) Fingerprint() string {
	raw := strings.Join([]string{
		r.Mode,
		r.HTTPProxy,
		r.HTTPSProxy,
		r.AllProxy,
		r.NoProxy,
	}, "|")
	sum := sha256.Sum256([]byte(raw))
	return hex.EncodeToString(sum[:8])
}

// RedactProxyURL 遮蔽代理地址中的用户名密码信息，防止凭据泄露至界面或日志。
func RedactProxyURL(raw string) string {
	s := strings.TrimSpace(raw)
	if s == "" {
		return ""
	}
	u, err := url.Parse(s)
	if err != nil || u.User == nil {
		return s
	}
	userPart := "***"
	if _, hasPwd := u.User.Password(); hasPwd && u.User.Username() != "" {
		userPart = u.User.Username() + ":***"
	}
	rest := u.Host + u.RequestURI()
	if u.Fragment != "" {
		rest += "#" + u.Fragment
	}
	return u.Scheme + "://" + userPart + "@" + rest
}

// normalizeProxyAddress 为缺省协议头的 host:port 补齐默认协议前缀。
func normalizeProxyAddress(raw, defaultScheme string) string {
	s := strings.TrimSpace(raw)
	if s == "" {
		return ""
	}
	if !strings.Contains(s, "://") {
		if defaultScheme == "" {
			defaultScheme = "http"
		}
		s = defaultScheme + "://" + s
	}
	parsed, err := url.Parse(s)
	if err != nil || parsed.Host == "" {
		return ""
	}
	switch strings.ToLower(parsed.Scheme) {
	case "http", "https", "socks5", "socks5h":
		return parsed.String()
	case "socks", "socks4", "socks4a":
		parsed.Scheme = "socks5"
		return parsed.String()
	default:
		return ""
	}
}

// mergeNoProxyLists 合并多个逗号/分号分隔的直连白名单，自动包含本机回环地址。
func mergeNoProxyLists(lists ...string) string {
	seen := make(map[string]struct{})
	var out []string
	add := func(item string) {
		v := strings.TrimSpace(item)
		if v == "" || strings.EqualFold(v, "<local>") {
			return
		}
		key := strings.ToLower(v)
		if _, dup := seen[key]; dup {
			return
		}
		seen[key] = struct{}{}
		out = append(out, v)
	}
	for _, base := range strings.Split(defaultLoopbackNoProxy, ",") {
		add(base)
	}
	for _, raw := range lists {
		for _, part := range strings.FieldsFunc(raw, func(r rune) bool {
			return r == ',' || r == ';' || r == ' ' || r == '\n' || r == '\t'
		}) {
			add(part)
		}
	}
	return strings.Join(out, ",")
}

func firstNonEmptyEnv(keys ...string) string {
	for _, k := range keys {
		if v := strings.TrimSpace(os.Getenv(k)); v != "" {
			return v
		}
	}
	return ""
}

func detectEnvProxyRaw() detectedSystemProxyRaw {
	httpRaw := firstNonEmptyEnv("HTTP_PROXY", "http_proxy")
	httpsRaw := firstNonEmptyEnv("HTTPS_PROXY", "https_proxy")
	allRaw := firstNonEmptyEnv("ALL_PROXY", "all_proxy")
	noProxy := firstNonEmptyEnv("NO_PROXY", "no_proxy")

	httpURL := normalizeProxyAddress(httpRaw, "http")
	httpsURL := normalizeProxyAddress(httpsRaw, "http")
	socksURL := ""
	if allURL := normalizeProxyAddress(allRaw, "http"); allURL != "" {
		if strings.HasPrefix(strings.ToLower(allURL), "socks") {
			socksURL = allURL
		} else {
			if httpURL == "" {
				httpURL = allURL
			}
			if httpsURL == "" {
				httpsURL = allURL
			}
		}
	}
	if httpURL == "" && httpsURL == "" && socksURL == "" {
		return detectedSystemProxyRaw{Source: "none", NoProxy: noProxy}
	}
	return detectedSystemProxyRaw{
		Detected: true,
		Source:   "env",
		HTTPURL:  httpURL,
		HTTPSURL: httpsURL,
		SOCKSURL: socksURL,
		NoProxy:  noProxy,
	}
}

func detectSystemProxyRaw() detectedSystemProxyRaw {
	envRaw := detectEnvProxyRaw()
	if envRaw.Detected {
		return envRaw
	}
	osRaw := detectOSSystemProxy()
	if osRaw.Detected {
		if envRaw.NoProxy != "" {
			osRaw.NoProxy = mergeNoProxyLists(osRaw.NoProxy, envRaw.NoProxy)
		}
		return osRaw
	}
	return detectedSystemProxyRaw{
		Detected: false,
		Source:   "none",
		NoProxy:  envRaw.NoProxy,
	}
}

// DetectSystemProxy 探测当前设备的系统代理与环境变量代理，返回脱敏后的展示结构。
func DetectSystemProxy() apitypes.MCPDetectedProxyInfo {
	raw := detectSystemProxyRaw()
	return apitypes.MCPDetectedProxyInfo{
		Detected: raw.Detected,
		Source:   raw.Source,
		URL:      RedactProxyURL(raw.primaryURL()),
		HTTPURL:  RedactProxyURL(raw.HTTPURL),
		HTTPSURL: RedactProxyURL(raw.HTTPSURL),
		SOCKSURL: RedactProxyURL(raw.SOCKSURL),
		NoProxy:  strings.TrimSpace(raw.NoProxy),
	}
}

// ResolveEffectiveProxy 解析单机网关实际生效的代理策略（支持 system / custom / direct）。
func ResolveEffectiveProxy(cfg *apitypes.MCPProxyConfig) ResolvedProxy {
	mode := apitypes.MCPProxyModeSystem
	customURL := ""
	customNoProxy := ""
	if cfg != nil {
		mode = apitypes.NormalizeMCPProxyMode(cfg.Mode)
		customURL = strings.TrimSpace(cfg.URL)
		customNoProxy = strings.TrimSpace(cfg.NoProxy)
	}

	switch mode {
	case apitypes.MCPProxyModeDirect:
		return ResolvedProxy{
			Mode:    apitypes.MCPProxyModeDirect,
			Source:  "direct",
			NoProxy: defaultLoopbackNoProxy,
		}
	case apitypes.MCPProxyModeCustom:
		norm := normalizeProxyAddress(customURL, "http")
		if norm == "" {
			return ResolvedProxy{
				Mode:    apitypes.MCPProxyModeCustom,
				Source:  "custom",
				NoProxy: mergeNoProxyLists(customNoProxy),
			}
		}
		rp := ResolvedProxy{
			Mode:       apitypes.MCPProxyModeCustom,
			Source:     "custom",
			NoProxy:    mergeNoProxyLists(customNoProxy),
			PrimaryURL: norm,
		}
		if strings.HasPrefix(strings.ToLower(norm), "socks") {
			rp.AllProxy = norm
			rp.HTTPProxy = norm
			rp.HTTPSProxy = norm
		} else {
			rp.HTTPProxy = norm
			rp.HTTPSProxy = norm
			rp.AllProxy = norm
		}
		return rp
	default:
		sys := detectSystemProxyRaw()
		if !sys.Detected {
			return ResolvedProxy{
				Mode:    apitypes.MCPProxyModeSystem,
				Source:  "none",
				NoProxy: mergeNoProxyLists(sys.NoProxy, customNoProxy),
			}
		}
		httpURL := sys.HTTPURL
		httpsURL := sys.HTTPSURL
		allURL := sys.SOCKSURL
		if httpsURL == "" {
			httpsURL = httpURL
		}
		if httpURL == "" {
			httpURL = httpsURL
		}
		primary := sys.primaryURL()
		if httpURL == "" && httpsURL == "" && allURL != "" {
			httpURL = allURL
			httpsURL = allURL
		}
		if allURL == "" {
			allURL = primary
		}
		return ResolvedProxy{
			Mode:       apitypes.MCPProxyModeSystem,
			Source:     sys.Source,
			HTTPProxy:  httpURL,
			HTTPSProxy: httpsURL,
			AllProxy:   allURL,
			NoProxy:    mergeNoProxyLists(sys.NoProxy, customNoProxy),
			PrimaryURL: primary,
		}
	}
}

// BuildHTTPProxyFunc 生成供 Go http.Transport 使用的代理决策函数。
func BuildHTTPProxyFunc(rp ResolvedProxy) func(*http.Request) (*url.URL, error) {
	return func(req *http.Request) (*url.URL, error) {
		if req == nil || req.URL == nil {
			return nil, nil
		}
		if rp.Mode == apitypes.MCPProxyModeDirect || !rp.HasProxy() {
			return nil, nil
		}
		if shouldBypassProxy(req.URL, rp.NoProxy) {
			return nil, nil
		}
		var chosen string
		switch strings.ToLower(req.URL.Scheme) {
		case "https":
			chosen = rp.HTTPSProxy
			if chosen == "" {
				chosen = rp.HTTPProxy
			}
		case "http":
			chosen = rp.HTTPProxy
			if chosen == "" {
				chosen = rp.HTTPSProxy
			}
		default:
			chosen = rp.AllProxy
		}
		if chosen == "" {
			chosen = rp.AllProxy
		}
		if chosen == "" {
			chosen = rp.PrimaryURL
		}
		if chosen == "" {
			return nil, nil
		}
		return url.Parse(chosen)
	}
}

func shouldBypassProxy(target *url.URL, noProxy string) bool {
	host := strings.ToLower(strings.TrimSpace(target.Hostname()))
	if host == "" {
		return true
	}
	if host == "localhost" {
		return true
	}
	if ip := net.ParseIP(host); ip != nil && ip.IsLoopback() {
		return true
	}
	port := target.Port()
	if port == "" {
		if strings.EqualFold(target.Scheme, "https") {
			port = "443"
		} else if strings.EqualFold(target.Scheme, "http") {
			port = "80"
		}
	}
	targetIP := net.ParseIP(host)
	for _, raw := range strings.Split(noProxy, ",") {
		rule := strings.ToLower(strings.TrimSpace(raw))
		if rule == "" {
			continue
		}
		if rule == "*" {
			return true
		}
		if strings.Contains(rule, "/") && targetIP != nil {
			if _, cidr, err := net.ParseCIDR(rule); err == nil && cidr.Contains(targetIP) {
				return true
			}
			continue
		}
		ruleHost := rule
		rulePort := ""
		if h, p, err := net.SplitHostPort(rule); err == nil {
			ruleHost = h
			rulePort = p
		}
		if rulePort != "" && rulePort != port {
			continue
		}
		ruleHost = strings.TrimPrefix(ruleHost, "*")
		if strings.HasPrefix(ruleHost, ".") {
			if strings.HasSuffix(host, ruleHost) || host == strings.TrimPrefix(ruleHost, ".") {
				return true
			}
		} else if host == ruleHost || strings.HasSuffix(host, "."+ruleHost) {
			return true
		}
	}
	return false
}

var proxyEnvVarNames = []string{
	"HTTP_PROXY",
	"HTTPS_PROXY",
	"ALL_PROXY",
	"NO_PROXY",
	"http_proxy",
	"https_proxy",
	"all_proxy",
	"no_proxy",
	"NODE_USE_ENV_PROXY",
}

// MergeProcessEnvWithProxy 将系统环境变量、网关代理策略与单服务环境变量按优先级合并。
// 优先级：单服务 env > 网关代理策略 > 继承的进程环境变量。
func MergeProcessEnvWithProxy(rp ResolvedProxy, maps ...map[string]string) []string {
	caseInsensitive := runtime.GOOS == "windows"
	// 使用规范键去重，同时保留原始大小写键名。
	type kv struct {
		key string
		val string
	}
	normKey := func(k string) string {
		if caseInsensitive {
			return strings.ToUpper(k)
		}
		return k
	}
	entries := make(map[string]kv)
	set := func(k, v string) {
		entries[normKey(k)] = kv{key: k, val: v}
	}
	del := func(k string) {
		delete(entries, normKey(k))
	}

	for _, entry := range os.Environ() {
		if k, v, found := strings.Cut(entry, "="); found {
			set(k, v)
		}
	}

	switch rp.Mode {
	case apitypes.MCPProxyModeDirect:
		for _, name := range proxyEnvVarNames {
			del(name)
		}
	case apitypes.MCPProxyModeCustom, apitypes.MCPProxyModeSystem:
		if rp.HasProxy() {
			if rp.HTTPProxy != "" {
				set("HTTP_PROXY", rp.HTTPProxy)
				set("http_proxy", rp.HTTPProxy)
			}
			if rp.HTTPSProxy != "" {
				set("HTTPS_PROXY", rp.HTTPSProxy)
				set("https_proxy", rp.HTTPSProxy)
			}
			if rp.AllProxy != "" {
				set("ALL_PROXY", rp.AllProxy)
				set("all_proxy", rp.AllProxy)
			}
			if rp.NoProxy != "" {
				set("NO_PROXY", rp.NoProxy)
				set("no_proxy", rp.NoProxy)
			}
			// 让 Node.js 内置 fetch (undici) 自动读取 HTTP_PROXY / HTTPS_PROXY，解决 context7 等外网拉取失败。
			set("NODE_USE_ENV_PROXY", "1")
		}
	}

	for _, m := range maps {
		for k, v := range m {
			set(k, v)
		}
	}

	out := make([]string, 0, len(entries))
	for _, pair := range entries {
		out = append(out, pair.key+"="+pair.val)
	}
	return out
}

// TestProxyConnectivity 从本机实际测试指定代理策略是否能连通外网目标地址。
func TestProxyConnectivity(ctx context.Context, cfg *apitypes.MCPProxyConfig, rawTargetURL string) apitypes.MCPProxyTestResult {
	target := strings.TrimSpace(rawTargetURL)
	if target == "" {
		target = DefaultMCPProxyTestURL
	}
	if !strings.Contains(target, "://") {
		target = "https://" + target
	}
	sysInfo := DetectSystemProxy()
	rp := ResolveEffectiveProxy(cfg)

	res := apitypes.MCPProxyTestResult{
		Mode:           rp.Mode,
		TargetURL:      target,
		EffectiveProxy: rp.RedactedPrimaryURL(),
		ProxySource:    rp.Source,
		SystemProxy:    sysInfo,
	}

	parsedTarget, err := url.Parse(target)
	if err != nil || parsedTarget.Host == "" ||
		(strings.ToLower(parsedTarget.Scheme) != "http" && strings.ToLower(parsedTarget.Scheme) != "https") {
		res.Error = fmt.Sprintf("测试目标地址无效：%s", target)
		return res
	}
	if rp.Mode == apitypes.MCPProxyModeCustom && !rp.HasProxy() {
		res.Error = "自定义代理地址无效，请填写 http://、https:// 或 socks5:// 开头的地址"
		return res
	}

	testCtx, cancel := context.WithTimeout(ctx, 10*time.Second)
	defer cancel()

	tr := &http.Transport{
		Proxy:               BuildHTTPProxyFunc(rp),
		TLSHandshakeTimeout: 8 * time.Second,
		DisableKeepAlives:   true,
	}
	defer tr.CloseIdleConnections()

	client := &http.Client{
		Transport: tr,
		Timeout:   10 * time.Second,
		CheckRedirect: func(*http.Request, []*http.Request) error {
			return http.ErrUseLastResponse
		},
	}

	req, err := http.NewRequestWithContext(testCtx, http.MethodHead, target, nil)
	if err != nil {
		res.Error = err.Error()
		return res
	}
	req.Header.Set("User-Agent", "qingya-mcp-gateway/proxy-test")

	start := time.Now()
	resp, err := client.Do(req)
	res.LatencyMs = time.Since(start).Milliseconds()
	if err != nil {
		res.Error = sanitizeProxyError(err.Error(), rp)
		return res
	}
	defer resp.Body.Close()

	res.StatusCode = resp.StatusCode
	if resp.StatusCode == http.StatusProxyAuthRequired {
		res.Error = "代理需要鉴权（HTTP 407）"
		return res
	}
	if resp.StatusCode >= 502 && resp.StatusCode <= 504 {
		res.Error = fmt.Sprintf("代理上游转发失败（HTTP %d）", resp.StatusCode)
		return res
	}
	res.OK = true
	return res
}

func sanitizeProxyError(msg string, rp ResolvedProxy) string {
	out := msg
	for _, raw := range []string{rp.PrimaryURL, rp.HTTPProxy, rp.HTTPSProxy, rp.AllProxy} {
		if raw == "" {
			continue
		}
		redacted := RedactProxyURL(raw)
		if redacted != raw {
			out = strings.ReplaceAll(out, raw, redacted)
		}
	}
	return out
}

// ---- 跨平台系统代理输出解析器（放在通用文件便于跨平台单测覆盖） ----

// parseWindowsProxyServer 解析 Windows 注册表 ProxyServer（单地址或 http=...;https=...;socks=...）。
func parseWindowsProxyServer(proxyServer, proxyOverride string) detectedSystemProxyRaw {
	s := strings.TrimSpace(proxyServer)
	if s == "" {
		return detectedSystemProxyRaw{Source: "none"}
	}
	res := detectedSystemProxyRaw{
		Source:  "windows_registry",
		NoProxy: mergeNoProxyLists(proxyOverride),
	}
	if !strings.Contains(s, "=") {
		u := normalizeProxyAddress(s, "http")
		if u != "" {
			res.Detected = true
			res.HTTPURL = u
			res.HTTPSURL = u
		}
		return res
	}
	for _, part := range strings.Split(s, ";") {
		k, v, ok := strings.Cut(strings.TrimSpace(part), "=")
		if !ok {
			continue
		}
		switch strings.ToLower(strings.TrimSpace(k)) {
		case "http":
			res.HTTPURL = normalizeProxyAddress(v, "http")
		case "https":
			res.HTTPSURL = normalizeProxyAddress(v, "http")
		case "socks", "socks5":
			res.SOCKSURL = normalizeProxyAddress(v, "socks5")
		}
	}
	res.Detected = res.primaryURL() != ""
	if !res.Detected {
		res.Source = "none"
	}
	return res
}

// parseScutilProxyOutput 解析 macOS `scutil --proxy` 输出。
func parseScutilProxyOutput(output string) detectedSystemProxyRaw {
	kv := make(map[string]string)
	var exceptions []string
	inExceptions := false

	scanner := bufio.NewScanner(strings.NewReader(output))
	for scanner.Scan() {
		line := strings.TrimSpace(scanner.Text())
		if strings.HasPrefix(line, "ExceptionsList") {
			inExceptions = true
			continue
		}
		if inExceptions {
			if line == "}" {
				inExceptions = false
				continue
			}
			if _, val, ok := strings.Cut(line, ":"); ok {
				if v := strings.TrimSpace(val); v != "" {
					exceptions = append(exceptions, v)
				}
			}
			continue
		}
		k, v, ok := strings.Cut(line, ":")
		if !ok {
			continue
		}
		kv[strings.TrimSpace(k)] = strings.TrimSpace(v)
	}

	res := detectedSystemProxyRaw{
		Source:  "macos_scutil",
		NoProxy: mergeNoProxyLists(strings.Join(exceptions, ",")),
	}
	if kv["HTTPEnable"] == "1" && kv["HTTPProxy"] != "" {
		addr := kv["HTTPProxy"]
		if p := kv["HTTPPort"]; p != "" && p != "0" {
			addr = net.JoinHostPort(addr, p)
		}
		res.HTTPURL = normalizeProxyAddress(addr, "http")
	}
	if kv["HTTPSEnable"] == "1" && kv["HTTPSProxy"] != "" {
		addr := kv["HTTPSProxy"]
		if p := kv["HTTPSPort"]; p != "" && p != "0" {
			addr = net.JoinHostPort(addr, p)
		}
		res.HTTPSURL = normalizeProxyAddress(addr, "http")
	}
	if kv["SOCKSEnable"] == "1" && kv["SOCKSProxy"] != "" {
		addr := kv["SOCKSProxy"]
		if p := kv["SOCKSPort"]; p != "" && p != "0" {
			addr = net.JoinHostPort(addr, p)
		}
		res.SOCKSURL = normalizeProxyAddress(addr, "socks5")
	}
	res.Detected = res.primaryURL() != ""
	if !res.Detected {
		res.Source = "none"
	}
	return res
}

// parseKDEKioslaverc 解析 KDE `~/.config/kioslaverc` 中的手动代理配置。
func parseKDEKioslaverc(content string) detectedSystemProxyRaw {
	inProxySection := false
	proxyType := ""
	var httpRaw, httpsRaw, socksRaw, noProxy string

	scanner := bufio.NewScanner(strings.NewReader(content))
	for scanner.Scan() {
		line := strings.TrimSpace(scanner.Text())
		if line == "" || strings.HasPrefix(line, "#") {
			continue
		}
		if strings.HasPrefix(line, "[") && strings.HasSuffix(line, "]") {
			inProxySection = strings.EqualFold(line, "[Proxy Settings]")
			continue
		}
		if !inProxySection {
			continue
		}
		k, v, ok := strings.Cut(line, "=")
		if !ok {
			continue
		}
		k = strings.TrimSpace(k)
		v = strings.TrimSpace(v)
		switch k {
		case "ProxyType":
			proxyType = v
		case "httpProxy":
			httpRaw = strings.ReplaceAll(v, " ", ":")
		case "httpsProxy":
			httpsRaw = strings.ReplaceAll(v, " ", ":")
		case "socksProxy":
			socksRaw = strings.ReplaceAll(v, " ", ":")
		case "NoProxyFor":
			noProxy = v
		}
	}
	if proxyType != "1" {
		return detectedSystemProxyRaw{Source: "none"}
	}
	res := detectedSystemProxyRaw{
		Source:   "kde_kioslaverc",
		HTTPURL:  normalizeProxyAddress(httpRaw, "http"),
		HTTPSURL: normalizeProxyAddress(httpsRaw, "http"),
		SOCKSURL: normalizeProxyAddress(socksRaw, "socks5"),
		NoProxy:  mergeNoProxyLists(noProxy),
	}
	res.Detected = res.primaryURL() != ""
	if !res.Detected {
		res.Source = "none"
	}
	return res
}
