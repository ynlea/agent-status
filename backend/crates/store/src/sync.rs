//! 监测端基线、增量同步与轻量心跳的流状态校验。

use core_types::common::{now_timestamp_ms, TimestampMs};
use core_types::session::{
    MonitorHeartbeatRequest, MonitorHeartbeatResponse, SessionKey, SessionSyncMode,
    SessionSyncRequest, SessionSyncResponse,
};
use rusqlite::{params, OptionalExtension};

use crate::crypto::sha256_hex;
use crate::devices::parse_session_state;
use crate::sqlite::SqliteStore;
use crate::{ApplySessionSyncOutcome, DeviceStore, StoreError};

pub const SYNC_PROTOCOL_VERSION: u32 = 1;
const MAX_SESSIONS_PER_SYNC: usize = 128;
const MAX_BASELINE_SESSIONS: usize = 1024;
const MAX_SYNC_REQUEST_BYTES: usize = 256 * 1024;
const MAX_REQUEST_DIGESTS: usize = 32;

fn validate_common(machine_id: &str, generation: &str, sequence: u64) -> Result<(), StoreError> {
    if machine_id.trim().is_empty() {
        return Err(StoreError::InvalidInput(String::from(
            "machine_id is required",
        )));
    }
    if generation.trim().is_empty() {
        return Err(StoreError::InvalidInput(String::from(
            "generation is required",
        )));
    }
    if sequence == 0 {
        return Err(StoreError::InvalidInput(String::from(
            "sequence must start at 1",
        )));
    }
    Ok(())
}

fn request_digest(req: &SessionSyncRequest) -> Result<String, StoreError> {
    let raw = serde_json::to_vec(req)?;
    Ok(sha256_hex(&raw))
}

fn response(
    generation: String,
    sequence: u64,
    resync_required: bool,
    now_ms: TimestampMs,
) -> SessionSyncResponse {
    SessionSyncResponse {
        ok: !resync_required,
        accepted_sequence: sequence,
        server_generation: generation,
        resync_required,
        server_time_ms: now_ms,
        pending_commands: 0,
        mcp_config_version: 0,
        skill_config_version: 0,
    }
}

fn remove_sessions_tx(
    tx: &rusqlite::Transaction<'_>,
    machine_id: &str,
    removed: &[SessionKey],
    now_ms: TimestampMs,
) -> Result<Vec<(String, String)>, StoreError> {
    if removed.is_empty() {
        return Ok(Vec::new());
    }
    let mut removed_sessions = Vec::new();
    for key in removed {
        let agent = key.agent.trim().to_ascii_lowercase();
        let session_id = key.session_id.trim();
        if agent.is_empty() || session_id.is_empty() {
            continue;
        }
        let old: Option<(String, String, String)> = tx
            .query_row(
                "SELECT state, display_name, message FROM sessions
                 WHERE machine_id = ?1 AND agent = ?2 AND session_id = ?3",
                params![machine_id, agent, session_id],
                |row| Ok((row.get(0)?, row.get(1)?, row.get(2)?)),
            )
            .optional()?;
        if let Some((state, display_name, message)) = old {
            tx.execute(
                "DELETE FROM sessions WHERE machine_id = ?1 AND agent = ?2 AND session_id = ?3",
                params![machine_id, agent, session_id],
            )?;
            let prev = parse_session_state(&state);
            if prev != core_types::session::SessionState::Idle {
                tx.execute(
                    "INSERT INTO history(
                       machine_id, machine_name, agent, session_id, display_name,
                       prev_state, state, message, detail, duration_sec, at_ms
                     ) VALUES(?1, '', ?2, ?3, ?4, ?5, 'idle', ?6, '', 0, ?7)",
                    params![
                        machine_id,
                        agent,
                        session_id,
                        display_name,
                        prev.as_str(),
                        message,
                        now_ms
                    ],
                )?;
            }
            removed_sessions.push((agent, session_id.to_owned()));
        }
    }
    Ok(removed_sessions)
}

fn fill_sync_versions(
    tx: &rusqlite::Transaction<'_>,
    response: &mut SessionSyncResponse,
    machine_id: &str,
) -> Result<(), StoreError> {
    response.pending_commands = usize::try_from(tx.query_row(
            "SELECT COUNT(*) FROM machine_commands WHERE machine_id = ?1 AND status IN ('queued', 'running')",
            params![machine_id],
            |row| row.get::<_, i64>(0),
        )?)
        .map_err(|_| StoreError::InvalidInput(String::from("pending command count overflow")))?;
    response.mcp_config_version = tx.query_row(
        "SELECT config_version FROM mcp_settings WHERE id = 1",
        [],
        |row| row.get(0),
    )?;
    response.skill_config_version = tx.query_row(
        "SELECT config_version FROM skill_settings WHERE id = 1",
        [],
        |row| row.get(0),
    )?;
    Ok(())
}

pub fn apply_session_sync(
    store: &SqliteStore,
    req: &SessionSyncRequest,
) -> Result<ApplySessionSyncOutcome, StoreError> {
    if req.sync_protocol_version != SYNC_PROTOCOL_VERSION {
        return Err(StoreError::InvalidInput(format!(
            "unsupported sync_protocol_version: {}",
            req.sync_protocol_version
        )));
    }
    validate_common(&req.machine_id, &req.generation, req.sequence)?;
    let session_limit = if req.mode == SessionSyncMode::Baseline {
        MAX_BASELINE_SESSIONS
    } else {
        MAX_SESSIONS_PER_SYNC
    };
    if req.sessions.len() > session_limit || req.removed.len() > MAX_SESSIONS_PER_SYNC {
        return Err(StoreError::InvalidInput(format!(
            "sync change count exceeds {session_limit}"
        )));
    }
    if req.mode == SessionSyncMode::Baseline && !req.removed.is_empty() {
        return Err(StoreError::InvalidInput(String::from(
            "baseline cannot include removed keys",
        )));
    }
    let now_ms = if req.reported_at_ms > 0 {
        req.reported_at_ms
    } else {
        now_timestamp_ms()
    };
    let digest = request_digest(req)?;
    if serde_json::to_vec(req)?.len() > MAX_SYNC_REQUEST_BYTES {
        return Err(StoreError::InvalidInput(format!(
            "sync request exceeds {MAX_SYNC_REQUEST_BYTES} bytes"
        )));
    }
    let report = core_types::session::ReportRequest {
        machine_id: req.machine_id.trim().to_owned(),
        machine_name: req.machine_name.trim().to_owned(),
        platform: req.platform.trim().to_owned(),
        arch: req.arch.clone(),
        version: req.version.clone(),
        binary_sha256: req.binary_sha256.clone(),
        sessions: req.sessions.clone(),
        reported_at_ms: now_ms,
        full_snapshot: req.mode == SessionSyncMode::Baseline,
        mcp_gateway: req.mcp_gateway.clone(),
    };

    store.with_immediate_tx(|tx| {
        let current: Option<(String, i64)> = tx
            .query_row(
                "SELECT generation, last_sequence FROM monitor_stream_state WHERE machine_id = ?1",
                params![req.machine_id.trim()],
                |row| Ok((row.get(0)?, row.get(1)?)),
            )
            .optional()?;
        if let Some((generation, last_sequence)) = current {
            let last = u64::try_from(last_sequence).unwrap_or(0);
            let same_digest: Option<String> = tx
                .query_row(
                    "SELECT request_digest FROM monitor_request_digests
                     WHERE machine_id = ?1 AND generation = ?2 AND sequence = ?3",
                    params![req.machine_id.trim(), req.generation.trim(), req.sequence],
                    |row| row.get(0),
                )
                .optional()?;
            if same_digest.as_deref() == Some(digest.as_str()) {
                let mut res = response(generation, last, false, now_ms);
                fill_sync_versions(tx, &mut res, req.machine_id.trim())?;
                return Ok(ApplySessionSyncOutcome {
                    response: Some(res),
                    was_online: tx
                        .query_row(
                            "SELECT online FROM machines WHERE machine_id = ?1",
                            params![req.machine_id.trim()],
                            |row| row.get::<_, i64>(0),
                        )
                        .unwrap_or(0)
                        != 0,
                    ..ApplySessionSyncOutcome::default()
                });
            }
            let valid_next = match req.mode {
                SessionSyncMode::Baseline => req.sequence == 1 && req.generation != generation,
                SessionSyncMode::Delta => {
                    req.generation == generation && req.sequence == last.saturating_add(1)
                }
            };
            if !valid_next {
                let mut res = response(generation, last, true, now_ms);
                fill_sync_versions(tx, &mut res, req.machine_id.trim())?;
                return Ok(ApplySessionSyncOutcome {
                    response: Some(res),
                    was_online: true,
                    ..ApplySessionSyncOutcome::default()
                });
            }
        } else if req.mode != SessionSyncMode::Baseline || req.sequence != 1 {
            let mut res = response(req.generation.clone(), 0, true, now_ms);
            fill_sync_versions(tx, &mut res, req.machine_id.trim())?;
            return Ok(ApplySessionSyncOutcome {
                response: Some(res),
                ..ApplySessionSyncOutcome::default()
            });
        }

        let outcome = store.apply_report_tx(tx, &report)?;
        let explicit_removed = if req.mode == SessionSyncMode::Delta {
            remove_sessions_tx(tx, &req.machine_id, &req.removed, now_ms)?
        } else {
            Vec::new()
        };
        let mut removed_sessions = explicit_removed;
        removed_sessions.extend(outcome.removed_sessions.clone());

        tx.execute(
            "INSERT INTO monitor_stream_state(
               machine_id, generation, last_sequence, protocol_version, last_seen_at_ms, last_request_digest
             ) VALUES(?1, ?2, ?3, ?4, ?5, ?6)
             ON CONFLICT(machine_id) DO UPDATE SET
               generation = excluded.generation,
               last_sequence = excluded.last_sequence,
               protocol_version = excluded.protocol_version,
               last_seen_at_ms = excluded.last_seen_at_ms,
               last_request_digest = excluded.last_request_digest",
            params![
                req.machine_id.trim(),
                req.generation.trim(),
                i64::try_from(req.sequence)
                    .map_err(|_| StoreError::InvalidInput(String::from("sequence is too large")))?,
                i64::from(req.sync_protocol_version),
                now_ms,
                digest,
            ],
        )?;
        tx.execute(
            "INSERT OR REPLACE INTO monitor_request_digests(
               machine_id, generation, sequence, request_digest, accepted_at_ms
             ) VALUES(?1, ?2, ?3, ?4, ?5)",
            params![req.machine_id.trim(), req.generation.trim(), req.sequence, digest, now_ms],
        )?;
        tx.execute(
            "DELETE FROM monitor_request_digests
             WHERE machine_id = ?1 AND rowid NOT IN (
               SELECT rowid FROM monitor_request_digests
               WHERE machine_id = ?1 ORDER BY accepted_at_ms DESC LIMIT ?2
             )",
            params![req.machine_id.trim(), i64::try_from(MAX_REQUEST_DIGESTS).unwrap_or(32)],
        )?;
        let mut res = response(req.generation.clone(), req.sequence, false, now_ms);
        fill_sync_versions(tx, &mut res, req.machine_id.trim())?;
        Ok(ApplySessionSyncOutcome {
            response: Some(res),
            changed: outcome.changed,
            removed_sessions,
            was_online: outcome.was_online,
        })
    })
}

pub fn apply_monitor_heartbeat(
    store: &SqliteStore,
    req: &MonitorHeartbeatRequest,
) -> Result<MonitorHeartbeatResponse, StoreError> {
    if req.sync_protocol_version != SYNC_PROTOCOL_VERSION {
        return Err(StoreError::InvalidInput(format!(
            "unsupported sync_protocol_version: {}",
            req.sync_protocol_version
        )));
    }
    validate_common(&req.machine_id, &req.generation, req.last_sequence.max(1))?;
    let now_ms = if req.reported_at_ms > 0 {
        req.reported_at_ms
    } else {
        now_timestamp_ms()
    };
    let report = core_types::session::ReportRequest {
        machine_id: req.machine_id.trim().to_owned(),
        machine_name: req.machine_name.trim().to_owned(),
        platform: req.platform.trim().to_owned(),
        arch: req.arch.clone(),
        version: req.version.clone(),
        binary_sha256: req.binary_sha256.clone(),
        sessions: Vec::new(),
        reported_at_ms: now_ms,
        full_snapshot: false,
        mcp_gateway: None,
    };
    store.with_immediate_tx(|tx| {
        store.apply_report_tx(tx, &report)?;
        let state: Option<(String, i64)> = tx
            .query_row(
                "SELECT generation, last_sequence FROM monitor_stream_state WHERE machine_id = ?1",
                params![req.machine_id.trim()],
                |row| Ok((row.get(0)?, row.get(1)?)),
            )
            .optional()?;
        let (generation, sequence, resync_required) = match state {
            Some((generation, sequence)) => {
                let accepted = u64::try_from(sequence).unwrap_or(0);
                (
                    generation.clone(),
                    accepted,
                    generation != req.generation || accepted != req.last_sequence,
                )
            }
            None => (req.generation.clone(), 0, true),
        };
        if !resync_required {
            tx.execute(
                "UPDATE monitor_stream_state SET last_seen_at_ms = ?2 WHERE machine_id = ?1",
                params![req.machine_id.trim(), now_ms],
            )?;
        }
        let mut versions = response(generation.clone(), sequence, resync_required, now_ms);
        fill_sync_versions(tx, &mut versions, req.machine_id.trim())?;
        Ok(MonitorHeartbeatResponse {
            ok: !resync_required,
            server_generation: generation,
            accepted_sequence: sequence,
            resync_required,
            server_time_ms: now_ms,
            pending_commands: versions.pending_commands,
            mcp_config_version: versions.mcp_config_version,
            skill_config_version: versions.skill_config_version,
        })
    })
}
