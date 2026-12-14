//! 纯同步 `<3ms` `qingya hook` 钩子归一化引擎（零异步运行时、零网络 I/O、不读取环境变量凭据）。

use std::fs::File;
use std::io::{BufRead, BufReader};
use std::path::Path;

use core_types::common::{
    marker_session_hash, sanitize_agent_slug, short_summary, TimestampMs, DEFAULT_SUMMARY_CHARS,
};
use core_types::session::{CanonicalHookEventKind, MarkerEntry, SessionState, StateConfidence};
use serde_json::{Map, Value};

use crate::markers::{read_marker, write_marker_atomic};
use crate::summary::prefer_message;
use crate::usage_common::first_str;

/// 返回宿主代理契约要求的标准输出（`antigravity` 必须输出合法 JSON `{}\n` 并退出 0）。
pub fn hook_stdout_for_agent(agent: &str) -> &'static str {
    if sanitize_agent_slug(agent) == "antigravity" {
        "{}\n"
    } else {
        ""
    }
}

/// 处理来自标准输入的钩子载荷字节并原子更新本地状态标记（畸形输入一律宽松降级不返回错误）。
pub fn process_hook_bytes(
    agent_arg: &str,
    explicit_event: Option<&str>,
    markers_dir: &Path,
    stdin_bytes: &[u8],
    owner_pid: Option<u32>,
    now_ms: TimestampMs,
) -> Option<MarkerEntry> {
    let raw_map = serde_json::from_slice::<Value>(stdin_bytes)
        .ok()
        .and_then(|v| v.as_object().cloned())
        .unwrap_or_default();

    let resolved_agent = resolve_agent_slug(agent_arg, &raw_map);
    let (session_id, _) = resolve_ids_preview(&resolved_agent, explicit_event, &raw_map, owner_pid);
    let prev = session_id
        .as_deref()
        .and_then(|sid| read_marker(markers_dir, &resolved_agent, sid));

    let entry = normalize_hook_payload(
        agent_arg,
        explicit_event,
        &raw_map,
        prev.as_ref(),
        owner_pid,
        now_ms,
    )?;

    if write_marker_atomic(markers_dir, entry.clone()).is_err() {
        return None;
    }
    Some(entry)
}

fn resolve_agent_slug(agent_arg: &str, raw: &Map<String, Value>) -> String {
    let from_arg = agent_arg.trim();
    if !from_arg.is_empty() {
        return sanitize_agent_slug(from_arg);
    }
    if let Some(from_json) = first_str(raw, &["agent"]) {
        return sanitize_agent_slug(&from_json);
    }
    String::from("claude")
}

fn is_subagent_rebind_event(low_event: &str) -> bool {
    matches!(
        low_event,
        "subagentstop"
            | "subagent_stop"
            | "subagentstart"
            | "subagent_start"
            | "pretooluse"
            | "pre_tool_use"
            | "posttooluse"
            | "post_tool_use"
            | "posttoolusefailure"
            | "post_tool_use_failure"
            | "permissionrequest"
            | "permission_request"
            | "permissionresolved"
            | "permission_resolved"
            | "notification"
    )
}

fn resolve_ids_preview(
    slug: &str,
    explicit_event: Option<&str>,
    raw: &Map<String, Value>,
    owner_pid: Option<u32>,
) -> (Option<String>, Option<String>) {
    let raw_event = explicit_event
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(str::to_owned)
        .or_else(|| {
            first_str(
                raw,
                &[
                    "hook_event_name",
                    "hookEventName",
                    "event",
                    "event_name",
                    "eventName",
                    "type",
                ],
            )
        })
        .unwrap_or_default();
    let low_event = raw_event.to_ascii_lowercase();

    let mut session_id = first_str(
        raw,
        &[
            "session_id",
            "sessionId",
            "conversation_id",
            "conversationId",
            "thread_id",
            "threadId",
            "task_id",
            "taskId",
        ],
    )
    .unwrap_or_default();
    let mut parent_id = first_str(
        raw,
        &[
            "parent_session_id",
            "parentSessionId",
            "parent_thread_id",
            "parentThreadId",
            "root_session_id",
            "rootSessionId",
        ],
    )
    .unwrap_or_default();
    let subagent_id = first_str(
        raw,
        &[
            "agent_id",
            "agentId",
            "subagent_id",
            "subagentId",
            "subagent_session_id",
        ],
    )
    .unwrap_or_default();

    if is_subagent_rebind_event(&low_event)
        && !subagent_id.is_empty()
        && !session_id.is_empty()
        && subagent_id != session_id
    {
        parent_id = session_id;
        session_id = subagent_id;
    }

    if session_id.is_empty() {
        let cwd = first_str(
            raw,
            &[
                "cwd",
                "working_directory",
                "workingDirectory",
                "workspace",
                "project_dir",
                "projectDir",
            ],
        )
        .unwrap_or_default();
        let pid = owner_pid.unwrap_or(0);
        if !cwd.is_empty() && pid > 0 {
            let h = marker_session_hash(&cwd);
            let prefix = h.get(..8).unwrap_or(&h);
            session_id = format!("{slug}-{prefix}-{pid}");
        } else if !cwd.is_empty() {
            let h = marker_session_hash(&cwd);
            let prefix = h.get(..12).unwrap_or(&h);
            session_id = format!("{slug}-{prefix}");
        } else if pid > 0 {
            session_id = format!("{slug}-pid-{pid}");
        } else {
            return (None, None);
        }
    }

    if parent_id == session_id {
        parent_id.clear();
    }
    (
        Some(session_id),
        (!parent_id.is_empty()).then_some(parent_id),
    )
}

/// 将任意代理方言钩子 JSON 归一化为标准 `MarkerEntry`。
pub fn normalize_hook_payload(
    agent_arg: &str,
    explicit_event: Option<&str>,
    raw: &Map<String, Value>,
    prev: Option<&MarkerEntry>,
    owner_pid: Option<u32>,
    now_ms: TimestampMs,
) -> Option<MarkerEntry> {
    let slug = resolve_agent_slug(agent_arg, raw);
    let raw_event = explicit_event
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(str::to_owned)
        .or_else(|| {
            first_str(
                raw,
                &[
                    "hook_event_name",
                    "hookEventName",
                    "event",
                    "event_name",
                    "eventName",
                    "type",
                ],
            )
        })
        .unwrap_or_default();
    let low_event = raw_event.to_ascii_lowercase();

    let (session_id_opt, parent_id_opt) = resolve_ids_preview(&slug, explicit_event, raw, owner_pid);
    let session_id = session_id_opt?;

    let subagent_id = first_str(
        raw,
        &[
            "agent_id",
            "agentId",
            "subagent_id",
            "subagentId",
            "subagent_session_id",
        ],
    )
    .unwrap_or_default();
    let subagent_name = first_str(
        raw,
        &[
            "agent_type",
            "agentType",
            "agent_name",
            "agentName",
            "subagent_type",
            "subagentType",
        ],
    )
    .unwrap_or_default();
    let is_subagent_rebound = is_subagent_rebind_event(&low_event)
        && !subagent_id.is_empty()
        && parent_id_opt.is_some();

    let cwd = first_str(
        raw,
        &[
            "cwd",
            "working_directory",
            "workingDirectory",
            "workspace",
            "project_dir",
            "projectDir",
        ],
    );
    let tool_name = first_str(raw, &["tool_name", "toolName", "tool"]).unwrap_or_default();
    let mut prompt_text = first_str(
        raw,
        &[
            "user_prompt",
            "userPrompt",
            "last_user_input",
            "lastUserInput",
            "prompt",
            "input",
        ],
    )
    .unwrap_or_default();
    let transcript_path = first_str(raw, &["transcript_path", "transcriptPath"]);
    let notif_type = first_str(
        raw,
        &["notification_type", "notificationType", "notification_kind"],
    )
    .unwrap_or_default();
    let msg_field = first_str(raw, &["message", "title", "summary"]).unwrap_or_default();
    let reason = first_str(
        raw,
        &[
            "reason",
            "stop_reason",
            "stopReason",
            "termination_reason",
            "terminationReason",
        ],
    )
    .unwrap_or_default();
    let err_text = first_str(raw, &["error", "error_message", "errorMessage"]).unwrap_or_default();
    let perm_mode = first_str(
        raw,
        &[
            "permission_mode",
            "permissionMode",
            "approval_mode",
            "approvalMode",
        ],
    )
    .unwrap_or_default();

    let mut transcript_asst: Option<String> = None;
    if let Some(ref tp) = transcript_path {
        let mut line_buf = String::new();
        if prompt_text.is_empty() {
            if let Some(p) = last_prompt_from_transcript(Path::new(tp), &mut line_buf) {
                prompt_text = p;
            }
        }
        transcript_asst = last_assistant_from_transcript(Path::new(tp), &mut line_buf);
    }

    let prev_msg = prev
        .and_then(|p| p.message.as_deref())
        .unwrap_or("");

    let mut state = prev.map_or(SessionState::Idle, |p| p.state);
    let mut attention_reason = prev.and_then(|p| p.attention_reason.clone());
    let mut stop_fully_idle = prev.is_some_and(|p| p.stop_fully_idle);
    let mut waiting_background = prev.is_some_and(|p| p.waiting_background);
    let mut message = prev_msg.to_owned();

    let (canonical, notif_reason, notif_cancel) = match low_event.as_str() {
        "sessionstart" | "session_start" | "agentspawn" | "agent_spawn" => {
            (CanonicalHookEventKind::SessionStart, String::new(), false)
        }
        "userpromptsubmit"
        | "user_prompt_submit"
        | "userpromptsubmitted"
        | "user_prompt_submitted"
        | "beforeagent"
        | "before_agent"
        | "preinvocation"
        | "pre_invocation"
        | "preprompt"
        | "pre_prompt"
        | "taskstart"
        | "task_start"
        | "taskresume"
        | "task_resume"
        | "subagentstart"
        | "subagent_start" => (CanonicalHookEventKind::TurnStart, String::new(), false),
        "pretooluse" | "pre_tool_use" | "beforetool" | "before_tool" => {
            (CanonicalHookEventKind::ToolStart, String::new(), false)
        }
        "posttooluse" | "post_tool_use" | "aftertool" | "after_tool" => {
            (CanonicalHookEventKind::ToolEnd, String::new(), false)
        }
        "posttoolusefailure" | "post_tool_use_failure" => {
            (CanonicalHookEventKind::ToolFail, String::new(), false)
        }
        "permissionrequest" | "permission_request" => {
            if permission_needs_human(&perm_mode) {
                (
                    CanonicalHookEventKind::ConfirmNeeded,
                    infer_attention_reason(&tool_name, &notif_type, &msg_field),
                    false,
                )
            } else {
                (CanonicalHookEventKind::ToolStart, String::new(), false)
            }
        }
        "permissionresolved" | "permission_resolved" => {
            (CanonicalHookEventKind::ConfirmResolved, String::new(), false)
        }
        "notification" => classify_notification_event(&notif_type, &msg_field, &tool_name),
        "stop"
        | "subagentstop"
        | "subagent_stop"
        | "afteragent"
        | "after_agent"
        | "agentstop"
        | "agent_stop"
        | "postresponse"
        | "post_response"
        | "taskcomplete"
        | "task_complete" => (CanonicalHookEventKind::TurnDone, String::new(), false),
        "stopfailure" | "stop_failure" | "taskcancel" | "task_cancel" => {
            (CanonicalHookEventKind::TurnDone, String::new(), true)
        }
        "sessionend" | "session_end" => {
            (CanonicalHookEventKind::SessionEnd, String::new(), false)
        }
        _ => (CanonicalHookEventKind::Noop, String::new(), false),
    };

    match canonical {
        CanonicalHookEventKind::SessionStart => {
            state = SessionState::Idle;
            attention_reason = None;
            stop_fully_idle = false;
            waiting_background = false;
            if prev.is_none() {
                message.clear();
            }
        }
        CanonicalHookEventKind::TurnStart => {
            state = SessionState::Working;
            attention_reason = None;
            stop_fully_idle = false;
            waiting_background = false;
            let candidate = if !prompt_text.is_empty() {
                short_summary(&prompt_text, DEFAULT_SUMMARY_CHARS)
            } else {
                short_summary(&msg_field, DEFAULT_SUMMARY_CHARS)
            };
            if !candidate.is_empty() {
                message = prefer_message(&message, &candidate);
            }
        }
        CanonicalHookEventKind::ToolStart
        | CanonicalHookEventKind::ToolEnd
        | CanonicalHookEventKind::ToolFail => {
            state = SessionState::Working;
            attention_reason = None;
            stop_fully_idle = false;
            waiting_background = false;
            if message.is_empty() && !tool_name.is_empty() {
                message = short_summary(&tool_name, DEFAULT_SUMMARY_CHARS);
            }
        }
        CanonicalHookEventKind::ConfirmNeeded => {
            state = SessionState::Confirm;
            stop_fully_idle = false;
            waiting_background = false;
            let reason_text = if !notif_reason.is_empty() {
                notif_reason
            } else {
                infer_attention_reason(&tool_name, &notif_type, &msg_field)
            };
            attention_reason = Some(reason_text.clone());
            if message.is_empty() {
                message = reason_text;
            }
        }
        CanonicalHookEventKind::ConfirmResolved => {
            state = SessionState::Working;
            attention_reason = None;
            stop_fully_idle = false;
            waiting_background = false;
        }
        CanonicalHookEventKind::TurnDone => {
            attention_reason = None;
            let is_cancel = notif_cancel || is_cancel_reason(&reason) || is_cancel_reason(&msg_field);
            let (has_bg, confirmed_idle) = inspect_turn_end_background_state(raw);
            let has_err = !err_text.is_empty();
            if is_cancel {
                state = SessionState::Idle;
                stop_fully_idle = true;
                waiting_background = false;
            } else if !has_err && has_bg {
                state = SessionState::Working;
                stop_fully_idle = false;
                waiting_background = true;
                if message.is_empty() {
                    message = String::from("等待后台任务");
                }
            } else {
                state = SessionState::Done;
                stop_fully_idle = confirmed_idle;
                waiting_background = false;
            }
            if !prompt_text.is_empty() && message.is_empty() {
                message = short_summary(&prompt_text, DEFAULT_SUMMARY_CHARS);
            }
        }
        CanonicalHookEventKind::SessionEnd => {
            state = SessionState::Idle;
            attention_reason = None;
            stop_fully_idle = true;
            waiting_background = false;
        }
        CanonicalHookEventKind::Noop => {
            // 保留 prev 状态、attention_reason 与后台标记，避免 idle_prompt 冲掉 done。
        }
    }

    let final_cwd = cwd.or_else(|| prev.and_then(|p| p.cwd.clone()));
    let final_parent = parent_id_opt
        .or_else(|| prev.and_then(|p| p.parent_session_id.clone()))
        .filter(|p| !p.is_empty() && p != &session_id);
    let final_asst = first_str(raw, &["last_assistant_message", "lastAssistantMessage"])
        .or(transcript_asst)
        .or_else(|| prev.and_then(|p| p.last_assistant_message.clone()));
    let final_pid = owner_pid
        .filter(|p| *p > 0)
        .or_else(|| prev.and_then(|p| p.pid).filter(|p| *p > 0));

    let explicit_display = if is_subagent_rebound && !subagent_name.is_empty() {
        Some(subagent_name)
    } else {
        first_str(raw, &["display_name", "displayName"])
    };
    let cwd_basename = final_cwd.as_deref().and_then(|c| {
        Path::new(c)
            .file_name()
            .and_then(|n| n.to_str())
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(str::to_owned)
    });
    let sid_fallback: String = session_id.chars().take(24).collect();
    let final_display = explicit_display
        .or(cwd_basename)
        .or_else(|| prev.and_then(|p| p.display_name.clone()))
        .or(Some(sid_fallback));

    Some(MarkerEntry {
        agent: slug.clone(),
        session_id,
        parent_session_id: final_parent,
        state,
        confidence: StateConfidence::Exact,
        attention_reason: if state == SessionState::Confirm {
            attention_reason
        } else {
            None
        },
        display_name: final_display,
        message: (!message.is_empty()).then_some(message),
        last_assistant_message: final_asst,
        cwd: final_cwd,
        pid: final_pid,
        source: Some(format!("{slug}-hook")),
        updated_at: now_ms,
        pending_approvals: if state == SessionState::Confirm { 1 } else { 0 },
        stop_fully_idle,
        waiting_background,
    })
}

/// 判断权限模式是否需要人工审批（`bypassPermissions` / `acceptEdits` / `auto` 等自动放行模式返回 `false`）。
pub fn permission_needs_human(mode: &str) -> bool {
    let cleaned: String = mode
        .trim()
        .to_ascii_lowercase()
        .chars()
        .filter(|c| *c != '_' && *c != '-')
        .collect();
    !matches!(
        cleaned.as_str(),
        "bypasspermissions" | "bypass" | "acceptedits" | "dontask" | "allow" | "auto"
    )
}

pub fn is_cancel_reason(raw: &str) -> bool {
    let lower = raw.trim().to_ascii_lowercase();
    if lower.is_empty() {
        return false;
    }
    [
        "interrupt",
        "interrupted",
        "cancel",
        "cancelled",
        "canceled",
        "abort",
        "aborted",
        "user_cancel",
        "user-cancel",
        "escape",
    ]
    .iter()
    .any(|kw| lower.contains(kw))
}

/// 解析回合结束钩子载荷中的后台任务状态，返回 `(has_background_tasks, confirmed_fully_idle)`。
pub fn inspect_turn_end_background_state(raw: &Map<String, Value>) -> (bool, bool) {
    for key in ["fullyIdle", "fully_idle"] {
        if let Some(b) = raw.get(key).and_then(Value::as_bool) {
            return if b { (false, true) } else { (true, false) };
        }
    }
    for key in [
        "notFullyIdle",
        "not_fully_idle",
        "hasActiveBackgroundTasks",
        "has_active_background_tasks",
        "backgroundTasksRunning",
        "background_tasks_running",
    ] {
        if raw.get(key).and_then(Value::as_bool) == Some(true) {
            return (true, false);
        }
    }
    for key in [
        "activeBackgroundTasks",
        "active_background_tasks",
        "runningBackgroundTasks",
        "running_background_tasks",
        "backgroundTaskCount",
        "background_task_count",
    ] {
        if let Some(n) = raw.get(key).and_then(Value::as_i64) {
            if n > 0 {
                return (true, false);
            }
        }
    }
    (false, false)
}

pub fn classify_notification_event(
    notif_type: &str,
    message: &str,
    tool_name: &str,
) -> (CanonicalHookEventKind, String, bool) {
    let nt = notif_type.trim().to_ascii_lowercase();
    let body = message.trim().to_ascii_lowercase();
    if is_cancel_reason(message)
        || is_cancel_reason(notif_type)
        || body.contains("request interrupted")
        || body.contains("interrupted by user")
    {
        return (CanonicalHookEventKind::TurnDone, String::new(), true);
    }

    let needs_confirm = matches!(
        nt.as_str(),
        "permission_prompt" | "elicitation_dialog" | "toolpermission" | "tool_permission"
    ) || nt.contains("permission")
        || nt.contains("elicitation")
        || nt.contains("approval")
        || (nt.is_empty()
            && (body.contains("permission")
                || body.contains("approval")
                || message.contains("需要确认")
                || message.contains("等待审批")
                || (body.contains("allow") && body.contains("deny"))));

    if needs_confirm {
        return (
            CanonicalHookEventKind::ConfirmNeeded,
            infer_attention_reason(tool_name, notif_type, message),
            false,
        );
    }
    (CanonicalHookEventKind::Noop, String::new(), false)
}

pub fn infer_attention_reason(tool_name: &str, notif_type: &str, message: &str) -> String {
    let tool = tool_name.trim().to_ascii_lowercase();
    let nt = notif_type.trim().to_ascii_lowercase();
    let msg = message.trim().to_ascii_lowercase();

    if nt.contains("elicitation")
        || tool.contains("askuser")
        || tool.contains("user_input")
        || msg.contains("question")
    {
        return String::from("等待用户提问");
    }
    if tool.contains("plan") || msg.contains("plan") {
        return String::from("等待方案审批");
    }
    if matches!(tool.as_str(), "bash" | "shell" | "exec")
        || tool.contains("command")
        || tool.contains("terminal")
    {
        return String::from("等待命令审批");
    }
    if matches!(tool.as_str(), "write" | "edit" | "multiedit")
        || tool.contains("patch")
        || tool.contains("file")
    {
        return String::from("等待文件修改审批");
    }
    if !tool.is_empty() {
        return String::from("等待工具审批");
    }
    if nt.contains("permission") || msg.contains("permission") || msg.contains("approval") {
        return String::from("等待权限审批");
    }
    String::from("等待确认")
}

/// 从 `transcript.jsonl` 提取最后一条非工具结果用户输入（复用行缓冲区避免逐行分配）。
pub fn last_prompt_from_transcript(path: &Path, line_buf: &mut String) -> Option<String> {
    let file = File::open(path).ok()?;
    let mut reader = BufReader::new(file);
    let mut last_prompt: Option<String> = None;
    loop {
        line_buf.clear();
        let Ok(n) = reader.read_line(line_buf) else {
            break;
        };
        if n == 0 {
            break;
        }
        let trimmed = line_buf.trim();
        if trimmed.is_empty() {
            continue;
        }
        let Ok(Value::Object(row)) = serde_json::from_str::<Value>(trimmed) else {
            continue;
        };
        let typ = row.get("type").and_then(Value::as_str).unwrap_or("");
        if typ == "last-prompt" {
            if let Some(lp) = first_str(&row, &["lastPrompt", "last_prompt"]) {
                last_prompt = Some(lp);
            }
        } else if typ == "user" && !row.contains_key("toolUseResult") {
            if let Some(content) = row
                .get("message")
                .and_then(Value::as_object)
                .and_then(|m| m.get("content"))
            {
                let text = join_text_blocks(content);
                if !text.is_empty() {
                    last_prompt = Some(text);
                }
            }
        }
    }
    last_prompt
}

/// 从 `transcript.jsonl` 提取最后一条助手回复完整多行正文（严格跳过 `thinking` 块）。
pub fn last_assistant_from_transcript(path: &Path, line_buf: &mut String) -> Option<String> {
    let file = File::open(path).ok()?;
    let mut reader = BufReader::new(file);
    let mut last_reply: Option<String> = None;
    loop {
        line_buf.clear();
        let Ok(n) = reader.read_line(line_buf) else {
            break;
        };
        if n == 0 {
            break;
        }
        let trimmed = line_buf.trim();
        if trimmed.is_empty() {
            continue;
        }
        let Ok(Value::Object(row)) = serde_json::from_str::<Value>(trimmed) else {
            continue;
        };
        let typ = row.get("type").and_then(Value::as_str).unwrap_or("");
        let role = row
            .get("role")
            .and_then(Value::as_str)
            .or_else(|| {
                row.get("message")
                    .and_then(Value::as_object)
                    .and_then(|m| m.get("role"))
                    .and_then(Value::as_str)
            })
            .unwrap_or("");
        if typ == "assistant" || role == "assistant" {
            let content_val = row
                .get("message")
                .and_then(Value::as_object)
                .and_then(|m| m.get("content"))
                .or_else(|| row.get("content"));
            if let Some(content) = content_val {
                let text = join_text_blocks(content);
                if !text.is_empty() {
                    last_reply = Some(text);
                }
            }
        }
    }
    last_reply
}

fn join_text_blocks(content: &Value) -> String {
    match content {
        Value::String(s) => s.trim().to_owned(),
        Value::Array(items) => {
            let mut parts = Vec::new();
            for item in items {
                if let Some(s) = item.as_str() {
                    let t = s.trim();
                    if !t.is_empty() {
                        parts.push(t.to_owned());
                    }
                } else if let Some(obj) = item.as_object() {
                    let typ = obj.get("type").and_then(Value::as_str).unwrap_or("");
                    if matches!(typ, "" | "text" | "output_text") {
                        if let Some(txt) = obj.get("text").and_then(Value::as_str) {
                            let t = txt.trim();
                            if !t.is_empty() {
                                parts.push(t.to_owned());
                            }
                        }
                    }
                }
            }
            parts.join("\n")
        }
        _ => String::new(),
    }
}

#[cfg(test)]
mod tests {
    use core_types::session::SessionState;

    use super::{hook_stdout_for_agent, last_assistant_from_transcript, process_hook_bytes};

    #[test]
    fn antigravity_and_claude_hook_contracts() -> Result<(), Box<dyn std::error::Error>> {
        let dir = tempfile::tempdir()?;
        assert_eq!(hook_stdout_for_agent("antigravity"), "{}\n");
        assert_eq!(hook_stdout_for_agent("claude"), "");

        // 畸形 JSON 绝不崩溃且可依据 owner_pid 回落。
        let fallback = process_hook_bytes(
            "antigravity",
            Some("PreInvocation"),
            dir.path(),
            b"{bad json",
            Some(999),
            1_765_700_000_000,
        )
        .ok_or("expected synthetic marker")?;
        assert_eq!(fallback.state, SessionState::Working);

        // Antigravity Stop + fullyIdle: false -> working + waiting_background
        let bg = process_hook_bytes(
            "antigravity",
            Some("Stop"),
            dir.path(),
            br#"{"conversationId":"conv-1","fullyIdle":false}"#,
            Some(100),
            1_765_700_001_000,
        )
        .ok_or("missing bg marker")?;
        assert_eq!(bg.state, SessionState::Working);
        assert!(bg.waiting_background);

        // Antigravity Stop + USER_CANCELED -> idle（即便 fullyIdle=false）
        let cancelled = process_hook_bytes(
            "antigravity",
            Some("Stop"),
            dir.path(),
            br#"{"conversationId":"conv-1","fullyIdle":false,"terminationReason":"USER_CANCELED"}"#,
            Some(100),
            1_765_700_002_000,
        )
        .ok_or("missing cancelled marker")?;
        assert_eq!(cancelled.state, SessionState::Idle);
        assert!(cancelled.stop_fully_idle);

        // Claude bypassPermissions 保持 working，idle_prompt 不覆盖 done。
        let bypass = process_hook_bytes(
            "claude",
            Some("PermissionRequest"),
            dir.path(),
            br#"{"session_id":"s-cl","permission_mode":"bypassPermissions","tool_name":"Bash"}"#,
            Some(200),
            1_765_700_003_000,
        )
        .ok_or("missing claude marker")?;
        assert_eq!(bypass.state, SessionState::Working);

        let done = process_hook_bytes(
            "claude",
            Some("Stop"),
            dir.path(),
            br#"{"session_id":"s-cl"}"#,
            Some(200),
            1_765_700_004_000,
        )
        .ok_or("missing done marker")?;
        assert_eq!(done.state, SessionState::Done);

        let idle_notif = process_hook_bytes(
            "claude",
            Some("Notification"),
            dir.path(),
            br#"{"session_id":"s-cl","notification_type":"idle_prompt"}"#,
            Some(200),
            1_765_700_005_000,
        )
        .ok_or("missing notif marker")?;
        assert_eq!(idle_notif.state, SessionState::Done);

        // Subagent 隔离重绑定
        let sub = process_hook_bytes(
            "claude",
            Some("SubagentStart"),
            dir.path(),
            br#"{"session_id":"root-1","agent_id":"child-9","agent_type":"explorer"}"#,
            Some(200),
            1_765_700_006_000,
        )
        .ok_or("missing sub marker")?;
        assert_eq!(sub.session_id, "child-9");
        assert_eq!(sub.parent_session_id.as_deref(), Some("root-1"));
        assert_eq!(sub.display_name.as_deref(), Some("explorer"));

        // Transcript 助手多行正文提取（排除 thinking 块）
        let tr_path = dir.path().join("tr.jsonl");
        std::fs::write(
            &tr_path,
            "{\"type\":\"assistant\",\"message\":{\"role\":\"assistant\",\"content\":[{\"type\":\"thinking\",\"text\":\"secret thought\"},{\"type\":\"text\",\"text\":\"line 1\"},{\"type\":\"output_text\",\"text\":\"line 2\"}]}}\n",
        )?;
        let mut buf = String::new();
        let asst = last_assistant_from_transcript(&tr_path, &mut buf);
        assert_eq!(asst.as_deref(), Some("line 1\nline 2"));
        Ok(())
    }
}
