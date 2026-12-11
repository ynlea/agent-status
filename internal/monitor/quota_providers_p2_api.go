package monitor

import (
	"bufio"
	"context"
	"encoding/json"
	"fmt"
	"net/http"
	"net/url"
	"os"
	"path/filepath"
	"runtime"
	"sort"
	"strings"
	"time"

	"github.com/ynlea/agent-status/pkg/apitypes"
)

// ==================== 7. GitHub Copilot ====================

type CopilotQuotaProvider struct {
	apiEndpoint string
	runGH       func(ctx context.Context, bin string) (string, error)
}

func (p *CopilotQuotaProvider) Agent() string { return "copilot" }

func (p *CopilotQuotaProvider) Fetch(ctx context.Context, env QuotaFetchEnv) QuotaFetchResult {
	now := env.now()
	token, user := p.resolveToken(ctx, env)
	if token == "" {
		return QuotaFetchResult{
			Diagnostic: apitypes.QuotaDiagnostic{Agent: "copilot", Installed: false, LoggedIn: false, Status: "not_logged_in", Message: "未检测到 GitHub Copilot 登录令牌"},
		}
	}
	endpoint := p.apiEndpoint
	if endpoint == "" {
		endpoint = "https://api.github.com/copilot_internal/user"
	}
	code, body, hdr, err := httpDoJSON(ctx, env.httpClient(), http.MethodGet, endpoint, map[string]string{
		"Authorization":         "token " + token,
		"Accept":                "application/json",
		"Editor-Version":        "vscode/1.96.2",
		"Editor-Plugin-Version": "copilot-chat/0.26.7",
		"User-Agent":            "GitHubCopilotChat/0.26.7",
		"X-Github-Api-Version":  "2025-04-01",
	}, nil)
	if err != nil {
		return QuotaFetchResult{
			Diagnostic: apitypes.QuotaDiagnostic{Agent: "copilot", Installed: true, LoggedIn: true, Source: "api", Status: "error", Message: "请求 Copilot 额度接口失败"},
		}
	}
	if code == 401 || code == 403 {
		accKey, accLabel := resolveQuotaAccount("copilot", "", user, "", token)
		return QuotaFetchResult{
			Snapshot: apitypes.AgentQuotaSnapshot{
				Agent: "copilot", AccountKey: accKey, AccountLabel: accLabel,
				Source: "api", Status: apitypes.QuotaStatusAuthExpired, ErrorReason: "GitHub Copilot 登录令牌已失效", CapturedAt: now,
			},
			Diagnostic: apitypes.QuotaDiagnostic{Agent: "copilot", Installed: true, LoggedIn: false, Source: "api", Status: "auth_expired", Message: "Copilot 令牌鉴权失败"},
			Reportable: true,
		}
	}
	if code == 429 {
		return QuotaFetchResult{
			Diagnostic: apitypes.QuotaDiagnostic{Agent: "copilot", Installed: true, LoggedIn: true, Source: "api", Status: "rate_limited", Message: "Copilot 接口限流"},
			RetryAfter: parseRetryAfter(hdr.Get("Retry-After"), now),
		}
	}
	if code != 200 {
		return QuotaFetchResult{
			Diagnostic: apitypes.QuotaDiagnostic{Agent: "copilot", Installed: true, LoggedIn: true, Source: "api", Status: "error", Message: fmt.Sprintf("Copilot 接口返回 %d", code)},
		}
	}

	snap, ok, errMsg := parseCopilotUsageJSON(body, user, now)
	if !ok {
		return QuotaFetchResult{
			Diagnostic: apitypes.QuotaDiagnostic{Agent: "copilot", Installed: true, LoggedIn: true, Source: "api", Status: "unavailable", Message: firstNonEmpty(errMsg, "未返回 Copilot 订阅额度")},
		}
	}
	if snap.AccountKey == "" || snap.AccountKey == "default" {
		snap.AccountKey, snap.AccountLabel = resolveQuotaAccount("copilot", "", user, "", token)
	}
	return QuotaFetchResult{
		Snapshot:   snap,
		Diagnostic: apitypes.QuotaDiagnostic{Agent: "copilot", Installed: true, LoggedIn: true, Source: "api", Status: "ok"},
		Reportable: true,
	}
}

func (p *CopilotQuotaProvider) resolveToken(ctx context.Context, env QuotaFetchEnv) (token, user string) {
	// 1) 环境变量
	for _, k := range []string{"COPILOT_GITHUB_TOKEN", "GH_TOKEN", "GITHUB_TOKEN"} {
		if v := strings.TrimSpace(env.getenv(k)); v != "" {
			return v, ""
		}
	}
	// 2) 本地 Copilot CLI / IDE 缓存 hosts.json / apps.json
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
				m, ok := v.(map[string]interface{})
				if !ok {
					continue
				}
				if tok := strings.TrimSpace(strField(m, "oauth_token")); tok != "" {
					return tok, strings.TrimSpace(strField(m, "user"))
				}
			}
		}
	}
	// 3) 若安装了 gh CLI，尝试读取 gh auth token（只读，不弹窗），并同步从 hosts.yml 读当前用户名。
	if bin, err := env.lookPath("gh"); err == nil && bin != "" {
		ghUser := readGHActiveUser(env)
		if p.runGH != nil {
			if tok, err := p.runGH(ctx, bin); err == nil && strings.TrimSpace(tok) != "" {
				return strings.TrimSpace(tok), ghUser
			}
		} else {
			if out, _, err := runSafeCommand(ctx, 5*time.Second, bin, []string{"auth", "token"}, nil, nil); err == nil {
				if tok := strings.TrimSpace(string(out)); tok != "" {
					return tok, ghUser
				}
			}
		}
	}
	return "", ""
}

// readGHActiveUser 只读解析 gh CLI 的 hosts.yml，提取 github.com 当前活跃用户名。
func readGHActiveUser(env QuotaFetchEnv) string {
	var paths []string
	if dir := strings.TrimSpace(env.getenv("GH_CONFIG_DIR")); dir != "" {
		paths = append(paths, filepath.Join(dir, "hosts.yml"))
	}
	if runtime.GOOS == "windows" {
		if app := strings.TrimSpace(env.getenv("APPDATA")); app != "" {
			paths = append(paths, filepath.Join(app, "GitHub CLI", "hosts.yml"))
		}
	}
	if xdg := strings.TrimSpace(env.getenv("XDG_CONFIG_HOME")); xdg != "" {
		paths = append(paths, filepath.Join(xdg, "gh", "hosts.yml"))
	}
	paths = append(paths, filepath.Join(env.home(), ".config", "gh", "hosts.yml"))
	for _, p := range paths {
		raw, err := os.ReadFile(p)
		if err != nil {
			continue
		}
		if u := parseGHHostsUser(string(raw)); u != "" {
			return u
		}
	}
	return ""
}

func parseGHHostsUser(yamlText string) string {
	inGithub := false
	sc := bufio.NewScanner(strings.NewReader(yamlText))
	for sc.Scan() {
		line := sc.Text()
		trim := strings.TrimSpace(line)
		if trim == "" || strings.HasPrefix(trim, "#") {
			continue
		}
		if !strings.HasPrefix(line, " ") && !strings.HasPrefix(line, "\t") {
			inGithub = strings.EqualFold(strings.TrimSuffix(trim, ":"), "github.com")
			continue
		}
		if inGithub && strings.HasPrefix(trim, "user:") {
			val := strings.TrimSpace(strings.TrimPrefix(trim, "user:"))
			val = strings.Trim(val, `"'`)
			if val != "" {
				return val
			}
		}
	}
	return ""
}

func parseCopilotUsageJSON(raw []byte, user string, now time.Time) (apitypes.AgentQuotaSnapshot, bool, string) {
	var doc map[string]interface{}
	if json.Unmarshal(raw, &doc) != nil {
		return apitypes.AgentQuotaSnapshot{}, false, "JSON 解析失败"
	}
	if strings.EqualFold(strField(doc, "access_type_sku"), "subscription_ended") {
		return apitypes.AgentQuotaSnapshot{}, false, "Copilot 订阅已结束"
	}
	resetsAt := parseFlexTime(doc["quota_reset_date"])
	if resetsAt == nil {
		resetsAt = parseFlexTime(doc["quota_reset_date_utc"])
	}
	plan := strings.TrimSpace(strField(doc, "copilot_plan"))
	snaps := mapField(doc, "quota_snapshots")
	var buckets []apitypes.QuotaBucket

	addSnap := func(key, id, label string) {
		m := mapField(snaps, key)
		if m == nil {
			return
		}
		if unlim, _ := m["unlimited"].(bool); unlim {
			return
		}
		rem, ok := floatValOK(m, "percent_remaining")
		if !ok {
			return
		}
		b := makeBucketFromRemaining(id, "", label, apitypes.QuotaWindowMonthly, 43200, rem, resetsAt, "")
		if ent, ok := floatValOK(m, "entitlement"); ok && ent > 0 {
			b.LimitValue = floatPtrVal(ent)
			if qRem, ok2 := floatValOK(m, "remaining"); ok2 {
				b.UsedValue = floatPtrVal(maxFloat(0, ent-qRem))
			}
			b.Unit = "requests"
		}
		buckets = append(buckets, b)
	}
	addSnap("premium_interactions", "copilot-premium", "Premium Requests")
	addSnap("chat", "copilot-chat", "Chat")

	if len(buckets) == 0 {
		return apitypes.AgentQuotaSnapshot{}, false, ""
	}
	login := firstNonEmpty(strField(doc, "login"), user)
	uid := idStringField(doc, "id")
	accKey, accLabel := resolveQuotaAccount("copilot", "", login, uid, "")
	return apitypes.AgentQuotaSnapshot{
		Agent:        "copilot",
		AccountKey:   accKey,
		AccountLabel: accLabel,
		PlanTier:     plan,
		Source:       "api",
		Status:       apitypes.QuotaStatusOK,
		Buckets:      buckets,
		CapturedAt:   now,
	}, true, ""
}

// ==================== 8. Cline / ClinePass ====================

type ClineQuotaProvider struct {
	apiEndpoint     string
	profileEndpoint string
}

func (p *ClineQuotaProvider) Agent() string { return "cline" }

func (p *ClineQuotaProvider) fetchProfile(ctx context.Context, env QuotaFetchEnv, token string) (email, userID string) {
	endpoint := p.profileEndpoint
	if endpoint == "" {
		if p.apiEndpoint != "" {
			return "", ""
		}
		endpoint = "https://api.cline.bot/api/v1/users/me"
	}
	pctx, cancel := context.WithTimeout(ctx, 5*time.Second)
	defer cancel()
	code, body, _, err := httpDoJSON(pctx, env.httpClient(), http.MethodGet, endpoint, map[string]string{
		"Authorization": "Bearer " + token,
		"Accept":        "application/json",
	}, nil)
	if err != nil || code != 200 {
		return "", ""
	}
	var doc map[string]interface{}
	if json.Unmarshal(body, &doc) != nil {
		return "", ""
	}
	node := mapField(doc, "data")
	if node == nil {
		node = doc
	}
	usr := mapField(node, "user")
	email = firstNonEmpty(strField(usr, "email"), strField(node, "email"), strField(doc, "email"))
	userID = firstNonEmpty(
		idStringField(usr, "id", "userId", "user_id"),
		idStringField(node, "id", "userId", "user_id", "active_account_id"),
		idStringField(doc, "id", "userId"),
	)
	return email, userID
}

func (p *ClineQuotaProvider) Fetch(ctx context.Context, env QuotaFetchEnv) QuotaFetchResult {
	now := env.now()
	token, authSrc, localAccountID, localEmail := p.resolveToken(env)
	if token == "" {
		return QuotaFetchResult{
			Diagnostic: apitypes.QuotaDiagnostic{Agent: "cline", Installed: false, LoggedIn: false, Status: "not_logged_in", Message: "未检测到 ClinePass 凭证"},
		}
	}
	endpoint := p.apiEndpoint
	if endpoint == "" {
		endpoint = "https://api.cline.bot/api/v1/users/me/plan/usage-limits"
	}
	code, body, hdr, err := httpDoJSON(ctx, env.httpClient(), http.MethodGet, endpoint, map[string]string{
		"Authorization": "Bearer " + token,
		"Accept":        "application/json",
	}, nil)
	if err != nil {
		return QuotaFetchResult{
			Diagnostic: apitypes.QuotaDiagnostic{Agent: "cline", Installed: true, LoggedIn: true, Source: authSrc, Status: "error", Message: "请求 ClinePass 额度失败"},
		}
	}
	if code == 401 || code == 403 {
		accKey, accLabel := resolveQuotaAccount("cline", localEmail, "", localAccountID, token)
		return QuotaFetchResult{
			Snapshot: apitypes.AgentQuotaSnapshot{
				Agent: "cline", AccountKey: accKey, AccountLabel: accLabel, Source: authSrc,
				Status: apitypes.QuotaStatusAuthExpired, ErrorReason: "ClinePass 登录已过期，请运行 cline auth", CapturedAt: now,
			},
			Diagnostic: apitypes.QuotaDiagnostic{Agent: "cline", Installed: true, LoggedIn: false, Source: authSrc, Status: "auth_expired", Message: "Cline 令牌失效"},
			Reportable: true,
		}
	}
	if code == 429 {
		return QuotaFetchResult{
			Diagnostic: apitypes.QuotaDiagnostic{Agent: "cline", Installed: true, LoggedIn: true, Source: authSrc, Status: "rate_limited", Message: "Cline 接口限流"},
			RetryAfter: parseRetryAfter(hdr.Get("Retry-After"), now),
		}
	}
	if code != 200 {
		return QuotaFetchResult{
			Diagnostic: apitypes.QuotaDiagnostic{Agent: "cline", Installed: true, LoggedIn: true, Source: authSrc, Status: "error", Message: fmt.Sprintf("Cline 接口返回 %d", code)},
		}
	}
	buckets := parseClineLimitsJSON(body)
	if len(buckets) == 0 {
		return QuotaFetchResult{
			Diagnostic: apitypes.QuotaDiagnostic{Agent: "cline", Installed: true, LoggedIn: true, Source: authSrc, Status: "unavailable", Message: "当前账号无 ClinePass 订阅额度"},
		}
	}
	email := localEmail
	userID := localAccountID
	if email == "" {
		profEmail, profID := p.fetchProfile(ctx, env, token)
		email = firstNonEmpty(email, profEmail)
		userID = firstNonEmpty(profID, userID)
	}
	accKey, accLabel := resolveQuotaAccount("cline", email, "", userID, token)
	return QuotaFetchResult{
		Snapshot: apitypes.AgentQuotaSnapshot{
			Agent:        "cline",
			AccountKey:   accKey,
			AccountLabel: accLabel,
			PlanTier:     "ClinePass",
			Source:       authSrc,
			Status:       apitypes.QuotaStatusOK,
			Buckets:      buckets,
			CapturedAt:   now,
		},
		Diagnostic: apitypes.QuotaDiagnostic{Agent: "cline", Installed: true, LoggedIn: true, Source: authSrc, Status: "ok"},
		Reportable: true,
	}
}

func (p *ClineQuotaProvider) resolveToken(env QuotaFetchEnv) (token, source, accountID, email string) {
	for _, k := range []string{"CLINE_API_KEY", "CLINEPASS_API_KEY"} {
		if v := strings.TrimSpace(env.getenv(k)); v != "" {
			return v, "api", extractJWTSubject(v), extractJWTEmail(v)
		}
	}
	var path string
	switch {
	case strings.TrimSpace(env.getenv("CLINE_PROVIDER_SETTINGS_PATH")) != "":
		path = env.getenv("CLINE_PROVIDER_SETTINGS_PATH")
	case strings.TrimSpace(env.getenv("CLINE_DATA_DIR")) != "":
		path = filepath.Join(env.getenv("CLINE_DATA_DIR"), "settings", "providers.json")
	case strings.TrimSpace(env.getenv("CLINE_DIR")) != "":
		path = filepath.Join(env.getenv("CLINE_DIR"), "data", "settings", "providers.json")
	default:
		path = filepath.Join(env.home(), ".cline", "data", "settings", "providers.json")
	}
	raw, err := os.ReadFile(path)
	if err != nil {
		return "", "", "", ""
	}
	var doc map[string]interface{}
	if json.Unmarshal(raw, &doc) != nil {
		return "", "", "", ""
	}
	settings := mapField(mapField(mapField(doc, "providers"), "cline"), "settings")
	if settings == nil {
		return "", "", "", ""
	}
	auth := mapField(settings, "auth")
	accountID = firstNonEmpty(strField(auth, "accountId"), strField(auth, "account_id"), strField(settings, "accountId"))
	email = firstNonEmpty(strField(auth, "email"), strField(settings, "email"))
	if tok := strings.TrimSpace(strField(auth, "accessToken")); tok != "" {
		cleanTok := strings.TrimPrefix(tok, "workos:")
		return tok, "oauth", firstNonEmpty(accountID, extractJWTSubject(cleanTok)), firstNonEmpty(email, extractJWTEmail(cleanTok))
	}
	if tok := strings.TrimSpace(strField(settings, "apiKey")); tok != "" {
		return tok, "api", firstNonEmpty(accountID, extractJWTSubject(tok)), firstNonEmpty(email, extractJWTEmail(tok))
	}
	if tok := strings.TrimSpace(strField(auth, "apiKey")); tok != "" {
		return tok, "api", firstNonEmpty(accountID, extractJWTSubject(tok)), firstNonEmpty(email, extractJWTEmail(tok))
	}
	return "", "", "", ""
}

func parseClineLimitsJSON(raw []byte) []apitypes.QuotaBucket {
	var doc struct {
		Success bool `json:"success"`
		Data    struct {
			Limits []struct {
				Type        string      `json:"type"`
				PercentUsed *float64    `json:"percentUsed"`
				ResetsAt    interface{} `json:"resetsAt"`
			} `json:"limits"`
		} `json:"data"`
	}
	if json.Unmarshal(raw, &doc) != nil || !doc.Success {
		return nil
	}
	var out []apitypes.QuotaBucket
	for _, lim := range doc.Data.Limits {
		if lim.PercentUsed == nil {
			continue
		}
		resets := parseFlexTime(lim.ResetsAt)
		switch lim.Type {
		case "five_hour":
			out = append(out, makeBucketFromUsed("cline-5h", "", "5h Limit", apitypes.QuotaWindow5h, 300, *lim.PercentUsed, resets, ""))
		case "weekly":
			out = append(out, makeBucketFromUsed("cline-weekly", "", "Weekly Limit", apitypes.QuotaWindowWeekly, 10080, *lim.PercentUsed, resets, ""))
		case "monthly":
			out = append(out, makeBucketFromUsed("cline-monthly", "", "Monthly Limit", apitypes.QuotaWindowMonthly, 43200, *lim.PercentUsed, resets, ""))
		}
	}
	return out
}

// ==================== 9. Kilo Code ====================

type KiloQuotaProvider struct {
	apiBaseURL      string
	profileEndpoint string
}

func (p *KiloQuotaProvider) Agent() string { return "kilo" }

func (p *KiloQuotaProvider) fetchProfile(ctx context.Context, env QuotaFetchEnv, token string) (email, name, userID string) {
	endpoint := p.profileEndpoint
	if endpoint == "" {
		if p.apiBaseURL != "" {
			return "", "", ""
		}
		endpoint = "https://api.kilo.ai/api/profile"
	}
	pctx, cancel := context.WithTimeout(ctx, 5*time.Second)
	defer cancel()
	code, body, _, err := httpDoJSON(pctx, env.httpClient(), http.MethodGet, endpoint, map[string]string{
		"Authorization": "Bearer " + token,
		"Accept":        "application/json",
	}, nil)
	if err != nil || code != 200 {
		return "", "", ""
	}
	var doc map[string]interface{}
	if json.Unmarshal(body, &doc) != nil {
		return "", "", ""
	}
	usr := mapField(doc, "user")
	email = firstNonEmpty(strField(usr, "email"), strField(doc, "email"))
	name = firstNonEmpty(strField(usr, "name"), strField(doc, "name"))
	userID = firstNonEmpty(idStringField(usr, "id", "userId"), idStringField(doc, "id", "userId"))
	return email, name, userID
}

func (p *KiloQuotaProvider) Fetch(ctx context.Context, env QuotaFetchEnv) QuotaFetchResult {
	now := env.now()
	token, src, localEmail, localAccountID := p.resolveToken(env)
	if token == "" {
		return QuotaFetchResult{
			Diagnostic: apitypes.QuotaDiagnostic{Agent: "kilo", Installed: false, LoggedIn: false, Status: "not_logged_in", Message: "未检测到 Kilo 登录凭证"},
		}
	}
	base := p.apiBaseURL
	if base == "" {
		base = "https://app.kilo.ai/api/trpc"
	}
	endpoint := strings.TrimRight(base, "/") + "/user.getCreditBlocks,kiloPass.getState?batch=1&input=" +
		url.QueryEscape(`{"0":{"json":null},"1":{"json":null}}`)
	code, body, hdr, err := httpDoJSON(ctx, env.httpClient(), http.MethodGet, endpoint, map[string]string{
		"Authorization": "Bearer " + token,
		"Accept":        "application/json",
	}, nil)
	if err != nil {
		return QuotaFetchResult{
			Diagnostic: apitypes.QuotaDiagnostic{Agent: "kilo", Installed: true, LoggedIn: true, Source: src, Status: "error", Message: "请求 Kilo 额度接口失败"},
		}
	}
	if code == 401 || code == 403 {
		accKey, accLabel := resolveQuotaAccount("kilo", localEmail, "", localAccountID, token)
		return QuotaFetchResult{
			Snapshot: apitypes.AgentQuotaSnapshot{
				Agent: "kilo", AccountKey: accKey, AccountLabel: accLabel, Source: src,
				Status: apitypes.QuotaStatusAuthExpired, ErrorReason: "Kilo 登录已过期，请运行 kilo auth login", CapturedAt: now,
			},
			Diagnostic: apitypes.QuotaDiagnostic{Agent: "kilo", Installed: true, LoggedIn: false, Source: src, Status: "auth_expired", Message: "Kilo 鉴权失败"},
			Reportable: true,
		}
	}
	if code == 429 {
		return QuotaFetchResult{
			Diagnostic: apitypes.QuotaDiagnostic{Agent: "kilo", Installed: true, LoggedIn: true, Source: src, Status: "rate_limited", Message: "Kilo 接口限流"},
			RetryAfter: parseRetryAfter(hdr.Get("Retry-After"), now),
		}
	}
	if code != 200 {
		return QuotaFetchResult{
			Diagnostic: apitypes.QuotaDiagnostic{Agent: "kilo", Installed: true, LoggedIn: true, Source: src, Status: "error", Message: fmt.Sprintf("Kilo 接口返回 %d", code)},
		}
	}
	buckets, plan := parseKiloTRPCJSON(body)
	if len(buckets) == 0 {
		return QuotaFetchResult{
			Diagnostic: apitypes.QuotaDiagnostic{Agent: "kilo", Installed: true, LoggedIn: true, Source: src, Status: "unavailable", Message: "未返回 Kilo 额度信息"},
		}
	}
	email := localEmail
	name := ""
	userID := localAccountID
	if email == "" {
		profEmail, profName, profID := p.fetchProfile(ctx, env, token)
		email = firstNonEmpty(email, profEmail)
		name = profName
		userID = firstNonEmpty(profID, userID)
	}
	accKey, accLabel := resolveQuotaAccountWithLabel("kilo", email, "", userID, name, token)
	return QuotaFetchResult{
		Snapshot: apitypes.AgentQuotaSnapshot{
			Agent:        "kilo",
			AccountKey:   accKey,
			AccountLabel: accLabel,
			PlanTier:     firstNonEmpty(plan, "Kilo"),
			Source:       src,
			Status:       apitypes.QuotaStatusOK,
			Buckets:      buckets,
			CapturedAt:   now,
		},
		Diagnostic: apitypes.QuotaDiagnostic{Agent: "kilo", Installed: true, LoggedIn: true, Source: src, Status: "ok"},
		Reportable: true,
	}
}

func (p *KiloQuotaProvider) resolveToken(env QuotaFetchEnv) (token, src, email, accountID string) {
	if v := strings.TrimSpace(env.getenv("KILO_API_KEY")); v != "" {
		return v, "api", extractJWTEmail(v), extractJWTSubject(v)
	}
	var cands []string
	if xdg := strings.TrimSpace(env.getenv("XDG_DATA_HOME")); xdg != "" {
		cands = append(cands, filepath.Join(xdg, "kilo", "auth.json"))
	}
	cands = append(cands, filepath.Join(env.home(), ".local", "share", "kilo", "auth.json"))
	if runtime.GOOS == "windows" {
		if app := strings.TrimSpace(env.getenv("APPDATA")); app != "" {
			cands = append(cands, filepath.Join(app, "kilo", "auth.json"))
		}
	}
	for _, cp := range cands {
		raw, err := os.ReadFile(cp)
		if err != nil {
			continue
		}
		var doc map[string]interface{}
		if json.Unmarshal(raw, &doc) != nil {
			continue
		}
		if kilo := mapField(doc, "kilo"); kilo != nil {
			if tok := strings.TrimSpace(strField(kilo, "access")); tok != "" {
				return tok, "cli",
					firstNonEmpty(strField(kilo, "email"), extractJWTEmail(tok)),
					firstNonEmpty(idStringField(kilo, "accountId", "account_id", "userId"), extractJWTSubject(tok))
			}
		}
	}
	return "", "", "", ""
}

func unwrapTRPCData(entry map[string]interface{}) map[string]interface{} {
	res := mapField(entry, "result")
	if res == nil {
		return nil
	}
	data := mapField(res, "data")
	if data == nil {
		return mapField(res, "json")
	}
	if j := mapField(data, "json"); j != nil {
		return j
	}
	return data
}

func parseKiloTRPCJSON(raw []byte) ([]apitypes.QuotaBucket, string) {
	var arr []map[string]interface{}
	if json.Unmarshal(raw, &arr) != nil {
		return nil, ""
	}
	var buckets []apitypes.QuotaBucket
	var plan string

	// 0: user.getCreditBlocks
	if len(arr) >= 1 {
		if payload := unwrapTRPCData(arr[0]); payload != nil {
			if blocks, ok := payload["creditBlocks"].([]interface{}); ok {
				var total, rem float64
				seen := false
				for _, item := range blocks {
					bm, ok := item.(map[string]interface{})
					if !ok {
						continue
					}
					if a, ok := floatValOK(bm, "amount_mUsd"); ok {
						total += a / 1e6
						seen = true
					}
					if b, ok := floatValOK(bm, "balance_mUsd"); ok {
						rem += b / 1e6
						seen = true
					}
				}
				if seen && total > 0 {
					b := makeBucketFromRemaining("kilo-credits", "", "Credits", apitypes.QuotaWindowCredits, 0, (rem/total)*100, nil, "")
					b.UsedValue = floatPtrVal(maxFloat(0, total-rem))
					b.LimitValue = floatPtrVal(total)
					b.Unit = "USD"
					buckets = append(buckets, b)
				}
			}
		}
	}
	// 1: kiloPass.getState
	if len(arr) >= 2 {
		if payload := unwrapTRPCData(arr[1]); payload != nil {
			sub := mapField(payload, "subscription")
			if sub == nil {
				sub = payload
			}
			plan = firstNonEmpty(strField(sub, "tier"), strField(sub, "planName"), strField(payload, "tier"))
			used, okU := floatValOK(sub, "currentPeriodUsageUsd")
			base, okB := floatValOK(sub, "currentPeriodBaseCreditsUsd")
			bonus, _ := floatValOK(sub, "currentPeriodBonusCreditsUsd")
			total := base + maxFloat(0, bonus)
			if okU && okB && total > 0 {
				resets := parseFlexTime(sub["nextBillingAt"])
				if resets == nil {
					resets = parseFlexTime(sub["nextRenewalAt"])
				}
				b := makeBucketFromUsed("kilo-pass", "", "Kilo Pass", apitypes.QuotaWindowMonthly, 43200, (used/total)*100, resets, "")
				b.UsedValue = floatPtrVal(used)
				b.LimitValue = floatPtrVal(total)
				b.Unit = "USD"
				buckets = append(buckets, b)
			}
		}
	}
	return buckets, plan
}

// ==================== 10. OpenCode Go ====================

type OpenCodeQuotaProvider struct {
	apiEndpoint string
}

func (p *OpenCodeQuotaProvider) Agent() string { return "opencode" }

func (p *OpenCodeQuotaProvider) Fetch(ctx context.Context, env QuotaFetchEnv) QuotaFetchResult {
	now := env.now()
	token, src, localEmail, localAccountID := p.resolveToken(env)
	if token == "" {
		return QuotaFetchResult{
			Diagnostic: apitypes.QuotaDiagnostic{Agent: "opencode", Installed: false, LoggedIn: false, Status: "not_logged_in", Message: "未检测到 OpenCode Go 凭证"},
		}
	}
	endpoint := p.apiEndpoint
	if endpoint == "" {
		endpoint = "https://opencode.ai/zen/go/v1/usage"
	}
	code, body, hdr, err := httpDoJSON(ctx, env.httpClient(), http.MethodGet, endpoint, map[string]string{
		"Authorization": "Bearer " + token,
		"Accept":        "application/json",
	}, nil)
	if err != nil {
		return QuotaFetchResult{
			Diagnostic: apitypes.QuotaDiagnostic{Agent: "opencode", Installed: true, LoggedIn: true, Source: src, Status: "error", Message: "请求 OpenCode Go 额度失败"},
		}
	}
	if code == 401 || code == 403 {
		accKey, accLabel := resolveQuotaAccount("opencode", localEmail, "", localAccountID, token)
		return QuotaFetchResult{
			Snapshot: apitypes.AgentQuotaSnapshot{
				Agent: "opencode", AccountKey: accKey, AccountLabel: accLabel, Source: src,
				Status: apitypes.QuotaStatusAuthExpired, ErrorReason: "OpenCode Go 凭证无效或已过期", CapturedAt: now,
			},
			Diagnostic: apitypes.QuotaDiagnostic{Agent: "opencode", Installed: true, LoggedIn: false, Source: src, Status: "auth_expired", Message: "OpenCode Go 鉴权失败"},
			Reportable: true,
		}
	}
	if code == 429 {
		return QuotaFetchResult{
			Diagnostic: apitypes.QuotaDiagnostic{Agent: "opencode", Installed: true, LoggedIn: true, Source: src, Status: "rate_limited", Message: "OpenCode Go 接口限流"},
			RetryAfter: parseRetryAfter(hdr.Get("Retry-After"), now),
		}
	}
	if code != 200 {
		return QuotaFetchResult{
			Diagnostic: apitypes.QuotaDiagnostic{Agent: "opencode", Installed: true, LoggedIn: true, Source: src, Status: "error", Message: fmt.Sprintf("OpenCode Go 接口返回 %d", code)},
		}
	}
	buckets := parseOpenCodeGoJSON(body, now)
	if len(buckets) == 0 {
		return QuotaFetchResult{
			Diagnostic: apitypes.QuotaDiagnostic{Agent: "opencode", Installed: true, LoggedIn: true, Source: src, Status: "unavailable", Message: "未返回 OpenCode Go 限额窗口"},
		}
	}
	respEmail, respID := extractGenericJSONIdentity(body)
	accKey, accLabel := resolveQuotaAccount("opencode", firstNonEmpty(localEmail, respEmail), "", firstNonEmpty(localAccountID, respID), token)
	return QuotaFetchResult{
		Snapshot: apitypes.AgentQuotaSnapshot{
			Agent:        "opencode",
			AccountKey:   accKey,
			AccountLabel: accLabel,
			PlanTier:     "OpenCode Go",
			Source:       src,
			Status:       apitypes.QuotaStatusOK,
			Buckets:      buckets,
			CapturedAt:   now,
		},
		Diagnostic: apitypes.QuotaDiagnostic{Agent: "opencode", Installed: true, LoggedIn: true, Source: src, Status: "ok"},
		Reportable: true,
	}
}

func (p *OpenCodeQuotaProvider) resolveToken(env QuotaFetchEnv) (token, src, email, accountID string) {
	if v := strings.TrimSpace(env.getenv("OPENCODE_API_KEY")); v != "" {
		return v, "api", extractJWTEmail(v), extractJWTSubject(v)
	}
	var cands []string
	if xdg := strings.TrimSpace(env.getenv("XDG_DATA_HOME")); xdg != "" {
		cands = append(cands, filepath.Join(xdg, "opencode", "auth.json"))
	}
	cands = append(cands, filepath.Join(env.home(), ".local", "share", "opencode", "auth.json"))
	for _, cp := range cands {
		raw, err := os.ReadFile(cp)
		if err != nil {
			continue
		}
		var doc map[string]interface{}
		if json.Unmarshal(raw, &doc) != nil {
			continue
		}
		for _, key := range []string{"opencode-go", "opencode"} {
			if m := mapField(doc, key); m != nil {
				if tok := firstNonEmpty(strField(m, "key"), strField(m, "access"), strField(m, "token")); tok != "" {
					return tok, "cli",
						firstNonEmpty(strField(m, "email"), extractJWTEmail(tok)),
						firstNonEmpty(idStringField(m, "accountId", "account_id", "userId"), extractJWTSubject(tok))
				}
			}
		}
	}
	return "", "", "", ""
}

func parseOpenCodeGoJSON(raw []byte, now time.Time) []apitypes.QuotaBucket {
	var doc map[string]interface{}
	if json.Unmarshal(raw, &doc) != nil {
		return nil
	}
	usage := mapField(doc, "usage")
	if usage == nil {
		return nil
	}
	parseWin := func(key, id, label, win string, mins int) *apitypes.QuotaBucket {
		m := mapField(usage, key)
		if m == nil {
			return nil
		}
		var usedPct float64
		has := false
		for _, pk := range []string{"usagePercent", "usedPercent", "used_percent", "percent"} {
			if v, ok := floatValOK(m, pk); ok {
				usedPct = v
				has = true
				break
			}
		}
		if !has {
			u, ok1 := floatValOK(m, "used")
			l, ok2 := floatValOK(m, "limit")
			if ok1 && ok2 && l > 0 {
				usedPct = (u / l) * 100
				has = true
			}
		}
		if !has {
			return nil
		}
		var resets *time.Time
		if sec, ok := floatValOK(m, "resetInSec"); ok && sec > 0 {
			t := now.Add(time.Duration(sec) * time.Second)
			resets = &t
		} else {
			for _, rk := range []string{"resetsAt", "resetAt", "reset_at", "resets_at"} {
				if t := parseFlexTime(m[rk]); t != nil {
					resets = t
					break
				}
			}
		}
		b := makeBucketFromUsed(id, "", label, win, mins, usedPct, resets, "")
		return &b
	}

	var out []apitypes.QuotaBucket
	if b := parseWin("rolling", "opencode-5h", "5h Limit", apitypes.QuotaWindow5h, 300); b != nil {
		out = append(out, *b)
	}
	if b := parseWin("weekly", "opencode-weekly", "Weekly Limit", apitypes.QuotaWindowWeekly, 10080); b != nil {
		out = append(out, *b)
	}
	if b := parseWin("monthly", "opencode-monthly", "Monthly Limit", apitypes.QuotaWindowMonthly, 43200); b != nil {
		out = append(out, *b)
	}
	return out
}

// ==================== 11. Kimi Code ====================

type KimiQuotaProvider struct {
	apiEndpoint     string
	profileEndpoint string
}

func (p *KimiQuotaProvider) Agent() string { return "kimi" }

func (p *KimiQuotaProvider) fetchProfile(ctx context.Context, env QuotaFetchEnv, usageEndpoint, token string) (email, nickname, userID, planTier string) {
	endpoint := p.profileEndpoint
	if endpoint == "" {
		if p.apiEndpoint != "" {
			return "", "", "", ""
		}
		if strings.HasSuffix(usageEndpoint, "/usages") {
			endpoint = strings.TrimSuffix(usageEndpoint, "/usages") + "/me"
		} else {
			endpoint = "https://api.kimi.com/coding/v1/me"
		}
	}
	pctx, cancel := context.WithTimeout(ctx, 5*time.Second)
	defer cancel()
	code, body, _, err := httpDoJSON(pctx, env.httpClient(), http.MethodGet, endpoint, map[string]string{
		"Authorization": "Bearer " + token,
		"Accept":        "application/json",
	}, nil)
	if err != nil || code != 200 {
		return "", "", "", ""
	}
	var doc map[string]interface{}
	if json.Unmarshal(body, &doc) != nil {
		return "", "", "", ""
	}
	node := mapField(doc, "user")
	if node == nil {
		node = doc
	}
	email = firstNonEmpty(strField(node, "email"), strField(doc, "email"))
	nickname = firstNonEmpty(strField(node, "nickname"), strField(doc, "nickname"), strField(node, "name"))
	userID = firstNonEmpty(idStringField(node, "user_id", "userId", "id"), idStringField(doc, "user_id", "userId", "id"))
	planTier = firstNonEmpty(strField(node, "user_level_name"), strField(doc, "user_level_name"))
	return email, nickname, userID, planTier
}

func (p *KimiQuotaProvider) Fetch(ctx context.Context, env QuotaFetchEnv) QuotaFetchResult {
	now := env.now()
	token, src, localEmail, localUserID, expired := p.resolveToken(env, now)
	if expired {
		accKey, accLabel := resolveQuotaAccount("kimi", localEmail, "", localUserID, token)
		return QuotaFetchResult{
			Snapshot: apitypes.AgentQuotaSnapshot{
				Agent: "kimi", AccountKey: accKey, AccountLabel: accLabel, Source: "cli",
				Status: apitypes.QuotaStatusAuthExpired, ErrorReason: "Kimi CLI 登录已过期，请运行 kimi 续期", CapturedAt: now,
			},
			Diagnostic: apitypes.QuotaDiagnostic{Agent: "kimi", Installed: true, LoggedIn: false, Source: "cli", Status: "auth_expired", Message: "Kimi 本地访问令牌已过期"},
			Reportable: true,
		}
	}
	if token == "" {
		return QuotaFetchResult{
			Diagnostic: apitypes.QuotaDiagnostic{Agent: "kimi", Installed: false, LoggedIn: false, Status: "not_logged_in", Message: "未检测到 Kimi Code 凭证"},
		}
	}
	endpoint := p.apiEndpoint
	if endpoint == "" {
		if base := strings.TrimSpace(env.getenv("KIMI_CODE_BASE_URL")); base != "" && src == "api" {
			if safe, err := ensureHTTPSOnly(base, false); err == nil {
				endpoint = strings.TrimRight(safe, "/") + "/usages"
			}
		}
		if endpoint == "" {
			endpoint = "https://api.kimi.com/coding/v1/usages"
		}
	}
	code, body, hdr, err := httpDoJSON(ctx, env.httpClient(), http.MethodGet, endpoint, map[string]string{
		"Authorization": "Bearer " + token,
		"Accept":        "application/json",
	}, nil)
	if err != nil {
		return QuotaFetchResult{
			Diagnostic: apitypes.QuotaDiagnostic{Agent: "kimi", Installed: true, LoggedIn: true, Source: src, Status: "error", Message: "请求 Kimi Code 额度失败"},
		}
	}
	if code == 401 || code == 403 {
		accKey, accLabel := resolveQuotaAccount("kimi", localEmail, "", localUserID, token)
		return QuotaFetchResult{
			Snapshot: apitypes.AgentQuotaSnapshot{
				Agent: "kimi", AccountKey: accKey, AccountLabel: accLabel, Source: src,
				Status: apitypes.QuotaStatusAuthExpired, ErrorReason: "Kimi Code 凭证无效或已过期", CapturedAt: now,
			},
			Diagnostic: apitypes.QuotaDiagnostic{Agent: "kimi", Installed: true, LoggedIn: false, Source: src, Status: "auth_expired", Message: "Kimi 鉴权失败"},
			Reportable: true,
		}
	}
	if code == 429 {
		return QuotaFetchResult{
			Diagnostic: apitypes.QuotaDiagnostic{Agent: "kimi", Installed: true, LoggedIn: true, Source: src, Status: "rate_limited", Message: "Kimi 接口限流"},
			RetryAfter: parseRetryAfter(hdr.Get("Retry-After"), now),
		}
	}
	if code != 200 {
		return QuotaFetchResult{
			Diagnostic: apitypes.QuotaDiagnostic{Agent: "kimi", Installed: true, LoggedIn: true, Source: src, Status: "error", Message: fmt.Sprintf("Kimi 接口返回 %d", code)},
		}
	}
	buckets, plan := parseKimiUsageJSON(body)
	if len(buckets) == 0 {
		return QuotaFetchResult{
			Diagnostic: apitypes.QuotaDiagnostic{Agent: "kimi", Installed: true, LoggedIn: true, Source: src, Status: "unavailable", Message: "未返回 Kimi 限额数据"},
		}
	}
	usageEmail, usageUserID := extractGenericJSONIdentity(body)
	email := firstNonEmpty(localEmail, usageEmail)
	userID := firstNonEmpty(usageUserID, localUserID)
	nickname := ""
	if email == "" {
		profEmail, profNick, profID, profPlan := p.fetchProfile(ctx, env, endpoint, token)
		email = firstNonEmpty(email, profEmail)
		nickname = profNick
		userID = firstNonEmpty(profID, userID)
		if plan == "" {
			plan = profPlan
		}
	}
	accKey, accLabel := resolveQuotaAccountWithLabel("kimi", email, "", userID, nickname, token)
	return QuotaFetchResult{
		Snapshot: apitypes.AgentQuotaSnapshot{
			Agent:        "kimi",
			AccountKey:   accKey,
			AccountLabel: accLabel,
			PlanTier:     firstNonEmpty(plan, "Kimi Code"),
			Source:       src,
			Status:       apitypes.QuotaStatusOK,
			Buckets:      buckets,
			CapturedAt:   now,
		},
		Diagnostic: apitypes.QuotaDiagnostic{Agent: "kimi", Installed: true, LoggedIn: true, Source: src, Status: "ok"},
		Reportable: true,
	}
}

func (p *KimiQuotaProvider) resolveToken(env QuotaFetchEnv, now time.Time) (token, src, email, userID string, expired bool) {
	if v := strings.TrimSpace(env.getenv("KIMI_CODE_API_KEY")); v != "" {
		return v, "api", extractJWTEmail(v), extractJWTSubject(v), false
	}
	homeDir := strings.TrimSpace(env.getenv("KIMI_CODE_HOME"))
	if homeDir == "" {
		homeDir = filepath.Join(env.home(), ".kimi-code")
	}
	raw, err := os.ReadFile(filepath.Join(homeDir, "credentials", "kimi-code.json"))
	if err != nil {
		return "", "", "", "", false
	}
	var doc map[string]interface{}
	if json.Unmarshal(raw, &doc) != nil {
		return "", "", "", "", false
	}
	tok := firstNonEmpty(strField(doc, "access_token"), strField(doc, "accessToken"))
	if tok == "" {
		return "", "", "", "", false
	}
	email = firstNonEmpty(strField(doc, "email"), extractJWTEmail(tok))
	userID = firstNonEmpty(idStringField(doc, "user_id", "userId", "sub"), extractJWTSubject(tok))
	// 只读不刷新，预留 60s 安全边界防止发失效短令牌。
	for _, k := range []string{"expires_at", "expiresAt"} {
		if exp := parseFlexTime(doc[k]); exp != nil && exp.Before(now.Add(60*time.Second)) {
			return tok, "cli", email, userID, true
		}
	}
	return tok, "cli", email, userID, false
}

func parseKimiUsageJSON(raw []byte) ([]apitypes.QuotaBucket, string) {
	var doc map[string]interface{}
	if json.Unmarshal(raw, &doc) != nil {
		return nil, ""
	}
	userObj := mapField(doc, "user")
	plan := firstNonEmpty(
		strField(doc, "membership"),
		strField(mapField(doc, "membership"), "level"),
		strField(mapField(userObj, "membership"), "name"),
		strField(mapField(userObj, "membership"), "level"),
		strField(doc, "planName"),
	)
	var buckets []apitypes.QuotaBucket

	// 1) 5h 速率限制 limits[]
	if limits, ok := doc["limits"].([]interface{}); ok {
		for idx, item := range limits {
			lm, ok := item.(map[string]interface{})
			if !ok {
				continue
			}
			winObj := mapField(lm, "window")
			det := mapField(lm, "detail")
			if det == nil {
				continue
			}
			lim, okL := floatValOK(det, "limit")
			used, okU := floatValOK(det, "used")
			rem, okR := floatValOK(det, "remaining")
			if okL && lim > 0 {
				if !okU && okR {
					used = maxFloat(0, lim-rem)
				}
				dur := int(int64Field(winObj, "duration"))
				if dur <= 0 {
					dur = 300
				}
				win, label := classifyWindowByMinutes(dur)
				resets := parseFlexTime(det["resetTime"])
				b := makeBucketFromUsed(fmt.Sprintf("kimi-limit-%d", idx), "", label, win, dur, (used/lim)*100, resets, "")
				b.UsedValue = floatPtrVal(used)
				b.LimitValue = floatPtrVal(lim)
				b.Unit = "requests"
				buckets = append(buckets, b)
			}
		}
	}

	// 2) 周额度 usage
	if u := mapField(doc, "usage"); u != nil {
		lim, okL := floatValOK(u, "limit")
		used, okU := floatValOK(u, "used")
		rem, okR := floatValOK(u, "remaining")
		if okL && lim > 0 {
			if !okU && okR {
				used = maxFloat(0, lim-rem)
			}
			resets := parseFlexTime(u["resetTime"])
			b := makeBucketFromUsed("kimi-weekly", "", "Weekly Limit", apitypes.QuotaWindowWeekly, 10080, (used/lim)*100, resets, "")
			b.UsedValue = floatPtrVal(used)
			b.LimitValue = floatPtrVal(lim)
			b.Unit = "requests"
			buckets = append(buckets, b)
		}
	}
	return buckets, plan
}

// ==================== 12. Factory Droid ====================

type DroidQuotaProvider struct {
	apiEndpoint     string
	profileEndpoint string
}

func (p *DroidQuotaProvider) Agent() string { return "droid" }

func (p *DroidQuotaProvider) fetchProfile(ctx context.Context, env QuotaFetchEnv, token string) (email, userID string) {
	endpoint := p.profileEndpoint
	if endpoint == "" {
		if p.apiEndpoint != "" {
			return "", ""
		}
		endpoint = "https://api.factory.ai/api/app/auth/me"
	}
	pctx, cancel := context.WithTimeout(ctx, 4*time.Second)
	defer cancel()
	code, body, _, err := httpDoJSON(pctx, env.httpClient(), http.MethodGet, endpoint, map[string]string{
		"Authorization":    "Bearer " + token,
		"Accept":           "application/json",
		"Origin":           "https://app.factory.ai",
		"Referer":          "https://app.factory.ai/",
		"x-factory-client": "web-app",
	}, nil)
	if err != nil || code != 200 {
		return "", ""
	}
	return extractGenericJSONIdentity(body)
}

func (p *DroidQuotaProvider) Fetch(ctx context.Context, env QuotaFetchEnv) QuotaFetchResult {
	now := env.now()
	apiKey, localEmail, localUserID := p.resolveCredentials(env)
	if apiKey == "" {
		return QuotaFetchResult{
			Diagnostic: apitypes.QuotaDiagnostic{Agent: "droid", Installed: false, LoggedIn: false, Status: "not_logged_in", Message: "未检测到 Factory Droid API Key"},
		}
	}
	endpoint := p.apiEndpoint
	if endpoint == "" {
		endpoint = "https://api.factory.ai/api/billing/limits"
	}
	code, body, hdr, err := httpDoJSON(ctx, env.httpClient(), http.MethodGet, endpoint, map[string]string{
		"Authorization":    "Bearer " + apiKey,
		"Accept":           "application/json",
		"Origin":           "https://app.factory.ai",
		"Referer":          "https://app.factory.ai/",
		"x-factory-client": "web-app",
	}, nil)
	if err != nil {
		return QuotaFetchResult{
			Diagnostic: apitypes.QuotaDiagnostic{Agent: "droid", Installed: true, LoggedIn: true, Source: "api", Status: "error", Message: "请求 Factory Droid 额度失败"},
		}
	}
	if code == 401 || code == 403 {
		accKey, accLabel := resolveQuotaAccount("droid", localEmail, "", localUserID, apiKey)
		return QuotaFetchResult{
			Snapshot: apitypes.AgentQuotaSnapshot{
				Agent: "droid", AccountKey: accKey, AccountLabel: accLabel, Source: "api",
				Status: apitypes.QuotaStatusAuthExpired, ErrorReason: "Factory API Key 无效或已失效", CapturedAt: now,
			},
			Diagnostic: apitypes.QuotaDiagnostic{Agent: "droid", Installed: true, LoggedIn: false, Source: "api", Status: "auth_expired", Message: "Droid 鉴权失败"},
			Reportable: true,
		}
	}
	if code == 429 {
		return QuotaFetchResult{
			Diagnostic: apitypes.QuotaDiagnostic{Agent: "droid", Installed: true, LoggedIn: true, Source: "api", Status: "rate_limited", Message: "Droid 接口限流"},
			RetryAfter: parseRetryAfter(hdr.Get("Retry-After"), now),
		}
	}
	if code != 200 {
		return QuotaFetchResult{
			Diagnostic: apitypes.QuotaDiagnostic{Agent: "droid", Installed: true, LoggedIn: true, Source: "api", Status: "error", Message: fmt.Sprintf("Droid 接口返回 %d", code)},
		}
	}
	buckets, plan := parseDroidBillingJSON(body)
	if len(buckets) == 0 {
		return QuotaFetchResult{
			Diagnostic: apitypes.QuotaDiagnostic{Agent: "droid", Installed: true, LoggedIn: true, Source: "api", Status: "unavailable", Message: "未返回 Droid 限额窗口"},
		}
	}
	respEmail, respID := extractGenericJSONIdentity(body)
	email := firstNonEmpty(localEmail, respEmail)
	userID := firstNonEmpty(localUserID, respID)
	if email == "" {
		profEmail, profID := p.fetchProfile(ctx, env, apiKey)
		email = firstNonEmpty(email, profEmail)
		userID = firstNonEmpty(profID, userID)
	}
	accKey, accLabel := resolveQuotaAccount("droid", email, "", userID, apiKey)
	return QuotaFetchResult{
		Snapshot: apitypes.AgentQuotaSnapshot{
			Agent:        "droid",
			AccountKey:   accKey,
			AccountLabel: accLabel,
			PlanTier:     firstNonEmpty(plan, "Factory"),
			Source:       "api",
			Status:       apitypes.QuotaStatusOK,
			Buckets:      buckets,
			CapturedAt:   now,
		},
		Diagnostic: apitypes.QuotaDiagnostic{Agent: "droid", Installed: true, LoggedIn: true, Source: "api", Status: "ok"},
		Reportable: true,
	}
}

func (p *DroidQuotaProvider) resolveCredentials(env QuotaFetchEnv) (apiKey, email, userID string) {
	// 同时尝试读取未加密的本地 ~/.factory/auth.json 获取已登录邮箱或回退令牌。
	var authTok string
	if raw, err := os.ReadFile(filepath.Join(env.home(), ".factory", "auth.json")); err == nil {
		var doc map[string]interface{}
		if json.Unmarshal(raw, &doc) == nil {
			authTok = firstNonEmpty(strField(doc, "access_token"), strField(doc, "accessToken"))
			usr := mapField(doc, "user")
			email = firstNonEmpty(strField(usr, "email"), strField(doc, "email"), extractJWTEmail(authTok))
			userID = firstNonEmpty(
				idStringField(usr, "id", "userId"),
				idStringField(doc, "active_organization_id", "organization_id", "org_id"),
				extractJWTSubject(authTok),
			)
		}
	}
	apiKey = p.resolveAPIKey(env)
	if apiKey == "" {
		apiKey = authTok
	}
	if apiKey != "" {
		email = firstNonEmpty(email, extractJWTEmail(apiKey))
		userID = firstNonEmpty(userID, extractJWTSubject(apiKey))
	}
	return apiKey, email, userID
}

func (p *DroidQuotaProvider) resolveAPIKey(env QuotaFetchEnv) string {
	if v := strings.TrimSpace(env.getenv("FACTORY_API_KEY")); v != "" {
		return v
	}
	f, err := os.Open(filepath.Join(env.home(), ".factory", ".env"))
	if err != nil {
		return ""
	}
	defer f.Close()
	sc := bufio.NewScanner(f)
	for sc.Scan() {
		line := strings.TrimSpace(sc.Text())
		if line == "" || strings.HasPrefix(line, "#") {
			continue
		}
		line = strings.TrimPrefix(line, "export ")
		if strings.HasPrefix(line, "FACTORY_API_KEY=") {
			val := strings.TrimSpace(strings.TrimPrefix(line, "FACTORY_API_KEY="))
			val = strings.Trim(val, `"'`)
			if val != "" {
				return val
			}
		}
	}
	return ""
}

func parseDroidBillingJSON(raw []byte) ([]apitypes.QuotaBucket, string) {
	var doc map[string]interface{}
	if json.Unmarshal(raw, &doc) != nil {
		return nil, ""
	}
	plan := firstNonEmpty(strField(doc, "plan"), strField(doc, "planName"), strField(doc, "tier"))
	var buckets []apitypes.QuotaBucket
	for _, spec := range []struct {
		keys  []string
		id    string
		label string
		win   string
		mins  int
	}{
		{[]string{"fiveHour", "five_hour", "session"}, "droid-5h", "5h Limit", apitypes.QuotaWindow5h, 300},
		{[]string{"weekly", "sevenDay", "seven_day"}, "droid-weekly", "Weekly Limit", apitypes.QuotaWindowWeekly, 10080},
		{[]string{"monthly", "billingPeriod"}, "droid-monthly", "Monthly Limit", apitypes.QuotaWindowMonthly, 43200},
	} {
		var wm map[string]interface{}
		for _, k := range spec.keys {
			if m := mapField(doc, k); m != nil {
				wm = m
				break
			}
		}
		if wm == nil {
			continue
		}
		usedPct, has := floatValOK(wm, "usedPercent")
		if !has {
			usedPct, has = floatValOK(wm, "percentUsed")
		}
		if !has {
			u, ok1 := floatValOK(wm, "used")
			l, ok2 := floatValOK(wm, "limit")
			if ok1 && ok2 && l > 0 {
				usedPct = (u / l) * 100
				has = true
			}
		}
		if !has {
			continue
		}
		resets := parseFlexTime(wm["resetsAt"])
		if resets == nil {
			resets = parseFlexTime(wm["resetAt"])
		}
		buckets = append(buckets, makeBucketFromUsed(spec.id, "", spec.label, spec.win, spec.mins, usedPct, resets, ""))
	}
	return buckets, plan
}

// ==================== 13. Hermes (Nous Portal) ====================

type HermesQuotaProvider struct {
	apiEndpoint string
}

func (p *HermesQuotaProvider) Agent() string { return "hermes" }

func (p *HermesQuotaProvider) Fetch(ctx context.Context, env QuotaFetchEnv) QuotaFetchResult {
	now := env.now()
	token, portalBase, localEmail, localUserID, expired := p.resolveToken(env, now)
	if expired {
		accKey, accLabel := resolveQuotaAccount("hermes", localEmail, "", localUserID, token)
		return QuotaFetchResult{
			Snapshot: apitypes.AgentQuotaSnapshot{
				Agent: "hermes", AccountKey: accKey, AccountLabel: accLabel, Source: "oauth",
				Status: apitypes.QuotaStatusAuthExpired, ErrorReason: "Hermes 登录令牌已过期，请运行 hermes 刷新", CapturedAt: now,
			},
			Diagnostic: apitypes.QuotaDiagnostic{Agent: "hermes", Installed: true, LoggedIn: false, Source: "oauth", Status: "auth_expired", Message: "Nous Portal 令牌已过期"},
			Reportable: true,
		}
	}
	if token == "" {
		return QuotaFetchResult{
			Diagnostic: apitypes.QuotaDiagnostic{Agent: "hermes", Installed: false, LoggedIn: false, Status: "not_logged_in", Message: "未检测到 Hermes / Nous Portal 登录凭证"},
		}
	}
	endpoint := p.apiEndpoint
	if endpoint == "" {
		base := "https://portal.nousresearch.com"
		if ov := firstNonEmpty(env.getenv("NOUS_PORTAL_BASE_URL"), env.getenv("HERMES_PORTAL_BASE_URL")); ov != "" {
			if safe, err := ensureHTTPSOnly(ov, false); err == nil {
				base = strings.TrimRight(safe, "/")
			}
		} else if portalBase != "" {
			if u, err := url.Parse(portalBase); err == nil && strings.EqualFold(u.Scheme, "https") {
				h := strings.ToLower(u.Hostname())
				if h == "nousresearch.com" || strings.HasSuffix(h, ".nousresearch.com") {
					base = strings.TrimRight(portalBase, "/")
				}
			}
		}
		endpoint = base + "/api/oauth/account"
	}

	code, body, hdr, err := httpDoJSON(ctx, env.httpClient(), http.MethodGet, endpoint, map[string]string{
		"Authorization": "Bearer " + token,
		"Accept":        "application/json",
	}, nil)
	if err != nil {
		return QuotaFetchResult{
			Diagnostic: apitypes.QuotaDiagnostic{Agent: "hermes", Installed: true, LoggedIn: true, Source: "oauth", Status: "error", Message: "请求 Nous Portal 额度失败"},
		}
	}
	if code == 401 || code == 403 {
		accKey, accLabel := resolveQuotaAccount("hermes", localEmail, "", localUserID, token)
		return QuotaFetchResult{
			Snapshot: apitypes.AgentQuotaSnapshot{
				Agent: "hermes", AccountKey: accKey, AccountLabel: accLabel, Source: "oauth",
				Status: apitypes.QuotaStatusAuthExpired, ErrorReason: "Nous Portal 令牌已过期，请运行 hermes 刷新", CapturedAt: now,
			},
			Diagnostic: apitypes.QuotaDiagnostic{Agent: "hermes", Installed: true, LoggedIn: false, Source: "oauth", Status: "auth_expired", Message: "Nous Portal 鉴权失败"},
			Reportable: true,
		}
	}
	if code == 429 {
		return QuotaFetchResult{
			Diagnostic: apitypes.QuotaDiagnostic{Agent: "hermes", Installed: true, LoggedIn: true, Source: "oauth", Status: "rate_limited", Message: "Nous Portal 限流"},
			RetryAfter: parseRetryAfter(hdr.Get("Retry-After"), now),
		}
	}
	if code != 200 {
		return QuotaFetchResult{
			Diagnostic: apitypes.QuotaDiagnostic{Agent: "hermes", Installed: true, LoggedIn: true, Source: "oauth", Status: "error", Message: fmt.Sprintf("Nous Portal 返回 %d", code)},
		}
	}
	snap, ok := parseHermesAccountJSON(body, now)
	if !ok {
		return QuotaFetchResult{
			Diagnostic: apitypes.QuotaDiagnostic{Agent: "hermes", Installed: true, LoggedIn: true, Source: "oauth", Status: "unavailable", Message: "未返回 Nous Portal 额度数据"},
		}
	}
	if snap.AccountKey == "" || snap.AccountKey == "default" {
		snap.AccountKey, snap.AccountLabel = resolveQuotaAccount("hermes", localEmail, "", localUserID, token)
	}
	return QuotaFetchResult{
		Snapshot:   snap,
		Diagnostic: apitypes.QuotaDiagnostic{Agent: "hermes", Installed: true, LoggedIn: true, Source: "oauth", Status: "ok"},
		Reportable: true,
	}
}

func (p *HermesQuotaProvider) resolveToken(env QuotaFetchEnv, now time.Time) (token, portalBase, email, userID string, expired bool) {
	if v := strings.TrimSpace(env.getenv("NOUS_PORTAL_ACCESS_TOKEN")); v != "" {
		return v, "", extractJWTEmail(v), extractJWTSubject(v), false
	}
	var cands []string
	if hh := strings.TrimSpace(env.getenv("HERMES_HOME")); hh != "" {
		cands = []string{filepath.Join(hh, "auth.json")}
	} else {
		h := env.home()
		cands = []string{
			filepath.Join(h, ".hermes", "auth.json"),
			filepath.Join(h, ".hermes", "shared", "nous_auth.json"),
		}
	}
	for _, cp := range cands {
		raw, err := os.ReadFile(cp)
		if err != nil {
			continue
		}
		var doc map[string]interface{}
		if json.Unmarshal(raw, &doc) != nil {
			continue
		}
		node := doc
		if n := mapField(doc, "nous"); n != nil {
			node = n
		}
		tok := firstNonEmpty(strField(node, "access_token"), strField(node, "accessToken"))
		if tok == "" {
			continue
		}
		pBase := strField(node, "portal_base_url")
		email = firstNonEmpty(strField(node, "email"), extractJWTEmail(tok))
		userID = firstNonEmpty(idStringField(node, "user_id", "userId", "sub"), extractJWTSubject(tok))
		for _, ek := range []string{"expires_at", "expiresAt"} {
			if exp := parseFlexTime(node[ek]); exp != nil && exp.Before(now) {
				return tok, pBase, email, userID, true
			}
		}
		return tok, pBase, email, userID, false
	}
	return "", "", "", "", false
}

func parseHermesAccountJSON(raw []byte, now time.Time) (apitypes.AgentQuotaSnapshot, bool) {
	var doc map[string]interface{}
	if json.Unmarshal(raw, &doc) != nil {
		return apitypes.AgentQuotaSnapshot{}, false
	}
	sub := mapField(doc, "subscription")
	var buckets []apitypes.QuotaBucket
	plan := strField(sub, "plan")
	if sub != nil {
		grant, okG := floatValOK(sub, "monthly_credits")
		rem, okR := floatValOK(sub, "credits_remaining")
		if okG && okR && grant > 0 {
			resets := parseFlexTime(sub["current_period_end"])
			b := makeBucketFromRemaining("hermes-monthly", "", "Monthly Credits", apitypes.QuotaWindowMonthly, 43200, (rem/grant)*100, resets, "")
			b.UsedValue = floatPtrVal(maxFloat(0, grant-rem))
			b.LimitValue = floatPtrVal(grant)
			b.Unit = "USD"
			buckets = append(buckets, b)
		}
	}
	if topup, ok := floatValOK(doc, "purchased_credits_remaining"); ok && topup > 0 && len(buckets) == 0 {
		buckets = append(buckets, apitypes.QuotaBucket{
			ID: "hermes-topup", Label: "Top-up Credits", Window: apitypes.QuotaWindowCredits,
			LimitValue: floatPtrVal(topup), Unit: "USD", ResetText: fmt.Sprintf("$%.2f remaining", topup),
		})
	}
	if len(buckets) == 0 {
		return apitypes.AgentQuotaSnapshot{}, false
	}
	usr := mapField(doc, "user")
	email := firstNonEmpty(strField(usr, "email"), strField(doc, "email"))
	username := strField(usr, "username")
	displayName := strField(usr, "name")
	userID := firstNonEmpty(idStringField(usr, "id", "user_id", "userId"), idStringField(doc, "user_id", "userId"))
	accKey, accLabel := resolveQuotaAccountWithLabel("hermes", email, username, userID, displayName, "")
	return apitypes.AgentQuotaSnapshot{
		Agent:        "hermes",
		AccountKey:   accKey,
		AccountLabel: accLabel,
		PlanTier:     firstNonEmpty(plan, "Nous Portal"),
		Source:       "oauth",
		Status:       apitypes.QuotaStatusOK,
		Buckets:      buckets,
		CapturedAt:   now,
	}, true
}

// ==================== 14. ZCode (Z.ai / GLM Coding Plan) ====================

type ZCodeQuotaProvider struct {
	apiEndpoint string
}

func (p *ZCodeQuotaProvider) Agent() string { return "zcode" }

func (p *ZCodeQuotaProvider) Fetch(ctx context.Context, env QuotaFetchEnv) QuotaFetchResult {
	now := env.now()
	apiKey, isCN := p.resolveAPIKey(env)
	if apiKey == "" {
		return QuotaFetchResult{
			Diagnostic: apitypes.QuotaDiagnostic{Agent: "zcode", Installed: false, LoggedIn: false, Status: "not_logged_in", Message: "未检测到 Z.ai / 智谱 Coding Plan 密钥"},
		}
	}
	endpoint := p.apiEndpoint
	if endpoint == "" {
		if ov := strings.TrimSpace(env.getenv("Z_AI_QUOTA_URL")); ov != "" {
			if safe, err := ensureHTTPSOnly(ov, false); err == nil {
				endpoint = safe
			}
		}
		if endpoint == "" {
			if isCN {
				endpoint = "https://open.bigmodel.cn/api/monitor/usage/quota/limit"
			} else {
				endpoint = "https://api.z.ai/api/monitor/usage/quota/limit"
			}
		}
	}

	code, body, hdr, err := httpDoJSON(ctx, env.httpClient(), http.MethodGet, endpoint, map[string]string{
		"Authorization": "Bearer " + apiKey,
		"Accept":        "application/json",
	}, nil)
	if err != nil {
		return QuotaFetchResult{
			Diagnostic: apitypes.QuotaDiagnostic{Agent: "zcode", Installed: true, LoggedIn: true, Source: "api", Status: "error", Message: "请求 Z.ai 额度接口失败"},
		}
	}
	if code == 401 || code == 403 {
		accKey, accLabel := resolveQuotaAccount("zcode", "", "", "", apiKey)
		return QuotaFetchResult{
			Snapshot: apitypes.AgentQuotaSnapshot{
				Agent: "zcode", AccountKey: accKey, AccountLabel: accLabel, Source: "api",
				Status: apitypes.QuotaStatusAuthExpired, ErrorReason: "Z.ai / 智谱密钥无效或已失效", CapturedAt: now,
			},
			Diagnostic: apitypes.QuotaDiagnostic{Agent: "zcode", Installed: true, LoggedIn: false, Source: "api", Status: "auth_expired", Message: "Z.ai 鉴权失败"},
			Reportable: true,
		}
	}
	if code == 429 {
		return QuotaFetchResult{
			Diagnostic: apitypes.QuotaDiagnostic{Agent: "zcode", Installed: true, LoggedIn: true, Source: "api", Status: "rate_limited", Message: "Z.ai 接口限流"},
			RetryAfter: parseRetryAfter(hdr.Get("Retry-After"), now),
		}
	}
	if code != 200 {
		return QuotaFetchResult{
			Diagnostic: apitypes.QuotaDiagnostic{Agent: "zcode", Installed: true, LoggedIn: true, Source: "api", Status: "error", Message: fmt.Sprintf("Z.ai 接口返回 %d", code)},
		}
	}
	buckets, plan := parseZCodeQuotaJSON(body, now)
	if len(buckets) == 0 {
		return QuotaFetchResult{
			Diagnostic: apitypes.QuotaDiagnostic{Agent: "zcode", Installed: true, LoggedIn: true, Source: "api", Status: "unavailable", Message: "未返回 Coding Plan 限额窗口"},
		}
	}
	respEmail, respID := extractGenericJSONIdentity(body)
	accKey, accLabel := resolveQuotaAccount("zcode", respEmail, "", respID, apiKey)
	return QuotaFetchResult{
		Snapshot: apitypes.AgentQuotaSnapshot{
			Agent:        "zcode",
			AccountKey:   accKey,
			AccountLabel: accLabel,
			PlanTier:     firstNonEmpty(plan, "Coding Plan"),
			Source:       "api",
			Status:       apitypes.QuotaStatusOK,
			Buckets:      buckets,
			CapturedAt:   now,
		},
		Diagnostic: apitypes.QuotaDiagnostic{Agent: "zcode", Installed: true, LoggedIn: true, Source: "api", Status: "ok"},
		Reportable: true,
	}
}

func (p *ZCodeQuotaProvider) resolveAPIKey(env QuotaFetchEnv) (key string, isCN bool) {
	if v := strings.TrimSpace(env.getenv("Z_AI_API_KEY")); v != "" {
		host := strings.ToLower(strings.TrimSpace(env.getenv("Z_AI_API_HOST")))
		return v, strings.Contains(host, "bigmodel.cn")
	}
	for _, k := range []string{"BIGMODEL_API_KEY", "ZHIPU_API_KEY", "ZHIPUAI_API_KEY", "GLM_API_KEY"} {
		if v := strings.TrimSpace(env.getenv(k)); v != "" {
			return v, true
		}
	}
	home := env.home()
	for _, rel := range []string{
		filepath.Join(".coding-relay", "glm-api-key"),
		filepath.Join(".config", "bigmodel", "api_key"),
		filepath.Join(".config", "zhipu", "api_key"),
	} {
		if raw, err := os.ReadFile(filepath.Join(home, rel)); err == nil {
			if v := strings.TrimSpace(string(raw)); v != "" {
				return v, true
			}
		}
	}
	return "", false
}

func parseZCodeQuotaJSON(raw []byte, now time.Time) ([]apitypes.QuotaBucket, string) {
	var doc map[string]interface{}
	if json.Unmarshal(raw, &doc) != nil {
		return nil, ""
	}
	data := mapField(doc, "data")
	if data == nil {
		data = doc
	}
	plan := firstNonEmpty(strField(data, "planName"), strField(data, "plan"), strField(data, "packageName"), strField(data, "level"))
	limits, _ := data["limits"].([]interface{})
	var buckets []apitypes.QuotaBucket

	for idx, item := range limits {
		m, ok := item.(map[string]interface{})
		if !ok {
			continue
		}
		typ := strings.ToUpper(strings.TrimSpace(strField(m, "type")))
		if typ != "TOKENS_LIMIT" && typ != "CREDIT_LIMIT" && typ != "TIME_LIMIT" {
			continue
		}
		usedPct, hasPct := floatValOK(m, "percentage")
		limitVal, hasLim := floatValOK(m, "usage")
		currVal, hasCurr := floatValOK(m, "currentValue")
		remVal, hasRem := floatValOK(m, "remaining")
		if hasLim && limitVal > 0 {
			if hasCurr {
				usedPct = (currVal / limitVal) * 100
				hasPct = true
			} else if hasRem {
				usedPct = ((limitVal - remVal) / limitVal) * 100
				hasPct = true
			}
		}
		if !hasPct {
			continue
		}
		unitCode := int(int64Field(m, "unit"))
		num := int(int64Field(m, "number"))
		mins := 0
		switch unitCode {
		case 1: // days
			mins = num * 1440
		case 3: // hours
			mins = num * 60
		case 5: // minutes
			mins = num
		case 6: // weeks
			mins = num * 10080
		}
		win, label := classifyWindowByMinutes(mins)
		if typ == "TIME_LIMIT" {
			label = "MCP Limit"
		}
		resets := parseFlexTime(m["nextResetTime"])
		if win == apitypes.QuotaWindow5h && resets != nil && resets.Sub(now) > (5*time.Hour+time.Minute) {
			resets = nil
		}
		b := makeBucketFromUsed(fmt.Sprintf("zcode-%s-%d", strings.ToLower(typ), idx), "", label, win, mins, usedPct, resets, "")
		if hasLim && limitVal > 0 {
			b.LimitValue = floatPtrVal(limitVal)
			if hasCurr {
				b.UsedValue = floatPtrVal(currVal)
			}
		}
		buckets = append(buckets, b)
	}
	return buckets, plan
}

// ==================== 15. Gemini CLI ====================

type GeminiQuotaProvider struct {
	loadCodeAssistURL string
	retrieveQuotaURL  string
}

func (p *GeminiQuotaProvider) Agent() string { return "gemini" }

func (p *GeminiQuotaProvider) Fetch(ctx context.Context, env QuotaFetchEnv) QuotaFetchResult {
	now := env.now()
	credsPath := filepath.Join(env.home(), ".gemini", "oauth_creds.json")
	token, email, expired, found := readGeminiOAuthCreds(credsPath, now)
	if !found {
		return QuotaFetchResult{
			Diagnostic: apitypes.QuotaDiagnostic{Agent: "gemini", Installed: false, LoggedIn: false, Status: "not_logged_in", Message: "未检测到 Gemini CLI OAuth 凭证"},
		}
	}
	if expired {
		accKey, accLabel := resolveQuotaAccount("gemini", email, "", "", token)
		return QuotaFetchResult{
			Snapshot: apitypes.AgentQuotaSnapshot{
				Agent: "gemini", AccountKey: accKey, AccountLabel: accLabel,
				Source: "oauth", Status: apitypes.QuotaStatusAuthExpired, ErrorReason: "Gemini CLI 登录已过期，请运行 gemini 刷新", CapturedAt: now,
			},
			Diagnostic: apitypes.QuotaDiagnostic{Agent: "gemini", Installed: true, LoggedIn: false, Source: "oauth", Status: "auth_expired", Message: "Gemini OAuth 令牌已过期"},
			Reportable: true,
		}
	}

	headers := map[string]string{
		"Authorization": "Bearer " + token,
		"Content-Type":  "application/json",
		"Accept":        "application/json",
	}
	loadURL := p.loadCodeAssistURL
	if loadURL == "" {
		loadURL = "https://cloudcode-pa.googleapis.com/v1internal:loadCodeAssist"
	}
	project := ""
	planTier := ""
	unsupportedClient := false

	if code, body, _, err := httpDoJSON(ctx, env.httpClient(), http.MethodPost, loadURL, headers, []byte(`{"metadata":{"ideType":"GEMINI_CLI","pluginType":"GEMINI"}}`)); err == nil && code == 200 {
		var ldoc map[string]interface{}
		if json.Unmarshal(body, &ldoc) == nil {
			project = strings.TrimSpace(strField(ldoc, "cloudaicompanionProject"))
			if paid := mapField(ldoc, "paidTier"); paid != nil {
				planTier = strings.TrimSpace(strField(paid, "name"))
			}
			if planTier == "" {
				if ct := mapField(ldoc, "currentTier"); ct != nil {
					planTier = strings.TrimSpace(strField(ct, "name"))
				}
			}
			if planTier == "" {
				if inelig, ok := ldoc["ineligibleTiers"].([]interface{}); ok {
					for _, it := range inelig {
						if im, ok := it.(map[string]interface{}); ok && strings.EqualFold(strField(im, "reasonCode"), "UNSUPPORTED_CLIENT") {
							unsupportedClient = true
						}
					}
				}
			}
		}
	}

	quotaURL := p.retrieveQuotaURL
	if quotaURL == "" {
		quotaURL = "https://cloudcode-pa.googleapis.com/v1internal:retrieveUserQuota"
	}
	qReq := []byte(`{}`)
	if project != "" {
		qReq, _ = json.Marshal(map[string]string{"project": project})
	}
	code, body, hdr, err := httpDoJSON(ctx, env.httpClient(), http.MethodPost, quotaURL, headers, qReq)
	if err != nil {
		return QuotaFetchResult{
			Diagnostic: apitypes.QuotaDiagnostic{Agent: "gemini", Installed: true, LoggedIn: true, Source: "oauth", Status: "error", Message: "请求 Gemini 额度接口失败"},
		}
	}
	if code == 401 {
		accKey, accLabel := resolveQuotaAccount("gemini", email, "", project, token)
		return QuotaFetchResult{
			Snapshot: apitypes.AgentQuotaSnapshot{
				Agent: "gemini", AccountKey: accKey, AccountLabel: accLabel,
				Source: "oauth", Status: apitypes.QuotaStatusAuthExpired, ErrorReason: "Gemini CLI 登录已失效", CapturedAt: now,
			},
			Diagnostic: apitypes.QuotaDiagnostic{Agent: "gemini", Installed: true, LoggedIn: false, Source: "oauth", Status: "auth_expired", Message: "Gemini 鉴权失败"},
			Reportable: true,
		}
	}
	if code == 403 && unsupportedClient {
		return QuotaFetchResult{
			Diagnostic: apitypes.QuotaDiagnostic{Agent: "gemini", Installed: true, LoggedIn: true, Source: "oauth", Status: "unavailable", Message: "个人版 Gemini CLI OAuth 额度已迁移至 Antigravity"},
		}
	}
	if code == 429 {
		return QuotaFetchResult{
			Diagnostic: apitypes.QuotaDiagnostic{Agent: "gemini", Installed: true, LoggedIn: true, Source: "oauth", Status: "rate_limited", Message: "Gemini 接口限流"},
			RetryAfter: parseRetryAfter(hdr.Get("Retry-After"), now),
		}
	}
	if code != 200 {
		return QuotaFetchResult{
			Diagnostic: apitypes.QuotaDiagnostic{Agent: "gemini", Installed: true, LoggedIn: true, Source: "oauth", Status: "error", Message: fmt.Sprintf("Gemini 接口返回 %d", code)},
		}
	}

	buckets := parseGeminiQuotaJSON(body)
	if len(buckets) == 0 {
		return QuotaFetchResult{
			Diagnostic: apitypes.QuotaDiagnostic{Agent: "gemini", Installed: true, LoggedIn: true, Source: "oauth", Status: "unavailable", Message: "未返回 Gemini 额度桶"},
		}
	}
	accKey, accLabel := resolveQuotaAccount("gemini", email, "", project, token)
	return QuotaFetchResult{
		Snapshot: apitypes.AgentQuotaSnapshot{
			Agent:        "gemini",
			AccountKey:   accKey,
			AccountLabel: accLabel,
			PlanTier:     firstNonEmpty(planTier, "Gemini CLI"),
			Source:       "oauth",
			Status:       apitypes.QuotaStatusOK,
			Buckets:      buckets,
			CapturedAt:   now,
		},
		Diagnostic: apitypes.QuotaDiagnostic{Agent: "gemini", Installed: true, LoggedIn: true, Source: "oauth", Status: "ok"},
		Reportable: true,
	}
}

func readGeminiOAuthCreds(path string, now time.Time) (token, email string, expired, found bool) {
	raw, err := os.ReadFile(path)
	if err != nil {
		return "", "", false, false
	}
	var doc map[string]interface{}
	if json.Unmarshal(raw, &doc) != nil {
		return "", "", false, false
	}
	tok := strings.TrimSpace(strField(doc, "access_token"))
	if tok == "" {
		return "", "", false, false
	}
	if idTok := strings.TrimSpace(strField(doc, "id_token")); idTok != "" {
		email = extractJWTEmail(idTok)
	}
	if exp := parseFlexTime(doc["expiry_date"]); exp != nil && exp.Before(now) {
		return tok, email, true, true
	}
	return tok, email, false, true
}

func parseGeminiQuotaJSON(raw []byte) []apitypes.QuotaBucket {
	var doc struct {
		Buckets []struct {
			ModelID           string   `json:"modelId"`
			RemainingFraction *float64 `json:"remainingFraction"`
			ResetTime         string   `json:"resetTime"`
		} `json:"buckets"`
	}
	if json.Unmarshal(raw, &doc) != nil {
		return nil
	}
	type bestRow struct {
		rem   float64
		reset *time.Time
		found bool
	}
	groups := map[string]*bestRow{
		"Pro":        {},
		"Flash":      {},
		"Flash Lite": {},
	}
	for _, b := range doc.Buckets {
		if b.RemainingFraction == nil {
			continue
		}
		mid := strings.ToLower(b.ModelID)
		tier := "Flash"
		if strings.Contains(mid, "pro") {
			tier = "Pro"
		} else if strings.Contains(mid, "lite") {
			tier = "Flash Lite"
		}
		row := groups[tier]
		pct := (*b.RemainingFraction) * 100
		if !row.found || pct < row.rem {
			row.rem = pct
			row.reset = parseFlexTime(b.ResetTime)
			row.found = true
		}
	}
	order := []string{"Pro", "Flash", "Flash Lite"}
	var out []apitypes.QuotaBucket
	for _, name := range order {
		row := groups[name]
		if !row.found {
			continue
		}
		id := "gemini-" + strings.ToLower(strings.ReplaceAll(name, " ", "-"))
		out = append(out, makeBucketFromRemaining(id, name, name+" Quota", apitypes.QuotaWindowDaily, 1440, row.rem, row.reset, ""))
	}
	sort.SliceStable(out, func(i, j int) bool { return i < j })
	return out
}

// extractGenericJSONIdentity 从通用 JSON 响应（支持顶层 / data / user / account 嵌套）提取邮箱或用户 ID。
func extractGenericJSONIdentity(raw []byte) (email, userID string) {
	var doc map[string]interface{}
	if json.Unmarshal(raw, &doc) != nil {
		return "", ""
	}
	nodes := []map[string]interface{}{doc}
	if d := mapField(doc, "data"); d != nil {
		nodes = append(nodes, d)
		if u := mapField(d, "user"); u != nil {
			nodes = append(nodes, u)
		}
		if a := mapField(d, "account"); a != nil {
			nodes = append(nodes, a)
		}
	}
	if u := mapField(doc, "user"); u != nil {
		nodes = append(nodes, u)
	}
	if a := mapField(doc, "account"); a != nil {
		nodes = append(nodes, a)
	}
	for _, n := range nodes {
		if email == "" {
			email = firstNonEmpty(strField(n, "email"), strField(n, "emailAddress"), strField(n, "email_address"))
		}
		if userID == "" {
			userID = idStringField(n, "userId", "user_id", "accountId", "account_id", "organizationId", "orgId", "org_id", "id")
		}
	}
	return email, userID
}
