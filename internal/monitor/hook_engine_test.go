package monitor

import (
	"bytes"
	"strings"
	"testing"
	"time"

	"github.com/ynlea/agent-status/pkg/apitypes"
)

func TestMarkersAtomicWriteReadDedupeAndPrune(t *testing.T) {
	nativeDir := t.TempDir()
	wslDir := t.TempDir()
	now := time.Now().UTC()

	if _, err := WriteMarkerAtomic(nativeDir, MarkerEntry{
		Agent:           "claude",
		SessionID:       "sess/with:special chars",
		DisplayName:     "proj",
		State:           apitypes.StateConfirm,
		AttentionReason: "等待命令审批",
		PID:             1001,
		UpdatedAt:       now.Add(-2 * time.Minute),
	}); err != nil {
		t.Fatal(err)
	}
	// Newer WSL marker for same session wins during ReadAllMarkers dedupe.
	if _, err := WriteMarkerAtomic(wslDir, MarkerEntry{
		Agent:       "claude",
		SessionID:   "sess/with:special chars",
		DisplayName: "proj",
		State:       apitypes.StateWorking,
		PID:         2002,
		UpdatedAt:   now.Add(-time.Minute),
	}); err != nil {
		t.Fatal(err)
	}
	// Ancient marker to prune.
	if _, err := WriteMarkerAtomic(nativeDir, MarkerEntry{
		Agent:     "gemini",
		SessionID: "old-sess",
		State:     apitypes.StateIdle,
		UpdatedAt: now.Add(-48 * time.Hour),
	}); err != nil {
		t.Fatal(err)
	}

	all := ReadAllMarkers([]MarkerRoot{
		{Dir: nativeDir, CrossBoundary: false},
		{Dir: wslDir, CrossBoundary: true},
	})
	byKey := map[string]MarkerEntry{}
	for _, m := range all {
		byKey[m.Agent+"|"+m.SessionID] = m
	}
	got := byKey["claude|sess/with:special chars"]
	if got.State != apitypes.StateWorking || !got.CrossBoundary || got.AttentionReason != "" {
		t.Fatalf("expected newer cross-boundary working marker without attention_reason, got %+v", got)
	}

	removed := PruneStaleMarkers(nativeDir, 24*time.Hour, now)
	if removed != 1 {
		t.Fatalf("pruned=%d want 1", removed)
	}
	if _, ok := ReadMarker(nativeDir, "gemini", "old-sess"); ok {
		t.Fatal("expected old-sess pruned")
	}
}

func TestHookEngineAllDialectsAndSafetyContracts(t *testing.T) {
	markersDir := t.TempDir()

	cases := []struct {
		name           string
		agent          string
		explicitEvent  string
		stdin          string
		wantState      apitypes.SessionState
		wantReason     string
		wantStdout     string
		wantParentSess string
	}{
		{
			name:       "gemini BeforeAgent -> working",
			agent:      "gemini",
			stdin:      `{"hook_event_name":"BeforeAgent","session_id":"gem-1","cwd":"/work/app","prompt":"重构模块"}`,
			wantState:  apitypes.StateWorking,
			wantStdout: "",
		},
		{
			name:       "gemini ToolPermission notification -> confirm",
			agent:      "gemini",
			stdin:      `{"hook_event_name":"Notification","session_id":"gem-1","notification_type":"ToolPermission","tool_name":"shell"}`,
			wantState:  apitypes.StateConfirm,
			wantReason: "等待命令审批",
		},
		{
			name:       "gemini AfterAgent -> done",
			agent:      "gemini",
			stdin:      `{"hook_event_name":"AfterAgent","session_id":"gem-1"}`,
			wantState:  apitypes.StateDone,
		},
		{
			name:       "copilot userPromptSubmitted -> working",
			agent:      "copilot",
			stdin:      `{"event":"userPromptSubmitted","sessionId":"cop-1","cwd":"/work/cop","prompt":"fix bug"}`,
			wantState:  apitypes.StateWorking,
		},
		{
			name:       "copilot notification approval -> confirm",
			agent:      "copilot",
			stdin:      `{"event":"notification","sessionId":"cop-1","message":"Waiting for approval"}`,
			wantState:  apitypes.StateConfirm,
			wantReason: "等待权限审批",
		},
		{
			name:       "copilot agentStop -> done",
			agent:      "copilot",
			stdin:      `{"event":"agentStop","sessionId":"cop-1"}`,
			wantState:  apitypes.StateDone,
		},
		{
			name:       "antigravity PreInvocation -> working + required {} stdout",
			agent:      "antigravity",
			stdin:      `{"event":"PreInvocation","conversation_id":"agy-1","cwd":"/work/agy"}`,
			wantState:  apitypes.StateWorking,
			wantStdout: "{}\n",
		},
		{
			name:       "antigravity Stop -> done + required {} stdout",
			agent:      "antigravity",
			stdin:      `{"event":"Stop","conversation_id":"agy-1"}`,
			wantState:  apitypes.StateDone,
			wantStdout: "{}\n",
		},
		{
			name:       "kiro userPromptSubmit -> working",
			agent:      "kiro",
			stdin:      `{"event":"userPromptSubmit","session_id":"kiro-1","cwd":"/work/kiro"}`,
			wantState:  apitypes.StateWorking,
		},
		{
			name:       "kiro stop -> done",
			agent:      "kiro",
			stdin:      `{"event":"stop","session_id":"kiro-1"}`,
			wantState:  apitypes.StateDone,
		},
		{
			name:          "goose explicit --event PostResponse -> done",
			agent:         "goose",
			explicitEvent: "PostResponse",
			stdin:         `{"session_id":"goose-1","cwd":"/work/goose"}`,
			wantState:     apitypes.StateDone,
		},
		{
			name:           "claude SubagentStop isolates child from root",
			agent:          "claude",
			stdin:          `{"hook_event_name":"SubagentStop","session_id":"root-claude","agent_id":"sub-agent-9","cwd":"/work/app"}`,
			wantState:      apitypes.StateDone,
			wantParentSess: "root-claude",
		},
	}

	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			var stdout bytes.Buffer
			entry, err := ProcessHookCommand(tc.agent, tc.explicitEvent, markersDir, strings.NewReader(tc.stdin), &stdout, 7777)
			if err != nil {
				t.Fatalf("ProcessHookCommand err: %v", err)
			}
			if stdout.String() != tc.wantStdout {
				t.Fatalf("stdout=%q want %q", stdout.String(), tc.wantStdout)
			}
			if entry.State != tc.wantState {
				t.Fatalf("state=%s want %s", entry.State, tc.wantState)
			}
			if tc.wantReason != "" && entry.AttentionReason != tc.wantReason {
				t.Fatalf("attention_reason=%q want %q", entry.AttentionReason, tc.wantReason)
			}
			if tc.wantParentSess != "" && entry.ParentSessionID != tc.wantParentSess {
				t.Fatalf("parent_session_id=%q want %q", entry.ParentSessionID, tc.wantParentSess)
			}
			if entry.Confidence != apitypes.ConfidenceExact {
				t.Fatalf("confidence=%q want exact", entry.Confidence)
			}
		})
	}

	// Fail-open contract: malformed JSON on antigravity still writes `{}\n` and does not error.
	var badOut bytes.Buffer
	if _, err := ProcessHookCommand("antigravity", "", markersDir, strings.NewReader("{bad json"), &badOut, 0); err != nil {
		t.Fatalf("expected fail-open nil err, got %v", err)
	}
	if badOut.String() != "{}\n" {
		t.Fatalf("antigravity fail-open stdout=%q want {}", badOut.String())
	}
}

func TestWalkOwnerPIDSkipsShellWrappersAndMatchProcessAgentOrdering(t *testing.T) {
	// Simulated process tree: hook(500) -> sh(400) -> bash(300) -> claude(200) -> systemd(1)
	tree := map[int]struct {
		ppid int
		comm string
	}{
		400: {ppid: 300, comm: "sh"},
		300: {ppid: 200, comm: "bash"},
		200: {ppid: 1, comm: "claude"},
	}
	got := walkOwnerPID(400, "claude", func(pid int) (int, string, bool) {
		n, ok := tree[pid]
		return n.ppid, n.comm, ok
	})
	if got != 200 {
		t.Fatalf("ownerPID=%d want 200 (claude)", got)
	}

	// Simulated Windows Antigravity tree: hook -> cmd.exe(12504) -> language_server.exe(24040) -> Antigravity.exe(14004)
	winTree := map[int]struct {
		ppid int
		comm string
	}{
		12504: {ppid: 24040, comm: `C:\Windows\System32\cmd.exe`},
		24040: {ppid: 14004, comm: "language_server.exe"},
		14004: {ppid: 14232, comm: "Antigravity.exe"},
	}
	if gotWin := walkOwnerPID(12504, "antigravity", func(pid int) (int, string, bool) {
		n, ok := winTree[pid]
		return n.ppid, n.comm, ok
	}); gotWin != 14004 {
		t.Fatalf("windows antigravity ownerPID=%d want 14004", gotWin)
	}

	// If parent lookup stops after a shell wrapper with no non-shell ancestor, return 0 rather than dead cmd.exe PID.
	orphanShell := map[int]struct {
		ppid int
		comm string
	}{
		12504: {ppid: 99999, comm: "cmd.exe"},
	}
	if gotOrphan := walkOwnerPID(12504, "antigravity", func(pid int) (int, string, bool) {
		n, ok := orphanShell[pid]
		return n.ppid, n.comm, ok
	}); gotOrphan != 0 {
		t.Fatalf("orphan cmd.exe ownerPID=%d want 0", gotOrphan)
	}

	// If startPID is already dead/missing from the Windows/Unix process snapshot, return 0 rather than falling back to dead startPID.
	emptySnap := map[int]struct {
		ppid int
		comm string
	}{
		14004: {ppid: 1, comm: "Antigravity.exe"},
	}
	if gotMissing := walkOwnerPID(54321, "antigravity", func(pid int) (int, string, bool) {
		n, ok := emptySnap[pid]
		return n.ppid, n.comm, ok
	}); gotMissing != 0 {
		t.Fatalf("missing/dead startPID ownerPID=%d want 0", gotMissing)
	}
	if gotInit := walkOwnerPID(1, "claude", func(int) (int, string, bool) { return 0, "systemd", true }); gotInit != 0 {
		t.Fatalf("startPID=1 ownerPID=%d want 0", gotInit)
	}

	// Strict process matcher ordering: omp BEFORE pi, omo BEFORE opencode.
	if slug := MatchProcessAgent("node", "/usr/local/bin/omp --session abc"); slug != "omp" {
		t.Fatalf("omp matched %q want omp", slug)
	}
	if slug := MatchProcessAgent("node", "/usr/local/bin/pi --session abc"); slug != "pi" {
		t.Fatalf("pi matched %q want pi", slug)
	}
	if slug := MatchProcessAgent("node", "/usr/local/bin/oh-my-opencode run"); slug != "omo" {
		t.Fatalf("omo matched %q want omo", slug)
	}
	if slug := MatchProcessAgent("opencode", "/usr/local/bin/opencode"); slug != "opencode" {
		t.Fatalf("opencode matched %q want opencode", slug)
	}
}
