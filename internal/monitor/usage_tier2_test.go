package monitor

import (
	"database/sql"
	"os"
	"path/filepath"
	"testing"

	"github.com/klauspost/compress/zstd"
	_ "modernc.org/sqlite"
)

func TestEnrichedParsersMetadataAndCosts(t *testing.T) {
	t.Run("claude_1h_cache_subagent_and_reported_cost", func(t *testing.T) {
		dir := t.TempDir()
		subDir := filepath.Join(dir, "proj-a", "sess-parent-1", "subagents")
		if err := os.MkdirAll(subDir, 0o755); err != nil {
			t.Fatal(err)
		}
		p := filepath.Join(subDir, "agent-abc123.jsonl")
		body := `{"type":"user","timestamp":"2026-12-05T10:00:00Z","sessionId":"sess-parent-1","message":{"role":"user","content":"hi"}}` + "\n" +
			`{"type":"assistant","timestamp":"2026-12-05T10:00:05Z","sessionId":"sess-parent-1","cwd":"/work/demo","costUSD":0.123,"durationMs":4200,"message":{"id":"m1","role":"assistant","model":"claude-sonnet-4-5","usage":{"input_tokens":1000,"output_tokens":200,"cache_creation_input_tokens":3000,"cache_creation":{"ephemeral_5m_input_tokens":1000,"ephemeral_1h_input_tokens":2000},"cache_read_input_tokens":500}}}` + "\n"
		if err := os.WriteFile(p, []byte(body), 0o600); err != nil {
			t.Fatal(err)
		}
		evs, _, err := ParseClaudeUsageFile(p, 0)
		if err != nil || len(evs) != 1 {
			t.Fatalf("evs=%+v err=%v", evs, err)
		}
		ev := evs[0]
		if ev.SessionID != "agent-abc123" || ev.ParentSessionID != "sess-parent-1" {
			t.Fatalf("sid=%q parent=%q", ev.SessionID, ev.ParentSessionID)
		}
		if ev.CacheWriteTokens != 3000 || ev.CacheWrite1hTokens != 2000 {
			t.Fatalf("cw=%d cw1h=%d", ev.CacheWriteTokens, ev.CacheWrite1hTokens)
		}
		if ev.ReportedCostUSD == nil || *ev.ReportedCostUSD != 0.123 {
			t.Fatalf("reported_cost=%v", ev.ReportedCostUSD)
		}
		if ev.DurationMs != 4200 || !ev.IsTurnStart {
			t.Fatalf("dur=%d turn=%v", ev.DurationMs, ev.IsTurnStart)
		}
	})

	t.Run("opencode_multihop_parent_title_cost_and_duration", func(t *testing.T) {
		dbPath := filepath.Join(t.TempDir(), "opencode.db")
		db, err := sql.Open("sqlite", dbPath)
		if err != nil {
			t.Fatal(err)
		}
		if _, err := db.Exec(`CREATE TABLE session (id TEXT PRIMARY KEY, parent_id TEXT, directory TEXT, title TEXT)`); err != nil {
			t.Fatal(err)
		}
		if _, err := db.Exec(`CREATE TABLE message (id TEXT PRIMARY KEY, session_id TEXT, time_created INTEGER, time_updated INTEGER, data TEXT)`); err != nil {
			t.Fatal(err)
		}
		if _, err := db.Exec(`INSERT INTO session VALUES ('root-s', '', '/repo/x', 'Main Task')`); err != nil {
			t.Fatal(err)
		}
		if _, err := db.Exec(`INSERT INTO session VALUES ('child-s', 'root-s', '/repo/x', 'Sub 1')`); err != nil {
			t.Fatal(err)
		}
		if _, err := db.Exec(`INSERT INTO session VALUES ('grand-s', 'child-s', '/repo/x', 'Sub 2')`); err != nil {
			t.Fatal(err)
		}
		msgJSON := `{"role":"assistant","parentID":"user-m1","modelID":"claude-sonnet-4-5","cost":0.045,"tokens":{"input":400,"output":120,"reasoning":0,"cache":{"read":1000,"write":200}},"time":{"created":1764928800000,"completed":1764928803500}}`
		if _, err := db.Exec(`INSERT INTO message VALUES ('msg-1', 'grand-s', 1764928800000, 1764928803500, ?)`, msgJSON); err != nil {
			t.Fatal(err)
		}
		_ = db.Close()

		evs, _, err := ParseOpenCodeSQLite(dbPath, 0)
		if err != nil || len(evs) != 1 {
			t.Fatalf("evs=%+v err=%v", evs, err)
		}
		ev := evs[0]
		if ev.ParentSessionID != "root-s" {
			t.Fatalf("expected multi-hop root parent root-s, got %q", ev.ParentSessionID)
		}
		if ev.SessionTitle != "Sub 2" || ev.DurationMs != 3500 || !ev.IsTurnStart {
			t.Fatalf("title=%q dur=%d turn=%v", ev.SessionTitle, ev.DurationMs, ev.IsTurnStart)
		}
		if ev.ReportedCostUSD == nil || *ev.ReportedCostUSD != 0.045 {
			t.Fatalf("reported_cost=%v", ev.ReportedCostUSD)
		}
	})

	t.Run("antigravity_meta_title_and_parent", func(t *testing.T) {
		root := t.TempDir()
		dbPath := filepath.Join(root, "conversation_summaries.db")
		db, err := sql.Open("sqlite", dbPath)
		if err != nil {
			t.Fatal(err)
		}
		if _, err := db.Exec(`CREATE TABLE conversation_summaries (conversation_id TEXT PRIMARY KEY, title TEXT, workspace_uris TEXT, parent_conversation_id TEXT)`); err != nil {
			t.Fatal(err)
		}
		if _, err := db.Exec(`CREATE TABLE conversation_parents (conversation_id TEXT PRIMARY KEY, parent_id TEXT)`); err != nil {
			t.Fatal(err)
		}
		if _, err := db.Exec(`INSERT INTO conversation_summaries VALUES ('c-root', 'Build Feature', '["file:///work/proj"]', '')`); err != nil {
			t.Fatal(err)
		}
		if _, err := db.Exec(`INSERT INTO conversation_summaries VALUES ('c-sub', 'Research Step', '', '')`); err != nil {
			t.Fatal(err)
		}
		if _, err := db.Exec(`INSERT INTO conversation_parents VALUES ('c-sub', 'c-root')`); err != nil {
			t.Fatal(err)
		}
		_ = db.Close()

		meta := loadAntigravityMeta([]string{root})
		if meta["c-root"].Title != "Build Feature" || meta["c-root"].Cwd != "/work/proj" {
			t.Fatalf("root meta=%+v", meta["c-root"])
		}
		if meta["c-sub"].ParentSessionID != "c-root" || meta["c-sub"].Cwd != "/work/proj" {
			t.Fatalf("sub meta=%+v", meta["c-sub"])
		}
	})

	t.Run("copilot_nano_aiu_ignores_quota_multiplier", func(t *testing.T) {
		dir := filepath.Join(t.TempDir(), "s-cp-1")
		if err := os.MkdirAll(dir, 0o755); err != nil {
			t.Fatal(err)
		}
		p := filepath.Join(dir, "events.jsonl")
		body := `{"type":"user.message","timestamp":"2026-12-05T10:00:00Z"}` + "\n" +
			`{"type":"session.usage_record","id":"e1","timestamp":"2026-12-05T10:00:05Z","data":{"usage":{"model":"gpt-5.2","inputTokens":1000,"outputTokens":100,"cacheReadTokens":200,"cacheWriteTokens":0,"cost":14.0,"duration":1500,"copilotUsage":{"totalNanoAiu":181977250}}}}` + "\n" +
			`{"type":"session.usage_record","id":"e2","timestamp":"2026-12-05T10:00:09Z","data":{"usage":{"model":"gpt-5.2","inputTokens":500,"outputTokens":50,"cost":14.0}}}` + "\n"
		if err := os.WriteFile(p, []byte(body), 0o600); err != nil {
			t.Fatal(err)
		}
		evs, err := ParseCopilotSessionStateFile(p)
		if err != nil || len(evs) != 2 {
			t.Fatalf("evs=%+v err=%v", evs, err)
		}
		if evs[0].ReportedCostUSD == nil || *evs[0].ReportedCostUSD < 0.00181 || *evs[0].ReportedCostUSD > 0.00182 {
			t.Fatalf("expected nano AIU cost ~0.00181977, got %v", evs[0].ReportedCostUSD)
		}
		if evs[0].DurationMs != 1500 || !evs[0].IsTurnStart {
			t.Fatalf("dur=%d turn=%v", evs[0].DurationMs, evs[0].IsTurnStart)
		}
		// e2 只有配额倍率 cost=14.0 且无 totalNanoAiu，不能当做美元成本。
		if evs[1].ReportedCostUSD != nil {
			t.Fatalf("expected nil ReportedCostUSD when nano AIU absent, got %v", *evs[1].ReportedCostUSD)
		}
	})

	t.Run("dsh_step_duration_and_turn_start", func(t *testing.T) {
		p := filepath.Join(t.TempDir(), "session-1.jsonl")
		body := `{"type":"session","id":"dsh-s1","cwd":"/work/dsh"}` + "\n" +
			`{"type":"step/start","time":1764928800000,"data":{"turn":1,"step":1}}` + "\n" +
			`{"type":"assistant/message","seq":2,"time":1764928802500,"data":{"turn":1,"step":1,"message":{"id":"m1","source":{"model":"deepseek-v4"}},"usage":{"inputTokens":200,"outputTokens":80,"reasoningTokens":30}}}` + "\n" +
			`{"type":"assistant/message","seq":3,"time":1764928804000,"data":{"turn":1,"step":2,"message":{"id":"m2","source":{"model":"deepseek-v4"}},"usage":{"inputTokens":100,"outputTokens":20}}}` + "\n"
		if err := os.WriteFile(p, []byte(body), 0o600); err != nil {
			t.Fatal(err)
		}
		evs, err := ParseDSHUsageFile(p)
		if err != nil || len(evs) != 2 {
			t.Fatalf("evs=%+v err=%v", evs, err)
		}
		if evs[0].DurationMs != 2500 || !evs[0].IsTurnStart || evs[1].IsTurnStart {
			t.Fatalf("ev0=%+v ev1=%+v", evs[0], evs[1])
		}
	})

	t.Run("hermes_cost_delta_and_title", func(t *testing.T) {
		dbPath := filepath.Join(t.TempDir(), "state.db")
		db, err := sql.Open("sqlite", dbPath)
		if err != nil {
			t.Fatal(err)
		}
		if _, err := db.Exec(`CREATE TABLE sessions (id TEXT PRIMARY KEY, model TEXT, started_at REAL, title TEXT, input_tokens INTEGER, output_tokens INTEGER, actual_cost_usd REAL)`); err != nil {
			t.Fatal(err)
		}
		if _, err := db.Exec(`INSERT INTO sessions VALUES ('h1', 'gpt-5.2', 1764928800, 'Hermes Job', 1000, 200, 0.05)`); err != nil {
			t.Fatal(err)
		}
		evs, upd, err := ParseHermesSQLite(dbPath, nil)
		if err != nil || len(evs) != 1 {
			t.Fatalf("evs=%+v err=%v", evs, err)
		}
		if evs[0].SessionTitle != "Hermes Job" || evs[0].ReportedCostUSD == nil || *evs[0].ReportedCostUSD != 0.05 {
			t.Fatalf("ev=%+v", evs[0])
		}
		// 累计值增长后再扫应只报增量费用。
		if _, err := db.Exec(`UPDATE sessions SET input_tokens=1500, output_tokens=300, actual_cost_usd=0.08 WHERE id='h1'`); err != nil {
			t.Fatal(err)
		}
		_ = db.Close()
		evs2, _, err := ParseHermesSQLite(dbPath, upd)
		if err != nil || len(evs2) != 1 {
			t.Fatalf("evs2=%+v err=%v", evs2, err)
		}
		if evs2[0].InputTokens != 500 || evs2[0].ReportedCostUSD == nil || *evs2[0].ReportedCostUSD < 0.029 || *evs2[0].ReportedCostUSD > 0.031 {
			t.Fatalf("ev2=%+v", evs2[0])
		}
	})
}

func TestTier2Parsers(t *testing.T) {
	t.Run("cline_vscode_and_cli_and_roo_kilo", func(t *testing.T) {
		dir := t.TempDir()
		taskDir := filepath.Join(dir, "tasks", "task-1")
		if err := os.MkdirAll(taskDir, 0o755); err != nil {
			t.Fatal(err)
		}
		uiPath := filepath.Join(taskDir, "ui_messages.json")
		uiBody := `[
			{"type":"say","say":"api_req_started","ts":"2026-12-05T10:00:00Z","text":"{\"cost\":0.05,\"tokensIn\":400,\"tokensOut\":150,\"cacheReads\":70,\"cacheWrites\":30}"},
			{"type":"say","say":"text","ts":"2026-12-05T10:00:01Z","text":"ignored"}
		]`
		if err := os.WriteFile(uiPath, []byte(uiBody), 0o600); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(filepath.Join(taskDir, "api_conversation_history.json"), []byte(`[{"model":"claude-sonnet-4-5"}]`), 0o600); err != nil {
			t.Fatal(err)
		}
		evs, err := ParseClineVSCodeUIMessages(uiPath, "roo")
		if err != nil || len(evs) != 1 {
			t.Fatalf("roo evs=%+v err=%v", evs, err)
		}
		if evs[0].Agent != "roo" || evs[0].Model != "claude-sonnet-4-5" || evs[0].InputTokens != 400 || evs[0].ReportedCostUSD == nil || *evs[0].ReportedCostUSD != 0.05 {
			t.Fatalf("roo ev=%+v", evs[0])
		}

		// Cline CLI v3
		cliDir := filepath.Join(dir, "sessions", "c-sess-1")
		if err := os.MkdirAll(cliDir, 0o755); err != nil {
			t.Fatal(err)
		}
		_ = os.WriteFile(filepath.Join(cliDir, "c-sess-1.json"), []byte(`{"session_id":"c-sess-1","model":"glm-5.2","workspace_root":"/work/cline","metadata":{"title":"CLI Job"}}`), 0o600)
		msgPath := filepath.Join(cliDir, "c-sess-1.messages.json")
		msgBody := `{"sessionId":"c-sess-1","messages":[
			{"role":"user","content":[{"type":"text","text":"inspect"}]},
			{"id":"m1","role":"assistant","ts":1764928800000,"modelInfo":{"id":"glm-5.2"},"metrics":{"inputTokens":1000,"outputTokens":100,"cacheReadTokens":200,"cacheWriteTokens":50,"cost":0.011}},
			{"role":"user","content":[{"type":"tool_result","tool_use_id":"t1"}]},
			{"id":"m2","role":"assistant","ts":1764928805000,"metrics":{"inputTokens":100,"outputTokens":20}}
		]}`
		_ = os.WriteFile(msgPath, []byte(msgBody), 0o600)
		cliEvs, err := ParseClineCLIMessages(msgPath)
		if err != nil || len(cliEvs) != 2 {
			t.Fatalf("cline cli evs=%+v err=%v", cliEvs, err)
		}
		// 1000 - 200 - 50 = 750
		if cliEvs[0].InputTokens != 750 || cliEvs[0].Cwd != "/work/cline" || cliEvs[0].SessionTitle != "CLI Job" || !cliEvs[0].IsTurnStart {
			t.Fatalf("cliEv0=%+v", cliEvs[0])
		}
		if cliEvs[1].IsTurnStart {
			t.Fatalf("tool_result must not mark next assistant msg as turn start")
		}
	})

	t.Run("amp_ledger_message_reconcile", func(t *testing.T) {
		p := filepath.Join(t.TempDir(), "T-1.json")
		body := `{
			"id":"T-1","title":"Amp Thread","created":1764928800000,
			"usageLedger":{"events":[{"timestamp":"2026-12-05T10:01:00Z","model":"claude-sonnet-4-5","credits":0.20,"toMessageId":1,"tokens":{"input":100,"output":20}}]},
			"messages":[
				{"role":"assistant","messageId":1,"usage":{"model":"claude-sonnet-4-5","inputTokens":100,"outputTokens":20,"credits":0.20}},
				{"role":"assistant","messageId":2,"usage":{"model":"claude-sonnet-4-5","inputTokens":50,"outputTokens":10,"credits":0.10}}
			]
		}`
		_ = os.WriteFile(p, []byte(body), 0o600)
		evs, err := ParseAmpThreadFile(p)
		if err != nil || len(evs) != 2 {
			t.Fatalf("amp evs=%+v err=%v", evs, err)
		}
		if evs[0].SessionTitle != "Amp Thread" || evs[0].InputTokens+evs[1].InputTokens != 150 {
			t.Fatalf("amp evs=%+v", evs)
		}
	})

	t.Run("droid_cumulative_delta", func(t *testing.T) {
		p := filepath.Join(t.TempDir(), "u1.settings.json")
		_ = os.WriteFile(p, []byte(`{"model":"custom:Claude-Opus-4.5-[Anthropic]-0","tokenUsage":{"inputTokens":500,"outputTokens":100,"cacheReadTokens":200,"thinkingTokens":30}}`), 0o600)
		evs, upd, err := ParseDroidSettingsFile(p, nil)
		if err != nil || len(evs) != 1 {
			t.Fatalf("droid evs=%+v err=%v", evs, err)
		}
		if evs[0].Model != "claude-opus-4-5-0" || evs[0].InputTokens != 500 || evs[0].ReasoningTokens != 30 {
			t.Fatalf("droid ev=%+v", evs[0])
		}
		_ = os.WriteFile(p, []byte(`{"model":"custom:Claude-Opus-4.5-[Anthropic]-0","tokenUsage":{"inputTokens":800,"outputTokens":150,"cacheReadTokens":200,"thinkingTokens":30}}`), 0o600)
		evs2, _, err := ParseDroidSettingsFile(p, upd)
		if err != nil || len(evs2) != 1 || evs2[0].InputTokens != 300 || evs2[0].OutputTokens != 50 {
			t.Fatalf("droid ev2=%+v err=%v", evs2, err)
		}
	})

	t.Run("goose_ledger_and_residual", func(t *testing.T) {
		dbPath := filepath.Join(t.TempDir(), "sessions.db")
		db, err := sql.Open("sqlite", dbPath)
		if err != nil {
			t.Fatal(err)
		}
		_, _ = db.Exec(`CREATE TABLE sessions (id TEXT PRIMARY KEY, model_config_json TEXT, created_at TEXT, total_tokens INTEGER, input_tokens INTEGER, output_tokens INTEGER, accumulated_total_tokens INTEGER, accumulated_input_tokens INTEGER, accumulated_output_tokens INTEGER)`)
		_, _ = db.Exec(`CREATE TABLE usage_ledger (id INTEGER PRIMARY KEY AUTOINCREMENT, session_id TEXT, created_timestamp INTEGER, model TEXT, input_tokens INTEGER, output_tokens INTEGER, total_tokens INTEGER, cost_source TEXT)`)
		_, _ = db.Exec(`INSERT INTO sessions VALUES ('gs-1', '{"model_name":"claude-sonnet-4-5"}', '2026-12-05T10:00:00Z', 300, 200, 100, 300, 200, 100)`)
		_, _ = db.Exec(`INSERT INTO usage_ledger (session_id, created_timestamp, model, input_tokens, output_tokens, total_tokens, cost_source) VALUES ('gs-1', 1764928800, 'claude-sonnet-4-5', 120, 60, 180, 'estimated')`)
		_ = db.Close()

		evs, wm, _, err := ParseGooseSQLite(dbPath, 0, nil)
		if err != nil || len(evs) != 2 || wm != 1 {
			t.Fatalf("goose evs=%+v wm=%d err=%v", evs, wm, err)
		}
		if evs[0].InputTokens+evs[1].InputTokens != 200 || evs[0].OutputTokens+evs[1].OutputTokens != 100 {
			t.Fatalf("goose sum mismatch: %+v", evs)
		}
	})

	t.Run("zed_zstd_thread_and_skip_imported", func(t *testing.T) {
		dbPath := filepath.Join(t.TempDir(), "threads.db")
		db, err := sql.Open("sqlite", dbPath)
		if err != nil {
			t.Fatal(err)
		}
		_, _ = db.Exec(`CREATE TABLE threads (id TEXT PRIMARY KEY, summary TEXT, updated_at TEXT, created_at TEXT, folder_paths TEXT, folder_paths_order TEXT, parent_id TEXT, data_type TEXT, data BLOB)`)
		enc, _ := zstd.NewWriter(nil)
		nativeBlob := enc.EncodeAll([]byte(`{"title":"Zed Fix","imported":false,"model":{"provider":"zed.dev","model":"claude-sonnet-4-5"},"request_token_usage":{"u1":{"input_tokens":150,"output_tokens":40,"cache_read_input_tokens":20}}}`), nil)
		importedBlob := enc.EncodeAll([]byte(`{"title":"Imported","imported":true,"model":{"provider":"zed.dev","model":"claude-sonnet-4-5"},"request_token_usage":{"u1":{"input_tokens":999,"output_tokens":999}}}`), nil)
		_ = enc.Close()
		_, _ = db.Exec(`INSERT INTO threads VALUES ('zt-1', 'Zed Fix', '2026-12-05T10:05:00Z', '2026-12-05T10:00:00Z', ?, '1,0', '', 'zstd', ?)`, "/a\n/b", nativeBlob)
		_, _ = db.Exec(`INSERT INTO threads VALUES ('zt-2', 'Imported', '2026-12-05T10:05:00Z', '2026-12-05T10:00:00Z', '/a', '0', '', 'zstd', ?)`, importedBlob)
		_ = db.Close()

		evs, _, err := ParseZedSQLite(dbPath, nil)
		if err != nil || len(evs) != 1 {
			t.Fatalf("zed evs=%+v err=%v", evs, err)
		}
		if evs[0].SessionID != "zt-1" || evs[0].Cwd != "/b" || evs[0].InputTokens != 150 || evs[0].CacheHitTokens != 20 {
			t.Fatalf("zed ev=%+v", evs[0])
		}
	})

	t.Run("kiro_cli_and_grok_updates_and_unified", func(t *testing.T) {
		dir := t.TempDir()
		kiroPath := filepath.Join(dir, "k1.json")
		_ = os.WriteFile(kiroPath, []byte(`{
			"session_id":"kiro-s1","cwd":"/work/kiro",
			"session_state":{
				"rts_model_state":{"model_info":{"model_id":"claude-sonnet-4-5","context_window_tokens":200000}},
				"conversation_metadata":{"user_turn_metadatas":[
					{"input_token_count":300,"output_token_count":80,"end_timestamp":"2026-12-05T10:00:00Z","metering_usage":[{"value":1.5,"unit":"credit"}]}
				]}
			}
		}`), 0o600)
		kevs, err := ParseKiroCLISessionJSON(kiroPath)
		if err != nil || len(kevs) != 1 {
			t.Fatalf("kiro evs=%+v err=%v", kevs, err)
		}
		if kevs[0].ReportedCostUSD == nil || *kevs[0].ReportedCostUSD < 0.059 || *kevs[0].ReportedCostUSD > 0.061 {
			t.Fatalf("expected 1.5*0.04=0.06 USD, got %v", kevs[0].ReportedCostUSD)
		}

		grokDir := filepath.Join(dir, "ws", "g-s1")
		_ = os.MkdirAll(grokDir, 0o755)
		grokUp := filepath.Join(grokDir, "updates.jsonl")
		_ = os.WriteFile(grokUp, []byte(`{"timestamp":"2026-12-05T10:00:00Z","params":{"update":{"sessionUpdate":"turn_completed","model":"grok-4","promptId":"p1","usage":{"inputTokens":500,"outputTokens":100,"cachedReadTokens":200,"reasoningTokens":40,"costUsdTicks":250000000}}}}`+"\n"), 0o600)
		gevs, err := ParseGrokUpdatesFile(grokUp)
		if err != nil || len(gevs) != 1 {
			t.Fatalf("grok updates evs=%+v err=%v", gevs, err)
		}
		if gevs[0].InputTokens != 300 || gevs[0].OutputTokens != 60 || gevs[0].ReasoningTokens != 40 || gevs[0].CacheHitTokens != 200 {
			t.Fatalf("grok tokens=%+v", gevs[0])
		}
		if gevs[0].ReportedCostUSD == nil || *gevs[0].ReportedCostUSD < 0.0249 || *gevs[0].ReportedCostUSD > 0.0251 {
			t.Fatalf("grok cost=%v", gevs[0].ReportedCostUSD)
		}

		grokUni := filepath.Join(dir, "unified.jsonl")
		_ = os.WriteFile(grokUni, []byte(`{"msg":"model changed","ctx":{"model":"grok-code-fast"}}`+"\n"+
			`{"msg":"shell.turn.inference_done","sid":"g-s2","ts":1764928800000,"event_id":"ev1","ctx":{"prompt_tokens":400,"completion_tokens":90,"cached_prompt_tokens":100,"reasoning_tokens":30,"model_elapsed_ms":1200,"loop_index":1}}`+"\n"), 0o600)
		uevs, _, lm, err := ParseGrokUnifiedLogFile(grokUni, 0, "")
		if err != nil || len(uevs) != 1 || lm != "grok-code-fast" {
			t.Fatalf("grok unified evs=%+v lm=%q err=%v", uevs, lm, err)
		}
		if uevs[0].InputTokens != 300 || uevs[0].OutputTokens != 60 || uevs[0].DurationMs != 1200 || !uevs[0].IsTurnStart {
			t.Fatalf("grok unified ev=%+v", uevs[0])
		}
	})
}

func TestWSLDiscoveryAndMergeModes(t *testing.T) {
	wslRoot := t.TempDir()
	ubuntuHome := filepath.Join(wslRoot, "Ubuntu-24.04", "home", "alice")
	if err := os.MkdirAll(filepath.Join(ubuntuHome, ".claude", "projects"), 0o755); err != nil {
		t.Fatal(err)
	}
	// docker-desktop* 应被跳过
	if err := os.MkdirAll(filepath.Join(wslRoot, "docker-desktop-data", "home", "root"), 0o755); err != nil {
		t.Fatal(err)
	}

	homes := discoverWSLHomesFromBase(wslRoot)
	if len(homes) != 1 || homes[0] != ubuntuHome {
		t.Fatalf("wsl homes=%+v want [%s]", homes, ubuntuHome)
	}

	nativeDir := filepath.Join(t.TempDir(), "native-claude")
	if err := os.MkdirAll(nativeDir, 0o755); err != nil {
		t.Fatal(err)
	}
	wslDir := filepath.Join(ubuntuHome, ".claude", "projects")

	if got := mergeNativeAndWSLRoots([]string{nativeDir}, []string{wslDir}, WSLModeBoth, nil); len(got) != 2 {
		t.Fatalf("both=%+v", got)
	}
	if got := mergeNativeAndWSLRoots([]string{nativeDir}, []string{wslDir}, WSLModeNativeOnly, nil); len(got) != 1 || got[0] != nativeDir {
		t.Fatalf("native-only=%+v", got)
	}
	if got := mergeNativeAndWSLRoots([]string{nativeDir}, []string{wslDir}, WSLModeWSLOnly, nil); len(got) != 1 || got[0] != wslDir {
		t.Fatalf("wsl-only=%+v", got)
	}
	if got := mergeNativeAndWSLRoots([]string{nativeDir}, []string{wslDir}, WSLModeWSLFirst, nil); len(got) != 1 || got[0] != wslDir {
		t.Fatalf("wsl-first=%+v", got)
	}
	if got := mergeNativeAndWSLRoots([]string{nativeDir}, []string{wslDir}, WSLModeNativeFirst, nil); len(got) != 1 || got[0] != nativeDir {
		t.Fatalf("native-first=%+v", got)
	}

	cfg := &Config{
		ClaudeProjectsDir: nativeDir,
		UsageWSLMode:      WSLModeBoth,
		wslHomesOverride:  []string{ubuntuHome},
	}
	roots := cfg.UsageRoots("claude")
	if len(roots) != 2 {
		t.Fatalf("cfg.UsageRoots(claude)=%+v want 2", roots)
	}
}
