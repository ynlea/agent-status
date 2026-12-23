//! 结构化日志状态采集器（Cline / Roo / Kilo `ui_messages.json`）与全渠道被动文件/SQLite WAL 推断状态扫描器。

use std::collections::BTreeMap;
use std::fs::{self, File};
use std::io::{BufRead, BufReader, Read, Seek, SeekFrom};
use std::path::{Path, PathBuf};

use core_types::common::{
    marker_session_hash, short_summary, TimestampMs, DEFAULT_SUMMARY_CHARS,
};
use core_types::session::{Session, SessionState, StateConfidence};
use foldhash::{HashMap, HashMapExt};
use serde_json::{Map, Value};

use crate::agents::dsh_kimi::dsh_parent_session_id;
use crate::liveness::{enforce_inferred_semantics, SESSION_IDLE_DROP_TTL_MS};
use crate::summary::{choose_preferred_session_title, clean_session_title_candidate};
use crate::usage_common::{
    file_mtime_ms, file_mtime_ns, first_i64, first_str, is_zstd_magic, open_readonly_sqlite,
    parse_flexible_timestamp_ms, parse_time_field_ms, probe_sqlite_fingerprint,
    read_jsonl_incremental, sqlite_column_exists, sqlite_table_exists, stat_with_wal,
    unix_smart_time_ms, MultiFrameZstdReader, SqliteFingerprint, DEFAULT_ZSTD_STREAM_MAX_BYTES,
};
use crate::{ProviderError, StateProvider};

const CLINE_WORKING_TTL_MS: i64 = 5 * 60 * 1_000;
const CLINE_CONFIRM_TTL_MS: i64 = 30 * 60 * 1_000;
const CLINE_DONE_TTL_MS: i64 = 10 * 60 * 1_000;
const DSH_WORKING_TTL_MS: i64 = 10 * 60 * 1_000;
const PASSIVE_WORKING_TTL_MS: i64 = 2 * 60 * 1_000;
const PI_PASSIVE_REVIVE_MS: i64 = 45 * 1_000;
const MAX_STATE_CACHE_ENTRIES: usize = 512;

/// DeepSeek Harness 单文件增量状态游标（按完整 Zstd 帧或 JSONL 行偏移续读）。
#[derive(Debug, Clone)]
struct DshStateCursor {
    file_size: u64,
    mtime_ns: i64,
    committed_offset: u64,
    is_zstd: bool,
    state: DshParsedState,
}

#[derive(Debug, Clone)]
struct DshParsedState {
    session_id: String,
    parent_session_id: Option<String>,
    cwd: Option<String>,
    title: String,
    last_prompt: String,
    last_assistant: String,
    started_at_ms: Option<TimestampMs>,
    last_ts_ms: TimestampMs,
    state: SessionState,
    attention_reason: Option<String>,
    pending_approvals: BTreeMap<String, String>,
    seed_length: i64,
    has_session_header: bool,
}

/// 文件/SQLite 慢速状态扫描指纹缓存（上限 512 项，防止低频扫描重复读取未变文件）。
#[derive(Debug, Default)]
pub struct StateScanCache {
    file_sessions: HashMap<PathBuf, ((u64, i64), Option<Session>)>,
    sqlite_sessions: HashMap<PathBuf, (SqliteFingerprint, Vec<Session>)>,
    dsh_sessions: HashMap<PathBuf, DshStateCursor>,
}

impl StateScanCache {
    pub fn new() -> Self {
        Self {
            file_sessions: HashMap::with_capacity(64),
            sqlite_sessions: HashMap::with_capacity(16),
            dsh_sessions: HashMap::with_capacity(32),
        }
    }

    fn insert_dsh(&mut self, path: PathBuf, cursor: DshStateCursor) {
        if self.dsh_sessions.len() >= MAX_STATE_CACHE_ENTRIES
            && !self.dsh_sessions.contains_key(&path)
        {
            let drop_count = (self.dsh_sessions.len() / 4).max(1);
            let mut entries: Vec<(i64, PathBuf)> = self
                .dsh_sessions
                .iter()
                .map(|(p, c)| (c.mtime_ns, p.clone()))
                .collect();
            entries.sort_by_key(|(mtime_ns, _)| *mtime_ns);
            for (_, old_path) in entries.into_iter().take(drop_count) {
                self.dsh_sessions.remove(&old_path);
            }
        }
        self.dsh_sessions.insert(path, cursor);
    }

    fn insert_file(&mut self, path: PathBuf, sig: (u64, i64), sess: Option<Session>) {
        if self.file_sessions.len() >= MAX_STATE_CACHE_ENTRIES
            && !self.file_sessions.contains_key(&path)
        {
            // 按修改时间淘汰最旧的四分之一条目，避免整表清空引发下一轮全量重解析抖动。
            let drop_count = (self.file_sessions.len() / 4).max(1);
            let mut entries: Vec<(i64, PathBuf)> = self
                .file_sessions
                .iter()
                .map(|(p, ((_, mtime_ns), _))| (*mtime_ns, p.clone()))
                .collect();
            entries.sort_by_key(|(mtime_ns, _)| *mtime_ns);
            for (_, old_path) in entries.into_iter().take(drop_count) {
                self.file_sessions.remove(&old_path);
            }
        }
        self.file_sessions.insert(path, (sig, sess));
    }

    fn insert_sqlite(&mut self, path: PathBuf, fp: SqliteFingerprint, sessions: Vec<Session>) {
        if self.sqlite_sessions.len() >= MAX_STATE_CACHE_ENTRIES
            && !self.sqlite_sessions.contains_key(&path)
        {
            let drop_count = (self.sqlite_sessions.len() / 4).max(1);
            let mut entries: Vec<(i64, PathBuf)> = self
                .sqlite_sessions
                .iter()
                .map(|(p, (sfp, _))| (sfp.mod_ns.max(sfp.wal_mod_ns), p.clone()))
                .collect();
            entries.sort_by_key(|(mtime_ns, _)| *mtime_ns);
            for (_, old_path) in entries.into_iter().take(drop_count) {
                self.sqlite_sessions.remove(&old_path);
            }
        }
        self.sqlite_sessions.insert(path, (fp, sessions));
    }
}

/// 扫描 Cline / Roo / Kilo 结构化日志（`ui_messages.json` 与 `<sid>.messages.json`），产出精确 4 态会话。
pub fn scan_cline_family_states(
    agent: &str,
    roots: &[PathBuf],
    machine_id: &str,
    now_ms: TimestampMs,
    cache: &mut StateScanCache,
) -> Vec<Session> {
    let mut files = Vec::new();
    for root in roots {
        collect_recent_files(root, now_ms, 64, &mut files, |p| {
            let name = p
                .file_name()
                .and_then(|n| n.to_str())
                .unwrap_or("")
                .to_ascii_lowercase();
            name == "ui_messages.json" || name.ends_with(".messages.json")
        });
    }

    let mut out = Vec::new();
    for path in files {
        let Ok(meta) = fs::metadata(&path) else {
            continue;
        };
        let mod_ms = file_mtime_ms(&meta);
        if now_ms.saturating_sub(mod_ms) > SESSION_IDLE_DROP_TTL_MS {
            continue;
        }
        let sig = (meta.len(), file_mtime_ns(&meta));
        let cached_opt = cache
            .file_sessions
            .get(&path)
            .filter(|(s, _)| *s == sig)
            .map(|(_, sess)| sess.clone());

        let base_session = match cached_opt {
            Some(s) => s,
            None => {
                let parsed = parse_cline_state_file(&path, agent, machine_id, mod_ms);
                cache.insert_file(path.clone(), sig, parsed.clone());
                parsed
            }
        };

        if let Some(mut sess) = base_session {
            apply_cline_ttl(&mut sess, now_ms);
            out.push(sess);
        }
    }
    out
}

fn parse_cline_state_file(
    path: &Path,
    agent: &str,
    machine_id: &str,
    mod_ms: TimestampMs,
) -> Option<Session> {
    let raw = fs::read(path).ok()?;
    if raw.len() > 16 * 1024 * 1024 {
        return None;
    }
    let parsed: Value = serde_json::from_slice(&raw).ok()?;

    let fname = path
        .file_name()
        .and_then(|n| n.to_str())
        .unwrap_or("")
        .to_ascii_lowercase();
    if fname.ends_with(".messages.json") {
        // Cline CLI `<sid>.messages.json` 简明状态推断
        let sid = fname
            .strip_suffix(".messages.json")
            .unwrap_or("cline-cli")
            .to_owned();
        let state = if now_ms_from_mod_recent(mod_ms) {
            SessionState::Working
        } else {
            SessionState::Idle
        };
        return Some(Session {
            machine_id: machine_id.to_owned(),
            machine_name: None,
            agent: agent.to_owned(),
            session_id: sid.clone(),
            display_name: sid.chars().take(24).collect(),
            state,
            confidence: StateConfidence::Inferred,
            attention_reason: None,
            message: None,
            cwd: None,
            last_assistant_message: None,
            parent_session_id: None,
            source: Some(format!("{agent}-cli-log")),
            updated_at_ms: mod_ms,
            started_at_ms: None,
            real_usage: 0,
        });
    }

    let arr = parsed.as_array()?;
    let task_id = path
        .parent()
        .and_then(|p| p.file_name())
        .and_then(|n| n.to_str())
        .unwrap_or("task")
        .to_owned();
    let cwd = read_cline_task_metadata_cwd(path);

    let mut state = SessionState::Idle;
    let mut attention_reason: Option<String> = None;
    let mut first_task = String::new();
    let mut last_asst = String::new();
    let mut last_ts = mod_ms;

    for item in arr {
        let Some(obj) = item.as_object() else {
            continue;
        };
        if let Some(ts) = parse_time_field_ms(obj, "ts")
            .or_else(|| parse_time_field_ms(obj, "timestamp"))
        {
            last_ts = last_ts.max(ts);
        }
        let typ = obj.get("type").and_then(Value::as_str).unwrap_or("").trim();
        let text = obj.get("text").and_then(Value::as_str).unwrap_or("").trim();
        let partial = obj
            .get("partial")
            .and_then(Value::as_bool)
            .unwrap_or(false);

        if typ == "say" {
            let say = obj.get("say").and_then(Value::as_str).unwrap_or("").trim();
            match say {
                "task" => {
                    if first_task.is_empty() && !text.is_empty() {
                        first_task = clean_session_title_candidate(text, DEFAULT_SUMMARY_CHARS);
                    }
                    state = SessionState::Working;
                    attention_reason = None;
                }
                "completion_result" => {
                    if !text.is_empty() {
                        last_asst = text.to_owned();
                    }
                    state = if partial {
                        SessionState::Working
                    } else {
                        SessionState::Done
                    };
                    attention_reason = None;
                }
                "api_req_started" => {
                    let cancelled = serde_json::from_str::<Value>(text)
                        .ok()
                        .and_then(|v| v.as_object().and_then(|m| first_str(m, &["cancelReason"])))
                        .is_some();
                    state = if cancelled {
                        SessionState::Idle
                    } else {
                        SessionState::Working
                    };
                    attention_reason = None;
                }
                "text"
                | "reasoning"
                | "command_output"
                | "tool"
                | "user_feedback"
                | "user_feedback_diff" => {
                    if say == "text" && !text.is_empty() {
                        last_asst = text.to_owned();
                    }
                    state = SessionState::Working;
                    attention_reason = None;
                }
                "error" => {
                    state = SessionState::Idle;
                    attention_reason = None;
                }
                _ => {}
            }
        } else if typ == "ask" {
            let ask = obj.get("ask").and_then(Value::as_str).unwrap_or("").trim();
            match ask {
                "completion_result" => {
                    if !text.is_empty() {
                        last_asst = text.to_owned();
                    }
                    state = SessionState::Done;
                    attention_reason = None;
                }
                "resume_task" | "resume_completed_task" => {
                    state = SessionState::Idle;
                    attention_reason = None;
                }
                "command" | "command_output" => {
                    state = SessionState::Confirm;
                    attention_reason = Some(String::from("等待命令审批"));
                }
                "tool" | "use_mcp_server" | "browser_action_launch" => {
                    state = SessionState::Confirm;
                    attention_reason = Some(String::from("等待工具审批"));
                }
                "plan_mode_respond" => {
                    state = SessionState::Confirm;
                    attention_reason = Some(String::from("等待方案审批"));
                }
                "followup" => {
                    state = SessionState::Confirm;
                    attention_reason = Some(String::from("等待用户提问"));
                }
                "api_req_failed" | "mistake_limit_reached" => {
                    state = SessionState::Confirm;
                    attention_reason = Some(String::from("等待错误处理"));
                }
                _ => {
                    state = SessionState::Confirm;
                    attention_reason = Some(String::from("等待确认"));
                }
            }
        }
    }

    let display_name = cwd
        .as_deref()
        .and_then(|c| Path::new(c).file_name().and_then(|n| n.to_str()))
        .filter(|s| !s.is_empty())
        .map(str::to_owned)
        .unwrap_or_else(|| task_id.chars().take(24).collect());

    Some(Session {
        machine_id: machine_id.to_owned(),
        machine_name: None,
        agent: agent.to_owned(),
        session_id: task_id,
        display_name,
        state,
        confidence: StateConfidence::Exact,
        attention_reason: if state == SessionState::Confirm {
            attention_reason
        } else {
            None
        },
        message: (!first_task.is_empty()).then_some(first_task),
        cwd,
        last_assistant_message: (!last_asst.is_empty()).then_some(last_asst),
        parent_session_id: None,
        source: Some(format!("{agent}-ui-log")),
        updated_at_ms: last_ts,
        started_at_ms: None,
        real_usage: 0,
    })
}

fn read_cline_task_metadata_cwd(ui_path: &Path) -> Option<String> {
    let meta_path = ui_path.parent()?.join("task_metadata.json");
    let raw = fs::read(meta_path).ok()?;
    let val: Value = serde_json::from_slice(&raw).ok()?;
    let obj = val.as_object()?;
    first_str(obj, &["cwd", "workspace", "workspacePath"])
}

/// 判断文件名是否为 DeepSeek Harness 会话日志文件（明文或 Zstd 压缩）。
pub fn is_dsh_session_file_name(name: &str) -> bool {
    let low = name.to_ascii_lowercase();
    low.starts_with("session")
        && (low.ends_with(".jsonl")
            || low.ends_with(".jsonl.zstd")
            || low.ends_with(".jsonl.zst"))
}

/// 扫描 DeepSeek Harness 结构化日志（支持多帧 Zstd 增量帧尾扫与明文 JSONL），产出精确 4 态会话。
pub fn scan_dsh_structured_states(
    roots: &[PathBuf],
    machine_id: &str,
    now_ms: TimestampMs,
    cache: &mut StateScanCache,
) -> Vec<Session> {
    let mut files = Vec::new();
    for root in roots {
        collect_recent_files(root, now_ms, 64, &mut files, |p| {
            p.file_name()
                .and_then(|n| n.to_str())
                .is_some_and(is_dsh_session_file_name)
        });
    }

    let mut out = Vec::new();
    let mut line_buf = String::new();
    for path in files {
        let Ok(meta) = fs::metadata(&path) else {
            continue;
        };
        let mod_ms = file_mtime_ms(&meta);
        if now_ms.saturating_sub(mod_ms) > SESSION_IDLE_DROP_TTL_MS {
            continue;
        }
        let file_size = meta.len();
        let mtime_ns = file_mtime_ns(&meta);

        let cached_unchanged = cache
            .dsh_sessions
            .get(&path)
            .is_some_and(|c| c.file_size == file_size && c.mtime_ns == mtime_ns);
        if !cached_unchanged {
            let prev = cache.dsh_sessions.get(&path).cloned();
            if let Some(updated) =
                refresh_dsh_state_cursor(&path, file_size, mtime_ns, mod_ms, prev, &mut line_buf)
            {
                cache.insert_dsh(path.clone(), updated);
            }
        }

        if let Some(cur) = cache.dsh_sessions.get(&path) {
            if let Some(mut sess) = cur.state.to_session(machine_id, mod_ms) {
                apply_dsh_ttl(&mut sess, now_ms);
                if now_ms.saturating_sub(sess.updated_at_ms) <= SESSION_IDLE_DROP_TTL_MS {
                    out.push(sess);
                }
            }
        }
    }
    out
}

impl DshParsedState {
    fn new(path: &Path, mod_ms: TimestampMs) -> Self {
        let sid = path
            .parent()
            .and_then(|p| p.file_name())
            .and_then(|n| n.to_str())
            .filter(|s| !s.is_empty() && *s != ".")
            .unwrap_or("dsh")
            .to_owned();
        Self {
            session_id: sid,
            parent_session_id: None,
            cwd: None,
            title: String::new(),
            last_prompt: String::new(),
            last_assistant: String::new(),
            started_at_ms: None,
            last_ts_ms: mod_ms,
            state: SessionState::Idle,
            attention_reason: None,
            pending_approvals: BTreeMap::new(),
            seed_length: 0,
            has_session_header: false,
        }
    }

    fn apply_line(&mut self, line: &str) {
        let trimmed = line.trim();
        if trimmed.is_empty() || !trimmed.starts_with('{') {
            return;
        }
        let Ok(Value::Object(rec)) = serde_json::from_str::<Value>(trimmed) else {
            return;
        };
        self.apply_event(&rec);
    }

    fn apply_event(&mut self, rec: &Map<String, Value>) {
        let ev_type = rec.get("type").and_then(Value::as_str).unwrap_or("").trim();
        let data = rec.get("data").and_then(Value::as_object);

        match ev_type {
            "session" => {
                if let Some(id) = first_str(rec, &["id"]) {
                    self.session_id = id;
                }
                if let Some(parent) = dsh_parent_session_id(rec) {
                    if parent != self.session_id {
                        self.parent_session_id = Some(parent);
                    }
                }
                if let Some(cwd) = first_str(rec, &["cwd"]) {
                    self.cwd = Some(cwd);
                }
                if let Some(created) = first_i64(rec, &["createdAt", "time"]).filter(|&t| t > 0) {
                    self.started_at_ms = Some(created);
                    if self.last_ts_ms == 0 {
                        self.last_ts_ms = created;
                    }
                }
                if let Some(sl) = first_i64(rec, &["seedLength"]).filter(|&n| n > 0) {
                    self.seed_length = sl;
                }
                self.has_session_header = true;
                return;
            }
            "session/title" => {
                if let Some(t) = data.and_then(|d| first_str(d, &["title"])) {
                    let clean = clean_session_title_candidate(&t, DEFAULT_SUMMARY_CHARS);
                    if !clean.is_empty() {
                        self.title = clean;
                    }
                }
                return;
            }
            _ => {}
        }

        // 分支会话继承的父会话前缀事件不参与当前会话状态跃迁。
        if self.seed_length > 0
            && rec.contains_key("seq")
            && first_i64(rec, &["seq"]).unwrap_or(0) < self.seed_length
        {
            return;
        }

        if let Some(ts) = first_i64(rec, &["time"]).filter(|&t| t > 0) {
            self.last_ts_ms = self.last_ts_ms.max(ts);
        }

        match ev_type {
            "turn/start" => {
                self.pending_approvals.clear();
                self.state = SessionState::Working;
                self.attention_reason = None;
            }
            "user/message" => {
                let Some(d) = data else {
                    return;
                };
                let src_kind = d
                    .get("source")
                    .and_then(Value::as_object)
                    .and_then(|s| first_str(s, &["kind"]))
                    .unwrap_or_default();
                if matches!(src_kind.as_str(), "user-approval" | "system" | "policy") {
                    return;
                }
                let content = d.get("content").or_else(|| {
                    d.get("message")
                        .and_then(Value::as_object)
                        .and_then(|m| m.get("content"))
                });
                if let Some(c) = content {
                    let txt = extract_plain_text_skip_thinking(c);
                    let clean = clean_session_title_candidate(&txt, DEFAULT_SUMMARY_CHARS);
                    if !clean.is_empty() {
                        self.last_prompt = clean;
                    }
                }
                if self.pending_approvals.is_empty() {
                    self.state = SessionState::Working;
                    self.attention_reason = None;
                }
            }
            "step/start"
            | "assistant/attempt"
            | "llm/retry-started"
            | "tool/call"
            | "tool/result"
            | "step/end"
            | "deliverables/presented"
            | "compaction/summary" => {
                if self.pending_approvals.is_empty() {
                    self.state = SessionState::Working;
                    self.attention_reason = None;
                }
            }
            "assistant/message" => {
                if let Some(content) = data
                    .and_then(|d| d.get("message"))
                    .and_then(Value::as_object)
                    .and_then(|m| m.get("content"))
                {
                    let txt = extract_plain_text_skip_thinking(content);
                    if !txt.is_empty() {
                        self.last_assistant = txt;
                    }
                }
                if self.pending_approvals.is_empty() {
                    self.state = SessionState::Working;
                    self.attention_reason = None;
                }
            }
            "approval/asked" => {
                let id = data
                    .and_then(|d| first_str(d, &["id", "callId"]))
                    .unwrap_or_else(|| format!("approval-{}", self.pending_approvals.len()));
                let tool = data
                    .and_then(|d| first_str(d, &["toolName", "tool", "name"]))
                    .unwrap_or_default();
                let reason = if !tool.is_empty() {
                    format!("等待审批: {tool}")
                } else {
                    String::from("等待工具审批")
                };
                self.pending_approvals.insert(id, reason.clone());
                self.state = SessionState::Confirm;
                self.attention_reason = Some(reason);
            }
            "approval/decided" => {
                if let Some(id) = data.and_then(|d| first_str(d, &["id", "callId"])) {
                    self.pending_approvals.remove(&id);
                } else {
                    self.pending_approvals.clear();
                }
                if let Some((_, next_reason)) = self.pending_approvals.iter().next_back() {
                    self.state = SessionState::Confirm;
                    self.attention_reason = Some(next_reason.clone());
                } else {
                    self.state = SessionState::Working;
                    self.attention_reason = None;
                }
            }
            "turn/end" => {
                self.pending_approvals.clear();
                self.attention_reason = None;
                let reason_kind = data
                    .and_then(|d| {
                        d.get("reason")
                            .and_then(Value::as_object)
                            .and_then(|r| first_str(r, &["kind", "type"]))
                            .or_else(|| first_str(d, &["reason"]))
                    })
                    .unwrap_or_default()
                    .to_ascii_lowercase();
                if matches!(
                    reason_kind.as_str(),
                    "cancelled" | "aborted" | "interrupted" | "error" | "failed"
                ) {
                    self.state = SessionState::Idle;
                } else {
                    self.state = SessionState::Done;
                }
            }
            _ => {}
        }
    }

    fn to_session(&self, machine_id: &str, mod_ms: TimestampMs) -> Option<Session> {
        if !self.has_session_header && self.state == SessionState::Idle && self.title.is_empty() {
            return None;
        }
        let display_name = self
            .cwd
            .as_deref()
            .and_then(path_basename_cross_platform)
            .map(str::to_owned)
            .or_else(|| (!self.title.is_empty()).then(|| self.title.clone()))
            .unwrap_or_else(|| self.session_id.chars().take(24).collect());
        let message =
            choose_preferred_session_title(&self.title, &self.last_prompt, DEFAULT_SUMMARY_CHARS);
        let updated_at_ms = self.last_ts_ms.max(mod_ms);

        Some(Session {
            machine_id: machine_id.to_owned(),
            machine_name: None,
            agent: String::from("dsh"),
            session_id: self.session_id.clone(),
            display_name,
            state: self.state,
            confidence: StateConfidence::Exact,
            attention_reason: if self.state == SessionState::Confirm {
                self.attention_reason.clone()
            } else {
                None
            },
            message: (!message.is_empty()).then_some(message),
            cwd: self.cwd.clone(),
            last_assistant_message: (!self.last_assistant.is_empty())
                .then(|| self.last_assistant.clone()),
            parent_session_id: self.parent_session_id.clone(),
            source: Some(String::from("dsh-session-log")),
            updated_at_ms,
            started_at_ms: self.started_at_ms,
            real_usage: 0,
        })
    }
}

fn path_basename_cross_platform(raw: &str) -> Option<&str> {
    raw.trim()
        .trim_end_matches(['/', '\\'])
        .rsplit(['/', '\\'])
        .next()
        .map(str::trim)
        .filter(|s| !s.is_empty())
}

fn refresh_dsh_state_cursor(
    path: &Path,
    file_size: u64,
    mtime_ns: i64,
    mod_ms: TimestampMs,
    prev: Option<DshStateCursor>,
    line_buf: &mut String,
) -> Option<DshStateCursor> {
    let mut file = File::open(path).ok()?;
    let mut head_magic = [0_u8; 4];
    let head_n = file.read(&mut head_magic).ok()?;
    let is_zstd = head_n == 4 && is_zstd_magic(head_magic);

    let can_resume = prev.as_ref().is_some_and(|p| {
        p.is_zstd == is_zstd && p.committed_offset > 0 && p.committed_offset <= file_size
    });

    if !is_zstd {
        let (start_offset, mut state) = if can_resume {
            let p = prev?;
            (p.committed_offset, p.state)
        } else {
            (0_u64, DshParsedState::new(path, mod_ms))
        };
        let (committed, _) =
            read_jsonl_incremental(path, start_offset, line_buf, |_, line| {
                state.apply_line(line);
            })
            .ok()?;
        return Some(DshStateCursor {
            file_size,
            mtime_ns,
            committed_offset: committed,
            is_zstd: false,
            state,
        });
    }

    // Zstd 多帧拼接：优先从上次完整帧边界续读，若文件被原地重写则回退到偏移 0 全量重解。
    let (start_offset, mut state) = if can_resume {
        let p = prev?;
        let mut resume_ok = p.committed_offset == file_size;
        if !resume_ok && file.seek(SeekFrom::Start(p.committed_offset)).is_ok() {
            let mut next_magic = [0_u8; 4];
            if file.read_exact(&mut next_magic).is_ok() && is_zstd_magic(next_magic) {
                resume_ok = true;
            }
        }
        if resume_ok {
            (p.committed_offset, p.state)
        } else {
            (0_u64, DshParsedState::new(path, mod_ms))
        }
    } else {
        (0_u64, DshParsedState::new(path, mod_ms))
    };

    if start_offset >= file_size {
        return Some(DshStateCursor {
            file_size,
            mtime_ns,
            committed_offset: start_offset,
            is_zstd: true,
            state,
        });
    }

    file.seek(SeekFrom::Start(start_offset)).ok()?;
    let zstd_reader = MultiFrameZstdReader::new_lazy(BufReader::new(file));
    let limit = u64::try_from(DEFAULT_ZSTD_STREAM_MAX_BYTES).unwrap_or(u64::MAX);
    let mut reader = BufReader::new(zstd_reader.take(limit));
    loop {
        line_buf.clear();
        match reader.read_line(line_buf) {
            Ok(0) => break,
            Ok(_) => state.apply_line(line_buf),
            // 尾部正在追加写入半截帧时停在上一完整帧，下一轮继续补齐。
            Err(_) => break,
        }
    }
    let advanced = reader.into_inner().into_inner().committed_source_bytes();
    Some(DshStateCursor {
        file_size,
        mtime_ns,
        committed_offset: start_offset.saturating_add(advanced),
        is_zstd: true,
        state,
    })
}

fn apply_dsh_ttl(sess: &mut Session, now_ms: TimestampMs) {
    let age = now_ms.saturating_sub(sess.updated_at_ms).max(0);
    match sess.state {
        SessionState::Working if age > DSH_WORKING_TTL_MS => {
            sess.state = SessionState::Idle;
            sess.attention_reason = None;
        }
        SessionState::Confirm if age > CLINE_CONFIRM_TTL_MS => {
            sess.state = SessionState::Idle;
            sess.attention_reason = None;
        }
        SessionState::Done if age > CLINE_DONE_TTL_MS => {
            sess.state = SessionState::Idle;
            sess.attention_reason = None;
        }
        _ => {}
    }
}

fn apply_cline_ttl(sess: &mut Session, now_ms: TimestampMs) {
    let age = now_ms.saturating_sub(sess.updated_at_ms).max(0);
    if sess.confidence == StateConfidence::Inferred {
        if sess.state == SessionState::Working && age > PASSIVE_WORKING_TTL_MS {
            sess.state = SessionState::Idle;
            sess.attention_reason = None;
        }
        enforce_inferred_semantics(
            &mut sess.state,
            sess.confidence,
            &mut sess.attention_reason,
        );
        return;
    }
    match sess.state {
        SessionState::Working if age > CLINE_WORKING_TTL_MS => {
            sess.state = SessionState::Idle;
            sess.attention_reason = None;
        }
        SessionState::Confirm if age > CLINE_CONFIRM_TTL_MS => {
            sess.state = SessionState::Idle;
            sess.attention_reason = None;
        }
        SessionState::Done if age > CLINE_DONE_TTL_MS => {
            sess.state = SessionState::Idle;
            sess.attention_reason = None;
        }
        _ => {}
    }
}

fn now_ms_from_mod_recent(mod_ms: TimestampMs) -> bool {
    let now_ms = chrono::Utc::now().timestamp_millis();
    now_ms.saturating_sub(mod_ms) <= PASSIVE_WORKING_TTL_MS
}

/// 扫描被动推断渠道（严格遵守 Lock #6：`StateConfidence::Inferred` 仅允许 `Working <-> Idle`）。
pub fn scan_passive_agent_states(
    agent: &str,
    roots: &[PathBuf],
    machine_id: &str,
    now_ms: TimestampMs,
    cache: &mut StateScanCache,
) -> Vec<Session> {
    let mut sessions = match agent {
        "pi" | "omp" | "omo" => scan_pi_passive_states(agent, roots, machine_id, now_ms, cache),
        "opencode" | "kilo" | "zcode" => {
            let mut res = scan_opencode_sqlite_passive(agent, roots, machine_id, now_ms, cache);
            if agent == "zcode" && res.is_empty() {
                res = scan_generic_file_passive(agent, roots, machine_id, now_ms);
            }
            res
        }
        "zed" => scan_zed_sqlite_passive(roots, machine_id, now_ms, cache),
        "hermes" | "goose" | "openclaw" => {
            let mut res = scan_generic_sqlite_passive(agent, roots, machine_id, now_ms, cache);
            if agent == "openclaw" && res.is_empty() {
                res = scan_generic_file_passive(agent, roots, machine_id, now_ms);
            }
            res
        }
        "antigravity" => scan_antigravity_passive(roots, machine_id, now_ms),
        _ => scan_generic_file_passive(agent, roots, machine_id, now_ms),
    };

    for s in &mut sessions {
        s.confidence = StateConfidence::Inferred;
        let age = now_ms.saturating_sub(s.updated_at_ms).max(0);
        s.state = if age <= PASSIVE_WORKING_TTL_MS {
            SessionState::Working
        } else {
            SessionState::Idle
        };
        enforce_inferred_semantics(&mut s.state, s.confidence, &mut s.attention_reason);
    }
    sessions.retain(|s| now_ms.saturating_sub(s.updated_at_ms) <= SESSION_IDLE_DROP_TTL_MS);
    sessions
}

fn scan_pi_passive_states(
    agent: &str,
    roots: &[PathBuf],
    machine_id: &str,
    now_ms: TimestampMs,
    cache: &mut StateScanCache,
) -> Vec<Session> {
    let mut files = Vec::new();
    for root in roots {
        collect_recent_files(root, now_ms, 30, &mut files, |p| {
            p.extension()
                .and_then(|e| e.to_str())
                .is_some_and(|e| e.eq_ignore_ascii_case("jsonl"))
        });
    }

    let mut out = Vec::new();
    let mut line_buf = String::new();
    for path in files {
        let Ok(meta) = fs::metadata(&path) else {
            continue;
        };
        let mod_ms = file_mtime_ms(&meta);
        if now_ms.saturating_sub(mod_ms) > SESSION_IDLE_DROP_TTL_MS {
            continue;
        }
        let sig = (meta.len(), file_mtime_ns(&meta));
        let cached = cache
            .file_sessions
            .get(&path)
            .filter(|(s, _)| *s == sig)
            .map(|(_, sess)| sess.clone());

        let sess_opt = match cached {
            Some(s) => s,
            None => {
                let parsed = parse_pi_passive_file(&path, agent, machine_id, mod_ms, &mut line_buf);
                if line_buf.capacity() > 64 * 1024 {
                    line_buf = String::with_capacity(8192);
                } else {
                    line_buf.clear();
                }
                cache.insert_file(path.clone(), sig, parsed.clone());
                parsed
            }
        };
        if let Some(mut sess) = sess_opt {
            let mod_age = now_ms.saturating_sub(mod_ms).max(0);
            if mod_age <= PI_PASSIVE_REVIVE_MS {
                sess.updated_at_ms = sess.updated_at_ms.max(mod_ms);
            }
            out.push(sess);
        }
    }
    out
}

fn parse_pi_passive_file(
    path: &Path,
    agent: &str,
    machine_id: &str,
    mod_ms: TimestampMs,
    line_buf: &mut String,
) -> Option<Session> {
    let file = File::open(path).ok()?;
    let mut reader = BufReader::new(file);
    let mut sid = crate::agents::pi_family::pi_session_id_from_path(path);
    let mut cwd = String::new();
    let mut title = String::new();
    let mut first_user = String::new();
    let mut last_asst = String::new();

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
        let Ok(Value::Object(rec)) = serde_json::from_str::<Value>(trimmed) else {
            continue;
        };
        match rec.get("type").and_then(Value::as_str).unwrap_or("") {
            "session" => {
                if agent != "pi" {
                    if let Some(id) = first_str(&rec, &["id"]) {
                        sid = id;
                    }
                }
                if let Some(c) = first_str(&rec, &["cwd"]) {
                    cwd = c;
                }
            }
            "session_info" => {
                if let Some(name) = first_str(&rec, &["name"]) {
                    title = name;
                }
            }
            "message" => {
                let Some(msg) = rec.get("message").and_then(Value::as_object) else {
                    continue;
                };
                let role = msg.get("role").and_then(Value::as_str).unwrap_or("");
                let Some(content) = msg.get("content") else {
                    continue;
                };
                let txt = extract_plain_text_skip_thinking(content);
                if role == "user" && first_user.is_empty() && !txt.is_empty() {
                    first_user = txt;
                } else if role == "assistant" && !txt.is_empty() {
                    last_asst = txt;
                }
            }
            _ => {}
        }
    }

    let msg_summary = choose_preferred_session_title(&title, &first_user, DEFAULT_SUMMARY_CHARS);
    let display_name = if !cwd.is_empty() {
        Path::new(&cwd)
            .file_name()
            .and_then(|n| n.to_str())
            .filter(|s| !s.is_empty())
            .unwrap_or(&sid)
            .to_owned()
    } else {
        sid.chars().take(24).collect()
    };

    Some(Session {
        machine_id: machine_id.to_owned(),
        machine_name: None,
        agent: agent.to_owned(),
        session_id: sid,
        display_name,
        state: SessionState::Idle,
        confidence: StateConfidence::Inferred,
        attention_reason: None,
        message: (!msg_summary.is_empty()).then_some(msg_summary),
        cwd: (!cwd.is_empty()).then_some(cwd),
        last_assistant_message: (!last_asst.is_empty()).then_some(last_asst),
        parent_session_id: None,
        source: Some(format!("{agent}-passive")),
        updated_at_ms: mod_ms,
        started_at_ms: None,
        real_usage: 0,
    })
}

fn scan_opencode_sqlite_passive(
    agent: &str,
    roots: &[PathBuf],
    machine_id: &str,
    now_ms: TimestampMs,
    cache: &mut StateScanCache,
) -> Vec<Session> {
    let dbs = find_sqlite_candidates(
        roots,
        &["opencode.db", "kilo.db", "zcode.db", "db.sqlite", "state.db"],
    );
    let mut out = Vec::new();
    for db_path in dbs {
        let prev_fp = cache.sqlite_sessions.get(&db_path).map(|(fp, _)| fp);
        let Some((next_fp, changed)) = probe_sqlite_fingerprint(&db_path, prev_fp, now_ms) else {
            continue;
        };
        if !changed {
            if let Some((_, cached)) = cache.sqlite_sessions.get(&db_path) {
                out.extend(cached.clone());
            }
            continue;
        }

        let loaded = query_opencode_passive_db(&db_path, agent, machine_id);
        cache.insert_sqlite(db_path, next_fp, loaded.clone());
        out.extend(loaded);
    }
    out
}

fn query_opencode_passive_db(db_path: &Path, agent: &str, machine_id: &str) -> Vec<Session> {
    let Ok(conn) = open_readonly_sqlite(db_path) else {
        return Vec::new();
    };
    if !sqlite_table_exists(&conn, "session") {
        // 无 session 表时退化为单条基于 WAL 修改时间的合成活跃会话。
        let Some(st) = stat_with_wal(db_path) else {
            return Vec::new();
        };
        let hash = marker_session_hash(&db_path.display().to_string());
        let sid = format!("{agent}-{}", hash.get(..10).unwrap_or(&hash));
        return vec![Session {
            machine_id: machine_id.to_owned(),
            machine_name: None,
            agent: agent.to_owned(),
            session_id: sid.clone(),
            display_name: sid,
            state: SessionState::Idle,
            confidence: StateConfidence::Inferred,
            attention_reason: None,
            message: None,
            cwd: None,
            last_assistant_message: None,
            parent_session_id: None,
            source: Some(format!("{agent}-wal")),
            updated_at_ms: st.max_mod_ns() / 1_000_000,
            started_at_ms: None,
            real_usage: 0,
        }];
    }

    let time_col = if sqlite_column_exists(&conn, "session", "time_updated") {
        "time_updated"
    } else if sqlite_column_exists(&conn, "session", "updated_at") {
        "updated_at"
    } else {
        return Vec::new();
    };
    let dir_col = if sqlite_column_exists(&conn, "session", "directory") {
        "COALESCE(directory, '')"
    } else {
        "''"
    };
    let parent_col = if sqlite_column_exists(&conn, "session", "parent_id") {
        "COALESCE(parent_id, '')"
    } else {
        "''"
    };
    let title_col = if sqlite_column_exists(&conn, "session", "title") {
        "COALESCE(title, '')"
    } else {
        "''"
    };

    let sql = format!(
        "SELECT id, {title_col}, {dir_col}, {parent_col}, COALESCE(CAST({time_col} AS TEXT), '') \
         FROM session ORDER BY {time_col} DESC LIMIT 20"
    );
    let Ok(mut stmt) = conn.prepare(&sql) else {
        return Vec::new();
    };
    let Ok(rows) = stmt.query_map([], |row| {
        Ok((
            row.get::<_, String>(0)?,
            row.get::<_, String>(1)?,
            row.get::<_, String>(2)?,
            row.get::<_, String>(3)?,
            row.get::<_, String>(4)?,
        ))
    }) else {
        return Vec::new();
    };

    let mut out = Vec::new();
    for (id, title, dir, parent_id, upd_raw) in rows.flatten() {
        let sid = id.trim().to_owned();
        if sid.is_empty() {
            continue;
        }
        let upd_ms = parse_flexible_timestamp_ms(&upd_raw)
            .or_else(|| upd_raw.parse::<i64>().ok().and_then(unix_smart_time_ms))
            .unwrap_or(0);
        let msg = clean_session_title_candidate(&title, DEFAULT_SUMMARY_CHARS);
        let display_name = if !dir.trim().is_empty() {
            Path::new(dir.trim())
                .file_name()
                .and_then(|n| n.to_str())
                .filter(|s| !s.is_empty())
                .unwrap_or(&sid)
                .to_owned()
        } else {
            sid.chars().take(24).collect()
        };
        out.push(Session {
            machine_id: machine_id.to_owned(),
            machine_name: None,
            agent: agent.to_owned(),
            session_id: sid.clone(),
            display_name,
            state: SessionState::Idle,
            confidence: StateConfidence::Inferred,
            attention_reason: None,
            message: (!msg.is_empty()).then_some(msg),
            cwd: (!dir.trim().is_empty()).then(|| dir.trim().to_owned()),
            last_assistant_message: None,
            parent_session_id: (!parent_id.trim().is_empty() && parent_id.trim() != sid)
                .then(|| parent_id.trim().to_owned()),
            source: Some(format!("{agent}-sqlite")),
            updated_at_ms: upd_ms,
            started_at_ms: None,
            real_usage: 0,
        });
    }
    out
}

fn scan_zed_sqlite_passive(
    roots: &[PathBuf],
    machine_id: &str,
    now_ms: TimestampMs,
    cache: &mut StateScanCache,
) -> Vec<Session> {
    let dbs = find_sqlite_candidates(roots, &["threads.db", "threads.sqlite", "db.sqlite"]);
    let mut out = Vec::new();
    for db_path in dbs {
        let prev_fp = cache.sqlite_sessions.get(&db_path).map(|(fp, _)| fp);
        let Some((next_fp, changed)) = probe_sqlite_fingerprint(&db_path, prev_fp, now_ms) else {
            continue;
        };
        if !changed {
            if let Some((_, cached)) = cache.sqlite_sessions.get(&db_path) {
                out.extend(cached.clone());
            }
            continue;
        }
        let mut loaded = Vec::new();
        if let Ok(conn) = open_readonly_sqlite(&db_path) {
            if sqlite_table_exists(&conn, "threads") {
                let sum_col = if sqlite_column_exists(&conn, "threads", "summary") {
                    "COALESCE(summary, '')"
                } else {
                    "''"
                };
                let sql = format!(
                    "SELECT id, {sum_col}, COALESCE(CAST(updated_at AS TEXT), '') FROM threads ORDER BY updated_at DESC LIMIT 20"
                );
                if let Ok(mut stmt) = conn.prepare(&sql) {
                    if let Ok(rows) = stmt.query_map([], |row| {
                        Ok((
                            row.get::<_, String>(0)?,
                            row.get::<_, String>(1)?,
                            row.get::<_, String>(2)?,
                        ))
                    }) {
                        for (id, summary, upd_raw) in rows.flatten() {
                            let sid = id.trim().to_owned();
                            if sid.is_empty() {
                                continue;
                            }
                            let upd_ms = parse_flexible_timestamp_ms(&upd_raw).unwrap_or(0);
                            let msg = clean_session_title_candidate(&summary, DEFAULT_SUMMARY_CHARS);
                            loaded.push(Session {
                                machine_id: machine_id.to_owned(),
                                machine_name: None,
                                agent: String::from("zed"),
                                session_id: sid.clone(),
                                display_name: sid.chars().take(24).collect(),
                                state: SessionState::Idle,
                                confidence: StateConfidence::Inferred,
                                attention_reason: None,
                                message: (!msg.is_empty()).then_some(msg),
                                cwd: None,
                                last_assistant_message: None,
                                parent_session_id: None,
                                source: Some(String::from("zed-sqlite")),
                                updated_at_ms: upd_ms,
                                started_at_ms: None,
                                real_usage: 0,
                            });
                        }
                    }
                }
            }
        }
        cache.insert_sqlite(db_path, next_fp, loaded.clone());
        out.extend(loaded);
    }
    out
}

fn scan_generic_sqlite_passive(
    agent: &str,
    roots: &[PathBuf],
    machine_id: &str,
    now_ms: TimestampMs,
    cache: &mut StateScanCache,
) -> Vec<Session> {
    let dbs = find_sqlite_candidates(
        roots,
        &[
            "state.db",
            "hermes.db",
            "sessions.db",
            "openclaw-agent.sqlite",
        ],
    );
    let mut out = Vec::new();
    for db_path in dbs {
        let prev_fp = cache.sqlite_sessions.get(&db_path).map(|(fp, _)| fp);
        let Some((next_fp, changed)) = probe_sqlite_fingerprint(&db_path, prev_fp, now_ms) else {
            continue;
        };
        if !changed {
            if let Some((_, cached)) = cache.sqlite_sessions.get(&db_path) {
                out.extend(cached.clone());
            }
            continue;
        }
        let loaded = probe_generic_sqlite_tables(&db_path, agent, machine_id);
        cache.insert_sqlite(db_path, next_fp, loaded.clone());
        out.extend(loaded);
    }
    out
}

fn probe_generic_sqlite_tables(db_path: &Path, agent: &str, machine_id: &str) -> Vec<Session> {
    let Ok(conn) = open_readonly_sqlite(db_path) else {
        return Vec::new();
    };
    let table = ["sessions", "session", "threads"]
        .into_iter()
        .find(|t| sqlite_table_exists(&conn, t));
    let Some(tbl) = table else {
        return Vec::new();
    };
    let time_col = ["updated_at", "time_updated", "last_active_at", "started_at", "created_at"]
        .into_iter()
        .find(|c| sqlite_column_exists(&conn, tbl, c));
    let Some(tcol) = time_col else {
        return Vec::new();
    };
    let title_col = ["title", "summary", "description"]
        .into_iter()
        .find(|c| sqlite_column_exists(&conn, tbl, c))
        .map_or("''".to_owned(), |c| format!("COALESCE({c}, '')"));

    let sql = format!(
        "SELECT id, {title_col}, COALESCE(CAST({tcol} AS TEXT), '') FROM {tbl} ORDER BY {tcol} DESC LIMIT 20"
    );
    let Ok(mut stmt) = conn.prepare(&sql) else {
        return Vec::new();
    };
    let Ok(rows) = stmt.query_map([], |row| {
        Ok((
            row.get::<_, String>(0)?,
            row.get::<_, String>(1)?,
            row.get::<_, String>(2)?,
        ))
    }) else {
        return Vec::new();
    };

    let mut out = Vec::new();
    for (id, title, upd_raw) in rows.flatten() {
        let sid = id.trim().to_owned();
        if sid.is_empty() {
            continue;
        }
        let upd_ms = parse_flexible_timestamp_ms(&upd_raw).unwrap_or(0);
        let msg = clean_session_title_candidate(&title, DEFAULT_SUMMARY_CHARS);
        out.push(Session {
            machine_id: machine_id.to_owned(),
            machine_name: None,
            agent: agent.to_owned(),
            session_id: sid.clone(),
            display_name: sid.chars().take(24).collect(),
            state: SessionState::Idle,
            confidence: StateConfidence::Inferred,
            attention_reason: None,
            message: (!msg.is_empty()).then_some(msg),
            cwd: None,
            last_assistant_message: None,
            parent_session_id: None,
            source: Some(format!("{agent}-sqlite")),
            updated_at_ms: upd_ms,
            started_at_ms: None,
            real_usage: 0,
        });
    }
    out
}

fn scan_antigravity_passive(
    roots: &[PathBuf],
    machine_id: &str,
    now_ms: TimestampMs,
) -> Vec<Session> {
    let transcripts = crate::agents::antigravity::collect_antigravity_usage_files(roots);
    let mut best: HashMap<String, Session> = HashMap::with_capacity(transcripts.len());
    for tr in transcripts {
        let Ok(meta) = fs::metadata(&tr) else {
            continue;
        };
        let mod_ms = file_mtime_ms(&meta);
        if now_ms.saturating_sub(mod_ms) > SESSION_IDLE_DROP_TTL_MS {
            continue;
        }
        let Some((conv_id, _)) = crate::agents::antigravity::antigravity_conv_and_app_dir(&tr)
        else {
            continue;
        };
        let replace = match best.get(&conv_id) {
            None => true,
            Some(prev) => mod_ms > prev.updated_at_ms,
        };
        if replace {
            best.insert(
                conv_id.clone(),
                Session {
                    machine_id: machine_id.to_owned(),
                    machine_name: None,
                    agent: String::from("antigravity"),
                    session_id: conv_id.clone(),
                    display_name: conv_id.chars().take(24).collect(),
                    state: SessionState::Idle,
                    confidence: StateConfidence::Inferred,
                    attention_reason: None,
                    message: None,
                    cwd: None,
                    last_assistant_message: None,
                    parent_session_id: None,
                    source: Some(String::from("antigravity-passive")),
                    updated_at_ms: mod_ms,
                    started_at_ms: None,
                    real_usage: 0,
                },
            );
        }
    }
    best.into_values().collect()
}

fn scan_generic_file_passive(
    agent: &str,
    roots: &[PathBuf],
    machine_id: &str,
    now_ms: TimestampMs,
) -> Vec<Session> {
    let mut candidates: Vec<(TimestampMs, PathBuf)> = Vec::new();
    for root in roots {
        let mut stack = vec![root.clone()];
        while let Some(dir) = stack.pop() {
            let Ok(entries) = fs::read_dir(&dir) else {
                continue;
            };
            for entry in entries.flatten() {
                let name = entry.file_name().to_string_lossy().to_ascii_lowercase();
                let p = entry.path();
                let Ok(meta) = fs::metadata(&p) else {
                    continue;
                };
                if meta.is_dir() {
                    if !matches!(name.as_str(), "node_modules" | ".git" | "cache" | "subagents") {
                        stack.push(p);
                    }
                    continue;
                }
                if !meta.is_file() {
                    continue;
                }
                if !(name.ends_with(".jsonl") || name.ends_with(".json")) {
                    continue;
                }
                if name.contains("settings") || name.contains("config") || name.contains("cursor") {
                    continue;
                }
                let mod_ms = file_mtime_ms(&meta);
                if now_ms.saturating_sub(mod_ms) <= SESSION_IDLE_DROP_TTL_MS {
                    candidates.push((mod_ms, p));
                }
            }
        }
    }

    candidates.sort_by_key(|a| std::cmp::Reverse(a.0));
    candidates.truncate(30);

    let mut out = Vec::with_capacity(candidates.len());
    for (mod_ms, path) in candidates {
        let stem = path
            .file_stem()
            .and_then(|s| s.to_str())
            .unwrap_or("session")
            .to_owned();
        let (sid, cwd, title) = peek_generic_session_header(&path, &stem);
        let display_name = if !cwd.is_empty() {
            Path::new(&cwd)
                .file_name()
                .and_then(|n| n.to_str())
                .filter(|s| !s.is_empty())
                .unwrap_or(&sid)
                .to_owned()
        } else {
            sid.chars().take(24).collect()
        };
        let msg = clean_session_title_candidate(&title, DEFAULT_SUMMARY_CHARS);
        out.push(Session {
            machine_id: machine_id.to_owned(),
            machine_name: None,
            agent: agent.to_owned(),
            session_id: sid,
            display_name,
            state: SessionState::Idle,
            confidence: StateConfidence::Inferred,
            attention_reason: None,
            message: (!msg.is_empty()).then_some(msg),
            cwd: (!cwd.is_empty()).then_some(cwd),
            last_assistant_message: None,
            parent_session_id: None,
            source: Some(format!("{agent}-passive")),
            updated_at_ms: mod_ms,
            started_at_ms: None,
            real_usage: 0,
        });
    }
    out
}

fn peek_generic_session_header(path: &Path, fallback_sid: &str) -> (String, String, String) {
    let Ok(file) = File::open(path) else {
        return (fallback_sid.to_owned(), String::new(), String::new());
    };
    let mut buf = String::new();
    if let Err(_err) = file.take(16 * 1024).read_to_string(&mut buf) {
        // 头部嗅探失败时回落文件名会话标识
    }
    let mut sid = fallback_sid.to_owned();
    let mut cwd = String::new();
    let mut title = String::new();

    for line in buf.lines().take(16) {
        let trimmed = line.trim();
        if !trimmed.starts_with('{') {
            continue;
        }
        let Ok(Value::Object(obj)) = serde_json::from_str::<Value>(trimmed) else {
            continue;
        };
        if sid == fallback_sid {
            if let Some(s) = first_str(
                &obj,
                &["sessionId", "session_id", "conversation_id", "thread_id", "id"],
            ) {
                sid = s;
            }
        }
        if cwd.is_empty() {
            if let Some(c) = first_str(&obj, &["cwd", "workingDirectory", "workspace"]) {
                cwd = c;
            }
        }
        if title.is_empty() {
            if let Some(t) = first_str(&obj, &["title", "summary", "lastPrompt", "prompt"]) {
                title = short_summary(&t, DEFAULT_SUMMARY_CHARS);
            }
        }
        if sid != fallback_sid && !cwd.is_empty() && !title.is_empty() {
            break;
        }
    }
    (sid, cwd, title)
}

fn find_sqlite_candidates(roots: &[PathBuf], names: &[&str]) -> Vec<PathBuf> {
    let mut out = Vec::new();
    for root in roots {
        if fs::metadata(root).is_ok_and(|m| m.is_file()) {
            out.push(root.clone());
            continue;
        }
        for name in names {
            let direct = root.join(name);
            if direct.is_file() {
                out.push(direct);
            }
            let nested_cli = root.join("cli").join("db").join(name);
            if nested_cli.is_file() {
                out.push(nested_cli);
            }
            let nested_sessions = root.join("sessions").join(name);
            if nested_sessions.is_file() {
                out.push(nested_sessions);
            }
        }
    }
    out.sort();
    out.dedup();
    out
}

fn collect_recent_files<F>(
    root: &Path,
    now_ms: TimestampMs,
    max_files: usize,
    out: &mut Vec<PathBuf>,
    predicate: F,
) where
    F: Fn(&Path) -> bool,
{
    let mut found: Vec<(TimestampMs, PathBuf)> = Vec::new();
    let mut stack = vec![root.to_path_buf()];
    while let Some(dir) = stack.pop() {
        let Ok(meta) = fs::metadata(&dir) else {
            continue;
        };
        if meta.is_file() {
            let mod_ms = file_mtime_ms(&meta);
            if now_ms.saturating_sub(mod_ms) <= SESSION_IDLE_DROP_TTL_MS && predicate(&dir) {
                found.push((mod_ms, dir));
            }
            continue;
        }
        let Ok(entries) = fs::read_dir(&dir) else {
            continue;
        };
        for entry in entries.flatten() {
            let Ok(m) = entry.metadata() else {
                continue;
            };
            let p = entry.path();
            if m.is_dir() {
                stack.push(p);
            } else if m.is_file() && predicate(&p) {
                let mod_ms = file_mtime_ms(&m);
                if now_ms.saturating_sub(mod_ms) <= SESSION_IDLE_DROP_TTL_MS {
                    found.push((mod_ms, p));
                }
            }
        }
    }
    found.sort_by_key(|a| std::cmp::Reverse(a.0));
    found.truncate(max_files);
    out.extend(found.into_iter().map(|(_, p)| p));
}

fn extract_plain_text_skip_thinking(content: &Value) -> String {
    match content {
        Value::String(s) => s.trim().to_owned(),
        Value::Array(items) => {
            let mut parts = Vec::new();
            for item in items {
                if let Some(obj) = item.as_object() {
                    let typ = obj.get("type").and_then(Value::as_str).unwrap_or("");
                    if matches!(typ, "" | "text" | "output_text" | "input_text") {
                        if let Some(t) = obj.get("text").and_then(Value::as_str) {
                            let clean = t.trim();
                            if !clean.is_empty() {
                                parts.push(clean.to_owned());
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

/// 面向单代理的 `StateProvider` 实现封装。
pub struct SingleAgentStateProvider {
    pub slug: &'static str,
    pub roots: Vec<PathBuf>,
}

impl StateProvider for SingleAgentStateProvider {
    fn agent_slug(&self) -> &'static str {
        self.slug
    }

    fn collect_sessions(&self, machine_id: &str) -> Result<Vec<Session>, ProviderError> {
        let now_ms = chrono::Utc::now().timestamp_millis();
        let mut cache = StateScanCache::new();
        match self.slug {
            "codex" => Ok(crate::codex_watcher::scan_codex_with_meta(
                &self.roots,
                machine_id,
                now_ms,
            )
            .into_iter()
            .map(|r| r.session)
            .collect()),
            "dsh" => Ok(scan_dsh_structured_states(
                &self.roots,
                machine_id,
                now_ms,
                &mut cache,
            )),
            "cline" | "roo" => Ok(scan_cline_family_states(
                self.slug,
                &self.roots,
                machine_id,
                now_ms,
                &mut cache,
            )),
            "kilo" => {
                let mut res =
                    scan_cline_family_states("kilo", &self.roots, machine_id, now_ms, &mut cache);
                res.extend(scan_passive_agent_states(
                    "kilo",
                    &self.roots,
                    machine_id,
                    now_ms,
                    &mut cache,
                ));
                Ok(res)
            }
            _ => Ok(scan_passive_agent_states(
                self.slug,
                &self.roots,
                machine_id,
                now_ms,
                &mut cache,
            )),
        }
    }
}

#[cfg(test)]
mod tests {
    use std::fs;

    use core_types::session::{SessionState, StateConfidence};

    use super::{
        scan_cline_family_states, scan_dsh_structured_states, scan_passive_agent_states,
        StateScanCache,
    };
    use crate::usage_common::wrap_zstd_raw_frame;

    #[test]
    fn cline_structured_log_and_zed_passive_lock6() -> Result<(), Box<dyn std::error::Error>> {
        let dir = tempfile::tempdir()?;
        let now_ms = chrono::Utc::now().timestamp_millis();

        let task_dir = dir.path().join("tasks").join("task-42");
        fs::create_dir_all(&task_dir)?;
        fs::write(
            task_dir.join("task_metadata.json"),
            r#"{"workspacePath":"/home/u/demo"}"#,
        )?;
        fs::write(
            task_dir.join("ui_messages.json"),
            format!(
                "[{{\"ts\":{now_ms},\"type\":\"say\",\"say\":\"task\",\"text\":\"修复测试\"}},{{\"ts\":{now_ms},\"type\":\"ask\",\"ask\":\"command\",\"text\":\"rm -rf\"}}]"
            ),
        )?;

        let mut cache = StateScanCache::new();
        let cline_sessions = scan_cline_family_states(
            "roo",
            &[dir.path().join("tasks")],
            "m1",
            now_ms,
            &mut cache,
        );
        assert_eq!(cline_sessions.len(), 1);
        let s = cline_sessions.first().ok_or("missing roo session")?;
        assert_eq!(s.agent, "roo");
        assert_eq!(s.state, SessionState::Confirm);
        assert_eq!(s.attention_reason.as_deref(), Some("等待命令审批"));
        assert_eq!(s.confidence, StateConfidence::Exact);

        // Zed SQLite 被动扫描只允许 working/idle（Lock #6），绝不出 confirm/done。
        let zed_dir = dir.path().join("zed");
        fs::create_dir_all(&zed_dir)?;
        let zed_db = zed_dir.join("threads.db");
        let conn = rusqlite::Connection::open(&zed_db)?;
        conn.execute(
            "CREATE TABLE threads (id TEXT PRIMARY KEY, summary TEXT, updated_at TEXT)",
            [],
        )?;
        let old_ts = (chrono::Utc::now() - chrono::Duration::minutes(10)).to_rfc3339();
        conn.execute(
            "INSERT INTO threads VALUES ('th-1', 'Zed chat', ?1)",
            [old_ts],
        )?;
        let zed_sessions = scan_passive_agent_states("zed", &[zed_dir], "m1", now_ms, &mut cache);
        assert_eq!(zed_sessions.len(), 1);
        let zs = zed_sessions.first().ok_or("missing zed session")?;
        assert_eq!(zs.state, SessionState::Idle);
        assert_eq!(zs.confidence, StateConfidence::Inferred);
        Ok(())
    }

    #[test]
    fn dsh_structured_log_multiframe_incremental_four_states_and_subagent(
    ) -> Result<(), Box<dyn std::error::Error>> {
        let dir = tempfile::tempdir()?;
        let now_ms = chrono::Utc::now().timestamp_millis();
        let sess_dir = dir
            .path()
            .join("--D-work-demo--")
            .join("session-dsh-1");
        fs::create_dir_all(&sess_dir)?;
        let log_path = sess_dir.join("session.v4.jsonl.zstd");

        // 第 0 帧：仅含 session 头；第 1 帧：标题 + turn/start + user/message -> Working
        let mut bytes = Vec::new();
        bytes.extend_from_slice(&wrap_zstd_raw_frame(
            format!(
                "{{\"type\":\"session\",\"version\":4,\"id\":\"sess-dsh-1\",\"cwd\":\"D:\\\\work\\\\demo\",\"createdAt\":{}}}\n",
                now_ms - 5_000
            )
            .as_bytes(),
        ));
        bytes.extend_from_slice(&wrap_zstd_raw_frame(
            format!(
                concat!(
                    "{{\"type\":\"session/title\",\"seq\":1,\"time\":{t1},\"data\":{{\"title\":\"排查采集链路\"}}}}\n",
                    "{{\"type\":\"turn/start\",\"seq\":2,\"time\":{t1},\"data\":{{\"turn\":1}}}}\n",
                    "{{\"type\":\"user/message\",\"seq\":3,\"time\":{t1},\"data\":{{\"source\":{{\"kind\":\"user-approval\"}},\"content\":[{{\"type\":\"text\",\"text\":\"policy switched\"}}]}}}}\n"
                ),
                t1 = now_ms - 4_000
            )
            .as_bytes(),
        ));
        fs::write(&log_path, &bytes)?;

        let mut cache = StateScanCache::new();
        let s1 = scan_dsh_structured_states(&[dir.path().to_path_buf()], "m1", now_ms, &mut cache);
        assert_eq!(s1.len(), 1);
        let first = s1.first().ok_or("missing dsh session 1")?;
        assert_eq!(first.agent, "dsh");
        assert_eq!(first.session_id, "sess-dsh-1");
        assert_eq!(first.display_name, "demo");
        assert_eq!(first.message.as_deref(), Some("排查采集链路"));
        assert_eq!(first.state, SessionState::Working);
        assert_eq!(first.confidence, StateConfidence::Exact);

        // 追加第 2 帧：approval/asked -> Confirm（增量帧尾扫）
        bytes.extend_from_slice(&wrap_zstd_raw_frame(
            format!(
                "{{\"type\":\"approval/asked\",\"seq\":4,\"time\":{},\"data\":{{\"id\":\"ap-1\",\"toolName\":\"shell_exec\"}}}}\n",
                now_ms - 3_000
            )
            .as_bytes(),
        ));
        fs::write(&log_path, &bytes)?;
        let s2 = scan_dsh_structured_states(&[dir.path().to_path_buf()], "m1", now_ms, &mut cache);
        let second = s2.first().ok_or("missing dsh session 2")?;
        assert_eq!(second.state, SessionState::Confirm);
        assert_eq!(
            second.attention_reason.as_deref(),
            Some("等待审批: shell_exec")
        );

        // 追加第 3 帧：approval/decided + assistant/message（跳过 reasoning 仅留 text）-> Working
        bytes.extend_from_slice(&wrap_zstd_raw_frame(
            format!(
                concat!(
                    "{{\"type\":\"approval/decided\",\"seq\":5,\"time\":{t},\"data\":{{\"id\":\"ap-1\",\"outcome\":\"allowed-once\"}}}}\n",
                    "{{\"type\":\"assistant/message\",\"seq\":6,\"time\":{t},\"data\":{{\"turn\":1,\"step\":1,\"message\":{{\"content\":[{{\"type\":\"reasoning\",\"text\":\"思考中\"}},{{\"type\":\"text\",\"text\":\"已完成修复\"}}]}}}}}}\n"
                ),
                t = now_ms - 2_000
            )
            .as_bytes(),
        ));
        fs::write(&log_path, &bytes)?;
        let s3 = scan_dsh_structured_states(&[dir.path().to_path_buf()], "m1", now_ms, &mut cache);
        let third = s3.first().ok_or("missing dsh session 3")?;
        assert_eq!(third.state, SessionState::Working);
        assert_eq!(third.attention_reason, None);
        assert_eq!(third.last_assistant_message.as_deref(), Some("已完成修复"));

        // 追加第 4 帧：turn/end completed -> Done，并追加半截尾帧验证容错
        let complete_len = bytes.len();
        let frame4 = wrap_zstd_raw_frame(
            format!(
                "{{\"type\":\"turn/end\",\"seq\":7,\"time\":{},\"data\":{{\"turn\":1,\"reason\":{{\"kind\":\"completed\"}}}}}}\n",
                now_ms - 1_000
            )
            .as_bytes(),
        );
        let expected_committed = complete_len + frame4.len();
        bytes.extend_from_slice(&frame4);
        bytes.extend_from_slice(&[0x28, 0xB5, 0x2F, 0xFD, 0x04]);
        fs::write(&log_path, &bytes)?;
        let s4 = scan_dsh_structured_states(&[dir.path().to_path_buf()], "m1", now_ms, &mut cache);
        let fourth = s4.first().ok_or("missing dsh session 4")?;
        assert_eq!(fourth.state, SessionState::Done);
        assert_eq!(
            cache.dsh_sessions.get(&log_path).map(|c| c.committed_offset),
            Some(u64::try_from(expected_committed).unwrap_or(0))
        );

        // 分支子会话：seedLength 前缀事件不得触发误报 Working，同时保留 parent_session_id
        let child_dir = dir.path().join("--D-work-demo--").join("session-child");
        fs::create_dir_all(&child_dir)?;
        let child_path = child_dir.join("session.v4.jsonl.zstd");
        let mut child_bytes = Vec::new();
        child_bytes.extend_from_slice(&wrap_zstd_raw_frame(
            format!(
                "{{\"type\":\"session\",\"version\":4,\"id\":\"sess-child\",\"parentSession\":\"sess-dsh-1\",\"cwd\":\"D:\\\\work\\\\demo\",\"seedLength\":2,\"createdAt\":{}}}\n",
                now_ms - 1_000
            )
            .as_bytes(),
        ));
        child_bytes.extend_from_slice(&wrap_zstd_raw_frame(
            format!(
                "{{\"type\":\"turn/start\",\"seq\":1,\"time\":{},\"data\":{{\"turn\":1}}}}\n",
                now_ms - 1_000
            )
            .as_bytes(),
        ));
        fs::write(&child_path, &child_bytes)?;
        let s5 = scan_dsh_structured_states(&[dir.path().to_path_buf()], "m1", now_ms, &mut cache);
        let child = s5
            .iter()
            .find(|s| s.session_id == "sess-child")
            .ok_or("missing child session")?;
        assert_eq!(child.parent_session_id.as_deref(), Some("sess-dsh-1"));
        assert_eq!(child.state, SessionState::Idle);
        Ok(())
    }
}
