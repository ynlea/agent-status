//! 设备心跳、会话状态流转与历史、10 分钟一次性配对令牌、标题质量保护与离线巡检清理。

use base64::engine::general_purpose::URL_SAFE_NO_PAD;
use base64::Engine;
use core_types::common::{now_timestamp_ms, TimestampMs};
use core_types::mcp::{McpGatewaySettings, McpMachineSummary, MCP_DEFAULT_CALL_LOG_RETENTION_DAYS};
use core_types::session::{
    HistoryEntry, HistoryListResponse, HistoryQuery, Machine, MonitorHeartbeatRequest,
    MonitorHeartbeatResponse, ReportRequest, Session, SessionState, SessionSyncRequest,
    StateConfidence, DEFAULT_PAIRING_TTL_SEC,
};
use foldhash::{HashMap, HashMapExt, HashSet, HashSetExt};
use rusqlite::{params, Connection, OptionalExtension};

use crate::crypto::{generate_pairing_token, new_machine_id, sha256_hex};
use crate::sqlite::{truncate_utf8_bytes, SqliteStore};
use crate::usage::{recompute_session_rollups_tx, RollupTargetKey};
use crate::{ApplyReportOutcome, CleanupResult, DeviceStore, StoreError};

const MIN_PAIRING_TTL_SEC: u32 = 60;
const MAX_PAIRING_TTL_SEC: u32 = 3600;
const DEFAULT_HISTORY_LIMIT: usize = 50;
const MAX_HISTORY_LIMIT: usize = 200;

const GENERIC_STATUS_TITLES: [&str; 17] = [
    "工作中",
    "已完成",
    "需确认",
    "空闲",
    "停止",
    "思考中",
    "会话更新",
    "task_started",
    "task_complete",
    "user_message",
    "turn_aborted",
    "stopped",
    "stop",
    "working",
    "done",
    "idle",
    "confirm",
];

const GENERIC_TITLE_PREFIXES: [&str; 6] = [
    "agy-",
    "claude-pid-",
    "codex-pid-",
    "pi-pid-",
    "omp-pid-",
    "openclaw-pid-",
];

pub(crate) fn has_cjk(s: &str) -> bool {
    s.chars().any(|ch| {
        matches!(
            ch as u32,
            0x3400..=0x4DBF
                | 0x4E00..=0x9FFF
                | 0xF900..=0xFAFF
                | 0x20000..=0x2A6DF
                | 0x2A700..=0x2B73F
                | 0x2B740..=0x2B81F
                | 0x2B820..=0x2CEAF
        )
    })
}

pub(crate) fn cwd_base_name(cwd: &str) -> &str {
    let trimmed = cwd.trim();
    if trimmed.is_empty() {
        return "";
    }
    let clean = trimmed.trim_end_matches(['/', '\\']);
    clean
        .rsplit(['/', '\\'])
        .next()
        .map(str::trim)
        .unwrap_or("")
}

pub(crate) fn short_session_label(sid: &str) -> String {
    let trimmed = sid.trim();
    let chars: Vec<char> = trimmed.chars().collect();
    if chars.len() <= 16 {
        return trimmed.to_owned();
    }
    let head: String = chars.iter().take(8).collect();
    let tail: String = chars.iter().skip(chars.len().saturating_sub(4)).collect();
    format!("{head}…{tail}")
}

pub(crate) fn fallback_session_title(title: &str, cwd: &str, session_id: &str) -> String {
    let t = title.trim();
    if !t.is_empty() {
        return t.to_owned();
    }
    let base = cwd_base_name(cwd);
    if !base.is_empty() {
        return base.to_owned();
    }
    short_session_label(session_id)
}

fn looks_like_uuid(s: &str) -> bool {
    let bytes = s.as_bytes();
    if bytes.len() != 36 {
        return false;
    }
    for (i, &b) in bytes.iter().enumerate() {
        if matches!(i, 8 | 13 | 18 | 23) {
            if b != b'-' {
                return false;
            }
        } else if !b.is_ascii_hexdigit() {
            return false;
        }
    }
    true
}

/// 判断候选标题是否只是目录兜底名、UUID、进程标识或泛化状态词。
pub fn is_dir_like_or_generic_title(title: &str, cwd: &str, session_id: &str) -> bool {
    let t = title.trim();
    if t.is_empty() {
        return true;
    }
    let base = cwd_base_name(cwd);
    if !base.is_empty() && t.eq_ignore_ascii_case(base) {
        return true;
    }
    let sid = session_id.trim();
    if !sid.is_empty()
        && (t.eq_ignore_ascii_case(sid) || t.eq_ignore_ascii_case(&short_session_label(sid)))
    {
        return true;
    }
    if looks_like_uuid(t) {
        return true;
    }
    let low = t.to_ascii_lowercase();
    if GENERIC_STATUS_TITLES.iter().any(|&g| g == low || g == t) {
        return true;
    }
    GENERIC_TITLE_PREFIXES.iter().any(|&pfx| low.starts_with(pfx))
}

/// 保护高质量真实会话标题不被目录名、UUID 或状态词覆盖，并在中文标题到达时升级英文自动标题。
pub fn pick_best_session_title(
    existing_title: &str,
    incoming_title: &str,
    cwd: &str,
    session_id: &str,
) -> String {
    let cur = existing_title.trim();
    let inc = incoming_title.trim();
    if inc.is_empty() {
        return cur.to_owned();
    }
    if cur.is_empty() {
        return inc.to_owned();
    }
    let cur_generic = is_dir_like_or_generic_title(cur, cwd, session_id);
    let inc_generic = is_dir_like_or_generic_title(inc, cwd, session_id);
    if cur_generic && !inc_generic {
        return inc.to_owned();
    }
    if !cur_generic && inc_generic {
        return cur.to_owned();
    }
    if !cur_generic && !inc_generic && !has_cjk(cur) && has_cjk(inc) {
        return inc.to_owned();
    }
    cur.to_owned()
}

pub(crate) fn extract_session_title_from_status(s: &Session) -> String {
    let cwd = s.cwd.as_deref().unwrap_or("");
    let disp = s.display_name.trim();
    let msg = s.message.as_deref().unwrap_or("").trim();
    let is_subagent = s
        .parent_session_id
        .as_deref()
        .is_some_and(|p| !p.trim().is_empty());

    if is_subagent {
        if !disp.is_empty() && !is_dir_like_or_generic_title(disp, cwd, &s.session_id) {
            return disp.to_owned();
        }
        if !msg.is_empty() && !is_dir_like_or_generic_title(msg, cwd, &s.session_id) {
            return msg.to_owned();
        }
        return disp.to_owned();
    }
    if !msg.is_empty() && !is_dir_like_or_generic_title(msg, cwd, &s.session_id) {
        return msg.to_owned();
    }
    if !disp.is_empty() && !is_dir_like_or_generic_title(disp, cwd, &s.session_id) {
        return disp.to_owned();
    }
    disp.to_owned()
}

pub(crate) fn compact_plain_summary(raw: &str, max_chars: usize) -> String {
    let limit = if max_chars == 0 { 96 } else { max_chars };
    let normalized = raw.replace("\r\n", "\n").replace('\r', "\n");
    let mut chosen = String::new();
    let mut in_fence = false;

    for line in normalized.split('\n') {
        let mut trim = line.trim();
        if trim.starts_with("```") {
            in_fence = !in_fence;
            continue;
        }
        if in_fence || trim.is_empty() {
            continue;
        }
        trim = trim.trim_start_matches(['#', '>', '*', '+', '-', '•', ' ']);
        let cleaned = trim
            .replace("**", "")
            .replace("__", "")
            .replace('`', "");
        let cleaned = cleaned.trim();
        if cleaned.is_empty() || cleaned == "---" {
            continue;
        }
        chosen = cleaned.split_whitespace().collect::<Vec<_>>().join(" ");
        break;
    }
    if chosen.is_empty() {
        return String::new();
    }
    let count = chosen.chars().count();
    if count <= limit {
        return chosen;
    }
    let mut prefix: String = chosen.chars().take(limit.saturating_sub(1)).collect();
    prefix = prefix.trim_end().to_owned();
    prefix.push('…');
    prefix
}

pub(crate) fn build_history_transition_detail(
    s: &Session,
    to: SessionState,
    session_title: &str,
) -> String {
    let title = session_title.trim();
    match to {
        SessionState::Confirm => {
            if let Some(reason) = s.attention_reason.as_deref().map(str::trim) {
                if !reason.is_empty() {
                    return compact_plain_summary(reason, 96);
                }
            }
            if let Some(reply) = s.last_assistant_message.as_deref() {
                let sum = compact_plain_summary(reply, 96);
                if !sum.is_empty() && !sum.eq_ignore_ascii_case(title) {
                    return sum;
                }
            }
            String::new()
        }
        SessionState::Done => {
            if let Some(reply) = s.last_assistant_message.as_deref() {
                let sum = compact_plain_summary(reply, 96);
                if !sum.is_empty() && !sum.eq_ignore_ascii_case(title) {
                    return sum;
                }
            }
            String::new()
        }
        SessionState::Working => {
            let cwd = s.cwd.as_deref().unwrap_or("");
            if let Some(msg) = s.message.as_deref().map(str::trim) {
                if !msg.is_empty()
                    && !is_dir_like_or_generic_title(msg, cwd, &s.session_id)
                    && !msg.eq_ignore_ascii_case(title)
                {
                    return compact_plain_summary(msg, 96);
                }
            }
            String::new()
        }
        SessionState::Idle => String::new(),
    }
}

pub(crate) fn parse_session_state(raw: &str) -> SessionState {
    match raw.trim().to_ascii_lowercase().as_str() {
        "confirm" => SessionState::Confirm,
        "working" => SessionState::Working,
        "done" => SessionState::Done,
        _ => SessionState::Idle,
    }
}

pub(crate) fn parse_state_confidence(raw: &str) -> StateConfidence {
    match raw.trim().to_ascii_lowercase().as_str() {
        "inferred" => StateConfidence::Inferred,
        _ => StateConfidence::Exact,
    }
}

pub(crate) fn confidence_as_str(c: StateConfidence) -> &'static str {
    match c {
        StateConfidence::Exact => "exact",
        StateConfidence::Inferred => "inferred",
    }
}

/// 维护 `session_projects` 持久映射，确保高质量会话标题与非空工作目录不被退化覆写。
#[expect(
    clippy::too_many_arguments,
    reason = "session_projects 复合主键与多列合并需传入完整元信息字段"
)]
pub(crate) fn upsert_session_project_tx(
    conn: &Connection,
    machine_id: &str,
    agent: &str,
    session_id: &str,
    machine_name: &str,
    cwd: &str,
    incoming_title: &str,
    parent_session_id: &str,
    now_ms: TimestampMs,
) -> Result<bool, StoreError> {
    let mid = machine_id.trim();
    let ag = agent.trim().to_ascii_lowercase();
    let sid = session_id.trim();
    if mid.is_empty() || ag.is_empty() || sid.is_empty() {
        return Ok(false);
    }
    let mname = machine_name.trim();
    let inc_cwd = cwd.trim();
    let inc_title = incoming_title.trim();
    let inc_parent = parent_session_id.trim();

    let existing: Option<(String, String, String, String)> = conn
        .query_row(
            "SELECT machine_name, cwd, title, parent_session_id
             FROM session_projects
             WHERE machine_id = ?1 AND agent = ?2 AND session_id = ?3",
            params![mid, ag, sid],
            |row| Ok((row.get(0)?, row.get(1)?, row.get(2)?, row.get(3)?)),
        )
        .optional()?;

    let (old_mname, old_cwd, old_title, old_parent) = existing.unwrap_or_default();
    let next_mname = if !mname.is_empty() { mname } else { &old_mname };
    let next_cwd = if !inc_cwd.is_empty() {
        inc_cwd
    } else {
        &old_cwd
    };
    let next_title = pick_best_session_title(&old_title, inc_title, next_cwd, sid);
    let next_parent = if !inc_parent.is_empty() && inc_parent != sid {
        inc_parent
    } else {
        &old_parent
    };

    let changed = next_mname != old_mname
        || next_cwd != old_cwd
        || next_title != old_title
        || next_parent != old_parent;

    if !changed && (!old_mname.is_empty() || !old_cwd.is_empty() || !old_title.is_empty()) {
        return Ok(false);
    }

    conn.execute(
        "INSERT INTO session_projects(
           machine_id, agent, session_id, machine_name, cwd, title, parent_session_id, updated_at_ms
         ) VALUES(?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8)
         ON CONFLICT(machine_id, agent, session_id) DO UPDATE SET
           machine_name = excluded.machine_name,
           cwd = excluded.cwd,
           title = excluded.title,
           parent_session_id = excluded.parent_session_id,
           updated_at_ms = excluded.updated_at_ms",
        params![
            mid,
            ag,
            sid,
            next_mname,
            next_cwd,
            next_title,
            next_parent,
            now_ms
        ],
    )?;
    Ok(changed)
}

pub(crate) fn upsert_mcp_machine_summary_tx(
    conn: &Connection,
    machine_id: &str,
    summary: &McpMachineSummary,
    now_ms: TimestampMs,
) -> Result<(), StoreError> {
    if machine_id.trim().is_empty() {
        return Ok(());
    }
    let mut copy = summary.clone();
    if copy.updated_at_ms <= 0 {
        copy.updated_at_ms = now_ms;
    }
    let raw = serde_json::to_string(&copy)?;
    conn.execute(
        "INSERT INTO mcp_machine_summaries(machine_id, summary_json, updated_at_ms)
         VALUES(?1, ?2, ?3)
         ON CONFLICT(machine_id) DO UPDATE SET
           summary_json = excluded.summary_json,
           updated_at_ms = excluded.updated_at_ms",
        params![machine_id, raw, now_ms],
    )?;
    if !copy.enabled {
        conn.execute(
            "INSERT INTO mcp_machine_details(
               machine_id, upstreams_json, sessions_json, clients_json, updated_at_ms
             ) VALUES(?1, '[]', '[]', '[]', ?2)
             ON CONFLICT(machine_id) DO UPDATE SET
               upstreams_json = '[]',
               sessions_json = '[]',
               clients_json = '[]',
               updated_at_ms = excluded.updated_at_ms",
            params![machine_id, now_ms],
        )?;
    }
    Ok(())
}

pub(crate) fn attach_real_usage_conn(
    conn: &Connection,
    sessions: &mut [Session],
) -> Result<(), StoreError> {
    if sessions.is_empty() {
        return Ok(());
    }
    let mut stmt = conn.prepare(
        "SELECT real_usage FROM session_rollups
         WHERE rollup_kind = 0 AND machine_id = ?1 AND agent = ?2 AND session_id = ?3",
    )?;
    for sess in sessions.iter_mut() {
        let usage: Option<i64> = stmt
            .query_row(
                params![sess.machine_id, sess.agent, sess.session_id],
                |row| row.get(0),
            )
            .optional()?;
        if let Some(val) = usage {
            sess.real_usage = val;
        }
    }
    Ok(())
}

fn read_machine_row(row: &rusqlite::Row<'_>) -> rusqlite::Result<Machine> {
    let machine_id: String = row.get(0)?;
    let machine_name: String = row.get(1)?;
    let name_locked: i64 = row.get(2)?;
    let platform: String = row.get(3)?;
    let arch: String = row.get(4)?;
    let version: String = row.get(5)?;
    let binary_sha256: String = row.get(6)?;
    let online: i64 = row.get(7)?;
    let last_seen_at_ms: i64 = row.get(8)?;
    let mcp_json: String = row.get(9)?;
    let mcp_gateway = if mcp_json.trim().is_empty() {
        None
    } else {
        serde_json::from_str::<McpMachineSummary>(&mcp_json).ok()
    };
    Ok(Machine {
        machine_id,
        machine_name,
        name_locked: name_locked != 0,
        platform,
        arch: (!arch.is_empty()).then_some(arch),
        version: (!version.is_empty()).then_some(version),
        binary_sha256: (!binary_sha256.is_empty()).then_some(binary_sha256),
        online: online != 0,
        last_seen_at_ms,
        mcp_gateway,
    })
}

fn clamp_pairing_ttl_sec(ttl_sec: u32) -> u32 {
    if ttl_sec == 0 {
        DEFAULT_PAIRING_TTL_SEC
    } else {
        ttl_sec.clamp(MIN_PAIRING_TTL_SEC, MAX_PAIRING_TTL_SEC)
    }
}

impl DeviceStore for SqliteStore {
    fn apply_session_sync(
        &self,
        req: &SessionSyncRequest,
    ) -> Result<crate::ApplySessionSyncOutcome, StoreError> {
        crate::sync::apply_session_sync(self, req)
    }

    fn apply_monitor_heartbeat(
        &self,
        req: &MonitorHeartbeatRequest,
    ) -> Result<MonitorHeartbeatResponse, StoreError> {
        crate::sync::apply_monitor_heartbeat(self, req)
    }

    fn apply_report_detailed(&self, req: &ReportRequest) -> Result<ApplyReportOutcome, StoreError> {
        self.with_immediate_tx(|tx| self.apply_report_tx(tx, req))
    }

    fn apply_report_tx(
        &self,
        tx: &rusqlite::Transaction<'_>,
        req: &ReportRequest,
    ) -> Result<ApplyReportOutcome, StoreError> {
        let mid = req.machine_id.trim();
        if mid.is_empty() {
            return Err(StoreError::InvalidInput(String::from(
                "machine_id is required",
            )));
        }
        let now_ms = if req.reported_at_ms > 0 {
            req.reported_at_ms
        } else {
            now_timestamp_ms()
        };
        let arch = req
            .arch
            .as_deref()
            .unwrap_or("")
            .trim()
            .to_ascii_lowercase();
        let version = req.version.as_deref().unwrap_or("").trim();
        let bin_sha = req
            .binary_sha256
            .as_deref()
            .unwrap_or("")
            .trim()
            .to_ascii_lowercase();
        let req_name = req.machine_name.trim();
        let fallback_name = if req_name.is_empty() { mid } else { req_name };
        let platform = req.platform.trim();

        let prices_snapshot = self.price_cache_snapshot();
        let mut price_map = crate::pricing::PriceCache::new();
        price_map.load_all(prices_snapshot);

            let prev_online: Option<i64> = tx
                .query_row(
                    "SELECT online FROM machines WHERE machine_id = ?1",
                    params![mid],
                    |row| row.get(0),
                )
                .optional()?;
            let was_online = prev_online == Some(1);

            tx.execute(
                "INSERT INTO machines(
                   machine_id, machine_name, name_locked, platform, arch, version, binary_sha256, online, last_seen_at_ms
                 ) VALUES(?1, ?2, 0, ?3, ?4, ?5, ?6, 1, ?7)
                 ON CONFLICT(machine_id) DO UPDATE SET
                   machine_name = CASE
                     WHEN machines.name_locked = 1 THEN machines.machine_name
                     WHEN excluded.machine_name != '' THEN excluded.machine_name
                     ELSE machines.machine_name
                   END,
                   platform = CASE WHEN excluded.platform != '' THEN excluded.platform ELSE machines.platform END,
                   arch = CASE WHEN excluded.arch != '' THEN excluded.arch ELSE machines.arch END,
                   version = CASE WHEN excluded.version != '' THEN excluded.version ELSE machines.version END,
                   binary_sha256 = CASE WHEN excluded.binary_sha256 != '' THEN excluded.binary_sha256 ELSE machines.binary_sha256 END,
                   online = 1,
                   last_seen_at_ms = excluded.last_seen_at_ms",
                params![mid, fallback_name, platform, arch, version, bin_sha, now_ms],
            )?;

            if let Some(mcp_summary) = req.mcp_gateway.as_ref() {
                upsert_mcp_machine_summary_tx(tx, mid, mcp_summary, now_ms)?;
            }

            let effective_name: String = tx
                .query_row(
                    "SELECT machine_name FROM machines WHERE machine_id = ?1",
                    params![mid],
                    |row| row.get(0),
                )
                .unwrap_or_else(|_| fallback_name.to_owned());

            let mut keep: HashSet<(String, String)> = HashSet::with_capacity(req.sessions.len());
            let mut dirty_raw: HashSet<RollupTargetKey> = HashSet::new();
            let mut dirty_root: HashSet<RollupTargetKey> = HashSet::new();
            let mut changed = Vec::new();
            let mut removed_sessions = Vec::new();

            for raw_sess in &req.sessions {
                let agent = raw_sess.agent.trim().to_ascii_lowercase();
                let sid = raw_sess.session_id.trim();
                if agent.is_empty() || sid.is_empty() {
                    continue;
                }
                keep.insert((agent.clone(), sid.to_owned()));

                let mut sess = raw_sess.clone();
                sess.machine_id = mid.to_owned();
                sess.machine_name = Some(effective_name.clone());
                sess.agent = agent.clone();
                sess.session_id = sid.to_owned();
                if sess.updated_at_ms <= 0 {
                    sess.updated_at_ms = now_ms;
                }

                let existing: Option<(String, i64)> = tx
                    .query_row(
                        "SELECT state, started_at_ms FROM sessions
                         WHERE machine_id = ?1 AND agent = ?2 AND session_id = ?3",
                        params![mid, agent, sid],
                        |row| Ok((row.get(0)?, row.get(1)?)),
                    )
                    .optional()?;

                let (exists, old_state_str, old_started_ms) = match existing {
                    Some((st, started)) => (true, st, started),
                    None => (false, String::new(), 0),
                };
                let old_state = parse_session_state(&old_state_str);

                // started_at_ms 仅记录当前连续 working 阶段的起点，离开 working 清零。
                let next_started_ms = if sess.state == SessionState::Working {
                    let entering_working = !exists || old_state != SessionState::Working;
                    if !entering_working && old_started_ms > 0 {
                        old_started_ms
                    } else if sess.updated_at_ms > 0 {
                        sess.updated_at_ms
                    } else {
                        now_ms
                    }
                } else {
                    0
                };
                sess.started_at_ms = (next_started_ms > 0).then_some(next_started_ms);

                let status_title = extract_session_title_from_status(&sess);
                let effective_title = if !status_title.is_empty() {
                    status_title.clone()
                } else {
                    sess.message.as_deref().unwrap_or("").trim().to_owned()
                };

                let mut duration_sec = 0_i64;
                if exists
                    && old_state == SessionState::Working
                    && matches!(sess.state, SessionState::Done | SessionState::Confirm)
                    && old_started_ms > 0
                {
                    let end_ms = if sess.updated_at_ms > 0 {
                        sess.updated_at_ms
                    } else {
                        now_ms
                    };
                    let d = (end_ms - old_started_ms) / 1000;
                    if d > 0 && d < 86_400 {
                        duration_sec = d;
                    }
                }

                let state_changed = !exists || old_state != sess.state;
                if state_changed {
                    let skip_initial_idle = !exists && sess.state == SessionState::Idle;
                    if !skip_initial_idle {
                        let prev_str = if exists { old_state.as_str() } else { "" };
                        let detail =
                            build_history_transition_detail(&sess, sess.state, &effective_title);
                        tx.execute(
                            "INSERT INTO history(
                               machine_id, machine_name, agent, session_id, display_name,
                               prev_state, state, message, detail, duration_sec, at_ms
                             ) VALUES(?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11)",
                            params![
                                mid,
                                effective_name,
                                agent,
                                sid,
                                sess.display_name,
                                prev_str,
                                sess.state.as_str(),
                                effective_title,
                                detail,
                                duration_sec,
                                sess.updated_at_ms,
                            ],
                        )?;
                    }
                    changed.push(sess.clone());
                }

                let parent_sid = sess
                    .parent_session_id
                    .as_deref()
                    .map(str::trim)
                    .filter(|p| !p.is_empty() && *p != sid)
                    .unwrap_or("");
                tx.execute(
                    "INSERT INTO sessions(
                       machine_id, agent, session_id, display_name, state, confidence,
                       attention_reason, message, cwd, last_assistant_message,
                       parent_session_id, source, updated_at_ms, started_at_ms
                     ) VALUES(?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12, ?13, ?14)
                     ON CONFLICT(machine_id, agent, session_id) DO UPDATE SET
                       display_name = excluded.display_name,
                       state = excluded.state,
                       confidence = excluded.confidence,
                       attention_reason = excluded.attention_reason,
                       message = excluded.message,
                       cwd = CASE WHEN excluded.cwd != '' THEN excluded.cwd ELSE sessions.cwd END,
                       last_assistant_message = CASE
                         WHEN excluded.last_assistant_message != '' THEN excluded.last_assistant_message
                         ELSE sessions.last_assistant_message
                       END,
                       parent_session_id = excluded.parent_session_id,
                       source = CASE WHEN excluded.source != '' THEN excluded.source ELSE sessions.source END,
                       updated_at_ms = excluded.updated_at_ms,
                       started_at_ms = excluded.started_at_ms",
                    params![
                        mid,
                        agent,
                        sid,
                        sess.display_name,
                        sess.state.as_str(),
                        confidence_as_str(sess.confidence),
                        sess.attention_reason.as_deref().unwrap_or(""),
                        sess.message.as_deref().unwrap_or(""),
                        sess.cwd.as_deref().unwrap_or(""),
                        sess.last_assistant_message.as_deref().unwrap_or(""),
                        parent_sid,
                        sess.source.as_deref().unwrap_or(""),
                        sess.updated_at_ms,
                        next_started_ms,
                    ],
                )?;

                if (sess.cwd.as_deref().is_some_and(|c| !c.trim().is_empty())
                    || !status_title.is_empty()
                    || !effective_name.is_empty())
                    && upsert_session_project_tx(
                        tx,
                        mid,
                        &agent,
                        sid,
                        &effective_name,
                        sess.cwd.as_deref().unwrap_or(""),
                        &status_title,
                        parent_sid,
                        sess.updated_at_ms,
                    )?
                {
                    let rk = RollupTargetKey {
                        machine_id: mid.to_owned(),
                        agent: agent.clone(),
                        session_id: sid.to_owned(),
                    };
                    dirty_raw.insert(rk.clone());
                    if !parent_sid.is_empty() {
                        dirty_root.insert(RollupTargetKey {
                            machine_id: mid.to_owned(),
                            agent,
                            session_id: parent_sid.to_owned(),
                        });
                    } else {
                        dirty_root.insert(rk);
                    }
                }
            }

            if req.full_snapshot {
                let mut stmt = tx.prepare(
                    "SELECT agent, session_id, display_name, state, message, cwd, parent_session_id
                     FROM sessions WHERE machine_id = ?1",
                )?;
                let rows = stmt.query_map(params![mid], |row| {
                    Ok((
                        row.get::<_, String>(0)?,
                        row.get::<_, String>(1)?,
                        row.get::<_, String>(2)?,
                        row.get::<_, String>(3)?,
                        row.get::<_, String>(4)?,
                        row.get::<_, String>(5)?,
                        row.get::<_, String>(6)?,
                    ))
                })?;
                let mut stale = Vec::new();
                for r in rows {
                    let row = r?;
                    if !keep.contains(&(row.0.clone(), row.1.clone())) {
                        stale.push(row);
                    }
                }
                drop(stmt);

                for (agent, sid, display_name, state_str, message, cwd, parent_sid) in stale {
                    tx.execute(
                        "DELETE FROM sessions WHERE machine_id = ?1 AND agent = ?2 AND session_id = ?3",
                        params![mid, agent, sid],
                    )?;
                    removed_sessions.push((agent.clone(), sid.clone()));
                    let prev_state = parse_session_state(&state_str);
                    if prev_state != SessionState::Idle {
                        tx.execute(
                            "INSERT INTO history(
                               machine_id, machine_name, agent, session_id, display_name,
                               prev_state, state, message, detail, duration_sec, at_ms
                             ) VALUES(?1, ?2, ?3, ?4, ?5, ?6, 'idle', ?7, '', 0, ?8)",
                            params![
                                mid,
                                effective_name,
                                agent,
                                sid,
                                display_name,
                                prev_state.as_str(),
                                message,
                                now_ms
                            ],
                        )?;
                        changed.push(Session {
                            machine_id: mid.to_owned(),
                            machine_name: Some(effective_name.clone()),
                            agent,
                            session_id: sid,
                            display_name,
                            state: SessionState::Idle,
                            confidence: StateConfidence::Exact,
                            attention_reason: None,
                            message: (!message.is_empty()).then_some(message),
                            cwd: (!cwd.is_empty()).then_some(cwd),
                            last_assistant_message: None,
                            parent_session_id: (!parent_sid.is_empty()).then_some(parent_sid),
                            source: None,
                            updated_at_ms: now_ms,
                            started_at_ms: None,
                            real_usage: 0,
                        });
                    }
                }
            }

            if !dirty_raw.is_empty() || !dirty_root.is_empty() {
                recompute_session_rollups_tx(
                    tx,
                    self.fts_enabled(),
                    &|m| price_map.lookup(m),
                    &dirty_raw,
                    &dirty_root,
                )?;
            }

            attach_real_usage_conn(tx, &mut changed)?;

            Ok(ApplyReportOutcome {
                changed,
                removed_sessions,
                was_online,
            })
    }

    fn get_machine(&self, machine_id: &str) -> Result<Option<Machine>, StoreError> {
        let mid = machine_id.trim();
        if mid.is_empty() {
            return Ok(None);
        }
        let conn = self.borrow_reader()?;
        let row = conn
            .query_row(
                "SELECT m.machine_id, m.machine_name, m.name_locked, m.platform, m.arch,
                        m.version, m.binary_sha256, m.online, m.last_seen_at_ms,
                        COALESCE(ms.summary_json, '')
                 FROM machines m
                 LEFT JOIN mcp_machine_summaries ms ON ms.machine_id = m.machine_id
                 WHERE m.machine_id = ?1",
                params![mid],
                read_machine_row,
            )
            .optional()?;
        Ok(row)
    }

    fn list_machines(&self) -> Result<Vec<Machine>, StoreError> {
        let conn = self.borrow_reader()?;
        let mut stmt = conn.prepare(
            "SELECT m.machine_id, m.machine_name, m.name_locked, m.platform, m.arch,
                    m.version, m.binary_sha256, m.online, m.last_seen_at_ms,
                    COALESCE(ms.summary_json, '')
             FROM machines m
             LEFT JOIN mcp_machine_summaries ms ON ms.machine_id = m.machine_id
             ORDER BY m.online DESC, LOWER(m.machine_name) ASC, m.machine_id ASC",
        )?;
        let rows = stmt.query_map([], read_machine_row)?;
        let mut out = Vec::new();
        for item in rows {
            out.push(item?);
        }
        Ok(out)
    }

    fn rename_machine(&self, machine_id: &str, name: &str) -> Result<Machine, StoreError> {
        let mid = machine_id.trim();
        let trimmed_name = name.trim();
        if mid.is_empty() {
            return Err(StoreError::InvalidInput(String::from(
                "machine_id is required",
            )));
        }
        if trimmed_name.is_empty() {
            return Err(StoreError::InvalidInput(String::from(
                "machine_name must not be empty",
            )));
        }
        let clean_name = truncate_utf8_bytes(trimmed_name, 128);
        let fts_enabled = self.fts_enabled();
        self.with_immediate_tx(|tx| {
            let n = tx.execute(
                "UPDATE machines SET machine_name = ?1, name_locked = 1 WHERE machine_id = ?2",
                params![clean_name, mid],
            )?;
            if n == 0 {
                return Err(StoreError::MachineNotFound(mid.to_owned()));
            }
            tx.execute(
                "UPDATE session_projects SET machine_name = ?1 WHERE machine_id = ?2",
                params![clean_name, mid],
            )?;
            let r_updated = tx.execute(
                "UPDATE session_rollups
                 SET machine_name = ?1,
                     search_text = display_name || ' ' || cwd || ' ' || models_csv || ' ' || ?1 || ' ' || session_id || ' ' || agent
                 WHERE machine_id = ?2",
                params![clean_name, mid],
            )?;
            if fts_enabled && r_updated > 0 {
                tx.execute(
                    "INSERT INTO session_rollups_fts(session_rollups_fts) VALUES('rebuild')",
                    [],
                )?;
            }
            let machine = tx.query_row(
                "SELECT m.machine_id, m.machine_name, m.name_locked, m.platform, m.arch,
                        m.version, m.binary_sha256, m.online, m.last_seen_at_ms,
                        COALESCE(ms.summary_json, '')
                 FROM machines m
                 LEFT JOIN mcp_machine_summaries ms ON ms.machine_id = m.machine_id
                 WHERE m.machine_id = ?1",
                params![mid],
                read_machine_row,
            )?;
            Ok(machine)
        })
    }

    fn delete_machine(&self, machine_id: &str) -> Result<(), StoreError> {
        let mid = machine_id.trim();
        if mid.is_empty() {
            return Err(StoreError::InvalidInput(String::from(
                "machine_id is required",
            )));
        }
        let fts_enabled = self.fts_enabled();
        self.with_immediate_tx(|tx| {
            let n = tx.execute("DELETE FROM machines WHERE machine_id = ?1", params![mid])?;
            if n == 0 {
                return Err(StoreError::MachineNotFound(mid.to_owned()));
            }
            let stmts = [
                "DELETE FROM sessions WHERE machine_id = ?1",
                "DELETE FROM history WHERE machine_id = ?1",
                "DELETE FROM usage_events WHERE machine_id = ?1",
                "DELETE FROM usage_hourly_rollups WHERE machine_id = ?1",
                "DELETE FROM session_projects WHERE machine_id = ?1",
                "DELETE FROM session_rollups WHERE machine_id = ?1",
                "DELETE FROM session_context_snapshots WHERE machine_id = ?1",
                "DELETE FROM quota_snapshots WHERE machine_id = ?1",
                "DELETE FROM quota_diagnostics WHERE machine_id = ?1",
                "DELETE FROM machine_commands WHERE machine_id = ?1",
                "DELETE FROM mcp_device_overrides WHERE machine_id = ?1",
                "DELETE FROM mcp_machine_summaries WHERE machine_id = ?1",
                "DELETE FROM mcp_machine_details WHERE machine_id = ?1",
                "DELETE FROM mcp_call_summaries WHERE machine_id = ?1",
                "DELETE FROM mcp_entry_tokens WHERE machine_id = ?1",
                "DELETE FROM skill_machine_status WHERE machine_id = ?1",
                "DELETE FROM skill_assignments WHERE machine_id = ?1",
                "DELETE FROM skill_records WHERE machine_id = ?1",
            ];
            for sql in stmts {
                tx.execute(sql, params![mid])?;
            }
            let machine_scope = format!("machine:{mid}");
            tx.execute(
                "DELETE FROM mcp_secrets WHERE scope = ?1",
                params![machine_scope],
            )?;
            if fts_enabled {
                tx.execute(
                    "INSERT INTO session_rollups_fts(session_rollups_fts) VALUES('rebuild')",
                    [],
                )?;
            }
            Ok(())
        })
    }

    fn create_pairing_token(
        &self,
        ttl_sec: u32,
        label: Option<&str>,
    ) -> Result<(String, TimestampMs), StoreError> {
        let ttl = clamp_pairing_ttl_sec(ttl_sec);
        let (raw, token_hash) = generate_pairing_token();
        let now_ms = now_timestamp_ms();
        let expires_at_ms = now_ms.saturating_add(i64::from(ttl) * 1_000);
        let clean_label = label
            .map(|l| truncate_utf8_bytes(l.trim(), 120))
            .unwrap_or_default();
        let old_used_cut = now_ms.saturating_sub(86_400_000);

        self.with_immediate_tx(|tx| {
            tx.execute(
                "DELETE FROM pairing_tokens
                 WHERE expires_at_ms < ?1 OR (used_at_ms > 0 AND used_at_ms < ?2)",
                params![now_ms, old_used_cut],
            )?;
            tx.execute(
                "INSERT INTO pairing_tokens(token_hash, label, expires_at_ms, used_at_ms, used_by, created_at_ms)
                 VALUES(?1, ?2, ?3, 0, '', ?4)",
                params![token_hash, clean_label, expires_at_ms, now_ms],
            )?;
            Ok(())
        })?;
        Ok((raw, expires_at_ms))
    }

    fn consume_pairing_token(&self, raw_token: &str, machine_id: &str) -> Result<bool, StoreError> {
        let trimmed = raw_token.trim();
        if trimmed.is_empty() {
            return Ok(false);
        }
        let token_hash = sha256_hex(trimmed.as_bytes());
        let now_ms = now_timestamp_ms();
        let used_by = machine_id.trim();
        self.with_immediate_tx(|tx| {
            let n = tx.execute(
                "UPDATE pairing_tokens
                 SET used_at_ms = ?1, used_by = ?2
                 WHERE token_hash = ?3 AND used_at_ms = 0 AND expires_at_ms > ?1",
                params![now_ms, used_by, token_hash],
            )?;
            Ok(n == 1)
        })
    }

    fn exchange_pairing_token(
        &self,
        raw_token: &str,
        machine_id: Option<&str>,
        machine_name: Option<&str>,
        platform: Option<&str>,
        arch: Option<&str>,
    ) -> Result<Option<(String, String)>, StoreError> {
        let trimmed = raw_token.trim();
        if trimmed.is_empty() {
            return Ok(None);
        }
        let token_hash = sha256_hex(trimmed.as_bytes());
        let now_ms = now_timestamp_ms();
        let resolved_id = machine_id
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(str::to_owned)
            .unwrap_or_else(new_machine_id);
        let resolved_name = machine_name
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(str::to_owned)
            .unwrap_or_else(|| resolved_id.clone());
        let plat = platform.map(str::trim).unwrap_or("");
        let arch_clean = arch
            .map(str::trim)
            .unwrap_or("")
            .to_ascii_lowercase();

        self.with_immediate_tx(|tx| {
            let n = tx.execute(
                "UPDATE pairing_tokens
                 SET used_at_ms = ?1, used_by = ?2
                 WHERE token_hash = ?3 AND used_at_ms = 0 AND expires_at_ms > ?1",
                params![now_ms, resolved_id, token_hash],
            )?;
            if n != 1 {
                return Ok(None);
            }
            tx.execute(
                "INSERT INTO machines(
                   machine_id, machine_name, name_locked, platform, arch, version, binary_sha256, online, last_seen_at_ms
                 ) VALUES(?1, ?2, 0, ?3, ?4, '', '', 1, ?5)
                 ON CONFLICT(machine_id) DO UPDATE SET
                   machine_name = CASE
                     WHEN machines.name_locked = 1 THEN machines.machine_name
                     WHEN excluded.machine_name != '' THEN excluded.machine_name
                     ELSE machines.machine_name
                   END,
                   platform = CASE WHEN excluded.platform != '' THEN excluded.platform ELSE machines.platform END,
                   arch = CASE WHEN excluded.arch != '' THEN excluded.arch ELSE machines.arch END,
                   online = 1,
                   last_seen_at_ms = excluded.last_seen_at_ms",
                params![resolved_id, resolved_name, plat, arch_clean, now_ms],
            )?;
            let effective_name: String = tx
                .query_row(
                    "SELECT machine_name FROM machines WHERE machine_id = ?1",
                    params![resolved_id],
                    |row| row.get(0),
                )
                .unwrap_or_else(|_| resolved_name.clone());
            Ok(Some((resolved_id, effective_name)))
        })
    }

    fn cleanup_stale(
        &self,
        history_ttl_sec: i64,
        history_max: usize,
        machine_offline_after_sec: i64,
        now_ms: TimestampMs,
    ) -> Result<CleanupResult, StoreError> {
        let now = if now_ms > 0 {
            now_ms
        } else {
            now_timestamp_ms()
        };

        self.with_immediate_tx(|tx| {
            let mut res = CleanupResult::default();

            if history_ttl_sec > 0 {
                let cut_ms = now.saturating_sub(history_ttl_sec.saturating_mul(1_000));
                let deleted = tx.execute("DELETE FROM history WHERE at_ms < ?1", params![cut_ms])?;
                res.history_deleted = res.history_deleted.saturating_add(deleted);
            }

            if history_max > 0 {
                let total: i64 =
                    tx.query_row("SELECT COUNT(*) FROM history", [], |row| row.get(0))?;
                if total > history_max as i64 {
                    let extra = total - history_max as i64;
                    let deleted = tx.execute(
                        "DELETE FROM history WHERE id IN (SELECT id FROM history ORDER BY id ASC LIMIT ?1)",
                        params![extra],
                    )?;
                    res.history_deleted = res.history_deleted.saturating_add(deleted);
                }
            }

            if machine_offline_after_sec > 0 {
                let cut_ms = now.saturating_sub(machine_offline_after_sec.saturating_mul(1_000));
                let mut stmt = tx.prepare(
                    "SELECT m.machine_id, m.machine_name, m.name_locked, m.platform, m.arch,
                            m.version, m.binary_sha256, 0, m.last_seen_at_ms,
                            COALESCE(ms.summary_json, '')
                     FROM machines m
                     LEFT JOIN mcp_machine_summaries ms ON ms.machine_id = m.machine_id
                     WHERE m.online = 1 AND m.last_seen_at_ms < ?1",
                )?;
                let rows = stmt.query_map(params![cut_ms], read_machine_row)?;
                for item in rows {
                    res.offline_machines.push(item?);
                }
                drop(stmt);

                if !res.offline_machines.is_empty() {
                    tx.execute(
                        "UPDATE machines SET online = 0 WHERE online = 1 AND last_seen_at_ms < ?1",
                        params![cut_ms],
                    )?;
                }
            }

            // 离线设备的 working/confirm 会话重置为 idle，保留 done 记录供用户查看结果。
            let mut stmt = tx.prepare(
                "SELECT s.machine_id,
                        CASE WHEN m.machine_name != '' THEN m.machine_name ELSE s.machine_id END,
                        s.agent, s.session_id, s.display_name, s.state, s.confidence,
                        s.attention_reason, s.message, s.cwd, s.last_assistant_message,
                        s.parent_session_id, s.source, s.updated_at_ms
                 FROM sessions s
                 JOIN machines m ON m.machine_id = s.machine_id
                 WHERE m.online = 0 AND s.state IN ('working', 'confirm')",
            )?;
            let stuck_rows = stmt.query_map([], |row| {
                let state_str: String = row.get(5)?;
                let conf_str: String = row.get(6)?;
                let attention_reason: String = row.get(7)?;
                let message: String = row.get(8)?;
                let cwd: String = row.get(9)?;
                let last_assistant: String = row.get(10)?;
                let parent_sid: String = row.get(11)?;
                let source: String = row.get(12)?;
                Ok((
                    Session {
                        machine_id: row.get(0)?,
                        machine_name: Some(row.get(1)?),
                        agent: row.get(2)?,
                        session_id: row.get(3)?,
                        display_name: row.get(4)?,
                        state: parse_session_state(&state_str),
                        confidence: parse_state_confidence(&conf_str),
                        attention_reason: (!attention_reason.is_empty())
                            .then_some(attention_reason),
                        message: (!message.is_empty()).then_some(message),
                        cwd: (!cwd.is_empty()).then_some(cwd),
                        last_assistant_message: (!last_assistant.is_empty())
                            .then_some(last_assistant),
                        parent_session_id: (!parent_sid.is_empty()).then_some(parent_sid),
                        source: (!source.is_empty()).then_some(source),
                        updated_at_ms: row.get(13)?,
                        started_at_ms: None,
                        real_usage: 0,
                    },
                    parse_session_state(&state_str),
                ))
            })?;
            let mut stuck = Vec::new();
            for item in stuck_rows {
                stuck.push(item?);
            }
            drop(stmt);

            for (mut sess, from_state) in stuck {
                let title = extract_session_title_from_status(&sess);
                let effective_title = if !title.is_empty() {
                    title
                } else {
                    sess.message.as_deref().unwrap_or("").to_owned()
                };
                tx.execute(
                    "UPDATE sessions
                     SET state = 'idle', attention_reason = '', started_at_ms = 0
                     WHERE machine_id = ?1 AND agent = ?2 AND session_id = ?3",
                    params![sess.machine_id, sess.agent, sess.session_id],
                )?;
                tx.execute(
                    "INSERT INTO history(
                       machine_id, machine_name, agent, session_id, display_name,
                       prev_state, state, message, detail, duration_sec, at_ms
                     ) VALUES(?1, ?2, ?3, ?4, ?5, ?6, 'idle', ?7, ?8, 0, ?9)",
                    params![
                        sess.machine_id,
                        sess.machine_name.as_deref().unwrap_or(""),
                        sess.agent,
                        sess.session_id,
                        sess.display_name,
                        from_state.as_str(),
                        effective_title,
                        "设备离线，已自动结束运行中状态",
                        now,
                    ],
                )?;
                sess.state = SessionState::Idle;
                sess.attention_reason = None;
                sess.started_at_ms = None;
                res.reset_sessions.push(sess);
            }

            attach_real_usage_conn(tx, &mut res.reset_sessions)?;

            // 按 mcp_settings.call_log_retention_days 清理过期 MCP 调用摘要。
            let retention_days = tx
                .query_row(
                    "SELECT settings_json FROM mcp_settings WHERE id = 1",
                    [],
                    |row| row.get::<_, String>(0),
                )
                .optional()?
                .and_then(|raw| serde_json::from_str::<McpGatewaySettings>(&raw).ok())
                .map(|s| s.call_log_retention_days)
                .filter(|&d| d > 0)
                .unwrap_or(MCP_DEFAULT_CALL_LOG_RETENTION_DAYS);
            let call_cut = now.saturating_sub(i64::from(retention_days) * 86_400_000);
            tx.execute(
                "DELETE FROM mcp_call_summaries WHERE occurred_at_ms < ?1",
                params![call_cut],
            )?;

            Ok(res)
        })
    }
}

pub(crate) fn list_sessions_impl(
    store: &SqliteStore,
    machine_id: &str,
) -> Result<Vec<Session>, StoreError> {
    let conn = store.borrow_reader()?;
    let mid = machine_id.trim();
    let sql = if mid.is_empty() {
        "SELECT s.machine_id,
                COALESCE(NULLIF(m.machine_name, ''), s.machine_id),
                s.agent, s.session_id, s.display_name, s.state, s.confidence,
                s.attention_reason, s.message, s.cwd, s.last_assistant_message,
                s.parent_session_id, s.source, s.updated_at_ms, s.started_at_ms
         FROM sessions s
         LEFT JOIN machines m ON m.machine_id = s.machine_id
         ORDER BY s.updated_at_ms DESC"
    } else {
        "SELECT s.machine_id,
                COALESCE(NULLIF(m.machine_name, ''), s.machine_id),
                s.agent, s.session_id, s.display_name, s.state, s.confidence,
                s.attention_reason, s.message, s.cwd, s.last_assistant_message,
                s.parent_session_id, s.source, s.updated_at_ms, s.started_at_ms
         FROM sessions s
         LEFT JOIN machines m ON m.machine_id = s.machine_id
         WHERE s.machine_id = ?1
         ORDER BY s.updated_at_ms DESC"
    };
    let mut stmt = conn.prepare(sql)?;
    let mapper = |row: &rusqlite::Row<'_>| -> rusqlite::Result<Session> {
        let state_str: String = row.get(5)?;
        let conf_str: String = row.get(6)?;
        let attention_reason: String = row.get(7)?;
        let message: String = row.get(8)?;
        let cwd: String = row.get(9)?;
        let last_assistant: String = row.get(10)?;
        let parent_sid: String = row.get(11)?;
        let source: String = row.get(12)?;
        let started_at_ms: i64 = row.get(14)?;
        Ok(Session {
            machine_id: row.get(0)?,
            machine_name: Some(row.get(1)?),
            agent: row.get(2)?,
            session_id: row.get(3)?,
            display_name: row.get(4)?,
            state: parse_session_state(&state_str),
            confidence: parse_state_confidence(&conf_str),
            attention_reason: (!attention_reason.is_empty()).then_some(attention_reason),
            message: (!message.is_empty()).then_some(message),
            cwd: (!cwd.is_empty()).then_some(cwd),
            last_assistant_message: (!last_assistant.is_empty()).then_some(last_assistant),
            parent_session_id: (!parent_sid.is_empty()).then_some(parent_sid),
            source: (!source.is_empty()).then_some(source),
            updated_at_ms: row.get(13)?,
            started_at_ms: (started_at_ms > 0).then_some(started_at_ms),
            real_usage: 0,
        })
    };

    let mut list = Vec::new();
    if mid.is_empty() {
        for item in stmt.query_map([], mapper)? {
            list.push(item?);
        }
    } else {
        for item in stmt.query_map(params![mid], mapper)? {
            list.push(item?);
        }
    }
    attach_real_usage_conn(&conn, &mut list)?;
    Ok(list)
}

fn encode_history_cursor(at_ms: TimestampMs, id: i64) -> String {
    URL_SAFE_NO_PAD.encode(format!("{at_ms}\n{id}").as_bytes())
}

fn decode_history_cursor(raw: &str) -> Result<(TimestampMs, i64), StoreError> {
    let bytes = URL_SAFE_NO_PAD
        .decode(raw.trim())
        .map_err(|_| StoreError::InvalidInput(String::from("invalid history cursor")))?;
    let text = String::from_utf8(bytes)
        .map_err(|_| StoreError::InvalidInput(String::from("invalid history cursor")))?;
    let (ts_s, id_s) = text
        .split_once('\n')
        .ok_or_else(|| StoreError::InvalidInput(String::from("invalid history cursor")))?;
    let at_ms = ts_s
        .parse::<i64>()
        .map_err(|_| StoreError::InvalidInput(String::from("invalid history cursor")))?;
    let id = id_s
        .parse::<i64>()
        .map_err(|_| StoreError::InvalidInput(String::from("invalid history cursor")))?;
    Ok((at_ms, id))
}

pub(crate) fn list_history_impl(
    store: &SqliteStore,
    query: &HistoryQuery,
) -> Result<HistoryListResponse, StoreError> {
    let limit = query
        .limit
        .filter(|&l| l > 0)
        .unwrap_or(DEFAULT_HISTORY_LIMIT)
        .min(MAX_HISTORY_LIMIT);

    let cursor = match query
        .cursor
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty())
    {
        Some(raw) => Some(decode_history_cursor(raw)?),
        None => None,
    };

    let mut where_parts: Vec<&str> = Vec::new();
    let mut bind_values: Vec<rusqlite::types::Value> = Vec::new();

    if let Some(mid) = query
        .machine_id
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty())
    {
        where_parts.push("h.machine_id = ?");
        bind_values.push(rusqlite::types::Value::Text(mid.to_owned()));
    }
    if let Some(ag) = query
        .agent
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty())
    {
        where_parts.push("h.agent = ?");
        bind_values.push(rusqlite::types::Value::Text(ag.to_ascii_lowercase()));
    }
    if let Some(sid) = query
        .session_id
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty())
    {
        where_parts.push("h.session_id = ?");
        bind_values.push(rusqlite::types::Value::Text(sid.to_owned()));
    }
    if let Some((cur_at, cur_id)) = cursor {
        where_parts.push("(h.at_ms < ? OR (h.at_ms = ? AND h.id < ?))");
        bind_values.push(rusqlite::types::Value::Integer(cur_at));
        bind_values.push(rusqlite::types::Value::Integer(cur_at));
        bind_values.push(rusqlite::types::Value::Integer(cur_id));
    }

    let where_clause = if where_parts.is_empty() {
        String::new()
    } else {
        format!(" WHERE {}", where_parts.join(" AND "))
    };
    bind_values.push(rusqlite::types::Value::Integer((limit + 1) as i64));

    let sql = format!(
        "SELECT h.id, h.machine_id, COALESCE(NULLIF(m.machine_name, ''), h.machine_name, h.machine_id),
                h.agent, h.session_id, h.display_name, h.prev_state, h.state,
                h.message, h.detail, h.duration_sec, h.at_ms
         FROM history h
         LEFT JOIN machines m ON m.machine_id = h.machine_id{where_clause}
         ORDER BY h.at_ms DESC, h.id DESC
         LIMIT ?"
    );

    let conn = store.borrow_reader()?;
    let mut stmt = conn.prepare(&sql)?;
    let rows = stmt.query_map(rusqlite::params_from_iter(bind_values.iter()), |row| {
        let id: i64 = row.get(0)?;
        let mname: String = row.get(2)?;
        let display_name: String = row.get(5)?;
        let prev_str: String = row.get(6)?;
        let state_str: String = row.get(7)?;
        let message: String = row.get(8)?;
        let detail: String = row.get(9)?;
        let entry = HistoryEntry {
            machine_id: row.get(1)?,
            machine_name: (!mname.is_empty()).then_some(mname),
            agent: row.get(3)?,
            session_id: row.get(4)?,
            display_name: (!display_name.is_empty()).then_some(display_name),
            from_state: (!prev_str.is_empty()).then(|| parse_session_state(&prev_str)),
            to_state: parse_session_state(&state_str),
            message: (!message.is_empty()).then_some(message),
            detail: (!detail.is_empty()).then_some(detail),
            duration_sec: row.get(10)?,
            at_ms: row.get(11)?,
        };
        Ok((id, entry))
    })?;

    let mut collected = Vec::with_capacity(limit + 1);
    for item in rows {
        collected.push(item?);
    }
    let has_more = collected.len() > limit;
    if has_more {
        collected.truncate(limit);
    }
    let next_cursor = if has_more {
        collected
            .last()
            .map(|(id, entry)| encode_history_cursor(entry.at_ms, *id))
    } else {
        None
    };
    let items = collected.into_iter().map(|(_, entry)| entry).collect();

    Ok(HistoryListResponse {
        items,
        has_more,
        next_cursor,
    })
}

pub(crate) fn load_machine_name_map(conn: &Connection) -> Result<HashMap<String, String>, StoreError> {
    let mut stmt = conn.prepare("SELECT machine_id, machine_name FROM machines")?;
    let rows = stmt.query_map([], |row| Ok((row.get::<_, String>(0)?, row.get::<_, String>(1)?)))?;
    let mut out = HashMap::new();
    for item in rows {
        let (id, name) = item?;
        if !name.trim().is_empty() {
            out.insert(id, name);
        }
    }
    Ok(out)
}
