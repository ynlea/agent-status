package monitor

import (
	"bufio"
	"bytes"
	"context"
	"database/sql"
	"encoding/json"
	"fmt"
	"net/http"
	"os"
	"path/filepath"
	"regexp"
	"runtime"
	"strconv"
	"strings"
	"time"

	_ "modernc.org/sqlite"

	"github.com/ynlea/agent-status/pkg/apitypes"
)

// ==================== 4. Sourcegraph Amp ====================

type AmpQuotaProvider struct {
	runCmd      func(ctx context.Context, bin string, args []string) ([]byte, []byte, error)
	apiEndpoint string
}

func (p *AmpQuotaProvider) Agent() string { return "amp" }

func (p *AmpQuotaProvider) Fetch(ctx context.Context, env QuotaFetchEnv) QuotaFetchResult {
	now := env.now()
	bin, binErr := env.lookPath("amp")
	apiKey := strings.TrimSpace(env.getenv("AMP_API_KEY"))

	// 1) 优先调用本机 amp usage 命令（不直接读取凭据）。
	if binErr == nil && bin != "" {
		var stdout, stderr []byte
		var err error
		if p.runCmd != nil {
			stdout, stderr, err = p.runCmd(ctx, bin, []string{"usage"})
		} else {
			stdout, stderr, err = runSafeCommand(ctx, 15*time.Second, bin, []string{"usage"}, nil, nil)
		}
		text := string(stdout)
		if err == nil && strings.TrimSpace(text) != "" {
			if snap, ok := parseAmpDisplayText(text, now); ok {
				snap.Source = "cli"
				return QuotaFetchResult{
					Snapshot:   snap,
					Diagnostic: apitypes.QuotaDiagnostic{Agent: "amp", Installed: true, LoggedIn: true, Source: "cli", Status: "ok"},
					Reportable: true,
				}
			}
		}
		combined := strings.ToLower(text + "\n" + string(stderr))
		if strings.Contains(combined, "sign in") || strings.Contains(combined, "not logged in") || strings.Contains(combined, "amp login") {
			if apiKey == "" {
				return QuotaFetchResult{
					Diagnostic: apitypes.QuotaDiagnostic{Agent: "amp", Installed: true, LoggedIn: false, Source: "cli", Status: "not_logged_in", Message: "Amp CLI 未登录"},
				}
			}
		}
	}

	// 2) 若配置了 AMP_API_KEY，直连余额接口。
	if apiKey != "" {
		endpoint := p.apiEndpoint
		if endpoint == "" {
			endpoint = "https://ampcode.com/api/internal?userDisplayBalanceInfo"
		}
		code, body, hdr, err := httpDoJSON(ctx, env.httpClient(), http.MethodPost, endpoint, map[string]string{
			"Authorization": "Bearer " + apiKey,
			"Accept":        "application/json",
			"Content-Type":  "application/json",
		}, []byte(`{}`))
		if err == nil && code == 200 {
			var doc struct {
				Result struct {
					DisplayText string `json:"displayText"`
				} `json:"result"`
				DisplayText string `json:"displayText"`
			}
			_ = json.Unmarshal(body, &doc)
			txt := firstNonEmpty(doc.Result.DisplayText, doc.DisplayText, string(body))
			if snap, ok := parseAmpDisplayText(txt, now); ok {
				if snap.AccountKey == "" || snap.AccountKey == "default" {
					snap.AccountKey, snap.AccountLabel = resolveQuotaAccount("amp", "", "", "", apiKey)
				}
				snap.Source = "api"
				return QuotaFetchResult{
					Snapshot:   snap,
					Diagnostic: apitypes.QuotaDiagnostic{Agent: "amp", Installed: true, LoggedIn: true, Source: "api", Status: "ok"},
					Reportable: true,
				}
			}
		}
		if code == 401 || code == 403 {
			accKey, accLabel := resolveQuotaAccount("amp", "", "", "", apiKey)
			return QuotaFetchResult{
				Snapshot: apitypes.AgentQuotaSnapshot{
					Agent: "amp", AccountKey: accKey, AccountLabel: accLabel, Source: "api",
					Status: apitypes.QuotaStatusAuthExpired, ErrorReason: "Amp 访问令牌已失效", CapturedAt: now,
				},
				Diagnostic: apitypes.QuotaDiagnostic{Agent: "amp", Installed: true, LoggedIn: false, Source: "api", Status: "auth_expired", Message: "Amp 令牌无效或已过期"},
				Reportable: true,
			}
		}
		if code == 429 {
			return QuotaFetchResult{
				Diagnostic: apitypes.QuotaDiagnostic{Agent: "amp", Installed: true, LoggedIn: true, Source: "api", Status: "rate_limited", Message: "Amp 接口限流"},
				RetryAfter: parseRetryAfter(hdr.Get("Retry-After"), now),
			}
		}
	}

	if binErr != nil {
		return QuotaFetchResult{
			Diagnostic: apitypes.QuotaDiagnostic{Agent: "amp", Installed: false, LoggedIn: false, Status: "not_installed", Message: "未检测到 amp 命令"},
		}
	}
	return QuotaFetchResult{
		Diagnostic: apitypes.QuotaDiagnostic{Agent: "amp", Installed: true, LoggedIn: false, Source: "cli", Status: "not_logged_in", Message: "Amp 未检测到有效额度"},
	}
}

var (
	ampSignedInRe   = regexp.MustCompile(`(?im)^\s*Signed in as\s+([^\s(]+)(?:\s+\(([^\r\n)]+)\))?\s*$`)
	ampFreeDollarRe = regexp.MustCompile(`(?im)^\s*Amp Free:\s*\$?([0-9][0-9,]*(?:\.[0-9]+)?)\s*/\s*\$?([0-9][0-9,]*(?:\.[0-9]+)?)\s+remaining`)
	ampFreePctRe    = regexp.MustCompile(`(?im)^\s*Amp Free:\s*([0-9][0-9,]*(?:\.[0-9]+)?)\s*%\s+remaining`)
	ampTierRe       = regexp.MustCompile(`(?im)^\s*Amp\s+([^\r\n]+?)\s+Tier:\s*agent\s+usage\s+\$([0-9][0-9,]*(?:\.[0-9]+)?)\s+of\s+\$([0-9][0-9,]*(?:\.[0-9]+)?)\s+remaining\b([^\r\n]*?)resets\s+upon\s+renewal\s+in\s+([0-9][0-9,]*)\s+(days?|months?)\b`)
	ampPeriodRe     = regexp.MustCompile(`\bperiod\s+(\d{4}-\d{2}-\d{2})\s+to\s+(\d{4}-\d{2}-\d{2})\b`)
	ampSubLegacyRe  = regexp.MustCompile(`(?im)^\s*(?:Amp\s+)?(.+?)\s+Subscription:\s*([0-9][0-9,]*(?:\.[0-9]+)?)\s*%\s+other\s+usage\s+and\s+([0-9][0-9,]*(?:\.[0-9]+)?)\s*%\s+orb\s+usage\s+remaining\s*-\s*resets\s+upon\s+renewal\s+in\s+([0-9][0-9,]*)\s+(days?|months?)`)
	ampIndCreditRe  = regexp.MustCompile(`(?im)^\s*Individual credits:\s*\$?([0-9][0-9,]*(?:\.[0-9]+)?)\s+remaining`)
)

func parseNum(s string) (float64, bool) {
	v, err := strconv.ParseFloat(strings.ReplaceAll(strings.TrimSpace(s), ",", ""), 64)
	if err != nil {
		return 0, false
	}
	return v, true
}

func parseAmpDisplayText(raw string, now time.Time) (apitypes.AgentQuotaSnapshot, bool) {
	text := strings.ReplaceAll(stripANSI(raw), "**", "")
	var accEmail, planTier string
	if m := ampSignedInRe.FindStringSubmatch(text); len(m) >= 2 {
		accEmail = strings.TrimSpace(m[1])
	}

	var buckets []apitypes.QuotaBucket
	if m := ampTierRe.FindStringSubmatch(text); len(m) >= 7 {
		planTier = strings.TrimSpace(m[1])
		rem, ok1 := parseNum(m[2])
		lim, ok2 := parseNum(m[3])
		if ok1 && ok2 && lim > 0 {
			var resetsAt *time.Time
			if pm := ampPeriodRe.FindStringSubmatch(m[4]); len(pm) == 3 {
				resetsAt = parseFlexTime(pm[2])
			}
			if resetsAt == nil {
				if cnt, ok := parseNum(m[5]); ok && cnt > 0 {
					unit := strings.ToLower(m[6])
					var t time.Time
					if strings.HasPrefix(unit, "month") {
						t = now.AddDate(0, int(cnt), 0)
					} else {
						t = now.Add(time.Duration(cnt) * 24 * time.Hour)
					}
					resetsAt = &t
				}
			}
			b := makeBucketFromRemaining("amp-tier-agent", planTier, "Monthly Agent", apitypes.QuotaWindowMonthly, 43200, (rem/lim)*100, resetsAt, fmt.Sprintf("renews in %s %s", m[5], m[6]))
			b.UsedValue = floatPtrVal(maxFloat(0, lim-rem))
			b.LimitValue = floatPtrVal(lim)
			b.Unit = "USD"
			buckets = append(buckets, b)
		}
	} else if m := ampSubLegacyRe.FindStringSubmatch(text); len(m) >= 6 {
		planTier = strings.TrimSpace(m[1])
		otherRem, ok1 := parseNum(m[2])
		orbRem, ok2 := parseNum(m[3])
		var resetsAt *time.Time
		if cnt, ok := parseNum(m[4]); ok && cnt > 0 {
			unit := strings.ToLower(m[5])
			var t time.Time
			if strings.HasPrefix(unit, "month") {
				t = now.AddDate(0, int(cnt), 0)
			} else {
				t = now.Add(time.Duration(cnt) * 24 * time.Hour)
			}
			resetsAt = &t
		}
		if ok1 {
			buckets = append(buckets, makeBucketFromRemaining("amp-sub-other", planTier, "Agent Usage", apitypes.QuotaWindowMonthly, 43200, otherRem, resetsAt, ""))
		}
		if ok2 {
			buckets = append(buckets, makeBucketFromRemaining("amp-sub-orb", planTier, "Orb Usage", apitypes.QuotaWindowMonthly, 43200, orbRem, resetsAt, ""))
		}
	}

	if m := ampFreeDollarRe.FindStringSubmatch(text); len(m) >= 3 {
		rem, ok1 := parseNum(m[1])
		lim, ok2 := parseNum(m[2])
		if ok1 && ok2 && lim > 0 {
			b := makeBucketFromRemaining("amp-free", "", "Amp Free", apitypes.QuotaWindowDaily, 1440, (rem/lim)*100, nil, "resets daily")
			b.UsedValue = floatPtrVal(maxFloat(0, lim-rem))
			b.LimitValue = floatPtrVal(lim)
			b.Unit = "USD"
			buckets = append(buckets, b)
		}
	} else if m := ampFreePctRe.FindStringSubmatch(text); len(m) >= 2 {
		if rem, ok := parseNum(m[1]); ok {
			buckets = append(buckets, makeBucketFromRemaining("amp-free", "", "Amp Free", apitypes.QuotaWindowDaily, 1440, rem, nil, "resets daily"))
		}
	}

	if len(buckets) == 0 {
		if m := ampIndCreditRe.FindStringSubmatch(text); len(m) >= 2 {
			if rem, ok := parseNum(m[1]); ok {
				b := apitypes.QuotaBucket{
					ID:         "amp-credits",
					Label:      "Individual Credits",
					Window:     apitypes.QuotaWindowCredits,
					LimitValue: floatPtrVal(rem),
					Unit:       "USD",
					ResetText:  fmt.Sprintf("$%.2f remaining", rem),
				}
				buckets = append(buckets, b)
			}
		}
	}

	if len(buckets) == 0 {
		return apitypes.AgentQuotaSnapshot{}, false
	}
	accKey, accLabel := resolveQuotaAccount("amp", "", accEmail, "", "")
	return apitypes.AgentQuotaSnapshot{
		Agent:        "amp",
		AccountKey:   accKey,
		AccountLabel: accLabel,
		PlanTier:     firstNonEmpty(planTier, "Amp"),
		Status:       apitypes.QuotaStatusOK,
		Buckets:      buckets,
		CapturedAt:   now,
	}, true
}

func maxFloat(a, b float64) float64 {
	if a > b {
		return a
	}
	return b
}

// ==================== 5. AWS Kiro ====================

type KiroQuotaProvider struct {
	runCmd      func(ctx context.Context, bin string, args []string) ([]byte, []byte, error)
	apiEndpoint string
}

func (p *KiroQuotaProvider) Agent() string { return "kiro" }

func (p *KiroQuotaProvider) kiroDBPaths(env QuotaFetchEnv) []string {
	home := env.home()
	var out []string
	if runtime.GOOS == "darwin" {
		out = append(out, filepath.Join(home, "Library", "Application Support", "kiro-cli", "data.sqlite3"))
	}
	if runtime.GOOS == "windows" {
		if la := strings.TrimSpace(env.getenv("LOCALAPPDATA")); la != "" {
			out = append(out, filepath.Join(la, "kiro-cli", "data.sqlite3"))
		}
	}
	if xdg := strings.TrimSpace(env.getenv("XDG_DATA_HOME")); xdg != "" {
		out = append(out, filepath.Join(xdg, "kiro-cli", "data.sqlite3"))
	}
	out = append(out, filepath.Join(home, ".local", "share", "kiro-cli", "data.sqlite3"))
	return out
}

func (p *KiroQuotaProvider) Fetch(ctx context.Context, env QuotaFetchEnv) QuotaFetchResult {
	now := env.now()
	bin, binErr := env.lookPath("kiro-cli")

	// 1) 优先只读读取 kiro-cli SQLite 中的 access_token + profile ARN 调用 GetUsageLimits（不创建空会话）。
	token, profileARN, dbFound := readKiroLocalCreds(p.kiroDBPaths(env))
	installed := binErr == nil || dbFound
	if token != "" {
		endpoint := p.apiEndpoint
		if endpoint == "" {
			endpoint = kiroEndpointForARN(profileARN)
		}
		if endpoint != "" {
			reqBody := []byte(`{}`)
			if profileARN != "" {
				reqBody, _ = json.Marshal(map[string]string{"profileArn": profileARN})
			}
			code, body, hdr, err := httpDoJSON(ctx, env.httpClient(), http.MethodPost, endpoint, map[string]string{
				"Authorization": "Bearer " + token,
				"X-Amz-Target":  "AmazonCodeWhispererService.GetUsageLimits",
				"Content-Type":  "application/x-amz-json-1.0",
				"Accept":        "application/json",
			}, reqBody)
			if err == nil && code == 200 {
				if snap, ok := parseKiroUsageLimitsJSON(body, now); ok {
					// 若额度接口未返回邮箱，且本机有 kiro-cli，则调用 whoami 补齐邮箱以统一跨机账号标识。
					if snap.AccountLabel == "" && binErr == nil && bin != "" {
						if wEmail, wUser := p.queryWhoami(ctx, bin); wEmail != "" || wUser != "" {
							snap.AccountKey, snap.AccountLabel = resolveQuotaAccount("kiro", wEmail, wUser, profileARN, token)
						}
					}
					if snap.AccountKey == "" || snap.AccountKey == "default" {
						snap.AccountKey, snap.AccountLabel = resolveQuotaAccount("kiro", "", "", profileARN, token)
					}
					return QuotaFetchResult{
						Snapshot:   snap,
						Diagnostic: apitypes.QuotaDiagnostic{Agent: "kiro", Installed: true, LoggedIn: true, Source: "api", Status: "ok"},
						Reportable: true,
					}
				}
			}
			if code == 429 {
				accKey, accLabel := resolveQuotaAccount("kiro", "", "", profileARN, token)
				return QuotaFetchResult{
					Snapshot: apitypes.AgentQuotaSnapshot{
						Agent: "kiro", AccountKey: accKey, AccountLabel: accLabel, Source: "api",
						Status: apitypes.QuotaStatusRateLimited, ErrorReason: "Kiro 额度接口限流", CapturedAt: now,
					},
					Diagnostic: apitypes.QuotaDiagnostic{Agent: "kiro", Installed: true, LoggedIn: true, Source: "api", Status: "rate_limited", Message: "Kiro 接口限流"},
					Reportable: true,
					RetryAfter: parseRetryAfter(hdr.Get("Retry-After"), now),
				}
			}
		}
	}

	// 2) 备用：调用 kiro-cli chat --no-interactive "/usage" --v2。
	if binErr == nil && bin != "" {
		var stdout, stderr []byte
		var err error
		if p.runCmd != nil {
			stdout, stderr, err = p.runCmd(ctx, bin, []string{"chat", "--no-interactive", "/usage", "--v2"})
		} else {
			stdout, stderr, err = runSafeCommand(ctx, 20*time.Second, bin, []string{"chat", "--no-interactive", "/usage", "--v2"}, nil, nil)
		}
		text := string(stdout)
		if err != nil && strings.Contains(strings.ToLower(string(stderr)), "--v2") {
			if p.runCmd != nil {
				stdout, stderr, err = p.runCmd(ctx, bin, []string{"chat", "--no-interactive", "/usage"})
			} else {
				stdout, stderr, err = runSafeCommand(ctx, 20*time.Second, bin, []string{"chat", "--no-interactive", "/usage"}, nil, nil)
			}
			text = string(stdout)
		}
		if err == nil {
			if snap, ok := parseKiroCLIText(text, now); ok {
				wEmail, wUser := p.queryWhoami(ctx, bin)
				snap.AccountKey, snap.AccountLabel = resolveQuotaAccount("kiro", wEmail, wUser, profileARN, token)
				return QuotaFetchResult{
					Snapshot:   snap,
					Diagnostic: apitypes.QuotaDiagnostic{Agent: "kiro", Installed: true, LoggedIn: true, Source: "cli", Status: "ok"},
					Reportable: true,
				}
			}
		}
		low := strings.ToLower(text + "\n" + string(stderr))
		if strings.Contains(low, "not logged in") || strings.Contains(low, "kiro-cli login") || strings.Contains(low, "authenticate") {
			return QuotaFetchResult{
				Diagnostic: apitypes.QuotaDiagnostic{Agent: "kiro", Installed: true, LoggedIn: false, Source: "cli", Status: "not_logged_in", Message: "Kiro CLI 未登录"},
			}
		}
	}

	if !installed {
		return QuotaFetchResult{
			Diagnostic: apitypes.QuotaDiagnostic{Agent: "kiro", Installed: false, LoggedIn: false, Status: "not_installed", Message: "未检测到 kiro-cli"},
		}
	}
	return QuotaFetchResult{
		Diagnostic: apitypes.QuotaDiagnostic{Agent: "kiro", Installed: true, LoggedIn: false, Status: "not_logged_in", Message: "未检测到 Kiro 登录态"},
	}
}

func kiroEndpointForARN(arn string) string {
	a := strings.TrimSpace(arn)
	if a == "" {
		return "https://codewhisperer.us-east-1.amazonaws.com/"
	}
	parts := strings.Split(a, ":")
	if len(parts) >= 4 {
		switch parts[3] {
		case "us-east-1":
			return "https://codewhisperer.us-east-1.amazonaws.com/"
		case "eu-central-1":
			return "https://q.eu-central-1.amazonaws.com/"
		default:
			return ""
		}
	}
	return ""
}

func readKiroLocalCreds(paths []string) (token, profileARN string, dbFound bool) {
	for _, p := range paths {
		if fi, err := os.Stat(p); err != nil || fi.IsDir() {
			continue
		}
		dbFound = true
		dsn := "file:" + filepath.ToSlash(p) + "?mode=ro&_pragma=query_only(ON)&_pragma=busy_timeout(1500)"
		db, err := sql.Open("sqlite", dsn)
		if err != nil {
			continue
		}
		func() {
			defer db.Close()
			for _, key := range []string{"kirocli:odic:token", "kirocli:social:token"} {
				var raw string
				if db.QueryRow(`SELECT value FROM auth_kv WHERE key=?`, key).Scan(&raw) == nil && raw != "" {
					var m map[string]interface{}
					if json.Unmarshal([]byte(raw), &m) == nil {
						if tok := strings.TrimSpace(strField(m, "access_token")); tok != "" {
							token = tok
							break
						}
					}
				}
			}
			var profRaw string
			if db.QueryRow(`SELECT value FROM state WHERE key='api.codewhisperer.profile'`).Scan(&profRaw) == nil && profRaw != "" {
				var pm map[string]interface{}
				if json.Unmarshal([]byte(profRaw), &pm) == nil {
					profileARN = strings.TrimSpace(strField(pm, "arn"))
				}
			}
		}()
		if token != "" {
			return token, profileARN, true
		}
	}
	return "", "", dbFound
}

func parseKiroUsageLimitsJSON(raw []byte, now time.Time) (apitypes.AgentQuotaSnapshot, bool) {
	var doc map[string]interface{}
	if json.Unmarshal(raw, &doc) != nil {
		return apitypes.AgentQuotaSnapshot{}, false
	}
	list, _ := doc["usageBreakdownList"].([]interface{})
	resetsAt := parseFlexTime(doc["nextDateReset"])
	var buckets []apitypes.QuotaBucket

	for _, item := range list {
		m, ok := item.(map[string]interface{})
		if !ok {
			continue
		}
		limit, hasLim := floatValOK(m, "usageLimitWithPrecision")
		if !hasLim {
			limit, hasLim = floatValOK(m, "usageLimit")
		}
		usedTotal, hasUsed := floatValOK(m, "currentUsageWithPrecision")
		if !hasUsed {
			usedTotal, hasUsed = floatValOK(m, "currentUsage")
		}
		overageUsed, _ := floatValOK(m, "currentOveragesWithPrecision")
		if overageUsed == 0 {
			overageUsed, _ = floatValOK(m, "currentOverages")
		}
		// 扣除超额消耗避免主进度条重复计数。
		planUsed := maxFloat(0, usedTotal-overageUsed)
		if hasLim && limit > 0 {
			b := makeBucketFromUsed("kiro-monthly", "", "Monthly Credits", apitypes.QuotaWindowMonthly, 43200, (planUsed/limit)*100, resetsAt, "")
			b.UsedValue = floatPtrVal(planUsed)
			b.LimitValue = floatPtrVal(limit)
			b.Unit = "credits"
			buckets = append(buckets, b)
		}
		if capVal, ok := floatValOK(m, "overageCapWithPrecision"); ok && capVal > 0 && overageUsed > 0 {
			ob := makeBucketFromUsed("kiro-overage", "", "Overage Credits", apitypes.QuotaWindowMonthly, 43200, (overageUsed/capVal)*100, resetsAt, "")
			ob.UsedValue = floatPtrVal(overageUsed)
			ob.LimitValue = floatPtrVal(capVal)
			ob.Unit = "credits"
			buckets = append(buckets, ob)
		}
		if bonuses, ok := m["bonuses"].([]interface{}); ok {
			for idx, bi := range bonuses {
				bm, ok := bi.(map[string]interface{})
				if !ok {
					continue
				}
				exp := parseFlexTime(bm["expiresAt"])
				if exp != nil && exp.Before(now) {
					continue
				}
				bLim, ok1 := floatValOK(bm, "usageLimit")
				bUsed, _ := floatValOK(bm, "currentUsage")
				if ok1 && bLim > 0 {
					label := firstNonEmpty(strField(bm, "displayName"), "Bonus Credits")
					bb := makeBucketFromUsed(fmt.Sprintf("kiro-bonus-%d", idx), "", label, apitypes.QuotaWindowCredits, 0, (bUsed/bLim)*100, exp, "")
					bb.UsedValue = floatPtrVal(bUsed)
					bb.LimitValue = floatPtrVal(bLim)
					bb.Unit = "credits"
					buckets = append(buckets, bb)
					break
				}
			}
		}
	}

	if len(buckets) == 0 {
		return apitypes.AgentQuotaSnapshot{}, false
	}
	sub := mapField(doc, "subscriptionInfo")
	planTier := firstNonEmpty(strField(sub, "subscriptionTitle"), strField(doc, "subscriptionTitle"), "Kiro")
	userInfo := mapField(doc, "userInfo")
	if userInfo == nil {
		userInfo = mapField(doc, "user_info")
	}
	email := strField(userInfo, "email")
	userID := idStringField(userInfo, "userId", "user_id")
	accKey, accLabel := resolveQuotaAccount("kiro", email, "", userID, "")
	return apitypes.AgentQuotaSnapshot{
		Agent:        "kiro",
		AccountKey:   accKey,
		AccountLabel: accLabel,
		PlanTier:     planTier,
		Source:       "api",
		Status:       apitypes.QuotaStatusOK,
		Buckets:      buckets,
		CapturedAt:   now,
	}, true
}

var (
	kiroWhoamiEmailRe = regexp.MustCompile(`[A-Za-z0-9._%+\-]+@[A-Za-z0-9.\-]+\.[A-Za-z]{2,}`)
	kiroWhoamiUserRe  = regexp.MustCompile(`(?im)^\s*(?:username|user|account|identity)\s*[:=]\s*([^\s\r\n]+)`)
)

func (p *KiroQuotaProvider) queryWhoami(ctx context.Context, bin string) (email, username string) {
	var stdout []byte
	var err error
	if p.runCmd != nil {
		stdout, _, err = p.runCmd(ctx, bin, []string{"whoami"})
	} else {
		stdout, _, err = runSafeCommand(ctx, 5*time.Second, bin, []string{"whoami"}, nil, nil)
	}
	if err != nil || len(bytes.TrimSpace(stdout)) == 0 {
		return "", ""
	}
	return parseKiroWhoamiText(string(stdout))
}

func parseKiroWhoamiText(raw string) (email, username string) {
	text := strings.TrimSpace(stripANSI(raw))
	if text == "" {
		return "", ""
	}
	if m := kiroWhoamiEmailRe.FindString(text); m != "" {
		return strings.TrimSpace(m), ""
	}
	if m := kiroWhoamiUserRe.FindStringSubmatch(text); len(m) >= 2 {
		return "", strings.TrimSpace(m[1])
	}
	return "", ""
}

var (
	kiroPlanLineRe  = regexp.MustCompile(`(?im)(?:Plan:\s*|\|\s*)(KIRO[^\r\n|┃]*)`)
	kiroBarPctRe    = regexp.MustCompile(`([0-9]+(?:\.[0-9]+)?)\s*%\s*\(resets on\s+(\d{2}/\d{2})\)`)
	kiroCoveredRe   = regexp.MustCompile(`(?i)\(([0-9.,]+)\s+of\s+([0-9.,]+)\s+covered in plan\)`)
	kiroBonusLineRe = regexp.MustCompile(`(?i)([0-9.,]+)\s*/\s*([0-9.,]+)\s+credits used`)
)

func parseKiroCLIText(raw string, now time.Time) (apitypes.AgentQuotaSnapshot, bool) {
	text := stripANSI(raw)
	plan := "Kiro"
	if m := kiroPlanLineRe.FindStringSubmatch(text); len(m) >= 2 {
		plan = strings.TrimSpace(m[1])
	}
	var buckets []apitypes.QuotaBucket
	if m := kiroBarPctRe.FindStringSubmatch(text); len(m) >= 3 {
		if usedPct, ok := parseNum(m[1]); ok {
			var resetsAt *time.Time
			if t, err := time.Parse("01/02", m[2]); err == nil {
				cand := time.Date(now.Year(), t.Month(), t.Day(), 0, 0, 0, 0, time.UTC)
				if !cand.After(now) {
					cand = cand.AddDate(1, 0, 0)
				}
				resetsAt = &cand
			}
			b := makeBucketFromUsed("kiro-monthly", "", "Monthly Credits", apitypes.QuotaWindowMonthly, 43200, usedPct, resetsAt, "resets on "+m[2])
			if cm := kiroCoveredRe.FindStringSubmatch(text); len(cm) >= 3 {
				if u, ok1 := parseNum(cm[1]); ok1 {
					b.UsedValue = floatPtrVal(u)
				}
				if l, ok2 := parseNum(cm[2]); ok2 {
					b.LimitValue = floatPtrVal(l)
				}
				b.Unit = "credits"
			}
			buckets = append(buckets, b)
		}
	}
	if m := kiroBonusLineRe.FindStringSubmatch(text); len(m) >= 3 {
		u, ok1 := parseNum(m[1])
		l, ok2 := parseNum(m[2])
		if ok1 && ok2 && l > 0 {
			b := makeBucketFromUsed("kiro-bonus", "", "Bonus Credits", apitypes.QuotaWindowCredits, 0, (u/l)*100, nil, "")
			b.UsedValue = floatPtrVal(u)
			b.LimitValue = floatPtrVal(l)
			b.Unit = "credits"
			buckets = append(buckets, b)
		}
	}
	if len(buckets) == 0 {
		return apitypes.AgentQuotaSnapshot{}, false
	}
	return apitypes.AgentQuotaSnapshot{
		Agent:      "kiro",
		AccountKey: "default",
		PlanTier:   plan,
		Source:     "cli",
		Status:     apitypes.QuotaStatusOK,
		Buckets:    buckets,
		CapturedAt: now,
	}, true
}

// ==================== 6. Grok Build CLI (SuperGrok) ====================

type GrokQuotaProvider struct {
	runRPC      func(ctx context.Context, bin string) ([]byte, error)
	apiEndpoint string
}

func (p *GrokQuotaProvider) Agent() string { return "grok" }

func (p *GrokQuotaProvider) authFilePath(env QuotaFetchEnv) string {
	if h := strings.TrimSpace(env.getenv("GROK_HOME")); h != "" {
		return filepath.Join(h, "auth.json")
	}
	return filepath.Join(env.home(), ".grok", "auth.json")
}

func (p *GrokQuotaProvider) Fetch(ctx context.Context, env QuotaFetchEnv) QuotaFetchResult {
	now := env.now()
	bin, binErr := env.lookPath("grok")
	authTok, email, userID, planHint, expired, hasAuth := readGrokAuthFile(p.authFilePath(env), now)
	if envTok := strings.TrimSpace(env.getenv("GROK_OAUTH_TOKEN")); envTok != "" && !strings.HasPrefix(envTok, "xai-") {
		authTok = envTok
		if email == "" {
			email = extractJWTEmail(envTok)
		}
		if userID == "" {
			userID = extractJWTSubject(envTok)
		}
		expired = false
		hasAuth = true
	}
	installed := binErr == nil || hasAuth

	// 1) 优先尝试 grok agent stdio ACP JSON-RPC _x.ai/billing。
	if binErr == nil && bin != "" {
		var billingRaw []byte
		var err error
		if p.runRPC != nil {
			billingRaw, err = p.runRPC(ctx, bin)
		} else {
			billingRaw, err = queryGrokAgentRPC(ctx, bin)
		}
		if err == nil && len(billingRaw) > 0 {
			if snap, ok := parseGrokBillingJSON(billingRaw, email, planHint, "rpc", now); ok {
				if snap.AccountKey == "" || snap.AccountKey == "default" {
					snap.AccountKey, snap.AccountLabel = resolveQuotaAccount("grok", email, "", userID, authTok)
				}
				return QuotaFetchResult{
					Snapshot:   snap,
					Diagnostic: apitypes.QuotaDiagnostic{Agent: "grok", Installed: true, LoggedIn: true, Source: "rpc", Status: "ok"},
					Reportable: true,
				}
			}
		}
	}

	// 2) 备用：使用 ~/.grok/auth.json 中的未过期 bearer 令牌调用 cli-chat-proxy.grok.com/v1/billing?format=credits。
	if authTok != "" && !expired {
		endpoint := p.apiEndpoint
		if endpoint == "" {
			endpoint = "https://cli-chat-proxy.grok.com/v1/billing?format=credits"
		}
		code, body, hdr, err := httpDoJSON(ctx, env.httpClient(), http.MethodGet, endpoint, map[string]string{
			"Authorization":   "Bearer " + authTok,
			"x-xai-token-auth": "xai-grok-cli",
			"Accept":          "application/json",
		}, nil)
		if err == nil && code == 200 {
			if snap, ok := parseGrokBillingJSON(body, email, planHint, "oauth", now); ok {
				if snap.AccountKey == "" || snap.AccountKey == "default" {
					snap.AccountKey, snap.AccountLabel = resolveQuotaAccount("grok", email, "", userID, authTok)
				}
				return QuotaFetchResult{
					Snapshot:   snap,
					Diagnostic: apitypes.QuotaDiagnostic{Agent: "grok", Installed: true, LoggedIn: true, Source: "oauth", Status: "ok"},
					Reportable: true,
				}
			}
		}
		if code == 401 || code == 403 {
			accKey, accLabel := resolveQuotaAccount("grok", email, "", userID, authTok)
			return QuotaFetchResult{
				Snapshot: apitypes.AgentQuotaSnapshot{
					Agent: "grok", AccountKey: accKey, AccountLabel: accLabel,
					Source: "oauth", Status: apitypes.QuotaStatusAuthExpired, ErrorReason: "Grok 登录已过期，请运行 grok login", CapturedAt: now,
				},
				Diagnostic: apitypes.QuotaDiagnostic{Agent: "grok", Installed: true, LoggedIn: false, Source: "oauth", Status: "auth_expired", Message: "Grok 令牌失效"},
				Reportable: true,
			}
		}
		if code == 429 {
			return QuotaFetchResult{
				Diagnostic: apitypes.QuotaDiagnostic{Agent: "grok", Installed: true, LoggedIn: true, Source: "oauth", Status: "rate_limited", Message: "Grok 接口限流"},
				RetryAfter: parseRetryAfter(hdr.Get("Retry-After"), now),
			}
		}
	} else if hasAuth && expired {
		accKey, accLabel := resolveQuotaAccount("grok", email, "", userID, authTok)
		return QuotaFetchResult{
			Snapshot: apitypes.AgentQuotaSnapshot{
				Agent: "grok", AccountKey: accKey, AccountLabel: accLabel,
				Source: "oauth", Status: apitypes.QuotaStatusAuthExpired, ErrorReason: "Grok 登录令牌已过期，请运行 grok login", CapturedAt: now,
			},
			Diagnostic: apitypes.QuotaDiagnostic{Agent: "grok", Installed: true, LoggedIn: false, Source: "oauth", Status: "auth_expired", Message: "Grok 本地令牌已过期"},
			Reportable: true,
		}
	}

	if !installed {
		return QuotaFetchResult{
			Diagnostic: apitypes.QuotaDiagnostic{Agent: "grok", Installed: false, LoggedIn: false, Status: "not_installed", Message: "未检测到 grok 命令"},
		}
	}
	return QuotaFetchResult{
		Diagnostic: apitypes.QuotaDiagnostic{Agent: "grok", Installed: true, LoggedIn: false, Status: "not_logged_in", Message: "Grok 未登录"},
	}
}

func readGrokAuthFile(path string, now time.Time) (token, email, userID, planHint string, expired, found bool) {
	raw, err := os.ReadFile(path)
	if err != nil {
		return "", "", "", "", false, false
	}
	var doc map[string]interface{}
	if json.Unmarshal(raw, &doc) != nil {
		return "", "", "", "", false, false
	}
	var entry map[string]interface{}
	for k, v := range doc {
		if strings.HasPrefix(k, "https://auth.x.ai") {
			if m, ok := v.(map[string]interface{}); ok {
				entry = m
				break
			}
		}
	}
	if entry == nil {
		if v, ok := doc["https://accounts.x.ai/sign-in"].(map[string]interface{}); ok {
			entry = v
		}
	}
	if entry == nil {
		return "", "", "", "", false, false
	}
	token = strings.TrimSpace(strField(entry, "key"))
	email = firstNonEmpty(strField(entry, "email"), extractJWTEmail(token))
	userID = firstNonEmpty(idStringField(entry, "user_id", "userId", "account_id", "sub"), extractJWTSubject(token))
	planHint = strings.TrimSpace(strField(entry, "auth_mode"))
	if exp := parseFlexTime(entry["expires_at"]); exp != nil && exp.Before(now) {
		expired = true
	}
	return token, email, userID, planHint, expired, token != ""
}

func queryGrokAgentRPC(ctx context.Context, bin string) ([]byte, error) {
	stdinLines := strings.Join([]string{
		`{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"1","clientCapabilities":{"fs":{"readTextFile":false,"writeTextFile":false},"terminal":false}}}`,
		`{"jsonrpc":"2.0","id":2,"method":"_x.ai/billing","params":{}}`,
	}, "\n") + "\n"
	stdout, _, err := runSafeCommand(ctx, 12*time.Second, bin, []string{"agent", "stdio"}, nil, []byte(stdinLines))
	if err != nil && len(stdout) == 0 {
		return nil, err
	}
	sc := bufio.NewScanner(bytes.NewReader(stdout))
	for sc.Scan() {
		var msg map[string]interface{}
		if json.Unmarshal(sc.Bytes(), &msg) != nil {
			continue
		}
		if id, ok := floatValOK(msg, "id"); ok && int(id) == 2 {
			if res := msg["result"]; res != nil {
				return json.Marshal(res)
			}
		}
	}
	return nil, fmt.Errorf("no grok billing result")
}

func parseGrokBillingJSON(raw []byte, email, planHint, source string, now time.Time) (apitypes.AgentQuotaSnapshot, bool) {
	var doc map[string]interface{}
	if json.Unmarshal(raw, &doc) != nil {
		return apitypes.AgentQuotaSnapshot{}, false
	}
	planTier := firstNonEmpty(strField(doc, "subscription_tier"), strField(doc, "subscriptionTier"), planHint, "SuperGrok")
	var buckets []apitypes.QuotaBucket

	// 新格式：config.creditUsagePercent + currentPeriod.start/end
	if cfg := mapField(doc, "config"); cfg != nil {
		var usedPct float64
		hasPct := false
		if v, ok := floatValOK(cfg, "creditUsagePercent"); ok {
			usedPct = v
			hasPct = true
		} else if usedObj := mapField(cfg, "onDemandUsed"); usedObj != nil {
			if capObj := mapField(cfg, "onDemandCap"); capObj != nil {
				u, ok1 := floatValOK(usedObj, "val")
				c, ok2 := floatValOK(capObj, "val")
				if ok1 && ok2 && c > 0 {
					usedPct = (u / c) * 100
					hasPct = true
				}
			}
		}
		if hasPct {
			period := mapField(cfg, "currentPeriod")
			start := parseFlexTime(period["start"])
			end := parseFlexTime(period["end"])
			if end == nil {
				end = parseFlexTime(cfg["billingPeriodEnd"])
			}
			win := apitypes.QuotaWindowWeekly
			mins := 10080
			label := "Weekly Credits"
			if start != nil && end != nil && end.After(*start) {
				durMins := int(end.Sub(*start).Minutes())
				win, label = classifyWindowByMinutes(durMins)
				mins = durMins
			}
			buckets = append(buckets, makeBucketFromUsed("grok-credits", "", label, win, mins, usedPct, end, ""))
		}
	}

	// 旧格式：monthlyLimit.val + usage.totalUsed.val + billingCycle
	if len(buckets) == 0 {
		limObj := mapField(doc, "monthlyLimit")
		usageObj := mapField(doc, "usage")
		usedObj := mapField(usageObj, "totalUsed")
		lim, ok1 := floatValOK(limObj, "val")
		used, ok2 := floatValOK(usedObj, "val")
		if ok1 && ok2 && lim > 0 {
			bc := mapField(doc, "billingCycle")
			end := parseFlexTime(bc["billingPeriodEnd"])
			b := makeBucketFromUsed("grok-monthly", "", "Monthly Credits", apitypes.QuotaWindowMonthly, 43200, (used/lim)*100, end, "")
			b.UsedValue = floatPtrVal(used)
			b.LimitValue = floatPtrVal(lim)
			b.Unit = "credits"
			buckets = append(buckets, b)
		}
	}

	if len(buckets) == 0 {
		return apitypes.AgentQuotaSnapshot{}, false
	}
	docEmail := firstNonEmpty(email, strField(doc, "email"), strField(mapField(doc, "user"), "email"))
	docUserID := firstNonEmpty(idStringField(doc, "user_id", "userId", "account_id"), idStringField(mapField(doc, "user"), "id", "user_id", "userId"))
	accKey, accLabel := resolveQuotaAccount("grok", docEmail, "", docUserID, "")
	return apitypes.AgentQuotaSnapshot{
		Agent:        "grok",
		AccountKey:   accKey,
		AccountLabel: accLabel,
		PlanTier:     planTier,
		Source:       source,
		Status:       apitypes.QuotaStatusOK,
		Buckets:      buckets,
		CapturedAt:   now,
	}, true
}
