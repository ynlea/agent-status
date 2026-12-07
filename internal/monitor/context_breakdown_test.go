package monitor

import (
	"database/sql"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/klauspost/compress/zstd"
	"github.com/ynlea/agent-status/pkg/apitypes"
	_ "modernc.org/sqlite"
)

// 构造轻量 Protobuf 编码辅助函数，用于构建 Antigravity conversations/<id>.db 单测样本。
func pbVarintBytes(v uint64) []byte {
	var out []byte
	for {
		b := byte(v & 0x7f)
		v >>= 7
		if v > 0 {
			out = append(out, b|0x80)
		} else {
			return append(out, b)
		}
	}
}

func pbTagVarint(field int, v uint64) []byte {
	out := pbVarintBytes(uint64(field<<3) | 0)
	return append(out, pbVarintBytes(v)...)
}

func pbTagBytes(field int, data []byte) []byte {
	out := pbVarintBytes(uint64(field<<3) | 2)
	out = append(out, pbVarintBytes(uint64(len(data)))...)
	return append(out, data...)
}

func pbTagStr(field int, s string) []byte {
	return pbTagBytes(field, []byte(s))
}

func TestParseAntigravityNativeDBContextBreakdown(t *testing.T) {
	root := t.TempDir()
	convID := "conv-native-1"
	transcriptPath := filepath.Join(root, "brain", convID, ".system_generated", "logs", "transcript.jsonl")
	if err := os.MkdirAll(filepath.Dir(transcriptPath), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(transcriptPath, []byte(`{"step_index":1,"input_tokens":1000}`+"\n"), 0o644); err != nil {
		t.Fatal(err)
	}

	dbDir := filepath.Join(root, "conversations")
	if err := os.MkdirAll(dbDir, 0o755); err != nil {
		t.Fatal(err)
	}
	dbPath := filepath.Join(dbDir, convID+".db")
	db, err := sql.Open("sqlite", dbPath)
	if err != nil {
		t.Fatal(err)
	}
	defer db.Close()

	_, err = db.Exec(`
CREATE TABLE steps (idx INTEGER PRIMARY KEY, step_type INTEGER, status INTEGER, metadata BLOB, step_payload BLOB);
CREATE TABLE gen_metadata (idx INTEGER PRIMARY KEY, data BLOB);
`)
	if err != nil {
		t.Fatal(err)
	}

	// 构建 TopLevelTokenGroup 列表，覆盖全部 10 项原生分类
	makeGroup := func(gType uint64, tokens uint64, children ...[]byte) []byte {
		var g []byte
		g = append(g, pbTagVarint(2, gType)...)
		g = append(g, pbTagVarint(4, tokens)...)
		for _, c := range children {
			g = append(g, pbTagBytes(5, c)...)
		}
		return g
	}
	makeItem := func(name string, tok uint64) []byte {
		var b []byte
		b = append(b, pbTagStr(1, name)...)
		b = append(b, pbTagVarint(3, tok)...)
		return b
	}

	// system_prompt 含内嵌 skills(1000) + subagents(2000) -> 剩余 system_prompt = 8300
	gSysPrompt := makeGroup(agTokenSystemPrompt, 11300, makeItem("skills", 1000), makeItem("subagents", 2000))
	gTools := makeGroup(agTokenTools, 10600)
	gRules := makeGroup(agTokenRules, 8700)
	gMCP := makeGroup(agTokenMCPTools, 2900)
	gSkills := makeGroup(agTokenSkills, 2300) // 与上面 1000 合计 3300
	gSub := makeGroup(agTokenSubagents, 4400) // 与上面 2000 合计 6400
	gChat := makeGroup(agTokenChatMessages, 411800,
		makeItem("1: USER_INPUT", 1700),
		makeItem("2: PLANNER_RESPONSE", 130300),
		makeItem("3: RUN_COMMAND", 273900),
		makeItem("4: CHECKPOINT", 5900),
	)

	var breakdown []byte
	for _, g := range [][]byte{gSysPrompt, gTools, gRules, gMCP, gSkills, gSub, gChat} {
		breakdown = append(breakdown, pbTagBytes(1, g)...)
	}

	var cwm []byte
	cwm = append(cwm, pbTagBytes(3, breakdown)...)
	cwm = append(cwm, pbTagVarint(4, 512000)...) // request_budget

	var chatStart []byte
	chatStart = append(chatStart, pbTagBytes(10, cwm)...)

	var chat []byte
	chat = append(chat, pbTagBytes(9, chatStart)...)
	chat = append(chat, pbTagStr(19, "gemini-4-neon")...)

	var planner []byte
	planner = append(planner, pbTagStr(28, "gemini-4-neon")...)

	var gen []byte
	gen = append(gen, pbTagBytes(1, chat)...)
	gen = append(gen, pbTagBytes(3, planner)...)

	if _, err := db.Exec(`INSERT INTO gen_metadata(idx, data) VALUES(1, ?)`, gen); err != nil {
		t.Fatal(err)
	}

	snap, ok := ParseAntigravityContextBreakdown(transcriptPath)
	if !ok || snap == nil {
		t.Fatalf("expected Antigravity DB breakdown")
	}
	if snap.Source != apitypes.ContextBreakdownExact {
		t.Fatalf("want source=exact, got %q", snap.Source)
	}
	if snap.SystemPrompt != 8300 || snap.SystemTools != 10600 || snap.UserRules != 8700 ||
		snap.Skills != 3300 || snap.MCPTools != 2900 || snap.SubagentNotices != 6400 ||
		snap.UserMessages != 1700 || snap.AssistantReplies != 130300 ||
		snap.ToolResults != 273900 || snap.CompactionSummary != 5900 {
		t.Fatalf("unexpected exact breakdown: %+v", snap)
	}
	if snap.RequestBudget != 512000 || snap.ContextLimit != 1_048_576 {
		t.Fatalf("unexpected budget/limit: budget=%d limit=%d", snap.RequestBudget, snap.ContextLimit)
	}
}

func TestParseOpenClawHybridContextBreakdown(t *testing.T) {
	dbPath := filepath.Join(t.TempDir(), "openclaw-agent.sqlite")
	db, err := sql.Open("sqlite", dbPath)
	if err != nil {
		t.Fatal(err)
	}
	defer db.Close()

	_, err = db.Exec(`
CREATE TABLE session_entry_snapshots (session_id TEXT, snapshot_json TEXT);
CREATE TABLE transcript_events (rowid INTEGER PRIMARY KEY AUTOINCREMENT, session_id TEXT, event_json TEXT);
`)
	if err != nil {
		t.Fatal(err)
	}
	reportJSON := `{
		"source":"run",
		"sessionId":"oc-s1",
		"model":"claude-sonnet-4-6",
		"systemPrompt":{"chars":4000,"projectContextChars":1200},
		"skills":{"promptChars":800},
		"tools":{"listChars":400,"schemaChars":3200,"entries":[
			{"name":"read","schemaChars":2000,"summaryChars":0},
			{"name":"mcp__github__search","schemaChars":1200,"summaryChars":0}
		]}
	}`
	if _, err := db.Exec(`INSERT INTO session_entry_snapshots VALUES('oc-s1', ?)`, reportJSON); err != nil {
		t.Fatal(err)
	}
	nowStr := time.Now().UTC().Format(time.RFC3339)
	events := []string{
		`{"type":"message","timestamp":"` + nowStr + `","message":{"role":"user","content":"hello openclaw"}}`,
		`{"type":"compaction","timestamp":"` + nowStr + `","summary":"summary of older conversation"}`,
		`{"type":"message","timestamp":"` + nowStr + `","message":{"role":"user","content":"next step please"}}`,
		`{"type":"message","timestamp":"` + nowStr + `","message":{"role":"assistant","model":"claude-sonnet-4-6","content":[{"type":"text","text":"working on it"}],"usage":{"input":500,"cacheRead":2500,"output":20}}}`,
		`{"type":"message","timestamp":"` + nowStr + `","message":{"role":"toolResult","toolName":"read","content":"file body text content here"}}`,
	}
	for _, ev := range events {
		if _, err := db.Exec(`INSERT INTO transcript_events(session_id, event_json) VALUES('oc-s1', ?)`, ev); err != nil {
			t.Fatal(err)
		}
	}

	list, err := ParseOpenClawContextBreakdowns(dbPath, time.Now().UTC().Add(-time.Hour))
	if err != nil || len(list) != 1 {
		t.Fatalf("expected 1 openclaw snapshot, got %d err=%v", len(list), err)
	}
	cb := list[0]
	if cb.Source != apitypes.ContextBreakdownHybrid {
		t.Fatalf("want hybrid source, got %q", cb.Source)
	}
	if cb.SystemPrompt <= 0 || cb.UserRules <= 0 || cb.Skills <= 0 || cb.SystemTools <= 0 || cb.MCPTools <= 0 || cb.CompactionSummary <= 0 {
		t.Fatalf("expected populated hybrid buckets, got %+v", cb)
	}
	if cb.ContextUsed != 3000 || cb.TotalBucketTokens() != 3000 {
		t.Fatalf("expected calibrated sum == 3000, got used=%d sum=%d", cb.ContextUsed, cb.TotalBucketTokens())
	}
}

func TestParseClaudeCodexCopilotPiContextBreakdowns(t *testing.T) {
	dir := t.TempDir()
	nowStr := time.Now().UTC().Format(time.RFC3339)

	// 1. Claude Code（含压缩边界、MCP 工具与子代理工具、锚点校准系统固定开销）
	claudePath := filepath.Join(dir, "claude-s1.jsonl")
	claudeData := "" +
		`{"type":"user","sessionId":"claude-s1","timestamp":"` + nowStr + `","message":{"role":"user","content":"old prompt before compaction"}}` + "\n" +
		`{"type":"system","subtype":"compact_boundary","sessionId":"claude-s1","timestamp":"` + nowStr + `"}` + "\n" +
		`{"type":"user","isCompactSummary":true,"sessionId":"claude-s1","timestamp":"` + nowStr + `","message":{"role":"user","content":"Compacted summary text"}}` + "\n" +
		`{"type":"user","sessionId":"claude-s1","timestamp":"` + nowStr + `","message":{"role":"user","content":"implement feature"}}` + "\n" +
		`{"type":"assistant","sessionId":"claude-s1","timestamp":"` + nowStr + `","message":{"id":"m1","role":"assistant","model":"claude-sonnet-4-6","content":[{"type":"text","text":"sure"},{"type":"tool_use","id":"t1","name":"mcp__docs__query","input":{"q":"go"}},{"type":"tool_use","id":"t2","name":"Agent","input":{"prompt":"check"}}],"usage":{"input_tokens":500,"cache_read_input_tokens":9500,"output_tokens":50}}}` + "\n" +
		`{"type":"user","sessionId":"claude-s1","timestamp":"` + nowStr + `","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"t1","content":"mcp result body"},{"type":"tool_result","tool_use_id":"t2","content":"subagent summary body"}]}}` + "\n"
	if err := os.WriteFile(claudePath, []byte(claudeData), 0o644); err != nil {
		t.Fatal(err)
	}
	cl, ok := ParseClaudeFamilyContextBreakdown(claudePath, "claude")
	if !ok || cl.ContextUsed != 10000 || cl.TotalBucketTokens() != 10000 {
		t.Fatalf("claude breakdown mismatch: ok=%v cb=%+v", ok, cl)
	}
	if cl.CompactionSummary <= 0 || cl.MCPTools <= 0 || cl.SubagentNotices <= 0 || cl.SystemOverhead <= 0 {
		t.Fatalf("claude missing expected buckets: %+v", cl)
	}

	// 2. Codex CLI
	codexPath := filepath.Join(dir, "rollout-2026-12-07T10-00-00-cx1.jsonl")
	codexData := "" +
		`{"timestamp":"` + nowStr + `","type":"session_meta","payload":{"id":"cx1","base_instructions":"You are Codex."}}` + "\n" +
		`{"timestamp":"` + nowStr + `","type":"turn_context","payload":{"model":"gpt-5.4"}}` + "\n" +
		`{"timestamp":"` + nowStr + `","type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"# AGENTS.md\nAlways write tests."}]}}` + "\n" +
		`{"timestamp":"` + nowStr + `","type":"response_item","payload":{"type":"mcp_tool_call","call_id":"c1","name":"search","arguments":"{}","output":"docs"}}` + "\n" +
		`{"timestamp":"` + nowStr + `","type":"event_msg","payload":{"type":"token_count","info":{"model_context_window":258400,"last_token_usage":{"input_tokens":5000,"cached_input_tokens":4000,"output_tokens":100}}}}` + "\n"
	if err := os.WriteFile(codexPath, []byte(codexData), 0o644); err != nil {
		t.Fatal(err)
	}
	cx, ok := ParseCodexContextBreakdown(codexPath)
	if !ok || cx.ContextUsed != 5000 || cx.ContextLimit != 258400 || cx.SystemPrompt <= 0 || cx.UserRules <= 0 || cx.MCPTools <= 0 {
		t.Fatalf("codex breakdown mismatch: ok=%v cb=%+v", ok, cx)
	}

	// 3. Copilot CLI
	cpDir := filepath.Join(dir, "cp-s1")
	if err := os.MkdirAll(cpDir, 0o755); err != nil {
		t.Fatal(err)
	}
	cpPath := filepath.Join(cpDir, "events.jsonl")
	cpData := "" +
		`{"type":"session.start","timestamp":"` + nowStr + `","data":{"sessionId":"cp-s1"}}` + "\n" +
		`{"type":"system.message","timestamp":"` + nowStr + `","data":{"role":"system","content":"Copilot system prompt"}}` + "\n" +
		`{"type":"skill.invoked","timestamp":"` + nowStr + `","data":{"skillName":"git-helper","content":"skill text"}}` + "\n" +
		`{"type":"tool.execution_start","timestamp":"` + nowStr + `","data":{"toolCallId":"tc1","toolName":"search","mcpServerName":"github","arguments":{"q":"x"}}}` + "\n" +
		`{"type":"tool.execution_complete","timestamp":"` + nowStr + `","data":{"toolCallId":"tc1","result":{"content":"found 3 issues"}}}` + "\n" +
		`{"type":"session.usage_record","timestamp":"` + nowStr + `","data":{"usage":{"model":"claude-sonnet-4-6","inputTokens":6000,"outputTokens":200}}}` + "\n"
	if err := os.WriteFile(cpPath, []byte(cpData), 0o644); err != nil {
		t.Fatal(err)
	}
	cp, ok := ParseCopilotContextBreakdown(cpPath)
	if !ok || cp.ContextUsed != 6000 || cp.SystemPrompt <= 0 || cp.Skills <= 0 || cp.MCPTools <= 0 {
		t.Fatalf("copilot breakdown mismatch: ok=%v cb=%+v", ok, cp)
	}

	// 4. OMP（使用落盘的 contextSnapshot.nonMessageTokens 锚定固定开销）
	ompPath := filepath.Join(dir, "2026-12-07_omp1.jsonl")
	ompData := "" +
		`{"type":"session","id":"omp1","timestamp":"` + nowStr + `"}` + "\n" +
		`{"type":"message","timestamp":"` + nowStr + `","message":{"role":"user","content":"fix bug"}}` + "\n" +
		`{"type":"message","timestamp":"` + nowStr + `","message":{"role":"assistant","model":"claude-sonnet-4-6","content":[{"type":"text","text":"fixed"}],"usage":{"input":1000,"cacheRead":9000,"output":40},"contextSnapshot":{"promptTokens":10000,"nonMessageTokens":7000}}}` + "\n"
	if err := os.WriteFile(ompPath, []byte(ompData), 0o644); err != nil {
		t.Fatal(err)
	}
	omp, ok := ParsePiFamilyContextBreakdown(ompPath, "omp")
	if !ok || omp.ContextUsed != 10000 || omp.SystemOverhead != 7000 || omp.TotalBucketTokens() != 10000 {
		t.Fatalf("omp breakdown mismatch: ok=%v cb=%+v", ok, omp)
	}
}

func TestParsePhase3Extractors(t *testing.T) {
	dir := t.TempDir()
	nowStr := time.Now().UTC().Format(time.RFC3339)

	// DSH
	dshPath := filepath.Join(dir, "dsh-s1", "session.v4.jsonl")
	_ = os.MkdirAll(filepath.Dir(dshPath), 0o755)
	dshData := "" +
		`{"type":"session","id":"dsh-s1","time":1796600000000}` + "\n" +
		`{"type":"request/context","time":1796600001000,"data":{"model":"deepseek-v4","contextWindow":131072}}` + "\n" +
		`{"type":"request/header","time":1796600001000,"data":{"header":{"config":{"model":"deepseek-v4"},"tools":["read","mcp__ctx__search"]}}}` + "\n" +
		`{"type":"system/message","time":1796600001000,"data":{"message":{"role":"system","content":[{"type":"text","text":"You are DSH"}]}}}` + "\n" +
		`{"type":"user/message","time":1796600002000,"data":{"content":[{"type":"text","text":"hello dsh"}]}}` + "\n" +
		`{"type":"assistant/message","time":1796600003000,"data":{"message":{"role":"assistant","content":[{"type":"text","text":"hi"}]},"usage":{"inputTokens":800,"cacheReadTokens":1200,"outputTokens":20}}}` + "\n"
	_ = os.WriteFile(dshPath, []byte(dshData), 0o644)
	if cb, ok := ParseDSHContextBreakdown(dshPath); !ok || cb.ContextUsed != 2000 || cb.ContextLimit != 131072 || cb.SystemPrompt <= 0 || cb.SystemTools <= 0 {
		t.Fatalf("dsh mismatch: ok=%v cb=%+v", ok, cb)
	}

	// OpenCode SQLite
	ocDBPath := filepath.Join(dir, "opencode.db")
	ocDB, err := sql.Open("sqlite", ocDBPath)
	if err != nil {
		t.Fatal(err)
	}
	_, _ = ocDB.Exec(`
CREATE TABLE message (id TEXT PRIMARY KEY, session_id TEXT, time_created INTEGER, time_updated INTEGER, data TEXT);
CREATE TABLE part (id TEXT PRIMARY KEY, message_id TEXT, session_id TEXT, time_created INTEGER, data TEXT);
`)
	nowMs := time.Now().UTC().UnixMilli()
	_, _ = ocDB.Exec(`INSERT INTO message VALUES('m1','oc1',?,?,?)`, nowMs, nowMs, `{"role":"user"}`)
	_, _ = ocDB.Exec(`INSERT INTO message VALUES('m2','oc1',?,?,?)`, nowMs+1, nowMs+1, `{"role":"assistant","modelID":"claude-sonnet-4-6","tokens":{"input":400,"output":50,"cache":{"read":1600,"write":0}}}`)
	_, _ = ocDB.Exec(`INSERT INTO part VALUES('p1','m1','oc1',?,?)`, nowMs, `{"type":"text","text":"explain architecture"}`)
	_, _ = ocDB.Exec(`INSERT INTO part VALUES('p2','m2','oc1',?,?)`, nowMs+1, `{"type":"tool","tool":"read","state":{"status":"completed","input":{"path":"a.go"},"output":"package main"}}`)
	_ = ocDB.Close()
	if list, err := ParseOpenCodeSchemaContextBreakdowns(ocDBPath, "opencode", time.Now().UTC().Add(-time.Hour)); err != nil || len(list) != 1 || list[0].ContextUsed != 2000 || list[0].ToolResults <= 0 {
		t.Fatalf("opencode mismatch: len=%d err=%v list=%+v", len(list), err, list)
	}

	// Kimi CLI (context.jsonl + wire.jsonl)
	kimiDir := filepath.Join(dir, "sessions", "grp", "k1")
	_ = os.MkdirAll(kimiDir, 0o755)
	_ = os.WriteFile(filepath.Join(kimiDir, "context.jsonl"), []byte(`{"role":"_system_prompt","content":"Kimi system prompt"}`+"\n"+`{"role":"user","content":"hi kimi"}`+"\n"), 0o644)
	kimiWire := filepath.Join(kimiDir, "wire.jsonl")
	_ = os.WriteFile(kimiWire, []byte(`{"timestamp":"`+nowStr+`","message":{"type":"StatusUpdate","payload":{"model":"kimi-k2","token_usage":{"input_other":300,"input_cache_read":700,"output":20}}}}`+"\n"), 0o644)
	if cb, ok := ParseKimiContextBreakdown(kimiWire); !ok || cb.ContextUsed != 1000 || cb.SystemPrompt <= 0 {
		t.Fatalf("kimi mismatch: ok=%v cb=%+v", ok, cb)
	}

	// Qwen JSONL + Gemini JSON
	qwenPath := filepath.Join(dir, "q1.jsonl")
	_ = os.WriteFile(qwenPath, []byte(`{"type":"user","sessionId":"q1","timestamp":"`+nowStr+`","content":"hello qwen"}`+"\n"+`{"type":"assistant","sessionId":"q1","model":"qwen3-coder","contextWindowSize":262144,"timestamp":"`+nowStr+`","content":"ok","usageMetadata":{"promptTokenCount":1500,"candidatesTokenCount":30}}`+"\n"), 0o644)
	if cb, ok := ParseGeminiOrQwenJSONLContextBreakdown(qwenPath, "qwen"); !ok || cb.ContextUsed != 1500 || cb.ContextLimit != 262144 {
		t.Fatalf("qwen mismatch: ok=%v cb=%+v", ok, cb)
	}

	// Cline CLI
	clinePath := filepath.Join(dir, "c1.messages.json")
	_ = os.WriteFile(clinePath, []byte(`{"sessionId":"c1","system_prompt":"Cline system","messages":[{"role":"user","content":"run test"},{"role":"assistant","modelInfo":{"id":"claude-sonnet-4-6"},"content":[{"type":"text","text":"running"}],"metrics":{"inputTokens":2500,"outputTokens":40}}]}`), 0o644)
	if cb, ok := ParseClineCLIContextBreakdown(clinePath); !ok || cb.ContextUsed != 2500 || cb.SystemPrompt <= 0 {
		t.Fatalf("cline cli mismatch: ok=%v cb=%+v", ok, cb)
	}

	// Hermes SQLite
	hermesDBPath := filepath.Join(dir, "state.db")
	hDB, err := sql.Open("sqlite", hermesDBPath)
	if err != nil {
		t.Fatal(err)
	}
	_, _ = hDB.Exec(`
CREATE TABLE sessions (id TEXT PRIMARY KEY, model TEXT, started_at REAL);
CREATE TABLE messages (id INTEGER PRIMARY KEY AUTOINCREMENT, session_id TEXT, role TEXT, content TEXT, active INTEGER, _compressed_summary INTEGER, display_kind TEXT);
`)
	_, _ = hDB.Exec(`INSERT INTO sessions VALUES('h1','claude-sonnet-4-6', ?)`, float64(time.Now().UTC().Unix()))
	_, _ = hDB.Exec(`INSERT INTO messages(session_id,role,content,active,_compressed_summary,display_kind) VALUES('h1','system','Hermes sys',1,0,''),('h1','user','older msg',0,0,''),('h1','assistant','compacted digest',1,1,''),('h1','user','delegation done',1,0,'async_delegation_complete')`)
	_ = hDB.Close()
	if list, err := ParseHermesContextBreakdowns(hermesDBPath, time.Now().UTC().Add(-time.Hour)); err != nil || len(list) != 1 || list[0].SystemPrompt <= 0 || list[0].CompactionSummary <= 0 || list[0].SubagentNotices <= 0 {
		t.Fatalf("hermes mismatch: len=%d err=%v list=%+v", len(list), err, list)
	}
}

func TestUsageSyncerReportsContextSnapshots(t *testing.T) {
	var received []apitypes.SessionContextBreakdown
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		var req apitypes.UsageReportRequest
		if err := json.NewDecoder(r.Body).Decode(&req); err != nil {
			w.WriteHeader(http.StatusBadRequest)
			return
		}
		received = append(received, req.ContextSnapshots...)
		w.Header().Set("Content-Type", "application/json")
		_, _ = w.Write([]byte(`{"ok":true,"accepted":1}`))
	}))
	defer srv.Close()

	dir := t.TempDir()
	projDir := filepath.Join(dir, "projects", "demo")
	_ = os.MkdirAll(projDir, 0o755)
	nowStr := time.Now().UTC().Format(time.RFC3339)
	clFile := filepath.Join(projDir, "sess-live.jsonl")
	_ = os.WriteFile(clFile, []byte(
		`{"type":"user","sessionId":"sess-live","timestamp":"`+nowStr+`","message":{"role":"user","content":"check tests"}}`+"\n"+
			`{"type":"assistant","sessionId":"sess-live","timestamp":"`+nowStr+`","message":{"id":"m1","role":"assistant","model":"claude-sonnet-4-6","content":[{"type":"text","text":"all green"}],"usage":{"input_tokens":400,"cache_read_input_tokens":3600,"output_tokens":30}}}`+"\n",
	), 0o644)

	cfg := &Config{
		ServerURL:         srv.URL,
		Key:               "test-key",
		MachineID:         "m1",
		MachineName:       "m1",
		ClaudeProjectsDir: filepath.Join(dir, "projects"),
		UsageStateFile:    filepath.Join(dir, "cursors.json"),
	}
	u := NewUsageSyncer(cfg, NewReporter(cfg), nil)
	if err := u.SyncOnce(); err != nil {
		t.Fatalf("SyncOnce failed: %v", err)
	}
	if len(received) != 1 {
		t.Fatalf("expected 1 context snapshot reported, got %d", len(received))
	}
	if received[0].Agent != "claude" || received[0].SessionID != "sess-live" || received[0].ContextUsed != 4000 {
		t.Fatalf("unexpected reported context snapshot: %+v", received[0])
	}

	// 二次同步文件未变动时不应重复上报上下文快照
	received = nil
	if err := u.SyncOnce(); err != nil {
		t.Fatalf("second SyncOnce failed: %v", err)
	}
	if len(received) != 0 {
		t.Fatalf("unchanged file should not re-report context snapshot, got %d", len(received))
	}
}

func TestContextBreakdownEdgeCases(t *testing.T) {
	dir := t.TempDir()
	now := time.Now().UTC()
	nowStr := now.Format(time.RFC3339)

	// 1. OpenCode / Kilo / ZCode SQLite 使用秒级 Unix time_updated 不被毫秒阈值误滤掉
	ocSecPath := filepath.Join(dir, "opencode-sec.db")
	ocDB, err := sql.Open("sqlite", ocSecPath)
	if err != nil {
		t.Fatal(err)
	}
	_, _ = ocDB.Exec(`
CREATE TABLE message (id TEXT PRIMARY KEY, session_id TEXT, time_created INTEGER, time_updated INTEGER, data TEXT);
CREATE TABLE part (id TEXT PRIMARY KEY, message_id TEXT, session_id TEXT, time_created INTEGER, data TEXT);
`)
	nowSec := now.Unix()
	_, _ = ocDB.Exec(`INSERT INTO message VALUES('m1','oc-sec-1',?,?,?)`, nowSec, nowSec, `{"role":"user"}`)
	_, _ = ocDB.Exec(`INSERT INTO message VALUES('m2','oc-sec-1',?,?,?)`, nowSec+1, nowSec+1, `{"role":"assistant","modelID":"claude-sonnet-4-6","tokens":{"input":500,"output":40,"cache":{"read":1500,"write":0}}}`)
	_, _ = ocDB.Exec(`INSERT INTO part VALUES('p1','m1','oc-sec-1',?,?)`, nowSec, `{"type":"text","text":"unix seconds query"}`)
	_ = ocDB.Close()
	if list, err := ParseOpenCodeSchemaContextBreakdowns(ocSecPath, "opencode", now.Add(-time.Hour)); err != nil || len(list) != 1 || list[0].SessionID != "oc-sec-1" || list[0].ContextUsed != 2000 {
		t.Fatalf("opencode unix-seconds time_updated mismatch: len=%d err=%v list=%+v", len(list), err, list)
	}

	// 2. Hermes \x00json: 多模态 base64 图片消息必须折叠为 ~1000 词元，避免按纯文本算爆成数十万词元
	hermesPath := filepath.Join(dir, "hermes-mm.db")
	hDB, err := sql.Open("sqlite", hermesPath)
	if err != nil {
		t.Fatal(err)
	}
	_, _ = hDB.Exec(`
CREATE TABLE sessions (id TEXT PRIMARY KEY, model TEXT, started_at REAL);
CREATE TABLE messages (id INTEGER PRIMARY KEY AUTOINCREMENT, session_id TEXT, role TEXT, content TEXT, active INTEGER, _compressed_summary INTEGER, display_kind TEXT);
`)
	hugeBase64 := strings.Repeat("A", 400*1024)
	mmContent := "\x00json:" + `[{"type":"text","text":"describe this screenshot"},{"type":"image_url","image_url":{"url":"data:image/png;base64,` + hugeBase64 + `"}}]`
	_, _ = hDB.Exec(`INSERT INTO sessions VALUES('h-mm','claude-sonnet-4-6', ?)`, float64(now.Unix()))
	_, _ = hDB.Exec(`INSERT INTO messages(session_id,role,content,active,_compressed_summary,display_kind) VALUES('h-mm','user',?,1,0,'')`, mmContent)
	_ = hDB.Close()
	hList, err := ParseHermesContextBreakdowns(hermesPath, now.Add(-time.Hour))
	if err != nil || len(hList) != 1 {
		t.Fatalf("hermes multimodal failed: len=%d err=%v", len(hList), err)
	}
	if hList[0].UserMessages > 2000 || hList[0].UserMessages < 900 {
		t.Fatalf("expected folded multimodal image tokens (~1000), got user_messages=%d (base64 leaked!)", hList[0].UserMessages)
	}

	// 3. Claude 流式同 message.id 分片：首片 usage 为 0、尾片含真实 usage（及 cache_creation）必须正确锚定
	claudeStream := filepath.Join(dir, "claude-stream.jsonl")
	claudeData := "" +
		`{"type":"user","sessionId":"cl-stream","timestamp":"` + nowStr + `","message":{"role":"user","content":"hello"}}` + "\n" +
		`{"type":"assistant","sessionId":"cl-stream","timestamp":"` + nowStr + `","message":{"id":"msg_same","role":"assistant","model":"claude-sonnet-4-6","content":[{"type":"thinking","thinking":"hmm"}],"usage":{"input_tokens":0,"output_tokens":0}}}` + "\n" +
		`{"type":"assistant","sessionId":"cl-stream","timestamp":"` + nowStr + `","message":{"id":"msg_same","role":"assistant","model":"claude-sonnet-4-6","content":[{"type":"text","text":"done"}],"usage":{"input_tokens":600,"cache_read_input_tokens":4400,"cache_creation":{"ephemeral_5m_input_tokens":1000},"output_tokens":20}}}` + "\n"
	if err := os.WriteFile(claudeStream, []byte(claudeData), 0o644); err != nil {
		t.Fatal(err)
	}
	cl, ok := ParseClaudeFamilyContextBreakdown(claudeStream, "claude")
	if !ok || cl.ContextUsed != 6000 {
		t.Fatalf("claude streaming same-id usage anchor mismatch: ok=%v cb=%+v", ok, cl)
	}

	// 4. DSH 多轮重复 request/header 不得覆盖掉历史 MCP 工具调用结果，且 zst 压缩文件在解压上限内正常解析
	dshDir := filepath.Join(dir, "dsh-mcp")
	_ = os.MkdirAll(dshDir, 0o755)
	dshPlain := "" +
		`{"type":"session","id":"dsh-mcp","time":1796600000000}` + "\n" +
		`{"type":"request/header","time":1796600001000,"data":{"header":{"config":{"model":"deepseek-v4"},"tools":["read","mcp__ctx__search"]}}}` + "\n" +
		`{"type":"tool/call","time":1796600002000,"data":{"callId":"c1","name":"mcp__ctx__search"}}` + "\n" +
		`{"type":"tool/result","time":1796600003000,"data":{"message":{"toolCallId":"c1","content":"` + strings.Repeat("mcp-doc-result ", 100) + `"}}}` + "\n" +
		`{"type":"request/header","time":1796600004000,"data":{"header":{"config":{"model":"deepseek-v4"},"tools":["read","mcp__ctx__search"]}}}` + "\n" +
		`{"type":"assistant/message","time":1796600005000,"data":{"message":{"role":"assistant","content":[{"type":"text","text":"done"}]},"usage":{"inputTokens":2000,"cacheReadTokens":0,"outputTokens":20}}}` + "\n"
	enc, err := zstd.NewWriter(nil)
	if err != nil {
		t.Fatal(err)
	}
	zstData := enc.EncodeAll([]byte(dshPlain), nil)
	_ = enc.Close()
	dshZstPath := filepath.Join(dshDir, "session.v4.jsonl.zst")
	if err := os.WriteFile(dshZstPath, zstData, 0o644); err != nil {
		t.Fatal(err)
	}
	dshCB, ok := ParseDSHContextBreakdown(dshZstPath)
	if !ok || dshCB == nil {
		t.Fatalf("expected DSH zst breakdown")
	}
	// Header mcp tool def (~120) + mcp tool/result (~375) must both be preserved (> 400).
	if dshCB.MCPTools <= 300 {
		t.Fatalf("DSH second request/header overwrote prior MCP tool results: mcp_tools=%d cb=%+v", dshCB.MCPTools, dshCB)
	}

	// 5. SQLite 提取错误向上透传，绝不静默返回 nil 误推进 ContextModNs
	badDB := filepath.Join(dir, "corrupt.db")
	if err := os.WriteFile(badDB, []byte("not-a-sqlite-file"), 0o644); err != nil {
		t.Fatal(err)
	}
	if _, err := extractContextSnapshotsForPath("openclaw-db", badDB, now.Add(-time.Hour)); err == nil {
		t.Fatalf("expected error propagated for corrupt/locked openclaw SQLite db")
	}
}
