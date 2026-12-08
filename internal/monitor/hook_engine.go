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
	PermissionMode    string
	IsCancel          bool
	WaitingBackground bool
	StopFullyIdle     bool
	PID               int
	RawEventName      string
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
	promptText := firstString(raw, "user_prompt", "userPrompt", "last_user_input", "lastUserInput", "prompt", "input")
	transcriptPath := firstString(raw, "transcript_path", "transcriptPath")
	notifType := firstString(raw, "notification_type", "notificationType", "notification_kind")
	message := firstString(raw, "message", "title", "summary")
	reason := firstString(raw, "reason", "stop_reason", "stopReason", "termination_reason", "terminationReason")
	errText := firstString(raw, "error", "error_message", "errorMessage")
	permMode := firstString(raw, "permission_mode", "permissionMode", "approval_mode", "approvalMode")
	subagentName := firstString(raw, "agent_type", "agentType", "agent_name", "agentName", "subagent_type", "subagentType")

	// 子代理生命周期隔离：子代理自身事件（含携带独立 agent_id 的工具/审批钩子）绑定到子会话行，
	// 避免根会话先触发 Stop 时覆盖仍在运行的后台子代理状态。
	lowEvent := strings.ToLower(strings.TrimSpace(rawEvent))
	isSubagentScopedEvent := lowEvent == "subagentstop" || lowEvent == "subagent_stop" ||
		lowEvent == "subagentstart" || lowEvent == "subagent_start" ||
		lowEvent == "pretooluse" || lowEvent == "pre_tool_use" ||
		lowEvent == "posttooluse" || lowEvent == "post_tool_use" ||
		lowEvent == "posttoolusefailure" || lowEvent == "post_tool_use_failure" ||
		lowEvent == "permissionrequest" || lowEvent == "permission_request" ||
		lowEvent == "permissionresolved" || lowEvent == "permission_resolved" ||
		lowEvent == "notification"
	displayName := ""
	if isSubagentScopedEvent && subagentID != "" && sessionID != "" && subagentID != sessionID {
		parentID = sessionID
		sessionID = subagentID
		if subagentName != "" {
			displayName = subagentName
		}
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
		DisplayName:     displayName,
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
		hasErr := strings.EqualFold(strings.TrimSpace(reason), "error") || errText != ""
		hasBg, confirmedIdle := inspectTurnEndBackgroundState(raw)
		if !ev.IsCancel && !hasErr && hasBg {
			ev.WaitingBackground = true
		} else if confirmedIdle || ev.IsCancel {
			ev.StopFullyIdle = true
		}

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

// inspectTurnEndBackgroundState 识别结束钩子负载中显式携带的后台任务运行标记（如 Antigravity 的 fullyIdle）。
func inspectTurnEndBackgroundState(raw map[string]interface{}) (hasBackground bool, confirmedFullyIdle bool) {
	if raw == nil {
		return false, false
	}
	for _, key := range []string{"fullyIdle", "fully_idle"} {
		if v, ok := raw[key]; ok {
			if b, isBool := v.(bool); isBool {
				if !b {
					return true, false
				}
				return false, true
			}
		}
	}
	for _, key := range []string{
		"notFullyIdle", "not_fully_idle",
		"hasActiveBackgroundTasks", "has_active_background_tasks",
		"backgroundTasksRunning", "background_tasks_running",
	} {
		if v, ok := raw[key]; ok {
			if b, isBool := v.(bool); isBool && b {
				return true, false
			}
		}
	}
	for _, key := range []string{
		"activeBackgroundTasks", "active_background_tasks",
		"runningBackgroundTasks", "running_background_tasks",
		"backgroundTaskCount", "background_task_count",
	} {
		if v, ok := raw[key]; ok {
			if n, isNum := v.(float64); isNum && n > 0 {
				return true, false
			}
		}
	}
	return false, false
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
	stopFullyIdle := false
	waitingBg := false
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
			stopFullyIdle = true
		} else if ev.WaitingBackground {
			// 模型本轮已回复完但仍有后台命令/任务在跑，保持运行态避免误判完成。
			state = apitypes.StateWorking
			waitingBg = true
		} else {
			state = apitypes.StateDone
			stopFullyIdle = ev.StopFullyIdle
		}
		if msg == "" {
			if sum := ShortSummary(promptText, defaultSummaryRunes); sum != "" {
				msg = sum
			} else if ev.IsCancel {
				if sum := ShortSummary(ev.Reason, defaultSummaryRunes); sum != "" {
					msg = sum
				}
			} else if waitingBg {
				msg = "等待后台任务"
			}
		}
	case EventSessionEnd:
		state = apitypes.StateIdle
		stopFullyIdle = true
	case EventNoop:
		if hasPrev {
			state = prev.State
			reason = prev.AttentionReason
			stopFullyIdle = prev.StopFullyIdle
			waitingBg = prev.WaitingBackground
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
		StopFullyIdle:        stopFullyIdle,
		WaitingBackground:    waitingBg,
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
