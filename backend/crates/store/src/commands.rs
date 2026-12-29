//! 远程运维命令队列、单机严格串行租约、自更新互斥去重与 `awaiting_online` 上线确认状态机。

use core_types::command::{
    CommandListQuery, CommandPayload, CommandProgressRequest, CommandResultRequest, CommandStage,
    CommandStatus, CommandType, EnqueueCommandRequest, MachineCommand, COMMAND_APP_MONITOR,
};
use core_types::common::{now_timestamp_ms, TimestampMs};
use rusqlite::{params, Connection};
use serde::Deserialize;

use crate::crypto::new_command_id;
use crate::sqlite::{truncate_utf8_bytes, SqliteStore};
use crate::{CommandStore, StoreError};

pub const COMMAND_QUEUED_TIMEOUT_MS: i64 = 120_000;
pub const COMMAND_RUNNING_TIMEOUT_MS: i64 = 60_000;
pub const COMMAND_MAX_RUNNING_TOTAL_MS: i64 = 300_000;
pub const COMMAND_LEASE_MS: i64 = 60_000;
pub const SELF_UPDATE_LEASE_MS: i64 = 180_000;
pub const SELF_UPDATE_AWAITING_ONLINE_MS: i64 = 120_000;
pub const SELF_UPDATE_MAX_RUNNING_TOTAL_MS: i64 = 900_000;
pub const MAX_COMMAND_RECENT_SEC: u32 = 365 * 24 * 3600;

const COMMAND_SELECT_COLS: &str = "id, machine_id, app, type, payload_json, status,
       stage, stage_message, progress, error_message, result_json,
       created_at_ms, updated_at_ms, started_at_ms, finished_at_ms, lease_until_ms";

/// 严格校验远程自更新 `download_url` 仅允许空值或本站 `/api/v2/releases/download`（兼容 `/api/v1/...`）相对路径。
pub fn validate_release_download_url(raw: &str) -> Result<(), StoreError> {
    if raw.is_empty() {
        return Ok(());
    }
    if raw
        .chars()
        .any(|c| (c as u32) <= 0x20 || (c as u32) == 0x7f || c.is_whitespace() || c.is_control())
    {
        return Err(StoreError::InvalidInput(String::from(
            "download_url must not contain whitespace or control characters",
        )));
    }
    if raw.starts_with("//") || raw.contains('\\') || raw.contains('#') {
        return Err(StoreError::InvalidInput(String::from(
            "download_url must be a clean relative releases download path",
        )));
    }
    let low = raw.to_ascii_lowercase();
    if raw.contains("..") || low.contains("%2e%2e") {
        return Err(StoreError::InvalidInput(String::from(
            "download_url must not contain path traversal",
        )));
    }
    let allowed = raw == "/api/v2/releases/download"
        || raw.starts_with("/api/v2/releases/download?")
        || raw == "/api/v1/releases/download"
        || raw.starts_with("/api/v1/releases/download?");
    if !allowed {
        return Err(StoreError::InvalidInput(String::from(
            "download_url must start with /api/v2/releases/download or /api/v1/releases/download",
        )));
    }
    Ok(())
}

fn validate_enqueue(machine_id: &str, req: &EnqueueCommandRequest) -> Result<(), StoreError> {
    if machine_id.trim().is_empty() {
        return Err(StoreError::InvalidInput(String::from(
            "machine_id is required",
        )));
    }
    let app = req.app.trim();
    if !app.is_empty() && app != COMMAND_APP_MONITOR {
        return Err(StoreError::InvalidInput(String::from(
            "app must be monitor",
        )));
    }
    if let Some(url) = req.payload.download_url.as_deref() {
        validate_release_download_url(url)?;
    }
    if req.command_type == CommandType::UpdateUsageConfig {
        if let Some(mode_raw) = req.payload.usage_wsl_mode.as_deref() {
            let mode = mode_raw.trim().to_ascii_lowercase();
            let valid = matches!(
                mode.as_str(),
                "" | "both"
                    | "native-only"
                    | "wsl-only"
                    | "wsl-first"
                    | "native-first"
                    | "auto"
                    | "off"
                    | "native"
                    | "wsl"
            );
            if !valid {
                return Err(StoreError::InvalidInput(String::from(
                    "invalid usage_wsl_mode",
                )));
            }
        }
    }
    Ok(())
}

fn enum_to_snake<T: serde::Serialize>(val: &T) -> Result<String, StoreError> {
    let raw = serde_json::to_string(val)?;
    Ok(raw.trim_matches('"').to_owned())
}

fn parse_command_type(s: &str) -> Result<CommandType, StoreError> {
    serde_json::from_str(&format!("\"{s}\"")).map_err(StoreError::Json)
}

fn parse_command_status(s: &str) -> CommandStatus {
    serde_json::from_str(&format!("\"{s}\"")).unwrap_or(CommandStatus::Queued)
}

fn parse_command_stage(s: &str) -> Option<CommandStage> {
    let t = s.trim();
    if t.is_empty() {
        return None;
    }
    serde_json::from_str(&format!("\"{t}\"")).ok()
}

fn clamp_extend_ms(stage: CommandStage, extend_sec: Option<u32>) -> i64 {
    match extend_sec.filter(|&v| v > 0) {
        Some(sec) => i64::from(sec.clamp(30, 180)) * 1_000,
        None => {
            if stage == CommandStage::AwaitingOnline {
                SELF_UPDATE_AWAITING_ONLINE_MS
            } else {
                SELF_UPDATE_LEASE_MS
            }
        }
    }
}

#[derive(Debug, Default, Deserialize)]
struct SelfUpdateResultMeta {
    #[serde(default)]
    from_version: String,
    #[serde(default)]
    to_version: String,
    #[serde(default)]
    from_sha256: String,
    #[serde(default)]
    sha256: String,
    #[serde(default)]
    restart_scheduled: bool,
}

fn parse_self_update_result_meta(raw: Option<&str>) -> SelfUpdateResultMeta {
    raw.map(str::trim)
        .filter(|s| !s.is_empty())
        .and_then(|s| serde_json::from_str::<SelfUpdateResultMeta>(s).ok())
        .unwrap_or_default()
}

pub(crate) fn normalize_semver_tag(v: &str) -> String {
    let trimmed = v.trim();
    trimmed
        .strip_prefix('v')
        .or_else(|| trimmed.strip_prefix('V'))
        .unwrap_or(trimmed)
        .to_owned()
}

fn matches_self_update_target(
    cmd: &MachineCommand,
    report_version: Option<&str>,
    report_sha: Option<&str>,
) -> bool {
    let meta = parse_self_update_result_meta(cmd.result_json.as_deref());
    let rep_sha = report_sha.unwrap_or("").trim().to_ascii_lowercase();
    let rep_ver = report_version.unwrap_or("").trim();

    let want_sha = if !meta.sha256.trim().is_empty() {
        meta.sha256.trim().to_ascii_lowercase()
    } else {
        cmd.payload
            .sha256
            .as_deref()
            .unwrap_or("")
            .trim()
            .to_ascii_lowercase()
    };
    if !want_sha.is_empty() && !rep_sha.is_empty() {
        return rep_sha == want_sha;
    }

    let want_ver = if !meta.to_version.trim().is_empty()
        && !meta.to_version.trim().eq_ignore_ascii_case("latest")
    {
        meta.to_version.trim()
    } else {
        cmd.payload.target_version.as_deref().unwrap_or("").trim()
    };
    if !want_ver.is_empty() && !want_ver.eq_ignore_ascii_case("latest") {
        if !rep_ver.is_empty() {
            return normalize_semver_tag(rep_ver) == normalize_semver_tag(want_ver);
        }
        return false;
    }

    let from_sha = meta.from_sha256.trim().to_ascii_lowercase();
    if !from_sha.is_empty() && !rep_sha.is_empty() && rep_sha != from_sha {
        return true;
    }
    let from_ver = meta.from_version.trim();
    !from_ver.is_empty()
        && !rep_ver.is_empty()
        && normalize_semver_tag(rep_ver) != normalize_semver_tag(from_ver)
}

fn should_defer_self_update_to_online(
    cmd: &MachineCommand,
    req: &CommandResultRequest,
    res_json: Option<&str>,
) -> bool {
    if cmd.command_type != CommandType::SelfUpdate || req.status != CommandStatus::Succeeded {
        return false;
    }
    if req.stage == Some(CommandStage::Completed) {
        return false;
    }
    parse_self_update_result_meta(res_json).restart_scheduled
}

fn running_timed_out(cmd: &MachineCommand, now_ms: TimestampMs) -> Option<&'static str> {
    if cmd.status != CommandStatus::Running {
        return None;
    }
    if cmd.command_type == CommandType::SelfUpdate {
        if let Some(lease) = cmd.lease_until_ms {
            if lease < now_ms {
                if matches!(
                    cmd.stage,
                    Some(CommandStage::AwaitingOnline | CommandStage::Restarting)
                ) {
                    return Some("等待新版本重启上线超时");
                }
                return Some("升级执行超时");
            }
        }
        if let Some(started) = cmd.started_at_ms {
            if started < now_ms.saturating_sub(SELF_UPDATE_MAX_RUNNING_TOTAL_MS) {
                return Some("升级总耗时超时");
            }
        }
        if cmd.lease_until_ms.is_none() {
            if let Some(started) = cmd.started_at_ms {
                if started < now_ms.saturating_sub(COMMAND_RUNNING_TIMEOUT_MS) {
                    return Some("running timeout");
                }
            }
        }
        return None;
    }
    if let Some(lease) = cmd.lease_until_ms {
        if lease < now_ms {
            return Some("running timeout");
        }
        if cmd
            .started_at_ms
            .is_some_and(|st| st < now_ms.saturating_sub(COMMAND_MAX_RUNNING_TOTAL_MS))
        {
            return Some("running timeout");
        }
        return None;
    }
    let cut = now_ms.saturating_sub(COMMAND_RUNNING_TIMEOUT_MS);
    if cmd.started_at_ms.is_some_and(|st| st < cut) {
        Some("running timeout")
    } else {
        None
    }
}

fn command_timed_out(cmd: &MachineCommand, now_ms: TimestampMs) -> Option<&'static str> {
    match cmd.status {
        CommandStatus::Queued => {
            if cmd.created_at_ms < now_ms.saturating_sub(COMMAND_QUEUED_TIMEOUT_MS) {
                Some("queued timeout")
            } else {
                None
            }
        }
        CommandStatus::Running => running_timed_out(cmd, now_ms),
        _ => None,
    }
}

fn scan_command_row(row: &rusqlite::Row<'_>) -> Result<MachineCommand, StoreError> {
    let id: String = row.get(0)?;
    let machine_id: String = row.get(1)?;
    let app: String = row.get(2)?;
    let type_str: String = row.get(3)?;
    let payload_str: String = row.get(4)?;
    let status_str: String = row.get(5)?;
    let stage_str: String = row.get(6)?;
    let stage_msg: String = row.get(7)?;
    let progress_i64: i64 = row.get(8)?;
    let err_msg: String = row.get(9)?;
    let res_json: String = row.get(10)?;
    let created_at_ms: i64 = row.get(11)?;
    let updated_at_ms: i64 = row.get(12)?;
    let started_at_ms: i64 = row.get(13)?;
    let finished_at_ms: i64 = row.get(14)?;
    let lease_until_ms: i64 = row.get(15)?;

    let command_type = parse_command_type(&type_str)?;
    let payload = serde_json::from_str::<CommandPayload>(&payload_str).unwrap_or_default();

    Ok(MachineCommand {
        id,
        machine_id,
        app,
        command_type,
        payload,
        status: parse_command_status(&status_str),
        stage: parse_command_stage(&stage_str),
        stage_message: (!stage_msg.is_empty()).then_some(stage_msg),
        progress: progress_i64.clamp(0, 100) as u8,
        error_message: (!err_msg.is_empty()).then_some(err_msg),
        result_json: (!res_json.is_empty()).then_some(res_json),
        created_at_ms,
        updated_at_ms: (updated_at_ms > 0).then_some(updated_at_ms),
        started_at_ms: (started_at_ms > 0).then_some(started_at_ms),
        finished_at_ms: (finished_at_ms > 0).then_some(finished_at_ms),
        lease_until_ms: (lease_until_ms > 0).then_some(lease_until_ms),
    })
}

fn load_command_conn(conn: &Connection, id: &str) -> Result<MachineCommand, StoreError> {
    let sql = format!("SELECT {COMMAND_SELECT_COLS} FROM machine_commands WHERE id = ?1");
    let mut stmt = conn.prepare(&sql)?;
    let mut rows = stmt.query(params![id])?;
    match rows.next()? {
        Some(row) => scan_command_row(row),
        None => Err(StoreError::CommandNotFound(id.to_owned())),
    }
}

fn expire_commands_tx(
    conn: &Connection,
    now_ms: TimestampMs,
) -> Result<Vec<MachineCommand>, StoreError> {
    let sql = format!(
        "SELECT {COMMAND_SELECT_COLS} FROM machine_commands WHERE status IN ('queued', 'running')"
    );
    let mut stmt = conn.prepare(&sql)?;
    let mut rows = stmt.query([])?;
    let mut candidates = Vec::new();
    while let Some(row) = rows.next()? {
        candidates.push(scan_command_row(row)?);
    }
    drop(rows);
    drop(stmt);

    let mut expired = Vec::new();
    for mut cmd in candidates {
        let Some(reason) = command_timed_out(&cmd, now_ms) else {
            continue;
        };
        let stage_msg = if cmd.command_type == CommandType::SelfUpdate {
            if reason == "queued timeout" {
                String::from("等待设备响应超时")
            } else {
                reason.to_owned()
            }
        } else {
            cmd.stage_message.clone().unwrap_or_default()
        };
        let old_status = enum_to_snake(&cmd.status)?;
        let n = conn.execute(
            "UPDATE machine_commands
             SET status = 'timed_out', stage_message = ?1, error_message = ?2,
                 finished_at_ms = ?3, updated_at_ms = ?3, lease_until_ms = 0
             WHERE id = ?4 AND status = ?5",
            params![stage_msg, reason, now_ms, cmd.id, old_status],
        )?;
        if n > 0 {
            cmd.status = CommandStatus::TimedOut;
            cmd.stage_message = (!stage_msg.is_empty()).then_some(stage_msg);
            cmd.error_message = Some(reason.to_owned());
            cmd.finished_at_ms = Some(now_ms);
            cmd.updated_at_ms = Some(now_ms);
            cmd.lease_until_ms = None;
            expired.push(cmd);
        }
    }
    Ok(expired)
}

impl CommandStore for SqliteStore {
    fn enqueue_command(
        &self,
        machine_id: &str,
        req: &EnqueueCommandRequest,
    ) -> Result<MachineCommand, StoreError> {
        let mid = machine_id.trim();
        validate_enqueue(mid, req)?;
        let now_ms = now_timestamp_ms();
        let type_str = enum_to_snake(&req.command_type)?;
        let payload_json = serde_json::to_string(&req.payload)?;
        let target_version = req
            .payload
            .target_version
            .as_deref()
            .unwrap_or("")
            .trim()
            .to_owned();

        let mut cmd = MachineCommand {
            id: new_command_id(),
            machine_id: mid.to_owned(),
            app: String::from(COMMAND_APP_MONITOR),
            command_type: req.command_type,
            payload: req.payload.clone(),
            status: CommandStatus::Queued,
            stage: None,
            stage_message: None,
            progress: 0,
            error_message: None,
            result_json: None,
            created_at_ms: now_ms,
            updated_at_ms: Some(now_ms),
            started_at_ms: None,
            finished_at_ms: None,
            lease_until_ms: None,
        };
        if req.command_type == CommandType::SelfUpdate {
            cmd.stage = Some(CommandStage::Queued);
            cmd.stage_message = Some(String::from("排队等待设备接收"));
        }
        let stage_str = match cmd.stage {
            Some(st) => enum_to_snake(&st)?,
            None => String::new(),
        };

        self.with_immediate_tx(|tx| {
            if req.command_type == CommandType::SelfUpdate {
                let sql = format!(
                    "SELECT {COMMAND_SELECT_COLS}
                     FROM machine_commands
                     WHERE machine_id = ?1 AND type = 'self_update' AND status IN ('queued', 'running')
                     ORDER BY created_at_ms DESC
                     LIMIT 1"
                );
                let mut stmt = tx.prepare(&sql)?;
                let mut rows = stmt.query(params![mid])?;
                let existing = match rows.next()? {
                    Some(row) => Some(scan_command_row(row)?),
                    None => None,
                };
                drop(rows);
                drop(stmt);

                if let Some(ex) = existing {
                    if let Some(reason) = command_timed_out(&ex, now_ms) {
                        let stage_msg = if reason == "queued timeout" {
                            "等待设备响应超时"
                        } else {
                            reason
                        };
                        let old_status = enum_to_snake(&ex.status)?;
                        tx.execute(
                            "UPDATE machine_commands
                             SET status = 'timed_out', stage_message = ?1, error_message = ?2,
                                 finished_at_ms = ?3, updated_at_ms = ?3, lease_until_ms = 0
                             WHERE id = ?4 AND status = ?5",
                            params![stage_msg, reason, now_ms, ex.id, old_status],
                        )?;
                    } else {
                        return Err(StoreError::UpgradeInProgress(Box::new(ex)));
                    }
                }
            }

            tx.execute(
                "INSERT INTO machine_commands(
                   id, machine_id, app, type, payload_json, status, stage, progress,
                   stage_message, target_version, result_json, error_message,
                   lease_until_ms, created_at_ms, updated_at_ms, started_at_ms, finished_at_ms
                 ) VALUES(?1, ?2, ?3, ?4, ?5, 'queued', ?6, 0, ?7, ?8, '', '', 0, ?9, ?9, 0, 0)",
                params![
                    cmd.id,
                    cmd.machine_id,
                    cmd.app,
                    type_str,
                    payload_json,
                    stage_str,
                    cmd.stage_message.as_deref().unwrap_or(""),
                    target_version,
                    now_ms,
                ],
            )?;
            Ok(cmd)
        })
    }

    fn pull_commands(
        &self,
        machine_id: &str,
        _limit: usize,
    ) -> Result<Vec<MachineCommand>, StoreError> {
        let mid = machine_id.trim();
        if mid.is_empty() {
            return Err(StoreError::InvalidInput(String::from(
                "machine_id is required",
            )));
        }
        let now_ms = now_timestamp_ms();
        self.with_immediate_tx(|tx| {
            let _ = expire_commands_tx(tx, now_ms)?;

            // 严格单机串行：仍有运行中命令时禁止拉取下一条。
            let running: i64 = tx.query_row(
                "SELECT COUNT(1) FROM machine_commands WHERE machine_id = ?1 AND status = 'running'",
                params![mid],
                |row| row.get(0),
            )?;
            if running > 0 {
                return Ok(Vec::new());
            }

            let sql = format!(
                "SELECT {COMMAND_SELECT_COLS}
                 FROM machine_commands
                 WHERE machine_id = ?1 AND status = 'queued'
                 ORDER BY created_at_ms ASC, rowid ASC
                 LIMIT 1"
            );
            let mut stmt = tx.prepare(&sql)?;
            let mut rows = stmt.query(params![mid])?;
            let maybe_cmd = match rows.next()? {
                Some(row) => Some(scan_command_row(row)?),
                None => None,
            };
            drop(rows);
            drop(stmt);

            let Some(mut cmd) = maybe_cmd else {
                return Ok(Vec::new());
            };

            let lease_ms = if cmd.command_type == CommandType::SelfUpdate {
                cmd.stage = Some(CommandStage::Downloading);
                cmd.stage_message = Some(String::from("设备已接收升级指令"));
                SELF_UPDATE_LEASE_MS
            } else {
                COMMAND_LEASE_MS
            };
            let lease_until_ms = now_ms.saturating_add(lease_ms);
            let stage_str = match cmd.stage {
                Some(st) => enum_to_snake(&st)?,
                None => String::new(),
            };

            tx.execute(
                "UPDATE machine_commands
                 SET status = 'running', stage = ?1, stage_message = ?2,
                     started_at_ms = ?3, updated_at_ms = ?3, lease_until_ms = ?4
                 WHERE id = ?5 AND status = 'queued'",
                params![
                    stage_str,
                    cmd.stage_message.as_deref().unwrap_or(""),
                    now_ms,
                    lease_until_ms,
                    cmd.id,
                ],
            )?;
            cmd.status = CommandStatus::Running;
            cmd.started_at_ms = Some(now_ms);
            cmd.updated_at_ms = Some(now_ms);
            cmd.lease_until_ms = Some(lease_until_ms);
            Ok(vec![cmd])
        })
    }

    fn count_pending_commands(&self, machine_id: &str) -> Result<usize, StoreError> {
        let mid = machine_id.trim();
        if mid.is_empty() {
            return Ok(0);
        }
        let now_ms = now_timestamp_ms();
        let cut = now_ms.saturating_sub(COMMAND_QUEUED_TIMEOUT_MS);
        let conn = self.borrow_reader()?;
        let cnt: i64 = conn.query_row(
            "SELECT COUNT(1) FROM machine_commands
             WHERE machine_id = ?1 AND status = 'queued' AND created_at_ms >= ?2",
            params![mid, cut],
            |row| row.get(0),
        )?;
        Ok(cnt.max(0) as usize)
    }

    fn update_command_progress(
        &self,
        command_id: &str,
        req: &CommandProgressRequest,
    ) -> Result<MachineCommand, StoreError> {
        let id = command_id.trim();
        let mid = req.machine_id.trim();
        if id.is_empty() || mid.is_empty() {
            return Err(StoreError::InvalidInput(String::from(
                "command_id and machine_id are required",
            )));
        }
        let now_ms = now_timestamp_ms();
        self.with_immediate_tx(|tx| {
            let _ = expire_commands_tx(tx, now_ms)?;
            let mut cmd = load_command_conn(tx, id)?;
            if cmd.machine_id != mid {
                return Err(StoreError::InvalidInput(String::from(
                    "machine_id mismatch",
                )));
            }
            if cmd.status.is_terminal() {
                return Ok(cmd);
            }

            if cmd.status == CommandStatus::Queued {
                cmd.status = CommandStatus::Running;
                cmd.started_at_ms = Some(now_ms);
            }
            cmd.stage = Some(req.stage);
            if let Some(msg) = req
                .stage_message
                .as_deref()
                .map(|m| truncate_utf8_bytes(m.trim(), 300))
                .filter(|m| !m.is_empty())
            {
                cmd.stage_message = Some(msg);
            }
            cmd.progress = req.progress.min(100);
            if let Some(res) = req
                .result_json
                .as_deref()
                .map(|r| truncate_utf8_bytes(r.trim(), 262_144))
                .filter(|r| !r.is_empty())
            {
                cmd.result_json = Some(res);
            }
            let lease_until_ms = now_ms.saturating_add(clamp_extend_ms(req.stage, req.extend_sec));
            cmd.lease_until_ms = Some(lease_until_ms);
            cmd.updated_at_ms = Some(now_ms);

            let stage_str = enum_to_snake(&req.stage)?;
            let started = cmd.started_at_ms.unwrap_or(now_ms);
            tx.execute(
                "UPDATE machine_commands
                 SET status = 'running', stage = ?1, stage_message = ?2, progress = ?3,
                     result_json = ?4, started_at_ms = ?5, updated_at_ms = ?6, lease_until_ms = ?7
                 WHERE id = ?8",
                params![
                    stage_str,
                    cmd.stage_message.as_deref().unwrap_or(""),
                    i64::from(cmd.progress),
                    cmd.result_json.as_deref().unwrap_or(""),
                    started,
                    now_ms,
                    lease_until_ms,
                    id,
                ],
            )?;
            Ok(cmd)
        })
    }

    fn complete_command(
        &self,
        command_id: &str,
        req: &CommandResultRequest,
    ) -> Result<MachineCommand, StoreError> {
        let id = command_id.trim();
        let mid = req.machine_id.trim();
        if id.is_empty() || mid.is_empty() {
            return Err(StoreError::InvalidInput(String::from(
                "command_id and machine_id are required",
            )));
        }
        if !matches!(
            req.status,
            CommandStatus::Succeeded
                | CommandStatus::Failed
                | CommandStatus::RolledBack
                | CommandStatus::Cancelled
        ) {
            return Err(StoreError::InvalidInput(String::from(
                "status must be succeeded|failed|rolled_back|cancelled",
            )));
        }

        let now_ms = now_timestamp_ms();
        self.with_immediate_tx(|tx| {
            let _ = expire_commands_tx(tx, now_ms)?;
            let mut cmd = load_command_conn(tx, id)?;
            if cmd.machine_id != mid {
                return Err(StoreError::InvalidInput(String::from(
                    "machine_id mismatch",
                )));
            }
            if cmd.status.is_terminal() {
                return Ok(cmd);
            }

            let err_msg = req
                .error_message
                .as_deref()
                .map(|m| truncate_utf8_bytes(m.trim(), 500))
                .unwrap_or_default();
            let res_json = req
                .result_json
                .as_deref()
                .map(|r| truncate_utf8_bytes(r.trim(), 262_144))
                .filter(|r| !r.is_empty())
                .or_else(|| cmd.result_json.clone());

            if should_defer_self_update_to_online(&cmd, req, res_json.as_deref()) {
                let lease_until_ms = now_ms.saturating_add(SELF_UPDATE_AWAITING_ONLINE_MS);
                cmd.status = CommandStatus::Running;
                cmd.stage = Some(CommandStage::AwaitingOnline);
                cmd.stage_message = Some(String::from("文件已替换，等待新版本上线"));
                cmd.progress = 100;
                cmd.result_json = res_json;
                cmd.updated_at_ms = Some(now_ms);
                cmd.lease_until_ms = Some(lease_until_ms);

                tx.execute(
                    "UPDATE machine_commands
                     SET status = 'running', stage = 'awaiting_online', stage_message = ?1,
                         progress = 100, result_json = ?2, updated_at_ms = ?3, lease_until_ms = ?4
                     WHERE id = ?5",
                    params![
                        cmd.stage_message.as_deref().unwrap_or(""),
                        cmd.result_json.as_deref().unwrap_or(""),
                        now_ms,
                        lease_until_ms,
                        id,
                    ],
                )?;
                return Ok(cmd);
            }

            match req.status {
                CommandStatus::Succeeded => {
                    if cmd.command_type == CommandType::SelfUpdate {
                        cmd.stage = Some(CommandStage::Completed);
                        cmd.progress = 100;
                        cmd.stage_message = req
                            .stage_message
                            .as_deref()
                            .map(|m| truncate_utf8_bytes(m.trim(), 300))
                            .filter(|m| !m.is_empty())
                            .or_else(|| Some(String::from("升级完成")));
                    } else if let Some(st) = req.stage {
                        cmd.stage = Some(st);
                    }
                }
                CommandStatus::RolledBack => {
                    cmd.stage = Some(CommandStage::RolledBack);
                    cmd.stage_message = req
                        .stage_message
                        .as_deref()
                        .map(|m| truncate_utf8_bytes(m.trim(), 300))
                        .filter(|m| !m.is_empty())
                        .or_else(|| Some(String::from("新版本启动异常，已自动回滚至旧版本")));
                }
                CommandStatus::Failed => {
                    if let Some(st) = req.stage {
                        cmd.stage = Some(st);
                    } else if cmd.stage.is_none() && cmd.command_type == CommandType::SelfUpdate {
                        cmd.stage = Some(CommandStage::Failed);
                    }
                    if let Some(msg) = req
                        .stage_message
                        .as_deref()
                        .map(|m| truncate_utf8_bytes(m.trim(), 300))
                        .filter(|m| !m.is_empty())
                    {
                        cmd.stage_message = Some(msg);
                    } else if !err_msg.is_empty() && cmd.command_type == CommandType::SelfUpdate {
                        cmd.stage_message = Some(truncate_utf8_bytes(&err_msg, 300));
                    }
                }
                _ => {
                    if let Some(st) = req.stage {
                        cmd.stage = Some(st);
                    }
                }
            }

            cmd.status = req.status;
            cmd.error_message = (!err_msg.is_empty()).then_some(err_msg);
            cmd.result_json = res_json;
            cmd.finished_at_ms = Some(now_ms);
            cmd.updated_at_ms = Some(now_ms);
            cmd.lease_until_ms = None;

            let status_str = enum_to_snake(&cmd.status)?;
            let stage_str = match cmd.stage {
                Some(st) => enum_to_snake(&st)?,
                None => String::new(),
            };
            tx.execute(
                "UPDATE machine_commands
                 SET status = ?1, stage = ?2, stage_message = ?3, progress = ?4,
                     error_message = ?5, result_json = ?6, finished_at_ms = ?7,
                     updated_at_ms = ?7, lease_until_ms = 0
                 WHERE id = ?8",
                params![
                    status_str,
                    stage_str,
                    cmd.stage_message.as_deref().unwrap_or(""),
                    i64::from(cmd.progress),
                    cmd.error_message.as_deref().unwrap_or(""),
                    cmd.result_json.as_deref().unwrap_or(""),
                    now_ms,
                    id,
                ],
            )?;
            Ok(cmd)
        })
    }

    fn confirm_self_update_online(
        &self,
        machine_id: &str,
        version: Option<&str>,
        binary_sha256: Option<&str>,
        now_ms: TimestampMs,
    ) -> Result<Option<MachineCommand>, StoreError> {
        let mid = machine_id.trim();
        if mid.is_empty() {
            return Ok(None);
        }
        let now = if now_ms > 0 {
            now_ms
        } else {
            now_timestamp_ms()
        };

        // 先用只读池快速预检，绝大多数心跳无 awaiting_online 升级，避免无谓抢占写锁。
        {
            let reader = self.borrow_reader()?;
            let sql = format!(
                "SELECT {COMMAND_SELECT_COLS}
                 FROM machine_commands
                 WHERE machine_id = ?1 AND type = 'self_update'
                   AND status = 'running' AND stage = 'awaiting_online'
                 ORDER BY created_at_ms DESC
                 LIMIT 1"
            );
            let mut stmt = reader.prepare(&sql)?;
            let mut rows = stmt.query(params![mid])?;
            let Some(row) = rows.next()? else {
                return Ok(None);
            };
            let pre = scan_command_row(row)?;
            if running_timed_out(&pre, now).is_some()
                || !matches_self_update_target(&pre, version, binary_sha256)
            {
                return Ok(None);
            }
        }

        self.with_immediate_tx(|tx| {
            let sql = format!(
                "SELECT {COMMAND_SELECT_COLS}
                 FROM machine_commands
                 WHERE machine_id = ?1 AND type = 'self_update'
                   AND status = 'running' AND stage = 'awaiting_online'
                 ORDER BY created_at_ms DESC
                 LIMIT 1"
            );
            let mut stmt = tx.prepare(&sql)?;
            let mut rows = stmt.query(params![mid])?;
            let Some(row) = rows.next()? else {
                return Ok(None);
            };
            let mut cmd = scan_command_row(row)?;
            drop(rows);
            drop(stmt);

            if running_timed_out(&cmd, now).is_some()
                || !matches_self_update_target(&cmd, version, binary_sha256)
            {
                return Ok(None);
            }

            let stage_msg = match version.map(str::trim).filter(|s| !s.is_empty()) {
                Some(v) => format!("新版本 {v} 已上线"),
                None => String::from("新版本已上线"),
            };
            let n = tx.execute(
                "UPDATE machine_commands
                 SET status = 'succeeded', stage = 'completed', stage_message = ?1,
                     progress = 100, finished_at_ms = ?2, updated_at_ms = ?2, lease_until_ms = 0
                 WHERE id = ?3 AND status = 'running' AND stage = 'awaiting_online'",
                params![stage_msg, now, cmd.id],
            )?;
            if n == 0 {
                return Ok(None);
            }
            cmd.status = CommandStatus::Succeeded;
            cmd.stage = Some(CommandStage::Completed);
            cmd.stage_message = Some(stage_msg);
            cmd.progress = 100;
            cmd.finished_at_ms = Some(now);
            cmd.updated_at_ms = Some(now);
            cmd.lease_until_ms = None;
            Ok(Some(cmd))
        })
    }

    fn get_command(&self, command_id: &str) -> Result<MachineCommand, StoreError> {
        let conn = self.borrow_reader()?;
        load_command_conn(&conn, command_id.trim())
    }

    fn list_commands(&self, query: &CommandListQuery) -> Result<Vec<MachineCommand>, StoreError> {
        let now_ms = now_timestamp_ms();
        let limit = query.limit.filter(|&l| l > 0).unwrap_or(50).min(200);
        let recent_sec = query
            .recent_sec
            .unwrap_or(0)
            .min(MAX_COMMAND_RECENT_SEC);

        let mut clauses: Vec<&str> = Vec::new();
        let mut args: Vec<rusqlite::types::Value> = Vec::new();
        if let Some(mid) = query
            .machine_id
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty())
        {
            clauses.push("machine_id = ?");
            args.push(rusqlite::types::Value::Text(mid.to_owned()));
        }
        if let Some(ct) = query.command_type {
            clauses.push("type = ?");
            args.push(rusqlite::types::Value::Text(enum_to_snake(&ct)?));
        }
        if query.active_only {
            clauses.push("status IN ('queued', 'running')");
        } else if recent_sec > 0 {
            let cut_ms = now_ms.saturating_sub(i64::from(recent_sec) * 1_000);
            clauses.push(
                "(status IN ('queued', 'running') OR MAX(finished_at_ms, updated_at_ms, created_at_ms) >= ?)",
            );
            args.push(rusqlite::types::Value::Integer(cut_ms));
        }

        let where_clause = if clauses.is_empty() {
            String::new()
        } else {
            format!(" WHERE {}", clauses.join(" AND "))
        };
        let mut sql = format!(
            "SELECT {COMMAND_SELECT_COLS} FROM machine_commands{where_clause} ORDER BY created_at_ms DESC"
        );
        if !query.active_only {
            sql.push_str(" LIMIT ?");
            args.push(rusqlite::types::Value::Integer(limit as i64));
        }

        let conn = self.borrow_reader()?;
        let mut stmt = conn.prepare(&sql)?;
        let mut rows = stmt.query(rusqlite::params_from_iter(args.iter()))?;
        let mut out = Vec::new();
        while let Some(row) = rows.next()? {
            let cmd = scan_command_row(row)?;
            if query.active_only && command_timed_out(&cmd, now_ms).is_some() {
                continue;
            }
            out.push(cmd);
            if out.len() >= limit {
                break;
            }
        }
        Ok(out)
    }

    fn expire_commands(&self, now_ms: TimestampMs) -> Result<Vec<MachineCommand>, StoreError> {
        let now = if now_ms > 0 {
            now_ms
        } else {
            now_timestamp_ms()
        };
        self.with_immediate_tx(|tx| expire_commands_tx(tx, now))
    }
}
