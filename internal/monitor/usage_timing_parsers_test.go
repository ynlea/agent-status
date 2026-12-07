package monitor

import (
	"database/sql"
	"encoding/binary"
	"os"
	"path/filepath"
	"testing"

	_ "modernc.org/sqlite"
)

// 测试辅助：编码 Protobuf varint / length-delimited 字段。
func pbEncodeVarint(v uint64) []byte {
	var buf [binary.MaxVarintLen64]byte
	n := binary.PutUvarint(buf[:], v)
	return append([]byte(nil), buf[:n]...)
}

func pbTag(field int, wire byte) []byte {
	return pbEncodeVarint(uint64(field)<<3 | uint64(wire))
}

func pbFieldVarint(field int, v uint64) []byte {
	return append(pbTag(field, 0), pbEncodeVarint(v)...)
}

func pbFieldBytes(field int, payload []byte) []byte {
	out := append(pbTag(field, 2), pbEncodeVarint(uint64(len(payload)))...)
	return append(out, payload...)
}

func pbDurationBlob(secs, nanos uint64) []byte {
	var b []byte
	if secs > 0 {
		b = append(b, pbFieldVarint(1, secs)...)
	}
	if nanos > 0 {
		b = append(b, pbFieldVarint(2, nanos)...)
	}
	return b
}

func TestAntigravityConvDBTimingEnrichment(t *testing.T) {
	root := t.TempDir()
	convID := "conv-timing-1"
	logsDir := filepath.Join(root, "brain", convID, ".system_generated", "logs")
	convDir := filepath.Join(root, "conversations")
	if err := os.MkdirAll(logsDir, 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.MkdirAll(convDir, 0o755); err != nil {
		t.Fatal(err)
	}

	// 构造 conversations/<convID>.db：step 3 来自 gen_metadata，step 5 来自 steps.metadata 兜底。
	dbPath := filepath.Join(convDir, convID+".db")
	db, err := sql.Open("sqlite", dbPath)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := db.Exec(`CREATE TABLE gen_metadata (idx INTEGER PRIMARY KEY, data BLOB)`); err != nil {
		t.Fatal(err)
	}
	if _, err := db.Exec(`CREATE TABLE steps (idx INTEGER PRIMARY KEY, metadata BLOB)`); err != nil {
		t.Fatal(err)
	}

	// gen_metadata: field 1 = chat_model (field 11 = ttft 1350ms, field 12 = streaming 4200ms); field 2 = packed [3, 4]
	chatBlob := append(pbFieldBytes(11, pbDurationBlob(1, 350_000_000)), pbFieldBytes(12, pbDurationBlob(4, 200_000_000))...)
	packedSteps := append(pbEncodeVarint(3), pbEncodeVarint(4)...)
	genBlob := append(pbFieldBytes(1, chatBlob), pbFieldBytes(2, packedSteps)...)
	if _, err := db.Exec(`INSERT INTO gen_metadata(idx, data) VALUES(0, ?)`, genBlob); err != nil {
		t.Fatal(err)
	}

	// steps(idx=5): created=1000s, viewable=1000.8s (ttft=800ms), finished=1003.3s (streaming=2500ms, dur=3300ms)
	stepMeta := append(pbFieldBytes(1, pbDurationBlob(1000, 0)), pbFieldBytes(6, pbDurationBlob(1000, 800_000_000))...)
	stepMeta = append(stepMeta, pbFieldBytes(7, pbDurationBlob(1003, 300_000_000))...)
	if _, err := db.Exec(`INSERT INTO steps(idx, metadata) VALUES(5, ?)`, stepMeta); err != nil {
		t.Fatal(err)
	}
	_ = db.Close()

	transcriptPath := filepath.Join(logsDir, "transcript.jsonl")
	body := `{"step_index":3,"model":"gemini-3-pro-preview","created_at":"2026-12-07T10:00:00Z","input_tokens":500,"output_tokens":200,"cache_read_tokens":1000}` + "\n" +
		`{"step_index":5,"model":"gemini-3-pro-preview","created_at":"2026-12-07T10:00:10Z","input_tokens":300,"output_tokens":120}` + "\n"
	if err := os.WriteFile(transcriptPath, []byte(body), 0o600); err != nil {
		t.Fatal(err)
	}

	evs, _, err := ParseAntigravityUsageFileWithMeta(transcriptPath, 0, antigravitySessionMeta{Cwd: "/work/demo"})
	if err != nil || len(evs) != 2 {
		t.Fatalf("evs=%+v err=%v", evs, err)
	}
	if evs[0].TTFTMs != 1350 || evs[0].StreamingMs != 4200 || evs[0].DurationMs != 5550 {
		t.Fatalf("gen_metadata timing mismatch: %+v", evs[0])
	}
	if evs[1].TTFTMs != 800 || evs[1].StreamingMs != 2500 || evs[1].DurationMs != 3300 {
		t.Fatalf("steps fallback timing mismatch: %+v", evs[1])
	}
}

func TestDSHStreamTimingExtraction(t *testing.T) {
	p := filepath.Join(t.TempDir(), "session-1.jsonl")
	body := `{"type":"session","id":"dsh-stream-1","cwd":"/work/dsh"}` + "\n" +
		`{"type":"step/start","time":1764928800000,"data":{"turn":1,"step":1}}` + "\n" +
		`{"type":"assistant/message","seq":2,"time":1764928805500,"data":{"turn":1,"step":1,"message":{"id":"m1","source":{"model":"deepseek-v4-pro"}},"stream":[{"type":"reasoning-chunks","index":0,"time0":1764928801200,"dt":[50,60],"texts":["t1","t2"]},{"type":"text-chunks","index":1,"time0":1764928802500,"dt":[100],"texts":["ok"]}],"usage":{"inputTokens":200,"outputTokens":280,"reasoningTokens":100}}}` + "\n"
	if err := os.WriteFile(p, []byte(body), 0o600); err != nil {
		t.Fatal(err)
	}
	evs, err := ParseDSHUsageFile(p)
	if err != nil || len(evs) != 1 {
		t.Fatalf("evs=%+v err=%v", evs, err)
	}
	if evs[0].TTFTMs != 1200 || evs[0].StreamingMs != 4300 || evs[0].DurationMs != 5500 {
		t.Fatalf("dsh stream timing mismatch: %+v", evs[0])
	}
}

func TestKiroTTFTAndCLIDuration(t *testing.T) {
	// 1) Kiro SQLite time_to_first_chunk
	dbPath := filepath.Join(t.TempDir(), "data.sqlite3")
	db, err := sql.Open("sqlite", dbPath)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := db.Exec(`CREATE TABLE conversations_v2 (key TEXT, conversation_id TEXT, value TEXT)`); err != nil {
		t.Fatal(err)
	}
	val := `{"history":[{"request_metadata":{"model_id":"claude-sonnet-4-5","input_token_count":1000,"output_token_count":300,"request_start_timestamp_ms":1764928800000,"stream_end_timestamp_ms":1764928806400,"time_to_first_chunk":{"secs":1,"nanos":400000000}}}]}`
	if _, err := db.Exec(`INSERT INTO conversations_v2 VALUES('/work/kiro', 'kiro-s1', ?)`, val); err != nil {
		t.Fatal(err)
	}
	_ = db.Close()

	evs, err := ParseKiroSQLite(dbPath)
	if err != nil || len(evs) != 1 {
		t.Fatalf("kiro sqlite evs=%+v err=%v", evs, err)
	}
	if evs[0].TTFTMs != 1400 || evs[0].StreamingMs != 5000 || evs[0].DurationMs != 6400 {
		t.Fatalf("kiro sqlite timing mismatch: %+v", evs[0])
	}

	// 2) Kiro CLI session JSON prompt_timestamp → end_timestamp
	cliPath := filepath.Join(t.TempDir(), "kiro-cli-1.json")
	cliBody := `{"session_id":"kc1","cwd":"/work/kc","session_state":{"rts_model_state":{"model_info":{"model_id":"claude-sonnet-4-5"}},"conversation_metadata":{"user_turn_metadatas":[{"input_token_count":500,"output_token_count":100,"prompt_timestamp":"2026-12-07T10:00:00Z","end_timestamp":"2026-12-07T10:00:03.200Z"}]}}}`
	if err := os.WriteFile(cliPath, []byte(cliBody), 0o600); err != nil {
		t.Fatal(err)
	}
	cevs, err := ParseKiroCLISessionJSON(cliPath)
	if err != nil || len(cevs) != 1 {
		t.Fatalf("kiro cli evs=%+v err=%v", cevs, err)
	}
	if cevs[0].DurationMs != 3200 || cevs[0].TTFTMs != 0 {
		t.Fatalf("kiro cli duration mismatch: %+v", cevs[0])
	}
}

func TestOMPTimingExtraction(t *testing.T) {
	p := filepath.Join(t.TempDir(), "2026-12-07_sess-omp-1.jsonl")
	body := `{"type":"session","id":"omp-s1","cwd":"/work/omp"}` + "\n" +
		`{"type":"message","id":"m1","timestamp":"2026-12-07T10:00:05Z","message":{"role":"assistant","model":"claude-sonnet-4-5","duration":4800,"ttft":900,"usage":{"input":1000,"output":300,"reasoning":100,"cacheRead":2000}}}` + "\n"
	if err := os.WriteFile(p, []byte(body), 0o600); err != nil {
		t.Fatal(err)
	}
	evs, _, _, _, err := ParsePiFamilyUsageFile(p, "omp", 0, "", "")
	if err != nil || len(evs) != 1 {
		t.Fatalf("omp evs=%+v err=%v", evs, err)
	}
	if evs[0].DurationMs != 4800 || evs[0].TTFTMs != 900 || evs[0].StreamingMs != 3900 {
		t.Fatalf("omp timing mismatch: %+v", evs[0])
	}
}

func TestCodexTaskCompleteTimingAttribution(t *testing.T) {
	p := filepath.Join(t.TempDir(), "rollout-timing.jsonl")
	body := `{"timestamp":"2026-12-07T10:00:00Z","type":"turn_context","payload":{"model":"gpt-5-2"}}` + "\n" +
		`{"timestamp":"2026-12-07T10:00:05Z","type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":1000,"cached_input_tokens":200,"output_tokens":200,"reasoning_output_tokens":50}}}}` + "\n" +
		`{"timestamp":"2026-12-07T10:00:05Z","type":"event_msg","payload":{"type":"task_complete","turn_id":"t1","time_to_first_token_ms":850,"duration_ms":4850}}` + "\n" +
		`{"timestamp":"2026-12-07T10:01:00Z","type":"turn_context","payload":{"model":"gpt-5-2"}}` + "\n" +
		`{"timestamp":"2026-12-07T10:01:02Z","type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":2000,"cached_input_tokens":1000,"output_tokens":300,"reasoning_output_tokens":50}}}}` + "\n" +
		`{"timestamp":"2026-12-07T10:01:15Z","type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":3200,"cached_input_tokens":2000,"output_tokens":450,"reasoning_output_tokens":50}}}}` + "\n" +
		`{"timestamp":"2026-12-07T10:01:15Z","type":"event_msg","payload":{"type":"task_complete","turn_id":"t2","time_to_first_token_ms":700,"duration_ms":15000}}` + "\n"
	if err := os.WriteFile(p, []byte(body), 0o600); err != nil {
		t.Fatal(err)
	}
	evs, _, _, _, err := ParseCodexUsageFile(p, 0, "", codexTotalBaseline{}, 0)
	if err != nil || len(evs) != 3 {
		t.Fatalf("codex evs=%+v err=%v", evs, err)
	}
	// 单次调用轮次：TTFT 与 Duration 均精确归属。
	if evs[0].TTFTMs != 850 || evs[0].DurationMs != 4850 || evs[0].StreamingMs != 4000 {
		t.Fatalf("single-call turn timing mismatch: %+v", evs[0])
	}
	// 多步轮次：仅首调用归属 TTFT，不将含工具执行的轮次总耗时误填给单次调用。
	if evs[1].TTFTMs != 700 || evs[1].DurationMs != 0 {
		t.Fatalf("multi-call turn first call timing mismatch: %+v", evs[1])
	}
	if evs[2].TTFTMs != 0 || evs[2].DurationMs != 0 {
		t.Fatalf("multi-call turn second call should remain zero: %+v", evs[2])
	}
}

func TestUsageSyncerHealTimingBackfill(t *testing.T) {
	u := &UsageSyncer{
		state: usageState{
			Files: map[string]fileCursor{
				"/a/transcript.jsonl": {Offset: 100, Size: 100, Kind: "antigravity"},
				"/b/session.jsonl":    {Offset: 200, Size: 200, Kind: "dsh"},
				"/c/omp.jsonl":        {Offset: 300, Size: 300, Kind: "omp"},
				"/d/claude.jsonl":     {Offset: 400, Size: 400, Kind: "claude"},
			},
		},
	}
	if !u.healTimingBackfill() {
		t.Fatalf("expected first healTimingBackfill to return true")
	}
	if u.state.TimingBackfillVersion != currentTimingBackfillVersion {
		t.Fatalf("version=%d", u.state.TimingBackfillVersion)
	}
	if u.state.Files["/a/transcript.jsonl"].Offset != 0 || u.state.Files["/b/session.jsonl"].Offset != 0 || u.state.Files["/c/omp.jsonl"].Offset != 0 {
		t.Fatalf("expected upgraded kinds reset: %+v", u.state.Files)
	}
	if u.state.Files["/d/claude.jsonl"].Offset != 400 {
		t.Fatalf("claude cursor should not be reset: %+v", u.state.Files["/d/claude.jsonl"])
	}
	if u.healTimingBackfill() {
		t.Fatalf("second healTimingBackfill should be a no-op")
	}
}

func TestKiroDBNumericTimeToFirstChunk(t *testing.T) {
	dbPath := filepath.Join(t.TempDir(), "data.sqlite3")
	db, err := sql.Open("sqlite", dbPath)
	if err != nil {
		t.Fatal(err)
	}
	_, err = db.Exec(`CREATE TABLE conversations_v2 (key TEXT, conversation_id TEXT, value TEXT)`)
	if err != nil {
		t.Fatal(err)
	}
	val := `{"history":[{"request_metadata":{"model_id":"claude-sonnet-4-6","input_token_count":1000,"output_token_count":200,"request_start_timestamp_ms":1765100000000,"stream_end_timestamp_ms":1765100003420,"time_to_first_chunk":420}}]}`
	if _, err := db.Exec(`INSERT INTO conversations_v2 VALUES('/work/kiro', 'kiro-s-num', ?)`, val); err != nil {
		t.Fatal(err)
	}
	_ = db.Close()

	evs, err := ParseKiroSQLite(dbPath)
	if err != nil || len(evs) != 1 {
		t.Fatalf("ParseKiroSQLite evs=%+v err=%v", evs, err)
	}
	if evs[0].TTFTMs != 420 || evs[0].DurationMs != 3420 || evs[0].StreamingMs != 3000 {
		t.Fatalf("kiro numeric time_to_first_chunk mismatch: %+v", evs[0])
	}
}
