package monitor

import (
	"context"
	"database/sql"
	"os"
	"path/filepath"
	"testing"
	"time"

	_ "modernc.org/sqlite"

	"github.com/ynlea/agent-status/pkg/apitypes"
)

func TestStateEngineCodexPermissionFusionWithRolloutOutput(t *testing.T) {
	markersDir := t.TempDir()
	codexDir := t.TempDir()
	now := time.Now().UTC()

	// Write a Codex rollout whose thread_id is "thread-abc-123".
	rolloutPath := filepath.Join(codexDir, "rollout-2026-04-10T10-00-00-thread-abc-123.jsonl")
	t1 := now.Add(-40 * time.Second).Format(time.RFC3339Nano)
	t2 := now.Add(-30 * time.Second).Format(time.RFC3339Nano)
	rollout := `{"timestamp":"` + t1 + `","type":"session_meta","payload":{"id":"thread-abc-123","cwd":"/work/repo"}}` + "\n" +
		`{"timestamp":"` + t2 + `","type":"event_msg","payload":{"type":"user_message","message":"运行构建"}}` + "\n"
	if err := os.WriteFile(rolloutPath, []byte(rollout), 0o600); err != nil {
		t.Fatal(err)
	}

	// Hook emits PermissionRequest at t=-20s -> confirm.
	if _, err := WriteMarkerAtomic(markersDir, MarkerEntry{
		Agent:           "codex",
		SessionID:       "thread-abc-123",
		State:           apitypes.StateConfirm,
		Confidence:      apitypes.ConfidenceExact,
		AttentionReason: "等待命令审批",
		PID:             1111,
		UpdatedAt:       now.Add(-20 * time.Second),
	}); err != nil {
		t.Fatal(err)
	}

	cfg := &Config{MarkersDir: markersDir, CodexSessionsDir: codexDir}
	eng := NewStateEngine(cfg, nil)
	eng.isPIDAlive = func(int) bool { return true }
	eng.nowFn = func() time.Time { return now }

	snap := eng.Snapshot()
	if len(snap) != 1 {
		t.Fatalf("want 1 fused codex session (no duplicate), got %d: %+v", len(snap), snap)
	}
	if snap[0].State != apitypes.StateConfirm || snap[0].AttentionReason != "等待命令审批" {
		t.Fatalf("expected fused confirm before approval, got %+v", snap[0])
	}

	// User approves in terminal -> Codex writes function_call_output at t=-5s (NO PermissionResolved hook).
	t3 := now.Add(-5 * time.Second).Format(time.RFC3339Nano)
	rollout += `{"timestamp":"` + t3 + `","type":"response_item","payload":{"type":"function_call_output","output":"ok"}}` + "\n"
	if err := os.WriteFile(rolloutPath, []byte(rollout), 0o600); err != nil {
		t.Fatal(err)
	}

	snap = eng.Snapshot()
	if len(snap) != 1 {
		t.Fatalf("want 1 fused codex session, got %d", len(snap))
	}
	if snap[0].State != apitypes.StateWorking || snap[0].AttentionReason != "" {
		t.Fatalf("expected rollout tool output to resolve confirm -> working, got %+v", snap[0])
	}
}

func TestStateEnginePIDLivenessAndWSLCrossBoundary(t *testing.T) {
	nativeMarkers := t.TempDir()
	wslHome := t.TempDir()
	wslMarkers := filepath.Join(wslHome, ".agent-status", "markers")
	now := time.Now().UTC()

	// Native marker with dead PID -> should flip immediately to idle.
	if _, err := WriteMarkerAtomic(nativeMarkers, MarkerEntry{
		Agent:           "claude",
		SessionID:       "dead-native",
		State:           apitypes.StateConfirm,
		AttentionReason: "等待命令审批",
		PID:             99999,
		UpdatedAt:       now.Add(-5 * time.Second),
	}); err != nil {
		t.Fatal(err)
	}
	// WSL marker with non-host PID -> must NOT be killed by Windows/host PID check; uses 10m staleness.
	if _, err := WriteMarkerAtomic(wslMarkers, MarkerEntry{
		Agent:     "claude",
		SessionID: "live-wsl",
		State:     apitypes.StateWorking,
		PID:       88888,
		UpdatedAt: now.Add(-5 * time.Minute),
	}); err != nil {
		t.Fatal(err)
	}

	cfg := &Config{
		MarkersDir:       nativeMarkers,
		wslHomesOverride: []string{wslHome},
	}
	eng := NewStateEngine(cfg, nil)
	eng.isPIDAlive = func(pid int) bool { return false }
	eng.nowFn = func() time.Time { return now }

	snap := eng.Snapshot()
	byID := map[string]apitypes.Session{}
	for _, s := range snap {
		byID[s.SessionID] = s
	}
	if byID["dead-native"].State != apitypes.StateIdle || byID["dead-native"].AttentionReason != "" {
		t.Fatalf("dead native PID should become idle, got %+v", byID["dead-native"])
	}
	if byID["live-wsl"].State != apitypes.StateWorking {
		t.Fatalf("cross-boundary WSL marker within 10m should remain working, got %+v", byID["live-wsl"])
	}

	// Past 10m cross-boundary staleness -> idle.
	eng.nowFn = func() time.Time { return now.Add(7 * time.Minute) }
	snap = eng.Snapshot()
	for _, s := range snap {
		if s.SessionID == "live-wsl" && s.State != apitypes.StateIdle {
			t.Fatalf("cross-boundary WSL marker past 10m should flip idle, got %+v", s)
		}
	}
}

func TestStateEngineUniversalSubagentFoldingAndDecoupledConfig(t *testing.T) {
	markersDir := t.TempDir()
	now := time.Now().UTC()

	// Root Claude session is working; child subagent is waiting for confirm.
	_, _ = WriteMarkerAtomic(markersDir, MarkerEntry{
		Agent:     "claude",
		SessionID: "root-c",
		State:     apitypes.StateWorking,
		UpdatedAt: now.Add(-10 * time.Second),
	})
	_, _ = WriteMarkerAtomic(markersDir, MarkerEntry{
		Agent:           "claude",
		SessionID:       "child-c",
		ParentSessionID: "root-c",
		DisplayName:     "worker-1",
		State:           apitypes.StateConfirm,
		AttentionReason: "等待命令审批",
		UpdatedAt:       now.Add(-2 * time.Second),
	})
	// OpenCode session disabled in usage_disabled_agents MUST still show in status!
	_, _ = WriteMarkerAtomic(markersDir, MarkerEntry{
		Agent:     "opencode",
		SessionID: "oc-1",
		State:     apitypes.StateWorking,
		UpdatedAt: now.Add(-5 * time.Second),
	})
	// Gemini disabled in status_modes=off MUST be hidden from status!
	_, _ = WriteMarkerAtomic(markersDir, MarkerEntry{
		Agent:     "gemini",
		SessionID: "gem-off",
		State:     apitypes.StateWorking,
		UpdatedAt: now.Add(-5 * time.Second),
	})

	cfg := &Config{
		MarkersDir:          markersDir,
		UsageDisabledAgents: []string{"opencode"},
		StatusModes:         map[string]string{"gemini": StatusModeOff},
	}
	eng := NewStateEngine(cfg, nil)
	eng.isPIDAlive = func(int) bool { return true }
	eng.nowFn = func() time.Time { return now }

	snap := eng.Snapshot()
	byID := map[string]apitypes.Session{}
	for _, s := range snap {
		byID[s.SessionID] = s
	}
	if byID["root-c"].State != apitypes.StateConfirm || byID["root-c"].AttentionReason != "等待命令审批" {
		t.Fatalf("expected child confirm + attention_reason folded into root-c, got %+v", byID["root-c"])
	}
	if byID["child-c"].ParentSessionID != "root-c" {
		t.Fatalf("expected child-c kept for detail tree, got %+v", byID["child-c"])
	}
	if _, ok := byID["oc-1"]; !ok {
		t.Fatalf("usage_disabled_agents must NOT disable status monitoring for opencode")
	}
	if _, ok := byID["gem-off"]; ok {
		t.Fatalf("status_modes=off must hide gemini from status snapshot")
	}
}

func TestClineFamilyUIMessagesFourStates(t *testing.T) {
	root := t.TempDir()
	now := time.Now().UTC()
	tsMs := now.Add(-15 * time.Second).UnixMilli()

	writeTask := func(taskID, jsonBody string) {
		dir := filepath.Join(root, taskID)
		if err := os.MkdirAll(dir, 0o755); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(filepath.Join(dir, "ui_messages.json"), []byte(jsonBody), 0o600); err != nil {
			t.Fatal(err)
		}
	}

	writeTask("t-confirm", `[{"ts":`+itoa64(tsMs)+`,"type":"say","say":"task","text":"修复构建"},{"ts":`+itoa64(tsMs+1000)+`,"type":"ask","ask":"command","text":"npm test"}]`)
	writeTask("t-working", `[{"ts":`+itoa64(tsMs)+`,"type":"say","say":"task","text":"重构 API"},{"ts":`+itoa64(tsMs+1000)+`,"type":"say","say":"api_req_started","text":"{\"request\":\"hi\"}"}]`)
	writeTask("t-done", `[{"ts":`+itoa64(tsMs)+`,"type":"say","say":"task","text":"写文档"},{"ts":`+itoa64(tsMs+1000)+`,"type":"ask","ask":"completion_result","text":"全部已完成"}]`)
	writeTask("t-idle", `[{"ts":`+itoa64(tsMs)+`,"type":"say","say":"task","text":"旧任务"},{"ts":`+itoa64(tsMs+1000)+`,"type":"ask","ask":"resume_task"}]`)

	sessions := scanClineFamilyStates("cline", []string{root}, now)
	byID := map[string]apitypes.Session{}
	for _, s := range sessions {
		byID[s.SessionID] = s
	}
	if byID["t-confirm"].State != apitypes.StateConfirm || byID["t-confirm"].AttentionReason != "等待命令审批" || byID["t-confirm"].Confidence != apitypes.ConfidenceExact {
		t.Fatalf("t-confirm unexpected: %+v", byID["t-confirm"])
	}
	if byID["t-working"].State != apitypes.StateWorking || byID["t-working"].Confidence != apitypes.ConfidenceExact {
		t.Fatalf("t-working unexpected: %+v", byID["t-working"])
	}
	if byID["t-done"].State != apitypes.StateDone || byID["t-done"].LastAssistantMessage != "全部已完成" {
		t.Fatalf("t-done unexpected: %+v", byID["t-done"])
	}
	if byID["t-idle"].State != apitypes.StateIdle {
		t.Fatalf("t-idle unexpected: %+v", byID["t-idle"])
	}
}

func TestPassiveSQLiteWALNeverEmitsFakeDoneOrConfirm(t *testing.T) {
	zedDir := t.TempDir()
	dbPath := filepath.Join(zedDir, "threads.db")
	db, err := sql.Open("sqlite", dbPath)
	if err != nil {
		t.Fatal(err)
	}
	_, err = db.Exec(`CREATE TABLE threads (id TEXT PRIMARY KEY, summary TEXT, updated_at TEXT)`)
	if err != nil {
		t.Fatal(err)
	}
	if _, err = db.Exec(`INSERT INTO threads VALUES ('zed-active', '正在改代码', ?)`, time.Now().UTC().Add(-20*time.Second).Format(time.RFC3339)); err != nil {
		t.Fatal(err)
	}
	if _, err = db.Exec(`INSERT INTO threads VALUES ('zed-quiet', '半小时前的对话', ?)`, time.Now().UTC().Add(-30*time.Minute).Format(time.RFC3339)); err != nil {
		t.Fatal(err)
	}
	_ = db.Close()

	cfg := &Config{
		MarkersDir: t.TempDir(),
		UsageDirs:  map[string]string{"zed": zedDir},
	}
	eng := NewStateEngine(cfg, nil)
	snap := eng.Snapshot()
	byID := map[string]apitypes.Session{}
	for _, s := range snap {
		byID[s.SessionID] = s
	}
	if byID["zed-active"].State != apitypes.StateWorking || byID["zed-active"].Confidence != apitypes.ConfidenceInferred {
		t.Fatalf("zed-active unexpected: %+v", byID["zed-active"])
	}
	if byID["zed-quiet"].State != apitypes.StateIdle || byID["zed-quiet"].Confidence != apitypes.ConfidenceInferred {
		t.Fatalf("zed-quiet must flip to idle (NEVER done!), got %+v", byID["zed-quiet"])
	}
}

func TestStateEngineAntigravitySubagentFoldingFromSummariesDB(t *testing.T) {
	markersDir := t.TempDir()
	agyRoot := t.TempDir()
	now := time.Now().UTC()

	// 创建真实的 Antigravity conversation_summaries.db，记录主会话与 image-generator 子代理关系。
	dbPath := filepath.Join(agyRoot, "conversation_summaries.db")
	db, err := sql.Open("sqlite", dbPath)
	if err != nil {
		t.Fatal(err)
	}
	_, err = db.Exec(`CREATE TABLE conversation_summaries (
		conversation_id TEXT PRIMARY KEY,
		title TEXT,
		agent_name TEXT,
		parent_conversation_id TEXT,
		workspace_uris TEXT
	)`)
	if err != nil {
		t.Fatal(err)
	}
	if _, err = db.Exec(`INSERT INTO conversation_summaries VALUES ('root-agy', 'AI Image Generation Capabilities', '', '', '["file:///work/demo-project"]')`); err != nil {
		t.Fatal(err)
	}
	if _, err = db.Exec(`INSERT INTO conversation_summaries VALUES ('sub-agy-1', '', 'image-generator', 'root-agy', '["file:///work/demo-project"]')`); err != nil {
		t.Fatal(err)
	}
	if _, err = db.Exec(`INSERT INTO conversation_summaries VALUES ('sub-agy-2', '', 'image-generator', 'root-agy', '["file:///work/demo-project"]')`); err != nil {
		t.Fatal(err)
	}
	_ = db.Close()

	// Hook 不带 parent_session_id：主会话先 done，其中一个子代理仍在 working。
	_, _ = WriteMarkerAtomic(markersDir, MarkerEntry{
		Agent:       "antigravity",
		SessionID:   "root-agy",
		DisplayName: "demo-project",
		State:       apitypes.StateDone,
		Cwd:         "/work/demo-project",
		Source:      "antigravity-hook",
		UpdatedAt:   now.Add(-10 * time.Second),
	})
	_, _ = WriteMarkerAtomic(markersDir, MarkerEntry{
		Agent:       "antigravity",
		SessionID:   "sub-agy-1",
		DisplayName: "demo-project",
		State:       apitypes.StateWorking,
		Cwd:         "/work/demo-project",
		Source:      "antigravity-hook",
		UpdatedAt:   now.Add(-2 * time.Second),
	})
	_, _ = WriteMarkerAtomic(markersDir, MarkerEntry{
		Agent:       "antigravity",
		SessionID:   "sub-agy-2",
		DisplayName: "demo-project",
		State:       apitypes.StateDone,
		Cwd:         "/work/demo-project",
		Source:      "antigravity-hook",
		UpdatedAt:   now.Add(-4 * time.Second),
	})

	cfg := &Config{
		MarkersDir: markersDir,
		UsageDirs:  map[string]string{"antigravity": agyRoot},
	}
	eng := NewStateEngine(cfg, nil)
	eng.isPIDAlive = func(int) bool { return true }
	eng.nowFn = func() time.Time { return now }

	snap := eng.Snapshot()
	byID := map[string]apitypes.Session{}
	for _, s := range snap {
		byID[s.SessionID] = s
	}
	if byID["sub-agy-1"].ParentSessionID != "root-agy" || byID["sub-agy-1"].DisplayName != "image-generator" {
		t.Fatalf("sub-agy-1 should bind parent root-agy and agent_name, got %+v", byID["sub-agy-1"])
	}
	if byID["sub-agy-2"].ParentSessionID != "root-agy" {
		t.Fatalf("sub-agy-2 should bind parent root-agy, got %+v", byID["sub-agy-2"])
	}
	// 子代理仍在 working，因此主会话应被折叠保持 working，并补齐真实会话标题！
	if byID["root-agy"].State != apitypes.StateWorking || byID["root-agy"].Message != "AI Image Generation Capabilities" {
		t.Fatalf("root-agy should fold child working state and attach title, got %+v", byID["root-agy"])
	}

	// 子代理全部完成后，主会话再变为 done。
	_, _ = WriteMarkerAtomic(markersDir, MarkerEntry{
		Agent:       "antigravity",
		SessionID:   "sub-agy-1",
		DisplayName: "demo-project",
		State:       apitypes.StateDone,
		Cwd:         "/work/demo-project",
		Source:      "antigravity-hook",
		UpdatedAt:   now,
	})
	snap = eng.Snapshot()
	for _, s := range snap {
		if s.SessionID == "root-agy" && s.State != apitypes.StateDone {
			t.Fatalf("root-agy should transition to done once all subagents finish, got %+v", s)
		}
	}
}

func TestStateEngineAntigravityBackgroundTaskReconciliation(t *testing.T) {
	markersDir := t.TempDir()
	agyRoot := t.TempDir()
	now := time.Date(2026, 12, 8, 6, 30, 0, 0, time.UTC)

	dbPath := filepath.Join(agyRoot, "conversation_summaries.db")
	db, err := sql.Open("sqlite", dbPath)
	if err != nil {
		t.Fatal(err)
	}
	_, err = db.Exec(`CREATE TABLE conversation_summaries (
		conversation_id TEXT PRIMARY KEY,
		title TEXT,
		agent_name TEXT,
		parent_conversation_id TEXT,
		workspace_uris TEXT,
		status TEXT,
		not_fully_idle NUMERIC,
		killed NUMERIC,
		last_modified_time TEXT
	)`)
	if err != nil {
		t.Fatal(err)
	}
	// 1) agy-omitted: protojson 省略了 fullyIdle=false，marker 为 done(StopFullyIdle=false)，但 DB 仍为 not_fully_idle=1。
	if _, err = db.Exec(`INSERT INTO conversation_summaries VALUES ('agy-omitted', '前端构建与回归', '', '', '["file:///work/demo"]', 'CASCADE_RUN_STATUS_IDLE', 1, 0, '2026-12-08 06:29:55.1234567+00:00')`); err != nil {
		t.Fatal(err)
	}
	// 2) agy-confirmed: Stop 显式确认 fullyIdle=true，即便 DB 尚未刷回 0 也应立即显示 done。
	if _, err = db.Exec(`INSERT INTO conversation_summaries VALUES ('agy-confirmed', '已全部完成', '', '', '["file:///work/demo"]', 'CASCADE_RUN_STATUS_RUNNING', 1, 0, '2026-12-08 06:29:50.000000+00:00')`); err != nil {
		t.Fatal(err)
	}
	// 3) agy-silent-finish: Stop 写了 WaitingBackground=true，随后后台任务静默结束，DB 更新为 idle + not_fully_idle=0。
	if _, err = db.Exec(`INSERT INTO conversation_summaries VALUES ('agy-silent-finish', '后台静默结束', '', '', '["file:///work/demo"]', 'CASCADE_RUN_STATUS_IDLE', 0, 0, '2026-12-08 06:29:58.000000+00:00')`); err != nil {
		t.Fatal(err)
	}
	// 4) agy-killed: WaitingBackground=true 且被手动中止（killed=1）。
	if _, err = db.Exec(`INSERT INTO conversation_summaries VALUES ('agy-killed', '被手动中止', '', '', '["file:///work/demo"]', 'CASCADE_RUN_STATUS_IDLE', 0, 1, '2026-12-08 06:29:59.000000+00:00')`); err != nil {
		t.Fatal(err)
	}

	_, _ = WriteMarkerAtomic(markersDir, MarkerEntry{
		Agent:       "antigravity",
		SessionID:   "agy-omitted",
		DisplayName: "demo",
		State:       apitypes.StateDone,
		Cwd:         "/work/demo",
		Source:      "antigravity-hook",
		UpdatedAt:   now.Add(-5 * time.Second),
	})
	_, _ = WriteMarkerAtomic(markersDir, MarkerEntry{
		Agent:         "antigravity",
		SessionID:     "agy-confirmed",
		DisplayName:   "demo",
		State:         apitypes.StateDone,
		StopFullyIdle: true,
		Cwd:           "/work/demo",
		Source:        "antigravity-hook",
		UpdatedAt:     now.Add(-3 * time.Second),
	})
	_, _ = WriteMarkerAtomic(markersDir, MarkerEntry{
		Agent:             "antigravity",
		SessionID:         "agy-silent-finish",
		DisplayName:       "demo",
		State:             apitypes.StateWorking,
		WaitingBackground: true,
		Cwd:               "/work/demo",
		Source:            "antigravity-hook",
		UpdatedAt:         now.Add(-20 * time.Second),
	})
	_, _ = WriteMarkerAtomic(markersDir, MarkerEntry{
		Agent:             "antigravity",
		SessionID:         "agy-killed",
		DisplayName:       "demo",
		State:             apitypes.StateWorking,
		WaitingBackground: true,
		Cwd:               "/work/demo",
		Source:            "antigravity-hook",
		UpdatedAt:         now.Add(-20 * time.Second),
	})

	// 顺带验证 Claude 后台子代理（SubagentStart）在根会话 Stop 后保持根会话为 working。
	_, _ = WriteMarkerAtomic(markersDir, MarkerEntry{
		Agent:       "claude",
		SessionID:   "cl-root",
		DisplayName: "demo",
		State:       apitypes.StateDone,
		Cwd:         "/work/demo",
		Source:      "claude-hook",
		UpdatedAt:   now.Add(-4 * time.Second),
	})
	_, _ = WriteMarkerAtomic(markersDir, MarkerEntry{
		Agent:           "claude",
		SessionID:       "cl-bg-sub",
		ParentSessionID: "cl-root",
		DisplayName:     "Explore",
		State:           apitypes.StateWorking,
		Cwd:             "/work/demo",
		Source:          "claude-hook",
		UpdatedAt:       now.Add(-6 * time.Second),
	})

	cfg := &Config{
		MarkersDir: markersDir,
		UsageDirs:  map[string]string{"antigravity": agyRoot},
	}
	eng := NewStateEngine(cfg, nil)
	eng.isPIDAlive = func(int) bool { return true }
	eng.nowFn = func() time.Time { return now }

	snap := eng.Snapshot()
	byID := map[string]apitypes.Session{}
	for _, s := range snap {
		byID[s.SessionID] = s
	}
	if byID["agy-omitted"].State != apitypes.StateWorking {
		t.Fatalf("agy-omitted should remain working while DB not_fully_idle=1, got %+v", byID["agy-omitted"])
	}
	if byID["agy-confirmed"].State != apitypes.StateDone {
		t.Fatalf("agy-confirmed with StopFullyIdle=true should stay done despite stale DB row, got %+v", byID["agy-confirmed"])
	}
	if byID["agy-silent-finish"].State != apitypes.StateDone {
		t.Fatalf("agy-silent-finish should converge to done once DB flips idle, got %+v", byID["agy-silent-finish"])
	}
	if byID["agy-killed"].State != apitypes.StateIdle {
		t.Fatalf("agy-killed should converge to idle when DB killed=1, got %+v", byID["agy-killed"])
	}
	if byID["cl-root"].State != apitypes.StateWorking {
		t.Fatalf("cl-root should remain working while background subagent cl-bg-sub is working, got %+v", byID["cl-root"])
	}

	// 当 agy-omitted 的后台命令全部结束（DB not_fully_idle=0）后，立即收敛回 done。
	if _, err = db.Exec(`UPDATE conversation_summaries SET not_fully_idle = 0, last_modified_time = '2026-12-08 06:30:01+00:00' WHERE conversation_id = 'agy-omitted'`); err != nil {
		t.Fatal(err)
	}
	_ = db.Close()
	snap = eng.Snapshot()
	for _, s := range snap {
		if s.SessionID == "agy-omitted" && s.State != apitypes.StateDone {
			t.Fatalf("agy-omitted should become done after DB not_fully_idle=0, got %+v", s)
		}
	}
}

func TestStateEngineLiveModeFastPathAndMultiRootCodexWatch(t *testing.T) {
	markersDir := t.TempDir()
	codexRoot1 := t.TempDir()
	codexRoot2 := t.TempDir()
	now := time.Now().UTC()
	nowStr := now.Format(time.RFC3339Nano)

	// 在第二个 Codex 目录写入活跃日志，验证常驻模式下多根统一纳入实时增量监听（而非回退全量扫盘）。
	r2Path := filepath.Join(codexRoot2, "rollout-extra-root.jsonl")
	if err := os.WriteFile(r2Path, []byte(
		`{"timestamp":"`+nowStr+`","type":"session_meta","payload":{"id":"extra-t1","cwd":"/work/extra"}}`+"\n"+
			`{"timestamp":"`+nowStr+`","type":"event_msg","payload":{"type":"task_started"}}`+"\n",
	), 0o600); err != nil {
		t.Fatal(err)
	}

	cfg := &Config{
		MarkersDir:       markersDir,
		CodexSessionsDir: codexRoot1 + "," + codexRoot2,
	}
	eng := NewStateEngine(cfg, nil)
	eng.isPIDAlive = func(int) bool { return true }
	// 拉长后台巡检周期，确保下面的实时状态变化完全由快通道触发而非定时巡检兜底。
	eng.fastSweepEvery = time.Hour
	eng.slowRefreshEvery = time.Hour

	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	if err := eng.Start(ctx); err != nil {
		t.Fatal(err)
	}
	defer eng.Stop()

	// 等待启动阶段的转发事件落稳后排空通知，确保后续监听完全来自本次写入。
	time.Sleep(50 * time.Millisecond)
	select {
	case <-eng.Changes():
	default:
	}

	snap := eng.Snapshot()
	var foundExtra *apitypes.Session
	for i := range snap {
		if snap[i].SessionID == "extra-root" {
			foundExtra = &snap[i]
			break
		}
	}
	if foundExtra == nil || foundExtra.Source != "codex-file-watch" || foundExtra.State != apitypes.StateWorking {
		t.Fatalf("second codex root should be watched via codex-file-watch, got %+v", snap)
	}

	// 写入新的 Claude Hook 信号文件，验证 fsnotify 快通道立即触发 Changes 并在 Snapshot 中立刻可见。
	if _, err := WriteMarkerAtomic(markersDir, MarkerEntry{
		Agent:       "claude",
		SessionID:   "fast-hook-1",
		DisplayName: "demo",
		State:       apitypes.StateWorking,
		PID:         1234,
		UpdatedAt:   time.Now().UTC(),
	}); err != nil {
		t.Fatal(err)
	}

	select {
	case <-eng.Changes():
	case <-time.After(2 * time.Second):
		t.Fatal("expected immediate fast-path notification after marker write")
	}

	snap = eng.Snapshot()
	foundHook := false
	for _, s := range snap {
		if s.Agent == "claude" && s.SessionID == "fast-hook-1" && s.State == apitypes.StateWorking {
			foundHook = true
			break
		}
	}
	if !foundHook {
		t.Fatalf("expected fast-hook-1 immediately visible in fast-path snapshot, got %+v", snap)
	}

	// 再更新一次 marker 状态为 done，确认快通道持续实时响应而无需等待后台巡检。
	if _, err := WriteMarkerAtomic(markersDir, MarkerEntry{
		Agent:       "claude",
		SessionID:   "fast-hook-1",
		DisplayName: "demo",
		State:       apitypes.StateDone,
		PID:         1234,
		UpdatedAt:   time.Now().UTC(),
	}); err != nil {
		t.Fatal(err)
	}

	select {
	case <-eng.Changes():
	case <-time.After(2 * time.Second):
		t.Fatal("expected immediate fast-path notification after marker done update")
	}

	snap = eng.Snapshot()
	foundDone := false
	for _, s := range snap {
		if s.Agent == "claude" && s.SessionID == "fast-hook-1" && s.State == apitypes.StateDone {
			foundDone = true
			break
		}
	}
	if !foundDone {
		t.Fatalf("expected fast-hook-1 to transition to done immediately, got %+v", snap)
	}
}

func itoa64(v int64) string {
	return time.UnixMilli(v).UTC().Format("1700000000000")[0:0] + func() string {
		if v == 0 {
			return "0"
		}
		var buf [24]byte
		i := len(buf)
		for v > 0 {
			i--
			buf[i] = byte('0' + v%10)
			v /= 10
		}
		return string(buf[i:])
	}()
}
