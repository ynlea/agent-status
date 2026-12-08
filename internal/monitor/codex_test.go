package monitor

import (
	"os"
	"path/filepath"
	"testing"
	"time"

	"github.com/ynlea/agent-status/pkg/apitypes"
)

func writeRollout(t *testing.T, dir, name, content string) string {
	t.Helper()
	path := filepath.Join(dir, name)
	if err := os.WriteFile(path, []byte(content), 0o644); err != nil {
		t.Fatal(err)
	}
	return path
}

func TestScanCodexWorkingFromTaskStarted(t *testing.T) {
	root := t.TempDir()
	dir := filepath.Join(root, "2026", "07", "18")
	if err := os.MkdirAll(dir, 0o755); err != nil {
		t.Fatal(err)
	}
	now := time.Now().UTC().Format(time.RFC3339Nano)
	content := "" +
		`{"timestamp":"` + now + `","type":"event_msg","payload":{"type":"task_started"}}` + "\n" +
		`{"timestamp":"` + now + `","type":"turn_context","payload":{"cwd":"/home/u/projects/demo"}}` + "\n" +
		`{"timestamp":"` + now + `","type":"response_item","payload":{"type":"custom_tool_call","name":"shell"}}` + "\n"
	writeRollout(t, dir, "rollout-sess-working.jsonl", content)

	sessions, err := ScanCodex(root)
	if err != nil {
		t.Fatal(err)
	}
	if len(sessions) != 1 {
		t.Fatalf("got %d", len(sessions))
	}
	if sessions[0].State != apitypes.StateWorking {
		t.Fatalf("state=%s want working", sessions[0].State)
	}
	if sessions[0].DisplayName != "demo" {
		t.Fatalf("display=%s", sessions[0].DisplayName)
	}
}

func TestScanCodexDoneFromTaskComplete(t *testing.T) {
	root := t.TempDir()
	dir := filepath.Join(root, "2026", "07", "18")
	if err := os.MkdirAll(dir, 0o755); err != nil {
		t.Fatal(err)
	}
	now := time.Now().UTC().Format(time.RFC3339Nano)
	content := "" +
		`{"timestamp":"` + now + `","type":"event_msg","payload":{"type":"task_started"}}` + "\n" +
		`{"timestamp":"` + now + `","type":"event_msg","payload":{"type":"task_complete"}}` + "\n"
	// include approval_policy noise that old heuristic misread as confirm
	content += `{"timestamp":"` + now + `","type":"turn_context","payload":{"cwd":"/tmp/x","approval_policy":"never","permission_profile":{"type":"disabled"}}}` + "\n"
	writeRollout(t, dir, "rollout-sess-done.jsonl", content)

	sessions, err := ScanCodex(root)
	if err != nil {
		t.Fatal(err)
	}
	if len(sessions) != 1 {
		t.Fatalf("got %d", len(sessions))
	}
	if sessions[0].State != apitypes.StateDone {
		t.Fatalf("state=%s want done (approval_policy must not force confirm)", sessions[0].State)
	}
}

func TestScanCodexDropsColdIdle(t *testing.T) {
	root := t.TempDir()
	dir := filepath.Join(root, "2026", "03", "01")
	if err := os.MkdirAll(dir, 0o755); err != nil {
		t.Fatal(err)
	}
	path := writeRollout(t, dir, "rollout-old.jsonl",
		`{"timestamp":"2026-03-01T00:00:00Z","type":"event_msg","payload":{"type":"task_complete"}}`+"\n")
	old := time.Now().Add(-48 * time.Hour)
	if err := os.Chtimes(path, old, old); err != nil {
		t.Fatal(err)
	}
	sessions, err := ScanCodex(root)
	if err != nil {
		t.Fatal(err)
	}
	if len(sessions) != 0 {
		t.Fatalf("expected cold idle dropped, got %v", sessions)
	}
}

func applyTestClaudeHook(t *testing.T, markersDir string, raw map[string]interface{}, at time.Time) MarkerEntry {
	t.Helper()
	ev, ok := NormalizeHookPayload("claude", "", raw, 4242)
	if !ok {
		t.Fatalf("failed to normalize hook payload: %+v", raw)
	}
	entry, err := ApplyNormalizedHookToMarkers(markersDir, ev, at)
	if err != nil {
		t.Fatal(err)
	}
	return entry
}

func TestClaudeHookPermission(t *testing.T) {
	markersDir := t.TempDir()
	entry := applyTestClaudeHook(t, markersDir, map[string]interface{}{
		"hook_event_name": "PermissionRequest",
		"session_id":      "s1",
		"cwd":             "/tmp/work",
		"tool_name":       "Bash",
	}, time.Now().UTC())
	if entry.State != apitypes.StateConfirm {
		t.Fatalf("state=%s", entry.State)
	}
	if entry.AttentionReason != "等待命令审批" {
		t.Fatalf("attention_reason=%q want 等待命令审批", entry.AttentionReason)
	}
}

func TestClaudeHookSessionStartStaysIdleUntilPrompt(t *testing.T) {
	markersDir := t.TempDir()
	now := time.Now().UTC()
	entry := applyTestClaudeHook(t, markersDir, map[string]interface{}{
		"hook_event_name": "SessionStart",
		"session_id":      "s1",
		"cwd":             "/tmp/work",
	}, now)
	if entry.State != apitypes.StateIdle {
		t.Fatalf("SessionStart state=%s want idle", entry.State)
	}
	entry = applyTestClaudeHook(t, markersDir, map[string]interface{}{
		"hook_event_name": "UserPromptSubmit",
		"session_id":      "s1",
		"cwd":             "/tmp/work",
		"user_prompt":     "整理通知里的提示词和会话目录\n第二行",
	}, now.Add(time.Second))
	if entry.State != apitypes.StateWorking {
		t.Fatalf("UserPromptSubmit state=%s want working", entry.State)
	}
	if entry.Message != "整理通知里的提示词和会话目录" {
		t.Fatalf("summary=%q", entry.Message)
	}
	entry = applyTestClaudeHook(t, markersDir, map[string]interface{}{
		"hook_event_name": "Stop",
		"session_id":      "s1",
		"cwd":             "/tmp/work",
	}, now.Add(2*time.Second))
	if entry.State != apitypes.StateDone {
		t.Fatalf("Stop state=%s want done", entry.State)
	}
	if entry.Message != "整理通知里的提示词和会话目录" {
		t.Fatalf("Stop should keep summary, got %q", entry.Message)
	}
}

func TestClaudeIdleNotificationDoesNotOverwriteDone(t *testing.T) {
	markersDir := t.TempDir()
	now := time.Now().UTC()
	applyTestClaudeHook(t, markersDir, map[string]interface{}{
		"hook_event_name": "UserPromptSubmit",
		"session_id":      "s-done",
		"cwd":             "/tmp/work",
		"user_prompt":     "修登录超时",
	}, now)
	entry := applyTestClaudeHook(t, markersDir, map[string]interface{}{
		"hook_event_name": "Stop",
		"session_id":      "s-done",
		"cwd":             "/tmp/work",
	}, now.Add(time.Second))
	if entry.State != apitypes.StateDone {
		t.Fatalf("after Stop state=%s", entry.State)
	}
	// Claude often fires Notification(idle_prompt) after a turn ends — must stay done.
	entry = applyTestClaudeHook(t, markersDir, map[string]interface{}{
		"hook_event_name":   "Notification",
		"session_id":        "s-done",
		"cwd":               "/tmp/work",
		"notification_type": "idle_prompt",
		"message":           "Claude is waiting for your input",
	}, now.Add(2*time.Second))
	if entry.State != apitypes.StateDone {
		t.Fatalf("idle notification overwrote done → %s", entry.State)
	}
	if entry.Message != "修登录超时" {
		t.Fatalf("summary lost: %q", entry.Message)
	}
	// Real permission notifications still go confirm.
	entry = applyTestClaudeHook(t, markersDir, map[string]interface{}{
		"hook_event_name":   "Notification",
		"session_id":        "s-done",
		"cwd":               "/tmp/work",
		"notification_type": "permission_prompt",
	}, now.Add(3*time.Second))
	if entry.State != apitypes.StateConfirm {
		t.Fatalf("permission notification state=%s want confirm", entry.State)
	}
}

func TestClaudePermissionThenToolRestoresWorking(t *testing.T) {
	markersDir := t.TempDir()
	now := time.Now().UTC()
	applyTestClaudeHook(t, markersDir, map[string]interface{}{
		"hook_event_name": "UserPromptSubmit",
		"session_id":      "s-perm",
		"cwd":             "/tmp/work",
		"user_prompt":     "改代码",
	}, now)
	entry := applyTestClaudeHook(t, markersDir, map[string]interface{}{
		"hook_event_name": "PermissionRequest",
		"session_id":      "s-perm",
		"cwd":             "/tmp/work",
		"permission_mode": "default",
		"tool_name":       "Bash",
	}, now.Add(time.Second))
	if entry.State != apitypes.StateConfirm {
		t.Fatalf("PermissionRequest state=%s want confirm", entry.State)
	}
	entry = applyTestClaudeHook(t, markersDir, map[string]interface{}{
		"hook_event_name": "PreToolUse",
		"session_id":      "s-perm",
		"cwd":             "/tmp/work",
		"tool_name":       "Bash",
	}, now.Add(2*time.Second))
	if entry.State != apitypes.StateWorking {
		t.Fatalf("PreToolUse state=%s want working", entry.State)
	}
	if entry.Message != "改代码" {
		t.Fatalf("summary lost: %q", entry.Message)
	}
	if entry.AttentionReason != "" {
		t.Fatalf("attention_reason should clear after confirm, got %q", entry.AttentionReason)
	}
}

func TestClaudeBypassPermissionStaysWorking(t *testing.T) {
	markersDir := t.TempDir()
	now := time.Now().UTC()
	applyTestClaudeHook(t, markersDir, map[string]interface{}{
		"hook_event_name": "UserPromptSubmit",
		"session_id":      "s-bypass",
		"cwd":             "/tmp/work",
		"user_prompt":     "继续",
	}, now)
	entry := applyTestClaudeHook(t, markersDir, map[string]interface{}{
		"hook_event_name": "PermissionRequest",
		"session_id":      "s-bypass",
		"cwd":             "/tmp/work",
		"permission_mode": "bypassPermissions",
		"tool_name":       "Bash",
	}, now.Add(time.Second))
	if entry.State != apitypes.StateWorking {
		t.Fatalf("bypass PermissionRequest state=%s want working", entry.State)
	}
}

func TestClaudeCancelReasonGoesIdle(t *testing.T) {
	markersDir := t.TempDir()
	now := time.Now().UTC()
	applyTestClaudeHook(t, markersDir, map[string]interface{}{
		"hook_event_name": "UserPromptSubmit",
		"session_id":      "s-cancel",
		"cwd":             "/tmp/work",
		"user_prompt":     "长任务",
	}, now)
	entry := applyTestClaudeHook(t, markersDir, map[string]interface{}{
		"hook_event_name": "Stop",
		"session_id":      "s-cancel",
		"cwd":             "/tmp/work",
		"reason":          "user_interrupt",
	}, now.Add(time.Second))
	if entry.State != apitypes.StateIdle {
		t.Fatalf("cancel Stop state=%s want idle", entry.State)
	}
}

func TestClaudeWorkingTimeoutClearsZombie(t *testing.T) {
	markersDir := t.TempDir()
	now := time.Now().UTC()
	applyTestClaudeHook(t, markersDir, map[string]interface{}{
		"hook_event_name": "UserPromptSubmit",
		"session_id":      "s-zombie",
		"cwd":             "/tmp/work",
		"user_prompt":     "卡住了",
	}, now.Add(-20*time.Minute))

	cfg := &Config{MarkersDir: markersDir}
	eng := NewStateEngine(cfg, nil)
	eng.isPIDAlive = func(int) bool { return true }
	eng.nowFn = func() time.Time { return now }

	list := eng.Snapshot()
	if len(list) != 1 || list[0].State != apitypes.StateWorking {
		t.Fatalf("20m working got %+v want working", list)
	}

	// Beyond 45m: zombie → idle.
	eng.nowFn = func() time.Time { return now.Add(30 * time.Minute) }
	list = eng.Snapshot()
	if len(list) != 1 || list[0].State != apitypes.StateIdle {
		t.Fatalf("50m zombie got %+v want idle", list)
	}
}

func TestClaudeSubagentStopAndToolFailure(t *testing.T) {
	markersDir := t.TempDir()
	now := time.Now().UTC()
	applyTestClaudeHook(t, markersDir, map[string]interface{}{
		"hook_event_name": "UserPromptSubmit",
		"session_id":      "s-sub",
		"cwd":             "/tmp/work",
		"user_prompt":     "子任务",
	}, now)
	entry := applyTestClaudeHook(t, markersDir, map[string]interface{}{
		"hook_event_name": "PostToolUseFailure",
		"session_id":      "s-sub",
		"cwd":             "/tmp/work",
	}, now.Add(time.Second))
	if entry.State != apitypes.StateWorking {
		t.Fatalf("PostToolUseFailure state=%s want working", entry.State)
	}
	entry = applyTestClaudeHook(t, markersDir, map[string]interface{}{
		"hook_event_name": "SubagentStop",
		"session_id":      "s-sub",
		"cwd":             "/tmp/work",
	}, now.Add(2*time.Second))
	if entry.State != apitypes.StateDone {
		t.Fatalf("SubagentStop state=%s want done", entry.State)
	}
	applyTestClaudeHook(t, markersDir, map[string]interface{}{
		"hook_event_name": "UserPromptSubmit",
		"session_id":      "s-sub-cancel",
		"cwd":             "/tmp/work",
		"user_prompt":     "取消子任务",
	}, now)
	entry = applyTestClaudeHook(t, markersDir, map[string]interface{}{
		"hook_event_name": "SubagentStop",
		"session_id":      "s-sub-cancel",
		"cwd":             "/tmp/work",
		"reason":          "user_cancel",
	}, now.Add(time.Second))
	if entry.State != apitypes.StateIdle {
		t.Fatalf("cancel SubagentStop state=%s want idle", entry.State)
	}
}

func TestClaudeStopNeverShowsStoppedLabel(t *testing.T) {
	markersDir := t.TempDir()
	entry := applyTestClaudeHook(t, markersDir, map[string]interface{}{
		"hook_event_name": "Stop",
		"session_id":      "s2",
		"cwd":             "/tmp/work",
	}, time.Now().UTC())
	if entry.State != apitypes.StateDone {
		t.Fatalf("state=%s", entry.State)
	}
	if entry.Message == "stopped" || entry.Message == "停止" {
		t.Fatalf("message should not be stopped label, got %q", entry.Message)
	}
}

func TestClaudeHookEventFromMapCamelCase(t *testing.T) {
	ev, ok := NormalizeHookPayload("claude", "", map[string]interface{}{
		"hookEventName": "UserPromptSubmit",
		"sessionId":     "s3",
		"cwd":           "/tmp/proj",
		"userPrompt":    "修登录超时",
	}, 999)
	if !ok || ev.Kind != EventTurnStart || ev.SessionID != "s3" {
		t.Fatalf("ev=%+v", ev)
	}
	if ev.PromptText != "修登录超时" {
		t.Fatalf("PromptText=%q", ev.PromptText)
	}
}

func TestClaudeTranscriptFallback(t *testing.T) {
	dir := t.TempDir()
	tr := filepath.Join(dir, "t.jsonl")
	content := `{"type":"last-prompt","lastPrompt":"编译一份release的apk","sessionId":"s4"}` + "\n"
	if err := os.WriteFile(tr, []byte(content), 0o600); err != nil {
		t.Fatal(err)
	}
	entry := applyTestClaudeHook(t, filepath.Join(dir, "markers"), map[string]interface{}{
		"hook_event_name": "UserPromptSubmit",
		"session_id":      "s4",
		"cwd":             "/tmp/work",
		"transcript_path": tr,
	}, time.Now().UTC())
	if entry.Message != "编译一份release的apk" {
		t.Fatalf("message=%q", entry.Message)
	}
}

func TestCodexUserMessageSummary(t *testing.T) {
	dir := t.TempDir()
	path := filepath.Join(dir, "rollout-sess-summary.jsonl")
	now := time.Now().UTC().Format(time.RFC3339)
	content := `{"timestamp":"` + now + `","type":"event_msg","payload":{"type":"user_message","message":"修登录超时问题\n细节"}}` + "\n" +
		`{"timestamp":"` + now + `","type":"event_msg","payload":{"type":"task_complete"}}` + "\n"
	if err := os.WriteFile(path, []byte(content), 0o600); err != nil {
		t.Fatal(err)
	}
	sess, ok := parseCodexRollout(path)
	if !ok {
		t.Fatal("expected session")
	}
	if sess.State != apitypes.StateDone {
		t.Fatalf("state=%s want done", sess.State)
	}
	if sess.Message != "修登录超时问题" {
		t.Fatalf("message=%q want summary kept after complete", sess.Message)
	}
}

func TestScanCodexSubagentParentFold(t *testing.T) {
	root := t.TempDir()
	dir := filepath.Join(root, "2026", "07", "23")
	if err := os.MkdirAll(dir, 0o755); err != nil {
		t.Fatal(err)
	}
	now := time.Now().UTC().Format(time.RFC3339Nano)
	parentThread := "019f8cc0-34a8-7252-b989-90affb71e894"
	parentStem := "2026-07-23T10-13-54-" + parentThread
	childWorkingStem := "2026-07-23T10-51-52-019f8ce2-f7db-7443-86bc-80ba2b96cbd9"
	childDoneStem := "2026-07-23T10-52-16-019f8ce3-5487-74e1-b744-bafac1fc1a39"
	orphanStem := "2026-07-23T11-00-00-019f9aaa-bbbb-cccc-dddd-eeeeeeeeeeee"

	// Root: idle-ish complete, parent meta id = parentThread.
	writeRollout(t, dir, "rollout-"+parentStem+".jsonl",
		`{"timestamp":"`+now+`","type":"session_meta","payload":{"id":"`+parentThread+`","session_id":"`+parentThread+`","thread_source":"user","cwd":"/tmp/main-proj","source":"cli"}}`+"\n"+
			`{"timestamp":"`+now+`","type":"event_msg","payload":{"type":"user_message","message":"主任务"}}`+"\n"+
			`{"timestamp":"`+now+`","type":"event_msg","payload":{"type":"task_complete"}}`+"\n",
	)
	// Child working + nickname.
	writeRollout(t, dir, "rollout-"+childWorkingStem+".jsonl",
		`{"timestamp":"`+now+`","type":"session_meta","payload":{"id":"019f8ce2-f7db-7443-86bc-80ba2b96cbd9","session_id":"`+parentThread+`","thread_source":"subagent","parent_thread_id":"`+parentThread+`","forked_from_id":"`+parentThread+`","agent_nickname":"Raman","agent_path":"/root/fix_island_races","source":{"subagent":{"thread_spawn":{"parent_thread_id":"`+parentThread+`","agent_nickname":"Raman","agent_path":"/root/fix_island_races"}}}}}`+"\n"+
			`{"timestamp":"`+now+`","type":"event_msg","payload":{"type":"task_started"}}`+"\n"+
			`{"timestamp":"`+now+`","type":"response_item","payload":{"type":"custom_tool_call","name":"shell"}}`+"\n",
	)
	// Child done.
	writeRollout(t, dir, "rollout-"+childDoneStem+".jsonl",
		`{"timestamp":"`+now+`","type":"session_meta","payload":{"id":"019f8ce3-5487-74e1-b744-bafac1fc1a39","session_id":"`+parentThread+`","thread_source":"subagent","parent_thread_id":"`+parentThread+`","agent_nickname":"James","agent_path":"/root/fix_window"}}`+"\n"+
			`{"timestamp":"`+now+`","type":"event_msg","payload":{"type":"task_complete"}}`+"\n",
	)
	// Orphan subagent: parent file absent — must not appear as root.
	writeRollout(t, dir, "rollout-"+orphanStem+".jsonl",
		`{"timestamp":"`+now+`","type":"session_meta","payload":{"id":"019f9aaa-bbbb-cccc-dddd-eeeeeeeeeeee","session_id":"missing-parent","thread_source":"subagent","parent_thread_id":"missing-parent-thread","agent_nickname":"Orphan"}}`+"\n"+
			`{"timestamp":"`+now+`","type":"event_msg","payload":{"type":"task_started"}}`+"\n",
	)

	sessions, err := ScanCodex(root)
	if err != nil {
		t.Fatal(err)
	}
	if len(sessions) != 4 {
		t.Fatalf("want 4 sessions (1 root + 2 children + 1 orphan), got %d", len(sessions))
	}

	var roots, children []apitypes.Session
	for _, s := range sessions {
		if s.ParentSessionID == "" {
			roots = append(roots, s)
		} else {
			children = append(children, s)
		}
	}
	if len(roots) != 1 {
		t.Fatalf("want 1 root, got %d: %+v", len(roots), roots)
	}
	if roots[0].SessionID != parentStem {
		t.Fatalf("root id=%s want %s", roots[0].SessionID, parentStem)
	}
	if roots[0].State != apitypes.StateWorking {
		t.Fatalf("folded root state=%s want working (from child)", roots[0].State)
	}
	if len(children) != 3 {
		t.Fatalf("want 3 children, got %d", len(children))
	}

	byID := map[string]apitypes.Session{}
	for _, s := range sessions {
		byID[s.SessionID] = s
	}
	cw := byID[childWorkingStem]
	if cw.ParentSessionID != parentStem {
		t.Fatalf("working child parent=%q want %q", cw.ParentSessionID, parentStem)
	}
	if cw.State != apitypes.StateWorking {
		t.Fatalf("working child state=%s", cw.State)
	}
	if cw.DisplayName != "Raman" {
		t.Fatalf("working child display=%q want Raman", cw.DisplayName)
	}
	cd := byID[childDoneStem]
	if cd.ParentSessionID != parentStem {
		t.Fatalf("done child parent=%q want %q", cd.ParentSessionID, parentStem)
	}
	if cd.State != apitypes.StateDone {
		t.Fatalf("done child should keep own state, got %s", cd.State)
	}
	orphan := byID[orphanStem]
	if orphan.ParentSessionID == "" {
		t.Fatal("orphan subagent must not be root")
	}
	if orphan.ParentSessionID != "missing-parent-thread" {
		t.Fatalf("orphan parent fallback=%q", orphan.ParentSessionID)
	}
}

func TestScanCodexLegacyWithoutMetaStaysRoot(t *testing.T) {
	root := t.TempDir()
	dir := filepath.Join(root, "2026", "07", "18")
	if err := os.MkdirAll(dir, 0o755); err != nil {
		t.Fatal(err)
	}
	now := time.Now().UTC().Format(time.RFC3339Nano)
	writeRollout(t, dir, "rollout-legacy-no-meta.jsonl",
		`{"timestamp":"`+now+`","type":"event_msg","payload":{"type":"task_started"}}`+"\n"+
			`{"timestamp":"`+now+`","type":"turn_context","payload":{"cwd":"/tmp/legacy"}}`+"\n",
	)
	sessions, err := ScanCodex(root)
	if err != nil {
		t.Fatal(err)
	}
	if len(sessions) != 1 {
		t.Fatalf("got %d", len(sessions))
	}
	if sessions[0].ParentSessionID != "" {
		t.Fatalf("legacy session should be root, parent=%q", sessions[0].ParentSessionID)
	}
	if sessions[0].State != apitypes.StateWorking {
		t.Fatalf("state=%s", sessions[0].State)
	}
}

func TestScanCodexBackgroundEventKeepsLongCommandWorking(t *testing.T) {
	root := t.TempDir()
	dir := filepath.Join(root, "2026", "07", "18")
	if err := os.MkdirAll(dir, 0o755); err != nil {
		t.Fatal(err)
	}
	started := time.Now().UTC().Add(-8 * time.Minute).Format(time.RFC3339Nano)
	recent := time.Now().UTC().Add(-10 * time.Second).Format(time.RFC3339Nano)
	writeRollout(t, dir, "rollout-long-cmd.jsonl",
		`{"timestamp":"`+started+`","type":"event_msg","payload":{"type":"task_started"}}`+"\n"+
			`{"timestamp":"`+started+`","type":"turn_context","payload":{"cwd":"/tmp/long-cmd"}}`+"\n"+
			`{"timestamp":"`+recent+`","type":"event_msg","payload":{"type":"exec_command_output_delta"}}`+"\n",
	)
	sessions, err := ScanCodex(root)
	if err != nil {
		t.Fatal(err)
	}
	if len(sessions) != 1 || sessions[0].State != apitypes.StateWorking {
		t.Fatalf("expected long streaming command to stay working, got %+v", sessions)
	}
}
