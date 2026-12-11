package monitor

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"math"
	"net/http"
	"net/url"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"runtime"
	"strconv"
	"strings"
	"time"

	"github.com/ynlea/agent-status/pkg/apitypes"
)

const (
	maxQuotaCmdOutputBytes  = 1 << 20 // 1 MiB
	maxQuotaHTTPBodyBytes   = 1 << 20 // 1 MiB
	defaultQuotaHTTPTimeout = 12 * time.Second
)

// QuotaFetchEnv 封装一次采集所需的只读环境上下文，方便单元测试替换主目录、环境变量和 HTTP 客户端。
type QuotaFetchEnv struct {
	HomeDir    string
	PushDir    string
	Cfg        *Config
	HTTPClient *http.Client
	Now        time.Time
	Force      bool
	Getenv     func(string) string
	LookPath   func(string) (string, error)
}

func (e QuotaFetchEnv) now() time.Time {
	if !e.Now.IsZero() {
		return e.Now.UTC()
	}
	return time.Now().UTC()
}

func (e QuotaFetchEnv) home() string {
	if strings.TrimSpace(e.HomeDir) != "" {
		return e.HomeDir
	}
	h, _ := os.UserHomeDir()
	return h
}

func (e QuotaFetchEnv) pushDir() string {
	if strings.TrimSpace(e.PushDir) != "" {
		return e.PushDir
	}
	if e.Cfg != nil {
		return e.Cfg.EffectiveQuotaPushDir()
	}
	return filepath.Join(e.home(), ".agent-status", "quota-push")
}

func (e QuotaFetchEnv) getenv(k string) string {
	if e.Getenv != nil {
		return e.Getenv(k)
	}
	return os.Getenv(k)
}

func (e QuotaFetchEnv) lookPath(file string) (string, error) {
	if e.LookPath != nil {
		return e.LookPath(file)
	}
	return exec.LookPath(file)
}

func (e QuotaFetchEnv) httpClient() *http.Client {
	if e.HTTPClient != nil {
		return e.HTTPClient
	}
	baseTr, ok := http.DefaultTransport.(*http.Transport)
	var tr *http.Transport
	if ok {
		tr = baseTr.Clone()
	} else {
		tr = &http.Transport{}
	}
	tr.Proxy = func(req *http.Request) (*url.URL, error) {
		u, err := http.ProxyFromEnvironment(req)
		if err == nil && u != nil {
			// Go stdlib httpproxy 不认识 socks5h://，会把它拼成 http://socks5h/...；做显式修正。
			if strings.EqualFold(u.Scheme, "socks5h") {
				cp := *u
				cp.Scheme = "socks5"
				return &cp, nil
			}
			if strings.EqualFold(u.Hostname(), "socks5h") {
				for _, envK := range []string{"HTTPS_PROXY", "https_proxy", "ALL_PROXY", "all_proxy", "HTTP_PROXY", "http_proxy"} {
					if raw := strings.TrimSpace(e.getenv(envK)); strings.HasPrefix(strings.ToLower(raw), "socks5h://") {
						fixed := "socks5://" + raw[len("socks5h://"):]
						if parsed, perr := url.Parse(fixed); perr == nil {
							return parsed, nil
						}
					}
				}
			}
			return u, nil
		}
		return u, err
	}
	return &http.Client{
		Timeout:   defaultQuotaHTTPTimeout,
		Transport: tr,
		CheckRedirect: func(req *http.Request, via []*http.Request) error {
			// 禁止跨域名重定向携带凭证。
			if len(via) >= 5 {
				return errors.New("too many redirects")
			}
			if len(via) > 0 && !strings.EqualFold(via[0].URL.Host, req.URL.Host) {
				req.Header.Del("Authorization")
			}
			return nil
		},
	}
}

// QuotaFetchResult 是单个代理一次额度采集的统一返回。
type QuotaFetchResult struct {
	Snapshot   apitypes.AgentQuotaSnapshot
	Diagnostic apitypes.QuotaDiagnostic
	// Reportable 为 true 表示本机已登录或存在有效额度状态，应进入主列表上报。
	Reportable bool
	// RetryAfter 提示服务端返回 429 限流时的退避时间。
	RetryAfter time.Duration
}

// QuotaProvider 定义单个代理的订阅额度采集契约。
type QuotaProvider interface {
	Agent() string
	Fetch(ctx context.Context, env QuotaFetchEnv) QuotaFetchResult
}

// SupportedQuotaAgents 按优先级返回一二期全部已接入订阅额度的代理标识。
func SupportedQuotaAgents() []string {
	return []string{
		// 一期主力
		"antigravity",
		"codex",
		"claude",
		// 二期：自带查询命令
		"amp",
		"kiro",
		"grok",
		// 二期：复用本地令牌/密钥
		"copilot",
		"cline",
		"kilo",
		"opencode",
		"kimi",
		"droid",
		"hermes",
		"zcode",
		"gemini",
	}
}

func defaultQuotaProviders() []QuotaProvider {
	return []QuotaProvider{
		// 一期主力
		&AntigravityQuotaProvider{},
		&CodexQuotaProvider{},
		&ClaudeQuotaProvider{},
		// 二期：原生 CLI
		&AmpQuotaProvider{},
		&KiroQuotaProvider{},
		&GrokQuotaProvider{},
		// 二期：本地令牌直连
		&CopilotQuotaProvider{},
		&ClineQuotaProvider{},
		&KiloQuotaProvider{},
		&OpenCodeQuotaProvider{},
		&KimiQuotaProvider{},
		&DroidQuotaProvider{},
		&HermesQuotaProvider{},
		&ZCodeQuotaProvider{},
		&GeminiQuotaProvider{},
	}
}

func clampPct(v float64) float64 {
	if math.IsNaN(v) || math.IsInf(v, 0) {
		return 0
	}
	if v < 0 {
		return 0
	}
	if v > 100 {
		return 100
	}
	return math.Round(v*10) / 10
}

func floatPtrVal(v float64) *float64 {
	x := v
	return &x
}

func makeBucketFromRemaining(id, group, label, window string, windowMins int, remPct float64, resetsAt *time.Time, resetText string) apitypes.QuotaBucket {
	rem := clampPct(remPct)
	used := clampPct(100 - rem)
	return apitypes.QuotaBucket{
		ID:            id,
		Group:         group,
		Label:         label,
		Window:        window,
		WindowMinutes: windowMins,
		RemainingPct:  &rem,
		UsedPct:       &used,
		ResetsAt:      resetsAt,
		ResetText:     strings.TrimSpace(resetText),
	}
}

func makeBucketFromUsed(id, group, label, window string, windowMins int, usedPct float64, resetsAt *time.Time, resetText string) apitypes.QuotaBucket {
	used := clampPct(usedPct)
	rem := clampPct(100 - used)
	return apitypes.QuotaBucket{
		ID:            id,
		Group:         group,
		Label:         label,
		Window:        window,
		WindowMinutes: windowMins,
		RemainingPct:  &rem,
		UsedPct:       &used,
		ResetsAt:      resetsAt,
		ResetText:     strings.TrimSpace(resetText),
	}
}

// redactEmail 对邮箱做局部脱敏，避免完整个人邮箱明文暴露在前端或日志中。
func redactEmail(raw string) string {
	s := strings.TrimSpace(raw)
	if s == "" {
		return ""
	}
	at := strings.IndexByte(s, '@')
	if at <= 0 {
		if len(s) <= 3 {
			return s
		}
		return s[:2] + "***"
	}
	local := s[:at]
	domain := s[at+1:]
	if len(local) <= 2 {
		return local[:1] + "***@" + domain
	}
	return local[:2] + "***@" + domain
}

// hashQuotaIdentity 生成不可逆、跨设备稳定的账号摘要键（仅取前 16 位十六进制，不泄露原始邮箱/密钥）。
func hashQuotaIdentity(scope, raw string) string {
	sum := sha256.Sum256([]byte("agent-status:quota-id:" + scope + ":" + raw))
	return hex.EncodeToString(sum[:8])
}

// resolveQuotaAccount 按「邮箱 > 唯一用户名 > 账号 ID > 密钥指纹」优先级生成稳定的跨机合并键与展示标签。
// - AccountKey 保证同账号跨设备一致且不暴露明文敏感信息；
// - AccountLabel 仅在存在可读邮箱/用户名时填充（邮箱自动脱敏），避免把哈希或随机 ID 直接暴露到卡片副标题。
func resolveQuotaAccount(agent, email, username, userID, secret string) (accountKey, accountLabel string) {
	return resolveQuotaAccountWithLabel(agent, email, username, userID, "", secret)
}

// resolveQuotaAccountWithLabel 支持在以 userID/密钥指纹作为合并键时，保留可选的展示昵称而不参与合并键计算。
func resolveQuotaAccountWithLabel(agent, email, username, userID, displayLabel, secret string) (accountKey, accountLabel string) {
	if e := strings.TrimSpace(email); e != "" {
		return "email:" + hashQuotaIdentity("email", strings.ToLower(e)), redactEmail(e)
	}
	if u := strings.TrimSpace(username); u != "" {
		if strings.Contains(u, "@") {
			return "email:" + hashQuotaIdentity("email", strings.ToLower(u)), redactEmail(u)
		}
		return "user:" + strings.ToLower(u), u
	}
	label := strings.TrimSpace(displayLabel)
	if strings.Contains(label, "@") {
		label = redactEmail(label)
	}
	if id := strings.TrimSpace(userID); id != "" {
		return "id:" + hashQuotaIdentity("id:"+strings.ToLower(strings.TrimSpace(agent)), strings.ToLower(id)), label
	}
	if sec := strings.TrimSpace(secret); sec != "" {
		return "key:" + hashQuotaIdentity("key:"+strings.ToLower(strings.TrimSpace(agent)), sec), label
	}
	return "default", ""
}

// idStringField 兼容 JSON 中字符串或数字类型的用户 ID 字段读取。
func idStringField(m map[string]interface{}, keys ...string) string {
	if m == nil {
		return ""
	}
	for _, k := range keys {
		v, ok := m[k]
		if !ok || v == nil {
			continue
		}
		switch x := v.(type) {
		case string:
			if s := strings.TrimSpace(x); s != "" {
				return s
			}
		case float64:
			if !math.IsNaN(x) && !math.IsInf(x, 0) && x != 0 {
				return strconv.FormatInt(int64(x), 10)
			}
		case int64:
			if x != 0 {
				return strconv.FormatInt(x, 10)
			}
		case int:
			if x != 0 {
				return strconv.Itoa(x)
			}
		case json.Number:
			if s := strings.TrimSpace(x.String()); s != "" && s != "0" {
				return s
			}
		}
	}
	return ""
}

// extractJWTClaims 仅解码 JWT payload 中的声明，不校验签名、不打印原文。
func extractJWTClaims(jwt string) map[string]interface{} {
	parts := strings.Split(strings.TrimSpace(jwt), ".")
	if len(parts) < 2 {
		return nil
	}
	payload, err := base64.RawURLEncoding.DecodeString(parts[1])
	if err != nil {
		return nil
	}
	var claims map[string]interface{}
	if json.Unmarshal(payload, &claims) != nil {
		return nil
	}
	return claims
}

// extractJWTEmail 仅解码 JWT payload 中的 email/preferred_username 声明，不校验签名、不打印原文。
func extractJWTEmail(jwt string) string {
	claims := extractJWTClaims(jwt)
	if claims == nil {
		return ""
	}
	for _, k := range []string{"email", "preferred_username", "upn"} {
		if v := strings.TrimSpace(strField(claims, k)); v != "" {
			return v
		}
	}
	return ""
}

// extractJWTSubject 解码 JWT payload 中的 sub / user_id / org_id 作为无邮箱时的回退标识。
func extractJWTSubject(jwt string) string {
	claims := extractJWTClaims(jwt)
	if claims == nil {
		return ""
	}
	for _, k := range []string{"sub", "user_id", "userId", "uid", "org_id"} {
		if v := strings.TrimSpace(strField(claims, k)); v != "" {
			return v
		}
	}
	return ""
}

// parseRetryAfter 解析 RFC 9110 Retry-After 响应头（秒数或 HTTP-date）。
func parseRetryAfter(val string, now time.Time) time.Duration {
	s := strings.TrimSpace(val)
	if s == "" {
		return 0
	}
	if sec, err := strconv.Atoi(s); err == nil && sec > 0 {
		d := time.Duration(sec) * time.Second
		if d > 30*time.Minute {
			return 30 * time.Minute
		}
		return d
	}
	if ts, err := http.ParseTime(s); err == nil {
		d := ts.Sub(now)
		if d > 0 {
			if d > 30*time.Minute {
				return 30 * time.Minute
			}
			return d
		}
	}
	return 0
}

// ensureHTTPSOnly 确保自定义或动态解析的远程额度接口强制走 HTTPS（单测允许 127.0.0.1/localhost）。
func ensureHTTPSOnly(raw string, allowLoopbackHTTP bool) (string, error) {
	u, err := url.Parse(strings.TrimSpace(raw))
	if err != nil || u.Host == "" {
		return "", fmt.Errorf("invalid url")
	}
	if strings.EqualFold(u.Scheme, "https") {
		return u.String(), nil
	}
	if allowLoopbackHTTP && strings.EqualFold(u.Scheme, "http") {
		h := strings.ToLower(u.Hostname())
		if h == "127.0.0.1" || h == "localhost" || h == "::1" {
			return u.String(), nil
		}
	}
	return "", fmt.Errorf("https required")
}

// httpDoJSON 发起受限大小与超时的 JSON HTTP 请求。
func httpDoJSON(ctx context.Context, client *http.Client, method, rawURL string, headers map[string]string, body []byte) (int, []byte, http.Header, error) {
	var bodyReader io.Reader
	if len(body) > 0 {
		bodyReader = bytes.NewReader(body)
	}
	req, err := http.NewRequestWithContext(ctx, method, rawURL, bodyReader)
	if err != nil {
		return 0, nil, nil, err
	}
	for k, v := range headers {
		req.Header.Set(k, v)
	}
	res, err := client.Do(req)
	if err != nil {
		return 0, nil, nil, err
	}
	defer res.Body.Close()
	data, err := io.ReadAll(io.LimitReader(res.Body, maxQuotaHTTPBodyBytes))
	if err != nil {
		return res.StatusCode, nil, res.Header, err
	}
	return res.StatusCode, data, res.Header, nil
}

// runSafeCommand 在隔离环境中执行受超时与输出上限约束的只读命令，
// 屏蔽浏览器自动弹出（open/xdg-open/BROWSER）并禁用 agy 自动更新。
func runSafeCommand(ctx context.Context, timeout time.Duration, bin string, args []string, extraEnv []string, stdinData []byte) ([]byte, []byte, error) {
	if timeout <= 0 {
		timeout = 15 * time.Second
	}
	cctx, cancel := context.WithTimeout(ctx, timeout)
	defer cancel()

	// 在临时私有目录放置拒绝打开浏览器的空桩脚本，防止后台探针意外拉起 OAuth 登录窗口。
	guardDir, err := os.MkdirTemp("", "agent-status-quota-guard-*")
	if err == nil {
		defer os.RemoveAll(guardDir)
		if runtime.GOOS != "windows" {
			stub := []byte("#!/bin/sh\nexit 1\n")
			for _, name := range []string{"open", "xdg-open", "sensible-browser"} {
				_ = os.WriteFile(filepath.Join(guardDir, name), stub, 0o700)
			}
		}
	}

	cmd := exec.CommandContext(cctx, bin, args...)
	env := os.Environ()
	if guardDir != "" && runtime.GOOS != "windows" {
		replacedPath := false
		for i, kv := range env {
			if strings.HasPrefix(kv, "PATH=") {
				env[i] = "PATH=" + guardDir + string(os.PathListSeparator) + strings.TrimPrefix(kv, "PATH=")
				replacedPath = true
				break
			}
		}
		if !replacedPath {
			env = append(env, "PATH="+guardDir)
		}
		env = append(env, "BROWSER="+filepath.Join(guardDir, "xdg-open"))
	} else {
		env = append(env, "BROWSER=false")
	}
	env = append(env,
		"AGY_CLI_DISABLE_AUTO_UPDATE=true",
		"NO_COLOR=1",
		"TERM=dumb",
	)
	env = append(env, extraEnv...)
	cmd.Env = env
	if len(stdinData) > 0 {
		cmd.Stdin = bytes.NewReader(stdinData)
	}

	var stdout, stderr limitedBuffer
	stdout.limit = maxQuotaCmdOutputBytes
	stderr.limit = 64 << 10
	cmd.Stdout = &stdout
	cmd.Stderr = &stderr

	err = cmd.Run()
	return stdout.Bytes(), stderr.Bytes(), err
}

type limitedBuffer struct {
	buf   bytes.Buffer
	limit int
}

func (l *limitedBuffer) Write(p []byte) (int, error) {
	if l.limit <= 0 {
		return len(p), nil
	}
	rem := l.limit - l.buf.Len()
	if rem > 0 {
		if len(p) <= rem {
			_, _ = l.buf.Write(p)
		} else {
			_, _ = l.buf.Write(p[:rem])
		}
	}
	return len(p), nil
}

func (l *limitedBuffer) Bytes() []byte {
	return l.buf.Bytes()
}

var ansiEscapeRe = regexp.MustCompile(`\x1b\[[0-9;?]*[a-zA-Z]|\x1b\][^\x07]*\x07`)

func stripANSI(s string) string {
	return ansiEscapeRe.ReplaceAllString(s, "")
}

// statuslinePushPayload 保存在本地 quota-push/<agent>.json 中的被动推送快照。
type statuslinePushPayload struct {
	Agent        string                 `json:"agent"`
	AccountKey   string                 `json:"account_key,omitempty"`
	AccountLabel string                 `json:"account_label,omitempty"`
	PlanTier     string                 `json:"plan_tier,omitempty"`
	Buckets      []apitypes.QuotaBucket `json:"buckets"`
	CapturedAt   time.Time              `json:"captured_at"`
}

func writeStatuslinePush(pushDir string, payload statuslinePushPayload) error {
	if strings.TrimSpace(pushDir) == "" || strings.TrimSpace(payload.Agent) == "" {
		return nil
	}
	if err := os.MkdirAll(pushDir, 0o700); err != nil {
		return err
	}
	raw, err := json.Marshal(payload)
	if err != nil {
		return err
	}
	dst := filepath.Join(pushDir, sanitizeAgentSlug(payload.Agent)+".json")
	tmp := dst + ".tmp"
	if err := os.WriteFile(tmp, raw, 0o600); err != nil {
		return err
	}
	return os.Rename(tmp, dst)
}

func readStatuslinePush(pushDir, agent string) (*statuslinePushPayload, bool) {
	if strings.TrimSpace(pushDir) == "" {
		return nil, false
	}
	raw, err := os.ReadFile(filepath.Join(pushDir, sanitizeAgentSlug(agent)+".json"))
	if err != nil {
		return nil, false
	}
	var p statuslinePushPayload
	if json.Unmarshal(raw, &p) != nil || p.CapturedAt.IsZero() {
		return nil, false
	}
	return &p, true
}

// ProcessStatuslineQuota 解析 Claude Code 或 Antigravity statusLine 传入的标准输入 JSON，
// 将订阅额度快照原子写入本地缓存目录，不产生任何网络 I/O（<5ms）。
func ProcessStatuslineQuota(agent, pushDir string, stdin io.Reader, now time.Time) bool {
	if now.IsZero() {
		now = time.Now().UTC()
	}
	rawBytes, err := io.ReadAll(io.LimitReader(stdin, 512<<10))
	if err != nil || len(bytes.TrimSpace(rawBytes)) == 0 {
		return false
	}
	var raw map[string]interface{}
	if json.Unmarshal(rawBytes, &raw) != nil {
		return false
	}

	slug := sanitizeAgentSlug(agent)
	if slug == "unknown" {
		if strings.EqualFold(strField(raw, "product"), "antigravity") || raw["quota"] != nil {
			slug = "antigravity"
		} else if raw["rate_limits"] != nil {
			slug = "claude"
		}
	}

	switch slug {
	case "claude":
		rl := mapField(raw, "rate_limits")
		if rl == nil {
			return false
		}
		var buckets []apitypes.QuotaBucket
		if fh := mapField(rl, "five_hour"); fh != nil {
			if used, ok := floatValOK(fh, "used_percentage"); ok {
				resets := parseFlexTime(fh["resets_at"])
				buckets = append(buckets, makeBucketFromUsed("five_hour", "", "5h Limit", apitypes.QuotaWindow5h, 300, used, resets, ""))
			}
		}
		if sd := mapField(rl, "seven_day"); sd != nil {
			if used, ok := floatValOK(sd, "used_percentage"); ok {
				resets := parseFlexTime(sd["resets_at"])
				buckets = append(buckets, makeBucketFromUsed("seven_day", "", "Weekly Limit", apitypes.QuotaWindowWeekly, 10080, used, resets, ""))
			}
		}
		if len(buckets) == 0 {
			return false
		}
		email := firstNonEmpty(
			strField(raw, "email"),
			strField(mapField(raw, "account"), "email"),
			strField(mapField(raw, "account"), "emailAddress"),
			strField(mapField(raw, "user"), "email"),
		)
		accKey, accLabel := resolveQuotaAccount("claude", email, "", "", "")
		return writeStatuslinePush(pushDir, statuslinePushPayload{
			Agent:        "claude",
			AccountKey:   accKey,
			AccountLabel: accLabel,
			Buckets:      buckets,
			CapturedAt:   now.UTC(),
		}) == nil

	case "antigravity":
		qMap := mapField(raw, "quota")
		email := strings.TrimSpace(strField(raw, "email"))
		planTier := strings.TrimSpace(strField(raw, "plan_tier"))
		var buckets []apitypes.QuotaBucket
		for id, v := range qMap {
			bm, ok := v.(map[string]interface{})
			if !ok {
				continue
			}
			if disabled, _ := bm["disabled"].(bool); disabled {
				continue
			}
			frac, hasFrac := floatValOK(bm, "remaining_fraction")
			if !hasFrac {
				continue
			}
			resets := parseFlexTime(bm["reset_time"])
			if resets == nil {
				if sec, ok := floatValOK(bm, "reset_in_seconds"); ok && sec > 0 {
					t := now.Add(time.Duration(sec) * time.Second)
					resets = &t
				}
			}
			win, mins, label := classifyAntigravityBucketID(id, "")
			group := inferAntigravityGroup(id)
			b := makeBucketFromRemaining(id, group, label, win, mins, frac*100, resets, "")
			if frac >= 0.9999 && (resets == nil || resets.Year() <= 1971) {
				b.Idle = true
			}
			buckets = append(buckets, b)
		}
		if len(buckets) == 0 && email == "" && planTier == "" {
			return false
		}
		accKey, accLabel := resolveQuotaAccount("antigravity", email, "", "", "")
		return writeStatuslinePush(pushDir, statuslinePushPayload{
			Agent:        "antigravity",
			AccountKey:   accKey,
			AccountLabel: accLabel,
			PlanTier:     planTier,
			Buckets:      buckets,
			CapturedAt:   now.UTC(),
		}) == nil
	}
	return false
}

func floatValOK(m map[string]interface{}, key string) (float64, bool) {
	if m == nil {
		return 0, false
	}
	v, ok := m[key]
	if !ok || v == nil {
		return 0, false
	}
	switch x := v.(type) {
	case float64:
		if math.IsNaN(x) || math.IsInf(x, 0) {
			return 0, false
		}
		return x, true
	case int:
		return float64(x), true
	case int64:
		return float64(x), true
	case json.Number:
		f, err := x.Float64()
		if err != nil || math.IsNaN(f) || math.IsInf(f, 0) {
			return 0, false
		}
		return f, true
	case string:
		s := strings.TrimSpace(x)
		if s == "" {
			return 0, false
		}
		f, err := strconv.ParseFloat(s, 64)
		if err != nil || math.IsNaN(f) || math.IsInf(f, 0) {
			return 0, false
		}
		return f, true
	default:
		return 0, false
	}
}

func parseFlexTime(v interface{}) *time.Time {
	if v == nil {
		return nil
	}
	switch x := v.(type) {
	case string:
		s := strings.TrimSpace(x)
		if s == "" {
			return nil
		}
		for _, layout := range []string{time.RFC3339Nano, time.RFC3339, "2006-01-02T15:04:05Z", "2006-01-02"} {
			if t, err := time.Parse(layout, s); err == nil {
				if t.Year() <= 1971 {
					return nil
				}
				u := t.UTC()
				return &u
			}
		}
		if f, err := strconv.ParseFloat(s, 64); err == nil {
			return epochToTimePtr(f)
		}
	case float64:
		return epochToTimePtr(x)
	case int64:
		return epochToTimePtr(float64(x))
	case int:
		return epochToTimePtr(float64(x))
	}
	return nil
}

func epochToTimePtr(v float64) *time.Time {
	if math.IsNaN(v) || math.IsInf(v, 0) || v <= 0 {
		return nil
	}
	// 大于 1e12 视为毫秒时间戳，否则为秒。
	var t time.Time
	if v > 1e12 {
		sec := int64(v / 1000)
		nsec := int64(v-float64(sec)*1000) * int64(time.Millisecond)
		t = time.Unix(sec, nsec).UTC()
	} else {
		t = time.Unix(int64(v), 0).UTC()
	}
	if t.Year() <= 1971 {
		return nil
	}
	return &t
}

func classifyAntigravityBucketID(id, rawWindow string) (window string, mins int, label string) {
	w := strings.ToLower(strings.TrimSpace(rawWindow))
	lid := strings.ToLower(strings.TrimSpace(id))
	switch {
	case w == "5h" || strings.Contains(lid, "5h"):
		return apitypes.QuotaWindow5h, 300, "5h Limit"
	case w == "weekly" || strings.Contains(lid, "weekly") || strings.Contains(lid, "7d"):
		return apitypes.QuotaWindowWeekly, 10080, "Weekly Limit"
	case w == "daily" || strings.Contains(lid, "daily"):
		return apitypes.QuotaWindowDaily, 1440, "Daily Limit"
	case w == "monthly" || strings.Contains(lid, "monthly"):
		return apitypes.QuotaWindowMonthly, 43200, "Monthly Limit"
	default:
		return apitypes.QuotaWindowOther, 0, id
	}
}

func inferAntigravityGroup(id string) string {
	lid := strings.ToLower(id)
	if strings.HasPrefix(lid, "gemini") {
		return "Gemini Models"
	}
	if strings.HasPrefix(lid, "3p") || strings.Contains(lid, "claude") || strings.Contains(lid, "gpt") {
		return "Claude and GPT models"
	}
	return ""
}

// resolveIsolatedAccountKeyFromPath 从多账号隔离目录（如 Orca claude-accounts / codex-accounts / managed-data-accounts）
// 直接读取对应槽位自身的认证文件，确保历史与并发多账号事件都准确归属到所属账号。
func resolveIsolatedAccountKeyFromPath(agent, filePath string) string {
	norm := filepath.ToSlash(strings.TrimSpace(filePath))
	if norm == "" {
		return ""
	}
	low := strings.ToLower(norm)
	ag := strings.ToLower(strings.TrimSpace(agent))

	switch ag {
	case "codex":
		if idx := strings.Index(low, "/codex-accounts/"); idx >= 0 {
			rest := norm[idx+len("/codex-accounts/"):]
			if slash := strings.IndexByte(rest, '/'); slash > 0 {
				slotRoot := filepath.FromSlash(norm[:idx+len("/codex-accounts/")+slash])
				for _, cand := range []string{
					filepath.Join(slotRoot, "home", "auth.json"),
					filepath.Join(slotRoot, "auth.json"),
				} {
					if tok, accID, email, ok := readCodexAuthToken(cand); ok {
						k, _ := resolveQuotaAccount("codex", email, "", accID, tok)
						if k != "" && k != "default" {
							return k
						}
					}
				}
			}
		}
	case "claude":
		if idx := strings.Index(low, "/claude-accounts/"); idx >= 0 {
			rest := norm[idx+len("/claude-accounts/"):]
			if slash := strings.IndexByte(rest, '/'); slash > 0 {
				slotRoot := filepath.FromSlash(norm[:idx+len("/claude-accounts/")+slash])
				p := &ClaudeQuotaProvider{}
				var email, uuid, tok string
				for _, dir := range []string{slotRoot, filepath.Join(slotRoot, "auth")} {
					subEnv := QuotaFetchEnv{
						HomeDir: dir,
						Getenv: func(k string) string {
							if k == "CLAUDE_CONFIG_DIR" {
								return dir
							}
							return ""
						},
					}
					e, u := p.readClaudeLocalAccount(subEnv)
					email = firstNonEmpty(email, e)
					uuid = firstNonEmpty(uuid, u)
					if t, _, ce, cu, ok := readClaudeOAuthCreds(filepath.Join(dir, ".credentials.json")); ok {
						tok = firstNonEmpty(tok, t)
						email = firstNonEmpty(email, ce)
						uuid = firstNonEmpty(uuid, cu)
					}
				}
				k, _ := resolveQuotaAccount("claude", email, "", uuid, tok)
				if k != "" && k != "default" {
					return k
				}
			}
		}
	case "opencode":
		if idx := strings.Index(low, "/managed-data-accounts/opencode/"); idx >= 0 {
			rest := norm[idx+len("/managed-data-accounts/opencode/"):]
			if slash := strings.IndexByte(rest, '/'); slash > 0 {
				slotRoot := filepath.FromSlash(norm[:idx+len("/managed-data-accounts/opencode/")+slash])
				dataDir := filepath.Join(slotRoot, "data")
				subEnv := QuotaFetchEnv{
					HomeDir: slotRoot,
					Getenv: func(k string) string {
						if k == "XDG_DATA_HOME" {
							return dataDir
						}
						return ""
					},
				}
				if tok, _, email, accID := (&OpenCodeQuotaProvider{}).resolveToken(subEnv); tok != "" {
					k, _ := resolveQuotaAccount("opencode", email, "", accID, tok)
					if k != "" && k != "default" {
						return k
					}
				}
			}
		}
	}
	return ""
}

// ResolveLocalAgentAccountKey 仅通过本地文件零网络读取某代理当前活跃的账号键（绝不发起远程 HTTP 或子进程）。
func ResolveLocalAgentAccountKey(env QuotaFetchEnv, agent, filePath string) string {
	ag := strings.ToLower(strings.TrimSpace(agent))
	if ag == "" {
		return ""
	}
	if filePath != "" {
		if iso := resolveIsolatedAccountKeyFromPath(ag, filePath); iso != "" {
			return iso
		}
	}
	now := env.now()
	switch ag {
	case "antigravity":
		if pushSnap, ok := readStatuslinePush(env.pushDir(), "antigravity"); ok && pushSnap.AccountKey != "" && pushSnap.AccountKey != "default" {
			return pushSnap.AccountKey
		}
		if email := readRecentAgyCLILogEmail(env, now); email != "" {
			k, _ := resolveQuotaAccount("antigravity", email, "", "", "")
			return k
		}
	case "codex":
		p := &CodexQuotaProvider{}
		if tok, accID, email, ok := readCodexAuthToken(p.resolveAuthPath(env)); ok {
			k, _ := resolveQuotaAccount("codex", email, "", accID, tok)
			if k != "default" {
				return k
			}
		}
	case "claude":
		p := &ClaudeQuotaProvider{}
		email, uuid := p.readClaudeLocalAccount(env)
		tok, _, cEmail, cUUID, _ := readClaudeOAuthCreds(p.resolveCredsPath(env))
		k, _ := resolveQuotaAccount("claude", firstNonEmpty(email, cEmail), "", firstNonEmpty(uuid, cUUID), tok)
		if k != "" && k != "default" {
			return k
		}
		if pushSnap, ok := readStatuslinePush(env.pushDir(), "claude"); ok && pushSnap.AccountKey != "" && pushSnap.AccountKey != "default" {
			return pushSnap.AccountKey
		}
	case "copilot":
		// 仅读本地 apps.json / hosts.json 与 gh hosts.yml（不拉起 gh 子进程）。
		if u := readCopilotLocalUsername(env); u != "" {
			k, _ := resolveQuotaAccount("copilot", "", u, "", "")
			return k
		}
		for _, kEnv := range []string{"COPILOT_GITHUB_TOKEN", "GH_TOKEN", "GITHUB_TOKEN"} {
			if tok := strings.TrimSpace(env.getenv(kEnv)); tok != "" {
				k, _ := resolveQuotaAccount("copilot", "", "", "", tok)
				return k
			}
		}
	case "gemini":
		credsPath := filepath.Join(env.home(), ".gemini", "oauth_creds.json")
		if tok, email, _, found := readGeminiOAuthCreds(credsPath, now); found {
			k, _ := resolveQuotaAccount("gemini", email, "", "", tok)
			if k != "default" {
				return k
			}
		}
	case "grok":
		p := &GrokQuotaProvider{}
		tok, email, uid, _, _, found := readGrokAuthFile(p.authFilePath(env), now)
		if envTok := strings.TrimSpace(env.getenv("GROK_OAUTH_TOKEN")); envTok != "" && !strings.HasPrefix(envTok, "xai-") {
			tok = envTok
			email = firstNonEmpty(email, extractJWTEmail(envTok))
			uid = firstNonEmpty(uid, extractJWTSubject(envTok))
			found = true
		}
		if found {
			k, _ := resolveQuotaAccount("grok", email, "", uid, tok)
			if k != "default" {
				return k
			}
		}
	case "cline":
		if tok, _, accID, email := (&ClineQuotaProvider{}).resolveToken(env); tok != "" {
			k, _ := resolveQuotaAccount("cline", email, "", accID, tok)
			if k != "default" {
				return k
			}
		}
	case "kilo":
		if tok, _, email, accID := (&KiloQuotaProvider{}).resolveToken(env); tok != "" {
			k, _ := resolveQuotaAccount("kilo", email, "", accID, tok)
			if k != "default" {
				return k
			}
		}
	case "opencode":
		if tok, _, email, accID := (&OpenCodeQuotaProvider{}).resolveToken(env); tok != "" {
			k, _ := resolveQuotaAccount("opencode", email, "", accID, tok)
			if k != "default" {
				return k
			}
		}
	case "kimi":
		if tok, _, email, uid, _ := (&KimiQuotaProvider{}).resolveToken(env, now); tok != "" {
			k, _ := resolveQuotaAccount("kimi", email, "", uid, tok)
			if k != "default" {
				return k
			}
		}
	case "droid":
		if tok, email, uid := (&DroidQuotaProvider{}).resolveCredentials(env); tok != "" {
			k, _ := resolveQuotaAccount("droid", email, "", uid, tok)
			if k != "default" {
				return k
			}
		}
	case "hermes":
		if tok, _, email, uid, _ := (&HermesQuotaProvider{}).resolveToken(env, now); tok != "" {
			k, _ := resolveQuotaAccount("hermes", email, "", uid, tok)
			if k != "default" {
				return k
			}
		}
	case "zcode":
		if apiKey, _ := (&ZCodeQuotaProvider{}).resolveAPIKey(env); apiKey != "" {
			k, _ := resolveQuotaAccount("zcode", "", "", "", apiKey)
			if k != "default" {
				return k
			}
		}
	case "kiro":
		if tok, profARN, found := readKiroLocalCreds((&KiroQuotaProvider{}).kiroDBPaths(env)); found && (profARN != "" || tok != "") {
			k, _ := resolveQuotaAccount("kiro", "", "", profARN, tok)
			if k != "default" {
				return k
			}
		}
	case "amp":
		if apiKey := strings.TrimSpace(env.getenv("AMP_API_KEY")); apiKey != "" {
			k, _ := resolveQuotaAccount("amp", "", "", "", apiKey)
			if k != "default" {
				return k
			}
		}
	}
	return ""
}

func readCopilotLocalUsername(env QuotaFetchEnv) string {
	home := env.home()
	var dirs []string
	if xdg := strings.TrimSpace(env.getenv("XDG_CONFIG_HOME")); xdg != "" {
		dirs = append(dirs, filepath.Join(xdg, "github-copilot"))
	}
	dirs = append(dirs, filepath.Join(home, ".config", "github-copilot"))
	if runtime.GOOS == "windows" {
		if la := strings.TrimSpace(env.getenv("LOCALAPPDATA")); la != "" {
			dirs = append(dirs, filepath.Join(la, "github-copilot"))
		}
	}
	for _, dir := range dirs {
		for _, fname := range []string{"apps.json", "hosts.json"} {
			raw, err := os.ReadFile(filepath.Join(dir, fname))
			if err != nil {
				continue
			}
			var doc map[string]interface{}
			if json.Unmarshal(raw, &doc) != nil {
				continue
			}
			for _, v := range doc {
				if m, ok := v.(map[string]interface{}); ok {
					if u := strings.TrimSpace(strField(m, "user")); u != "" {
						return u
					}
				}
			}
		}
	}
	return readGHActiveUser(env)
}
