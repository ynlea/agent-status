package monitor

import (
	"context"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/ynlea/agent-status/pkg/apitypes"
)

func TestCodexFileSourceUpdatesMultipleSessionsIndependently(t *testing.T) {
	root := t.TempDir()
	p1 := writeWatcherRollout(t, root, "rollout-session-one.jsonl", `{"type":"event_msg","payload":{"type":"user_message"}}`+"\n")
	p2 := writeWatcherRollout(t, root, "rollout-session-two.jsonl", `{"type":"event_msg","payload":{"type":"user_message"}}`+"\n")

	source := NewCodexFileSource(root, nil, CodexFileWatchOptions{})
	source.reloadFile(p1)
	source.reloadFile(p2)
	assertWatcherStates(t, source.Snapshot(), map[string]apitypes.SessionState{
		"session-one": apitypes.StateWorking,
		"session-two": apitypes.StateWorking,
	})

	appendWatcherLine(t, p1, `{"type":"event_msg","payload":{"type":"task_complete"}}`+"\n")
	source.updateFile(p1)
	assertWatcherStates(t, source.Snapshot(), map[string]apitypes.SessionState{
		"session-one": apitypes.StateDone,
		"session-two": apitypes.StateWorking,
	})
}

func TestCodexFileSourceKeepsPartialLineUntilComplete(t *testing.T) {
	root := t.TempDir()
	path := writeWatcherRollout(t, root, "rollout-session-partial.jsonl", `{"type":"event_msg","payload":{"type":"user_message"}}`)
	source := NewCodexFileSource(root, nil, CodexFileWatchOptions{})
	source.reloadFile(path)
	if got := source.Snapshot(); len(got) != 0 {
		t.Fatalf("partial JSONL line should not be parsed: %v", got)
	}

	appendWatcherLine(t, path, "\n")
	source.updateFile(path)
	assertWatcherStates(t, source.Snapshot(), map[string]apitypes.SessionState{
		"session-partial": apitypes.StateWorking,
	})
}

func TestCodexFileSourceRescanReconcilesWithoutFullReread(t *testing.T) {
	root := t.TempDir()
	path := writeWatcherRollout(t, root, "rollout-session-light.jsonl", `{"type":"event_msg","payload":{"type":"user_message"}}`+"\n")
	source := NewCodexFileSource(root, nil, CodexFileWatchOptions{})
	source.reloadFile(path)

	source.mu.RLock()
	offsetBefore := source.files[path].offset
	source.mu.RUnlock()
	if offsetBefore == 0 {
		t.Fatal("expected non-zero offset after initial load")
	}

	if err := source.rescan(); err != nil {
		t.Fatal(err)
	}
	source.mu.RLock()
	offsetAfter := source.files[path].offset
	source.mu.RUnlock()
	if offsetAfter != offsetBefore {
		t.Fatalf("unchanged file should keep offset: before=%d after=%d", offsetBefore, offsetAfter)
	}
	assertWatcherStates(t, source.Snapshot(), map[string]apitypes.SessionState{
		"session-light": apitypes.StateWorking,
	})

	appendWatcherLine(t, path, `{"type":"event_msg","payload":{"type":"task_complete"}}`+"\n")
	if err := source.rescan(); err != nil {
		t.Fatal(err)
	}
	assertWatcherStates(t, source.Snapshot(), map[string]apitypes.SessionState{
		"session-light": apitypes.StateDone,
	})
	source.mu.RLock()
	offsetGrew := source.files[path].offset
	source.mu.RUnlock()
	if offsetGrew <= offsetBefore {
		t.Fatalf("appended content should advance offset: before=%d after=%d", offsetBefore, offsetGrew)
	}
}

func TestCodexFileSourceWatchesNewDirectoriesAndFiles(t *testing.T) {
	root := t.TempDir()
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	source := NewCodexFileSource(root, nil, CodexFileWatchOptions{RescanInterval: time.Hour})
	if err := source.Start(ctx); err != nil {
		t.Fatal(err)
	}
	defer source.Stop()

	dir := filepath.Join(root, "2026", "07", "18")
	if err := os.MkdirAll(dir, 0o755); err != nil {
		t.Fatal(err)
	}
	writeWatcherRollout(t, dir, "rollout-session-a.jsonl", `{"type":"event_msg","payload":{"type":"user_message"}}`+"\n")
	writeWatcherRollout(t, dir, "rollout-session-b.jsonl", `{"type":"event_msg","payload":{"type":"task_complete"}}`+"\n")

	deadline := time.Now().Add(2 * time.Second)
	for time.Now().Before(deadline) {
		got := source.Snapshot()
		if len(got) == 2 {
			assertWatcherStates(t, got, map[string]apitypes.SessionState{
				"session-a": apitypes.StateWorking,
				"session-b": apitypes.StateDone,
			})
			return
		}
		time.Sleep(20 * time.Millisecond)
	}
	t.Fatalf("new rollout files were not observed: %v", source.Snapshot())
}

func writeWatcherRollout(t *testing.T, dir, name, content string) string {
	t.Helper()
	path := filepath.Join(dir, name)
	if err := os.WriteFile(path, []byte(content), 0o644); err != nil {
		t.Fatal(err)
	}
	return path
}

func appendWatcherLine(t *testing.T, path, content string) {
	t.Helper()
	f, err := os.OpenFile(path, os.O_APPEND|os.O_WRONLY, 0)
	if err != nil {
		t.Fatal(err)
	}
	defer f.Close()
	if _, err := f.WriteString(content); err != nil {
		t.Fatal(err)
	}
}

func assertWatcherStates(t *testing.T, sessions []apitypes.Session, want map[string]apitypes.SessionState) {
	t.Helper()
	got := make(map[string]apitypes.SessionState, len(sessions))
	for _, session := range sessions {
		got[session.SessionID] = session.State
	}
	if len(got) != len(want) {
		t.Fatalf("session count=%d want=%d sessions=%v", len(got), len(want), sessions)
	}
	for id, state := range want {
		if got[id] != state {
			t.Fatalf("session %s state=%s want=%s", id, got[id], state)
		}
	}
}

func TestCodexFileSourceSnapshotFoldsSubagentParent(t *testing.T) {
	root := t.TempDir()
	now := time.Now().UTC().Format(time.RFC3339Nano)
	parentThread := "019f8cc0-34a8-7252-b989-90affb71e894"
	parentStem := "2026-07-23T10-13-54-" + parentThread
	childStem := "2026-07-23T10-51-52-019f8ce2-f7db-7443-86bc-80ba2b96cbd9"
	writeWatcherRollout(t, root, "rollout-"+parentStem+".jsonl",
		`{"timestamp":"`+now+`","type":"session_meta","payload":{"id":"`+parentThread+`","session_id":"`+parentThread+`","thread_source":"user","cwd":"/tmp/main"}}`+"\n"+
			`{"timestamp":"`+now+`","type":"event_msg","payload":{"type":"task_complete"}}`+"\n",
	)
	writeWatcherRollout(t, root, "rollout-"+childStem+".jsonl",
		`{"timestamp":"`+now+`","type":"session_meta","payload":{"id":"019f8ce2-f7db-7443-86bc-80ba2b96cbd9","session_id":"`+parentThread+`","thread_source":"subagent","parent_thread_id":"`+parentThread+`","agent_nickname":"Raman"}}`+"\n"+
			`{"timestamp":"`+now+`","type":"event_msg","payload":{"type":"task_started"}}`+"\n",
	)
	source := NewCodexFileSource(root, nil, CodexFileWatchOptions{RescanInterval: time.Hour})
	if err := source.rescan(); err != nil {
		t.Fatal(err)
	}
	sessions := source.Snapshot()
	if len(sessions) != 2 {
		t.Fatalf("want 2 sessions, got %d: %+v", len(sessions), sessions)
	}
	byID := map[string]apitypes.Session{}
	for _, s := range sessions {
		byID[s.SessionID] = s
	}
	rootSess := byID[parentStem]
	if rootSess.SessionID == "" {
		t.Fatalf("missing root %s in %+v", parentStem, sessions)
	}
	if rootSess.ParentSessionID != "" {
		t.Fatalf("root parent=%q", rootSess.ParentSessionID)
	}
	if rootSess.State != apitypes.StateWorking {
		t.Fatalf("folded root state=%s want working", rootSess.State)
	}
	child := byID[childStem]
	if child.ParentSessionID != parentStem {
		t.Fatalf("child parent=%q want %q", child.ParentSessionID, parentStem)
	}
	if child.DisplayName != "Raman" {
		t.Fatalf("child display=%q", child.DisplayName)
	}
}

func TestCodexFileSourceNotifiesOnAssistantDetail(t *testing.T) {
	root := t.TempDir()
	path := writeWatcherRollout(t, root, "rollout-session-detail.jsonl", `{"type":"event_msg","payload":{"type":"task_started"}}`+"\n")
	source := NewCodexFileSource(root, nil, CodexFileWatchOptions{RescanInterval: time.Hour})
	if err := source.rescan(); err != nil {
		t.Fatal(err)
	}
	// Drain any startup notify.
	select {
	case <-source.Changes():
	default:
	}

	appendWatcherLine(t, path, `{"type":"response_item","payload":{"type":"message","role":"assistant","content":[{"type":"output_text","text":"hello detail"}]}}`+"\n")
	source.updateFile(path)

	select {
	case <-source.Changes():
		// expected
	case <-time.After(time.Second):
		t.Fatal("expected change notify when last assistant message updates")
	}
	sessions := source.Snapshot()
	if len(sessions) != 1 || sessions[0].LastAssistantMessage == "" {
		t.Fatalf("sessions=%+v", sessions)
	}
	if sessions[0].LastAssistantMessage != "hello detail" {
		t.Fatalf("last=%q", sessions[0].LastAssistantMessage)
	}
}

func TestCodexFileSourceMultiRootSkipsColdAndHeadTailLargeActive(t *testing.T) {
	nativeRoot := t.TempDir()
	orcaRoot := t.TempDir()
	now := time.Now().UTC().Format(time.RFC3339Nano)

	// 1. 超过 24 小时的冷文件在扫描与监听校准阶段均直接跳过，不加入内存映射。
	coldPath := writeWatcherRollout(t, orcaRoot, "rollout-cold-old.jsonl",
		`{"timestamp":"2026-01-01T00:00:00Z","type":"event_msg","payload":{"type":"task_complete"}}`+"\n")
	coldTime := time.Now().Add(-48 * time.Hour)
	if err := os.Chtimes(coldPath, coldTime, coldTime); err != nil {
		t.Fatal(err)
	}

	// 2. 大于 512KB 的活跃日志走头部元信息 + 尾部事件窗读取，并保持精确字节偏移支持后续增量追加。
	var big strings.Builder
	big.WriteString(`{"timestamp":"` + now + `","type":"session_meta","payload":{"id":"big-thread-1","cwd":"/work/big-repo"}}` + "\n")
	filler := `{"timestamp":"` + now + `","type":"response_item","payload":{"type":"reasoning","text":"` + strings.Repeat("x", 1024) + `"}}` + "\n"
	for big.Len() < 650*1024 {
		big.WriteString(filler)
	}
	big.WriteString(`{"timestamp":"` + now + `","type":"event_msg","payload":{"type":"task_started"}}` + "\n")
	big.WriteString(`{"timestamp":"` + now + `","type":"response_item","payload":{"type":"message","role":"assistant","content":[{"type":"output_text","text":"working on big"}]}}` + "\n")
	bigPath := writeWatcherRollout(t, nativeRoot, "rollout-big-active.jsonl", big.String())

	// 3. 第二个根目录（模拟 Orca 托管 Codex 目录）同样纳入多根增量监听。
	orcaActive := writeWatcherRollout(t, orcaRoot, "rollout-orca-active.jsonl",
		`{"timestamp":"`+now+`","type":"session_meta","payload":{"id":"orca-thread-1","cwd":"/work/orca-repo"}}`+"\n"+
			`{"timestamp":"`+now+`","type":"event_msg","payload":{"type":"user_message","message":"检查状态"}}`+"\n")

	source := NewCodexFileSourceMulti([]string{nativeRoot, orcaRoot}, nil, CodexFileWatchOptions{RescanInterval: time.Hour})
	if err := source.rescan(); err != nil {
		t.Fatal(err)
	}

	source.mu.RLock()
	_, coldTracked := source.files[coldPath]
	bigOffset := int64(0)
	if bf := source.files[bigPath]; bf != nil {
		bigOffset = bf.offset
	}
	source.mu.RUnlock()
	if coldTracked {
		t.Fatalf("cold (>24h) rollout must be skipped without tracking in memory")
	}
	if bigOffset != int64(big.Len()) {
		t.Fatalf("head+tail offset=%d want exact file len=%d", bigOffset, big.Len())
	}

	byID := map[string]apitypes.Session{}
	for _, s := range source.Snapshot() {
		byID[s.SessionID] = s
	}
	if len(byID) != 2 {
		t.Fatalf("want 2 active sessions across both roots, got %d: %+v", len(byID), byID)
	}
	if byID["big-active"].DisplayName != "big-repo" || byID["big-active"].State != apitypes.StateWorking || byID["big-active"].LastAssistantMessage != "working on big" {
		t.Fatalf("big-active unexpected: %+v", byID["big-active"])
	}
	if byID["orca-active"].DisplayName != "orca-repo" || byID["orca-active"].State != apitypes.StateWorking {
		t.Fatalf("orca-active unexpected: %+v", byID["orca-active"])
	}

	// 追加新行后仅增量推进偏移，无需全量重读即可切换到 done。
	appendWatcherLine(t, bigPath, `{"timestamp":"`+now+`","type":"event_msg","payload":{"type":"task_complete"}}`+"\n")
	appendWatcherLine(t, orcaActive, `{"timestamp":"`+now+`","type":"event_msg","payload":{"type":"task_complete"}}`+"\n")
	source.updateFile(bigPath)
	source.updateFile(orcaActive)

	assertWatcherStates(t, source.Snapshot(), map[string]apitypes.SessionState{
		"big-active":  apitypes.StateDone,
		"orca-active": apitypes.StateDone,
	})
}
