package monitor

import (
	"context"
	"encoding/base64"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/ynlea/agent-status/pkg/apitypes"
)

func TestQuotaParsersPhase1(t *testing.T) {
	now := time.Date(2026, 12, 6, 14, 0, 0, 0, time.UTC)

	t.Run("antigravity_usage_json", func(t *testing.T) {
		sample := `{"status":"SUCCESS","command":{"name":"usage","data":{"groups":[
			{"name":"Gemini Models","buckets":[
				{"id":"gemini-weekly","name":"Weekly Limit Remaining","window":"weekly","remaining_fraction":0.988,"reset_time":"2026-12-13T01:14:50Z"},
				{"id":"gemini-5h","name":"Five Hour Limit Remaining","window":"5h","remaining_fraction":0.85,"reset_time":"2026-12-06T18:14:50Z"}
			]},
			{"name":"Claude and GPT models","buckets":[
				{"id":"3p-weekly","name":"Weekly Limit Remaining","window":"weekly","remaining_fraction":1,"reset_time":"1970-01-01T00:00:00Z"},
				{"id":"3p-5h","name":"Five Hour Limit Remaining","window":"5h","remaining_fraction":1,"reset_time":"1970-01-01T00:00:00Z"}
			]}
		]}}}`
		buckets, err := parseAgyUsageJSON([]byte(sample))
		if err != nil {
			t.Fatalf("parseAgyUsageJSON: %v", err)
		}
		if len(buckets) != 4 {
			t.Fatalf("expected 4 buckets, got %d", len(buckets))
		}
		if buckets[0].Idle || buckets[1].Idle {
			t.Fatalf("gemini group should not be idle")
		}
		if !buckets[2].Idle || !buckets[3].Idle {
			t.Fatalf("untouched 3p group should be marked idle")
		}
		if *buckets[1].RemainingPct != 85 || buckets[1].WindowMinutes != 300 {
			t.Fatalf("unexpected gemini-5h bucket: %+v", buckets[1])
		}
	})

	t.Run("codex_rollout_skips_null_premium_snapshot", func(t *testing.T) {
		dir := t.TempDir()
		f := filepath.Join(dir, "rollout-2026-12-06-abc.jsonl")
		lines := strings.Join([]string{
			`{"timestamp":"2026-12-06T13:50:00Z","type":"event_msg","payload":{"type":"token_count","rate_limits":{"limit_id":"codex","plan_type":"plus","primary":{"used_percent":42.5,"window_minutes":300,"resets_at":1796570000},"secondary":{"used_percent":70,"window_minutes":10080,"resets_at":1797000000}}}}`,
			`{"timestamp":"2026-12-06T13:55:00Z","type":"event_msg","payload":{"type":"token_count","rate_limits":{"limit_id":"premium","primary":null,"secondary":null}}}`,
		}, "\n") + "\n"
		if err := os.WriteFile(f, []byte(lines), 0o600); err != nil {
			t.Fatal(err)
		}
		snap, ts, ok := extractCodexRateLimitsFromRollout(f)
		if !ok {
			t.Fatalf("expected codex rate limits")
		}
		if ts.Hour() != 13 || ts.Minute() != 50 {
			t.Fatalf("unexpected timestamp: %v", ts)
		}
		if len(snap.Buckets) != 2 || *snap.Buckets[0].UsedPct != 42.5 || snap.Buckets[0].Window != apitypes.QuotaWindow5h {
			t.Fatalf("unexpected codex buckets: %+v", snap.Buckets)
		}
	})

	t.Run("codex_wham_json", func(t *testing.T) {
		raw := `{"plan_type":"pro","rate_limit":{"primary_window":{"used_percent":25,"limit_window_seconds":604800,"reset_at":1797000000}}}`
		buckets, plan := parseCodexWhamJSON([]byte(raw))
		if plan != "pro" || len(buckets) != 1 || buckets[0].Window != apitypes.QuotaWindowWeekly {
			t.Fatalf("expected weekly window for primary slot on Pro plan, got plan=%q buckets=%+v", plan, buckets)
		}
	})

	t.Run("claude_statusline_push_and_oauth", func(t *testing.T) {
		pushDir := t.TempDir()
		stdinJSON := `{"session_id":"s1","rate_limits":{"five_hour":{"used_percentage":51,"resets_at":1796570000},"seven_day":{"used_percentage":25,"resets_at":1797000000}}}`
		if !ProcessStatuslineQuota("claude", pushDir, strings.NewReader(stdinJSON), now) {
			t.Fatalf("expected statusline push to succeed")
		}
		p := &ClaudeQuotaProvider{}
		res := p.Fetch(context.Background(), QuotaFetchEnv{
			HomeDir:  t.TempDir(),
			PushDir:  pushDir,
			Now:      now.Add(2 * time.Minute),
			Getenv:   func(string) string { return "" },
			LookPath: func(string) (string, error) { return "", os.ErrNotExist },
		})
		if !res.Reportable || res.Snapshot.Source != "statusline" || len(res.Snapshot.Buckets) != 2 {
			t.Fatalf("unexpected claude push result: %+v", res)
		}
		if *res.Snapshot.Buckets[0].RemainingPct != 49 {
			t.Fatalf("expected 49%% remaining, got %v", *res.Snapshot.Buckets[0].RemainingPct)
		}

		// OAuth 429 限流应返回 RetryAfter。
		srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			w.Header().Set("Retry-After", "360")
			w.WriteHeader(http.StatusTooManyRequests)
		}))
		defer srv.Close()

		home := t.TempDir()
		_ = os.MkdirAll(filepath.Join(home, ".claude"), 0o700)
		_ = os.WriteFile(filepath.Join(home, ".claude", ".credentials.json"),
			[]byte(`{"claudeAiOauth":{"accessToken":"tok","subscriptionType":"max"}}`), 0o600)
		p2 := &ClaudeQuotaProvider{oauthEndpoint: srv.URL}
		res429 := p2.Fetch(context.Background(), QuotaFetchEnv{
			HomeDir:    home,
			PushDir:    t.TempDir(),
			HTTPClient: srv.Client(),
			Now:        now,
			Force:      true,
			Getenv:     func(string) string { return "" },
			LookPath:   func(string) (string, error) { return "", os.ErrNotExist },
		})
		if !res429.Reportable || res429.Snapshot.Status != apitypes.QuotaStatusRateLimited || res429.RetryAfter != 6*time.Minute {
			t.Fatalf("unexpected 429 result: %+v", res429)
		}
	})
}

func TestQuotaParsersPhase2(t *testing.T) {
	now := time.Date(2026, 12, 6, 14, 0, 0, 0, time.UTC)

	t.Run("amp_display_text", func(t *testing.T) {
		txt := "Signed in as alice@example.com (Acme)\nAmp Pro Tier: agent usage $18.50 of $25.00 remaining (period 2026-12-01 to 2027-01-01) resets upon renewal in 25 days\nAmp Free: 80% remaining today (resets daily)\n"
		snap, ok := parseAmpDisplayText(txt, now)
		if !ok || len(snap.Buckets) != 2 || snap.AccountLabel != "al***@example.com" {
			t.Fatalf("unexpected amp snap: ok=%v %+v", ok, snap)
		}
	})

	t.Run("kiro_api_and_cli", func(t *testing.T) {
		apiJSON := `{"nextDateReset":1798761600,"subscriptionInfo":{"subscriptionTitle":"KIRO PRO+"},"usageBreakdownList":[{"usageLimitWithPrecision":500,"currentUsageWithPrecision":125,"currentOveragesWithPrecision":25}]}`
		snap, ok := parseKiroUsageLimitsJSON([]byte(apiJSON), now)
		if !ok || len(snap.Buckets) != 1 || *snap.Buckets[0].UsedPct != 20 {
			t.Fatalf("expected overage subtracted (100/500 = 20%%), got %+v", snap)
		}

		cliOut := "| KIRO FREE |\nMonthly credits:\n████████ 64% (resets on 01/01)\n(32.00 of 50 covered in plan)\nBonus credits:\n10.00/100 credits used, expires in 88 days\n"
		snap2, ok2 := parseKiroCLIText(cliOut, now)
		if !ok2 || len(snap2.Buckets) != 2 || *snap2.Buckets[0].UsedPct != 64 {
			t.Fatalf("unexpected kiro cli snap: ok=%v %+v", ok2, snap2)
		}
	})

	t.Run("grok_billing", func(t *testing.T) {
		raw := `{"subscription_tier":"SuperGrok Heavy","config":{"creditUsagePercent":33.5,"currentPeriod":{"start":"2026-12-01T00:00:00Z","end":"2026-12-08T00:00:00Z"}}}`
		snap, ok := parseGrokBillingJSON([]byte(raw), "bob@x.ai", "", "rpc", now)
		if !ok || len(snap.Buckets) != 1 || snap.Buckets[0].Window != apitypes.QuotaWindowWeekly || *snap.Buckets[0].UsedPct != 33.5 {
			t.Fatalf("unexpected grok snap: ok=%v %+v", ok, snap)
		}
	})

	t.Run("copilot_json", func(t *testing.T) {
		raw := `{"copilot_plan":"individual","quota_reset_date":"2027-01-01","quota_snapshots":{"premium_interactions":{"percent_remaining":72.5,"entitlement":300,"remaining":217},"chat":{"unlimited":true}}}`
		snap, ok, _ := parseCopilotUsageJSON([]byte(raw), "octocat", now)
		if !ok || len(snap.Buckets) != 1 || *snap.Buckets[0].RemainingPct != 72.5 {
			t.Fatalf("unexpected copilot snap: ok=%v %+v", ok, snap)
		}
	})

	t.Run("cline_limits", func(t *testing.T) {
		raw := `{"success":true,"data":{"limits":[{"type":"five_hour","percentUsed":40,"resetsAt":"2026-12-06T18:00:00Z"},{"type":"weekly","percentUsed":15,"resetsAt":"2026-12-12T00:00:00Z"}]}}`
		buckets := parseClineLimitsJSON([]byte(raw))
		if len(buckets) != 2 || *buckets[0].UsedPct != 40 || buckets[1].Window != apitypes.QuotaWindowWeekly {
			t.Fatalf("unexpected cline buckets: %+v", buckets)
		}
	})

	t.Run("kilo_trpc", func(t *testing.T) {
		raw := `[{"result":{"data":{"json":{"creditBlocks":[{"amount_mUsd":20000000,"balance_mUsd":15000000}]}}}},{"result":{"data":{"json":{"subscription":{"tier":"Pro","currentPeriodUsageUsd":12.5,"currentPeriodBaseCreditsUsd":50,"nextBillingAt":"2027-01-01T00:00:00Z"}}}}}]`
		buckets, plan := parseKiloTRPCJSON([]byte(raw))
		if plan != "Pro" || len(buckets) != 2 || *buckets[0].RemainingPct != 75 || *buckets[1].UsedPct != 25 {
			t.Fatalf("unexpected kilo result: plan=%q buckets=%+v", plan, buckets)
		}
	})

	t.Run("opencode_go", func(t *testing.T) {
		raw := `{"usage":{"rolling":{"usagePercent":30,"resetInSec":7200},"weekly":{"usagePercent":12,"resetInSec":300000}}}`
		buckets := parseOpenCodeGoJSON([]byte(raw), now)
		if len(buckets) != 2 || *buckets[0].UsedPct != 30 || buckets[0].ResetsAt == nil {
			t.Fatalf("unexpected opencode buckets: %+v", buckets)
		}
	})

	t.Run("kimi_code", func(t *testing.T) {
		raw := `{"usage":{"limit":"2048","used":"512","remaining":"1536","resetTime":"2026-12-13T00:00:00Z"},"limits":[{"window":{"duration":300,"timeUnit":"TIME_UNIT_MINUTE"},"detail":{"limit":"200","used":"50","remaining":"150","resetTime":"2026-12-06T18:00:00Z"}}]}`
		buckets, _ := parseKimiUsageJSON([]byte(raw))
		if len(buckets) != 2 || *buckets[0].UsedPct != 25 || *buckets[1].UsedPct != 25 {
			t.Fatalf("unexpected kimi buckets: %+v", buckets)
		}
	})

	t.Run("droid_billing", func(t *testing.T) {
		raw := `{"planName":"Pro","fiveHour":{"usedPercent":18,"resetsAt":"2026-12-06T19:00:00Z"},"weekly":{"usedPercent":44}}`
		buckets, plan := parseDroidBillingJSON([]byte(raw))
		if plan != "Pro" || len(buckets) != 2 || *buckets[0].UsedPct != 18 {
			t.Fatalf("unexpected droid buckets: %+v", buckets)
		}
	})

	t.Run("hermes_nous", func(t *testing.T) {
		raw := `{"user":{"email":"dev@nous.ai"},"subscription":{"plan":"Ultra","monthly_credits":100,"credits_remaining":78.5,"current_period_end":"2027-01-01T00:00:00Z"}}`
		snap, ok := parseHermesAccountJSON([]byte(raw), now)
		if !ok || snap.PlanTier != "Ultra" || len(snap.Buckets) != 1 || *snap.Buckets[0].RemainingPct != 78.5 {
			t.Fatalf("unexpected hermes snap: ok=%v %+v", ok, snap)
		}
	})

	t.Run("zcode_glm", func(t *testing.T) {
		raw := `{"data":{"planName":"GLM Pro","limits":[{"type":"TOKENS_LIMIT","unit":3,"number":5,"percentage":22,"nextResetTime":1796574000000}]}}`
		buckets, plan := parseZCodeQuotaJSON([]byte(raw), now)
		if plan != "GLM Pro" || len(buckets) != 1 || buckets[0].Window != apitypes.QuotaWindow5h || *buckets[0].UsedPct != 22 {
			t.Fatalf("unexpected zcode buckets: plan=%q buckets=%+v", plan, buckets)
		}
	})

	t.Run("gemini_quota", func(t *testing.T) {
		raw := `{"buckets":[{"modelId":"gemini-2.5-pro","remainingFraction":0.6,"resetTime":"2026-12-07T00:00:00Z"},{"modelId":"gemini-2.5-flash","remainingFraction":0.95,"resetTime":"2026-12-07T00:00:00Z"}]}`
		buckets := parseGeminiQuotaJSON([]byte(raw))
		if len(buckets) != 2 || *buckets[0].RemainingPct != 60 || *buckets[1].RemainingPct != 95 {
			t.Fatalf("unexpected gemini buckets: %+v", buckets)
		}
	})
}

type stubQuotaProvider struct {
	agent string
	fn    func() QuotaFetchResult
}

func (s *stubQuotaProvider) Agent() string { return s.agent }
func (s *stubQuotaProvider) Fetch(_ context.Context, _ QuotaFetchEnv) QuotaFetchResult {
	return s.fn()
}

func TestQuotaSyncerReportsOnlyLoggedInAndRespectsBackoff(t *testing.T) {
	var received apitypes.QuotaReportRequest
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path != "/api/v1/quotas/report" {
			t.Errorf("unexpected path: %s", r.URL.Path)
		}
		_ = json.NewDecoder(r.Body).Decode(&received)
		w.WriteHeader(http.StatusOK)
		_, _ = w.Write([]byte(`{"ok":true,"updated":1}`))
	}))
	defer srv.Close()

	cfg := &Config{
		ServerURL:      srv.URL,
		Key:            "secret",
		MachineID:      "m1",
		MachineName:    "Box",
		QuotaStateFile: filepath.Join(t.TempDir(), "quota-cache.json"),
	}
	rep := NewReporter(cfg)
	rep.Client = srv.Client()

	calls := 0
	qs := NewQuotaSyncer(cfg, rep, nil)
	qs.Env.Now = time.Date(2026, 12, 6, 14, 0, 0, 0, time.UTC)
	qs.Providers = []QuotaProvider{
		&stubQuotaProvider{
			agent: "antigravity",
			fn: func() QuotaFetchResult {
				calls++
				return QuotaFetchResult{
					Snapshot: apitypes.AgentQuotaSnapshot{
						Agent: "antigravity", AccountKey: "default", Status: apitypes.QuotaStatusOK,
						Buckets: []apitypes.QuotaBucket{makeBucketFromRemaining("g-5h", "Gemini", "5h", apitypes.QuotaWindow5h, 300, 90, nil, "")},
					},
					Diagnostic: apitypes.QuotaDiagnostic{Agent: "antigravity", Installed: true, LoggedIn: true, Status: "ok"},
					Reportable: true,
					RetryAfter: 10 * time.Minute,
				}
			},
		},
		&stubQuotaProvider{
			agent: "claude",
			fn: func() QuotaFetchResult {
				return QuotaFetchResult{
					Diagnostic: apitypes.QuotaDiagnostic{Agent: "claude", Installed: true, LoggedIn: false, Status: "not_logged_in"},
					Reportable: false,
				}
			},
		},
	}

	n, err := qs.SyncOnce(context.Background(), "", false)
	if err != nil {
		t.Fatalf("SyncOnce: %v", err)
	}
	if n != 1 || len(received.Snapshots) != 1 || received.Snapshots[0].Agent != "antigravity" {
		t.Fatalf("expected only logged-in antigravity reported, got %+v", received.Snapshots)
	}
	if len(received.Diagnostics) != 2 {
		t.Fatalf("expected 2 diagnostics, got %+v", received.Diagnostics)
	}

	// 退避期内再次非强制采集不应重复触发 provider.Fetch。
	qs.Env.Now = qs.Env.Now.Add(2 * time.Minute)
	_, err = qs.SyncOnce(context.Background(), "", false)
	if err != nil {
		t.Fatalf("SyncOnce 2: %v", err)
	}
	if calls != 1 {
		t.Fatalf("expected backoff to skip provider fetch, got calls=%d", calls)
	}
}

func makeTestJWT(claims map[string]interface{}) string {
	hdr := base64.RawURLEncoding.EncodeToString([]byte(`{"alg":"none","typ":"JWT"}`))
	raw, _ := json.Marshal(claims)
	payload := base64.RawURLEncoding.EncodeToString(raw)
	return hdr + "." + payload + ".sig"
}

func TestQuotaAccountIdentityResolution(t *testing.T) {
	k1, l1 := resolveQuotaAccount("antigravity", "ha1@gmail.com", "", "", "")
	k2, l2 := resolveQuotaAccount("antigravity", "ha2@gmail.com", "", "", "")
	k3, l3 := resolveQuotaAccount("antigravity", "HA1@Gmail.COM", "", "", "")
	if l1 != "ha***@gmail.com" || l2 != "ha***@gmail.com" || l3 != "ha***@gmail.com" {
		t.Fatalf("unexpected redacted labels: %q %q %q", l1, l2, l3)
	}
	if k1 == k2 {
		t.Fatalf("expected distinct emails with same redacted prefix to produce different AccountKey, both got %q", k1)
	}
	if k1 != k3 {
		t.Fatalf("expected case-insensitive email match, got %q vs %q", k1, k3)
	}

	// 同密钥指纹稳定且不暴露密钥原文。
	sk1, sl1 := resolveQuotaAccount("opencode", "", "", "", "secret-key-A")
	sk2, _ := resolveQuotaAccount("opencode", "", "", "", "secret-key-A")
	sk3, _ := resolveQuotaAccount("opencode", "", "", "", "secret-key-B")
	if !strings.HasPrefix(sk1, "key:") || sk1 != sk2 || sk1 == sk3 || sl1 != "" || strings.Contains(sk1, "secret-key") {
		t.Fatalf("unexpected secret key fingerprint: %q %q %q label=%q", sk1, sk2, sk3, sl1)
	}

	// 非唯一昵称不能作为合并键，仍需使用 userID 作为主键、昵称仅作展示。
	nk, nl := resolveQuotaAccountWithLabel("kimi", "", "", "u-100", "DevNick", "tok")
	if !strings.HasPrefix(nk, "id:") || nl != "DevNick" {
		t.Fatalf("expected id key with display label, got key=%q label=%q", nk, nl)
	}
}

func TestQuotaProvidersAccountExtraction(t *testing.T) {
	now := time.Date(2026, 12, 11, 13, 0, 0, 0, time.UTC)

	t.Run("antigravity_log_matches_statusline_key", func(t *testing.T) {
		logText := "I1211 13:00:37.106857 1 server_oauth.go:251] applyAuthResult: email=Alice@Example.com, authMethod=consumer, quotaProject=\n"
		email := parseAgyLogEmail([]byte(logText))
		if email != "Alice@Example.com" {
			t.Fatalf("expected Alice@Example.com, got %q", email)
		}
		logKey, logLabel := resolveQuotaAccount("antigravity", email, "", "", "")

		pushDir := t.TempDir()
		if !ProcessStatuslineQuota("antigravity", pushDir, strings.NewReader(`{"product":"antigravity","email":"alice@example.com","quota":{"gemini-5h":{"remaining_fraction":0.8}}}`), now) {
			t.Fatalf("expected antigravity statusline push to succeed")
		}
		snap, ok := readStatuslinePush(pushDir, "antigravity")
		if !ok || snap.AccountKey != logKey || snap.AccountLabel != logLabel {
			t.Fatalf("expected statusline key/label (%q,%q) to match log (%q,%q)", snap.AccountKey, snap.AccountLabel, logKey, logLabel)
		}
	})

	t.Run("copilot_login_from_api_and_gh_hosts", func(t *testing.T) {
		raw := `{"id":12345,"login":"ynlea","copilot_plan":"individual","quota_reset_date":"2027-01-01","quota_snapshots":{"premium_interactions":{"percent_remaining":50}}}`
		snap, ok, _ := parseCopilotUsageJSON([]byte(raw), "", now)
		if !ok || snap.AccountKey != "user:ynlea" || snap.AccountLabel != "ynlea" {
			t.Fatalf("expected copilot login extracted from API response, got %+v", snap)
		}
		yml := "github.com:\n    git_protocol: https\n    users:\n        ynlea:\n    user: ynlea\n"
		if u := parseGHHostsUser(yml); u != "ynlea" {
			t.Fatalf("expected ynlea from hosts.yml, got %q", u)
		}
	})

	t.Run("codex_rollout_uses_auth_json_email", func(t *testing.T) {
		home := t.TempDir()
		codexDir := filepath.Join(home, ".codex")
		sessDir := filepath.Join(codexDir, "sessions", "2026", "12", "11")
		_ = os.MkdirAll(sessDir, 0o700)
		idTok := makeTestJWT(map[string]interface{}{"email": "coder@example.com", "sub": "user-1"})
		authJSON, _ := json.Marshal(map[string]interface{}{
			"tokens": map[string]interface{}{
				"access_token": "acc-tok",
				"account_id":   "acct-1",
				"id_token":     idTok,
			},
		})
		_ = os.WriteFile(filepath.Join(codexDir, "auth.json"), authJSON, 0o600)
		rollout := `{"timestamp":"2026-12-11T12:58:00Z","type":"event_msg","payload":{"type":"token_count","rate_limits":{"limit_id":"codex","plan_type":"plus","primary":{"used_percent":20,"window_minutes":300,"resets_at":1797000000}}}}` + "\n"
		_ = os.WriteFile(filepath.Join(sessDir, "rollout-2026-12-11-1.jsonl"), []byte(rollout), 0o600)

		p := &CodexQuotaProvider{}
		res := p.Fetch(context.Background(), QuotaFetchEnv{
			HomeDir:  home,
			Now:      now,
			Getenv:   func(string) string { return "" },
			LookPath: func(string) (string, error) { return "", os.ErrNotExist },
		})
		wantKey, wantLabel := resolveQuotaAccount("codex", "coder@example.com", "", "acct-1", "acc-tok")
		if !res.Reportable || res.Snapshot.AccountKey != wantKey || res.Snapshot.AccountLabel != wantLabel {
			t.Fatalf("expected codex rollout to populate (%q,%q), got (%q,%q)", wantKey, wantLabel, res.Snapshot.AccountKey, res.Snapshot.AccountLabel)
		}
	})

	t.Run("claude_local_json_and_oauth_profile", func(t *testing.T) {
		// 1) 本地 ~/.claude.json 补齐 statusline 快照的账号。
		home := t.TempDir()
		pushDir := t.TempDir()
		_ = os.WriteFile(filepath.Join(home, ".claude.json"), []byte(`{"oauthAccount":{"emailAddress":"claude@example.com","accountUuid":"uuid-1"}}`), 0o600)
		if !ProcessStatuslineQuota("claude", pushDir, strings.NewReader(`{"rate_limits":{"five_hour":{"used_percentage":30,"resets_at":1797000000}}}`), now) {
			t.Fatalf("statusline push failed")
		}
		p := &ClaudeQuotaProvider{}
		res := p.Fetch(context.Background(), QuotaFetchEnv{
			HomeDir:  home,
			PushDir:  pushDir,
			Now:      now.Add(time.Minute),
			Getenv:   func(string) string { return "" },
			LookPath: func(string) (string, error) { return "", os.ErrNotExist },
		})
		wantKey, wantLabel := resolveQuotaAccount("claude", "claude@example.com", "", "uuid-1", "")
		if !res.Reportable || res.Snapshot.AccountKey != wantKey || res.Snapshot.AccountLabel != wantLabel {
			t.Fatalf("expected claude statusline to resolve local email (%q,%q), got (%q,%q)", wantKey, wantLabel, res.Snapshot.AccountKey, res.Snapshot.AccountLabel)
		}

		// 2) 无本地 .claude.json 时走 /api/oauth/profile。
		srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			switch r.URL.Path {
			case "/usage":
				_, _ = w.Write([]byte(`{"five_hour":{"utilization":25,"resets_at":"2026-12-11T16:00:00Z"}}`))
			case "/profile":
				_, _ = w.Write([]byte(`{"account":{"email":"claude@example.com","uuid":"uuid-1"}}`))
			default:
				w.WriteHeader(http.StatusNotFound)
			}
		}))
		defer srv.Close()

		home2 := t.TempDir()
		_ = os.MkdirAll(filepath.Join(home2, ".claude"), 0o700)
		_ = os.WriteFile(filepath.Join(home2, ".claude", ".credentials.json"), []byte(`{"claudeAiOauth":{"accessToken":"tok-c","subscriptionType":"pro"}}`), 0o600)
		p2 := &ClaudeQuotaProvider{oauthEndpoint: srv.URL + "/usage", profileEndpoint: srv.URL + "/profile"}
		res2 := p2.Fetch(context.Background(), QuotaFetchEnv{
			HomeDir:    home2,
			PushDir:    t.TempDir(),
			HTTPClient: srv.Client(),
			Now:        now,
			Force:      true,
			Getenv:     func(string) string { return "" },
			LookPath:   func(string) (string, error) { return "", os.ErrNotExist },
		})
		if !res2.Reportable || res2.Snapshot.AccountKey != wantKey || res2.Snapshot.AccountLabel != wantLabel {
			t.Fatalf("expected claude oauth profile to match local key (%q,%q), got (%q,%q)", wantKey, wantLabel, res2.Snapshot.AccountKey, res2.Snapshot.AccountLabel)
		}
	})

	t.Run("kiro_userinfo_and_whoami", func(t *testing.T) {
		apiJSON := `{"nextDateReset":1798761600,"userInfo":{"email":"kiro@example.com","userId":"k-1"},"subscriptionInfo":{"subscriptionTitle":"KIRO PRO+"},"usageBreakdownList":[{"usageLimitWithPrecision":500,"currentUsageWithPrecision":100}]}`
		snap, ok := parseKiroUsageLimitsJSON([]byte(apiJSON), now)
		wantKey, wantLabel := resolveQuotaAccount("kiro", "kiro@example.com", "", "k-1", "")
		if !ok || snap.AccountKey != wantKey || snap.AccountLabel != wantLabel {
			t.Fatalf("expected kiro userInfo email (%q,%q), got (%q,%q)", wantKey, wantLabel, snap.AccountKey, snap.AccountLabel)
		}
		if e, _ := parseKiroWhoamiText("Logged in as kiro@example.com (AWS Builder ID)\n"); e != "kiro@example.com" {
			t.Fatalf("expected whoami email kiro@example.com, got %q", e)
		}
	})

	t.Run("cline_kilo_kimi_droid_opencode_zcode", func(t *testing.T) {
		srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			switch r.URL.Path {
			case "/cline/limits":
				_, _ = w.Write([]byte(`{"success":true,"data":{"limits":[{"type":"five_hour","percentUsed":20}]}}`))
			case "/cline/me":
				_, _ = w.Write([]byte(`{"id":"u-cline","email":"cline@example.com"}`))
			case "/kilo/trpc/user.getCreditBlocks,kiloPass.getState":
				_, _ = w.Write([]byte(`[{"result":{"data":{"json":{"creditBlocks":[{"amount_mUsd":10000000,"balance_mUsd":5000000}]}}}}]`))
			case "/kilo/profile":
				_, _ = w.Write([]byte(`{"user":{"id":"u-kilo","email":"kilo@example.com","name":"KiloUser"}}`))
			case "/kimi/usages":
				_, _ = w.Write([]byte(`{"user":{"userId":"u-kimi","membership":{"level":"LEVEL_ADVANCED"}},"usage":{"limit":"100","used":"20","remaining":"80"}}`))
			case "/kimi/me":
				_, _ = w.Write([]byte(`{"user_id":"u-kimi","email":"kimi@example.com","nickname":"KimiNick","user_level_name":"Allegretto"}`))
			case "/droid/limits":
				_, _ = w.Write([]byte(`{"planName":"Pro","fiveHour":{"usedPercent":10}}`))
			case "/droid/me":
				w.WriteHeader(http.StatusNotFound)
			case "/opencode/usage":
				_, _ = w.Write([]byte(`{"usage":{"rolling":{"usagePercent":15,"resetInSec":3600}}}`))
			case "/zcode/limit":
				_, _ = w.Write([]byte(`{"data":{"level":"pro","limits":[{"type":"TOKENS_LIMIT","unit":3,"number":5,"percentage":30}]}}`))
			default:
				w.WriteHeader(http.StatusNotFound)
			}
		}))
		defer srv.Close()

		baseEnv := func(envs map[string]string) QuotaFetchEnv {
			return QuotaFetchEnv{
				HomeDir:    t.TempDir(),
				HTTPClient: srv.Client(),
				Now:        now,
				Getenv:     func(k string) string { return envs[k] },
				LookPath:   func(string) (string, error) { return "", os.ErrNotExist },
			}
		}

		// Cline
		clineRes := (&ClineQuotaProvider{apiEndpoint: srv.URL + "/cline/limits", profileEndpoint: srv.URL + "/cline/me"}).
			Fetch(context.Background(), baseEnv(map[string]string{"CLINE_API_KEY": "ck-1"}))
		if !clineRes.Reportable || clineRes.Snapshot.AccountLabel != "cl***@example.com" || !strings.HasPrefix(clineRes.Snapshot.AccountKey, "email:") {
			t.Fatalf("unexpected cline account: %+v", clineRes.Snapshot)
		}

		// Kilo
		kiloRes := (&KiloQuotaProvider{apiBaseURL: srv.URL + "/kilo/trpc", profileEndpoint: srv.URL + "/kilo/profile"}).
			Fetch(context.Background(), baseEnv(map[string]string{"KILO_API_KEY": "kk-1"}))
		if !kiloRes.Reportable || kiloRes.Snapshot.AccountLabel != "ki***@example.com" || !strings.HasPrefix(kiloRes.Snapshot.AccountKey, "email:") {
			t.Fatalf("unexpected kilo account: %+v", kiloRes.Snapshot)
		}

		// Kimi
		kimiRes := (&KimiQuotaProvider{apiEndpoint: srv.URL + "/kimi/usages", profileEndpoint: srv.URL + "/kimi/me"}).
			Fetch(context.Background(), baseEnv(map[string]string{"KIMI_CODE_API_KEY": "mk-1"}))
		if !kimiRes.Reportable || kimiRes.Snapshot.AccountLabel != "ki***@example.com" || !strings.HasPrefix(kimiRes.Snapshot.AccountKey, "email:") {
			t.Fatalf("unexpected kimi account: %+v", kimiRes.Snapshot)
		}

		// Droid (profile 404 -> fallback to deterministic key hash)
		droidP := &DroidQuotaProvider{apiEndpoint: srv.URL + "/droid/limits", profileEndpoint: srv.URL + "/droid/me"}
		droid1 := droidP.Fetch(context.Background(), baseEnv(map[string]string{"FACTORY_API_KEY": "fk-same"}))
		droid2 := droidP.Fetch(context.Background(), baseEnv(map[string]string{"FACTORY_API_KEY": "fk-same"}))
		if !droid1.Reportable || !strings.HasPrefix(droid1.Snapshot.AccountKey, "key:") || droid1.Snapshot.AccountKey != droid2.Snapshot.AccountKey {
			t.Fatalf("expected deterministic droid key hash, got %q vs %q", droid1.Snapshot.AccountKey, droid2.Snapshot.AccountKey)
		}

		// OpenCode Go (same key merges across machines)
		ocP := &OpenCodeQuotaProvider{apiEndpoint: srv.URL + "/opencode/usage"}
		oc1 := ocP.Fetch(context.Background(), baseEnv(map[string]string{"OPENCODE_API_KEY": "oc-shared"}))
		oc2 := ocP.Fetch(context.Background(), baseEnv(map[string]string{"OPENCODE_API_KEY": "oc-shared"}))
		if !oc1.Reportable || !strings.HasPrefix(oc1.Snapshot.AccountKey, "key:") || oc1.Snapshot.AccountKey != oc2.Snapshot.AccountKey {
			t.Fatalf("expected deterministic opencode key hash, got %q vs %q", oc1.Snapshot.AccountKey, oc2.Snapshot.AccountKey)
		}

		// ZCode (same key merges across machines)
		zcP := &ZCodeQuotaProvider{apiEndpoint: srv.URL + "/zcode/limit"}
		zc1 := zcP.Fetch(context.Background(), baseEnv(map[string]string{"Z_AI_API_KEY": "id123.secret456"}))
		zc2 := zcP.Fetch(context.Background(), baseEnv(map[string]string{"Z_AI_API_KEY": "id123.secret456"}))
		if !zc1.Reportable || !strings.HasPrefix(zc1.Snapshot.AccountKey, "key:") || zc1.Snapshot.AccountKey != zc2.Snapshot.AccountKey {
			t.Fatalf("expected deterministic zcode key hash, got %q vs %q", zc1.Snapshot.AccountKey, zc2.Snapshot.AccountKey)
		}
	})

	t.Run("isolated_account_dir_and_current_account_key", func(t *testing.T) {
		root := t.TempDir()
		slotHome := filepath.Join(root, "orca", "codex-accounts", "work-slot", "home")
		sessFile := filepath.Join(slotHome, "sessions", "2026", "12", "11", "rollout-1.jsonl")
		_ = os.MkdirAll(filepath.Dir(sessFile), 0o700)
		idTok := makeTestJWT(map[string]interface{}{"email": "slot@example.com"})
		authJSON, _ := json.Marshal(map[string]interface{}{
			"tokens": map[string]interface{}{"access_token": "t", "id_token": idTok},
		})
		_ = os.WriteFile(filepath.Join(slotHome, "auth.json"), authJSON, 0o600)

		gotKey := resolveIsolatedAccountKeyFromPath("codex", sessFile)
		wantKey, _ := resolveQuotaAccount("codex", "slot@example.com", "", "", "t")
		if gotKey != wantKey {
			t.Fatalf("expected isolated slot key %q, got %q", wantKey, gotKey)
		}

		qs := NewQuotaSyncer(&Config{QuotaStateFile: filepath.Join(root, "qcache.json")}, nil, nil)
		qs.cache.Snapshots["codex"] = apitypes.AgentQuotaSnapshot{Agent: "codex", AccountKey: wantKey}
		if qs.CurrentAccountKey("codex") != wantKey {
			t.Fatalf("expected CurrentAccountKey=%q, got %q", wantKey, qs.CurrentAccountKey("codex"))
		}
	})
}
