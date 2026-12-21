//! Codex 多根目录 `rollout-*.jsonl` 实时尾扫与增量状态机（`>512 KiB` 头尾窗口读取、NTFS 句柄轮询与父子线程映射）。

use std::collections::VecDeque;
use std::fs::{self, File};
use std::io::{BufRead, BufReader, Read, Seek, SeekFrom};
use std::path::{Path, PathBuf};

use core_types::common::{short_summary, TimestampMs, DEFAULT_SUMMARY_CHARS};
use core_types::session::{Session, SessionState, StateConfidence};
use foldhash::{HashMap, HashMapExt, HashSet, HashSetExt};
use serde_json::{Map, Value};

use crate::agents::codex::{
    codex_parent_from_session_meta, codex_session_id_from_path, collect_codex_usage_files,
};
use crate::liveness::SESSION_IDLE_DROP_TTL_MS;
use crate::summary::prefer_message;
use crate::usage_common::{file_mtime_ms, first_str, parse_time_field_ms};

pub const CODEX_TAIL_READ_THRESHOLD: u64 = 512 * 1024;
pub const CODEX_HEAD_META_BYTES: u64 = 64 * 1024;
const CODEX_TAIL_KEEP_LINES: usize = 200;
const CODEX_WORKING_TTL_MS: i64 = 5 * 60 * 1_000;
const CODEX_CONFIRM_TTL_MS: i64 = 30 * 60 * 1_000;
const CODEX_DONE_TTL_MS: i64 = 10 * 60 * 1_000;
const CODEX_IDLE_REVIVE_MS: i64 = 45 * 1_000;

/// 单份 Codex `rollout-*.jsonl` 经状态折算后的快照及融合辅助字段。
#[derive(Debug, Clone)]
pub struct CodexRolloutSnapshot {
    pub session: Session,
    pub thread_id: String,
    pub raw_parent_thread_id: String,
    pub last_event_ms: TimestampMs,
    pub last_tool_output_ms: TimestampMs,
    pub file_mod_ms: TimestampMs,
}

/// 单个 `rollout-*.jsonl` 的增量状态机上下文。
#[derive(Debug, Clone)]
pub struct CodexRolloutTracker {
    pub path: PathBuf,
    pub session_id: String,
    pub thread_id: String,
    pub parent_thread_id: String,
    pub is_subagent: bool,
    pub cwd: String,
    pub display_name: String,
    pub message: String,
    pub last_assistant_message: String,
    pub state: SessionState,
    pub attention_reason: Option<String>,
    pub last_event_ms: TimestampMs,
    pub last_tool_output_ms: TimestampMs,
    pub file_mod_ms: TimestampMs,
    pub offset: u64,
}

impl CodexRolloutTracker {
    /// 初始化并扫描单份 `rollout-*.jsonl`（大于 512 KiB 时走 64 KiB 头部元数据 + 512 KiB 尾部窗口）。
    pub fn load_initial(path: &Path, line_buf: &mut String) -> Option<Self> {
        let mut file = File::open(path).ok()?;
        let meta = file.metadata().ok()?;
        let file_size = meta.len();
        let file_mod_ms = file_mtime_ms(&meta);

        let session_id = codex_session_id_from_path(path);
        let mut tracker = Self {
            path: path.to_path_buf(),
            session_id: session_id.clone(),
            thread_id: extract_trailing_uuid(&session_id).unwrap_or_default(),
            parent_thread_id: String::new(),
            is_subagent: false,
            cwd: String::new(),
            display_name: String::new(),
            message: String::new(),
            last_assistant_message: String::new(),
            state: SessionState::Idle,
            attention_reason: None,
            last_event_ms: file_mod_ms,
            last_tool_output_ms: 0,
            file_mod_ms,
            offset: 0,
        };

        if file_size > CODEX_TAIL_READ_THRESHOLD {
            tracker.scan_head_meta(&mut file, line_buf);
            let tail_start = file_size.saturating_sub(CODEX_TAIL_READ_THRESHOLD);
            if !tracker.scan_tail_window(&mut file, tail_start, line_buf) {
                // 尾部完整行不足 4 条（如单行超大 tool output）时回退全文件顺序读取。
                tracker.offset = 0;
                tracker.scan_from_offset(&mut file, 0, line_buf);
            }
        } else {
            tracker.scan_from_offset(&mut file, 0, line_buf);
        }

        Some(tracker)
    }

    /// 句柄级增量更新（绕过 Windows NTFS 目录元数据缓存延迟；若文件被截断则从 0 重载）。
    pub fn update_incremental(&mut self, line_buf: &mut String) -> bool {
        let Ok(mut file) = File::open(&self.path) else {
            return false;
        };
        let Ok(meta) = file.metadata() else {
            return false;
        };
        let file_size = meta.len();
        let mod_ms = file_mtime_ms(&meta);
        self.file_mod_ms = mod_ms;

        if file_size < self.offset {
            if let Some(reloaded) = Self::load_initial(&self.path, line_buf) {
                *self = reloaded;
                return true;
            }
            return false;
        }
        if file_size == self.offset {
            return false;
        }

        let prev_offset = self.offset;
        self.scan_from_offset(&mut file, prev_offset, line_buf);
        self.offset != prev_offset
    }

    fn scan_head_meta(&mut self, file: &mut File, line_buf: &mut String) {
        if file.seek(SeekFrom::Start(0)).is_err() {
            return;
        }
        let mut reader = BufReader::new(file.take(CODEX_HEAD_META_BYTES));
        loop {
            line_buf.clear();
            let Ok(n) = reader.read_line(line_buf) else {
                break;
            };
            if n == 0 {
                break;
            }
            if !line_buf.ends_with('\n') {
                break;
            }
            if line_buf.contains("session_meta") {
                self.apply_line(line_buf.trim());
            }
        }
    }

    fn scan_tail_window(
        &mut self,
        file: &mut File,
        tail_start: u64,
        line_buf: &mut String,
    ) -> bool {
        if file.seek(SeekFrom::Start(tail_start)).is_err() {
            return false;
        }
        let mut reader = BufReader::new(file);
        let mut pos = tail_start;

        // 丢弃可能从行中断开的首行碎片，直到首个 '\n'。
        line_buf.clear();
        let Ok(first_n) = reader.read_line(line_buf) else {
            return false;
        };
        if first_n == 0 || !line_buf.ends_with('\n') {
            return false;
        }
        pos = pos.saturating_add(u64::try_from(first_n).unwrap_or(0));

        let mut ring: VecDeque<String> = VecDeque::with_capacity(CODEX_TAIL_KEEP_LINES);
        let mut complete_lines = 0_usize;
        loop {
            line_buf.clear();
            let Ok(n) = reader.read_line(line_buf) else {
                break;
            };
            if n == 0 {
                break;
            }
            if !line_buf.ends_with('\n') {
                // 未写完的尾部残行不计入偏移。
                break;
            }
            pos = pos.saturating_add(u64::try_from(n).unwrap_or(0));
            let trimmed = line_buf.trim();
            if !trimmed.is_empty() {
                complete_lines = complete_lines.saturating_add(1);
                if ring.len() >= CODEX_TAIL_KEEP_LINES {
                    ring.pop_front();
                }
                ring.push_back(trimmed.to_owned());
            }
        }

        if complete_lines < 4 {
            return false;
        }
        for line in &ring {
            self.apply_line(line);
        }
        self.offset = pos;
        true
    }

    fn scan_from_offset(&mut self, file: &mut File, start_offset: u64, line_buf: &mut String) {
        if file.seek(SeekFrom::Start(start_offset)).is_err() {
            return;
        }
        let mut reader = BufReader::new(file);
        let mut pos = start_offset;
        loop {
            line_buf.clear();
            let Ok(n) = reader.read_line(line_buf) else {
                break;
            };
            if n == 0 {
                break;
            }
            if !line_buf.ends_with('\n') {
                // 尾部残行回退偏移，等待完整换行。
                break;
            }
            pos = pos.saturating_add(u64::try_from(n).unwrap_or(0));
            let trimmed = line_buf.trim();
            if !trimmed.is_empty() {
                self.apply_line(trimmed);
            }
        }
        self.offset = pos;
    }

    fn apply_line(&mut self, line: &str) {
        let Ok(Value::Object(rec)) = serde_json::from_str::<Value>(line) else {
            return;
        };
        let ts_ms = parse_time_field_ms(&rec, "timestamp").unwrap_or(self.file_mod_ms);
        let typ = rec.get("type").and_then(Value::as_str).unwrap_or("").trim();
        let Some(payload) = rec.get("payload").and_then(Value::as_object) else {
            return;
        };

        match typ {
            "session_meta" => {
                if let Some(id) = first_str(payload, &["id"]) {
                    self.thread_id = id;
                }
                if let Some(cwd) = first_str(payload, &["cwd"]) {
                    self.cwd = cwd;
                }
                if let Some(nick) = first_str(payload, &["agent_nickname", "agent_path"]) {
                    self.display_name = nick;
                }
                if let Some(sa_nick) = payload
                    .get("source")
                    .and_then(Value::as_object)
                    .and_then(|s| s.get("subagent"))
                    .and_then(Value::as_object)
                    .and_then(|sa| sa.get("thread_spawn"))
                    .and_then(Value::as_object)
                    .and_then(|ts| first_str(ts, &["agent_nickname", "agent_path"]))
                {
                    if self.display_name.is_empty() {
                        self.display_name = sa_nick;
                    }
                }
                if let Some(parent) = codex_parent_from_session_meta(payload) {
                    self.parent_thread_id = parent;
                    self.is_subagent = true;
                }
                if first_str(payload, &["thread_source"]).as_deref() == Some("subagent") {
                    self.is_subagent = true;
                }
            }
            "turn_context" => {
                // turn_context 仅携带配置（如 approval_policy / permission_profile），绝不能误触发 confirm！
                if let Some(cwd) = first_str(payload, &["cwd"]) {
                    self.cwd = cwd;
                }
            }
            "event_msg" => {
                let ptype = payload
                    .get("type")
                    .and_then(Value::as_str)
                    .unwrap_or("")
                    .trim();
                self.apply_event_or_item(ptype, payload, ts_ms);
            }
            "response_item" => {
                let ptype = payload
                    .get("type")
                    .and_then(Value::as_str)
                    .unwrap_or("")
                    .trim();
                self.apply_event_or_item(ptype, payload, ts_ms);
            }
            _ => {}
        }
    }

    fn apply_event_or_item(
        &mut self,
        ptype: &str,
        payload: &Map<String, Value>,
        ts_ms: TimestampMs,
    ) {
        let lower = ptype.to_ascii_lowercase();
        match lower.as_str() {
            "task_started" => {
                self.state = SessionState::Working;
                self.attention_reason = None;
                self.last_event_ms = self.last_event_ms.max(ts_ms);
            }
            "user_message" => {
                self.state = SessionState::Working;
                self.attention_reason = None;
                self.last_event_ms = self.last_event_ms.max(ts_ms);
                if let Some(msg) = first_str(payload, &["message", "text"]) {
                    let s = short_summary(&msg, DEFAULT_SUMMARY_CHARS);
                    if !s.is_empty() {
                        self.message = prefer_message(&self.message, &s);
                    }
                }
            }
            "custom_tool_call"
            | "function_call"
            | "mcp_tool_call"
            | "exec_command_begin"
            | "patch_apply_begin" => {
                if self.state != SessionState::Confirm {
                    self.state = SessionState::Working;
                }
                self.last_event_ms = self.last_event_ms.max(ts_ms);
            }
            "custom_tool_call_output"
            | "function_call_output"
            | "mcp_tool_call_output"
            | "reasoning"
            | "agent_message" => {
                // 工具输出/助手回复标志着审批已放行并继续执行，清除 confirm 状态。
                self.last_tool_output_ms = self.last_tool_output_ms.max(ts_ms);
                self.state = SessionState::Working;
                self.attention_reason = None;
                self.last_event_ms = self.last_event_ms.max(ts_ms);
                if lower == "agent_message" {
                    if let Some(txt) = first_str(payload, &["message", "text"]) {
                        self.last_assistant_message = txt;
                    }
                }
            }
            "message" => {
                let role = payload.get("role").and_then(Value::as_str).unwrap_or("");
                if role == "assistant" {
                    self.last_tool_output_ms = self.last_tool_output_ms.max(ts_ms);
                    self.last_event_ms = self.last_event_ms.max(ts_ms);
                    if let Some(content) = payload.get("content") {
                        let txt = extract_codex_output_text(content);
                        if !txt.is_empty() {
                            self.last_assistant_message = txt;
                        }
                    }
                }
            }
            "exec_command_output_delta" | "background_event" | "terminal_interaction" => {
                // 长耗时命令输出增量刷新活跃时间，避免 5 分钟阈值误判为闲置。
                if self.state == SessionState::Working {
                    self.last_event_ms = self.last_event_ms.max(ts_ms);
                }
            }
            "task_complete" => {
                self.state = SessionState::Done;
                self.attention_reason = None;
                self.last_tool_output_ms = self.last_tool_output_ms.max(ts_ms);
                self.last_event_ms = self.last_event_ms.max(ts_ms);
                if let Some(txt) = first_str(payload, &["last_agent_message", "message"]) {
                    self.last_assistant_message = txt;
                }
            }
            "turn_aborted" => {
                self.state = SessionState::Idle;
                self.attention_reason = None;
                self.last_tool_output_ms = self.last_tool_output_ms.max(ts_ms);
                self.last_event_ms = self.last_event_ms.max(ts_ms);
            }
            "exec_approval_request" => {
                self.state = SessionState::Confirm;
                self.attention_reason = Some(String::from("等待命令审批"));
                self.last_event_ms = self.last_event_ms.max(ts_ms);
            }
            "apply_patch_approval_request" => {
                self.state = SessionState::Confirm;
                self.attention_reason = Some(String::from("等待补丁审批"));
                self.last_event_ms = self.last_event_ms.max(ts_ms);
            }
            "request_user_input" | "user_input_request" | "elicitation_request" => {
                self.state = SessionState::Confirm;
                self.attention_reason = Some(String::from("等待用户提问"));
                self.last_event_ms = self.last_event_ms.max(ts_ms);
            }
            other if other.contains("approval_request") => {
                self.state = SessionState::Confirm;
                self.attention_reason = Some(String::from("等待权限审批"));
                self.last_event_ms = self.last_event_ms.max(ts_ms);
            }
            _ => {}
        }
    }

    /// 按当前时刻折算 TTL 衰减（含 45 秒文件写入唤醒与 24 小时丢弃阈值），输出快照。
    pub fn to_snapshot(&self, machine_id: &str, now_ms: TimestampMs) -> Option<CodexRolloutSnapshot> {
        let mod_age = now_ms.saturating_sub(self.file_mod_ms).max(0);
        if mod_age > SESSION_IDLE_DROP_TTL_MS {
            return None;
        }

        let event_age = now_ms.saturating_sub(self.last_event_ms).max(0);
        let mut eff_state = self.state;
        let mut eff_reason = self.attention_reason.clone();

        match eff_state {
            SessionState::Working if event_age > CODEX_WORKING_TTL_MS => {
                eff_state = SessionState::Idle;
                eff_reason = None;
            }
            SessionState::Confirm if event_age > CODEX_CONFIRM_TTL_MS => {
                eff_state = SessionState::Idle;
                eff_reason = None;
            }
            SessionState::Done if event_age > CODEX_DONE_TTL_MS => {
                eff_state = SessionState::Idle;
                eff_reason = None;
            }
            SessionState::Idle if mod_age < CODEX_IDLE_REVIVE_MS => {
                eff_state = SessionState::Working;
                eff_reason = None;
            }
            _ => {}
        }

        let display_name = if !self.display_name.is_empty() {
            self.display_name.clone()
        } else if !self.cwd.is_empty() {
            Path::new(&self.cwd)
                .file_name()
                .and_then(|n| n.to_str())
                .filter(|s| !s.is_empty())
                .unwrap_or(&self.session_id)
                .to_owned()
        } else {
            self.session_id.chars().take(24).collect()
        };

        let updated_at_ms = self.last_event_ms.max(self.file_mod_ms);
        let session = Session {
            machine_id: machine_id.to_owned(),
            machine_name: None,
            agent: String::from("codex"),
            session_id: self.session_id.clone(),
            display_name,
            state: eff_state,
            confidence: StateConfidence::Exact,
            attention_reason: if eff_state == SessionState::Confirm {
                eff_reason
            } else {
                None
            },
            message: (!self.message.is_empty()).then(|| self.message.clone()),
            cwd: (!self.cwd.is_empty()).then(|| self.cwd.clone()),
            last_assistant_message: (!self.last_assistant_message.is_empty())
                .then(|| self.last_assistant_message.clone()),
            parent_session_id: (!self.parent_thread_id.is_empty()
                && self.parent_thread_id != self.session_id)
                .then(|| self.parent_thread_id.clone()),
            source: Some(String::from("codex-rollout")),
            updated_at_ms,
            started_at_ms: None,
            real_usage: 0,
        };

        Some(CodexRolloutSnapshot {
            session,
            thread_id: self.thread_id.clone(),
            raw_parent_thread_id: self.parent_thread_id.clone(),
            last_event_ms: self.last_event_ms,
            last_tool_output_ms: self.last_tool_output_ms,
            file_mod_ms: self.file_mod_ms,
        })
    }
}

/// 多根目录 Codex rollout 增量跟踪器（跳过 >24h 冷文件、支持活跃文件句柄轮询与父子 ID 映射）。
#[derive(Debug, Default)]
pub struct CodexFileSourceMulti {
    trackers: HashMap<PathBuf, CodexRolloutTracker>,
    line_buf: String,
}

impl CodexFileSourceMulti {
    pub fn new() -> Self {
        Self {
            trackers: HashMap::with_capacity(32),
            line_buf: String::with_capacity(4096),
        }
    }

    /// 扫描指定根目录集合，加载新活跃 rollout 并增量推进已有 rollout。
    pub fn rescan_roots(&mut self, roots: &[PathBuf], now_ms: TimestampMs) {
        let files = collect_codex_usage_files(roots);
        let mut live_paths = HashSet::with_capacity(files.len());
        for path in files {
            let Ok(meta) = fs::metadata(&path) else {
                continue;
            };
            let mod_ms = file_mtime_ms(&meta);
            if now_ms.saturating_sub(mod_ms) > SESSION_IDLE_DROP_TTL_MS {
                continue;
            }
            live_paths.insert(path.clone());
            if let Some(tracker) = self.trackers.get_mut(&path) {
                let _changed = tracker.update_incremental(&mut self.line_buf);
            } else if let Some(tracker) = CodexRolloutTracker::load_initial(&path, &mut self.line_buf)
            {
                self.trackers.insert(path, tracker);
            }
        }
        self.trackers.retain(|p, _| live_paths.contains(p));
    }

    /// 只刷新监听事件对应的单个 rollout 文件，目录校准仍由 `rescan_roots` 负责。
    pub fn refresh_path(&mut self, path: &Path, now_ms: TimestampMs) {
        if !path.is_file() {
            self.trackers.remove(path);
            return;
        }
        let Ok(meta) = fs::metadata(path) else {
            self.trackers.remove(path);
            return;
        };
        let mod_ms = file_mtime_ms(&meta);
        if now_ms.saturating_sub(mod_ms) > SESSION_IDLE_DROP_TTL_MS {
            self.trackers.remove(path);
            return;
        }
        if let Some(tracker) = self.trackers.get_mut(path) {
            let _changed = tracker.update_incremental(&mut self.line_buf);
        } else if let Some(tracker) = CodexRolloutTracker::load_initial(path, &mut self.line_buf) {
            self.trackers.insert(path.to_path_buf(), tracker);
        }
    }

    /// 仅轮询处于 `working`/`confirm` 或最近 5 分钟内修改的活跃文件句柄（用于 Windows 2 秒快速刷新）。
    pub fn poll_active_files(&mut self, now_ms: TimestampMs) -> bool {
        let mut any_changed = false;
        for tracker in self.trackers.values_mut() {
            let recent = now_ms.saturating_sub(tracker.file_mod_ms) <= CODEX_WORKING_TTL_MS;
            if (recent || matches!(tracker.state, SessionState::Working | SessionState::Confirm))
                && tracker.update_incremental(&mut self.line_buf)
            {
                any_changed = true;
            }
        }
        any_changed
    }

    /// 生成全部 Codex 快照并将子代理 `parent_thread_id` 映射到对应父 rollout 的规范 `session_id`。
    pub fn snapshot(&self, machine_id: &str, now_ms: TimestampMs) -> Vec<CodexRolloutSnapshot> {
        let mut snaps: Vec<CodexRolloutSnapshot> = self
            .trackers
            .values()
            .filter_map(|t| t.to_snapshot(machine_id, now_ms))
            .collect();
        resolve_codex_parent_links(&mut snaps);
        snaps
    }
}

/// 一次性扫描指定 Codex 根目录（供 WSL 未挂载 fsnotify 的慢速后台刷新调用）。
pub fn scan_codex_with_meta(
    roots: &[PathBuf],
    machine_id: &str,
    now_ms: TimestampMs,
) -> Vec<CodexRolloutSnapshot> {
    let mut source = CodexFileSourceMulti::new();
    source.rescan_roots(roots, now_ms);
    source.snapshot(machine_id, now_ms)
}

fn resolve_codex_parent_links(snaps: &mut [CodexRolloutSnapshot]) {
    let mut thread_to_reported: HashMap<String, String> = HashMap::with_capacity(snaps.len());
    for s in snaps.iter() {
        if !s.thread_id.is_empty() && s.raw_parent_thread_id.is_empty() {
            thread_to_reported.insert(s.thread_id.clone(), s.session.session_id.clone());
        }
    }
    for s in snaps.iter_mut() {
        if !s.raw_parent_thread_id.is_empty() {
            if let Some(root_sid) = thread_to_reported.get(&s.raw_parent_thread_id) {
                if root_sid != &s.session.session_id {
                    s.session.parent_session_id = Some(root_sid.clone());
                }
            } else if s.raw_parent_thread_id != s.session.session_id {
                // 父 rollout 缺失时必须保留非空 parent_session_id，防止孤儿子代理混入根会话列表。
                s.session.parent_session_id = Some(s.raw_parent_thread_id.clone());
            }
        }
    }
}

fn extract_trailing_uuid(stem: &str) -> Option<String> {
    if stem.len() < 36 {
        return None;
    }
    let start = stem.len().saturating_sub(36);
    let tail = stem.get(start..)?;
    (tail.chars().filter(|c| *c == '-').count() == 4).then(|| tail.to_owned())
}

fn extract_codex_output_text(content: &Value) -> String {
    match content {
        Value::String(s) => s.trim().to_owned(),
        Value::Array(items) => {
            let mut parts = Vec::new();
            for item in items {
                if let Some(obj) = item.as_object() {
                    let typ = obj.get("type").and_then(Value::as_str).unwrap_or("");
                    if matches!(typ, "" | "output_text" | "text") {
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
    use std::fs;
    use std::io::Write;

    use core_types::session::SessionState;

    use super::{scan_codex_with_meta, CodexRolloutTracker, CODEX_TAIL_READ_THRESHOLD};

    #[test]
    fn codex_watcher_tail_window_approval_and_orphan_subagent(
    ) -> Result<(), Box<dyn std::error::Error>> {
        let dir = tempfile::tempdir()?;
        let now_ms = chrono::Utc::now().timestamp_millis();
        let ts_str = chrono::Utc::now().to_rfc3339();

        // 构造超过 512 KiB 的大 rollout 文件，验证 64 KiB 头部 + 512 KiB 尾部窗口读取与续扫偏移。
        let big_path = dir
            .path()
            .join("rollout-2026-12-14-aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa.jsonl");
        let mut f = fs::File::create(&big_path)?;
        writeln!(
            f,
            "{{\"type\":\"session_meta\",\"timestamp\":\"{ts_str}\",\"payload\":{{\"id\":\"aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa\",\"cwd\":\"/work/repo\"}}}}"
        )?;
        // turn_context 中的 approval_policy 绝不能误触发 confirm！
        writeln!(
            f,
            "{{\"type\":\"turn_context\",\"timestamp\":\"{ts_str}\",\"payload\":{{\"approval_policy\":\"on-request\",\"permission_profile\":\"strict\"}}}}"
        )?;
        let filler = "x".repeat(4000);
        for _ in 0..160 {
            writeln!(
                f,
                "{{\"type\":\"event_msg\",\"timestamp\":\"{ts_str}\",\"payload\":{{\"type\":\"exec_command_output_delta\",\"chunk\":\"{filler}\"}}}}"
            )?;
        }
        writeln!(
            f,
            "{{\"type\":\"event_msg\",\"timestamp\":\"{ts_str}\",\"payload\":{{\"type\":\"exec_approval_request\"}}}}"
        )?;
        // 追加无换行符残行，必须不提前推进 offset。
        write!(
            f,
            "{{\"type\":\"event_msg\",\"timestamp\":\"{ts_str}\",\"payload\":{{\"type\":\"function_call_output\"}}"
        )?;
        drop(f);

        let full_len = fs::metadata(&big_path)?.len();
        assert!(full_len > CODEX_TAIL_READ_THRESHOLD);

        let mut buf = String::new();
        let mut tracker = CodexRolloutTracker::load_initial(&big_path, &mut buf)
            .ok_or("load_initial failed")?;
        assert_eq!(tracker.cwd, "/work/repo");
        assert_eq!(tracker.state, SessionState::Confirm);
        assert!(tracker.offset < full_len);

        // 补全换行符后增量更新应将 confirm 转为 working。
        let mut f2 = fs::OpenOptions::new().append(true).open(&big_path)?;
        writeln!(f2, "}}")?;
        drop(f2);
        assert!(tracker.update_incremental(&mut buf));
        assert_eq!(tracker.state, SessionState::Working);
        assert_eq!(tracker.offset, fs::metadata(&big_path)?.len());

        // 孤儿子代理（无父文件）必须保留非空 parent_session_id。
        let orphan = dir
            .path()
            .join("rollout-2026-12-14-bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb.jsonl");
        fs::write(
            &orphan,
            format!(
                "{{\"type\":\"session_meta\",\"timestamp\":\"{ts_str}\",\"payload\":{{\"id\":\"bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb\",\"parent_thread_id\":\"missing-parent-uuid\"}}}}\n{{\"type\":\"event_msg\",\"timestamp\":\"{ts_str}\",\"payload\":{{\"type\":\"task_started\"}}}}\n"
            ),
        )?;

        let snaps = scan_codex_with_meta(&[dir.path().to_path_buf()], "m1", now_ms);
        let orphan_snap = snaps
            .iter()
            .find(|s| s.thread_id == "bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb")
            .ok_or("missing orphan snap")?;
        assert_eq!(
            orphan_snap.session.parent_session_id.as_deref(),
            Some("missing-parent-uuid")
        );
        Ok(())
    }
}
