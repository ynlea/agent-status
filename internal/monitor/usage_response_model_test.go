package monitor

import (
	"database/sql"
	"os"
	"path/filepath"
	"testing"
	"time"

	"github.com/ynlea/agent-status/pkg/apitypes"
	_ "modernc.org/sqlite"
)

func TestAntigravityResponseModelFromConvDB(t *testing.T) {
	root := t.TempDir()
	convID := "conv-neon-1"
	logDir := filepath.Join(root, "brain", convID, ".system_generated", "logs")
	convDir := filepath.Join(root, "conversations")
	if err := os.MkdirAll(logDir, 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.MkdirAll(convDir, 0o755); err != nil {
		t.Fatal(err)
	}

	// 构造含 ChatModelMetadata field 19 (response_model = "neon-s") 的 gen_metadata 记录
	chatBlob := append(pbTagBytes(19, []byte("neon-s")), pbTagBytes(21, []byte("Gemini 4 Neon (High)"))...)
	genBlob := append(pbTagBytes(1, chatBlob), pbTagVarint(2, 2)...)

	dbPath := filepath.Join(convDir, convID+".db")
	db, err := sql.Open("sqlite", dbPath)
	if err != nil {
		t.Fatal(err)
	}
	_, err = db.Exec(`
CREATE TABLE steps (idx INTEGER PRIMARY KEY, metadata BLOB);
CREATE TABLE gen_metadata (idx INTEGER PRIMARY KEY, data BLOB);
INSERT INTO gen_metadata(idx, data) VALUES (0, ?);
`, genBlob)
	if err != nil {
		t.Fatal(err)
	}
	_ = db.Close()

	logPath := filepath.Join(logDir, "transcript.jsonl")
	line := `{"step_index":2,"type":"PLANNER_RESPONSE","created_at":"2026-12-08T05:34:43Z","model":"gemini-4-neon-high","input_tokens":2000,"cache_read_tokens":800,"output_tokens":300}` + "\n"
	if err := os.WriteFile(logPath, []byte(line), 0o644); err != nil {
		t.Fatal(err)
	}

	evs, _, err := ParseAntigravityUsageFile(logPath, 0, "/work/demo")
	if err != nil || len(evs) != 1 {
		t.Fatalf("evs=%+v err=%v", evs, err)
	}
	if evs[0].Model != "gemini-4-neon-high" || evs[0].ResponseModel != "neon-s" {
		t.Fatalf("expected model=gemini-4-neon-high response_model=neon-s, got %+v", evs[0])
	}
}

func TestCopilotClaudeGeminiOpenCodePiResponseModel(t *testing.T) {
	root := t.TempDir()

	// 1. Copilot session-store.db：区分请求模型与 copilot_usage_model，且 auto 回落到计费模型
	cpDBPath := filepath.Join(root, "session-store.db")
	db, err := sql.Open("sqlite", cpDBPath)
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
INSERT INTO sessions VALUES ('s1', '/work/cp', '2026-12-08T05:00:00Z');
INSERT INTO assistant_usage_events(session_id, model, copilot_usage_model, input_tokens, output_tokens, cache_read_tokens, cache_write_tokens, reasoning_tokens, created_at)
VALUES ('s1', 'claude-sonnet-4.6', 'claude-sonnet-4-6-20260217', 1000, 120, 400, 0, 0, '2026-12-08T05:01:00Z');
INSERT INTO assistant_usage_events(session_id, model, copilot_usage_model, input_tokens, output_tokens, cache_read_tokens, cache_write_tokens, reasoning_tokens, created_at)
VALUES ('s1', 'auto', 'gpt-5.2', 500, 80, 100, 0, 0, '2026-12-08T05:02:00Z');
`)
	if err != nil {
		t.Fatal(err)
	}
	_ = db.Close()

	cpEvs, _, err := ParseCopilotSessionStoreDB(cpDBPath, 0, nil)
	if err != nil || len(cpEvs) != 2 {
		t.Fatalf("cpEvs=%+v err=%v", cpEvs, err)
	}
	if cpEvs[0].Model != "claude-sonnet-4.6" || cpEvs[0].ResponseModel != "claude-sonnet-4-6-20260217" {
		t.Fatalf("cpEv0=%+v", cpEvs[0])
	}
	if cpEvs[1].Model != "gpt-5.2" || cpEvs[1].ResponseModel != "gpt-5.2" {
		t.Fatalf("cpEv1=%+v", cpEvs[1])
	}

	// 2. Copilot OTel：同时保留 request.model 与 response.model
	otelPath := filepath.Join(root, "copilot-otel.jsonl")
	otelLine := `{"spanId":"sp1","timestamp":"2026-12-08T05:03:00Z","attributes":{"gen_ai.request.model":"claude-sonnet-4.6","gen_ai.response.model":"claude-sonnet-4-6-20260217","gen_ai.usage.input_tokens":600,"gen_ai.usage.output_tokens":90}}` + "\n"
	_ = os.WriteFile(otelPath, []byte(otelLine), 0o644)
	cpOtelEvs, _, err := ParseCopilotOTELFile(otelPath, 0)
	if err != nil || len(cpOtelEvs) != 1 {
		t.Fatalf("cpOtelEvs=%+v err=%v", cpOtelEvs, err)
	}
	if cpOtelEvs[0].Model != "claude-sonnet-4.6" || cpOtelEvs[0].ResponseModel != "claude-sonnet-4-6-20260217" {
		t.Fatalf("cpOtelEv0=%+v", cpOtelEvs[0])
	}

	// 3. Claude Code：assistant.message.model 即上游返回模型
	claudePath := filepath.Join(root, "claude-s1.jsonl")
	claudeLine := `{"type":"assistant","sessionId":"cs1","timestamp":"2026-12-08T05:04:00Z","message":{"id":"m1","role":"assistant","model":"claude-sonnet-5","usage":{"input_tokens":300,"output_tokens":60}}}` + "\n"
	_ = os.WriteFile(claudePath, []byte(claudeLine), 0o644)
	clEvs, _, err := ParseClaudeUsageFile(claudePath, 0)
	if err != nil || len(clEvs) != 1 {
		t.Fatalf("clEvs=%+v err=%v", clEvs, err)
	}
	if clEvs[0].Model != "claude-sonnet-5" || clEvs[0].ResponseModel != "claude-sonnet-5" {
		t.Fatalf("clEv0=%+v", clEvs[0])
	}

	// 4. Gemini CLI：优先提取 modelVersion，其次消息级 model
	gemEv, ok := buildGeminiEvent(map[string]interface{}{
		"id":           "g1",
		"timestamp":    "2026-12-08T05:05:00Z",
		"model":        "gemini-2.5-pro",
		"modelVersion": "gemini-2.5-pro-06-05",
		"tokens":       map[string]interface{}{"input": float64(500), "output": float64(100)},
	}, "gs1", "gemini-2.5-pro", "/work/g", 0, time.Now().UTC())
	if !ok || gemEv.Model != "gemini-2.5-pro" || gemEv.ResponseModel != "gemini-2.5-pro-06-05" {
		t.Fatalf("gemEv=%+v ok=%v", gemEv, ok)
	}

	// 5. OpenCode：支持 responseModelID
	ocRaw := []byte(`{"id":"ocm1","role":"assistant","sessionID":"ocs1","modelID":"openrouter/auto","responseModelID":"anthropic/claude-sonnet-4-6","tokens":{"input":200,"output":50},"time":{"created":1796708000000}}`)
	ocEv, _, ok := parseOpenCodeMessageJSON(ocRaw, "opencode", "ocm1", "ocs1", 0, "", "", "")
	if !ok || ocEv.Model != "openrouter/auto" || ocEv.ResponseModel != "anthropic/claude-sonnet-4-6" {
		t.Fatalf("ocEv=%+v ok=%v", ocEv, ok)
	}

	// 6. OpenClaw / Pi：透传 responseModel 与 OpenClaw 实际调度模型
	sid, lm, lc := "ocl1", "", ""
	ocwLine := `{"type":"message","id":"m1","timestamp":"2026-12-08T05:06:00Z","message":{"role":"assistant","model":"openai/gpt-5.4","usage":{"input":100,"output":40}}}`
	ocwEv, ok := parsePiFamilyLine(ocwLine, filepath.Join(root, "ocl1.jsonl"), "openclaw", &sid, &lm, &lc)
	if !ok || ocwEv.Model != "openai/gpt-5.4" || ocwEv.ResponseModel != "openai/gpt-5.4" {
		t.Fatalf("ocwEv=%+v ok=%v", ocwEv, ok)
	}

	// 7. OTel 补丁绑定：仅带 gen_ai.response.model 也可将上游返回模型回填到同批事件
	now := time.Date(2026, 12, 8, 5, 10, 0, 0, time.UTC)
	events := []apitypes.UsageEvent{{
		DedupeKey:    "gemini:s1:m1",
		Agent:        "gemini",
		Model:        "gemini-2.5-pro",
		SessionID:    "s1",
		OccurredAt:   now,
		InputTokens:  400,
		OutputTokens: 120,
	}}
	patchFile := filepath.Join(root, "gemini-otel.jsonl")
	patchLine := `{"name":"gen_ai.chat","timestamp":"2026-12-08T05:10:01Z","attributes":{"session.id":"s1","gen_ai.request.model":"gemini-2.5-pro","gen_ai.response.model":"gemini-2.5-pro-preview-06-05","gen_ai.usage.output_tokens":120}}` + "\n"
	_ = os.WriteFile(patchFile, []byte(patchLine), 0o644)
	patches, _, err := ParseOtelTimingFile(patchFile, "gemini", 0)
	if err != nil || len(patches) != 1 {
		t.Fatalf("patches=%+v err=%v", patches, err)
	}
	if patches[0].ResponseModel != "gemini-2.5-pro-preview-06-05" {
		t.Fatalf("patch0=%+v", patches[0])
	}
	rem := bindTimingPatchesToEvents(events, patches)
	if len(rem) != 0 || events[0].ResponseModel != "gemini-2.5-pro-preview-06-05" {
		t.Fatalf("rem=%+v ev0=%+v", rem, events[0])
	}
}
