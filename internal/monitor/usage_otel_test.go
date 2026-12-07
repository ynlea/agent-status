package monitor

import (
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"testing"
	"time"

	"github.com/ynlea/agent-status/internal/store"
	"github.com/ynlea/agent-status/pkg/apitypes"
)

func TestDiscoverLocalOtelFiles(t *testing.T) {
	home := t.TempDir()

	// 1. Qwen settings.json -> telemetry.outfile
	qwenOut := filepath.Join(home, "logs", "qwen-otel.jsonl")
	if err := os.MkdirAll(filepath.Dir(qwenOut), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(qwenOut, []byte("{}\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	if err := os.MkdirAll(filepath.Join(home, ".qwen"), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(home, ".qwen", "settings.json"),
		[]byte(`{"telemetry":{"enabled":true,"outfile":"~/logs/qwen-otel.jsonl"}}`), 0o644); err != nil {
		t.Fatal(err)
	}

	// 2. Gemini settings.json -> telemetry.enabled=false should be skipped
	gemOut := filepath.Join(home, "logs", "gemini-otel.jsonl")
	if err := os.WriteFile(gemOut, []byte("{}\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	if err := os.MkdirAll(filepath.Join(home, ".gemini"), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(home, ".gemini", "settings.json"),
		[]byte(`{"telemetry":{"enabled":false,"outfile":"~/logs/gemini-otel.jsonl"}}`), 0o644); err != nil {
		t.Fatal(err)
	}

	// 3. Codex config.toml -> [otel] outfile
	codexOut := filepath.Join(home, "logs", "codex-otel.jsonl")
	if err := os.WriteFile(codexOut, []byte("{}\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	if err := os.MkdirAll(filepath.Join(home, ".codex"), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(home, ".codex", "config.toml"),
		[]byte("[otel]\noutfile = \"~/logs/codex-otel.jsonl\"\n"), 0o644); err != nil {
		t.Fatal(err)
	}

	// 4. Env var for Copilot & manual override for Claude
	copilotOut := filepath.Join(home, "logs", "copilot-otel.jsonl")
	if err := os.WriteFile(copilotOut, []byte("{}\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	claudeOut := filepath.Join(home, "logs", "claude-otel.jsonl")
	if err := os.WriteFile(claudeOut, []byte("{}\n"), 0o644); err != nil {
		t.Fatal(err)
	}

	cfg := &Config{
		OtelFiles: map[string]string{
			"claude": claudeOut,
		},
	}
	env := map[string]string{
		"COPILOT_OTEL_FILE_EXPORTER_PATH": copilotOut,
	}
	found := discoverLocalOtelFilesWithHome(home, cfg, func(k string) string { return env[k] }, true)

	if len(found["qwen"]) != 1 || found["qwen"][0] != qwenOut {
		t.Fatalf("expected qwen otel file %s, got %v", qwenOut, found["qwen"])
	}
	if len(found["gemini"]) != 0 {
		t.Fatalf("expected disabled gemini telemetry skipped, got %v", found["gemini"])
	}
	if len(found["codex"]) != 1 || found["codex"][0] != codexOut {
		t.Fatalf("expected codex otel file %s, got %v", codexOut, found["codex"])
	}
	if len(found["copilot"]) != 1 || found["copilot"][0] != copilotOut {
		t.Fatalf("expected copilot otel file %s, got %v", copilotOut, found["copilot"])
	}
	if len(found["claude"]) != 1 || found["claude"][0] != claudeOut {
		t.Fatalf("expected claude manual otel file %s, got %v", claudeOut, found["claude"])
	}
}

func TestParseOtelTimingFileAndCopilotTiming(t *testing.T) {
	dir := t.TempDir()
	otelPath := filepath.Join(dir, "telemetry.jsonl")

	// Line 1: Flat Node OTel span with HRTime [s, ns] & gen_ai.response.time_to_first_chunk (seconds)
	line1 := `{"name":"gen_ai.chat","spanId":"sp1","startTime":[1743500000,0],"endTime":[1743500006,500000000],"attributes":{"gen_ai.response.model":"claude-sonnet-4-6","gen_ai.usage.input_tokens":4000,"gen_ai.usage.output_tokens":500,"gen_ai.response.time_to_first_chunk":0.85,"session.id":"sess-1"}}`
	// Line 2: Non-LLM span should be ignored
	line2 := `{"name":"fs.read_file","startTime":[1743500007,0],"endTime":[1743500007,12000000],"attributes":{"path":"/tmp/a"}}`
	// Line 3: Nested OTLP resourceSpans with KeyValue attributes
	line3 := `{"resourceSpans":[{"scopeSpans":[{"spans":[{"name":"qwen-code.llm_request","startTimeUnixNano":"1743500010000000000","endTimeUnixNano":"1743500015000000000","attributes":[{"key":"model","value":{"stringValue":"qwen3-coder-plus"}},{"key":"output_tokens","value":{"intValue":"420"}},{"key":"ttft_ms","value":{"intValue":"620"}}]}]}]}]}`

	if err := os.WriteFile(otelPath, []byte(line1+"\n"+line2+"\n"+line3+"\n"), 0o644); err != nil {
		t.Fatal(err)
	}

	patches, off, err := ParseOtelTimingFile(otelPath, "qwen", 0)
	if err != nil {
		t.Fatalf("ParseOtelTimingFile error: %v", err)
	}
	if off <= 0 {
		t.Fatalf("expected positive offset, got %d", off)
	}
	if len(patches) != 2 {
		t.Fatalf("expected 2 LLM timing patches, got %d: %+v", len(patches), patches)
	}
	if patches[0].TTFTMs != 850 || patches[0].DurationMs != 6500 || patches[0].StreamingMs != 5650 {
		t.Fatalf("unexpected patch[0]: %+v", patches[0])
	}
	if patches[1].Model != "qwen3-coder-plus" || patches[1].TTFTMs != 620 || patches[1].DurationMs != 5000 || patches[1].StreamingMs != 4380 {
		t.Fatalf("unexpected patch[1]: %+v", patches[1])
	}

	// Incremental read at current offset yields 0 new patches
	more, off2, err := ParseOtelTimingFile(otelPath, "qwen", off)
	if err != nil || len(more) != 0 || off2 != off {
		t.Fatalf("expected no new patches on incremental reread, got len=%d off=%d err=%v", len(more), off2, err)
	}

	// Standalone ParseCopilotOTELFile extracts TTFTMs / DurationMs / StreamingMs
	cpEvents, _, err := ParseCopilotOTELFile(otelPath, 0)
	if err != nil {
		t.Fatalf("ParseCopilotOTELFile error: %v", err)
	}
	if len(cpEvents) != 1 {
		t.Fatalf("expected 1 copilot otel event, got %d", len(cpEvents))
	}
	if cpEvents[0].TTFTMs != 850 || cpEvents[0].DurationMs != 6500 || cpEvents[0].StreamingMs != 5650 {
		t.Fatalf("unexpected copilot otel timing: %+v", cpEvents[0])
	}
}

func TestUsageSyncerOtelAntiDoubleCounting(t *testing.T) {
	dir := t.TempDir()
	sqlitePath := filepath.Join(dir, "server.db")
	st, err := store.NewSQLite(sqlitePath)
	if err != nil {
		t.Fatalf("NewSQLite failed: %v", err)
	}
	defer st.Close()

	var receivedBatches []apitypes.UsageReportRequest
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path != "/api/v1/usage/report" {
			w.WriteHeader(http.StatusNotFound)
			return
		}
		var req apitypes.UsageReportRequest
		if err := json.NewDecoder(r.Body).Decode(&req); err != nil {
			w.WriteHeader(http.StatusBadRequest)
			return
		}
		receivedBatches = append(receivedBatches, req)
		acc, dup := st.ApplyUsageReport(req)
		_ = json.NewEncoder(w).Encode(apitypes.UsageReportResponse{OK: true, Accepted: acc, Duplicates: dup})
	}))
	defer srv.Close()

	// Create Copilot root with BOTH session-state AND otel file
	cpRoot := filepath.Join(dir, "copilot")
	stateDir := filepath.Join(cpRoot, "session-state", "sess-cp-1")
	otelDir := filepath.Join(cpRoot, "otel")
	if err := os.MkdirAll(stateDir, 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.MkdirAll(otelDir, 0o755); err != nil {
		t.Fatal(err)
	}

	t0 := time.Date(2026, 4, 1, 10, 0, 10, 0, time.UTC)
	stateLine := `{"id":"u1","type":"session.usage_record","timestamp":"` + t0.Format(time.RFC3339Nano) + `","data":{"usage":{"model":"claude-sonnet-4-6","input_tokens":5000,"output_tokens":600,"cache_read_tokens":20000}}}` + "\n"
	stateFile := filepath.Join(stateDir, "events.jsonl")
	if err := os.WriteFile(stateFile, []byte(stateLine), 0o644); err != nil {
		t.Fatal(err)
	}

	// Same-tick OTel file for call #1
	otelFile := filepath.Join(otelDir, "traces.jsonl")
	otelLine1 := `{"name":"gen_ai.chat","startTime":[` + itoa(t0.Unix()-6) + `,0],"endTime":[` + itoa(t0.Unix()) + `,0],"attributes":{"gen_ai.response.model":"claude-sonnet-4-6","gen_ai.usage.output_tokens":600,"gen_ai.response.time_to_first_chunk":0.75,"session.id":"sess-cp-1"}}` + "\n"
	if err := os.WriteFile(otelFile, []byte(otelLine1), 0o644); err != nil {
		t.Fatal(err)
	}

	cfg := &Config{
		ServerURL:      srv.URL,
		Key:            "k",
		MachineID:      "m-otel",
		MachineName:    "OtelBox",
		UsageStateFile: filepath.Join(dir, "cursors.json"),
		UsageDirs: map[string]string{
			"copilot": cpRoot,
		},
	}
	us := NewUsageSyncer(cfg, &Reporter{Cfg: cfg, Client: srv.Client()}, nil)

	// Tick 1: Same-tick binding (session-state + otel-copilot) -> ZERO double-counting!
	if err := us.SyncOnce(); err != nil {
		t.Fatalf("Tick 1 SyncOnce failed: %v", err)
	}
	sum1 := st.UsageSummary(apitypes.UsageQuery{MachineID: "m-otel"})
	if sum1.EventCount != 1 {
		t.Fatalf("expected EventCount=1 (no double counting), got %d", sum1.EventCount)
	}
	if sum1.AvgTTFTMs == nil || *sum1.AvgTTFTMs != 750 {
		t.Fatalf("expected same-tick bound AvgTTFTMs=750, got %v", sum1.AvgTTFTMs)
	}
	if sum1.AvgTPS == nil || sum1.TPSMode != "stream" {
		t.Fatalf("expected same-tick stream TPS, got avg=%v mode=%s", sum1.AvgTPS, sum1.TPSMode)
	}

	// Tick 2: Call #2 arrives in session-state FIRST (without OTel yet)
	t1 := t0.Add(2 * time.Minute)
	stateLine2 := `{"id":"u2","type":"session.usage_record","timestamp":"` + t1.Format(time.RFC3339Nano) + `","data":{"usage":{"model":"claude-sonnet-4-6","input_tokens":3000,"output_tokens":800,"cache_read_tokens":24000}}}` + "\n"
	if err := os.WriteFile(stateFile, []byte(stateLine+stateLine2), 0o644); err != nil {
		t.Fatal(err)
	}
	if err := us.SyncOnce(); err != nil {
		t.Fatalf("Tick 2 SyncOnce failed: %v", err)
	}
	sum2 := st.UsageSummary(apitypes.UsageQuery{MachineID: "m-otel"})
	if sum2.EventCount != 2 || sum2.TTFTCount != 1 {
		t.Fatalf("after Tick 2 expected EventCount=2 TTFTCount=1, got events=%d ttft=%d", sum2.EventCount, sum2.TTFTCount)
	}

	// Tick 3: OTel flushes Call #2 later -> server-side TimingPatches enriches call #2 WITHOUT inserting a 3rd event!
	otelLine2 := `{"name":"gen_ai.chat","startTime":[` + itoa(t1.Unix()-8) + `,0],"endTime":[` + itoa(t1.Unix()+2) + `,0],"attributes":{"gen_ai.response.model":"claude-sonnet-4-6","gen_ai.usage.output_tokens":800,"gen_ai.response.time_to_first_chunk":1.2,"session.id":"sess-cp-1"}}` + "\n"
	if err := os.WriteFile(otelFile, []byte(otelLine1+otelLine2), 0o644); err != nil {
		t.Fatal(err)
	}
	if err := us.SyncOnce(); err != nil {
		t.Fatalf("Tick 3 SyncOnce failed: %v", err)
	}
	sum3 := st.UsageSummary(apitypes.UsageQuery{MachineID: "m-otel"})
	if sum3.EventCount != 2 {
		t.Fatalf("after Tick 3 expected EventCount still 2 (anti-double-counting), got %d", sum3.EventCount)
	}
	if sum3.TTFTCount != 2 {
		t.Fatalf("after Tick 3 expected TTFTCount=2 (cross-tick server enrichment), got %d", sum3.TTFTCount)
	}
	if sum3.AvgTTFTMs == nil || *sum3.AvgTTFTMs != 975 {
		t.Fatalf("expected AvgTTFTMs=(750+1200)/2=975, got %v", sum3.AvgTTFTMs)
	}
}

func TestParseOtelTimingFileNoTrailingNewline(t *testing.T) {
	dir := t.TempDir()

	// 1. 完整 JSON 对象无尾随换行符：仅上报一次并推进偏移，二次扫描零重复。
	completePath := filepath.Join(dir, "no-nl.jsonl")
	line := `{"name":"gen_ai.chat","startTime":[1743500000,0],"endTime":[1743500004,0],"attributes":{"gen_ai.response.model":"claude-sonnet-4-6","gen_ai.usage.output_tokens":200,"gen_ai.response.time_to_first_chunk":0.5}}`
	if err := os.WriteFile(completePath, []byte(line), 0o644); err != nil {
		t.Fatal(err)
	}
	p1, off1, err := ParseOtelTimingFile(completePath, "claude", 0)
	if err != nil || len(p1) != 1 {
		t.Fatalf("expected 1 patch for complete JSON without trailing newline, got len=%d err=%v", len(p1), err)
	}
	if off1 != int64(len(line)) {
		t.Fatalf("expected offset advanced to %d, got %d", len(line), off1)
	}
	p2, off2, err := ParseOtelTimingFile(completePath, "claude", off1)
	if err != nil || len(p2) != 0 || off2 != off1 {
		t.Fatalf("expected 0 patches on reread, got len=%d off=%d err=%v", len(p2), off2, err)
	}

	// 2. 写入中的半截 JSON（无换行且非合法 JSON）：不推进偏移也不误报，写完整后精确上报一次。
	partialPath := filepath.Join(dir, "partial.jsonl")
	half1 := line[:len(line)/2]
	if err := os.WriteFile(partialPath, []byte(half1), 0o644); err != nil {
		t.Fatal(err)
	}
	pp1, poff1, err := ParseOtelTimingFile(partialPath, "claude", 0)
	if err != nil || len(pp1) != 0 || poff1 != 0 {
		t.Fatalf("expected partial JSON skipped without advancing offset, got len=%d off=%d err=%v", len(pp1), poff1, err)
	}
	if err := os.WriteFile(partialPath, []byte(line+"\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	pp2, poff2, err := ParseOtelTimingFile(partialPath, "claude", poff1)
	if err != nil || len(pp2) != 1 || poff2 != int64(len(line)+1) {
		t.Fatalf("expected 1 patch after write completed, got len=%d off=%d err=%v", len(pp2), poff2, err)
	}
}
