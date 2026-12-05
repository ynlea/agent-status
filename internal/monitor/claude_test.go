package monitor

import (
	"testing"
	"time"
)

func TestHookEngineAgentOverride(t *testing.T) {
	markersDir := t.TempDir()
	ev, ok := NormalizeHookPayload("dsh", "", map[string]interface{}{
		"hook_event_name": "UserPromptSubmit",
		"session_id":      "dsh-s1",
		"cwd":             "/tmp/work",
		"user_prompt":     "hi",
	}, 1234)
	if !ok {
		t.Fatal("expected normalized event")
	}
	entry, err := ApplyNormalizedHookToMarkers(markersDir, ev, time.Now().UTC())
	if err != nil {
		t.Fatal(err)
	}
	if entry.Agent != "dsh" || entry.Source != "dsh-hook" {
		t.Fatalf("agent=%q source=%q want dsh/dsh-hook", entry.Agent, entry.Source)
	}
}

func TestHookEngineAgentDefaultsToClaude(t *testing.T) {
	markersDir := t.TempDir()
	ev, ok := NormalizeHookPayload("", "", map[string]interface{}{
		"hook_event_name": "UserPromptSubmit",
		"session_id":      "s1",
		"cwd":             "/tmp/work",
		"user_prompt":     "hi",
	}, 1234)
	if !ok {
		t.Fatal("expected normalized event")
	}
	entry, err := ApplyNormalizedHookToMarkers(markersDir, ev, time.Now().UTC())
	if err != nil {
		t.Fatal(err)
	}
	if entry.Agent != "claude" || entry.Source != "claude-hook" {
		t.Fatalf("agent=%q source=%q want claude/claude-hook", entry.Agent, entry.Source)
	}
}
