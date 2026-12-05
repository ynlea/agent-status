package monitor

import (
	"database/sql"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"testing"

	"github.com/klauspost/compress/zstd"
	"github.com/ynlea/agent-status/pkg/apitypes"
	_ "modernc.org/sqlite"
)

func compressZstdForTest(t *testing.T, data []byte) []byte {
	t.Helper()
	enc, err := zstd.NewWriter(nil)
	if err != nil {
		t.Fatal(err)
	}
	defer enc.Close()
	return enc.EncodeAll(data, nil)
}

func TestParsePiFamilyOmpAndOmo(t *testing.T) {
	dir := t.TempDir()
	p := filepath.Join(dir, "2026-11-17T09-00-47-727Z_01a1e8bc.jsonl")
	body := strings.Join([]string{
		`{"type":"session","version":3,"id":"sess-omp-1","timestamp":"2026-11-17T09:00:47.727Z","cwd":"/work/erp"}`,
		`{"type":"message","id":"m1","timestamp":"2026-11-17T09:00:50.000Z","message":{"role":"assistant","model":"gpt-5.4","timestamp":1794906090799,"usage":{"input":1000,"output":100,"cacheRead":200,"cacheWrite":0,"totalTokens":1300,"reasoningTokens":40}}}`,
	}, "\n") + "\n"
	if err := os.WriteFile(p, []byte(body), 0o644); err != nil {
		t.Fatal(err)
	}
	evs, off, lastModel, lastCwd, err := ParsePiFamilyUsageFile(p, "omp", 0, "", "")
	if err != nil {
		t.Fatal(err)
	}
	if len(evs) != 1 {
		t.Fatalf("got %d events, want 1", len(evs))
	}
	ev := evs[0]
	if ev.Agent != "omp" || ev.SessionID != "sess-omp-1" || ev.Cwd != "/work/erp" {
		t.Fatalf("ev=%+v", ev)
	}
	// reasoningTokens(40) 是 output(100) 的子集，拆为 60 + 40 防止双算
	if ev.InputTokens != 1000 || ev.OutputTokens != 60 || ev.ReasoningTokens != 40 || ev.CacheHitTokens != 200 {
		t.Fatalf("tokens=%+v", ev)
	}
	if lastModel != "gpt-5.4" || lastCwd != "/work/erp" || off == 0 {
		t.Fatalf("cursor state model=%q cwd=%q off=%d", lastModel, lastCwd, off)
	}
}

func TestParseOpenCodeSQLiteAndLegacyDedup(t *testing.T) {
	dir := t.TempDir()
	dbPath := filepath.Join(dir, "opencode.db")
	db, err := sql.Open("sqlite", dbPath)
	if err != nil {
		t.Fatal(err)
	}
	_, err = db.Exec(`
CREATE TABLE session (id TEXT PRIMARY KEY, parent_id TEXT, directory TEXT);
CREATE TABLE message (id TEXT PRIMARY KEY, session_id TEXT, time_created INTEGER, time_updated INTEGER, data TEXT);
INSERT INTO session VALUES ('s1', NULL, '/repo/app');
INSERT INTO session VALUES ('s1_child', 's1', '/repo/app');
INSERT INTO message VALUES (
  'msg_1', 's1', 1777534134744, 1777534147327,
  '{"id":"msg_1","role":"assistant","modelID":"deepseek-v4-pro","path":{"cwd":"/repo/app"},"tokens":{"input":264,"output":311,"reasoning":20,"cache":{"read":115072,"write":10}},"time":{"created":1777534134744}}'
);
INSERT INTO message VALUES (
  'msg_child', 's1_child', 1777534150000, 1777534155000,
  '{"id":"msg_child","role":"assistant","modelID":"deepseek-v4-flash","tokens":{"input":100,"output":50,"reasoning":0,"cache":{"read":500,"write":0}},"time":{"created":1777534150000}}'
);
`)
	if err != nil {
		t.Fatal(err)
	}
	_ = db.Close()

	evs, wm, err := ParseOpenCodeSQLite(dbPath, 0)
	if err != nil {
		t.Fatal(err)
	}
	if len(evs) != 2 || wm != 1777534155000 {
		t.Fatalf("evs=%d wm=%d", len(evs), wm)
	}
	if evs[0].DedupeKey != "opencode:msg_1" || evs[0].Cwd != "/repo/app" || evs[0].InputTokens != 264 || evs[0].CacheHitTokens != 115072 {
		t.Fatalf("ev0=%+v", evs[0])
	}
	// 子会话独立调用同样计入，并从 session.directory 回填 cwd
	if evs[1].DedupeKey != "opencode:msg_child" || evs[1].Cwd != "/repo/app" {
		t.Fatalf("ev1=%+v", evs[1])
	}

	// 旧版 JSON 文件应产出与 SQLite 完全一致的 DedupeKey
	legacyDir := filepath.Join(dir, "storage", "message", "s1")
	_ = os.MkdirAll(legacyDir, 0o755)
	legacyFile := filepath.Join(legacyDir, "msg_1.json")
	_ = os.WriteFile(legacyFile, []byte(`{"id":"msg_1","sessionID":"s1","role":"assistant","modelID":"deepseek-v4-pro","tokens":{"input":264,"output":311,"cache":{"read":115072,"write":10}},"time":{"created":1777534134744}}`), 0o644)
	legEvs, err := ParseOpenCodeLegacyJSON(legacyFile)
	if err != nil || len(legEvs) != 1 || legEvs[0].DedupeKey != evs[0].DedupeKey {
		t.Fatalf("legacy dedupe mismatch: %+v err=%v", legEvs, err)
	}
}

func TestParseGeminiSessionJSONAndJSONL(t *testing.T) {
	dir := t.TempDir()
	chatDir := filepath.Join(dir, "projhash", "chats")
	_ = os.MkdirAll(chatDir, 0o755)
	jp := filepath.Join(chatDir, "session-1.json")
	body := `{
  "sessionId": "gem-s1",
  "messages": [
    {"id":"u1","type":"user"},
    {"id":"a1","type":"gemini","timestamp":"2026-11-20T10:00:00Z","model":"gemini-2.5-pro","tokens":{"input":1000,"cached":600,"output":200,"thoughts":80,"tool":50}}
  ]
}`
	_ = os.WriteFile(jp, []byte(body), 0o644)
	evs, err := ParseGeminiSessionJSON(jp)
	if err != nil || len(evs) != 1 {
		t.Fatalf("evs=%+v err=%v", evs, err)
	}
	// uncached input = (1000 - 600) + tool(50) = 450
	if evs[0].InputTokens != 450 || evs[0].OutputTokens != 200 || evs[0].ReasoningTokens != 80 || evs[0].CacheHitTokens != 600 {
		t.Fatalf("gemini tokens=%+v", evs[0])
	}

	jlp := filepath.Join(chatDir, "session-2.jsonl")
	jlBody := strings.Join([]string{
		`{"type":"init","session_id":"gem-s2","model":"gemini-2.5-flash","cwd":"/work/g"}`,
		`{"type":"message","id":"m1","timestamp":"2026-11-20T10:01:00Z","tokens":{"promptTokenCount":500,"cachedContentTokenCount":100,"candidatesTokenCount":40,"thoughtsTokenCount":10}}`,
	}, "\n") + "\n"
	_ = os.WriteFile(jlp, []byte(jlBody), 0o644)
	evs2, _, lastModel, lastCwd, err := ParseGeminiUsageJSONL(jlp, 0, "", "")
	if err != nil || len(evs2) != 1 {
		t.Fatalf("evs2=%+v err=%v", evs2, err)
	}
	if evs2[0].Model != "gemini-2.5-flash" || evs2[0].Cwd != "/work/g" || evs2[0].InputTokens != 400 || lastModel != "gemini-2.5-flash" || lastCwd != "/work/g" {
		t.Fatalf("evs2[0]=%+v model=%q cwd=%q", evs2[0], lastModel, lastCwd)
	}
}

func TestParseDSHZstdSeedSkipAndSlotReplace(t *testing.T) {
	dir := t.TempDir()
	sessDir := filepath.Join(dir, "dsh-sess-1")
	_ = os.MkdirAll(sessDir, 0o755)
	plainLines := strings.Join([]string{
		`{"type":"session","id":"dsh-fork","cwd":"/work/dsh","seedLength":2}`,
		`{"type":"assistant/message","seq":1,"time":1786669450000,"data":{"turn":1,"step":1,"message":{"id":"parent-msg","source":{"model":"deepseek-v4-pro"}},"usage":{"inputTokens":999,"outputTokens":999}}}`,
		`{"type":"assistant/message","seq":2,"time":1786669454000,"data":{"turn":2,"step":1,"message":{"id":"child-msg-1","source":{"model":"alias","replayState":{"response":{"responseModel":"deepseek-v4-pro"}}}},"usage":{"inputTokens":100,"outputTokens":80,"reasoningTokens":30,"cacheReadTokens":500}}}`,
		`{"type":"assistant/message","seq":3,"time":1786669455000,"data":{"turn":2,"step":1,"message":{"id":"child-msg-1-final","source":{"model":"deepseek-v4-pro"}},"usage":{"inputTokens":120,"outputTokens":90,"reasoningTokens":30,"cacheReadTokens":500}}}`,
		`{"type":"llm/retry-started","seq":4,"time":1786669456000,"data":{"turn":2,"step":1}}`,
		`{"type":"assistant/attempt","seq":5,"time":1786669457000,"data":{"turn":2,"step":1,"attemptId":"att-1","message":{"source":{"model":"deepseek-v4-pro"}},"stream":[{"type":"chunk","chunk":{"type":"usage","usage":{"inputTokens":50,"outputTokens":20}}}]}}`,
		`{"type":"compaction/summary","seq":6,"time":1786669458000,"data":{"compactionId":"cmp-1","message":{"source":{"model":"deepseek-v4-flash"}},"usage":{"inputTokens":30,"outputTokens":10}}}`,
	}, "\n") + "\n"

	zstdPath := filepath.Join(sessDir, "session.jsonl.zstd")
	if err := os.WriteFile(zstdPath, compressZstdForTest(t, []byte(plainLines)), 0o644); err != nil {
		t.Fatal(err)
	}
	evs, err := ParseDSHUsageFile(zstdPath)
	if err != nil {
		t.Fatal(err)
	}
	// seq=1 被 seedLength=2 跳过；seq=3 替换 seq=2；retry 后 seq=5 独立计入；seq=6 summary 计入 -> 共 3 条
	if len(evs) != 3 {
		t.Fatalf("got %d events, want 3: %+v", len(evs), evs)
	}
	if evs[0].InputTokens != 120 || evs[0].OutputTokens != 60 || evs[0].ReasoningTokens != 30 || evs[0].CacheHitTokens != 500 || evs[0].Cwd != "/work/dsh" {
		t.Fatalf("ev0=%+v", evs[0])
	}
	if evs[1].InputTokens != 50 || evs[1].OutputTokens != 20 {
		t.Fatalf("ev1=%+v", evs[1])
	}
	if evs[2].Model != "deepseek-v4-flash" || evs[2].InputTokens != 30 {
		t.Fatalf("ev2=%+v", evs[2])
	}
}

func TestParseAntigravityWithWorkspaceLookup(t *testing.T) {
	root := t.TempDir()
	convID := "conv-123"
	logDir := filepath.Join(root, "brain", convID, ".system_generated", "logs")
	_ = os.MkdirAll(logDir, 0o755)
	logPath := filepath.Join(logDir, "transcript.jsonl")
	body := strings.Join([]string{
		`{"step_index":0,"source":"USER_EXPLICIT","type":"USER_INPUT","created_at":"2026-11-21T06:44:23Z"}`,
		`{"step_index":1,"source":"MODEL","type":"PLANNER_RESPONSE","created_at":"2026-11-21T06:44:34Z","model":"claude-opus-4-6","input_tokens":468,"cache_read_tokens":15971,"output_tokens":98}`,
	}, "\n") + "\n"
	_ = os.WriteFile(logPath, []byte(body), 0o644)

	dbPath := filepath.Join(root, "conversation_summaries.db")
	db, err := sql.Open("sqlite", dbPath)
	if err != nil {
		t.Fatal(err)
	}
	_, err = db.Exec(`
CREATE TABLE conversation_summaries (conversation_id TEXT, workspace_uris TEXT);
INSERT INTO conversation_summaries VALUES ('conv-123', '["file:///home/u/projects/agent-status"]');
`)
	if err != nil {
		t.Fatal(err)
	}
	_ = db.Close()

	ws := loadAntigravityWorkspaces([]string{root})
	if ws[convID] != "/home/u/projects/agent-status" {
		t.Fatalf("workspace=%q", ws[convID])
	}
	evs, _, err := ParseAntigravityUsageFile(logPath, 0, ws[convID])
	if err != nil || len(evs) != 1 {
		t.Fatalf("evs=%+v err=%v", evs, err)
	}
	if evs[0].Agent != "antigravity" || evs[0].InputTokens != 468 || evs[0].CacheHitTokens != 15971 || evs[0].Cwd != "/home/u/projects/agent-status" {
		t.Fatalf("ev0=%+v", evs[0])
	}
}

func TestParseCopilotStateStoreDedupAndOTEL(t *testing.T) {
	root := t.TempDir()
	stateDir := filepath.Join(root, "session-state", "cp-s1")
	_ = os.MkdirAll(stateDir, 0o755)
	statePath := filepath.Join(stateDir, "events.jsonl")
	stateBody := strings.Join([]string{
		`{"type":"session.start","timestamp":"2026-11-22T10:00:00Z","data":{"sessionId":"cp-s1","context":{"cwd":"/work/cp"}}}`,
		`{"type":"session.usage_record","id":"ur1","timestamp":"2026-11-22T10:00:05.000Z","data":{"usage":{"model":"gpt-5.2","input_tokens":1000,"output_tokens":50,"cache_read_tokens":700,"cache_write_tokens":0}}}`,
	}, "\n") + "\n"
	_ = os.WriteFile(statePath, []byte(stateBody), 0o644)

	stateEvs, err := ParseCopilotSessionStateFile(statePath)
	if err != nil || len(stateEvs) != 1 {
		t.Fatalf("stateEvs=%+v err=%v", stateEvs, err)
	}
	if stateEvs[0].InputTokens != 300 || stateEvs[0].CacheHitTokens != 700 || stateEvs[0].Cwd != "/work/cp" {
		t.Fatalf("stateEv0=%+v", stateEvs[0])
	}

	// session-store.db 包含 1 条与 state 重叠的记录（±5ms）与 1 条新记录
	dbPath := filepath.Join(root, "session-store.db")
	db, err := sql.Open("sqlite", dbPath)
	if err != nil {
		t.Fatal(err)
	}
	_, err = db.Exec(`
CREATE TABLE sessions (id TEXT PRIMARY KEY, cwd TEXT, created_at TEXT);
CREATE TABLE assistant_usage_events (
  id INTEGER PRIMARY KEY AUTOINCREMENT, session_id TEXT, model TEXT, copilot_usage_model TEXT,
  input_tokens INTEGER, output_tokens INTEGER, cache_read_tokens INTEGER, cache_write_tokens INTEGER,
  reasoning_tokens INTEGER, created_at TEXT
);
INSERT INTO sessions VALUES ('cp-s1', '/work/cp', '2026-11-22T10:00:00Z');
INSERT INTO assistant_usage_events(session_id, model, copilot_usage_model, input_tokens, output_tokens, cache_read_tokens, cache_write_tokens, reasoning_tokens, created_at)
VALUES ('cp-s1', 'gpt-5.2', 'gpt-5.2', 1000, 50, 700, 0, 0, '2026-11-22T10:00:05.005Z');
INSERT INTO assistant_usage_events(session_id, model, copilot_usage_model, input_tokens, output_tokens, cache_read_tokens, cache_write_tokens, reasoning_tokens, created_at)
VALUES ('cp-s1', 'gpt-5.2', '', 400, 30, 100, 0, 5, '2026-11-22T10:01:00.000Z');
`)
	if err != nil {
		t.Fatal(err)
	}
	_ = db.Close()

	turnIdx := newCopilotTurnIndex()
	turnIdx.add(stateEvs[0].SessionID, stateEvs[0].OccurredAt.UnixMilli())
	dbEvs, wm, err := ParseCopilotSessionStoreDB(dbPath, 0, turnIdx)
	if err != nil || len(dbEvs) != 1 || wm != 2 {
		t.Fatalf("dbEvs=%+v wm=%d err=%v", dbEvs, wm, err)
	}
	if dbEvs[0].InputTokens != 300 || dbEvs[0].OutputTokens != 30 || dbEvs[0].ReasoningTokens != 5 {
		t.Fatalf("dbEv0=%+v", dbEvs[0])
	}
}

func TestParseKimiAndQwen(t *testing.T) {
	root := t.TempDir()
	// kimi-code wire.jsonl + workspaces.json
	_ = os.WriteFile(filepath.Join(root, "workspaces.json"), []byte(`{"version":1,"workspaces":{"slug-1":{"root":"/work/kimi","name":"kimi"}}}`), 0o644)
	wireDir := filepath.Join(root, "sessions", "slug-1", "k-sess-1", "agents", "main")
	_ = os.MkdirAll(wireDir, 0o755)
	wirePath := filepath.Join(wireDir, "wire.jsonl")
	_ = os.WriteFile(wirePath, []byte(`{"type":"usage.record","timestamp":"2026-11-22T12:00:00Z","data":{"id":"u1","model":"kimi-code/kimi-k2.5","usage":{"inputOther":200,"output":80,"inputCacheRead":500,"inputCacheCreation":50}}}`+"\n"), 0o644)

	kimiEvs, _, _, kimiCwd, err := ParseKimiUsageFile(wirePath, 0, "", "")
	if err != nil || len(kimiEvs) != 1 {
		t.Fatalf("kimiEvs=%+v err=%v", kimiEvs, err)
	}
	if kimiEvs[0].Model != "kimi-k2.5" || kimiEvs[0].Cwd != "/work/kimi" || kimiCwd != "/work/kimi" || kimiEvs[0].InputTokens != 200 || kimiEvs[0].CacheHitTokens != 500 {
		t.Fatalf("kimiEv0=%+v", kimiEvs[0])
	}

	// qwen chats/*.jsonl
	qwenDir := filepath.Join(root, "qwen", "projects", "demo", "chats")
	_ = os.MkdirAll(qwenDir, 0o755)
	qwenPath := filepath.Join(qwenDir, "chat1.jsonl")
	qwenBody := strings.Join([]string{
		`{"type":"assistant","sessionId":"q-s1","cwd":"/work/qwen","model":"qwen3-coder","timestamp":"2026-11-22T12:10:00Z","usageMetadata":{"promptTokenCount":1000,"cachedContentTokenCount":400,"candidatesTokenCount":120,"thoughtsTokenCount":40,"totalTokenCount":1120}}`,
		`{"type":"assistant","sessionId":"q-s1","model":"gemini-2.5-pro","timestamp":"2026-11-22T12:11:00Z","usageMetadata":{"promptTokenCount":500,"cachedContentTokenCount":100,"candidatesTokenCount":100,"thoughtsTokenCount":30,"totalTokenCount":630}}`,
	}, "\n") + "\n"
	_ = os.WriteFile(qwenPath, []byte(qwenBody), 0o644)
	qEvs, _, _, err := ParseQwenUsageFile(qwenPath, 0, "")
	if err != nil || len(qEvs) != 2 {
		t.Fatalf("qEvs=%+v err=%v", qEvs, err)
	}
	// 第 1 条 OpenAI 兼容格式 (total=prompt+candidates)：thoughts(40) 从 candidates(120) 中拆出为 80 + 40
	if qEvs[0].InputTokens != 600 || qEvs[0].OutputTokens != 80 || qEvs[0].ReasoningTokens != 40 || qEvs[0].Cwd != "/work/qwen" {
		t.Fatalf("qEv0=%+v", qEvs[0])
	}
	// 第 2 条 Gemini 原生格式 (total=prompt+candidates+thoughts)：output=100, reasoning=30 保持独立
	if qEvs[1].InputTokens != 400 || qEvs[1].OutputTokens != 100 || qEvs[1].ReasoningTokens != 30 {
		t.Fatalf("qEv1=%+v", qEvs[1])
	}
}

func TestParseOpenClawSQLiteZstdAndJSONLDedup(t *testing.T) {
	root := t.TempDir()
	agentDir := filepath.Join(root, "main", "agent")
	sessDir := filepath.Join(root, "main", "sessions")
	_ = os.MkdirAll(agentDir, 0o755)
	_ = os.MkdirAll(sessDir, 0o755)

	sessHeader := `{"type":"session","id":"claw-s1","cwd":"/work/claw","timestamp":"2026-11-22T13:00:00Z"}`
	msgLine := `{"type":"message","id":"ev-1","timestamp":"2026-11-22T13:00:05Z","message":{"role":"assistant","model":"claude-sonnet-4-5","timestamp":1795352405000,"usage":{"input":300,"output":60,"cacheRead":900,"cacheWrite":0}}}`

	dbPath := filepath.Join(agentDir, "openclaw-agent.sqlite")
	db, err := sql.Open("sqlite", dbPath)
	if err != nil {
		t.Fatal(err)
	}
	_, err = db.Exec(`CREATE TABLE transcript_events (session_id TEXT, seq INTEGER, event_json TEXT, event_zstd BLOB)`)
	if err != nil {
		t.Fatal(err)
	}
	if _, err = db.Exec(`INSERT INTO transcript_events VALUES ('claw-s1', 1, ?, NULL)`, sessHeader); err != nil {
		t.Fatal(err)
	}
	if _, err = db.Exec(`INSERT INTO transcript_events VALUES ('claw-s1', 2, '', ?)`, compressZstdForTest(t, []byte(msgLine))); err != nil {
		t.Fatal(err)
	}
	_ = db.Close()

	dbEvs, wm, err := ParseOpenClawSQLite(dbPath, 0)
	if err != nil || len(dbEvs) != 1 || wm != 2 {
		t.Fatalf("dbEvs=%+v wm=%d err=%v", dbEvs, wm, err)
	}
	if dbEvs[0].Cwd != "/work/claw" || dbEvs[0].InputTokens != 300 || dbEvs[0].CacheHitTokens != 900 {
		t.Fatalf("dbEv0=%+v", dbEvs[0])
	}

	// 同会话历史 JSONL 文件应产生完全相同的 DedupeKey
	jlPath := filepath.Join(sessDir, "claw-s1.jsonl")
	_ = os.WriteFile(jlPath, []byte(sessHeader+"\n"+msgLine+"\n"), 0o644)
	jlEvs, _, _, _, err := ParseOpenClawJSONL(jlPath, 0, "", "")
	if err != nil || len(jlEvs) != 1 || jlEvs[0].DedupeKey != dbEvs[0].DedupeKey {
		t.Fatalf("openclaw cross-store dedupe mismatch: db=%+v jl=%+v err=%v", dbEvs, jlEvs, err)
	}
}

func TestParseHermesIncrementalDeltas(t *testing.T) {
	dir := t.TempDir()
	dbPath := filepath.Join(dir, "state.db")
	db, err := sql.Open("sqlite", dbPath)
	if err != nil {
		t.Fatal(err)
	}
	_, err = db.Exec(`
CREATE TABLE sessions (id TEXT PRIMARY KEY, model TEXT, billing_provider TEXT, started_at REAL, input_tokens INTEGER, output_tokens INTEGER, cache_read_tokens INTEGER, cache_write_tokens INTEGER, reasoning_tokens INTEGER);
CREATE TABLE session_model_usage (session_id TEXT, model TEXT, billing_provider TEXT, input_tokens INTEGER, output_tokens INTEGER, cache_read_tokens INTEGER, cache_write_tokens INTEGER, reasoning_tokens INTEGER);
INSERT INTO sessions VALUES ('h1', 'claude-opus-4-6', 'anthropic', 1795352400, 0, 0, 0, 0, 0);
INSERT INTO session_model_usage VALUES ('h1', 'claude-opus-4-6', 'anthropic', 1000, 200, 500, 50, 80);
INSERT INTO sessions VALUES ('h_legacy', 'gpt-5.2', 'openai', 1795352500, 400, 100, 0, 0, 20);
`)
	if err != nil {
		t.Fatal(err)
	}
	_ = db.Close()

	baselines := map[string]hermesBaseline{}
	evs1, upd1, err := ParseHermesSQLite(dbPath, baselines)
	if err != nil || len(evs1) != 2 {
		t.Fatalf("evs1=%+v err=%v", evs1, err)
	}
	for k, v := range upd1 {
		baselines[k] = v
	}

	// 再次扫描无增长时应产出 0 条
	evsIdle, _, err := ParseHermesSQLite(dbPath, baselines)
	if err != nil || len(evsIdle) != 0 {
		t.Fatalf("expected 0 idle events, got %+v err=%v", evsIdle, err)
	}

	// 活跃会话继续增长：仅上报增量差值
	db, _ = sql.Open("sqlite", dbPath)
	_, err = db.Exec(`UPDATE session_model_usage SET input_tokens=1500, output_tokens=300, reasoning_tokens=100 WHERE session_id='h1'`)
	if err != nil {
		t.Fatal(err)
	}
	_ = db.Close()

	evs2, _, err := ParseHermesSQLite(dbPath, baselines)
	if err != nil || len(evs2) != 1 {
		t.Fatalf("evs2=%+v err=%v", evs2, err)
	}
	// h1 原始拆桶：tick1 out=120, re=80；tick2 out=200, re=100 -> delta in=500, out=80, re=20
	if evs2[0].InputTokens != 500 || evs2[0].OutputTokens != 80 || evs2[0].ReasoningTokens != 20 {
		t.Fatalf("delta ev=%+v", evs2[0])
	}
}

func TestUsageSyncerMultiModeEndToEnd(t *testing.T) {
	root := t.TempDir()

	// 1) OpenCode SQLite
	ocDir := filepath.Join(root, "opencode")
	_ = os.MkdirAll(ocDir, 0o755)
	ocDB, _ := sql.Open("sqlite", filepath.Join(ocDir, "opencode.db"))
	_, _ = ocDB.Exec(`
CREATE TABLE session (id TEXT PRIMARY KEY, directory TEXT);
CREATE TABLE message (id TEXT PRIMARY KEY, session_id TEXT, time_created INTEGER, time_updated INTEGER, data TEXT);
INSERT INTO session VALUES ('s1', '/repo/oc');
INSERT INTO message VALUES ('m1', 's1', 1777534134744, 1777534147327, '{"id":"m1","role":"assistant","modelID":"deepseek-v4-pro","tokens":{"input":100,"output":50,"cache":{"read":200,"write":0}},"time":{"created":1777534134744}}');
`)
	_ = ocDB.Close()

	// 2) Gemini JSON
	gemDir := filepath.Join(root, "gemini", "h1", "chats")
	_ = os.MkdirAll(gemDir, 0o755)
	_ = os.WriteFile(filepath.Join(gemDir, "session-1.json"), []byte(`{"sessionId":"gs1","messages":[{"id":"g1","timestamp":"2026-11-22T10:00:00Z","model":"gemini-2.5-pro","tokens":{"input":300,"cached":100,"output":40}}]}`), 0o644)

	// 3) Hermes SQLite
	hermesDir := filepath.Join(root, "hermes")
	_ = os.MkdirAll(hermesDir, 0o755)
	hDB, _ := sql.Open("sqlite", filepath.Join(hermesDir, "state.db"))
	_, _ = hDB.Exec(`
CREATE TABLE sessions (id TEXT PRIMARY KEY, model TEXT, started_at REAL, input_tokens INTEGER, output_tokens INTEGER);
INSERT INTO sessions VALUES ('hs1', 'gpt-5.2', 1795352400, 120, 30);
`)
	_ = hDB.Close()

	var mu sync.Mutex
	seenByAgent := map[string]int{}
	reportCalls := 0
	ts := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		var req apitypes.UsageReportRequest
		if json.NewDecoder(r.Body).Decode(&req) == nil {
			mu.Lock()
			reportCalls++
			for _, ev := range req.Events {
				seenByAgent[ev.Agent]++
			}
			mu.Unlock()
		}
		w.WriteHeader(http.StatusOK)
	}))
	defer ts.Close()

	cfg := &Config{
		ServerURL:      ts.URL,
		Key:            "k",
		MachineID:      "m1",
		MachineName:    "m1",
		UsageStateFile: filepath.Join(root, "cursors.json"),
		UsageDirs: map[string]string{
			"opencode": ocDir,
			"gemini":   filepath.Join(root, "gemini"),
			"hermes":   hermesDir,
		},
	}
	us := NewUsageSyncer(cfg, NewReporter(cfg), nil)
	if err := us.SyncOnce(); err != nil {
		t.Fatal(err)
	}
	mu.Lock()
	if seenByAgent["opencode"] != 1 || seenByAgent["gemini"] != 1 || seenByAgent["hermes"] != 1 {
		t.Fatalf("unexpected agent counts: %+v", seenByAgent)
	}
	firstCalls := reportCalls
	mu.Unlock()

	// 第二次无变更同步应完全短路，不发任何上报请求
	if err := us.SyncOnce(); err != nil {
		t.Fatal(err)
	}
	mu.Lock()
	if reportCalls != firstCalls {
		t.Fatalf("expected 0 reports on unchanged second tick, got %d -> %d", firstCalls, reportCalls)
	}
	mu.Unlock()
}
