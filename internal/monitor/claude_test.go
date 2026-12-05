package monitor

import (
	"path/filepath"
	"testing"
)

// Hook bridges other than Claude Code (DeepSeek Harness) set ev.Agent so their
// sessions are not reported as claude sessions.
func TestClaudeHookAgentOverride(t *testing.T) {
	cs, err := LoadClaudeState(filepath.Join(t.TempDir(), "state.json"))
	if err != nil {
		t.Fatal(err)
	}
	sess, err := cs.ApplyHookEvent(HookEvent{
		HookEventName: "UserPromptSubmit",
		SessionID:     "dsh-s1",
		Cwd:           "/tmp/work",
		UserPrompt:    "hi",
		Agent:         "dsh",
	})
	if err != nil {
		t.Fatal(err)
	}
	if sess.Agent != "dsh" {
		t.Fatalf("agent=%q want dsh", sess.Agent)
	}
	if sess.Source != "dsh-hook" {
		t.Fatalf("source=%q want dsh-hook", sess.Source)
	}
}

func TestClaudeHookAgentDefaultsToClaude(t *testing.T) {
	cs, err := LoadClaudeState(filepath.Join(t.TempDir(), "state.json"))
	if err != nil {
		t.Fatal(err)
	}
	sess, err := cs.ApplyHookEvent(HookEvent{
		HookEventName: "UserPromptSubmit",
		SessionID:     "s1",
		Cwd:           "/tmp/work",
		UserPrompt:    "hi",
	})
	if err != nil {
		t.Fatal(err)
	}
	if sess.Agent != "claude" || sess.Source != "claude-hook" {
		t.Fatalf("agent=%q source=%q want claude/claude-hook", sess.Agent, sess.Source)
	}
}
