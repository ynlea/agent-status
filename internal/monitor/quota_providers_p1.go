package monitor

import (
	"bufio"
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"net/http"
	"os"
	"path/filepath"
	"regexp"
	"sort"
	"strings"
	"time"

	"github.com/ynlea/agent-status/pkg/apitypes"
)

// ==================== 1. Antigravity (agy) ====================

type AntigravityQuotaProvider struct {
	// runCmd 仅用于单元测试替换子进程调用。
	runCmd func(ctx context.Context, bin string, args []string) ([]byte, []byte, error)
}

func (p *AntigravityQuotaProvider) Agent() string { return "antigravity" }

func (p *AntigravityQuotaProvider) findBinary(env QuotaFetchEnv) string {
	if explicit := strings.TrimSpace(env.getenv("ANTIGRAVITY_CLI_PATH")); explicit != "" {
		if fi, err := os.Stat(explicit); err == nil && !fi.IsDir() {
			return explicit
		}
		return ""
	}
	if bin, err := env.lookPath("agy"); err == nil && bin != "" {
		return bin
	}
	home := env.home()
	for _, cand := range []string{
		filepath.Join(home, ".local", "bin", "agy"),
		"/opt/homebrew/bin/agy",
		"/usr/local/bin/agy",
	} {
		if fi, err := os.Stat(cand); err == nil && !fi.IsDir() {
			return cand
		}
	}
	return ""
}

func (p *AntigravityQuotaProvider) Fetch(ctx context.Context, env QuotaFetchEnv) QuotaFetchResult {
	now := env.now()
	pushSnap, hasPush := readStatuslinePush(env.pushDir(), "antigravity")

	bin := p.findBinary(env)
	if bin == "" {
		if hasPush && now.Sub(pushSnap.CapturedAt) <= 30*time.Minute && len(pushSnap.Buckets) > 0 {
			return QuotaFetchResult{
				Snapshot: apitypes.AgentQuotaSnapshot{
					Agent:        "antigravity",
					AccountKey:   pushSnap.AccountKey,
					AccountLabel: pushSnap.AccountLabel,
					PlanTier:     pushSnap.PlanTier,
					Source:       "statusline",
					Status:       apitypes.QuotaStatusOK,
					Buckets:      pushSnap.Buckets,
					CapturedAt:   pushSnap.CapturedAt,
				},
				Diagnostic: apitypes.QuotaDiagnostic{
					Agent: "antigravity", Installed: true, LoggedIn: true, Source: "statusline", Status: "ok",
				},
				Reportable: true,
			}
		}
		return QuotaFetchResult{
			Diagnostic: apitypes.QuotaDiagnostic{
				Agent: "antigravity", Installed: false, LoggedIn: false, Status: "not_installed", Message: "未检测到 agy 命令",
			},
		}
	}

	var stdout, stderr []byte
	var err error
	var logEmail string
	if p.runCmd != nil {
		stdout, stderr, err = p.runCmd(ctx, bin, []string{"usage", "--json"})
	} else {
		// 通过 --log-file 将本次 agy 调用日志写入临时文件，从中提取认证邮箱以实现跨机同账号合并。
		var logPath string
		if tf, cerr := os.CreateTemp("", "agent-status-agy-*.log"); cerr == nil {
			logPath = tf.Name()
			_ = tf.Close()
			defer os.Remove(logPath)
		}
		if logPath != "" {
			stdout, stderr, err = runSafeCommand(ctx, 20*time.Second, bin, []string{"--log-file", logPath, "usage", "--json"}, nil, nil)
			if err != nil && strings.Contains(strings.ToLower(string(stderr)), "log-file") {
				stdout, stderr, err = runSafeCommand(ctx, 20*time.Second, bin, []string{"usage", "--json"}, nil, nil)
			} else if logBytes, rerr := os.ReadFile(logPath); rerr == nil {
				logEmail = parseAgyLogEmail(logBytes)
			}
		} else {
			stdout, stderr, err = runSafeCommand(ctx, 20*time.Second, bin, []string{"usage", "--json"}, nil, nil)
		}
		if logEmail == "" {
			logEmail = readRecentAgyCLILogEmail(env, now)
		}
	}
	if err != nil {
		combined := strings.ToLower(string(stdout) + "\n" + string(stderr) + "\n" + err.Error())
		if strings.Contains(combined, "not logged in") || strings.Contains(combined, "sign in") ||
			strings.Contains(combined, "authenticate") || strings.Contains(combined, "unauthenticated") ||
			strings.Contains(combined, "login") {
			return QuotaFetchResult{
				Diagnostic: apitypes.QuotaDiagnostic{
					Agent: "antigravity", Installed: true, LoggedIn: false, Source: "cli", Status: "not_logged_in", Message: "agy 尚未登录",
				},
			}
		}
		// 如果本地 statusLine 有较新缓存，降级返回缓存。
		if hasPush && len(pushSnap.Buckets) > 0 {
			return QuotaFetchResult{
				Snapshot: apitypes.AgentQuotaSnapshot{
					Agent:        "antigravity",
					AccountKey:   pushSnap.AccountKey,
					AccountLabel: pushSnap.AccountLabel,
					PlanTier:     pushSnap.PlanTier,
					Source:       "statusline",
					Status:       apitypes.QuotaStatusStale,
					ErrorReason:  "命令行查询失败，显示最近状态栏缓存",
					Buckets:      pushSnap.Buckets,
					CapturedAt:   pushSnap.CapturedAt,
				},
				Diagnostic: apitypes.QuotaDiagnostic{
					Agent: "antigravity", Installed: true, LoggedIn: true, Source: "statusline", Status: "stale", Message: "agy usage 查询超时或失败",
				},
				Reportable: true,
			}
		}
		return QuotaFetchResult{
			Diagnostic: apitypes.QuotaDiagnostic{
				Agent: "antigravity", Installed: true, LoggedIn: false, Source: "cli", Status: "error", Message: "执行 agy usage 失败",
			},
		}
	}

	buckets, err := parseAgyUsageJSON(stdout)
	if err != nil || len(buckets) == 0 {
		return QuotaFetchResult{
			Diagnostic: apitypes.QuotaDiagnostic{
				Agent: "antigravity", Installed: true, LoggedIn: false, Source: "cli", Status: "error", Message: "解析 agy 额度输出失败",
			},
		}
	}

	accKey := "default"
	accLabel := ""
	planTier := ""
	if logEmail != "" {
		accKey, accLabel = resolveQuotaAccount("antigravity", logEmail, "", "", "")
	}
	if hasPush {
		if accKey == "default" && pushSnap.AccountKey != "" {
			accKey = pushSnap.AccountKey
		}
		if accLabel == "" {
			accLabel = pushSnap.AccountLabel
		}
		planTier = pushSnap.PlanTier
	}

	return QuotaFetchResult{
		Snapshot: apitypes.AgentQuotaSnapshot{
			Agent:        "antigravity",
			AccountKey:   accKey,
			AccountLabel: accLabel,
			PlanTier:     planTier,
			Source:       "cli",
			Status:       apitypes.QuotaStatusOK,
			Buckets:      buckets,
			CapturedAt:   now,
		},
		Diagnostic: apitypes.QuotaDiagnostic{
			Agent: "antigravity", Installed: true, LoggedIn: true, Source: "cli", Status: "ok",
		},
		Reportable: true,
	}
}

func parseAgyUsageJSON(raw []byte) ([]apitypes.QuotaBucket, error) {
	// 兼容可能夹带前导日志行的输出，提取首尾 JSON 对象。
	trimmed := bytes.TrimSpace(raw)
	if idx := bytes.IndexByte(trimmed, '{'); idx > 0 {
		trimmed = trimmed[idx:]
	}
	var doc struct {
		Status  string `json:"status"`
		Command struct {
			Name string `json:"name"`
			Data struct {
				Groups []struct {
					Name    string `json:"name"`
					Buckets []struct {
						ID                string   `json:"id"`
						Name              string   `json:"name"`
						Description       string   `json:"description"`
						Window            string   `json:"window"`
						RemainingFraction *float64 `json:"remaining_fraction"`
						ResetTime         string   `json:"reset_time"`
					} `json:"buckets"`
				} `json:"groups"`
			} `json:"data"`
		} `json:"command"`
	}
	if err := json.Unmarshal(trimmed, &doc); err != nil {
		return nil, err
	}
	if doc.Status != "" && !strings.EqualFold(doc.Status, "SUCCESS") {
		return nil, fmt.Errorf("agy status %s", doc.Status)
	}

	var out []apitypes.QuotaBucket
	for _, grp := range doc.Command.Data.Groups {
		groupBuckets := make([]apitypes.QuotaBucket, 0, len(grp.Buckets))
		allIdle := len(grp.Buckets) > 0
		for _, b := range grp.Buckets {
			if b.RemainingFraction == nil {
				continue
			}
			win, mins, defLabel := classifyAntigravityBucketID(b.ID, b.Window)
			label := defLabel
			if label == "" {
				label = strings.TrimSpace(b.Name)
			}
			resets := parseFlexTime(b.ResetTime)
			qb := makeBucketFromRemaining(b.ID, grp.Name, label, win, mins, (*b.RemainingFraction)*100, resets, b.Description)
			// 未消耗且无有效重置时间的分组标记为闲置（前端可默认折叠）。
			if *b.RemainingFraction < 0.9999 || resets != nil {
				allIdle = false
			}
			groupBuckets = append(groupBuckets, qb)
		}
		if allIdle {
			for i := range groupBuckets {
				groupBuckets[i].Idle = true
			}
		}
		out = append(out, groupBuckets...)
	}
	return out, nil
}

var (
	agyLogApplyAuthRe = regexp.MustCompile(`applyAuthResult:\s*email=([^\s,]+)`)
	agyLogAuthOKRe    = regexp.MustCompile(`authenticated successfully as\s+([^\s,]+)`)
)

// parseAgyLogEmail 从 agy CLI 日志中提取最后一次 OAuth 认证记录的邮箱。
func parseAgyLogEmail(raw []byte) string {
	text := string(raw)
	email := ""
	for _, re := range []*regexp.Regexp{agyLogApplyAuthRe, agyLogAuthOKRe} {
		matches := re.FindAllStringSubmatch(text, -1)
		for _, m := range matches {
			if len(m) >= 2 && strings.Contains(m[1], "@") {
				email = strings.TrimSpace(m[1])
			}
		}
	}
	return email
}

// readRecentAgyCLILogEmail 作为 --log-file 不可用时的只读兜底，从最近 5 分钟内的 cli-*.log 提取认证邮箱。
func readRecentAgyCLILogEmail(env QuotaFetchEnv, now time.Time) string {
	base := strings.TrimSpace(env.getenv("GEMINI_CLI_HOME"))
	if base == "" {
		base = filepath.Join(env.home(), ".gemini")
	}
	logDir := filepath.Join(base, "antigravity-cli", "log")
	entries, err := os.ReadDir(logDir)
	if err != nil {
		return ""
	}
	var newestPath string
	var newestMod time.Time
	for _, ent := range entries {
		if ent.IsDir() || !strings.HasPrefix(ent.Name(), "cli-") || !strings.HasSuffix(ent.Name(), ".log") {
			continue
		}
		info, ierr := ent.Info()
		if ierr != nil {
			continue
		}
		if info.ModTime().After(newestMod) {
			newestMod = info.ModTime()
			newestPath = filepath.Join(logDir, ent.Name())
		}
	}
	if newestPath == "" || now.Sub(newestMod) > 5*time.Minute {
		return ""
	}
	raw, err := os.ReadFile(newestPath)
	if err != nil {
		return ""
	}
	return parseAgyLogEmail(raw)
}

// ==================== 2. OpenAI Codex CLI ====================

type CodexQuotaProvider struct {
	runRPC func(ctx context.Context, bin string) (*codexRPCResult, error)
}

type codexRPCResult struct {
	AccountType  string
	AccountEmail string
	PlanType     string
	Buckets      []apitypes.QuotaBucket
}

func (p *CodexQuotaProvider) Agent() string { return "codex" }

func (p *CodexQuotaProvider) Fetch(ctx context.Context, env QuotaFetchEnv) QuotaFetchResult {
	now := env.now()
	codexBin, binErr := env.lookPath("codex")
	authPath := p.resolveAuthPath(env)
	_, authStatErr := os.Stat(authPath)
	authToken, authAccountID, authEmail, hasAuthToken := readCodexAuthToken(authPath)
	installed := binErr == nil || authStatErr == nil || hasAuthToken
	localAccKey, localAccLabel := resolveQuotaAccount("codex", authEmail, "", authAccountID, authToken)

	// 1) 优先从最近会话 rollout 日志读取被动限额快照（零网络开销），并从本地 auth.json 补齐账号标识。
	logSnap, logTime, hasLog := p.readLatestRolloutRateLimits(env)
	if hasLog && (logSnap.AccountKey == "" || logSnap.AccountKey == "default") {
		logSnap.AccountKey = localAccKey
		logSnap.AccountLabel = localAccLabel
	}
	if hasLog && !env.Force && now.Sub(logTime) <= 10*time.Minute {
		installed = true
		return QuotaFetchResult{
			Snapshot:   logSnap,
			Diagnostic: apitypes.QuotaDiagnostic{Agent: "codex", Installed: true, LoggedIn: true, Source: "log", Status: "ok"},
			Reportable: true,
		}
	}

	// 2) 当无近期活跃日志或用户主动刷新时，调用官方只读 codex app-server JSON-RPC。
	if binErr == nil && codexBin != "" {
		var res *codexRPCResult
		var err error
		if p.runRPC != nil {
			res, err = p.runRPC(ctx, codexBin)
		} else {
			res, err = queryCodexAppServer(ctx, codexBin)
		}
		if err == nil && res != nil && len(res.Buckets) > 0 {
			accKey, accLabel := resolveQuotaAccount("codex", firstNonEmpty(res.AccountEmail, authEmail), "", authAccountID, authToken)
			return QuotaFetchResult{
				Snapshot: apitypes.AgentQuotaSnapshot{
					Agent:        "codex",
					AccountKey:   accKey,
					AccountLabel: accLabel,
					PlanTier:     res.PlanType,
					Source:       "rpc",
					Status:       apitypes.QuotaStatusOK,
					Buckets:      res.Buckets,
					CapturedAt:   now,
				},
				Diagnostic: apitypes.QuotaDiagnostic{Agent: "codex", Installed: true, LoggedIn: true, Source: "rpc", Status: "ok"},
				Reportable: true,
			}
		}
		if err != nil && strings.Contains(strings.ToLower(err.Error()), "authentication required") {
			if hasLog {
				// 保留最近日志快照但标记状态。
				logSnap.Status = apitypes.QuotaStatusAuthExpired
				logSnap.ErrorReason = "Codex 登录状态已失效"
				return QuotaFetchResult{
					Snapshot:   logSnap,
					Diagnostic: apitypes.QuotaDiagnostic{Agent: "codex", Installed: true, LoggedIn: false, Source: "rpc", Status: "auth_expired", Message: "Codex 未登录或会话已失效"},
					Reportable: true,
				}
			}
			return QuotaFetchResult{
				Diagnostic: apitypes.QuotaDiagnostic{Agent: "codex", Installed: true, LoggedIn: false, Source: "rpc", Status: "not_logged_in", Message: "Codex 未登录 ChatGPT 账号"},
			}
		}
	}

	// 3) 备用路径：读取本地 ~/.codex/auth.json 的 ChatGPT OAuth 令牌请求 /wham/usage。
	if hasAuthToken {
		installed = true
		snap, status, retryAfter, errMsg := fetchCodexWhamUsage(ctx, env, authToken, authAccountID, authEmail)
		if status == apitypes.QuotaStatusOK {
			return QuotaFetchResult{
				Snapshot:   snap,
				Diagnostic: apitypes.QuotaDiagnostic{Agent: "codex", Installed: true, LoggedIn: true, Source: "oauth", Status: "ok"},
				Reportable: true,
			}
		}
		if hasLog {
			logSnap.Status = apitypes.QuotaStatusStale
			logSnap.ErrorReason = errMsg
			return QuotaFetchResult{
				Snapshot:   logSnap,
				Diagnostic: apitypes.QuotaDiagnostic{Agent: "codex", Installed: true, LoggedIn: true, Source: "log", Status: status, Message: errMsg},
				Reportable: true,
				RetryAfter: retryAfter,
			}
		}
		if status == apitypes.QuotaStatusAuthExpired || status == apitypes.QuotaStatusRateLimited {
			return QuotaFetchResult{
				Snapshot: apitypes.AgentQuotaSnapshot{
					Agent:        "codex",
					AccountKey:   localAccKey,
					AccountLabel: localAccLabel,
					Source:       "oauth",
					Status:       status,
					ErrorReason:  errMsg,
					CapturedAt:   now,
				},
				Diagnostic: apitypes.QuotaDiagnostic{Agent: "codex", Installed: true, LoggedIn: status != apitypes.QuotaStatusAuthExpired, Source: "oauth", Status: status, Message: errMsg},
				Reportable: true,
				RetryAfter: retryAfter,
			}
		}
	}

	// 4) 若只有较早的日志快照（仍未过期），也返回该快照。
	if hasLog {
		return QuotaFetchResult{
			Snapshot:   logSnap,
			Diagnostic: apitypes.QuotaDiagnostic{Agent: "codex", Installed: true, LoggedIn: true, Source: "log", Status: "ok"},
			Reportable: true,
		}
	}

	if !installed {
		return QuotaFetchResult{
			Diagnostic: apitypes.QuotaDiagnostic{Agent: "codex", Installed: false, LoggedIn: false, Status: "not_installed", Message: "未检测到 Codex CLI"},
		}
	}
	return QuotaFetchResult{
		Diagnostic: apitypes.QuotaDiagnostic{Agent: "codex", Installed: true, LoggedIn: false, Status: "not_logged_in", Message: "未检测到 Codex 订阅账号"},
	}
}

func (p *CodexQuotaProvider) resolveAuthPath(env QuotaFetchEnv) string {
	if h := strings.TrimSpace(env.getenv("CODEX_HOME")); h != "" {
		return filepath.Join(h, "auth.json")
	}
	return filepath.Join(env.home(), ".codex", "auth.json")
}

func (p *CodexQuotaProvider) readLatestRolloutRateLimits(env QuotaFetchEnv) (apitypes.AgentQuotaSnapshot, time.Time, bool) {
	var roots []string
	if env.Cfg != nil {
		roots = env.Cfg.UsageRoots("codex")
	}
	if len(roots) == 0 {
		if h := strings.TrimSpace(env.getenv("CODEX_HOME")); h != "" {
			roots = []string{filepath.Join(h, "sessions")}
		} else {
			roots = []string{filepath.Join(env.home(), ".codex", "sessions")}
		}
	}

	type fileEntry struct {
		path string
		mod  time.Time
	}
	var files []fileEntry
	for _, root := range roots {
		list, _ := CollectCodexUsageFiles(root)
		for _, f := range list {
			if fi, err := os.Stat(f); err == nil && !fi.IsDir() {
				files = append(files, fileEntry{path: f, mod: fi.ModTime()})
			}
		}
	}
	if len(files) == 0 {
		return apitypes.AgentQuotaSnapshot{}, time.Time{}, false
	}
	sort.Slice(files, func(i, j int) bool { return files[i].mod.After(files[j].mod) })
	if len(files) > 8 {
		files = files[:8]
	}

	var bestSnap apitypes.AgentQuotaSnapshot
	var bestTime time.Time
	found := false

	for _, fe := range files {
		snap, ts, ok := extractCodexRateLimitsFromRollout(fe.path)
		if !ok {
			continue
		}
		if !found || ts.After(bestTime) {
			bestSnap = snap
			bestTime = ts
			found = true
		}
	}
	return bestSnap, bestTime, found
}

// extractCodexRateLimitsFromRollout 解析 rollout JSONL 中最新一条包含有效窗口的 token_count.rate_limits。
// 跳过 primary/secondary 均为空的占位事件（例如 limit_id="premium"）。
func extractCodexRateLimitsFromRollout(path string) (apitypes.AgentQuotaSnapshot, time.Time, bool) {
	f, err := os.Open(path)
	if err != nil {
		return apitypes.AgentQuotaSnapshot{}, time.Time{}, false
	}
	defer f.Close()

	// 大文件只读尾部 512KB 以保持极低开销。
	if fi, serr := f.Stat(); serr == nil && fi.Size() > 512<<10 {
		_, _ = f.Seek(fi.Size()-(512<<10), 0)
	}

	var latest apitypes.AgentQuotaSnapshot
	var latestAt time.Time
	found := false

	r := bufio.NewReader(f)
	for {
		line, rerr := r.ReadString('\n')
		trim := strings.TrimSpace(line)
		if trim != "" && strings.Contains(trim, "rate_limits") {
			var rec map[string]interface{}
			if json.Unmarshal([]byte(trim), &rec) == nil && strField(rec, "type") == "event_msg" {
				payload := mapField(rec, "payload")
				if strField(payload, "type") == "token_count" {
					rl := mapField(payload, "rate_limits")
					if buckets := parseCodexWindowPair(rl); len(buckets) > 0 {
						ts := parseTimeField(rec, "timestamp")
						if ts.IsZero() {
							ts = time.Now().UTC()
						}
						latest = apitypes.AgentQuotaSnapshot{
							Agent:      "codex",
							AccountKey: "default",
							PlanTier:   strField(rl, "plan_type"),
							Source:     "log",
							Status:     apitypes.QuotaStatusOK,
							Buckets:    buckets,
							CapturedAt: ts.UTC(),
						}
						latestAt = ts.UTC()
						found = true
					}
				}
			}
		}
		if rerr != nil {
			break
		}
	}
	return latest, latestAt, found
}

func parseCodexWindowPair(rl map[string]interface{}) []apitypes.QuotaBucket {
	if rl == nil {
		return nil
	}
	limitName := strings.TrimSpace(strField(rl, "limit_name"))
	var buckets []apitypes.QuotaBucket
	for _, slot := range []string{"primary", "secondary"} {
		w := mapField(rl, slot)
		if w == nil {
			continue
		}
		used, ok := floatValOK(w, "used_percent")
		if !ok {
			used, ok = floatValOK(w, "usedPercent")
		}
		if !ok {
			continue
		}
		mins := int(int64Field(w, "window_minutes"))
		if mins <= 0 {
			mins = int(int64Field(w, "windowDurationMins"))
		}
		if mins <= 0 {
			if sec := int(int64Field(w, "limit_window_seconds")); sec > 0 {
				mins = sec / 60
			}
		}
		resets := parseFlexTime(w["resets_at"])
		if resets == nil {
			resets = parseFlexTime(w["resetsAt"])
		}
		if resets == nil {
			resets = parseFlexTime(w["reset_at"])
		}
		win, label := classifyWindowByMinutes(mins)
		id := fmt.Sprintf("codex-%s-%s", win, slot)
		if limitName != "" {
			id = fmt.Sprintf("codex-%s-%s", strings.ToLower(limitName), win)
		}
		buckets = append(buckets, makeBucketFromUsed(id, limitName, label, win, mins, used, resets, ""))
	}
	return buckets
}

func classifyWindowByMinutes(mins int) (string, string) {
	switch {
	case mins >= 240 && mins <= 360:
		return apitypes.QuotaWindow5h, "5h Limit"
	case mins >= 1200 && mins <= 1600:
		return apitypes.QuotaWindowDaily, "Daily Limit"
	case mins >= 9000 && mins <= 11500:
		return apitypes.QuotaWindowWeekly, "Weekly Limit"
	case mins >= 40000:
		return apitypes.QuotaWindowMonthly, "Monthly Limit"
	default:
		if mins > 0 {
			return apitypes.QuotaWindowOther, fmt.Sprintf("%dm Limit", mins)
		}
		return apitypes.QuotaWindowOther, "Rate Limit"
	}
}

func queryCodexAppServer(ctx context.Context, bin string) (*codexRPCResult, error) {
	stdinLines := strings.Join([]string{
		`{"id":1,"method":"initialize","params":{"clientInfo":{"name":"agent-status","version":"1.0"}}}`,
		`{"method":"initialized"}`,
		`{"id":2,"method":"account/read","params":{"refreshToken":false}}`,
		`{"id":3,"method":"account/rateLimits/read","params":{"excludeResetCreditDetails":true}}`,
	}, "\n") + "\n"

	stdout, _, err := runSafeCommand(ctx, 12*time.Second, bin, []string{"-s", "read-only", "-a", "never", "app-server"}, nil, []byte(stdinLines))
	if err != nil && len(stdout) == 0 {
		return nil, err
	}

	res := &codexRPCResult{}
	var rpcErr error
	sc := bufio.NewScanner(bytes.NewReader(stdout))
	for sc.Scan() {
		line := strings.TrimSpace(sc.Text())
		if line == "" {
			continue
		}
		var msg map[string]interface{}
		if json.Unmarshal([]byte(line), &msg) != nil {
			continue
		}
		idVal, _ := floatValOK(msg, "id")
		if errObj := mapField(msg, "error"); errObj != nil && int(idVal) == 3 {
			rpcErr = fmt.Errorf("%s", strField(errObj, "message"))
			continue
		}
		result := mapField(msg, "result")
		if result == nil {
			continue
		}
		switch int(idVal) {
		case 2:
			acc := mapField(result, "account")
			if acc == nil {
				acc = result
			}
			res.AccountType = strField(acc, "type")
			res.AccountEmail = strField(acc, "email")
			if p := strField(acc, "planType"); p != "" {
				res.PlanType = p
			}
		case 3:
			if rl := mapField(result, "rateLimits"); rl != nil {
				if pt := strField(rl, "planType"); pt != "" {
					res.PlanType = pt
				}
				res.Buckets = append(res.Buckets, parseCodexWindowPair(rl)...)
			}
			// 合并额外的命名限额桶（如 Spark）。
			if byID := mapField(result, "rateLimitsByLimitId"); byID != nil {
				for k, v := range byID {
					if strings.EqualFold(k, "codex") {
						continue
					}
					if extra, ok := v.(map[string]interface{}); ok {
						res.Buckets = append(res.Buckets, parseCodexWindowPair(extra)...)
					}
				}
			}
		}
	}
	if len(res.Buckets) == 0 && rpcErr != nil {
		return nil, rpcErr
	}
	return res, nil
}

func readCodexAuthToken(path string) (accessToken, accountID, email string, ok bool) {
	raw, err := os.ReadFile(path)
	if err != nil {
		return "", "", "", false
	}
	var doc map[string]interface{}
	if json.Unmarshal(raw, &doc) != nil {
		return "", "", "", false
	}
	tokens := mapField(doc, "tokens")
	if tokens == nil {
		return "", "", "", false
	}
	accessToken = strings.TrimSpace(strField(tokens, "access_token"))
	if accessToken == "" {
		return "", "", "", false
	}
	accountID = strings.TrimSpace(strField(tokens, "account_id"))
	if idTok := strings.TrimSpace(strField(tokens, "id_token")); idTok != "" {
		email = extractJWTEmail(idTok)
		if accountID == "" {
			accountID = extractJWTSubject(idTok)
		}
	}
	if email == "" {
		email = extractJWTEmail(accessToken)
	}
	return accessToken, accountID, email, true
}

func fetchCodexWhamUsage(ctx context.Context, env QuotaFetchEnv, token, accountID, email string) (apitypes.AgentQuotaSnapshot, string, time.Duration, string) {
	now := env.now()
	headers := map[string]string{
		"Authorization": "Bearer " + token,
		"Accept":        "application/json",
	}
	if accountID != "" {
		headers["ChatGPT-Account-Id"] = accountID
	}
	code, body, hdr, err := httpDoJSON(ctx, env.httpClient(), http.MethodGet, "https://chatgpt.com/backend-api/wham/usage", headers, nil)
	if err != nil {
		return apitypes.AgentQuotaSnapshot{}, apitypes.QuotaStatusError, 0, "请求 Codex 额度接口失败"
	}
	if code == 401 || code == 403 {
		return apitypes.AgentQuotaSnapshot{}, apitypes.QuotaStatusAuthExpired, 0, "Codex 登录令牌已过期"
	}
	if code == 429 {
		ra := parseRetryAfter(hdr.Get("Retry-After"), now)
		if ra == 0 {
			ra = 5 * time.Minute
		}
		return apitypes.AgentQuotaSnapshot{}, apitypes.QuotaStatusRateLimited, ra, "Codex 额度接口限流"
	}
	if code != 200 {
		return apitypes.AgentQuotaSnapshot{}, apitypes.QuotaStatusError, 0, fmt.Sprintf("Codex 接口返回状态 %d", code)
	}
	buckets, planTier := parseCodexWhamJSON(body)
	if len(buckets) == 0 {
		return apitypes.AgentQuotaSnapshot{}, apitypes.QuotaStatusUnavailable, 0, "未返回订阅限额窗口"
	}
	accKey, accLabel := resolveQuotaAccount("codex", email, "", accountID, token)
	return apitypes.AgentQuotaSnapshot{
		Agent:        "codex",
		AccountKey:   accKey,
		AccountLabel: accLabel,
		PlanTier:     planTier,
		Source:       "oauth",
		Status:       apitypes.QuotaStatusOK,
		Buckets:      buckets,
		CapturedAt:   now,
	}, apitypes.QuotaStatusOK, 0, ""
}

func parseCodexWhamJSON(raw []byte) ([]apitypes.QuotaBucket, string) {
	var doc map[string]interface{}
	if json.Unmarshal(raw, &doc) != nil {
		return nil, ""
	}
	planTier := strings.TrimSpace(strField(doc, "plan_type"))
	var out []apitypes.QuotaBucket

	appendRL := func(rl map[string]interface{}, group string) {
		if rl == nil {
			return
		}
		for _, pair := range []struct {
			key  string
			slot string
		}{
			{"primary_window", "primary"},
			{"secondary_window", "secondary"},
		} {
			w := mapField(rl, pair.key)
			if w == nil {
				continue
			}
			used, ok := floatValOK(w, "used_percent")
			if !ok {
				continue
			}
			sec := int(int64Field(w, "limit_window_seconds"))
			mins := sec / 60
			resets := parseFlexTime(w["reset_at"])
			win, label := classifyWindowByMinutes(mins)
			id := fmt.Sprintf("codex-%s", win)
			if group != "" {
				id = fmt.Sprintf("codex-%s-%s", strings.ToLower(group), win)
			}
			out = append(out, makeBucketFromUsed(id, group, label, win, mins, used, resets, ""))
		}
	}

	appendRL(mapField(doc, "rate_limit"), "")
	if extras, ok := doc["additional_rate_limits"].([]interface{}); ok {
		for _, item := range extras {
			em, ok := item.(map[string]interface{})
			if !ok {
				continue
			}
			name := firstNonEmpty(strField(em, "limit_name"), strField(em, "metered_feature"))
			appendRL(mapField(em, "rate_limit"), name)
		}
	}
	return out, planTier
}

// ==================== 3. Claude Code ====================

type ClaudeQuotaProvider struct {
	oauthEndpoint   string // 测试可覆盖
	profileEndpoint string // 测试可覆盖
}

func (p *ClaudeQuotaProvider) Agent() string { return "claude" }

func (p *ClaudeQuotaProvider) resolveCredsPath(env QuotaFetchEnv) string {
	if dir := strings.TrimSpace(env.getenv("CLAUDE_CONFIG_DIR")); dir != "" {
		return filepath.Join(dir, ".credentials.json")
	}
	return filepath.Join(env.home(), ".claude", ".credentials.json")
}

// readClaudeLocalAccount 从本地 ~/.claude.json 或凭据文件中读取 OAuth 邮箱与账号 UUID（零网络开销）。
func (p *ClaudeQuotaProvider) readClaudeLocalAccount(env QuotaFetchEnv) (email, accountUUID string) {
	var paths []string
	if dir := strings.TrimSpace(env.getenv("CLAUDE_CONFIG_DIR")); dir != "" {
		paths = append(paths, filepath.Join(dir, ".claude.json"))
	}
	paths = append(paths, filepath.Join(env.home(), ".claude.json"))
	for _, cp := range paths {
		raw, err := os.ReadFile(cp)
		if err != nil {
			continue
		}
		var doc map[string]interface{}
		if json.Unmarshal(raw, &doc) != nil {
			continue
		}
		oa := mapField(doc, "oauthAccount")
		if oa == nil {
			continue
		}
		if email == "" {
			email = firstNonEmpty(strField(oa, "emailAddress"), strField(oa, "email"))
		}
		if accountUUID == "" {
			accountUUID = firstNonEmpty(strField(oa, "accountUuid"), strField(oa, "account_uuid"), strField(oa, "organizationUuid"))
		}
		if email != "" {
			return email, accountUUID
		}
	}
	return email, accountUUID
}

func (p *ClaudeQuotaProvider) fetchOAuthProfile(ctx context.Context, env QuotaFetchEnv, token string) (email, accountUUID string) {
	endpoint := p.profileEndpoint
	if endpoint == "" {
		if p.oauthEndpoint != "" {
			// 测试注入了自定义 usage 地址且未配置 profile 地址时，避免请求真实外网。
			return "", ""
		}
		endpoint = "https://api.anthropic.com/api/oauth/profile"
	}
	pctx, cancel := context.WithTimeout(ctx, 5*time.Second)
	defer cancel()
	code, body, _, err := httpDoJSON(pctx, env.httpClient(), http.MethodGet, endpoint, map[string]string{
		"Authorization":  "Bearer " + token,
		"anthropic-beta": "oauth-2025-04-20",
		"Accept":         "application/json",
	}, nil)
	if err != nil || code != 200 {
		return "", ""
	}
	var doc map[string]interface{}
	if json.Unmarshal(body, &doc) != nil {
		return "", ""
	}
	acc := mapField(doc, "account")
	usr := mapField(doc, "user")
	email = firstNonEmpty(
		strField(acc, "email"),
		strField(acc, "email_address"),
		strField(usr, "email"),
		strField(doc, "email"),
		strField(doc, "email_address"),
	)
	accountUUID = firstNonEmpty(
		idStringField(acc, "uuid", "id"),
		idStringField(usr, "uuid", "id"),
		idStringField(doc, "account_uuid", "uuid", "id"),
	)
	return email, accountUUID
}

func (p *ClaudeQuotaProvider) Fetch(ctx context.Context, env QuotaFetchEnv) QuotaFetchResult {
	now := env.now()
	credsPath := p.resolveCredsPath(env)
	token, planTier, credEmail, credUUID, hasCreds := readClaudeOAuthCreds(credsPath)
	localEmail, localUUID := p.readClaudeLocalAccount(env)
	email := firstNonEmpty(localEmail, credEmail)
	accountUUID := firstNonEmpty(localUUID, credUUID)
	baseAccKey, baseAccLabel := resolveQuotaAccount("claude", email, "", accountUUID, token)

	// 1) 优先使用官方 statusLine 推送缓存（零网络请求、不触发 Cloudflare 429）。
	pushSnap, hasPush := readStatuslinePush(env.pushDir(), "claude")
	if hasPush && !env.Force && now.Sub(pushSnap.CapturedAt) <= 10*time.Minute && len(pushSnap.Buckets) > 0 {
		accKey := pushSnap.AccountKey
		accLabel := pushSnap.AccountLabel
		if accKey == "" || accKey == "default" {
			accKey = baseAccKey
			accLabel = baseAccLabel
		}
		return QuotaFetchResult{
			Snapshot: apitypes.AgentQuotaSnapshot{
				Agent:        "claude",
				AccountKey:   firstNonEmpty(accKey, "default"),
				AccountLabel: accLabel,
				PlanTier:     firstNonEmpty(pushSnap.PlanTier, planTier),
				Source:       "statusline",
				Status:       apitypes.QuotaStatusOK,
				Buckets:      pushSnap.Buckets,
				CapturedAt:   pushSnap.CapturedAt,
			},
			Diagnostic: apitypes.QuotaDiagnostic{Agent: "claude", Installed: true, LoggedIn: true, Source: "statusline", Status: "ok"},
			Reportable: true,
		}
	}

	_, binErr := env.lookPath("claude")
	installed := binErr == nil || hasCreds || hasPush

	if !hasCreds {
		if hasPush && len(pushSnap.Buckets) > 0 {
			accKey := pushSnap.AccountKey
			accLabel := pushSnap.AccountLabel
			if accKey == "" || accKey == "default" {
				accKey = baseAccKey
				accLabel = baseAccLabel
			}
			return QuotaFetchResult{
				Snapshot: apitypes.AgentQuotaSnapshot{
					Agent:        "claude",
					AccountKey:   firstNonEmpty(accKey, "default"),
					AccountLabel: accLabel,
					Source:       "statusline",
					Status:       apitypes.QuotaStatusStale,
					Buckets:      pushSnap.Buckets,
					CapturedAt:   pushSnap.CapturedAt,
				},
				Diagnostic: apitypes.QuotaDiagnostic{Agent: "claude", Installed: true, LoggedIn: true, Source: "statusline", Status: "ok"},
				Reportable: true,
			}
		}
		if !installed {
			return QuotaFetchResult{
				Diagnostic: apitypes.QuotaDiagnostic{Agent: "claude", Installed: false, LoggedIn: false, Status: "not_installed", Message: "未检测到 Claude Code"},
			}
		}
		return QuotaFetchResult{
			Diagnostic: apitypes.QuotaDiagnostic{Agent: "claude", Installed: true, LoggedIn: false, Status: "not_logged_in", Message: "未检测到 Claude OAuth 登录凭证"},
		}
	}

	endpoint := p.oauthEndpoint
	if endpoint == "" {
		endpoint = "https://api.anthropic.com/api/oauth/usage"
	}
	headers := map[string]string{
		"Authorization":  "Bearer " + token,
		"anthropic-beta": "oauth-2025-04-20",
		"Accept":         "application/json",
	}
	code, body, hdr, err := httpDoJSON(ctx, env.httpClient(), http.MethodGet, endpoint, headers, nil)
	if err != nil {
		if hasPush && len(pushSnap.Buckets) > 0 {
			accKey := pushSnap.AccountKey
			accLabel := pushSnap.AccountLabel
			if accKey == "" || accKey == "default" {
				accKey = baseAccKey
				accLabel = baseAccLabel
			}
			return QuotaFetchResult{
				Snapshot: apitypes.AgentQuotaSnapshot{
					Agent: "claude", AccountKey: firstNonEmpty(accKey, "default"), AccountLabel: accLabel, PlanTier: planTier, Source: "statusline",
					Status: apitypes.QuotaStatusStale, ErrorReason: "额度接口网络异常，显示最近缓存",
					Buckets: pushSnap.Buckets, CapturedAt: pushSnap.CapturedAt,
				},
				Diagnostic: apitypes.QuotaDiagnostic{Agent: "claude", Installed: true, LoggedIn: true, Source: "statusline", Status: "stale", Message: "请求超时"},
				Reportable: true,
			}
		}
		return QuotaFetchResult{
			Diagnostic: apitypes.QuotaDiagnostic{Agent: "claude", Installed: true, LoggedIn: true, Source: "oauth", Status: "error", Message: "请求 Claude 额度接口失败"},
		}
	}
	if code == 401 || code == 403 {
		return QuotaFetchResult{
			Snapshot: apitypes.AgentQuotaSnapshot{
				Agent: "claude", AccountKey: baseAccKey, AccountLabel: baseAccLabel, PlanTier: planTier, Source: "oauth",
				Status: apitypes.QuotaStatusAuthExpired, ErrorReason: "Claude 登录令牌已过期，请重新登录",
				CapturedAt: now,
			},
			Diagnostic: apitypes.QuotaDiagnostic{Agent: "claude", Installed: true, LoggedIn: false, Source: "oauth", Status: "auth_expired", Message: "Claude OAuth 凭证已失效"},
			Reportable: true,
		}
	}
	if code == 429 {
		ra := parseRetryAfter(hdr.Get("Retry-After"), now)
		if ra < 5*time.Minute {
			ra = 5 * time.Minute
		}
		var buckets []apitypes.QuotaBucket
		captured := now
		if hasPush && len(pushSnap.Buckets) > 0 {
			buckets = pushSnap.Buckets
			captured = pushSnap.CapturedAt
		}
		return QuotaFetchResult{
			Snapshot: apitypes.AgentQuotaSnapshot{
				Agent: "claude", AccountKey: baseAccKey, AccountLabel: baseAccLabel, PlanTier: planTier, Source: "oauth",
				Status: apitypes.QuotaStatusRateLimited, ErrorReason: "触发 Anthropic 额度接口限流，已自动退避",
				Buckets: buckets, CapturedAt: captured,
			},
			Diagnostic: apitypes.QuotaDiagnostic{Agent: "claude", Installed: true, LoggedIn: true, Source: "oauth", Status: "rate_limited", Message: "接口限流，建议启用 statusLine 推送"},
			Reportable: true,
			RetryAfter: ra,
		}
	}
	if code != 200 {
		return QuotaFetchResult{
			Diagnostic: apitypes.QuotaDiagnostic{Agent: "claude", Installed: true, LoggedIn: true, Source: "oauth", Status: "error", Message: fmt.Sprintf("Claude 额度接口返回 %d", code)},
		}
	}

	buckets := parseClaudeOAuthUsageJSON(body)
	if len(buckets) == 0 {
		return QuotaFetchResult{
			Diagnostic: apitypes.QuotaDiagnostic{Agent: "claude", Installed: true, LoggedIn: true, Source: "oauth", Status: "unavailable", Message: "当前账号未返回订阅限额"},
		}
	}
	// 仅在本地未读到邮箱时再查询一次 /api/oauth/profile，减少触发限流的风险。
	if email == "" {
		profEmail, profUUID := p.fetchOAuthProfile(ctx, env, token)
		email = firstNonEmpty(email, profEmail)
		accountUUID = firstNonEmpty(accountUUID, profUUID)
	}
	accKey, accLabel := resolveQuotaAccount("claude", email, "", accountUUID, token)
	return QuotaFetchResult{
		Snapshot: apitypes.AgentQuotaSnapshot{
			Agent:        "claude",
			AccountKey:   accKey,
			AccountLabel: accLabel,
			PlanTier:     planTier,
			Source:       "oauth",
			Status:       apitypes.QuotaStatusOK,
			Buckets:      buckets,
			CapturedAt:   now,
		},
		Diagnostic: apitypes.QuotaDiagnostic{Agent: "claude", Installed: true, LoggedIn: true, Source: "oauth", Status: "ok"},
		Reportable: true,
	}
}

func readClaudeOAuthCreds(path string) (token, planTier, email, accountUUID string, ok bool) {
	raw, err := os.ReadFile(path)
	if err != nil {
		return "", "", "", "", false
	}
	var doc map[string]interface{}
	if json.Unmarshal(raw, &doc) != nil {
		return "", "", "", "", false
	}
	oauth := mapField(doc, "claudeAiOauth")
	if oauth == nil {
		return "", "", "", "", false
	}
	token = strings.TrimSpace(strField(oauth, "accessToken"))
	if token == "" {
		return "", "", "", "", false
	}
	planTier = firstNonEmpty(strField(oauth, "subscriptionType"), strField(oauth, "rateLimitTier"))
	email = firstNonEmpty(strField(oauth, "email"), strField(oauth, "emailAddress"), extractJWTEmail(token))
	accountUUID = firstNonEmpty(strField(oauth, "accountUuid"), strField(oauth, "account_uuid"), extractJWTSubject(token))
	return token, planTier, email, accountUUID, true
}

func parseClaudeOAuthUsageJSON(raw []byte) []apitypes.QuotaBucket {
	var doc map[string]interface{}
	if json.Unmarshal(raw, &doc) != nil {
		return nil
	}
	var buckets []apitypes.QuotaBucket
	addNamed := func(key, group, label, win string, mins int) {
		m := mapField(doc, key)
		if m == nil {
			return
		}
		used, ok := floatValOK(m, "utilization")
		if !ok {
			used, ok = floatValOK(m, "used_percentage")
		}
		if !ok {
			return
		}
		resets := parseFlexTime(m["resets_at"])
		buckets = append(buckets, makeBucketFromUsed(key, group, label, win, mins, used, resets, ""))
	}
	addNamed("five_hour", "", "5h Limit", apitypes.QuotaWindow5h, 300)
	addNamed("seven_day", "", "Weekly Limit", apitypes.QuotaWindowWeekly, 10080)
	addNamed("seven_day_opus", "Opus", "Weekly Opus", apitypes.QuotaWindowWeekly, 10080)
	addNamed("seven_day_sonnet", "Sonnet", "Weekly Sonnet", apitypes.QuotaWindowWeekly, 10080)

	// 兼容新版动态 limits 数组。
	if list, ok := doc["limits"].([]interface{}); ok && len(buckets) == 0 {
		for idx, item := range list {
			m, ok := item.(map[string]interface{})
			if !ok {
				continue
			}
			used, hasUsed := floatValOK(m, "utilization")
			if !hasUsed {
				used, hasUsed = floatValOK(m, "used_percentage")
			}
			if !hasUsed {
				continue
			}
			name := firstNonEmpty(strField(m, "name"), strField(m, "id"), fmt.Sprintf("limit-%d", idx))
			resets := parseFlexTime(m["resets_at"])
			win := apitypes.QuotaWindowWeekly
			mins := 10080
			if strings.Contains(strings.ToLower(name), "5h") || strings.Contains(strings.ToLower(name), "five") {
				win = apitypes.QuotaWindow5h
				mins = 300
			}
			buckets = append(buckets, makeBucketFromUsed(name, "", name, win, mins, used, resets, ""))
		}
	}
	return buckets
}

func firstNonEmpty(vals ...string) string {
	for _, v := range vals {
		if s := strings.TrimSpace(v); s != "" {
			return s
		}
	}
	return ""
}
