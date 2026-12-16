//! `hook` 与 `statusline` 纯同步毫秒级直写快路径（`<3ms` 冷启动，零异步运行时、零网络请求、零数据库初始化）。

use std::fs::{self, File};
use std::io::{self, BufRead, BufReader, Read, Write};
use std::path::{Path, PathBuf};

use core_types::common::{
    hash_quota_identity, is_generic_status_message, marker_session_hash, now_timestamp_ms,
    parse_flex_timestamp_ms, redact_email, sanitize_agent_slug, short_summary, TimestampMs,
    DEFAULT_SUMMARY_CHARS,
};
use core_types::quota::{QuotaBucket, QuotaWindowKind, StatuslinePushPayload};
use core_types::session::{CanonicalHookEventKind, MarkerEntry, SessionState, StateConfidence};
use serde_json::{Map, Value};
use sys::fs_atomic::{write_atomic, write_atomic_mode};
use sys::process::{current_parent_pid, resolve_hook_owner_pid};

use crate::cli::{HookArgs, StatuslineArgs};

const MAX_HOOK_STDIN_BYTES: u64 = 2 << 20;
const MAX_STATUSLINE_STDIN_BYTES: u64 = 512 << 10;

/// 返回指定代理钩子契约要求的标准输出响应（`Antigravity` 要求返回合法 JSON `{}` 并退出 0）。
pub fn hook_stdout_for_agent(agent: &str) -> &'static str {
    if sanitize_agent_slug(agent) == "antigravity" {
        "{}\n"
    } else {
        ""
    }
}

/// 执行 `qingya hook` 快路径：始终先写出宿主代理期望的标准输出并宽松吞掉异常，确保绝不阻塞宿主对话。
pub fn run_hook(args: &HookArgs) {
    let mut stdout = io::stdout().lock();
    let required_out = hook_stdout_for_agent(&args.agent);
    if !required_out.is_empty() {
        if let Err(_err) = stdout.write_all(required_out.as_bytes()) {
            return;
        }
        if let Err(_err) = stdout.flush() {
            return;
        }
    }
    drop(stdout);

    let markers_dir = resolve_markers_dir(args.markers_dir.as_deref(), args.config.as_deref());
    let Some(dir) = markers_dir else {
        return;
    };

    let mut stdin_buf = Vec::with_capacity(4096);
    if io::stdin()
        .lock()
        .take(MAX_HOOK_STDIN_BYTES)
        .read_to_end(&mut stdin_buf)
        .is_err()
    {
        return;
    }

    let owner_pid = resolve_hook_owner_pid(current_parent_pid(), &args.agent);
    drop(process_hook_bytes(
        &args.agent,
        args.event.as_deref(),
        &dir,
        &stdin_buf,
        owner_pid,
        now_timestamp_ms(),
    ));
}

/// 执行 `qingya statusline` 快路径：解析状态栏标准输入中的限额快照并原子写入本地缓存目录。
pub fn run_statusline(args: &StatuslineArgs) {
    let push_dir = resolve_quota_push_dir(
        args.push_dir.as_deref(),
        args.markers_dir.as_deref(),
        args.config.as_deref(),
    );
    let Some(dir) = push_dir else {
        return;
    };

    let mut stdin_buf = Vec::with_capacity(4096);
    if io::stdin()
        .lock()
        .take(MAX_STATUSLINE_STDIN_BYTES)
        .read_to_end(&mut stdin_buf)
        .is_err()
    {
        return;
    }

    drop(process_statusline_bytes(
        args.agent.as_deref().unwrap_or(""),
        &dir,
        &stdin_buf,
        now_timestamp_ms(),
    ));
}

pub fn resolve_user_home_dir() -> Option<PathBuf> {
    std::env::var_os("HOME")
        .or_else(|| std::env::var_os("USERPROFILE"))
        .filter(|v| !v.is_empty())
        .map(PathBuf::from)
}

fn expand_tilde_path(raw: &str) -> PathBuf {
    let trimmed = raw.trim();
    if trimmed == "~" {
        if let Some(home) = resolve_user_home_dir() {
            return home;
        }
    } else if let Some(rest) = trimmed
        .strip_prefix("~/")
        .or_else(|| trimmed.strip_prefix("~\\"))
    {
        if let Some(home) = resolve_user_home_dir() {
            return home.join(rest);
        }
    }
    PathBuf::from(trimmed)
}

pub fn resolve_markers_dir(
    explicit_dir: Option<&Path>,
    config_path: Option<&Path>,
) -> Option<PathBuf> {
    if let Some(dir) = explicit_dir.filter(|p| !p.as_os_str().is_empty()) {
        return Some(expand_tilde_path(&dir.to_string_lossy()));
    }
    if let Some(legacy_env) = std::env::var("AGENT_STATUS_MARKERS_DIR")
        .ok()
        .filter(|v| !v.trim().is_empty())
    {
        return Some(expand_tilde_path(&legacy_env));
    }
    if let Some(cfg_dir) = read_json_string_key(config_path, "markers_dir") {
        return Some(expand_tilde_path(&cfg_dir));
    }
    resolve_user_home_dir().map(|home| home.join(".agent-status").join("markers"))
}

fn resolve_quota_push_dir(
    explicit_push_dir: Option<&Path>,
    explicit_markers_dir: Option<&Path>,
    config_path: Option<&Path>,
) -> Option<PathBuf> {
    if let Some(dir) = explicit_push_dir.filter(|p| !p.as_os_str().is_empty()) {
        return Some(expand_tilde_path(&dir.to_string_lossy()));
    }
    if let Some(legacy_env) = std::env::var("AGENT_STATUS_QUOTA_PUSH_DIR")
        .ok()
        .filter(|v| !v.trim().is_empty())
    {
        return Some(expand_tilde_path(&legacy_env));
    }
    if let Some(cfg_dir) = read_json_string_key(config_path, "quota_push_dir") {
        return Some(expand_tilde_path(&cfg_dir));
    }
    if let Some(markers) = explicit_markers_dir.and_then(Path::parent) {
        return Some(markers.join("quota-push"));
    }
    resolve_user_home_dir().map(|home| home.join(".agent-status").join("quota-push"))
}

fn read_json_string_key(config_path: Option<&Path>, key: &str) -> Option<String> {
    let path = config_path.filter(|p| !p.as_os_str().is_empty())?;
    let raw = fs::read(path).ok()?;
    if raw.len() > 256 * 1024 {
        return None;
    }
    let clean = raw.strip_prefix(&[0xEF, 0xBB, 0xBF]).unwrap_or(&raw);
    let parsed: Value = serde_json::from_slice(clean).ok()?;
    parsed
        .get(key)
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(str::to_owned)
}

pub fn marker_file_path(markers_dir: &Path, agent: &str, session_id: &str) -> PathBuf {
    let slug = sanitize_agent_slug(agent);
    let hash = marker_session_hash(session_id);
    markers_dir.join(slug).join(format!("{hash}.json"))
}

pub fn read_marker_file(path: &Path) -> Option<MarkerEntry> {
    let raw = fs::read(path).ok()?;
    if raw.is_empty() {
        return None;
    }
    let mut entry: MarkerEntry = serde_json::from_slice(&raw).ok()?;
    entry.agent = sanitize_agent_slug(&entry.agent);
    entry.session_id = entry.session_id.trim().to_owned();
    if entry.session_id.is_empty() {
        return None;
    }
    Some(entry)
}

pub fn write_marker_atomic(markers_dir: &Path, mut entry: MarkerEntry) -> Option<PathBuf> {
    entry.agent = sanitize_agent_slug(&entry.agent);
    entry.session_id = entry.session_id.trim().to_owned();
    if entry.session_id.is_empty() {
        return None;
    }
    if entry.state != SessionState::Confirm {
        entry.attention_reason = None;
    }
    let target = marker_file_path(markers_dir, &entry.agent, &entry.session_id);
    let mut bytes = serde_json::to_vec(&entry).ok()?;
    bytes.push(b'\n');
    write_atomic(&target, &bytes).ok()?;
    Some(target)
}

#[derive(Debug, Clone)]
struct NormalizedHook {
    agent: String,
    session_id: String,
    parent_session_id: Option<String>,
    kind: CanonicalHookEventKind,
    attention_reason: Option<String>,
    cwd: Option<String>,
    display_name: Option<String>,
    tool_name: Option<String>,
    prompt_text: Option<String>,
    message_text: Option<String>,
    last_assistant_message: Option<String>,
    reason: Option<String>,
    transcript_path: Option<String>,
    is_cancel: bool,
    waiting_background: bool,
    stop_fully_idle: bool,
    pid: Option<u32>,
}

pub fn process_hook_bytes(
    agent: &str,
    explicit_event: Option<&str>,
    markers_dir: &Path,
    stdin_bytes: &[u8],
    owner_pid: Option<u32>,
    now_ms: TimestampMs,
) -> Option<MarkerEntry> {
    let clean_stdin = stdin_bytes
        .strip_prefix(&[0xEF, 0xBB, 0xBF])
        .unwrap_or(stdin_bytes);
    let raw_map: Map<String, Value> = if clean_stdin.iter().all(|b| b.is_ascii_whitespace()) {
        Map::new()
    } else {
        match serde_json::from_slice::<Value>(clean_stdin).ok()? {
            Value::Object(m) => m,
            _ => Map::new(),
        }
    };

    let ev = normalize_hook_payload(agent, explicit_event, &raw_map, owner_pid)?;
    apply_normalized_hook(markers_dir, ev, now_ms)
}

fn first_string<'a>(map: &'a Map<String, Value>, keys: &[&str]) -> Option<&'a str> {
    for key in keys {
        if let Some(s) = map
            .get(*key)
            .and_then(Value::as_str)
            .map(str::trim)
            .filter(|v| !v.is_empty())
        {
            return Some(s);
        }
    }
    None
}

fn normalize_hook_payload(
    agent: &str,
    explicit_event: Option<&str>,
    raw: &Map<String, Value>,
    owner_pid: Option<u32>,
) -> Option<NormalizedHook> {
    let mut slug = sanitize_agent_slug(agent);
    if slug == "unknown" {
        slug = first_string(raw, &["agent"])
            .map(sanitize_agent_slug)
            .filter(|s| s != "unknown")
            .unwrap_or_else(|| String::from("claude"));
    }

    let raw_event = explicit_event
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .or_else(|| {
            first_string(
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
        .unwrap_or("");

    let mut session_id = first_string(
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
    .map(str::to_owned);

    let mut parent_id = first_string(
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
    .map(str::to_owned);

    let subagent_id = first_string(
        raw,
        &[
            "agent_id",
            "agentId",
            "subagent_id",
            "subagentId",
            "subagent_session_id",
        ],
    );
    let cwd = first_string(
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
    .map(str::to_owned);
    let tool_name = first_string(raw, &["tool_name", "toolName", "tool"]).map(str::to_owned);
    let prompt_text = first_string(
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
    .map(str::to_owned);
    let transcript_path =
        first_string(raw, &["transcript_path", "transcriptPath"]).map(str::to_owned);
    let notif_type = first_string(
        raw,
        &["notification_type", "notificationType", "notification_kind"],
    )
    .unwrap_or("");
    let message = first_string(raw, &["message", "title", "summary"]).unwrap_or("");
    let last_assistant_message = first_string(
        raw,
        &[
            "last_assistant_message",
            "lastAssistantMessage",
            "assistant_message",
            "assistantMessage",
        ],
    )
    .map(str::to_owned);
    let reason = first_string(
        raw,
        &[
            "reason",
            "stop_reason",
            "stopReason",
            "termination_reason",
            "terminationReason",
        ],
    )
    .map(str::to_owned);
    let err_text = first_string(raw, &["error", "error_message", "errorMessage"]).unwrap_or("");
    let perm_mode = first_string(
        raw,
        &[
            "permission_mode",
            "permissionMode",
            "approval_mode",
            "approvalMode",
        ],
    )
    .unwrap_or("");
    let subagent_name = first_string(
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
    .map(str::to_owned);

    let low_event = raw_event.trim().to_ascii_lowercase();
    let is_subagent_scoped = matches!(
        low_event.as_str(),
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
    );

    let mut display_name: Option<String> = None;
    if is_subagent_scoped {
        if let (Some(sub_id), Some(cur_sid)) = (subagent_id, session_id.as_deref()) {
            if sub_id != cur_sid {
                parent_id = Some(cur_sid.to_owned());
                session_id = Some(sub_id.to_owned());
                display_name = subagent_name;
            }
        }
    }

    let resolved_session_id = match session_id {
        Some(sid) if !sid.is_empty() => sid,
        _ => match (cwd.as_deref(), owner_pid) {
            (Some(c), Some(pid)) if pid > 0 => {
                let h = marker_session_hash(c);
                let short = h.get(..8).unwrap_or(&h);
                format!("{slug}-{short}-{pid}")
            }
            (Some(c), _) => {
                let h = marker_session_hash(c);
                let short = h.get(..12).unwrap_or(&h);
                format!("{slug}-{short}")
            }
            (None, Some(pid)) if pid > 0 => format!("{slug}-pid-{pid}"),
            _ => return None,
        },
    };

    let mut kind = CanonicalHookEventKind::Noop;
    let mut attention_reason: Option<String> = None;
    let mut is_cancel = false;
    let mut waiting_background = false;
    let mut stop_fully_idle = false;

    match low_event.as_str() {
        "sessionstart" | "session_start" | "agentspawn" | "agent_spawn" => {
            kind = CanonicalHookEventKind::SessionStart;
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
        | "subagent_start" => {
            kind = CanonicalHookEventKind::TurnStart;
        }
        "pretooluse" | "pre_tool_use" | "beforetool" | "before_tool" => {
            kind = CanonicalHookEventKind::ToolStart;
        }
        "posttooluse" | "post_tool_use" | "aftertool" | "after_tool" => {
            kind = CanonicalHookEventKind::ToolEnd;
        }
        "posttoolusefailure" | "post_tool_use_failure" => {
            kind = CanonicalHookEventKind::ToolFail;
        }
        "permissionrequest" | "permission_request" => {
            if permission_needs_human(perm_mode) {
                kind = CanonicalHookEventKind::ConfirmNeeded;
                attention_reason = Some(infer_attention_reason(
                    tool_name.as_deref().unwrap_or(""),
                    notif_type,
                    message,
                ));
            } else {
                kind = CanonicalHookEventKind::ToolStart;
            }
        }
        "permissionresolved" | "permission_resolved" => {
            kind = CanonicalHookEventKind::ConfirmResolved;
        }
        "notification" => {
            let (k, r, c) = classify_notification_event(
                notif_type,
                message,
                tool_name.as_deref().unwrap_or(""),
            );
            kind = k;
            attention_reason = r;
            is_cancel = c;
        }
        "stop" | "subagentstop" | "subagent_stop" | "afteragent" | "after_agent" | "agentstop"
        | "agent_stop" | "postresponse" | "post_response" | "taskcomplete" | "task_complete" => {
            kind = CanonicalHookEventKind::TurnDone;
            let reason_str = reason.as_deref().unwrap_or("");
            is_cancel = is_cancel_reason(reason_str) || is_cancel_reason(message);
            let has_err = reason_str.trim().eq_ignore_ascii_case("error") || !err_text.is_empty();
            let (has_bg, confirmed_idle) = inspect_turn_end_background_state(raw);
            if !is_cancel && !has_err && has_bg {
                waiting_background = true;
            } else if confirmed_idle || is_cancel {
                stop_fully_idle = true;
            }
        }
        "stopfailure" | "stop_failure" | "taskcancel" | "task_cancel" => {
            kind = CanonicalHookEventKind::TurnDone;
            is_cancel = true;
        }
        "sessionend" | "session_end" => {
            kind = CanonicalHookEventKind::SessionEnd;
        }
        _ => {}
    }

    Some(NormalizedHook {
        agent: slug,
        session_id: resolved_session_id,
        parent_session_id: parent_id,
        kind,
        attention_reason,
        cwd,
        display_name,
        tool_name,
        prompt_text,
        message_text: (!message.trim().is_empty()).then(|| message.to_owned()),
        last_assistant_message,
        reason,
        transcript_path,
        is_cancel,
        waiting_background,
        stop_fully_idle,
        pid: owner_pid.filter(|p| *p > 0),
    })
}

fn inspect_turn_end_background_state(raw: &Map<String, Value>) -> (bool, bool) {
    for key in ["fullyIdle", "fully_idle"] {
        if let Some(flag) = raw.get(key).and_then(Value::as_bool) {
            return if !flag { (true, false) } else { (false, true) };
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
        if raw
            .get(key)
            .and_then(Value::as_f64)
            .is_some_and(|n| n > 0.0)
        {
            return (true, false);
        }
    }
    (false, false)
}

fn permission_needs_human(mode: &str) -> bool {
    let cleaned: String = mode
        .trim()
        .chars()
        .filter(|c| *c != '_' && *c != '-')
        .map(|c| c.to_ascii_lowercase())
        .collect();
    !matches!(
        cleaned.as_str(),
        "bypasspermissions" | "bypass" | "acceptedits" | "dontask" | "allow" | "auto"
    )
}

fn is_cancel_reason(reason: &str) -> bool {
    let low = reason.trim().to_ascii_lowercase();
    if low.is_empty() {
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
    .any(|kw| low.contains(kw))
}

fn classify_notification_event(
    notif_type: &str,
    message: &str,
    tool_name: &str,
) -> (CanonicalHookEventKind, Option<String>, bool) {
    let nt = notif_type.trim().to_ascii_lowercase();
    let body = format!("{message} {nt}").to_ascii_lowercase();

    if is_cancel_reason(message)
        || is_cancel_reason(&nt)
        || body.contains("request interrupted")
        || body.contains("interrupted by user")
    {
        return (CanonicalHookEventKind::TurnDone, None, true);
    }

    let needs_confirm = nt == "permission_prompt"
        || nt == "elicitation_dialog"
        || nt == "toolpermission"
        || nt == "tool_permission"
        || nt.contains("permission")
        || nt.contains("elicitation")
        || nt.contains("approval")
        || (nt.is_empty()
            && (body.contains("permission")
                || body.contains("approval")
                || body.contains("需要确认")
                || body.contains("等待审批")
                || (body.contains("allow") && body.contains("deny"))));

    if needs_confirm {
        return (
            CanonicalHookEventKind::ConfirmNeeded,
            Some(infer_attention_reason(tool_name, notif_type, message)),
            false,
        );
    }
    (CanonicalHookEventKind::Noop, None, false)
}

fn infer_attention_reason(tool_name: &str, notif_type: &str, message: &str) -> String {
    let nt = notif_type.trim().to_ascii_lowercase();
    let tool = tool_name.trim().to_ascii_lowercase();
    let msg = message.trim().to_ascii_lowercase();

    if nt.contains("elicitation")
        || tool.contains("askuser")
        || tool.contains("user_input")
        || msg.contains("question")
    {
        String::from("等待用户提问")
    } else if tool.contains("plan") || msg.contains("plan") {
        String::from("等待方案审批")
    } else if matches!(tool.as_str(), "bash" | "shell" | "exec")
        || tool.contains("command")
        || tool.contains("terminal")
    {
        String::from("等待命令审批")
    } else if matches!(tool.as_str(), "write" | "edit" | "multiedit")
        || tool.contains("patch")
        || tool.contains("file")
    {
        String::from("等待文件修改审批")
    } else if !tool.is_empty() {
        String::from("等待工具审批")
    } else if nt.contains("permission") || msg.contains("permission") || msg.contains("approval") {
        String::from("等待权限审批")
    } else {
        String::from("等待确认")
    }
}

fn apply_normalized_hook(
    markers_dir: &Path,
    ev: NormalizedHook,
    now_ms: TimestampMs,
) -> Option<MarkerEntry> {
    let target_path = marker_file_path(markers_dir, &ev.agent, &ev.session_id);
    let prev = read_marker_file(&target_path);

    let cwd = ev
        .cwd
        .filter(|s| !s.trim().is_empty())
        .or_else(|| prev.as_ref().and_then(|p| p.cwd.clone()));

    let display_name = ev
        .display_name
        .filter(|s| !s.trim().is_empty())
        .or_else(|| {
            cwd.as_deref()
                .and_then(|c| Path::new(c).file_name())
                .and_then(|n| n.to_str())
                .filter(|s| !s.is_empty())
                .map(str::to_owned)
        })
        .or_else(|| prev.as_ref().and_then(|p| p.display_name.clone()))
        .unwrap_or_else(|| ev.session_id.chars().take(24).collect());

    let mut msg = prev
        .as_ref()
        .and_then(|p| p.message.clone())
        .filter(|m| !is_generic_status_message(m))
        .unwrap_or_default();

    let mut last_asst = prev.as_ref().and_then(|p| p.last_assistant_message.clone());

    let parent_id = ev
        .parent_session_id
        .filter(|s| !s.trim().is_empty() && s.trim() != ev.session_id)
        .or_else(|| {
            prev.as_ref()
                .and_then(|p| p.parent_session_id.clone())
                .filter(|s| !s.trim().is_empty() && s.trim() != ev.session_id)
        });

    let transcript_info = ev
        .transcript_path
        .as_deref()
        .map(scan_transcript_tail)
        .unwrap_or_default();

    let prompt_text = ev
        .prompt_text
        .filter(|s| !s.trim().is_empty())
        .or(transcript_info.last_prompt)
        .unwrap_or_default();

    // 优先采用钩子载荷直传的 `last_assistant_message`，未提供时再回退 transcript 尾部解析。
    if let Some(asst) = ev
        .last_assistant_message
        .filter(|s| !s.trim().is_empty())
        .or(transcript_info.last_assistant)
    {
        last_asst = Some(asst);
    }

    let state: SessionState;
    let mut attention_reason: Option<String> = None;
    let mut stop_fully_idle = false;
    let mut waiting_bg = false;

    match ev.kind {
        CanonicalHookEventKind::SessionStart => {
            state = SessionState::Idle;
            if prev.is_none() {
                msg.clear();
            }
        }
        CanonicalHookEventKind::TurnStart => {
            state = SessionState::Working;
            let raw_candidate = if !prompt_text.trim().is_empty() {
                prompt_text.as_str()
            } else {
                ev.message_text.as_deref().unwrap_or("")
            };
            let sum = short_summary(raw_candidate, DEFAULT_SUMMARY_CHARS);
            if !sum.is_empty() && (!is_generic_status_message(&sum) || msg.is_empty()) {
                msg = sum;
            }
        }
        CanonicalHookEventKind::ToolStart
        | CanonicalHookEventKind::ToolEnd
        | CanonicalHookEventKind::ToolFail
        | CanonicalHookEventKind::ConfirmResolved => {
            state = SessionState::Working;
            if msg.is_empty() {
                if let Some(tool) = ev.tool_name.as_deref() {
                    msg = short_summary(tool, DEFAULT_SUMMARY_CHARS);
                }
            }
        }
        CanonicalHookEventKind::ConfirmNeeded => {
            state = SessionState::Confirm;
            let reason = ev
                .attention_reason
                .unwrap_or_else(|| String::from("等待确认"));
            if msg.is_empty() {
                msg.clone_from(&reason);
            }
            attention_reason = Some(reason);
        }
        CanonicalHookEventKind::TurnDone => {
            if ev.is_cancel {
                state = SessionState::Idle;
                stop_fully_idle = true;
            } else if ev.waiting_background {
                state = SessionState::Working;
                waiting_bg = true;
            } else {
                state = SessionState::Done;
                stop_fully_idle = ev.stop_fully_idle;
            }
            if msg.is_empty() {
                let sum = short_summary(&prompt_text, DEFAULT_SUMMARY_CHARS);
                if !sum.is_empty() {
                    msg = sum;
                } else if ev.is_cancel {
                    if let Some(r) = ev.reason.as_deref() {
                        msg = short_summary(r, DEFAULT_SUMMARY_CHARS);
                    }
                } else if waiting_bg {
                    msg = String::from("等待后台任务");
                }
            }
        }
        CanonicalHookEventKind::SessionEnd => {
            state = SessionState::Idle;
            stop_fully_idle = true;
        }
        CanonicalHookEventKind::Noop => {
            if let Some(p) = prev.as_ref() {
                state = p.state;
                attention_reason = p.attention_reason.clone();
                stop_fully_idle = p.stop_fully_idle;
                waiting_bg = p.waiting_background;
            } else {
                state = SessionState::Idle;
            }
            if msg.is_empty() {
                let sum = short_summary(&prompt_text, DEFAULT_SUMMARY_CHARS);
                if !sum.is_empty() {
                    msg = sum;
                }
            }
        }
    }

    let pid = ev.pid.or_else(|| prev.as_ref().and_then(|p| p.pid));
    let source = Some(format!("{}-hook", ev.agent));

    let entry = MarkerEntry {
        agent: ev.agent,
        session_id: ev.session_id,
        parent_session_id: parent_id,
        state,
        confidence: StateConfidence::Exact,
        attention_reason,
        display_name: Some(display_name),
        message: (!msg.is_empty()).then_some(msg),
        last_assistant_message: last_asst,
        cwd,
        pid,
        source,
        updated_at: now_ms,
        pending_approvals: if state == SessionState::Confirm { 1 } else { 0 },
        stop_fully_idle,
        waiting_background: waiting_bg,
    };

    write_marker_atomic(markers_dir, entry.clone())?;
    Some(entry)
}

#[derive(Default)]
struct TranscriptTail {
    last_prompt: Option<String>,
    last_assistant: Option<String>,
}

/// 单遍流式扫描对话记录文件并复用同一行缓冲区（`line.clear()`），提取最近一条提示词摘要源与助手回复。
fn scan_transcript_tail(path_str: &str) -> TranscriptTail {
    let mut tail = TranscriptTail::default();
    if path_str.trim().is_empty() {
        return tail;
    }
    let Ok(file) = File::open(path_str) else {
        return tail;
    };
    let mut reader = BufReader::new(file);
    let mut line = String::with_capacity(4096);

    loop {
        line.clear();
        let Ok(n) = reader.read_line(&mut line) else {
            break;
        };
        if n == 0 {
            break;
        }
        let trimmed = line.trim();
        if trimmed.is_empty() {
            continue;
        }
        let Ok(Value::Object(row)) = serde_json::from_str::<Value>(trimmed) else {
            continue;
        };
        let row_type = row.get("type").and_then(Value::as_str).unwrap_or("");
        if row_type == "last-prompt" {
            if let Some(p) = row
                .get("lastPrompt")
                .and_then(Value::as_str)
                .map(str::trim)
                .filter(|s| !s.is_empty())
            {
                tail.last_prompt = Some(p.to_owned());
            }
            continue;
        }
        let msg_obj = row.get("message").and_then(Value::as_object);
        if row_type == "user" && !row.contains_key("toolUseResult") {
            if let Some(txt) = msg_obj.and_then(extract_claude_message_text) {
                tail.last_prompt = Some(txt);
            }
            continue;
        }
        let role = msg_obj
            .and_then(|m| m.get("role"))
            .and_then(Value::as_str)
            .or_else(|| row.get("role").and_then(Value::as_str))
            .unwrap_or("");
        if row_type == "assistant" || role == "assistant" {
            if let Some(txt) = msg_obj.and_then(extract_claude_message_text) {
                tail.last_assistant = Some(txt);
            }
        }
    }
    tail
}

fn extract_claude_message_text(msg: &Map<String, Value>) -> Option<String> {
    match msg.get("content")? {
        Value::String(s) => {
            let t = s.trim();
            (!t.is_empty()).then(|| t.to_owned())
        }
        Value::Array(items) => {
            let mut parts = Vec::new();
            for item in items {
                let Some(obj) = item.as_object() else {
                    continue;
                };
                let typ = obj.get("type").and_then(Value::as_str).unwrap_or("");
                if matches!(typ, "" | "text" | "output_text") {
                    if let Some(txt) = obj
                        .get("text")
                        .and_then(Value::as_str)
                        .filter(|s| !s.trim().is_empty())
                    {
                        parts.push(txt);
                    }
                }
            }
            let joined = parts.join("\n");
            let trimmed = joined.trim();
            (!trimmed.is_empty()).then(|| trimmed.to_owned())
        }
        _ => None,
    }
}

pub fn process_statusline_bytes(
    agent: &str,
    push_dir: &Path,
    stdin_bytes: &[u8],
    now_ms: TimestampMs,
) -> Option<PathBuf> {
    let clean_stdin = stdin_bytes
        .strip_prefix(&[0xEF, 0xBB, 0xBF])
        .unwrap_or(stdin_bytes);
    if clean_stdin.iter().all(|b| b.is_ascii_whitespace()) {
        return None;
    }
    let Value::Object(raw) = serde_json::from_slice::<Value>(clean_stdin).ok()? else {
        return None;
    };

    let mut slug = sanitize_agent_slug(agent);
    if slug == "unknown" {
        let is_agy = raw
            .get("product")
            .and_then(Value::as_str)
            .is_some_and(|p| p.eq_ignore_ascii_case("antigravity"))
            || raw.get("quota").is_some();
        if is_agy {
            slug = String::from("antigravity");
        } else if raw.get("rate_limits").is_some() {
            slug = String::from("claude");
        }
    }

    let payload = match slug.as_str() {
        "claude" => parse_claude_statusline(&raw, now_ms)?,
        "antigravity" => parse_antigravity_statusline(&raw, now_ms)?,
        _ => return None,
    };

    let target = push_dir.join(format!("{}.json", sanitize_agent_slug(&payload.agent)));
    let mut bytes = serde_json::to_vec(&payload).ok()?;
    bytes.push(b'\n');
    write_atomic_mode(&target, &bytes, 0o600).ok()?;
    Some(target)
}

fn json_number_as_f64(val: &Value) -> Option<f64> {
    match val {
        Value::Number(n) => n.as_f64().filter(|f| f.is_finite()),
        Value::String(s) => s.trim().parse::<f64>().ok().filter(|f| f.is_finite()),
        _ => None,
    }
}

fn resolve_email_account(email: Option<&str>) -> (Option<String>, Option<String>) {
    match email.map(str::trim).filter(|e| !e.is_empty()) {
        Some(e) => {
            let key = format!(
                "email:{}",
                hash_quota_identity("email", &e.to_ascii_lowercase())
            );
            let label = redact_email(e);
            (Some(key), (!label.is_empty()).then_some(label))
        }
        None => (Some(String::from("default")), None),
    }
}

fn parse_claude_statusline(
    raw: &Map<String, Value>,
    now_ms: TimestampMs,
) -> Option<StatuslinePushPayload> {
    let rl = raw.get("rate_limits")?.as_object()?;
    let mut buckets = Vec::with_capacity(2);

    if let Some(fh) = rl.get("five_hour").and_then(Value::as_object) {
        if let Some(used) = fh.get("used_percentage").and_then(json_number_as_f64) {
            let resets = fh.get("resets_at").and_then(parse_flex_timestamp_ms);
            buckets.push(QuotaBucket::from_used_pct(
                "five_hour",
                None,
                "5h Limit",
                QuotaWindowKind::FiveHours,
                Some(300),
                used,
                resets,
            ));
        }
    }

    if let Some(sd) = rl.get("seven_day").and_then(Value::as_object) {
        if let Some(used) = sd.get("used_percentage").and_then(json_number_as_f64) {
            let resets = sd.get("resets_at").and_then(parse_flex_timestamp_ms);
            buckets.push(QuotaBucket::from_used_pct(
                "seven_day",
                None,
                "Weekly Limit",
                QuotaWindowKind::Weekly,
                Some(10_080),
                used,
                resets,
            ));
        }
    }

    if buckets.is_empty() {
        return None;
    }

    let email = first_string(raw, &["email"])
        .or_else(|| {
            raw.get("account")
                .and_then(Value::as_object)
                .and_then(|acc| first_string(acc, &["email", "emailAddress"]))
        })
        .or_else(|| {
            raw.get("user")
                .and_then(Value::as_object)
                .and_then(|u| first_string(u, &["email", "emailAddress"]))
        });
    let (account_key, account_label) = resolve_email_account(email);

    Some(StatuslinePushPayload {
        agent: String::from("claude"),
        account_key,
        account_label,
        plan_tier: None,
        buckets,
        captured_at: now_ms,
    })
}

fn parse_antigravity_statusline(
    raw: &Map<String, Value>,
    now_ms: TimestampMs,
) -> Option<StatuslinePushPayload> {
    let email = first_string(raw, &["email"]);
    let plan_tier = first_string(raw, &["plan_tier"]).map(str::to_owned);
    let mut buckets = Vec::new();

    if let Some(q_map) = raw.get("quota").and_then(Value::as_object) {
        for (id, val) in q_map {
            let Some(bm) = val.as_object() else {
                continue;
            };
            if bm.get("disabled").and_then(Value::as_bool) == Some(true) {
                continue;
            }
            let Some(frac) = bm.get("remaining_fraction").and_then(json_number_as_f64) else {
                continue;
            };
            let resets = bm
                .get("reset_time")
                .and_then(parse_flex_timestamp_ms)
                .or_else(|| {
                    bm.get("reset_in_seconds")
                        .and_then(json_number_as_f64)
                        .filter(|sec| *sec > 0.0)
                        .map(|sec| now_ms.saturating_add((sec * 1000.0) as i64))
                });

            let (win, mins, label) = classify_antigravity_bucket(id);
            let group = infer_antigravity_group(id);
            let mut bucket =
                QuotaBucket::from_remaining_pct(id, group, label, win, mins, frac * 100.0, resets);
            if frac >= 0.9999 && resets.is_none() {
                bucket.idle = true;
            }
            buckets.push(bucket);
        }
    }

    if buckets.is_empty() && email.is_none() && plan_tier.is_none() {
        return None;
    }

    let (account_key, account_label) = resolve_email_account(email);
    Some(StatuslinePushPayload {
        agent: String::from("antigravity"),
        account_key,
        account_label,
        plan_tier,
        buckets,
        captured_at: now_ms,
    })
}

fn classify_antigravity_bucket(id: &str) -> (QuotaWindowKind, Option<u32>, String) {
    let low = id.trim().to_ascii_lowercase();
    if low.contains("5h") {
        (
            QuotaWindowKind::FiveHours,
            Some(300),
            String::from("5h Limit"),
        )
    } else if low.contains("weekly") || low.contains("7d") {
        (
            QuotaWindowKind::Weekly,
            Some(10_080),
            String::from("Weekly Limit"),
        )
    } else if low.contains("daily") {
        (
            QuotaWindowKind::Daily,
            Some(1_440),
            String::from("Daily Limit"),
        )
    } else if low.contains("monthly") {
        (
            QuotaWindowKind::Monthly,
            Some(43_200),
            String::from("Monthly Limit"),
        )
    } else {
        (QuotaWindowKind::Other, None, id.to_owned())
    }
}

fn infer_antigravity_group(id: &str) -> Option<String> {
    let low = id.to_ascii_lowercase();
    if low.starts_with("gemini") {
        Some(String::from("Gemini Models"))
    } else if low.starts_with("3p") || low.contains("claude") || low.contains("gpt") {
        Some(String::from("Claude and GPT models"))
    } else {
        None
    }
}

#[cfg(test)]
mod tests {
    use core_types::quota::StatuslinePushPayload;
    use core_types::session::SessionState;

    use crate::fastpath::{
        hook_stdout_for_agent, process_hook_bytes, process_statusline_bytes, read_marker_file,
    };

    #[test]
    fn hook_fastpath_writes_atomic_markers_and_handles_dialects(
    ) -> Result<(), Box<dyn std::error::Error>> {
        assert_eq!(hook_stdout_for_agent("antigravity"), "{}\n");
        assert_eq!(hook_stdout_for_agent("claude"), "");

        let dir = tempfile::tempdir()?;
        let now = 1_765_719_590_000;

        let turn_start = br#"{
            "hook_event_name": "UserPromptSubmit",
            "session_id": "sess-alpha",
            "cwd": "/workspace/qingya",
            "prompt": "Rewrite backend in Rust\nwith zero dynamic deps"
        }"#;
        let entry1 = process_hook_bytes("claude", None, dir.path(), turn_start, Some(4242), now)
            .ok_or("expected turn_start marker")?;
        assert_eq!(entry1.state, SessionState::Working);
        assert_eq!(entry1.display_name.as_deref(), Some("qingya"));
        assert_eq!(entry1.message.as_deref(), Some("Rewrite backend in Rust"));

        let perm_req = br#"{
            "hook_event_name": "PermissionRequest",
            "session_id": "sess-alpha",
            "tool_name": "Bash",
            "permission_mode": "default"
        }"#;
        let entry2 =
            process_hook_bytes("claude", None, dir.path(), perm_req, Some(4242), now + 100)
                .ok_or("expected confirm marker")?;
        assert_eq!(entry2.state, SessionState::Confirm);
        assert_eq!(entry2.attention_reason.as_deref(), Some("等待命令审批"));

        // Antigravity Stop with fullyIdle=false must remain Working
        let bg_stop = br#"{
            "event": "Stop",
            "session_id": "sess-alpha",
            "fullyIdle": false
        }"#;
        let entry3 = process_hook_bytes(
            "antigravity",
            None,
            dir.path(),
            bg_stop,
            Some(4242),
            now + 200,
        )
        .ok_or("expected background working marker")?;
        assert_eq!(entry3.state, SessionState::Working);
        assert!(entry3.waiting_background);

        let done_stop = br#"{
            "event": "Stop",
            "session_id": "sess-alpha",
            "fullyIdle": true
        }"#;
        let entry4 = process_hook_bytes(
            "antigravity",
            None,
            dir.path(),
            done_stop,
            Some(4242),
            now + 300,
        )
        .ok_or("expected done marker")?;
        assert_eq!(entry4.state, SessionState::Done);
        assert!(entry4.stop_fully_idle);

        let on_disk = read_marker_file(&crate::fastpath::marker_file_path(
            dir.path(),
            "antigravity",
            "sess-alpha",
        ))
        .ok_or("expected marker on disk")?;
        assert_eq!(on_disk.state, SessionState::Done);
        Ok(())
    }

    #[test]
    fn statusline_fastpath_writes_redacted_quota_push() -> Result<(), Box<dyn std::error::Error>> {
        let dir = tempfile::tempdir()?;
        let now = 1_765_719_590_000;
        let payload = br#"{
            "product": "antigravity",
            "email": "alice@example.com",
            "plan_tier": "ultra",
            "quota": {
                "gemini-5h": { "remaining_fraction": 0.75, "reset_in_seconds": 3600 }
            }
        }"#;
        let written_path = process_statusline_bytes("antigravity", dir.path(), payload, now)
            .ok_or("expected statusline file")?;
        let raw = std::fs::read_to_string(&written_path)?;
        assert!(!raw.contains("alice@example.com"));
        let parsed: StatuslinePushPayload = serde_json::from_str(&raw)?;
        assert_eq!(parsed.account_label.as_deref(), Some("al***@example.com"));
        assert_eq!(parsed.buckets.len(), 1);
        Ok(())
    }

    #[test]
    fn hook_fastpath_bom_pending_approvals_self_parent_and_claude_email(
    ) -> Result<(), Box<dyn std::error::Error>> {
        let dir = tempfile::tempdir()?;
        let now = 1_765_719_600_000;

        // UTF-8 BOM + 直接提取 last_assistant_message + 拒绝自父级引用
        let bom_stop = "\u{FEFF}{\"hook_event_name\":\"Stop\",\"session_id\":\"sess-bom\",\"parent_session_id\":\"sess-bom\",\"cwd\":\"/work/app\",\"last_assistant_message\":\"Final summary line\\nsecond line\"}";
        let stop_entry = process_hook_bytes(
            "claude",
            None,
            dir.path(),
            bom_stop.as_bytes(),
            Some(5151),
            now,
        )
        .ok_or("expected bom stop marker")?;
        assert_eq!(stop_entry.state, SessionState::Done);
        assert!(stop_entry
            .last_assistant_message
            .as_deref()
            .is_some_and(|m| m.contains("Final summary line")));
        assert!(stop_entry.parent_session_id.is_none());

        // PermissionRequest 必须置 pending_approvals = 1
        let perm = br#"{"hook_event_name":"PermissionRequest","session_id":"sess-bom","tool_name":"Write"}"#;
        let perm_entry =
            process_hook_bytes("claude", None, dir.path(), perm, Some(5151), now + 50)
                .ok_or("expected confirm marker")?;
        assert_eq!(perm_entry.state, SessionState::Confirm);
        assert_eq!(perm_entry.pending_approvals, 1);

        // Claude statusline 嵌套 user.email 脱敏
        let claude_sl = br#"{
            "user": { "email": "dev@corp.io" },
            "rate_limits": {
                "five_hour": { "used_percentage": 40.0 }
            }
        }"#;
        let written = process_statusline_bytes("claude", dir.path(), claude_sl, now + 100)
            .ok_or("expected claude statusline push")?;
        let raw = std::fs::read_to_string(&written)?;
        assert!(!raw.contains("dev@corp.io"));
        let parsed: StatuslinePushPayload = serde_json::from_str(&raw)?;
        assert_eq!(parsed.account_label.as_deref(), Some("de***@corp.io"));
        Ok(())
    }
}
