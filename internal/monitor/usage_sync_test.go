package monitor

import (
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/ynlea/agent-status/internal/store"
	"github.com/ynlea/agent-status/pkg/apitypes"
)

func TestUsageSyncerSkipsOpenWhenUnchanged(t *testing.T) {
	root := t.TempDir()
	projects := filepath.Join(root, "projects", "p1")
	if err := os.MkdirAll(projects, 0o755); err != nil {
		t.Fatal(err)
	}
	session := filepath.Join(projects, "sess.jsonl")
	line := `{"type":"assistant","timestamp":"2026-07-19T10:00:01Z","sessionId":"s1","message":{"id":"msg_1","role":"assistant","model":"claude-sonnet-4-5","usage":{"input_tokens":10,"output_tokens":5,"cache_read_input_tokens":1}}}` + "\n"
	if err := os.WriteFile(session, []byte(line), 0o644); err != nil {
		t.Fatal(err)
	}

	var reports atomic.Int32
	ts := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		reports.Add(1)
		w.WriteHeader(http.StatusOK)
	}))
	defer ts.Close()

	cfg := &Config{
		ServerURL:         ts.URL,
		Key:               "k",
		MachineID:         "m",
		MachineName:       "m",
		ClaudeProjectsDir: filepath.Join(root, "projects"),
		CodexSessionsDir:  filepath.Join(root, "codex-empty"),
		UsageStateFile:    filepath.Join(root, "cursors.json"),
		UsageIntervalSec:  60,
		UsageDiscoverSec:  600,
	}
	us := NewUsageSyncer(cfg, NewReporter(cfg), nil)
	if err := us.SyncOnce(); err != nil {
		t.Fatal(err)
	}
	if reports.Load() == 0 {
		t.Fatal("expected first sync to report usage")
	}
	first := reports.Load()

	if err := us.SyncOnce(); err != nil {
		t.Fatal(err)
	}
	if reports.Load() != first {
		t.Fatalf("unchanged tick should not report again: first=%d now=%d", first, reports.Load())
	}

	f, err := os.OpenFile(session, os.O_APPEND|os.O_WRONLY, 0)
	if err != nil {
		t.Fatal(err)
	}
	line2 := `{"type":"assistant","timestamp":"2026-07-19T10:00:02Z","sessionId":"s1","message":{"id":"msg_2","role":"assistant","model":"claude-sonnet-4-5","usage":{"input_tokens":3,"output_tokens":2,"cache_read_input_tokens":0}}}` + "\n"
	if _, err := f.WriteString(line2); err != nil {
		t.Fatal(err)
	}
	_ = f.Close()

	if err := us.SyncOnce(); err != nil {
		t.Fatal(err)
	}
	if reports.Load() <= first {
		t.Fatal("appended usage should report without rediscover")
	}
}

func TestUsageSyncerDiscoverCadence(t *testing.T) {
	root := t.TempDir()
	projects := filepath.Join(root, "projects", "p1")
	if err := os.MkdirAll(projects, 0o755); err != nil {
		t.Fatal(err)
	}
	cfg := &Config{
		ServerURL:         "http://127.0.0.1:9",
		Key:               "k",
		MachineID:         "m",
		MachineName:       "m",
		ClaudeProjectsDir: filepath.Join(root, "projects"),
		CodexSessionsDir:  filepath.Join(root, "codex-empty"),
		UsageStateFile:    filepath.Join(root, "cursors.json"),
		UsageIntervalSec:  60,
		UsageDiscoverSec:  3600,
	}
	us := NewUsageSyncer(cfg, NewReporter(cfg), nil)
	if err := us.SyncOnce(); err != nil {
		t.Fatal(err)
	}

	us.mu.Lock()
	us.state.LastDiscoverUnix = time.Now().Unix()
	us.state.BackfillDone = true
	us.mu.Unlock()

	newFile := filepath.Join(projects, "late.jsonl")
	if err := os.WriteFile(newFile, []byte("{}\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	if err := us.SyncOnce(); err != nil {
		t.Fatal(err)
	}
	us.mu.Lock()
	_, seen := us.state.Files[newFile]
	us.mu.Unlock()
	if seen {
		t.Fatal("new file should wait for discover cadence")
	}

	us.mu.Lock()
	us.state.LastDiscoverUnix = time.Now().Add(-2 * time.Hour).Unix()
	us.mu.Unlock()
	if err := us.SyncOnce(); err != nil {
		t.Fatal(err)
	}
	us.mu.Lock()
	_, seen = us.state.Files[newFile]
	us.mu.Unlock()
	if !seen {
		t.Fatal("discover cadence elapsed; new file should be registered")
	}

	raw, err := os.ReadFile(cfg.UsageStateFile)
	if err != nil {
		t.Fatal(err)
	}
	var st usageState
	if err := json.Unmarshal(raw, &st); err != nil {
		t.Fatal(err)
	}
}

func TestUsageSyncerRebindsOnServerURLChange(t *testing.T) {
	root := t.TempDir()
	projects := filepath.Join(root, "projects", "p1")
	if err := os.MkdirAll(projects, 0o755); err != nil {
		t.Fatal(err)
	}
	session := filepath.Join(projects, "sess.jsonl")
	line := `{"type":"assistant","timestamp":"2026-07-19T10:00:01Z","sessionId":"s1","message":{"id":"msg_rebind","role":"assistant","model":"claude-sonnet-4-5","usage":{"input_tokens":10,"output_tokens":5,"cache_read_input_tokens":1}}}` + "\n"
	if err := os.WriteFile(session, []byte(line), 0o644); err != nil {
		t.Fatal(err)
	}

	var reports atomic.Int32
	ts := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		reports.Add(1)
		w.WriteHeader(http.StatusOK)
	}))
	defer ts.Close()

	cfg := &Config{
		ServerURL:         ts.URL,
		Key:               "k",
		MachineID:         "m",
		MachineName:       "m",
		ClaudeProjectsDir: filepath.Join(root, "projects"),
		CodexSessionsDir:  filepath.Join(root, "codex-empty"),
		UsageStateFile:    filepath.Join(root, "cursors.json"),
		UsageIntervalSec:  60,
		UsageDiscoverSec:  600,
	}
	us := NewUsageSyncer(cfg, NewReporter(cfg), nil)
	if err := us.SyncOnce(); err != nil {
		t.Fatal(err)
	}
	if reports.Load() == 0 {
		t.Fatal("expected initial report")
	}
	first := reports.Load()

	// Simulate switching to a new empty server (same test server is fine; we care about re-upload).
	cfg.ServerURL = ts.URL + "/v2"
	us2 := NewUsageSyncer(cfg, NewReporter(cfg), nil)
	if err := us2.SyncOnce(); err != nil {
		t.Fatal(err)
	}
	if reports.Load() <= first {
		t.Fatalf("server_url change should force full re-upload: first=%d now=%d", first, reports.Load())
	}
	us2.mu.Lock()
	done := us2.state.BackfillDone
	bound := us2.state.ServerURL
	us2.mu.Unlock()
	if !done {
		t.Fatal("successful rebind sync should mark backfill done")
	}
	if bound != normalizeServerURL(cfg.ServerURL) {
		t.Fatalf("server_url not bound: got %q want %q", bound, normalizeServerURL(cfg.ServerURL))
	}
}

func TestUsageSyncerReportFailureKeepsBackfillOpen(t *testing.T) {
	root := t.TempDir()
	projects := filepath.Join(root, "projects", "p1")
	if err := os.MkdirAll(projects, 0o755); err != nil {
		t.Fatal(err)
	}
	session := filepath.Join(projects, "sess.jsonl")
	line := `{"type":"assistant","timestamp":"2026-07-19T10:00:01Z","sessionId":"s1","message":{"id":"msg_fail","role":"assistant","model":"claude-sonnet-4-5","usage":{"input_tokens":10,"output_tokens":5,"cache_read_input_tokens":1}}}` + "\n"
	if err := os.WriteFile(session, []byte(line), 0o644); err != nil {
		t.Fatal(err)
	}

	ts := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		http.Error(w, "nope", http.StatusInternalServerError)
	}))
	defer ts.Close()

	cfg := &Config{
		ServerURL:         ts.URL,
		Key:               "k",
		MachineID:         "m",
		MachineName:       "m",
		ClaudeProjectsDir: filepath.Join(root, "projects"),
		CodexSessionsDir:  filepath.Join(root, "codex-empty"),
		UsageStateFile:    filepath.Join(root, "cursors.json"),
		UsageIntervalSec:  60,
		UsageDiscoverSec:  600,
	}
	us := NewUsageSyncer(cfg, NewReporter(cfg), nil)
	if err := us.SyncOnce(); err == nil {
		t.Fatal("expected report failure")
	}
	us.mu.Lock()
	done := us.state.BackfillDone
	offset := us.state.Files[session].Offset
	us.mu.Unlock()
	if done {
		t.Fatal("failed report must not mark backfill_done")
	}
	if offset != 0 {
		t.Fatalf("failed report must not advance file cursor, offset=%d", offset)
	}
}

// TestUsageSyncerStartupDiscoversNewAgentDir ensures a fresh agent source
// (e.g. pi sessions) is discovered on the first tick after startup even when
// the persisted cursor state is fully caught up and the periodic discover
// interval has not elapsed yet.
func TestUsageSyncerStartupDiscoversNewAgentDir(t *testing.T) {
	root := t.TempDir()
	claudeDir := filepath.Join(root, "claude", "p1")
	piDir := filepath.Join(root, "pi")
	for _, d := range []string{claudeDir, piDir} {
		if err := os.MkdirAll(d, 0o755); err != nil {
			t.Fatal(err)
		}
	}
	known := filepath.Join(claudeDir, "known.jsonl")
	knownLine := `{"type":"assistant","timestamp":"2026-07-19T10:00:01Z","sessionId":"s1","message":{"id":"msg_1","role":"assistant","model":"claude-sonnet-4-5","usage":{"input_tokens":10,"output_tokens":5}}}` + "\n"
	if err := os.WriteFile(known, []byte(knownLine), 0o644); err != nil {
		t.Fatal(err)
	}
	// Pi session file unknown to the persisted cursor state.
	piFile := filepath.Join(piDir, "2026-07-31T10-00-00-000Z_019f0000-0000-0000-0000-000000000000.jsonl")
	piContent := `{"type":"session","id":"019f0000-0000-0000-0000-000000000000","cwd":"/tmp","timestamp":"2026-07-31T10:00:00.000Z"}` + "\n" +
		`{"type":"message","id":"a1b2c3d4","timestamp":"2026-07-31T10:00:01.000Z","message":{"role":"assistant","model":"deepseek-v4-flash","usage":{"input":100,"output":20}}}` + "\n"
	if err := os.WriteFile(piFile, []byte(piContent), 0o644); err != nil {
		t.Fatal(err)
	}

	var piEvents atomic.Int32
	ts := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == "/api/v1/usage/report" {
			var req apitypes.UsageReportRequest
			if json.NewDecoder(r.Body).Decode(&req) == nil {
				for _, ev := range req.Events {
					if ev.Agent == "pi" {
						piEvents.Add(1)
					}
				}
			}
		}
		w.WriteHeader(http.StatusOK)
	}))
	defer ts.Close()

	// Persisted cursor: fully caught up, discover ran 1 minute ago (well
	// inside the 600s interval), no pi files tracked.
	state := usageState{
		ServerURL:        ts.URL,
		BackfillDone:     true,
		LastDiscoverUnix: time.Now().Add(-time.Minute).Unix(),
		Files: map[string]fileCursor{
			known: {Offset: int64(len(knownLine)), Size: int64(len(knownLine)), Kind: "claude"},
		},
	}
	statePath := filepath.Join(root, "cursors.json")
	raw, err := json.Marshal(state)
	if err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(statePath, raw, 0o600); err != nil {
		t.Fatal(err)
	}

	cfg := &Config{
		ServerURL:         ts.URL,
		Key:               "k",
		MachineID:         "m",
		MachineName:       "m",
		ClaudeProjectsDir: filepath.Join(root, "claude"),
		CodexSessionsDir:  filepath.Join(root, "codex-empty"),
		PiSessionsDir:     piDir,
		UsageStateFile:    statePath,
		UsageIntervalSec:  60,
		UsageDiscoverSec:  600,
	}
	us := NewUsageSyncer(cfg, NewReporter(cfg), nil)
	if err := us.SyncOnce(); err != nil {
		t.Fatal(err)
	}
	if piEvents.Load() == 0 {
		t.Fatal("expected startup tick to discover the new pi dir and report usage")
	}
}

func TestUsageSyncerNotifyActivityTriggersDebouncedLiveUpload(t *testing.T) {
	root := t.TempDir()
	claudeDir := filepath.Join(root, "claude", "proj-live")
	if err := os.MkdirAll(claudeDir, 0o755); err != nil {
		t.Fatal(err)
	}

	var uploaded atomic.Int64
	doneCh := make(chan struct{}, 1)
	ts := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == "/api/v1/usage/report" {
			var req apitypes.UsageReportRequest
			if json.NewDecoder(r.Body).Decode(&req) == nil && len(req.Events) > 0 {
				uploaded.Add(int64(len(req.Events)))
				select {
				case doneCh <- struct{}{}:
				default:
				}
			}
		}
		w.WriteHeader(http.StatusOK)
	}))
	defer ts.Close()

	cfg := &Config{
		ServerURL:         ts.URL,
		Key:               "k",
		MachineID:         "m-live",
		MachineName:       "m-live",
		ClaudeProjectsDir: filepath.Join(root, "claude"),
		CodexSessionsDir:  filepath.Join(root, "codex-empty"),
		PiSessionsDir:     filepath.Join(root, "pi-empty"),
		UsageStateFile:    filepath.Join(root, "cursors.json"),
		UsageIntervalSec:  60,
		UsageDiscoverSec:  600,
	}
	us := NewUsageSyncer(cfg, NewReporter(cfg), nil)
	us.LiveDebounce = 40 * time.Millisecond
	us.LiveDiscoverCooldown = 10 * time.Millisecond
	us.FastCheckInterval = 10 * time.Second

	stop := make(chan struct{})
	loopDone := make(chan struct{})
	go func() {
		defer close(loopDone)
		us.RunLoop(stop)
	}()
	defer func() {
		close(stop)
		<-loopDone
	}()

	// 等待首次启动同步完成（此时目录为空）。
	time.Sleep(60 * time.Millisecond)

	// 写入全新会话日志，并模拟状态引擎触发 NotifyActivity。
	newLog := filepath.Join(claudeDir, "sess-new.jsonl")
	line := `{"type":"assistant","sessionId":"sess-new","timestamp":"2026-12-05T12:00:00Z","message":{"id":"msg_live_1","model":"claude-sonnet-4-6","usage":{"input_tokens":120,"output_tokens":40}}}` + "\n"
	if err := os.WriteFile(newLog, []byte(line), 0o600); err != nil {
		t.Fatal(err)
	}
	us.NotifyActivity()

	select {
	case <-doneCh:
	case <-time.After(2 * time.Second):
		t.Fatalf("expected debounced live usage upload within 2s, uploaded=%d", uploaded.Load())
	}
	if uploaded.Load() != 1 {
		t.Fatalf("uploaded=%d want 1", uploaded.Load())
	}
}

func TestUsageSyncerConcurrentConfigUpdateAndOtelNoDeadlock(t *testing.T) {
	root := t.TempDir()
	otelDir := filepath.Join(root, "otel")
	if err := os.MkdirAll(otelDir, 0o755); err != nil {
		t.Fatal(err)
	}
	otelFile := filepath.Join(otelDir, "qwen.jsonl")
	if err := os.WriteFile(otelFile, []byte("{}\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	ts := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.WriteHeader(http.StatusOK)
	}))
	defer ts.Close()

	cfg := &Config{
		ServerURL:         ts.URL,
		Key:               "k",
		MachineID:         "m-race",
		MachineName:       "m-race",
		ClaudeProjectsDir: filepath.Join(root, "claude-empty"),
		CodexSessionsDir:  filepath.Join(root, "codex-empty"),
		UsageStateFile:    filepath.Join(root, "cursors.json"),
		OtelFiles:         map[string]string{"qwen": otelFile},
		UsageDirs:         map[string]string{"claude-otel": otelFile},
	}
	us := NewUsageSyncer(cfg, NewReporter(cfg), nil)

	done := make(chan struct{})
	go func() {
		defer close(done)
		var wg sync.WaitGroup
		wg.Add(3)
		go func() {
			defer wg.Done()
			for i := 0; i < 60; i++ {
				_ = DiscoverLocalOtelFiles(cfg)
				_ = cfg.UsageAgentDisabled("qwen")
			}
		}()
		go func() {
			defer wg.Done()
			for i := 0; i < 40; i++ {
				us.ForceDiscover()
				_ = us.SyncOnce()
			}
		}()
		go func() {
			defer wg.Done()
			for i := 0; i < 60; i++ {
				disabled := []string{"pi"}
				if i%2 == 0 {
					disabled = []string{"qwen"}
				}
				cfg.ApplyUsageUpdate(&disabled, nil, map[string]string{"claude-otel": otelFile}, false)
			}
		}()
		wg.Wait()
	}()

	select {
	case <-done:
	case <-time.After(10 * time.Second):
		t.Fatalf("deadlock detected during concurrent OTel discovery / SyncOnce and ApplyUsageUpdate")
	}
}

func TestUsageSyncerIdleNoDiskRewriteAndOldFilesSkipContext(t *testing.T) {
	root := t.TempDir()
	projDir := filepath.Join(root, "projects", "demo")
	if err := os.MkdirAll(projDir, 0o755); err != nil {
		t.Fatal(err)
	}
	now := time.Now().UTC()
	nowStr := now.Format(time.RFC3339)

	// 1. 近期有效会话：应上报用量与上下文快照
	recentFile := filepath.Join(projDir, "recent.jsonl")
	recentContent := `{"type":"user","sessionId":"s-recent","timestamp":"` + nowStr + `","message":{"role":"user","content":"hello"}}` + "\n" +
		`{"type":"assistant","sessionId":"s-recent","timestamp":"` + nowStr + `","message":{"id":"m-recent","role":"assistant","model":"claude-sonnet-4-6","content":[{"type":"text","text":"ok"}],"usage":{"input_tokens":500,"cache_read_input_tokens":1500,"output_tokens":30}}}` + "\n"
	if err := os.WriteFile(recentFile, []byte(recentContent), 0o644); err != nil {
		t.Fatal(err)
	}

	// 2. 近期空快照文件（提取返回空切片）：ContextModNs 应正确回写，空闲周期不得反复重扫与写盘
	emptyCtxFile := filepath.Join(projDir, "empty-ctx.jsonl")
	if err := os.WriteFile(emptyCtxFile, []byte(`{"type":"system","timestamp":"`+nowStr+`"}`+"\n"), 0o644); err != nil {
		t.Fatal(err)
	}

	// 3. 30 天前的历史归档文件：冷启动应回填用量事件，但不得绕过 7 天窗口生成上下文快照，且空闲期零写盘
	oldFile := filepath.Join(projDir, "archive-old.jsonl")
	oldAt := now.Add(-30 * 24 * time.Hour)
	oldContent := `{"type":"user","sessionId":"s-old","timestamp":"` + oldAt.Format(time.RFC3339) + `","message":{"role":"user","content":"historical"}}` + "\n" +
		`{"type":"assistant","sessionId":"s-old","timestamp":"` + oldAt.Format(time.RFC3339) + `","message":{"id":"m-old","role":"assistant","model":"claude-sonnet-4-6","content":[{"type":"text","text":"done"}],"usage":{"input_tokens":300,"cache_read_input_tokens":700,"output_tokens":20}}}` + "\n"
	if err := os.WriteFile(oldFile, []byte(oldContent), 0o644); err != nil {
		t.Fatal(err)
	}
	if err := os.Chtimes(oldFile, oldAt, oldAt); err != nil {
		t.Fatal(err)
	}

	// 4. 不支持上下文提取的 OTel 文件：空闲期不得被误标 dirty
	otelFile := filepath.Join(root, "custom-otel.jsonl")
	if err := os.WriteFile(otelFile, []byte("{}\n"), 0o644); err != nil {
		t.Fatal(err)
	}

	var mu sync.Mutex
	var events []apitypes.UsageEvent
	var ctxSnaps []apitypes.SessionContextBreakdown
	var httpCalls atomic.Int32
	ts := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		httpCalls.Add(1)
		var req apitypes.UsageReportRequest
		if err := json.NewDecoder(r.Body).Decode(&req); err == nil {
			mu.Lock()
			events = append(events, req.Events...)
			ctxSnaps = append(ctxSnaps, req.ContextSnapshots...)
			mu.Unlock()
		}
		_, _ = w.Write([]byte(`{"ok":true}`))
	}))
	defer ts.Close()

	stateFile := filepath.Join(root, "cursors.json")
	cfg := &Config{
		ServerURL:         ts.URL,
		Key:               "k",
		MachineID:         "m-idle",
		MachineName:       "m-idle",
		ClaudeProjectsDir: filepath.Join(root, "projects"),
		CodexSessionsDir:  filepath.Join(root, "codex-empty"),
		UsageStateFile:    stateFile,
		UsageIntervalSec:  60,
		UsageDiscoverSec:  3600,
		OtelFiles:         map[string]string{"kimi": otelFile},
	}
	us := NewUsageSyncer(cfg, NewReporter(cfg), nil)

	// Tick 1：冷启动全量回填
	if err := us.SyncOnce(); err != nil {
		t.Fatalf("Tick 1 failed: %v", err)
	}
	mu.Lock()
	gotEvents := len(events)
	gotSnaps := append([]apitypes.SessionContextBreakdown(nil), ctxSnaps...)
	mu.Unlock()
	if gotEvents != 2 {
		t.Fatalf("expected 2 usage events (recent + old backfill), got %d", gotEvents)
	}
	if len(gotSnaps) != 1 || gotSnaps[0].SessionID != "s-recent" {
		t.Fatalf("expected ONLY recent file context snapshot (old >7d must be skipped), got %+v", gotSnaps)
	}

	// 验证自定义 OTel 代理保留 otel-kimi 类型而非误归类为 claude
	us.mu.Lock()
	otelCur := us.state.Files[otelFile]
	emptyCur := us.state.Files[emptyCtxFile]
	us.mu.Unlock()
	if otelCur.Kind != "otel-kimi" {
		t.Fatalf("expected custom otel_files kind=otel-kimi, got %q", otelCur.Kind)
	}
	if emptyCur.ContextModNs == 0 {
		t.Fatalf("expected empty-snapshot file to persist ContextModNs, got %+v", emptyCur)
	}

	// 将 cursors.json 的 mtime 回拨 1 小时，随后执行两次空闲 SyncOnce：严禁任何磁盘重写或网络上报
	markerTime := time.Now().Add(-time.Hour).Truncate(time.Second)
	if err := os.Chtimes(stateFile, markerTime, markerTime); err != nil {
		t.Fatal(err)
	}
	callsBefore := httpCalls.Load()
	for tick := 2; tick <= 3; tick++ {
		if err := us.SyncOnce(); err != nil {
			t.Fatalf("Idle tick %d failed: %v", tick, err)
		}
		fi, err := os.Stat(stateFile)
		if err != nil {
			t.Fatal(err)
		}
		if !fi.ModTime().Equal(markerTime) {
			t.Fatalf("idle tick %d rewrote cursors.json! want mtime=%v got=%v", tick, markerTime, fi.ModTime())
		}
		if httpCalls.Load() != callsBefore {
			t.Fatalf("idle tick %d triggered unexpected HTTP call", tick)
		}
	}
}

func TestUsageSyncerCustomOtelAgentPreserved(t *testing.T) {
	root := t.TempDir()
	otelPath := filepath.Join(root, "kimi-telemetry.jsonl")
	span := `{"name":"gen_ai.chat","startTime":[1743500000,0],"endTime":[1743500005,0],"attributes":{"gen_ai.response.model":"kimi-k2","gen_ai.usage.output_tokens":180,"gen_ai.response.time_to_first_chunk":0.6}}` + "\n"
	if err := os.WriteFile(otelPath, []byte(span), 0o644); err != nil {
		t.Fatal(err)
	}

	var patches []apitypes.UsageTimingPatch
	var mu sync.Mutex
	ts := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		var req apitypes.UsageReportRequest
		if json.NewDecoder(r.Body).Decode(&req) == nil {
			mu.Lock()
			patches = append(patches, req.TimingPatches...)
			mu.Unlock()
		}
		_, _ = w.Write([]byte(`{"ok":true}`))
	}))
	defer ts.Close()

	cfg := &Config{
		ServerURL:         ts.URL,
		Key:               "k",
		MachineID:         "m-kimi-otel",
		MachineName:       "m-kimi-otel",
		ClaudeProjectsDir: filepath.Join(root, "claude-empty"),
		CodexSessionsDir:  filepath.Join(root, "codex-empty"),
		UsageStateFile:    filepath.Join(root, "cursors.json"),
		OtelFiles:         map[string]string{"kimi": otelPath},
	}
	us := NewUsageSyncer(cfg, NewReporter(cfg), nil)
	if err := us.SyncOnce(); err != nil {
		t.Fatalf("SyncOnce failed: %v", err)
	}
	mu.Lock()
	defer mu.Unlock()
	if len(patches) != 1 || patches[0].Agent != "kimi" {
		t.Fatalf("expected 1 timing patch with agent=kimi (not claude), got %+v", patches)
	}
}

func TestCodexCrossTickTimingAttribution(t *testing.T) {
	root := t.TempDir()
	st := store.NewMemory(100)

	ts := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		var req apitypes.UsageReportRequest
		if err := json.NewDecoder(r.Body).Decode(&req); err != nil {
			w.WriteHeader(http.StatusBadRequest)
			return
		}
		acc, dup := st.ApplyUsageReport(req)
		_ = json.NewEncoder(w).Encode(apitypes.UsageReportResponse{OK: true, Accepted: acc, Duplicates: dup})
	}))
	defer ts.Close()

	codexDir := filepath.Join(root, "codex", "2026", "12", "07")
	if err := os.MkdirAll(codexDir, 0o755); err != nil {
		t.Fatal(err)
	}
	rollout := filepath.Join(codexDir, "rollout-cross-tick.jsonl")
	appendLine := func(s string) {
		t.Helper()
		f, err := os.OpenFile(rollout, os.O_CREATE|os.O_APPEND|os.O_WRONLY, 0o644)
		if err != nil {
			t.Fatal(err)
		}
		if _, err := f.WriteString(s + "\n"); err != nil {
			_ = f.Close()
			t.Fatal(err)
		}
		_ = f.Close()
	}

	cfg := &Config{
		ServerURL:         ts.URL,
		Key:               "k",
		MachineID:         "m-codex-tick",
		MachineName:       "CodexBox",
		ClaudeProjectsDir: filepath.Join(root, "claude-empty"),
		CodexSessionsDir:  filepath.Join(root, "codex"),
		UsageStateFile:    filepath.Join(root, "cursors.json"),
	}
	us := NewUsageSyncer(cfg, NewReporter(cfg), nil)

	// 场景 1：单步轮次跨越 5s 周期（Tick 1 仅看到 token_count，Tick 2 才看到 task_complete）
	appendLine(`{"timestamp":"2026-12-07T10:00:00Z","type":"turn_context","payload":{"model":"gpt-5-2"}}`)
	appendLine(`{"timestamp":"2026-12-07T10:00:03Z","type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":1000,"cached_input_tokens":200,"output_tokens":200,"reasoning_output_tokens":50}}}}`)
	if err := us.SyncOnce(); err != nil {
		t.Fatalf("Tick 1 failed: %v", err)
	}
	sum1 := st.UsageSummary(apitypes.UsageQuery{MachineID: "m-codex-tick"})
	if sum1.EventCount != 1 || sum1.TTFTCount != 0 {
		t.Fatalf("after Tick 1 want EventCount=1 TTFTCount=0, got %+v", sum1)
	}

	appendLine(`{"timestamp":"2026-12-07T10:00:07Z","type":"event_msg","payload":{"type":"task_complete","turn_id":"t1","time_to_first_token_ms":850,"duration_ms":4850}}`)
	if err := us.SyncOnce(); err != nil {
		t.Fatalf("Tick 2 failed: %v", err)
	}
	sum2 := st.UsageSummary(apitypes.UsageQuery{MachineID: "m-codex-tick"})
	if sum2.EventCount != 1 {
		t.Fatalf("cross-tick timing update must NOT double-count events, got %d", sum2.EventCount)
	}
	if sum2.TTFTCount != 1 || sum2.AvgTTFTMs == nil || *sum2.AvgTTFTMs != 850 {
		t.Fatalf("expected single-step turn TTFT=850 backfilled across ticks, got %+v", sum2)
	}
	if sum2.TotalDurationMs != 4850 || sum2.TPSCount != 1 || sum2.AvgTPS == nil || sum2.TPSMode != "stream" {
		t.Fatalf("expected single-step turn Duration=4850/Streaming backfilled across ticks, got %+v", sum2)
	}

	// 场景 2：多步轮次跨越 5s 周期（Tick 3 看到首步调用，Tick 4 看到第二步调用与 task_complete）
	// 严禁把整轮耗时 duration_ms=15000 误归属给第二步调用，且 TTFT=700 必须归属给第一步调用。
	appendLine(`{"timestamp":"2026-12-07T10:01:00Z","type":"turn_context","payload":{"model":"gpt-5-2"}}`)
	appendLine(`{"timestamp":"2026-12-07T10:01:02Z","type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":2000,"cached_input_tokens":1000,"output_tokens":300,"reasoning_output_tokens":50}}}}`)
	if err := us.SyncOnce(); err != nil {
		t.Fatalf("Tick 3 failed: %v", err)
	}
	appendLine(`{"timestamp":"2026-12-07T10:01:12Z","type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":3200,"cached_input_tokens":2000,"output_tokens":450,"reasoning_output_tokens":50}}}}`)
	appendLine(`{"timestamp":"2026-12-07T10:01:15Z","type":"event_msg","payload":{"type":"task_complete","turn_id":"t2","time_to_first_token_ms":700,"duration_ms":15000}}`)
	if err := us.SyncOnce(); err != nil {
		t.Fatalf("Tick 4 failed: %v", err)
	}

	sum4 := st.UsageSummary(apitypes.UsageQuery{MachineID: "m-codex-tick"})
	if sum4.EventCount != 3 {
		t.Fatalf("want total EventCount=3 (no double-counting), got %d", sum4.EventCount)
	}
	// TTFT 应为 (850 + 700) / 2 = 775；TotalDurationMs 仍为 4850（多步轮次不误填 15000）。
	if sum4.TTFTCount != 2 || sum4.AvgTTFTMs == nil || *sum4.AvgTTFTMs != 775 {
		t.Fatalf("expected multi-step turn TTFT attributed to first call (avg=775), got count=%d avg=%v", sum4.TTFTCount, sum4.AvgTTFTMs)
	}
	if sum4.TotalDurationMs != 4850 || sum4.TPSCount != 1 {
		t.Fatalf("multi-step turn duration must NOT be misattributed to step 2, got TotalDurationMs=%d TPSCount=%d", sum4.TotalDurationMs, sum4.TPSCount)
	}
}
