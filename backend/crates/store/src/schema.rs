//! 轻芽 v2 `SQLite` 表结构定义与初始化辅助。

use rusqlite::Connection;

use crate::StoreError;

/// 全量 v2 DDL（所有时间列均采用 `INTEGER` UTC 毫秒时间戳）。
pub const SCHEMA_DDL: &str = r#"
CREATE TABLE IF NOT EXISTS schema_meta (
  key   TEXT PRIMARY KEY,
  value TEXT NOT NULL
);

-- 1. 设备与活跃会话
CREATE TABLE IF NOT EXISTS machines (
  machine_id      TEXT PRIMARY KEY,
  machine_name    TEXT NOT NULL,
  name_locked     INTEGER NOT NULL DEFAULT 0,
  platform        TEXT NOT NULL DEFAULT '',
  arch            TEXT NOT NULL DEFAULT '',
  version         TEXT NOT NULL DEFAULT '',
  binary_sha256   TEXT NOT NULL DEFAULT '',
  online          INTEGER NOT NULL DEFAULT 0,
  last_seen_at_ms INTEGER NOT NULL DEFAULT 0
);

CREATE TABLE IF NOT EXISTS monitor_stream_state (
  machine_id           TEXT PRIMARY KEY,
  generation           TEXT NOT NULL,
  last_sequence        INTEGER NOT NULL DEFAULT 0,
  protocol_version     INTEGER NOT NULL DEFAULT 1,
  last_seen_at_ms      INTEGER NOT NULL DEFAULT 0,
  last_request_digest  TEXT NOT NULL DEFAULT ''
);

CREATE TABLE IF NOT EXISTS monitor_request_digests (
  machine_id    TEXT NOT NULL,
  generation    TEXT NOT NULL,
  sequence      INTEGER NOT NULL,
  request_digest TEXT NOT NULL,
  accepted_at_ms INTEGER NOT NULL,
  PRIMARY KEY (machine_id, generation, sequence)
);
CREATE INDEX IF NOT EXISTS idx_monitor_request_digests_machine
  ON monitor_request_digests(machine_id, accepted_at_ms DESC);

CREATE TABLE IF NOT EXISTS sessions (
  machine_id             TEXT NOT NULL,
  agent                  TEXT NOT NULL,
  session_id             TEXT NOT NULL,
  display_name           TEXT NOT NULL DEFAULT '',
  state                  TEXT NOT NULL DEFAULT 'idle',
  confidence             TEXT NOT NULL DEFAULT 'exact',
  attention_reason       TEXT NOT NULL DEFAULT '',
  message                TEXT NOT NULL DEFAULT '',
  cwd                    TEXT NOT NULL DEFAULT '',
  last_assistant_message TEXT NOT NULL DEFAULT '',
  parent_session_id      TEXT NOT NULL DEFAULT '',
  source                 TEXT NOT NULL DEFAULT '',
  updated_at_ms          INTEGER NOT NULL,
  started_at_ms          INTEGER NOT NULL DEFAULT 0,
  PRIMARY KEY (machine_id, agent, session_id)
);
CREATE INDEX IF NOT EXISTS idx_sessions_machine_updated ON sessions(machine_id, updated_at_ms DESC);

CREATE TABLE IF NOT EXISTS history (
  id              INTEGER PRIMARY KEY AUTOINCREMENT,
  machine_id      TEXT NOT NULL,
  machine_name    TEXT NOT NULL DEFAULT '',
  agent           TEXT NOT NULL,
  session_id      TEXT NOT NULL,
  display_name    TEXT NOT NULL DEFAULT '',
  prev_state      TEXT NOT NULL DEFAULT '',
  state           TEXT NOT NULL,
  message         TEXT NOT NULL DEFAULT '',
  detail          TEXT NOT NULL DEFAULT '',
  duration_sec    INTEGER NOT NULL DEFAULT 0,
  at_ms           INTEGER NOT NULL
);
CREATE INDEX IF NOT EXISTS idx_history_at ON history(at_ms DESC);
CREATE INDEX IF NOT EXISTS idx_history_machine_at ON history(machine_id, at_ms DESC);
CREATE INDEX IF NOT EXISTS idx_history_session ON history(machine_id, agent, session_id, at_ms DESC);

-- 2. 原子用量事件、按小时预聚合、会话元信息、会话物化汇总与上下文快照
CREATE TABLE IF NOT EXISTS usage_events (
  dedupe_key            TEXT PRIMARY KEY,
  machine_id            TEXT NOT NULL,
  agent                 TEXT NOT NULL,
  account_key           TEXT NOT NULL DEFAULT '',
  model                 TEXT NOT NULL DEFAULT 'unknown',
  response_model        TEXT NOT NULL DEFAULT '',
  thinking_level        TEXT NOT NULL DEFAULT '',
  session_id            TEXT NOT NULL DEFAULT '',
  parent_session_id     TEXT NOT NULL DEFAULT '',
  cwd                   TEXT NOT NULL DEFAULT '',
  occurred_at_ms        INTEGER NOT NULL,
  input_tokens          INTEGER NOT NULL DEFAULT 0,
  output_tokens         INTEGER NOT NULL DEFAULT 0,
  reasoning_tokens      INTEGER NOT NULL DEFAULT 0,
  cache_write_tokens    INTEGER NOT NULL DEFAULT 0,
  cache_write_1h_tokens INTEGER NOT NULL DEFAULT 0,
  cache_read_tokens     INTEGER NOT NULL DEFAULT 0,
  reported_cost_usd     REAL,
  prompt_tier           INTEGER NOT NULL DEFAULT 0,
  duration_ms           INTEGER NOT NULL DEFAULT 0,
  ttft_ms               INTEGER NOT NULL DEFAULT 0,
  streaming_ms          INTEGER NOT NULL DEFAULT 0,
  is_turn_start         INTEGER NOT NULL DEFAULT 0
);
CREATE INDEX IF NOT EXISTS idx_usage_occurred ON usage_events(occurred_at_ms DESC, dedupe_key DESC);
CREATE INDEX IF NOT EXISTS idx_usage_machine_occurred ON usage_events(machine_id, occurred_at_ms DESC);
CREATE INDEX IF NOT EXISTS idx_usage_agent_occurred ON usage_events(agent, occurred_at_ms DESC);
CREATE INDEX IF NOT EXISTS idx_usage_model_occurred ON usage_events(model, occurred_at_ms DESC);
CREATE INDEX IF NOT EXISTS idx_usage_session ON usage_events(machine_id, session_id, occurred_at_ms ASC);
CREATE INDEX IF NOT EXISTS idx_usage_parent_session ON usage_events(machine_id, parent_session_id, occurred_at_ms ASC)
  WHERE parent_session_id != '';
CREATE INDEX IF NOT EXISTS idx_usage_account_window ON usage_events(agent, account_key, occurred_at_ms DESC);
CREATE INDEX IF NOT EXISTS idx_usage_timed_occurred ON usage_events(occurred_at_ms DESC)
  WHERE ttft_ms > 0 OR duration_ms > 0 OR streaming_ms > 0;

CREATE TABLE IF NOT EXISTS usage_hourly_rollups (
  hour_utc_ms            INTEGER NOT NULL,
  machine_id             TEXT NOT NULL,
  agent                  TEXT NOT NULL,
  model                  TEXT NOT NULL,
  prompt_tier            INTEGER NOT NULL,
  has_rep                INTEGER NOT NULL,
  input_tokens           INTEGER NOT NULL DEFAULT 0,
  output_tokens          INTEGER NOT NULL DEFAULT 0,
  reasoning_tokens       INTEGER NOT NULL DEFAULT 0,
  cache_write_tokens     INTEGER NOT NULL DEFAULT 0,
  cache_write_1h_tokens  INTEGER NOT NULL DEFAULT 0,
  cache_read_tokens      INTEGER NOT NULL DEFAULT 0,
  reported_cost_usd      REAL NOT NULL DEFAULT 0,
  event_count            INTEGER NOT NULL DEFAULT 0,
  genuine_ttft_sum_ms    INTEGER NOT NULL DEFAULT 0,
  genuine_ttft_count     INTEGER NOT NULL DEFAULT 0,
  buffered_ttft_sum_ms   INTEGER NOT NULL DEFAULT 0,
  buffered_ttft_count    INTEGER NOT NULL DEFAULT 0,
  stream_out_tokens      INTEGER NOT NULL DEFAULT 0,
  stream_ms_sum          INTEGER NOT NULL DEFAULT 0,
  stream_count           INTEGER NOT NULL DEFAULT 0,
  whole_out_tokens       INTEGER NOT NULL DEFAULT 0,
  whole_ms_sum           INTEGER NOT NULL DEFAULT 0,
  whole_count            INTEGER NOT NULL DEFAULT 0,
  total_duration_ms      INTEGER NOT NULL DEFAULT 0,
  PRIMARY KEY (hour_utc_ms, machine_id, agent, model, prompt_tier, has_rep)
);
CREATE INDEX IF NOT EXISTS idx_hourly_machine ON usage_hourly_rollups(machine_id, hour_utc_ms);
CREATE INDEX IF NOT EXISTS idx_hourly_agent ON usage_hourly_rollups(agent, hour_utc_ms);
CREATE INDEX IF NOT EXISTS idx_hourly_model ON usage_hourly_rollups(model, hour_utc_ms);

CREATE TABLE IF NOT EXISTS session_projects (
  machine_id        TEXT NOT NULL,
  agent             TEXT NOT NULL,
  session_id        TEXT NOT NULL,
  machine_name      TEXT NOT NULL DEFAULT '',
  cwd               TEXT NOT NULL DEFAULT '',
  title             TEXT NOT NULL DEFAULT '',
  parent_session_id TEXT NOT NULL DEFAULT '',
  updated_at_ms     INTEGER NOT NULL DEFAULT 0,
  PRIMARY KEY (machine_id, agent, session_id)
);
CREATE INDEX IF NOT EXISTS idx_session_projects_parent
  ON session_projects(machine_id, parent_session_id) WHERE parent_session_id != '';

CREATE TABLE IF NOT EXISTS session_rollups (
  rollup_kind           INTEGER NOT NULL,
  machine_id            TEXT NOT NULL,
  machine_name          TEXT NOT NULL DEFAULT '',
  agent                 TEXT NOT NULL,
  session_id            TEXT NOT NULL,
  parent_session_id     TEXT NOT NULL DEFAULT '',
  display_name          TEXT NOT NULL DEFAULT '',
  cwd                   TEXT NOT NULL DEFAULT '',
  primary_model         TEXT NOT NULL DEFAULT '',
  models_csv            TEXT NOT NULL DEFAULT '',
  models_json           TEXT NOT NULL DEFAULT '[]',
  subagent_count        INTEGER NOT NULL DEFAULT 0,
  first_at_ms           INTEGER NOT NULL DEFAULT 0,
  last_at_ms            INTEGER NOT NULL DEFAULT 0,
  span_ms               INTEGER NOT NULL DEFAULT 0,
  duration_sec          INTEGER NOT NULL DEFAULT 0,
  turn_count            INTEGER NOT NULL DEFAULT 0,
  input_tokens          INTEGER NOT NULL DEFAULT 0,
  output_tokens         INTEGER NOT NULL DEFAULT 0,
  reasoning_tokens      INTEGER NOT NULL DEFAULT 0,
  cache_write_tokens    INTEGER NOT NULL DEFAULT 0,
  cache_write_1h_tokens INTEGER NOT NULL DEFAULT 0,
  cache_read_tokens     INTEGER NOT NULL DEFAULT 0,
  real_usage            INTEGER NOT NULL DEFAULT 0,
  cache_hit_rate        REAL,
  estimated_cost_usd    REAL,
  cache_saved_usd       REAL,
  priced                INTEGER NOT NULL DEFAULT 0,
  event_count           INTEGER NOT NULL DEFAULT 0,
  avg_ttft_ms           INTEGER,
  p50_ttft_ms           INTEGER,
  p90_ttft_ms           INTEGER,
  ttft_count            INTEGER NOT NULL DEFAULT 0,
  avg_tps               REAL,
  peak_tps              REAL,
  tps_mode              TEXT,
  tps_count             INTEGER NOT NULL DEFAULT 0,
  total_duration_ms     INTEGER NOT NULL DEFAULT 0,
  search_text           TEXT NOT NULL DEFAULT '',
  PRIMARY KEY (rollup_kind, machine_id, agent, session_id)
);
CREATE INDEX IF NOT EXISTS idx_session_rollups_last_at ON session_rollups(rollup_kind, last_at_ms DESC);
CREATE INDEX IF NOT EXISTS idx_session_rollups_usage ON session_rollups(rollup_kind, real_usage DESC, last_at_ms DESC);
CREATE INDEX IF NOT EXISTS idx_session_rollups_cost ON session_rollups(rollup_kind, estimated_cost_usd DESC, last_at_ms DESC);
CREATE INDEX IF NOT EXISTS idx_session_rollups_duration ON session_rollups(rollup_kind, duration_sec DESC, last_at_ms DESC);
CREATE INDEX IF NOT EXISTS idx_session_rollups_tps ON session_rollups(rollup_kind, avg_tps DESC, last_at_ms DESC);
CREATE INDEX IF NOT EXISTS idx_session_rollups_machine_last ON session_rollups(rollup_kind, machine_id, last_at_ms DESC);
CREATE INDEX IF NOT EXISTS idx_session_rollups_agent_last ON session_rollups(rollup_kind, agent, last_at_ms DESC);

CREATE TABLE IF NOT EXISTS session_context_snapshots (
  machine_id      TEXT NOT NULL,
  agent           TEXT NOT NULL,
  session_id      TEXT NOT NULL,
  source          TEXT NOT NULL DEFAULT 'estimated',
  model           TEXT NOT NULL DEFAULT '',
  context_used    INTEGER NOT NULL DEFAULT 0,
  context_limit   INTEGER NOT NULL DEFAULT 0,
  request_budget  INTEGER NOT NULL DEFAULT 0,
  payload_json    TEXT NOT NULL,
  updated_at_ms   INTEGER NOT NULL,
  PRIMARY KEY (machine_id, agent, session_id)
);

-- 3. 模型公开价表
CREATE TABLE IF NOT EXISTS model_prices (
  model_id                TEXT PRIMARY KEY,
  display_name            TEXT NOT NULL DEFAULT '',
  vendor                  TEXT NOT NULL DEFAULT '',
  input_per_m             REAL NOT NULL DEFAULT 0,
  output_per_m            REAL NOT NULL DEFAULT 0,
  cache_read_per_m        REAL NOT NULL DEFAULT 0,
  cache_write_per_m       REAL NOT NULL DEFAULT 0,
  cache_write_1h_per_m    REAL NOT NULL DEFAULT 0,
  above_threshold_tokens  INTEGER NOT NULL DEFAULT 0,
  input_above_per_m       REAL NOT NULL DEFAULT 0,
  output_above_per_m      REAL NOT NULL DEFAULT 0,
  cache_read_above_per_m  REAL NOT NULL DEFAULT 0,
  cache_write_above_per_m REAL NOT NULL DEFAULT 0,
  context_window          INTEGER NOT NULL DEFAULT 0,
  max_output_tokens       INTEGER NOT NULL DEFAULT 0,
  modalities_json         TEXT NOT NULL DEFAULT '[]',
  capabilities_json       TEXT NOT NULL DEFAULT '[]',
  supports_tools          INTEGER NOT NULL DEFAULT 0,
  supports_reasoning      INTEGER NOT NULL DEFAULT 0,
  supports_vision         INTEGER NOT NULL DEFAULT 0,
  supports_prompt_cache   INTEGER NOT NULL DEFAULT 0,
  released_at             TEXT NOT NULL DEFAULT '',
  released_at_ms          INTEGER NOT NULL DEFAULT 0,
  deprecation_date        TEXT NOT NULL DEFAULT '',
  source                  TEXT NOT NULL DEFAULT 'bundled',
  updated_at_ms           INTEGER NOT NULL DEFAULT 0
);

-- 4. 一次性配对令牌、订阅额度快照与远程命令队列
CREATE TABLE IF NOT EXISTS pairing_tokens (
  token_hash     TEXT PRIMARY KEY,
  label          TEXT NOT NULL DEFAULT '',
  expires_at_ms  INTEGER NOT NULL,
  used_at_ms     INTEGER NOT NULL DEFAULT 0,
  used_by        TEXT NOT NULL DEFAULT '',
  created_at_ms  INTEGER NOT NULL
);

CREATE TABLE IF NOT EXISTS quota_snapshots (
  machine_id     TEXT NOT NULL,
  agent          TEXT NOT NULL,
  account_key    TEXT NOT NULL DEFAULT 'default',
  machine_name   TEXT NOT NULL DEFAULT '',
  account_label  TEXT NOT NULL DEFAULT '',
  plan_tier      TEXT NOT NULL DEFAULT '',
  status         TEXT NOT NULL DEFAULT 'ok',
  source         TEXT NOT NULL DEFAULT '',
  error_message  TEXT NOT NULL DEFAULT '',
  buckets_json   TEXT NOT NULL DEFAULT '[]',
  captured_at_ms INTEGER NOT NULL DEFAULT 0,
  updated_at_ms  INTEGER NOT NULL DEFAULT 0,
  PRIMARY KEY (machine_id, agent, account_key)
);
CREATE INDEX IF NOT EXISTS idx_quota_snapshots_agent ON quota_snapshots(agent);

CREATE TABLE IF NOT EXISTS quota_diagnostics (
  machine_id    TEXT NOT NULL,
  agent         TEXT NOT NULL,
  status        TEXT NOT NULL,
  source        TEXT NOT NULL DEFAULT '',
  detail        TEXT NOT NULL DEFAULT '',
  diag_json     TEXT NOT NULL DEFAULT '{}',
  updated_at_ms INTEGER NOT NULL,
  PRIMARY KEY (machine_id, agent)
);

CREATE TABLE IF NOT EXISTS machine_commands (
  id                TEXT PRIMARY KEY,
  machine_id        TEXT NOT NULL,
  app               TEXT NOT NULL DEFAULT 'monitor',
  type              TEXT NOT NULL,
  payload_json      TEXT NOT NULL DEFAULT '{}',
  status            TEXT NOT NULL DEFAULT 'queued',
  stage             TEXT NOT NULL DEFAULT '',
  progress          INTEGER NOT NULL DEFAULT 0,
  stage_message     TEXT NOT NULL DEFAULT '',
  target_version    TEXT NOT NULL DEFAULT '',
  result_json       TEXT NOT NULL DEFAULT '',
  error_message     TEXT NOT NULL DEFAULT '',
  lease_until_ms    INTEGER NOT NULL DEFAULT 0,
  created_at_ms     INTEGER NOT NULL,
  updated_at_ms     INTEGER NOT NULL,
  started_at_ms     INTEGER NOT NULL DEFAULT 0,
  finished_at_ms    INTEGER NOT NULL DEFAULT 0
);
CREATE INDEX IF NOT EXISTS idx_commands_machine_status ON machine_commands(machine_id, status, created_at_ms ASC);
CREATE UNIQUE INDEX IF NOT EXISTS idx_commands_unique_active_self_update
  ON machine_commands(machine_id, type)
  WHERE type = 'self_update' AND status IN ('queued', 'running');

-- 5. MCP 网关 10 张域表
CREATE TABLE IF NOT EXISTS mcp_settings (
  id             INTEGER PRIMARY KEY CHECK (id = 1),
  config_version INTEGER NOT NULL DEFAULT 1,
  settings_json  TEXT NOT NULL,
  updated_at_ms  INTEGER NOT NULL
);

CREATE TABLE IF NOT EXISTS mcp_upstreams (
  scope         TEXT NOT NULL,
  upstream_id   TEXT NOT NULL,
  def_json      TEXT NOT NULL,
  updated_at_ms INTEGER NOT NULL,
  PRIMARY KEY (scope, upstream_id)
);

CREATE TABLE IF NOT EXISTS mcp_projects (
  project_id    TEXT PRIMARY KEY,
  project_json  TEXT NOT NULL,
  updated_at_ms INTEGER NOT NULL
);

CREATE TABLE IF NOT EXISTS mcp_device_overrides (
  machine_id    TEXT PRIMARY KEY,
  override_json TEXT NOT NULL,
  updated_at_ms INTEGER NOT NULL
);

CREATE TABLE IF NOT EXISTS mcp_secrets (
  scope         TEXT NOT NULL,
  name          TEXT NOT NULL,
  description   TEXT NOT NULL DEFAULT '',
  masked_hint   TEXT NOT NULL,
  enc_version   INTEGER NOT NULL DEFAULT 1,
  nonce         TEXT NOT NULL,
  ciphertext    TEXT NOT NULL,
  updated_at_ms INTEGER NOT NULL,
  PRIMARY KEY (scope, name)
);

CREATE TABLE IF NOT EXISTS mcp_entry_tokens (
  id               TEXT PRIMARY KEY,
  name             TEXT NOT NULL,
  token_hash       TEXT NOT NULL UNIQUE,
  token_suffix     TEXT NOT NULL,
  enc_version      INTEGER NOT NULL DEFAULT 1,
  token_nonce      TEXT NOT NULL,
  token_ciphertext TEXT NOT NULL,
  agent            TEXT NOT NULL DEFAULT '',
  client_kind      TEXT NOT NULL DEFAULT '',
  color            TEXT NOT NULL DEFAULT '',
  machine_id       TEXT NOT NULL DEFAULT '',
  is_default       INTEGER NOT NULL DEFAULT 0,
  created_at_ms    INTEGER NOT NULL,
  updated_at_ms    INTEGER NOT NULL
);
CREATE INDEX IF NOT EXISTS idx_mcp_entry_tokens_machine ON mcp_entry_tokens(machine_id);

CREATE TABLE IF NOT EXISTS mcp_tool_overrides (
  service_id         TEXT NOT NULL,
  original_tool_name TEXT NOT NULL,
  scope_type         TEXT NOT NULL,
  scope_id           TEXT NOT NULL DEFAULT '',
  alias_suffix       TEXT NOT NULL DEFAULT '',
  description        TEXT NOT NULL DEFAULT '',
  updated_at_ms      INTEGER NOT NULL,
  PRIMARY KEY (service_id, original_tool_name, scope_type, scope_id)
);

CREATE TABLE IF NOT EXISTS mcp_machine_summaries (
  machine_id    TEXT PRIMARY KEY,
  summary_json  TEXT NOT NULL,
  updated_at_ms INTEGER NOT NULL
);

CREATE TABLE IF NOT EXISTS mcp_machine_details (
  machine_id     TEXT PRIMARY KEY,
  upstreams_json TEXT NOT NULL DEFAULT '[]',
  sessions_json  TEXT NOT NULL DEFAULT '[]',
  clients_json   TEXT NOT NULL DEFAULT '[]',
  updated_at_ms  INTEGER NOT NULL
);

CREATE TABLE IF NOT EXISTS mcp_call_summaries (
  call_id            TEXT PRIMARY KEY,
  machine_id         TEXT NOT NULL,
  machine_name       TEXT NOT NULL DEFAULT '',
  session_id         TEXT NOT NULL DEFAULT '',
  agent_session_id   TEXT NOT NULL DEFAULT '',
  client_name        TEXT NOT NULL DEFAULT '',
  client_kind        TEXT NOT NULL DEFAULT '',
  token_name         TEXT NOT NULL DEFAULT '',
  project_id         TEXT NOT NULL DEFAULT '',
  upstream_id        TEXT NOT NULL,
  service_id         TEXT NOT NULL,
  tool_name          TEXT NOT NULL,
  original_tool_name TEXT NOT NULL DEFAULT '',
  status             TEXT NOT NULL,
  duration_ms        INTEGER NOT NULL DEFAULT 0,
  error_summary      TEXT NOT NULL DEFAULT '',
  has_detail         INTEGER NOT NULL DEFAULT 0,
  request_bytes      INTEGER NOT NULL DEFAULT 0,
  response_bytes     INTEGER NOT NULL DEFAULT 0,
  occurred_at_ms     INTEGER NOT NULL
);
CREATE INDEX IF NOT EXISTS idx_mcp_calls_occurred ON mcp_call_summaries(occurred_at_ms DESC, call_id DESC);
CREATE INDEX IF NOT EXISTS idx_mcp_calls_machine_at ON mcp_call_summaries(machine_id, occurred_at_ms DESC);
CREATE INDEX IF NOT EXISTS idx_mcp_calls_agent_sess ON mcp_call_summaries(agent_session_id, occurred_at_ms DESC);
CREATE INDEX IF NOT EXISTS idx_mcp_calls_session ON mcp_call_summaries(session_id, occurred_at_ms DESC);
CREATE INDEX IF NOT EXISTS idx_mcp_calls_upstream_at ON mcp_call_summaries(upstream_id, occurred_at_ms DESC);
CREATE INDEX IF NOT EXISTS idx_mcp_calls_project_at ON mcp_call_summaries(project_id, occurred_at_ms DESC);

-- 6. 技能管理 5 张域表
CREATE TABLE IF NOT EXISTS skill_settings (
  id                       INTEGER PRIMARY KEY CHECK (id = 1),
  config_version           INTEGER NOT NULL DEFAULT 1,
  online_discovery_enabled INTEGER NOT NULL DEFAULT 1,
  auto_check_updates       INTEGER NOT NULL DEFAULT 0,
  default_deploy_mode      TEXT NOT NULL DEFAULT 'auto',
  custom_clients_json      TEXT NOT NULL DEFAULT '[]',
  settings_json            TEXT NOT NULL,
  updated_at_ms            INTEGER NOT NULL
);

CREATE TABLE IF NOT EXISTS skill_records (
  id               TEXT PRIMARY KEY,
  slug             TEXT NOT NULL,
  name             TEXT NOT NULL,
  description      TEXT NOT NULL DEFAULT '',
  scope            TEXT NOT NULL DEFAULT 'global',
  machine_id       TEXT NOT NULL DEFAULT '',
  project_id       TEXT NOT NULL DEFAULT '',
  source_kind      TEXT NOT NULL DEFAULT '',
  bundle_sha256    TEXT NOT NULL DEFAULT '',
  tree_sha256      TEXT NOT NULL DEFAULT '',
  bundle_size      INTEGER NOT NULL DEFAULT 0,
  file_count       INTEGER NOT NULL DEFAULT 0,
  tags_json        TEXT NOT NULL DEFAULT '[]',
  audit_risk_level TEXT NOT NULL DEFAULT 'none',
  enabled          INTEGER NOT NULL DEFAULT 1,
  record_json      TEXT NOT NULL,
  created_at_ms    INTEGER NOT NULL,
  updated_at_ms    INTEGER NOT NULL
);
CREATE UNIQUE INDEX IF NOT EXISTS idx_skill_records_scope_slug
  ON skill_records(scope, machine_id, project_id, slug);
CREATE INDEX IF NOT EXISTS idx_skill_records_bundle_sha
  ON skill_records(bundle_sha256);

CREATE TABLE IF NOT EXISTS skill_assignments (
  id            TEXT PRIMARY KEY,
  skill_id      TEXT NOT NULL,
  machine_id    TEXT NOT NULL DEFAULT '',
  client_id     TEXT NOT NULL,
  target_key    TEXT NOT NULL DEFAULT '',
  scope         TEXT NOT NULL DEFAULT 'global',
  project_id    TEXT NOT NULL DEFAULT '',
  enabled       INTEGER NOT NULL DEFAULT 1,
  deploy_mode   TEXT NOT NULL DEFAULT '',
  updated_at_ms INTEGER NOT NULL
);
CREATE UNIQUE INDEX IF NOT EXISTS idx_skill_assignments_key
  ON skill_assignments(skill_id, machine_id, client_id, target_key, scope, project_id);
CREATE INDEX IF NOT EXISTS idx_skill_assignments_skill ON skill_assignments(skill_id);
CREATE INDEX IF NOT EXISTS idx_skill_assignments_machine ON skill_assignments(machine_id);

CREATE TABLE IF NOT EXISTS skill_sources (
  id               TEXT PRIMARY KEY,
  name             TEXT NOT NULL,
  kind             TEXT NOT NULL DEFAULT 'private_git',
  repo_url         TEXT NOT NULL,
  auth_type        TEXT NOT NULL DEFAULT 'none',
  secret_name      TEXT NOT NULL DEFAULT '',
  enc_version      INTEGER NOT NULL DEFAULT 0,
  token_nonce      TEXT NOT NULL DEFAULT '',
  token_ciphertext TEXT NOT NULL DEFAULT '',
  enabled          INTEGER NOT NULL DEFAULT 1,
  source_json      TEXT NOT NULL,
  created_at_ms    INTEGER NOT NULL,
  updated_at_ms    INTEGER NOT NULL
);

CREATE TABLE IF NOT EXISTS skill_machine_status (
  machine_id     TEXT PRIMARY KEY,
  sync_state     TEXT NOT NULL DEFAULT 'pending',
  config_version INTEGER NOT NULL DEFAULT 0,
  status_json    TEXT NOT NULL,
  updated_at_ms  INTEGER NOT NULL
);
"#;

const FTS5_DDL: &str = r#"
CREATE VIRTUAL TABLE IF NOT EXISTS session_rollups_fts USING fts5(
  search_text,
  content='session_rollups',
  content_rowid='rowid',
  tokenize='trigram'
);
"#;

/// 兼容旧库升级：若 `usage_events` 缺少 `thinking_level` 列则幂等补齐。
fn ensure_usage_events_thinking_level(conn: &Connection) -> Result<(), StoreError> {
    let mut stmt = conn.prepare("PRAGMA table_info('usage_events')")?;
    let cols = stmt.query_map([], |row| row.get::<_, String>(1))?;
    let mut has_col = false;
    for col in cols {
        if col?.eq_ignore_ascii_case("thinking_level") {
            has_col = true;
            break;
        }
    }
    if !has_col {
        conn.execute(
            "ALTER TABLE usage_events ADD COLUMN thinking_level TEXT NOT NULL DEFAULT ''",
            [],
        )?;
    }
    Ok(())
}

/// 初始化全部 v2 表结构、默认配置行与可选的 `FTS5 trigram` 虚拟表。
pub fn init_schema(conn: &Connection) -> Result<bool, StoreError> {
    conn.execute_batch(SCHEMA_DDL)?;
    ensure_usage_events_thinking_level(conn)?;

    // FTS5 trigram 在极少数裁剪版 SQLite 中可能缺失，仅在模块/分词器不存在时降级为 LIKE。
    let fts_enabled = match conn.execute_batch(FTS5_DDL) {
        Ok(()) => true,
        Err(err) => {
            let low = err.to_string().to_ascii_lowercase();
            if low.contains("no such module") || low.contains("no such tokenizer") {
                false
            } else {
                return Err(StoreError::Database(err));
            }
        }
    };

    let now_ms = core_types::common::now_timestamp_ms();
    conn.execute(
        "INSERT OR REPLACE INTO schema_meta(key, value) VALUES('schema_version', ?1)",
        rusqlite::params![crate::SCHEMA_VERSION.to_string()],
    )?;

    let mcp_def = core_types::mcp::McpGatewaySettings {
        updated_at_ms: Some(now_ms),
        ..Default::default()
    };
    let mcp_json = serde_json::to_string(&mcp_def)?;
    conn.execute(
        "INSERT OR IGNORE INTO mcp_settings(id, config_version, settings_json, updated_at_ms)
         VALUES(1, 1, ?1, ?2)",
        rusqlite::params![mcp_json, now_ms],
    )?;

    let skill_def = core_types::skill::SkillSettings {
        config_version: 1,
        updated_at_ms: Some(now_ms),
        ..Default::default()
    };
    let skill_json = serde_json::to_string(&skill_def)?;
    conn.execute(
        "INSERT OR IGNORE INTO skill_settings(
           id, config_version, online_discovery_enabled, auto_check_updates,
           default_deploy_mode, custom_clients_json, settings_json, updated_at_ms
         ) VALUES(1, 1, ?1, ?2, 'auto', '[]', ?3, ?4)",
        rusqlite::params![
            i64::from(skill_def.enable_public_markets),
            i64::from(skill_def.auto_check_updates),
            skill_json,
            now_ms
        ],
    )?;

    Ok(fts_enabled)
}
