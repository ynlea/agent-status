package monitor

import (
	"encoding/json"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"strings"
	"time"

	"github.com/ynlea/agent-status/pkg/apitypes"
)

// CanonicalEventKind is the unified 9-event lifecycle vocabulary shared by all hook/plugin adapters.
type CanonicalEventKind string

const (
	EventSessionStart    CanonicalEventKind = "session_start"
	EventTurnStart       CanonicalEventKind = "turn_start"
	EventToolStart       CanonicalEventKind = "tool_start"
	EventToolEnd         CanonicalEventKind = "tool_end"
	EventToolFail        CanonicalEventKind = "tool_fail"
	EventConfirmNeeded   CanonicalEventKind = "confirm_needed"
	EventConfirmResolved CanonicalEventKind = "confirm_resolved"
	EventTurnDone        CanonicalEventKind = "turn_done"
	EventSessionEnd      CanonicalEventKind = "session_end"
	EventNoop            CanonicalEventKind = "noop"
)

// NormalizedHookEvent is the dialect-independent event produced from any agent's hook stdin JSON.
type NormalizedHookEvent struct {
	Agent           string
	SessionID       string
	ParentSessionID string
	Kind            CanonicalEventKind
	AttentionReason string
	Cwd             string
	DisplayName     string
	ToolName        string
	PromptText      string
	Message         string
	Reason          string
	TranscriptPath  string
	PermissionMode  string
	IsCancel        bool
	PID             int
	RawEventName    string
}

// HookStdoutForAgent returns the required fail-open stdout response for a command-hook agent.
// Antigravity requires valid JSON `{}` on stdout and exit 0 to avoid hook contract errors.
func HookStdoutForAgent(agent string) string {
	switch sanitizeAgentSlug(agent) {
	case "antigravity":
		return "{}\n"
	default:
		return ""
	}
}

// NormalizeHookPayload translates a raw hook JSON payload from any supported CLI agent dialect
// into a CanonicalEventKind + metadata. Never inspects or logs environment variables.
func NormalizeHookPayload(agent, explicitEvent string, raw map[string]interface{}, ownerPID int) (NormalizedHookEvent, bool) {
	if raw == nil {
		raw = map[string]interface{}{}
	}
	slug := sanitizeAgentSlug(agent)
	if slug == "unknown" {
		if fromRaw := firstString(raw, "agent"); fromRaw != "" {
			slug = sanitizeAgentSlug(fromRaw)
		} else {
			slug = "claude"
		}
	}

	rawEvent := strings.TrimSpace(explicitEvent)
	if rawEvent == "" {
		rawEvent = firstString(raw, "hook_event_name", "hookEventName", "event", "event_name", "eventName", "type")
	}

	sessionID := firstString(raw, "session_id", "sessionId", "conversation_id", "conversationId", "thread_id", "threadId", "task_id", "taskId")
	parentID := firstString(raw, "parent_session_id", "parentSessionId", "parent_thread_id", "parentThreadId", "root_session_id", "rootSessionId")
	subagentID := firstString(raw, "agent_id", "agentId", "subagent_id", "subagentId", "subagent_session_id")
	cwd := strings.TrimSpace(firstString(raw, "cwd", "working_directory", "workingDirectory", "workspace", "project_dir", "projectDir"))
	toolName := firstString(raw, "tool_name", "toolName", "tool")
	promptText := firstString(raw, "user_prompt", "userPrompt", "prompt", "input")
	transcriptPath := firstString(raw, "transcript_path", "transcriptPath")
	notifType := firstString(raw, "notification_type", "notificationType", "notification_kind")
	message := firstString(raw, "message", "title", "summary")
	reason := firstString(raw, "reason", "stop_reason", "stopReason")
	permMode := firstString(raw, "permission_mode", "permissionMode", "approval_mode", "approvalMode")

	// Subagent lifecycle isolation: when SubagentStop / subagentStop carries a distinct agent_id,
	// bind the event to the subagent row with parent_session_id pointing to the root session so
	// root stays working until its own Stop event fires.
	lowEvent := strings.ToLower(strings.TrimSpace(rawEvent))
	if (lowEvent == "subagentstop" || lowEvent == "subagent_stop" || lowEvent == "subagentstart" || lowEvent == "subagent_start") &&
		subagentID != "" && sessionID != "" && subagentID != sessionID {
		parentID = sessionID
		sessionID = subagentID
	}

	if sessionID == "" {
		if cwd != "" && ownerPID > 0 {
			sessionID = fmt.Sprintf("%s-%s-%d", slug, MarkerSessionHash(cwd)[:8], ownerPID)
		} else if cwd != "" {
			sessionID = fmt.Sprintf("%s-%s", slug, MarkerSessionHash(cwd)[:12])
		} else if ownerPID > 0 {
			sessionID = fmt.Sprintf("%s-pid-%d", slug, ownerPID)
		} else {
			return NormalizedHookEvent{}, false
		}
	}

	ev := NormalizedHookEvent{
		Agent:           slug,
		SessionID:       sessionID,
		ParentSessionID: parentID,
		Cwd:             cwd,
		ToolName:        toolName,
		PromptText:      promptText,
		Message:         message,
		Reason:          reason,
		TranscriptPath:  transcriptPath,
		PermissionMode:  permMode,
		PID:             ownerPID,
		RawEventName:    rawEvent,
	}

	// Map dialect event names to CanonicalEventKind.
	switch lowEvent {
	case "sessionstart", "session_start", "agentspawn", "agent_spawn":
		ev.Kind = EventSessionStart

	case "userpromptsubmit", "user_prompt_submit", "userpromptsubmitted", "user_prompt_submitted",
		"beforeagent", "before_agent", "preinvocation", "pre_invocation",
		"preprompt", "pre_prompt", "taskstart", "task_start", "taskresume", "task_resume",
		"subagentstart", "subagent_start":
		ev.Kind = EventTurnStart

	case "pretooluse", "pre_tool_use", "beforetool", "before_tool":
		// Antigravity PreToolUse must never be wired; if somehow received, treat strictly as working.
		ev.Kind = EventToolStart

	case "posttooluse", "post_tool_use", "aftertool", "after_tool":
		ev.Kind = EventToolEnd

	case "posttoolusefailure", "post_tool_use_failure":
		ev.Kind = EventToolFail

	case "permissionrequest", "permission_request":
		if permissionNeedsHuman(permMode) {
			ev.Kind = EventConfirmNeeded
			ev.AttentionReason = inferAttentionReason(toolName, notifType, message)
		} else {
			ev.Kind = EventToolStart
		}

	case "permissionresolved", "permission_resolved":
		ev.Kind = EventConfirmResolved

	case "notification":
		ev.Kind, ev.AttentionReason, ev.IsCancel = classifyNotificationEvent(notifType, message, toolName)

	case "stop", "subagentstop", "subagent_stop", "afteragent", "after_agent",
		"agentstop", "agent_stop", "postresponse", "post_response",
		"taskcomplete", "task_complete":
		ev.Kind = EventTurnDone
		ev.IsCancel = isCancelReason(reason) || isCancelReason(message)

	case "stopfailure", "stop_failure", "taskcancel", "task_cancel":
		ev.Kind = EventTurnDone
		ev.IsCancel = true

	case "sessionend", "session_end":
		ev.Kind = EventSessionEnd

	default:
		// Unknown event name: do not fabricate working or done; preserve prior state if any.
		ev.Kind = EventNoop
	}

	return ev, true
}

func classifyNotificationEvent(notifType, message, toolName string) (CanonicalEventKind, string, bool) {
	nt := strings.ToLower(strings.TrimSpace(notifType))
	body := strings.ToLower(strings.TrimSpace(message + " " + nt))

	if isCancelReason(message) || isCancelReason(nt) ||
		strings.Contains(body, "request interrupted") ||
		strings.Contains(body, "interrupted by user") {
		return EventTurnDone, "", true
	}

	needsConfirm := nt == "permission_prompt" ||
		nt == "elicitation_dialog" ||
		nt == "toolpermission" ||
		nt == "tool_permission" ||
		strings.Contains(nt, "permission") ||
		strings.Contains(nt, "elicitation") ||
		strings.Contains(nt, "approval") ||
		(nt == "" && (strings.Contains(body, "permission") ||
			strings.Contains(body, "approval") ||
			strings.Contains(body, "需要确认") ||
			strings.Contains(body, "等待审批") ||
			(strings.Contains(body, "allow") && strings.Contains(body, "deny"))))

	if needsConfirm {
		return EventConfirmNeeded, inferAttentionReason(toolName, notifType, message), false
	}

	if nt == "idle_prompt" || strings.Contains(nt, "idle") {
		return EventNoop, "", false
	}
	return EventNoop, "", false
}

func inferAttentionReason(toolName, notifType, message string) string {
	nt := strings.ToLower(strings.TrimSpace(notifType))
	tool := strings.ToLower(strings.TrimSpace(toolName))
	msg := strings.ToLower(strings.TrimSpace(message))

	switch {
	case strings.Contains(nt, "elicitation") || strings.Contains(tool, "askuser") || strings.Contains(tool, "user_input") || strings.Contains(msg, "question"):
		return "等待用户提问"
	case strings.Contains(tool, "plan") || strings.Contains(msg, "plan"):
		return "等待方案审批"
	case tool == "bash" || tool == "shell" || tool == "exec" || strings.Contains(tool, "command") || strings.Contains(tool, "terminal"):
		return "等待命令审批"
	case tool == "write" || tool == "edit" || tool == "multiedit" || strings.Contains(tool, "patch") || strings.Contains(tool, "file"):
		return "等待文件修改审批"
	case tool != "":
		return "等待工具审批"
	case strings.Contains(nt, "permission") || strings.Contains(msg, "permission") || strings.Contains(msg, "approval"):
		return "等待权限审批"
	default:
		return "等待确认"
	}
}

// ApplyNormalizedHookToMarkers updates the session's local atomic marker file.
// Zero network I/O and zero secret reads happen on this path.
func ApplyNormalizedHookToMarkers(markersDir string, ev NormalizedHookEvent, now time.Time) (MarkerEntry, error) {
	if now.IsZero() {
		now = time.Now().UTC()
	} else {
		now = now.UTC()
	}
	prev, hasPrev := ReadMarker(markersDir, ev.Agent, ev.SessionID)

	cwd := strings.TrimSpace(ev.Cwd)
	if cwd == "" && hasPrev {
		cwd = prev.Cwd
	}
	display := strings.TrimSpace(ev.DisplayName)
	if display == "" {
		if cwd != "" {
			display = filepath.Base(cwd)
		} else if hasPrev && prev.DisplayName != "" {
			display = prev.DisplayName
		} else {
			display = ev.SessionID
			if len(display) > 24 {
				display = display[:24]
			}
		}
	}

	msg := ""
	lastAsst := ""
	parentID := strings.TrimSpace(ev.ParentSessionID)
	if hasPrev {
		msg = prev.Message
		lastAsst = prev.LastAssistantMessage
		if parentID == "" {
			parentID = prev.ParentSessionID
		}
	}
	if isGenericStatusMessage(msg) {
		msg = ""
	}

	promptText := strings.TrimSpace(ev.PromptText)
	if promptText == "" && ev.TranscriptPath != "" {
		promptText = strings.TrimSpace(lastPromptFromTranscript(ev.TranscriptPath))
	}

	state := apitypes.StateWorking
	reason := ""
	switch ev.Kind {
	case EventSessionStart:
		state = apitypes.StateIdle
		if !hasPrev {
			msg = ""
		}
	case EventTurnStart:
		state = apitypes.StateWorking
		if sum := ShortSummary(promptText, defaultSummaryRunes); sum != "" {
			msg = sum
		}
	case EventToolStart, EventToolEnd, EventToolFail, EventConfirmResolved:
		state = apitypes.StateWorking
		if msg == "" && ev.ToolName != "" {
			msg = ShortSummary(ev.ToolName, defaultSummaryRunes)
		}
	case EventConfirmNeeded:
		state = apitypes.StateConfirm
		reason = ev.AttentionReason
		if reason == "" {
			reason = "等待确认"
		}
		if msg == "" {
			msg = reason
		}
	case EventTurnDone:
		if ev.IsCancel {
			state = apitypes.StateIdle
		} else {
			state = apitypes.StateDone
		}
		if msg == "" {
			if sum := ShortSummary(promptText, defaultSummaryRunes); sum != "" {
				msg = sum
			} else if ev.IsCancel {
				if sum := ShortSummary(ev.Reason, defaultSummaryRunes); sum != "" {
					msg = sum
				}
			}
		}
	case EventSessionEnd:
		state = apitypes.StateIdle
	case EventNoop:
		if hasPrev {
			state = prev.State
			reason = prev.AttentionReason
		} else {
			state = apitypes.StateIdle
		}
		if msg == "" {
			if sum := ShortSummary(promptText, defaultSummaryRunes); sum != "" {
				msg = sum
			}
		}
	}

	if ev.TranscriptPath != "" {
		if asst := lastAssistantFromTranscript(ev.TranscriptPath); asst != "" {
			lastAsst = asst
		}
	}

	pid := ev.PID
	if pid <= 0 && hasPrev {
		pid = prev.PID
	}

	entry := MarkerEntry{
		Agent:                ev.Agent,
		SessionID:            ev.SessionID,
		ParentSessionID:      parentID,
		State:                state,
		Confidence:           apitypes.ConfidenceExact,
		AttentionReason:      reason,
		DisplayName:          display,
		Message:              msg,
		LastAssistantMessage: lastAsst,
		Cwd:                  cwd,
		PID:                  pid,
		Source:               ev.Agent + "-hook",
		UpdatedAt:            now,
	}
	if _, err := WriteMarkerAtomic(markersDir, entry); err != nil {
		return entry, err
	}
	return entry, nil
}

// ProcessHookCommand executes the fast, fail-open `agent-status-monitor hook` CLI path.
// It ALWAYS writes the agent-expected stdout (e.g. `{}` for antigravity) and returns nil
// unless explicitly invoked in strict validation tests, so host agents are never blocked.
func ProcessHookCommand(agent, explicitEvent, markersDir string, stdin io.Reader, stdout io.Writer, ownerPID int) (MarkerEntry, error) {
	if stdout != nil {
		if resp := HookStdoutForAgent(agent); resp != "" {
			_, _ = io.WriteString(stdout, resp)
		}
	}
	var raw map[string]interface{}
	if stdin != nil {
		data, err := io.ReadAll(io.LimitReader(stdin, 2<<20))
		if err == nil && len(strings.TrimSpace(string(data))) > 0 {
			_ = json.Unmarshal(data, &raw)
		}
	}
	if ownerPID <= 0 {
		ownerPID = ResolveHookOwnerPID(os.Getppid(), agent)
	}
	ev, ok := NormalizeHookPayload(agent, explicitEvent, raw, ownerPID)
	if !ok {
		return MarkerEntry{}, nil
	}
	return ApplyNormalizedHookToMarkers(markersDir, ev, time.Now().UTC())
}
