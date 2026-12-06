package monitor

import (
	"context"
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
