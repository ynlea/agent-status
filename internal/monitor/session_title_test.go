package monitor

import (
	"os"
	"path/filepath"
	"testing"
)

func TestChoosePreferredSessionTitle(t *testing.T) {
	// 英文自动标题 + 中文首句提问 -> 优先中文首句
	got := choosePreferredSessionTitle(
		"Checking Update Download Sources Number",
		"<USER_REQUEST>\n当前手机app的通知有办法合并成一条吗？\n</USER_REQUEST>\n<ADDITIONAL_METADATA>ignored</ADDITIONAL_METADATA>",
		40,
	)
	if got != "当前手机app的通知有办法合并成一条吗？" {
		t.Fatalf("expected Chinese user prompt, got %q", got)
	}

	// 中文自动标题已足够精炼 -> 保留自动标题
	got = choosePreferredSessionTitle("合并手机通知栏", "当前手机app的通知有办法合并成一条吗", 40)
	if got != "合并手机通知栏" {
		t.Fatalf("expected existing Chinese auto title, got %q", got)
	}

	// 纯英文对话 -> 保留英文自动标题
	got = choosePreferredSessionTitle("Fix Login Timeout", "Please help me fix login timeout issue", 40)
	if got != "Fix Login Timeout" {
		t.Fatalf("expected English auto title for English conversation, got %q", got)
	}
}

func TestAntigravityPrefersChineseUserPromptOverEnglishTitle(t *testing.T) {
	dir := t.TempDir()
	convDir := filepath.Join(dir, "brain", "conv-123", ".system_generated", "logs")
	if err := os.MkdirAll(convDir, 0o755); err != nil {
		t.Fatal(err)
	}
	tp := filepath.Join(convDir, "transcript.jsonl")
	content := `{"step_index":0,"type":"USER_INPUT","content":"<USER_REQUEST>\n帮我优化首页和会话展示\n</USER_REQUEST>"}
{"step_index":1,"type":"PLANNER_RESPONSE","created_at":"2026-12-07T14:00:00Z","model":"gemini-3-pro","input_tokens":1000,"output_tokens":200}
`
	if err := os.WriteFile(tp, []byte(content), 0o644); err != nil {
		t.Fatal(err)
	}

	events, _, err := ParseAntigravityUsageFileWithMeta(tp, 0, antigravitySessionMeta{
		Cwd:   "/home/user/projects/agent-status",
		Title: "Optimize Home And Session Views",
	})
	if err != nil {
		t.Fatalf("parse failed: %v", err)
	}
	if len(events) != 1 {
		t.Fatalf("expected 1 event, got %d", len(events))
	}
	if events[0].SessionTitle != "帮我优化首页和会话展示" {
		t.Fatalf("expected Chinese prompt title, got %q", events[0].SessionTitle)
	}
}

func TestClaudeAndCodexUsageExtractSessionTitle(t *testing.T) {
	dir := t.TempDir()

	claudePath := filepath.Join(dir, "sess-claude.jsonl")
	claudeJSONL := `{"type":"user","sessionId":"sess-claude","cwd":"/work/agent-status","message":{"role":"user","content":"排查夜间监测端离线原因"}}
{"type":"assistant","sessionId":"sess-claude","cwd":"/work/agent-status","timestamp":"2026-12-07T14:00:00Z","message":{"id":"m1","role":"assistant","model":"claude-sonnet-4","usage":{"input_tokens":100,"output_tokens":50}}}
`
	if err := os.WriteFile(claudePath, []byte(claudeJSONL), 0o644); err != nil {
		t.Fatal(err)
	}
	cEvents, _, err := ParseClaudeUsageFile(claudePath, 0)
	if err != nil {
		t.Fatalf("parse claude: %v", err)
	}
	if len(cEvents) != 1 || cEvents[0].SessionTitle != "排查夜间监测端离线原因" {
		t.Fatalf("unexpected claude title: %+v", cEvents)
	}

	codexPath := filepath.Join(dir, "rollout-2026-12-07T14-00-00-sess-codex.jsonl")
	codexJSONL := `{"timestamp":"2026-12-07T14:00:00Z","type":"session_meta","payload":{"id":"sess-codex","cwd":"/work/agent-status"}}
{"timestamp":"2026-12-07T14:00:01Z","type":"turn_context","payload":{"model":"gpt-5.4","cwd":"/work/agent-status"}}
{"timestamp":"2026-12-07T14:00:02Z","type":"event_msg","payload":{"type":"user_message","message":"重构通知栏状态徽标"}}
{"timestamp":"2026-12-07T14:00:05Z","type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":500,"cached_input_tokens":100,"output_tokens":80,"reasoning_output_tokens":20}}}}
`
	if err := os.WriteFile(codexPath, []byte(codexJSONL), 0o644); err != nil {
		t.Fatal(err)
	}
	xEvents, _, _, _, err := ParseCodexUsageFile(codexPath, 0, "gpt-5.4", codexTotalBaseline{}, 0)
	if err != nil {
		t.Fatalf("parse codex: %v", err)
	}
	if len(xEvents) != 1 || xEvents[0].SessionTitle != "重构通知栏状态徽标" {
		t.Fatalf("unexpected codex title: %+v", xEvents)
	}
}
