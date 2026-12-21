//! 监测端基线、增量和心跳同步状态。

use std::path::{Path, PathBuf};

use core_types::session::{
    MonitorHeartbeatRequest, MonitorHeartbeatResponse, Session, SessionSyncMode,
    SessionSyncRequest, SessionSyncResponse,
};
use rand::rngs::OsRng;
use rand::RngCore;
use serde::{Deserialize, Serialize};
use sys::fs_atomic::write_atomic_mode;

use crate::config::SharedMonitorConfig;
use crate::runner::HttpMonitorClient;
use crate::session_store::{SessionDiff, SessionStore};
use crate::ProviderError;

const CHECKPOINT_FILE: &str = "monitor-baseline.json";
const MAX_CHECKPOINT_BYTES: usize = 256 * 1024;

#[derive(Debug, Clone, Serialize, Deserialize)]
struct Checkpoint {
    version: u8,
    sessions: Vec<Session>,
    generation: String,
    sequence: u64,
}

pub struct SessionSyncer {
    cfg: SharedMonitorConfig,
    checkpoint_path: PathBuf,
    generation: String,
    sequence: u64,
    needs_baseline: bool,
    store: SessionStore,
}

impl SessionSyncer {
    pub fn new(cfg: SharedMonitorConfig) -> Self {
        let checkpoint_path = checkpoint_path(&cfg);
        let previous = load_checkpoint(&checkpoint_path);
        let mut store = SessionStore::new();
        if let Some(checkpoint) = previous {
            let _ = store.replace(checkpoint.sessions);
        }
        Self {
            cfg,
            checkpoint_path,
            generation: random_generation(),
            sequence: 0,
            needs_baseline: true,
            store,
        }
    }

    pub fn session_count(&self) -> usize {
        self.store.len()
    }

    pub fn replace_sessions(
        &mut self,
        sessions: Vec<Session>,
        force_baseline: bool,
    ) -> SessionSyncWork {
        let diff = self.store.replace(sessions);
        SessionSyncWork {
            diff,
            force_baseline: force_baseline || self.needs_baseline,
        }
    }

    pub async fn send(
        &mut self,
        client: &HttpMonitorClient,
        work: SessionSyncWork,
    ) -> Result<SessionSyncResponse, ProviderError> {
        let next_sequence = self.sequence.saturating_add(1);
        let mode = if work.force_baseline || work.diff.baseline_required {
            SessionSyncMode::Baseline
        } else {
            SessionSyncMode::Delta
        };
        let (sessions, removed) = if mode == SessionSyncMode::Baseline {
            (self.store.snapshot(), Vec::new())
        } else {
            (work.diff.upserts, work.diff.removed)
        };
        let response = match client
            .sync_sessions(SessionSyncRequest {
                sync_protocol_version: 1,
                mode,
                machine_id: self.machine_id(),
                machine_name: self.machine_name(),
                platform: self.platform(),
                arch: Some(String::from(std::env::consts::ARCH)),
                version: Some(client.build_version().to_owned()),
                binary_sha256: client.binary_sha256().map(str::to_owned),
                generation: self.generation.clone(),
                sequence: next_sequence,
                reported_at_ms: core_types::common::now_timestamp_ms(),
                sessions,
                removed,
                mcp_gateway: client.mcp_summary(),
            })
            .await
        {
            Ok(response) => response,
            Err(err) => {
                self.needs_baseline = true;
                return Err(err);
            }
        };
        if response.resync_required {
            self.needs_baseline = true;
        } else {
            self.sequence = response.accepted_sequence;
            self.needs_baseline = false;
            self.save_checkpoint()?;
        }
        Ok(response)
    }

    pub async fn heartbeat(
        &mut self,
        client: &HttpMonitorClient,
    ) -> Result<MonitorHeartbeatResponse, ProviderError> {
        let response = client
            .monitor_heartbeat(MonitorHeartbeatRequest {
                sync_protocol_version: 1,
                machine_id: self.machine_id(),
                machine_name: self.machine_name(),
                platform: self.platform(),
                arch: Some(String::from(std::env::consts::ARCH)),
                version: Some(client.build_version().to_owned()),
                binary_sha256: client.binary_sha256().map(str::to_owned),
                generation: self.generation.clone(),
                last_sequence: self.sequence,
                session_count: self.session_count(),
                reported_at_ms: core_types::common::now_timestamp_ms(),
            })
            .await?;
        if response.resync_required {
            self.needs_baseline = true;
        }
        Ok(response)
    }

    fn machine_id(&self) -> String {
        self.cfg
            .read()
            .map(|g| g.machine_id.clone())
            .unwrap_or_default()
    }

    fn machine_name(&self) -> String {
        self.cfg
            .read()
            .map(|g| g.machine_name.clone())
            .unwrap_or_default()
    }

    fn platform(&self) -> String {
        self.cfg
            .read()
            .map(|g| g.platform.clone())
            .unwrap_or_default()
    }

    fn save_checkpoint(&self) -> Result<(), ProviderError> {
        let checkpoint = Checkpoint {
            version: 1,
            sessions: self.store.snapshot(),
            generation: self.generation.clone(),
            sequence: self.sequence,
        };
        let encoded = serde_json::to_vec(&checkpoint)?;
        if encoded.len() > MAX_CHECKPOINT_BYTES {
            tracing::warn!(bytes = encoded.len(), "监测基线超过大小上限，跳过写入");
            return Ok(());
        }
        write_atomic_mode(&self.checkpoint_path, &encoded, 0o600)
            .map_err(|err| ProviderError::Config(format!("写入监测基线失败: {err}")))
    }

    pub fn persist_checkpoint(&self) -> Result<(), ProviderError> {
        self.save_checkpoint()
    }
}

pub struct SessionSyncWork {
    pub diff: SessionDiff,
    pub force_baseline: bool,
}

fn checkpoint_path(cfg: &SharedMonitorConfig) -> PathBuf {
    let config_path = cfg.read().ok().and_then(|guard| guard.config_path.clone());
    config_path
        .and_then(|path| path.parent().map(Path::to_path_buf))
        .unwrap_or_else(|| PathBuf::from("."))
        .join(CHECKPOINT_FILE)
}

fn load_checkpoint(path: &Path) -> Option<Checkpoint> {
    let raw = std::fs::read(path).ok()?;
    if raw.len() > MAX_CHECKPOINT_BYTES {
        return None;
    }
    serde_json::from_slice(&raw).ok()
}

fn random_generation() -> String {
    let mut bytes = [0_u8; 16];
    OsRng.fill_bytes(&mut bytes);
    hex::encode(bytes)
}
