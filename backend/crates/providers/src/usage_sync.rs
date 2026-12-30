//! 双频增量用量同步器（5s 轻量 Stat / 60s 定期对账 / 600s 目录发现）、事务性 `pendingAdvance` 游标提交与全部 26 代理 `UsageScanner` 调度。

use std::collections::BTreeMap;
use std::fs;
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex};
use std::time::Duration;

use core_types::common::{now_timestamp_ms, TimestampMs};
use core_types::usage::{
    SessionContextBreakdown, UsageEvent, UsageReportRequest, UsageReportResponse, UsageTimingPatch,
};
use foldhash::{HashMap, HashMapExt};
use sys::fs_atomic::write_atomic_mode;

use crate::agents::{
    antigravity::{
        antigravity_context_signature, antigravity_conv_and_app_dir,
        collect_antigravity_usage_files, load_antigravity_meta_across_roots,
        parse_antigravity_context_breakdown, parse_antigravity_usage_file_with_meta,
        AntigravityConvMeta,
    },
    claude_family::{
        collect_claude_usage_files, parse_claude_family_context_breakdown,
        parse_claude_family_usage_file,
    },
    cline_family::{
        collect_cline_family_files, parse_cline_cli_context_breakdown, parse_cline_cli_messages,
        parse_cline_ui_context_breakdown, parse_cline_vscode_ui_messages,
    },
    codex::{
        build_codex_root_index, codex_session_id_from_path, collect_codex_usage_files,
        compute_codex_replay_skip, parse_codex_context_breakdown,
        parse_codex_usage_file_with_state,
    },
    copilot::{
        collect_copilot_usage_files, parse_copilot_context_breakdown, parse_copilot_otel_file,
        parse_copilot_session_state_file, parse_copilot_session_store_db, CopilotTurnIndex,
    },
    dsh_kimi::{
        collect_dsh_usage_files, collect_kimi_usage_files, parse_dsh_context_breakdown,
        parse_dsh_usage_file, parse_kimi_context_breakdown, parse_kimi_usage_file,
    },
    gemini_qwen::{
        collect_gemini_usage_files, collect_qwen_usage_files,
        parse_gemini_or_qwen_jsonl_context_breakdown, parse_gemini_session_json,
        parse_gemini_session_json_context_breakdown, parse_gemini_usage_jsonl,
        parse_qwen_usage_file,
    },
    openclaw_hermes::{
        collect_hermes_usage_dbs, collect_openclaw_usage_files, parse_hermes_context_breakdowns,
        parse_hermes_sqlite, parse_openclaw_context_breakdowns, parse_openclaw_sqlite,
    },
    opencode_family::{
        collect_opencode_usage_files, parse_opencode_legacy_json_file,
        parse_opencode_schema_context_breakdowns, parse_opencode_schema_sqlite,
    },
    pi_family::{
        collect_pi_family_usage_files, parse_pi_family_context_breakdown,
        parse_pi_family_usage_file,
    },
    tier2::{
        collect_amp_usage_files, collect_droid_usage_files, collect_goose_usage_dbs,
        collect_grok_usage_files, collect_kiro_usage_files, collect_zcode_usage_files,
        collect_zed_usage_dbs, parse_amp_thread_file, parse_droid_settings_file,
        parse_goose_context_breakdowns, parse_goose_sqlite, parse_grok_unified_log_file,
        parse_grok_updates_file, parse_kiro_cli_session_json, parse_kiro_sqlite, parse_zed_sqlite,
    },
};
use crate::config::{MonitorConfig, SharedMonitorConfig};
use crate::context_estimate::CONTEXT_SNAPSHOT_ACTIVE_WINDOW_MS;
use crate::otel::{
    bind_timing_patches_to_events, discover_local_otel_files, parse_otel_timing_file,
};
use crate::quota_common::QuotaFetchEnv;
use crate::quotas::{resolve_isolated_account_key_from_path, resolve_local_agent_account_key};
use crate::usage_common::{
    file_mtime_ms, file_mtime_ns, infer_usage_kind, is_full_rescan_usage_kind,
    is_sqlite_usage_kind, stat_with_wal, supports_context_breakdown_kind, usage_kind_agent,
    usage_kind_priority, CumulativeBaseline, FileCursor, SqliteFingerprint, UsageCursorState,
};
use crate::{BoxFuture, ProviderError, UsageScanBatch, UsageScanCursor, UsageScanner};

const FLUSH_EVENT_THRESHOLD: usize = 400;
const FLUSH_PATCH_THRESHOLD: usize = 400;
const FLUSH_CTX_THRESHOLD: usize = 200;
const MAX_UPLOAD_CHUNK: usize = 500;
const HISTORICAL_ACCOUNT_GUARD_MS: i64 = 30 * 60 * 1_000;
const LIVE_DISCOVER_COOLDOWN_MS: i64 = 15 * 1_000;
const MAX_RETAINED_LINE_BUF_BYTES: usize = 64 * 1024;
const MID_LOOP_LINE_BUF_SHRINK_BYTES: usize = 1024 * 1024;
const CTX_REPARSE_SMALL_MS: i64 = 5_000;
const CTX_REPARSE_MEDIUM_MS: i64 = 30_000;
const CTX_REPARSE_LARGE_MS: i64 = 120_000;

fn context_reparse_cooldown_ms(file_size: u64) -> i64 {
    if file_size >= 8 * 1024 * 1024 {
        CTX_REPARSE_LARGE_MS
    } else if file_size >= 1024 * 1024 {
        CTX_REPARSE_MEDIUM_MS
    } else {
        CTX_REPARSE_SMALL_MS
    }
}

fn shrink_line_buf(buf: &mut String, limit: usize) {
    if buf.capacity() > limit {
        *buf = String::with_capacity(8192);
    } else {
        buf.clear();
    }
}

fn encode_cursor_state(state: &UsageCursorState) -> Result<Vec<u8>, ProviderError> {
    // 使用紧凑 JSON 减少大游标表落盘时的临时分配与磁盘体积。
    let mut encoded = serde_json::to_vec(state)?;
    encoded.push(b'\n');
    Ok(encoded)
}

struct FileProbe {
    path_str: String,
    kind: String,
    offset: u64,
    size: u64,
    mod_unix_ns: i64,
    wal_size: u64,
    wal_mod_ns: i64,
    context_mod_ns: i64,
    context_size: u64,
    last_ctx_parse_ms: i64,
}

/// 抽象用量上报通道（生产端走 `/api/v2/usage/report` 60s 超时 HTTP 客户端，测试端可注入桩）。
pub trait UsageReporter: Send + Sync {
    fn report_usage<'a>(
        &'a self,
        req: UsageReportRequest,
    ) -> BoxFuture<'a, Result<UsageReportResponse, ProviderError>>;
}

/// 抽象活跃订阅账号查询接口（默认接入 `QuotaSyncer::current_account_key`）。
pub trait AccountKeyResolver: Send + Sync {
    fn current_account_key(&self, agent: &str) -> Option<String>;
}

/// 面向全部 26 个代理渠道的统一 `UsageScanner` 实现（供独立扫描器与集成测试直接调用）。
pub struct CatalogUsageScanner {
    pub slug: &'static str,
    pub cfg: SharedMonitorConfig,
}

impl CatalogUsageScanner {
    pub fn new(slug: &'static str, cfg: SharedMonitorConfig) -> Self {
        Self { slug, cfg }
    }
}

impl UsageScanner for CatalogUsageScanner {
    fn agent_slug(&self) -> &'static str {
        self.slug
    }

    fn discover_sources(&self) -> Result<Vec<PathBuf>, ProviderError> {
        let cfg = self
            .cfg
            .read()
            .map(|g| g.clone())
            .unwrap_or_default();
        let pairs = discover_files_for_agent(&cfg, self.slug);
        Ok(pairs.into_iter().map(|(p, _)| p).collect())
    }

    fn scan_source(
        &self,
        source_path: &Path,
        cursor: &mut UsageScanCursor,
        line_buf: &mut String,
    ) -> Result<UsageScanBatch, ProviderError> {
        let kind = cursor
            .kind
            .clone()
            .unwrap_or_else(|| default_kind_for_agent_path(self.slug, source_path));
        let mut fc = FileCursor {
            offset: cursor.byte_offset,
            size: cursor.file_size,
            mod_unix_ns: cursor.mtime_ms.saturating_mul(1_000_000),
            wal_size: cursor.wal_size,
            wal_mod_ns: cursor.wal_mod_ns,
            watermark: cursor
                .watermark
                .as_deref()
                .and_then(|s| s.parse::<i64>().ok())
                .unwrap_or(cursor.last_row_id),
            kind: kind.clone(),
            last_model: cursor.last_model.clone().unwrap_or_default(),
            last_thinking_level: String::new(),
            last_cwd: cursor.last_cwd.clone().unwrap_or_default(),
            last_parent: cursor.last_parent.clone().unwrap_or_default(),
            last_total: None,
            codex_turn: None,
            context_mod_ns: cursor.context_mod_ns,
            context_size: cursor.context_size,
        };

        let mut hermes_totals = BTreeMap::new();
        let mut cumulative_totals = BTreeMap::new();
        let mut turn_index = CopilotTurnIndex::new();
        let mut batch = UsageScanBatch::default();

        let now_ms = now_timestamp_ms();
        let ag_meta_empty = HashMap::new();
        let mut ctx_parsed = false;
        scan_single_file_kind(
            source_path,
            &kind,
            &mut fc,
            &mut hermes_totals,
            &mut cumulative_totals,
            &mut turn_index,
            &HashMap::new(),
            &ag_meta_empty,
            line_buf,
            now_ms,
            true,
            &mut ctx_parsed,
            &mut batch,
        )?;

        cursor.kind = Some(kind);
        cursor.byte_offset = fc.offset;
        cursor.file_size = fc.size;
        cursor.mtime_ms = fc.mod_unix_ns / 1_000_000;
        cursor.wal_size = fc.wal_size;
        cursor.wal_mod_ns = fc.wal_mod_ns;
        cursor.last_row_id = fc.watermark;
        cursor.watermark = Some(fc.watermark.to_string());
        cursor.last_model = (!fc.last_model.is_empty()).then_some(fc.last_model);
        cursor.last_cwd = (!fc.last_cwd.is_empty()).then_some(fc.last_cwd);
        cursor.last_parent = (!fc.last_parent.is_empty()).then_some(fc.last_parent);
        cursor.context_mod_ns = fc.context_mod_ns;
        cursor.context_size = fc.context_size;
        Ok(batch)
    }
}

/// 挂起待提交的游标与累计基线变更，仅在 HTTP 批量上报成功后原子提交。
#[derive(Default)]
struct PendingAdvance {
    files: Vec<(String, FileCursor)>,
    hermes_totals: BTreeMap<String, CumulativeBaseline>,
    cumulative_totals: BTreeMap<String, CumulativeBaseline>,
    ctx_parsed: Vec<(String, i64)>,
}

struct SyncStateInner {
    state: UsageCursorState,
    last_live_discover_ms: TimestampMs,
    ag_meta_cache: HashMap<PathBuf, (SqliteFingerprint, HashMap<String, AntigravityConvMeta>)>,
    last_ctx_parse_ms: HashMap<String, TimestampMs>,
    line_buf: String,
    rescan_range: Option<(TimestampMs, TimestampMs)>,
}

/// 双频事务性增量用量同步器（保证 HTTP 失败零丢数、空闲零写盘与服务端切换自动全量回填）。
pub struct UsageSyncer {
    cfg: SharedMonitorConfig,
    reporter: Arc<dyn UsageReporter>,
    account_resolver: Option<Arc<dyn AccountKeyResolver>>,
    fast_check_interval: Duration,
    live_debounce: Duration,
    inner: Mutex<SyncStateInner>,
}

impl UsageSyncer {
    pub fn new(
        cfg: SharedMonitorConfig,
        reporter: Arc<dyn UsageReporter>,
        account_resolver: Option<Arc<dyn AccountKeyResolver>>,
    ) -> Self {
        let snap = cfg.read().map(|g| g.clone()).unwrap_or_default();
        let state_path = snap.effective_usage_state_file();
        let mut state = load_cursor_state(&state_path);
        rebind_server_if_needed(&mut state, &snap.server_url);
        // 启动时强制触发首次目录发现，即使上次发现距今不足 600 秒也能立刻纳入新增代理目录。
        state.last_discover_unix = 0;

        let sync_sec = u64::from(snap.effective_usage_interval_sec());
        let fast_check = Duration::from_secs(sync_sec.max(30));

        Self {
            cfg,
            reporter,
            account_resolver,
            fast_check_interval: fast_check,
            live_debounce: Duration::from_millis(1_200),
            inner: Mutex::new(SyncStateInner {
                state,
                last_live_discover_ms: 0,
                ag_meta_cache: HashMap::with_capacity(8),
                last_ctx_parse_ms: HashMap::with_capacity(64),
                line_buf: String::with_capacity(8192),
                rescan_range: None,
            }),
        }
    }

    pub fn fast_check_interval(&self) -> Duration {
        self.fast_check_interval
    }

    pub fn live_debounce(&self) -> Duration {
        self.live_debounce
    }

    /// 当收到实时活动信号且距上次实时发现已满 15 秒时，触发下一次 `sync_once` 轻量发现新会话文件。
    pub fn mark_live_discover_if_due(&self, now_ms: TimestampMs) {
        if let Ok(mut inner) = self.inner.lock() {
            if now_ms.saturating_sub(inner.last_live_discover_ms) >= LIVE_DISCOVER_COOLDOWN_MS {
                inner.last_live_discover_ms = now_ms;
                inner.state.last_discover_unix = 0;
            }
        }
    }

    /// 强制下一次扫描重新执行全目录树发现。
    pub fn force_discover(&self) {
        if let Ok(mut inner) = self.inner.lock() {
            inner.state.last_discover_unix = 0;
        }
    }

    /// 请求一次临时日期范围重扫。该扫描从临时空游标开始，成功后不会推进正常增量游标。
    pub fn request_rescan_range(&self, from_ms: TimestampMs, to_ms: TimestampMs) -> Result<(), ProviderError> {
        if from_ms <= 0 || to_ms <= from_ms {
            return Err(ProviderError::Config(String::from("重扫时间范围无效")));
        }
        if let Ok(mut inner) = self.inner.lock() {
            inner.rescan_range = Some((from_ms, to_ms));
            inner.state.last_discover_unix = 0;
        }
        Ok(())
    }

    /// 重置全部游标与累计基线并立即持久化（用于远程 `rescan_usage` 的 `reset_cursors` 指令）。
    pub fn reset_cursors(&self) -> Result<(), ProviderError> {
        let cfg = self.cfg.read().map(|g| g.clone()).unwrap_or_default();
        let state_path = cfg.effective_usage_state_file();
        if let Ok(mut inner) = self.inner.lock() {
            inner.rescan_range = None;
            inner.state = UsageCursorState {
                server_url: normalize_server_url(&cfg.server_url),
                backfill_done: false,
                last_discover_unix: 0,
                codex_model_heal_done: true,
                timing_backfill_version: 1,
                context_backfill_version: 1,
                response_model_backfill_version: 1,
                thinking_level_backfill_version: 1,
                dsh_multiframe_backfill_done: true,
                files: BTreeMap::new(),
                hermes_totals: BTreeMap::new(),
                cumulative_totals: BTreeMap::new(),
            };
            inner.last_ctx_parse_ms.clear();
            save_cursor_state_atomic(&state_path, &inner.state)?;
        }
        Ok(())
    }

    /// 返回当前内存中的游标快照拷贝（供诊断与单元测试断言）。
    pub fn state_snapshot(&self) -> UsageCursorState {
        self.inner
            .lock()
            .map(|g| g.state.clone())
            .unwrap_or_default()
    }

    /// 执行一次完整事务性增量扫描与批量上报（空闲无变更时保证零写盘、零网络请求）。
    pub async fn sync_once(&self) -> Result<usize, ProviderError> {
        let cfg = self.cfg.read().map(|g| g.clone()).unwrap_or_default();
        if !cfg.usage_scan_enabled() {
            return Ok(0);
        }

        let now_ms = now_timestamp_ms();
        let now_sec = now_ms / 1_000;
        let state_path = cfg.effective_usage_state_file();

        // 第一阶段：加锁执行目录发现并导出轻量 stat 探测清单，避免整表克隆 1700+ FileCursor。
        let (probes, mut dirty, backfill_done, range_scan, mut line_buf) = {
            let Ok(mut inner) = self.inner.lock() else {
                return Ok(0);
            };
            let mut local_dirty = false;
            if rebind_server_if_needed(&mut inner.state, &cfg.server_url) {
                local_dirty = true;
            }
            if apply_upgrade_backfill_healers(&mut inner.state) {
                local_dirty = true;
            }

            let discover_sec = i64::from(cfg.effective_usage_discover_sec());
            let should_discover = !inner.state.backfill_done
                || inner.state.last_discover_unix <= 0
                || now_sec.saturating_sub(inner.state.last_discover_unix) >= discover_sec;

            if should_discover {
                let discovered = discover_all_files(&cfg);
                for (path, kind) in discovered {
                    let key = path.display().to_string();
                    inner.state.files.entry(key).or_insert_with(|| FileCursor {
                        kind,
                        ..FileCursor::default()
                    });
                }
                inner.state.last_discover_unix = now_sec;
                local_dirty = true;
            }

            // 清理已被禁用或从磁盘消失的文件条目。
            let before_len = inner.state.files.len();
            inner.state.files.retain(|path_str, cur| {
                let agent = usage_kind_agent(&cur.kind);
                if cfg.usage_agent_disabled(&agent) {
                    return false;
                }
                let p = Path::new(path_str);
                if is_sqlite_usage_kind(&cur.kind) {
                    stat_with_wal(p).is_some()
                } else {
                    p.is_file()
                }
            });
            if inner.state.files.len() != before_len {
                let SyncStateInner {
                    ref state,
                    ref mut last_ctx_parse_ms,
                    ..
                } = *inner;
                last_ctx_parse_ms.retain(|k, _| state.files.contains_key(k));
                local_dirty = true;
            }

            let mut list: Vec<FileProbe> = Vec::with_capacity(inner.state.files.len());
            for (p, c) in &inner.state.files {
                let last_ctx = inner.last_ctx_parse_ms.get(p).copied().unwrap_or(0);
                list.push(FileProbe {
                    path_str: p.clone(),
                    kind: c.kind.clone(),
                    offset: c.offset,
                    size: c.size,
                    mod_unix_ns: c.mod_unix_ns,
                    wal_size: c.wal_size,
                    wal_mod_ns: c.wal_mod_ns,
                    context_mod_ns: c.context_mod_ns,
                    context_size: c.context_size,
                    last_ctx_parse_ms: last_ctx,
                });
            }

            let mut buf = std::mem::take(&mut inner.line_buf);
            if buf.capacity() == 0 {
                buf.reserve(8192);
            } else {
                buf.clear();
            }
            (
                list,
                local_dirty,
                inner.state.backfill_done,
                inner.rescan_range.take(),
                buf,
            )
        };

        // 第二阶段：无锁轻量 stat 预过滤，仅保留真正发生变更或上下文冷却已到期的文件。
        let mut candidates: Vec<(String, String, bool)> = Vec::new();
        for probe in probes {
            let path = Path::new(&probe.path_str);
            let supports_ctx = supports_context_breakdown_kind(&probe.kind);
            if range_scan.is_some() {
                candidates.push((probe.path_str, probe.kind, false));
                continue;
            }
            if is_sqlite_usage_kind(&probe.kind) {
                let Some(st) = stat_with_wal(path) else {
                    continue;
                };
                let usage_unchanged = probe.size == st.size
                    && probe.mod_unix_ns == st.mod_ns
                    && probe.wal_size == st.wal_size
                    && probe.wal_mod_ns == st.wal_mod_ns
                    && probe.mod_unix_ns != 0;
                let allow_ctx = probe.last_ctx_parse_ms <= 0
                    || now_ms.saturating_sub(probe.last_ctx_parse_ms)
                        >= context_reparse_cooldown_ms(st.combined_size());
                let need_ctx = supports_ctx
                    && allow_ctx
                    && (probe.context_mod_ns != st.max_mod_ns()
                        || probe.context_size != st.combined_size());
                if !usage_unchanged || need_ctx {
                    candidates.push((probe.path_str, probe.kind, allow_ctx));
                }
                continue;
            }

            let Ok(meta) = fs::metadata(path) else {
                continue;
            };
            let file_size = meta.len();
            let mod_ns = file_mtime_ns(&meta);
            let mod_ms = file_mtime_ms(&meta);
            let is_recent = now_ms.saturating_sub(mod_ms) <= CONTEXT_SNAPSHOT_ACTIVE_WINDOW_MS;
            let allow_ctx = probe.last_ctx_parse_ms <= 0
                || now_ms.saturating_sub(probe.last_ctx_parse_ms)
                    >= context_reparse_cooldown_ms(file_size);

            if is_full_rescan_usage_kind(&probe.kind) {
                let usage_unchanged = probe.size == file_size
                    && probe.mod_unix_ns == mod_ns
                    && probe.mod_unix_ns != 0;
                let need_ctx = supports_ctx
                    && is_recent
                    && allow_ctx
                    && (probe.context_mod_ns != mod_ns || probe.context_size != file_size);
                if !usage_unchanged || need_ctx {
                    candidates.push((probe.path_str, probe.kind, allow_ctx));
                }
            } else {
                let truncated = probe.size > file_size || probe.offset > file_size;
                let usage_unchanged =
                    !truncated && file_size == probe.offset && probe.mod_unix_ns != 0;
                let need_ctx = if supports_ctx && is_recent && allow_ctx {
                    let (ctx_sig_mod, ctx_sig_size) = if probe.kind == "antigravity" {
                        antigravity_context_signature(path).unwrap_or((mod_ns, file_size))
                    } else {
                        (mod_ns, file_size)
                    };
                    probe.context_mod_ns != ctx_sig_mod || probe.context_size != ctx_sig_size
                } else {
                    false
                };
                if truncated || !usage_unchanged || need_ctx {
                    candidates.push((probe.path_str, probe.kind, allow_ctx));
                }
            }
        }

        if candidates.is_empty() {
            let encoded_opt = {
                let Ok(mut inner) = self.inner.lock() else {
                    return Ok(0);
                };
                shrink_line_buf(&mut line_buf, MAX_RETAINED_LINE_BUF_BYTES);
                inner.line_buf = line_buf;
                if !inner.state.backfill_done {
                    inner.state.backfill_done = true;
                    dirty = true;
                }
                if dirty {
                    Some(encode_cursor_state(&inner.state)?)
                } else {
                    None
                }
            };
            if let Some(encoded) = encoded_opt {
                write_atomic_mode(&state_path, &encoded, 0o600)?;
            }
            return Ok(0);
        }

        candidates.sort_by(|a, b| {
            usage_kind_priority(&a.1)
                .cmp(&usage_kind_priority(&b.1))
                .then_with(|| a.0.cmp(&b.0))
        });

        // 第三阶段：仅为实际变更的文件克隆游标，按需构建索引与累计基线快照。
        let has_codex = candidates.iter().any(|(_, k, _)| k == "codex");
        let has_ag = candidates.iter().any(|(_, k, _)| k == "antigravity");
        let has_copilot_db = candidates.iter().any(|(_, k, _)| k == "copilot-db");
        let has_hermes = candidates.iter().any(|(_, k, _)| k == "hermes-db");
        let has_cum = candidates
            .iter()
            .any(|(_, k, _)| matches!(k.as_str(), "goose-db" | "zed-db" | "droid"));

        let (
            work_items,
            codex_root_index,
            copilot_state_paths,
            ag_meta_map,
            base_hermes_totals,
            base_cum_totals,
        ) = {
            let Ok(mut inner) = self.inner.lock() else {
                return Ok(0);
            };
            let mut items: Vec<(String, String, FileCursor, bool)> =
                Vec::with_capacity(candidates.len());
            for (p, k, allow_ctx) in candidates {
                if range_scan.is_some() {
                    items.push((
                        p,
                        k.clone(),
                        FileCursor {
                            kind: k,
                            ..FileCursor::default()
                        },
                        allow_ctx,
                    ));
                } else if let Some(cur) = inner.state.files.get(&p) {
                    items.push((p, k, cur.clone(), allow_ctx));
                }
            }

            let codex_idx = if has_codex {
                let codex_paths: Vec<PathBuf> = inner
                    .state
                    .files
                    .iter()
                    .filter(|(_, c)| c.kind == "codex")
                    .map(|(p, _)| PathBuf::from(p))
                    .collect();
                build_codex_root_index(&codex_paths)
            } else {
                HashMap::new()
            };

            let copilot_states = if has_copilot_db {
                inner
                    .state
                    .files
                    .iter()
                    .filter(|(_, c)| c.kind == "copilot-state")
                    .map(|(p, _)| p.clone())
                    .collect::<Vec<_>>()
            } else {
                Vec::new()
            };

            let ag_map = if has_ag {
                let ag_roots = cfg.usage_roots("antigravity");
                let mut fp_cache = std::mem::take(&mut inner.ag_meta_cache);
                let map = load_antigravity_meta_across_roots(&ag_roots, &mut fp_cache, now_ms);
                inner.ag_meta_cache = fp_cache;
                map
            } else {
                HashMap::new()
            };

            let hermes = if has_hermes {
                inner.state.hermes_totals.clone()
            } else {
                BTreeMap::new()
            };
            let cum = if has_cum {
                inner.state.cumulative_totals.clone()
            } else {
                BTreeMap::new()
            };
            (items, codex_idx, copilot_states, ag_map, hermes, cum)
        };

        let mut copilot_turn_index = CopilotTurnIndex::new();
        let mut copilot_index_built = false;
        let quota_env = QuotaFetchEnv::from_config(&cfg, false);
        let mut tick_accounts: HashMap<String, String> = HashMap::with_capacity(8);

        let mut batch_events: Vec<UsageEvent> = Vec::new();
        let mut batch_patches: Vec<UsageTimingPatch> = Vec::new();
        let mut batch_ctx: Vec<SessionContextBreakdown> = Vec::new();
        let mut pending = PendingAdvance::default();
        let mut total_uploaded = 0_usize;

        for (path_str, kind, orig_cur, allow_ctx) in &work_items {
            let path = Path::new(path_str);
            let mut cur = orig_cur.clone();

            // 懒构建 copilotTurnIndex：当 copilot-db 变动而 copilot-state 未变动时补扫一次。
            if kind == "copilot-db" && !copilot_index_built {
                for sp in &copilot_state_paths {
                    if let Err(_err) = parse_copilot_session_state_file(
                        Path::new(sp),
                        &mut line_buf,
                        Some(&mut copilot_turn_index),
                    ) {}
                }
                copilot_turn_index.finalize();
                copilot_index_built = true;
            }

            let mut file_batch = UsageScanBatch::default();
            let mut hermes_delta_map = if kind == "hermes-db" {
                base_hermes_totals.clone()
            } else {
                BTreeMap::new()
            };
            let mut cum_delta_map = if matches!(kind.as_str(), "goose-db" | "zed-db" | "droid") {
                base_cum_totals.clone()
            } else {
                BTreeMap::new()
            };
            let mut ctx_parsed = false;

            let scan_res = scan_single_file_kind(
                path,
                kind,
                &mut cur,
                &mut hermes_delta_map,
                &mut cum_delta_map,
                &mut copilot_turn_index,
                &codex_root_index,
                &ag_meta_map,
                &mut line_buf,
                now_ms,
                *allow_ctx,
                &mut ctx_parsed,
                &mut file_batch,
            );
            shrink_line_buf(&mut line_buf, MID_LOOP_LINE_BUF_SHRINK_BYTES);
            if kind == "copilot-state" {
                copilot_turn_index.finalize();
                copilot_index_built = true;
            }

            match scan_res {
                Ok(changed) => {
                    if let Some((from_ms, to_ms)) = range_scan {
                        file_batch.events.retain(|event| {
                            event.occurred_at_ms >= from_ms && event.occurred_at_ms < to_ms
                        });
                        file_batch.timing_patches.retain(|patch| {
                            patch.occurred_at_ms >= from_ms && patch.occurred_at_ms < to_ms
                        });
                        file_batch.context_snapshots.retain(|snapshot| {
                            snapshot.updated_at_ms >= from_ms && snapshot.updated_at_ms < to_ms
                        });
                    }
                    if !changed
                        && file_batch.events.is_empty()
                        && file_batch.timing_patches.is_empty()
                        && file_batch.context_snapshots.is_empty()
                    {
                        continue;
                    }
                    // 为事件补充账号归属键（隔离槽位 -> 历史回填 30m 保护 -> 当前活跃账号）。
                    let agent_slug = usage_kind_agent(kind);
                    stamp_account_keys(
                        &mut file_batch.events,
                        &agent_slug,
                        path,
                        backfill_done,
                        now_ms,
                        &quota_env,
                        self.account_resolver.as_deref(),
                        &mut tick_accounts,
                    );

                    // 将 Codex 子代理 parent_session_id 从 thread UUID 规范化为父 rollout 文件名主干。
                    if kind == "codex" {
                        for ev in &mut file_batch.events {
                            if let Some(ref raw_p) = ev.parent_session_id {
                                if let Some(parent_path) = codex_root_index.get(raw_p) {
                                    let stem = codex_session_id_from_path(parent_path);
                                    if Some(stem.as_str()) != ev.session_id.as_deref() {
                                        ev.parent_session_id = Some(stem);
                                    }
                                }
                            }
                        }
                    }

                    batch_events.extend(file_batch.events);
                    batch_patches.extend(file_batch.timing_patches);
                    batch_ctx.extend(file_batch.context_snapshots);

                    if range_scan.is_none() && cur != *orig_cur {
                        pending.files.push((path_str.clone(), cur));
                    }
                    if range_scan.is_none() && ctx_parsed {
                        pending.ctx_parsed.push((path_str.clone(), now_ms));
                    }
                    if range_scan.is_none() && kind == "hermes-db" {
                        for (k, v) in hermes_delta_map {
                            if base_hermes_totals.get(&k) != Some(&v) {
                                pending.hermes_totals.insert(k, v);
                            }
                        }
                    }
                    if range_scan.is_none() && matches!(kind.as_str(), "goose-db" | "zed-db" | "droid") {
                        for (k, v) in cum_delta_map {
                            if base_cum_totals.get(&k) != Some(&v) {
                                pending.cumulative_totals.insert(k, v);
                            }
                        }
                    }
                }
                Err(err) => {
                    tracing::warn!(path = %path.display(), kind = %kind, error = %err, "单文件用量/上下文扫描失败，保留旧游标待下周期重试");
                }
            }

            if batch_events.len() >= FLUSH_EVENT_THRESHOLD
                || batch_patches.len() >= FLUSH_PATCH_THRESHOLD
                || batch_ctx.len() >= FLUSH_CTX_THRESHOLD
            {
                match flush_batches(
                    &cfg,
                    self.reporter.as_ref(),
                    &mut batch_events,
                    &mut batch_patches,
                    &mut batch_ctx,
                    now_ms,
                )
                .await
                {
                    Ok(uploaded) => {
                        total_uploaded = total_uploaded.saturating_add(uploaded);
                        if let Ok(mut inner) = self.inner.lock() {
                            commit_pending(&mut inner, &mut pending, &mut dirty);
                        }
                    }
                    Err(err) => {
                        let encoded_opt = self.inner.lock().ok().and_then(|mut inner| {
                            if let Some(range) = range_scan {
                                inner.rescan_range = Some(range);
                            }
                            inner.state.backfill_done = false;
                            shrink_line_buf(&mut line_buf, MAX_RETAINED_LINE_BUF_BYTES);
                            inner.line_buf = std::mem::take(&mut line_buf);
                            dirty.then(|| encode_cursor_state(&inner.state).ok()).flatten()
                        });
                        if let Some(encoded) = encoded_opt {
                            let _save = write_atomic_mode(&state_path, &encoded, 0o600);
                        }
                        return Err(err);
                    }
                }
            }
        }

        // 末尾强制 flush 全部剩余批次并事务提交游标。
        if !batch_events.is_empty() || !batch_patches.is_empty() || !batch_ctx.is_empty() {
            match flush_batches(
                &cfg,
                self.reporter.as_ref(),
                &mut batch_events,
                &mut batch_patches,
                &mut batch_ctx,
                now_ms,
            )
            .await
            {
                Ok(uploaded) => {
                    total_uploaded = total_uploaded.saturating_add(uploaded);
                    if let Ok(mut inner) = self.inner.lock() {
                        commit_pending(&mut inner, &mut pending, &mut dirty);
                    }
                }
                Err(err) => {
                    let encoded_opt = self.inner.lock().ok().and_then(|mut inner| {
                        if let Some(range) = range_scan {
                            inner.rescan_range = Some(range);
                        }
                        inner.state.backfill_done = false;
                        shrink_line_buf(&mut line_buf, MAX_RETAINED_LINE_BUF_BYTES);
                        inner.line_buf = std::mem::take(&mut line_buf);
                        dirty.then(|| encode_cursor_state(&inner.state).ok()).flatten()
                    });
                    if let Some(encoded) = encoded_opt {
                        let _save = write_atomic_mode(&state_path, &encoded, 0o600);
                    }
                    return Err(err);
                }
            }
        } else if let Ok(mut inner) = self.inner.lock() {
            // 仅游标元数据（如近期空上下文文件的 context_mod_ns）推进，无网络载荷时直接提交。
            commit_pending(&mut inner, &mut pending, &mut dirty);
        }

        // 空闲零写盘保证：仅当 dirty == true 才落盘 usage-cursors.json。
        let encoded_opt = {
            let Ok(mut inner) = self.inner.lock() else {
                return Ok(total_uploaded);
            };
            shrink_line_buf(&mut line_buf, MAX_RETAINED_LINE_BUF_BYTES);
            inner.line_buf = line_buf;
            if !inner.state.backfill_done {
                inner.state.backfill_done = true;
                dirty = true;
            }
            if dirty {
                Some(encode_cursor_state(&inner.state)?)
            } else {
                None
            }
        };
        if let Some(encoded) = encoded_opt {
            write_atomic_mode(&state_path, &encoded, 0o600)?;
        }
        Ok(total_uploaded)
    }
}

fn commit_pending(
    inner: &mut SyncStateInner,
    pending: &mut PendingAdvance,
    dirty: &mut bool,
) {
    if !pending.files.is_empty() {
        for (path, cur) in pending.files.drain(..) {
            inner.state.files.insert(path, cur);
        }
        *dirty = true;
    }
    if !pending.hermes_totals.is_empty() {
        for (k, v) in std::mem::take(&mut pending.hermes_totals) {
            inner.state.hermes_totals.insert(k, v);
        }
        *dirty = true;
    }
    if !pending.cumulative_totals.is_empty() {
        for (k, v) in std::mem::take(&mut pending.cumulative_totals) {
            inner.state.cumulative_totals.insert(k, v);
        }
        *dirty = true;
    }
    if !pending.ctx_parsed.is_empty() {
        for (path, ts) in pending.ctx_parsed.drain(..) {
            inner.last_ctx_parse_ms.insert(path, ts);
        }
    }
}

async fn flush_batches(
    cfg: &MonitorConfig,
    reporter: &dyn UsageReporter,
    events: &mut Vec<UsageEvent>,
    patches: &mut Vec<UsageTimingPatch>,
    ctx_snaps: &mut Vec<SessionContextBreakdown>,
    now_ms: TimestampMs,
) -> Result<usize, ProviderError> {
    if !events.is_empty() && !patches.is_empty() {
        let taken_patches = std::mem::take(patches);
        *patches = bind_timing_patches_to_events(events, taken_patches);
    }
    if ctx_snaps.len() > 1 {
        let taken = std::mem::take(ctx_snaps);
        *ctx_snaps = dedupe_context_snapshots(taken);
    }

    let mut uploaded = 0_usize;

    let all_events = std::mem::take(events);
    for chunk in all_events.chunks(MAX_UPLOAD_CHUNK) {
        let req = UsageReportRequest {
            machine_id: cfg.machine_id.clone(),
            machine_name: cfg.machine_name.clone(),
            platform: cfg.platform.clone(),
            reported_at_ms: now_ms,
            events: chunk.to_vec(),
            timing_patches: Vec::new(),
            context_snapshots: Vec::new(),
        };
        let _resp = reporter.report_usage(req).await?;
        uploaded = uploaded.saturating_add(chunk.len());
    }

    let all_patches = std::mem::take(patches);
    for chunk in all_patches.chunks(MAX_UPLOAD_CHUNK) {
        let req = UsageReportRequest {
            machine_id: cfg.machine_id.clone(),
            machine_name: cfg.machine_name.clone(),
            platform: cfg.platform.clone(),
            reported_at_ms: now_ms,
            events: Vec::new(),
            timing_patches: chunk.to_vec(),
            context_snapshots: Vec::new(),
        };
        let _resp = reporter.report_usage(req).await?;
        uploaded = uploaded.saturating_add(chunk.len());
    }

    let all_ctx = std::mem::take(ctx_snaps);
    for chunk in all_ctx.chunks(MAX_UPLOAD_CHUNK) {
        let req = UsageReportRequest {
            machine_id: cfg.machine_id.clone(),
            machine_name: cfg.machine_name.clone(),
            platform: cfg.platform.clone(),
            reported_at_ms: now_ms,
            events: Vec::new(),
            timing_patches: Vec::new(),
            context_snapshots: chunk.to_vec(),
        };
        let _resp = reporter.report_usage(req).await?;
        uploaded = uploaded.saturating_add(chunk.len());
    }

    Ok(uploaded)
}

fn dedupe_context_snapshots(
    snaps: Vec<SessionContextBreakdown>,
) -> Vec<SessionContextBreakdown> {
    let mut best: HashMap<String, SessionContextBreakdown> = HashMap::with_capacity(snaps.len());
    for snap in snaps {
        let key = format!("{}\0{}", snap.agent, snap.session_id);
        let replace = match best.get(&key) {
            None => true,
            Some(prev) => snap.updated_at_ms >= prev.updated_at_ms,
        };
        if replace {
            best.insert(key, snap);
        }
    }
    best.into_values().collect()
}

#[expect(clippy::too_many_arguments, reason = "账号归属需结合槽位路径、历史保护期与周期缓存")]
fn stamp_account_keys(
    events: &mut [UsageEvent],
    agent: &str,
    src_path: &Path,
    backfill_done: bool,
    now_ms: TimestampMs,
    quota_env: &QuotaFetchEnv,
    resolver: Option<&dyn AccountKeyResolver>,
    tick_accounts: &mut HashMap<String, String>,
) {
    if events.is_empty() {
        return;
    }
    let isolated = resolve_isolated_account_key_from_path(agent, src_path)
        .filter(|k| !k.is_empty() && k != "default");

    for ev in events.iter_mut() {
        if ev.account_key.as_deref().is_some_and(|k| !k.is_empty()) {
            continue;
        }
        if let Some(ref iso) = isolated {
            ev.account_key = Some(iso.clone());
            continue;
        }
        // 首次全量历史回填时，早于 30 分钟的旧事件不绑定当前登录账号，避免误归属历史数据。
        if !backfill_done
            && ev.occurred_at_ms > 0
            && now_ms.saturating_sub(ev.occurred_at_ms) > HISTORICAL_ACCOUNT_GUARD_MS
        {
            continue;
        }
        let resolved = tick_accounts
            .entry(agent.to_owned())
            .or_insert_with(|| {
                resolver
                    .and_then(|r| r.current_account_key(agent))
                    .filter(|k| !k.is_empty() && k != "default")
                    .unwrap_or_else(|| resolve_local_agent_account_key(quota_env, agent, None))
            });
        if !resolved.is_empty() && resolved != "default" {
            ev.account_key = Some(resolved.clone());
        }
    }
}

#[expect(clippy::too_many_arguments, reason = "覆盖全部 26 代理与 SQLite/全扫/追加/OTel 四类游标分支")]
fn scan_single_file_kind(
    path: &Path,
    kind: &str,
    cur: &mut FileCursor,
    hermes_totals: &mut BTreeMap<String, CumulativeBaseline>,
    cumulative_totals: &mut BTreeMap<String, CumulativeBaseline>,
    copilot_turn_index: &mut CopilotTurnIndex,
    codex_root_index: &HashMap<String, PathBuf>,
    ag_meta_map: &HashMap<String, AntigravityConvMeta>,
    line_buf: &mut String,
    now_ms: TimestampMs,
    allow_ctx: bool,
    ctx_parsed: &mut bool,
    out: &mut UsageScanBatch,
) -> Result<bool, ProviderError> {
    if is_sqlite_usage_kind(kind) {
        let Some(st) = stat_with_wal(path) else {
            return Ok(false);
        };
        let usage_unchanged = cur.size == st.size
            && cur.mod_unix_ns == st.mod_ns
            && cur.wal_size == st.wal_size
            && cur.wal_mod_ns == st.wal_mod_ns
            && cur.mod_unix_ns != 0;
        let db_sig_mod = st.max_mod_ns();
        let db_sig_size = st.combined_size();
        let need_ctx = supports_context_breakdown_kind(kind)
            && allow_ctx
            && (cur.context_mod_ns != db_sig_mod || cur.context_size != db_sig_size);
        if usage_unchanged && !need_ctx {
            return Ok(false);
        }

        if !usage_unchanged {
            match kind {
                "opencode-db" => {
                    let (evs, wm) = parse_opencode_schema_sqlite(path, "opencode", cur.watermark)?;
                    out.events.extend(evs);
                    cur.watermark = wm;
                }
                "kilo-db" => {
                    let (evs, wm) = parse_opencode_schema_sqlite(path, "kilo", cur.watermark)?;
                    out.events.extend(evs);
                    cur.watermark = wm;
                }
                "zcode-db" => {
                    let (evs, wm) = parse_opencode_schema_sqlite(path, "zcode", cur.watermark)?;
                    out.events.extend(evs);
                    cur.watermark = wm;
                }
                "copilot-db" => {
                    let (evs, wm) =
                        parse_copilot_session_store_db(path, cur.watermark, copilot_turn_index)?;
                    out.events.extend(evs);
                    cur.watermark = wm;
                }
                "openclaw-db" => {
                    let (evs, wm) = parse_openclaw_sqlite(path, cur.watermark)?;
                    out.events.extend(evs);
                    cur.watermark = wm;
                }
                "hermes-db" => {
                    let evs = parse_hermes_sqlite(path, hermes_totals)?;
                    out.events.extend(evs);
                }
                "goose-db" => {
                    let (evs, wm) = parse_goose_sqlite(path, cur.watermark, cumulative_totals)?;
                    out.events.extend(evs);
                    cur.watermark = wm;
                }
                "zed-db" => {
                    let evs = parse_zed_sqlite(path, cumulative_totals)?;
                    out.events.extend(evs);
                }
                "kiro-db" => {
                    let evs = parse_kiro_sqlite(path)?;
                    out.events.extend(evs);
                }
                _ => {}
            }
            cur.size = st.size;
            cur.mod_unix_ns = st.mod_ns;
            cur.wal_size = st.wal_size;
            cur.wal_mod_ns = st.wal_mod_ns;
        }

        if need_ctx {
            let snaps = match kind {
                "opencode-db" => parse_opencode_schema_context_breakdowns(path, "opencode", now_ms)?,
                "kilo-db" => parse_opencode_schema_context_breakdowns(path, "kilo", now_ms)?,
                "zcode-db" => parse_opencode_schema_context_breakdowns(path, "zcode", now_ms)?,
                "openclaw-db" => parse_openclaw_context_breakdowns(path, now_ms)?,
                "hermes-db" => parse_hermes_context_breakdowns(path, now_ms)?,
                "goose-db" => parse_goose_context_breakdowns(path, now_ms)?,
                _ => Vec::new(),
            };
            out.context_snapshots.extend(snaps);
            cur.context_mod_ns = db_sig_mod;
            cur.context_size = db_sig_size;
            *ctx_parsed = true;
        }
        return Ok(true);
    }

    let meta = fs::metadata(path).map_err(|source| ProviderError::Io {
        path: path.to_path_buf(),
        source,
    })?;
    let file_size = meta.len();
    let mod_ns = file_mtime_ns(&meta);
    let mod_ms = file_mtime_ms(&meta);
    let is_recent = now_ms.saturating_sub(mod_ms) <= CONTEXT_SNAPSHOT_ACTIVE_WINDOW_MS;

    if is_full_rescan_usage_kind(kind) {
        let usage_unchanged =
            cur.size == file_size && cur.mod_unix_ns == mod_ns && cur.mod_unix_ns != 0;
        let need_ctx = supports_context_breakdown_kind(kind)
            && is_recent
            && allow_ctx
            && (cur.context_mod_ns != mod_ns || cur.context_size != file_size);
        if usage_unchanged && !need_ctx {
            return Ok(false);
        }

        if !usage_unchanged {
            match kind {
                "opencode-json" => out.events.extend(parse_opencode_legacy_json_file(path, "opencode")?),
                "gemini-json" => out.events.extend(parse_gemini_session_json(path)?),
                "dsh" => out.events.extend(parse_dsh_usage_file(path, line_buf)?),
                "copilot-state" => out.events.extend(parse_copilot_session_state_file(
                    path,
                    line_buf,
                    Some(copilot_turn_index),
                )?),
                "cline-ui" => out.events.extend(parse_cline_vscode_ui_messages(path, "cline")?),
                "roo-ui" => out.events.extend(parse_cline_vscode_ui_messages(path, "roo")?),
                "kilo-ui" => out.events.extend(parse_cline_vscode_ui_messages(path, "kilo")?),
                "cline-cli" => out.events.extend(parse_cline_cli_messages(path)?),
                "amp" => out.events.extend(parse_amp_thread_file(path)?),
                "droid" => out.events.extend(parse_droid_settings_file(path, cumulative_totals)?),
                "kiro-cli" => out.events.extend(parse_kiro_cli_session_json(path)?),
                "grok-updates" => out.events.extend(parse_grok_updates_file(path, line_buf)?),
                _ => {}
            }
            cur.size = file_size;
            cur.mod_unix_ns = mod_ns;
        }

        if need_ctx {
            let snap_opt = match kind {
                "gemini-json" => parse_gemini_session_json_context_breakdown(path)?,
                "dsh" => parse_dsh_context_breakdown(path, line_buf)?,
                "copilot-state" => parse_copilot_context_breakdown(path, line_buf)?,
                "cline-ui" => parse_cline_ui_context_breakdown(path, "cline")?,
                "roo-ui" => parse_cline_ui_context_breakdown(path, "roo")?,
                "kilo-ui" => parse_cline_ui_context_breakdown(path, "kilo")?,
                "cline-cli" => parse_cline_cli_context_breakdown(path)?,
                _ => None,
            };
            if let Some(snap) = snap_opt {
                out.context_snapshots.push(snap);
            }
            cur.context_mod_ns = mod_ns;
            cur.context_size = file_size;
            *ctx_parsed = true;
        }
        return Ok(true);
    }

    // 追加写字节偏移 JSONL 或本地 OTel 计时文件
    if cur.size > file_size || cur.offset > file_size {
        cur.offset = 0;
        cur.size = 0;
    }

    let usage_unchanged = file_size == cur.offset && cur.mod_unix_ns != 0;
    let (need_ctx, ctx_sig_mod, ctx_sig_size) = if supports_context_breakdown_kind(kind)
        && is_recent
        && allow_ctx
    {
        let (sig_mod, sig_size) = if kind == "antigravity" {
            antigravity_context_signature(path).unwrap_or((mod_ns, file_size))
        } else {
            (mod_ns, file_size)
        };
        (
            cur.context_mod_ns != sig_mod || cur.context_size != sig_size,
            sig_mod,
            sig_size,
        )
    } else {
        (false, mod_ns, file_size)
    };

    if usage_unchanged && !need_ctx {
        return Ok(false);
    }

    if !usage_unchanged {
        if let Some(otel_agent) = kind.strip_prefix("otel-") {
            let (patches, new_off, sz) =
                parse_otel_timing_file(path, otel_agent, cur.offset, line_buf)?;
            out.timing_patches.extend(patches);
            cur.offset = new_off;
            cur.size = sz;
            cur.mod_unix_ns = mod_ns;
        } else {
            match kind {
                "claude" | "codebuddy" | "workbuddy" | "zcode-jsonl" => {
                    let agent = usage_kind_agent(kind);
                    let (evs, off, sz) =
                        parse_claude_family_usage_file(path, &agent, cur.offset, line_buf)?;
                    out.events.extend(evs);
                    cur.offset = off;
                    cur.size = sz;
                }
                "codex" => {
                    let skip = if cur.offset == 0 {
                        compute_codex_replay_skip(path, codex_root_index, line_buf)
                    } else {
                        0
                    };
                    let res = parse_codex_usage_file_with_state(
                        path,
                        cur.offset,
                        &cur.last_model,
                        &cur.last_cwd,
                        &cur.last_parent,
                        cur.last_total,
                        cur.codex_turn.clone(),
                        skip,
                        line_buf,
                    )?;
                    out.events.extend(res.events);
                    cur.offset = res.new_offset;
                    cur.size = res.file_size;
                    cur.last_model = res.last_model;
                    cur.last_cwd = res.last_cwd;
                    cur.last_parent = res.last_parent;
                    cur.last_total = Some(res.last_total);
                    cur.codex_turn = Some(res.codex_turn);
                }
                "antigravity" => {
                    let conv_meta = antigravity_conv_and_app_dir(path)
                        .and_then(|(cid, _)| ag_meta_map.get(&cid));
                    let (evs, off, sz, lc, lp) = parse_antigravity_usage_file_with_meta(
                        path,
                        cur.offset,
                        &cur.last_cwd,
                        &cur.last_parent,
                        conv_meta,
                        line_buf,
                    )?;
                    out.events.extend(evs);
                    cur.offset = off;
                    cur.size = sz;
                    cur.last_cwd = lc;
                    cur.last_parent = lp;
                }
                "gemini-jsonl" => {
                    let (evs, off, sz, lm, lc) = parse_gemini_usage_jsonl(
                        path,
                        cur.offset,
                        &cur.last_model,
                        &cur.last_cwd,
                        line_buf,
                    )?;
                    out.events.extend(evs);
                    cur.offset = off;
                    cur.size = sz;
                    cur.last_model = lm;
                    cur.last_cwd = lc;
                }
                "copilot-otel" => {
                    let (evs, off, sz) = parse_copilot_otel_file(path, cur.offset, line_buf)?;
                    out.events.extend(evs);
                    cur.offset = off;
                    cur.size = sz;
                }
                "pi" | "omp" | "omo" | "openclaw-jsonl" => {
                    let agent = usage_kind_agent(kind);
                    let (evs, off, sz, lm, lc, ltl) = parse_pi_family_usage_file(
                        path,
                        &agent,
                        cur.offset,
                        &cur.last_model,
                        &cur.last_cwd,
                        &cur.last_thinking_level,
                        line_buf,
                    )?;
                    out.events.extend(evs);
                    cur.offset = off;
                    cur.size = sz;
                    cur.last_model = lm;
                    cur.last_cwd = lc;
                    cur.last_thinking_level = ltl;
                }
                "kimi" => {
                    let (evs, off, sz, lm, lc) = parse_kimi_usage_file(
                        path,
                        cur.offset,
                        &cur.last_model,
                        &cur.last_cwd,
                        line_buf,
                    )?;
                    out.events.extend(evs);
                    cur.offset = off;
                    cur.size = sz;
                    cur.last_model = lm;
                    cur.last_cwd = lc;
                }
                "qwen" => {
                    let (evs, off, sz, lc) =
                        parse_qwen_usage_file(path, cur.offset, &cur.last_cwd, line_buf)?;
                    out.events.extend(evs);
                    cur.offset = off;
                    cur.size = sz;
                    cur.last_cwd = lc;
                }
                "grok-unified" => {
                    let (evs, off, sz, lm) = parse_grok_unified_log_file(
                        path,
                        cur.offset,
                        &cur.last_model,
                        line_buf,
                    )?;
                    out.events.extend(evs);
                    cur.offset = off;
                    cur.size = sz;
                    cur.last_model = lm;
                }
                _ => {}
            }
            cur.mod_unix_ns = mod_ns;
        }
    }

    if need_ctx {
        let snap_opt = match kind {
            "claude" | "codebuddy" | "workbuddy" | "zcode-jsonl" => {
                let agent = usage_kind_agent(kind);
                parse_claude_family_context_breakdown(path, &agent, line_buf)?
            }
            "codex" => parse_codex_context_breakdown(path, line_buf)?,
            "antigravity" => parse_antigravity_context_breakdown(path, now_ms, line_buf)?,
            "gemini-jsonl" => parse_gemini_or_qwen_jsonl_context_breakdown(path, "gemini", line_buf)?,
            "qwen" => parse_gemini_or_qwen_jsonl_context_breakdown(path, "qwen", line_buf)?,
            "pi" | "omp" | "omo" | "openclaw-jsonl" => {
                let agent = usage_kind_agent(kind);
                parse_pi_family_context_breakdown(path, &agent, line_buf)?
            }
            "kimi" => parse_kimi_context_breakdown(path, line_buf)?,
            _ => None,
        };
        if let Some(snap) = snap_opt {
            out.context_snapshots.push(snap);
        }
        cur.context_mod_ns = ctx_sig_mod;
        cur.context_size = ctx_sig_size;
        *ctx_parsed = true;
    }

    Ok(true)
}

fn discover_all_files(cfg: &MonitorConfig) -> Vec<(PathBuf, String)> {
    let mut out = Vec::new();
    for desc in &crate::CODING_AGENT_CATALOG {
        if cfg.usage_agent_disabled(desc.slug) {
            continue;
        }
        out.extend(discover_files_for_agent(cfg, desc.slug));
    }
    for (agent, files) in discover_local_otel_files(cfg) {
        if cfg.usage_agent_disabled(&agent) {
            continue;
        }
        let kind = format!("otel-{agent}");
        for f in files {
            out.push((f, kind.clone()));
        }
    }
    out
}

fn discover_files_for_agent(cfg: &MonitorConfig, slug: &str) -> Vec<(PathBuf, String)> {
    let roots = cfg.usage_roots(slug);
    if roots.is_empty() {
        return Vec::new();
    }
    let mut out = Vec::new();
    match slug {
        "claude" | "codebuddy" | "workbuddy" => {
            for p in collect_claude_usage_files(&roots) {
                out.push((p, slug.to_owned()));
            }
        }
        "codex" => {
            for p in collect_codex_usage_files(&roots) {
                out.push((p, String::from("codex")));
            }
        }
        "antigravity" => {
            for p in collect_antigravity_usage_files(&roots) {
                out.push((p, String::from("antigravity")));
            }
        }
        "gemini" => {
            let (jsons, jsonls) = collect_gemini_usage_files(&roots);
            for p in jsons {
                out.push((p, String::from("gemini-json")));
            }
            for p in jsonls {
                out.push((p, String::from("gemini-jsonl")));
            }
        }
        "copilot" => {
            let (states, dbs, otels, has_primary) = collect_copilot_usage_files(&roots);
            for p in states {
                out.push((p, String::from("copilot-state")));
            }
            for p in dbs {
                out.push((p, String::from("copilot-db")));
            }
            // 存在主数据源时将 copilot otel 降级为纯计时补丁，严防词元双倍计数。
            let otel_kind = if has_primary {
                "otel-copilot"
            } else {
                "copilot-otel"
            };
            for p in otels {
                out.push((p, String::from(otel_kind)));
            }
        }
        "opencode" => {
            let (dbs, jsons) = collect_opencode_usage_files(&roots);
            for p in dbs {
                out.push((p, String::from("opencode-db")));
            }
            for p in jsons {
                out.push((p, String::from("opencode-json")));
            }
        }
        "pi" | "omp" | "omo" => {
            for p in collect_pi_family_usage_files(&roots) {
                out.push((p, slug.to_owned()));
            }
        }
        "dsh" => {
            for p in collect_dsh_usage_files(&roots) {
                out.push((p, String::from("dsh")));
            }
        }
        "kimi" => {
            for p in collect_kimi_usage_files(&roots) {
                out.push((p, String::from("kimi")));
            }
        }
        "qwen" => {
            for p in collect_qwen_usage_files(&roots) {
                out.push((p, String::from("qwen")));
            }
        }
        "openclaw" => {
            let (dbs, jsonls) = collect_openclaw_usage_files(&roots);
            for p in dbs {
                out.push((p, String::from("openclaw-db")));
            }
            for p in jsonls {
                out.push((p, String::from("openclaw-jsonl")));
            }
        }
        "hermes" => {
            for p in collect_hermes_usage_dbs(&roots) {
                out.push((p, String::from("hermes-db")));
            }
        }
        "cline" | "roo" | "kilo" => {
            let (uis, clis, dbs) = collect_cline_family_files(&roots, slug);
            for p in uis {
                out.push((p, format!("{slug}-ui")));
            }
            for p in clis {
                out.push((p, String::from("cline-cli")));
            }
            for p in dbs {
                out.push((p, String::from("kilo-db")));
            }
        }
        "amp" => {
            for p in collect_amp_usage_files(&roots) {
                out.push((p, String::from("amp")));
            }
        }
        "droid" => {
            for p in collect_droid_usage_files(&roots) {
                out.push((p, String::from("droid")));
            }
        }
        "goose" => {
            for p in collect_goose_usage_dbs(&roots) {
                out.push((p, String::from("goose-db")));
            }
        }
        "zed" => {
            for p in collect_zed_usage_dbs(&roots) {
                out.push((p, String::from("zed-db")));
            }
        }
        "kiro" => {
            let (clis, dbs) = collect_kiro_usage_files(&roots);
            for p in clis {
                out.push((p, String::from("kiro-cli")));
            }
            for p in dbs {
                out.push((p, String::from("kiro-db")));
            }
        }
        "grok" => {
            let (updates, unified) = collect_grok_usage_files(&roots);
            for p in updates {
                out.push((p, String::from("grok-updates")));
            }
            for p in unified {
                out.push((p, String::from("grok-unified")));
            }
        }
        "zcode" => {
            let (dbs, jsonls) = collect_zcode_usage_files(&roots);
            for p in dbs {
                out.push((p, String::from("zcode-db")));
            }
            for p in jsonls {
                out.push((p, String::from("zcode-jsonl")));
            }
        }
        _ => {}
    }
    out
}

fn default_kind_for_agent_path(slug: &str, path: &Path) -> String {
    let ext = path
        .extension()
        .and_then(|e| e.to_str())
        .unwrap_or("")
        .to_ascii_lowercase();
    match slug {
        "opencode" => if ext == "json" { "opencode-json" } else { "opencode-db" }.to_owned(),
        "gemini" => if ext == "jsonl" { "gemini-jsonl" } else { "gemini-json" }.to_owned(),
        "copilot" => if ext == "db" { "copilot-db" } else { "copilot-state" }.to_owned(),
        "openclaw" => if ext == "jsonl" { "openclaw-jsonl" } else { "openclaw-db" }.to_owned(),
        "hermes" => String::from("hermes-db"),
        "cline" => if path.file_name().and_then(|n| n.to_str()).is_some_and(|n| n.ends_with(".messages.json")) { "cline-cli" } else { "cline-ui" }.to_owned(),
        "roo" => String::from("roo-ui"),
        "kilo" => if ext == "db" { "kilo-db" } else { "kilo-ui" }.to_owned(),
        "goose" => String::from("goose-db"),
        "zed" => String::from("zed-db"),
        "kiro" => if ext == "sqlite3" || ext == "db" { "kiro-db" } else { "kiro-cli" }.to_owned(),
        "grok" => if path.file_name().and_then(|n| n.to_str()) == Some("unified.jsonl") { "grok-unified" } else { "grok-updates" }.to_owned(),
        "zcode" => if ext == "jsonl" { "zcode-jsonl" } else { "zcode-db" }.to_owned(),
        other => other.to_owned(),
    }
}

fn normalize_server_url(raw: &str) -> String {
    raw.trim().trim_end_matches('/').to_owned()
}

fn rebind_server_if_needed(state: &mut UsageCursorState, server_url: &str) -> bool {
    let target = normalize_server_url(server_url);
    if target.is_empty() {
        return false;
    }
    if normalize_server_url(&state.server_url) != target {
        *state = UsageCursorState {
            server_url: target,
            backfill_done: false,
            last_discover_unix: 0,
            codex_model_heal_done: true,
            timing_backfill_version: 1,
            context_backfill_version: 1,
            response_model_backfill_version: 1,
            thinking_level_backfill_version: 1,
            dsh_multiframe_backfill_done: true,
            files: BTreeMap::new(),
            hermes_totals: BTreeMap::new(),
            cumulative_totals: BTreeMap::new(),
        };
        return true;
    }
    false
}

fn apply_upgrade_backfill_healers(state: &mut UsageCursorState) -> bool {
    let mut changed = false;
    if !state.codex_model_heal_done {
        for cur in state.files.values_mut() {
            if cur.kind == "codex" {
                *cur = FileCursor {
                    kind: String::from("codex"),
                    ..FileCursor::default()
                };
            }
        }
        state.codex_model_heal_done = true;
        changed = true;
    }
    if state.timing_backfill_version < 1 {
        for cur in state.files.values_mut() {
            if matches!(
                cur.kind.as_str(),
                "antigravity"
                    | "dsh"
                    | "kiro-db"
                    | "kiro-cli"
                    | "omp"
                    | "omo"
                    | "codex"
                    | "copilot-otel"
            ) {
                let kind = cur.kind.clone();
                *cur = FileCursor {
                    kind,
                    ..FileCursor::default()
                };
            }
        }
        state.timing_backfill_version = 1;
        changed = true;
    }
    if state.context_backfill_version < 1 {
        for cur in state.files.values_mut() {
            cur.context_mod_ns = 0;
            cur.context_size = 0;
        }
        state.context_backfill_version = 1;
        changed = true;
    }
    if state.response_model_backfill_version < 1 {
        for cur in state.files.values_mut() {
            if matches!(
                cur.kind.as_str(),
                "antigravity"
                    | "copilot-db"
                    | "copilot-state"
                    | "copilot-otel"
                    | "claude"
                    | "gemini-json"
                    | "gemini-jsonl"
                    | "openclaw-db"
                    | "openclaw-jsonl"
            ) || cur.kind.starts_with("otel-")
            {
                let kind = cur.kind.clone();
                *cur = FileCursor {
                    kind,
                    ..FileCursor::default()
                };
            }
        }
        state.response_model_backfill_version = 1;
        changed = true;
    }
    if !state.dsh_multiframe_backfill_done {
        for cur in state.files.values_mut() {
            if cur.kind == "dsh" {
                *cur = FileCursor {
                    kind: String::from("dsh"),
                    ..FileCursor::default()
                };
            }
        }
        state.dsh_multiframe_backfill_done = true;
        changed = true;
    }
    if state.thinking_level_backfill_version < 1 {
        for cur in state.files.values_mut() {
            if matches!(
                cur.kind.as_str(),
                "codex"
                    | "claude"
                    | "opencode-db"
                    | "opencode-json"
                    | "pi"
                    | "omp"
                    | "copilot-db"
                    | "copilot-state"
                    | "zed-db"
                    | "antigravity"
            ) {
                let kind = cur.kind.clone();
                *cur = FileCursor {
                    kind,
                    ..FileCursor::default()
                };
            }
        }
        state.thinking_level_backfill_version = 1;
        changed = true;
    }
    changed
}

fn load_cursor_state(path: &Path) -> UsageCursorState {
    let Ok(raw) = fs::read(path) else {
        return UsageCursorState::default();
    };
    let mut state: UsageCursorState = serde_json::from_slice(&raw).unwrap_or_default();
    for (file_path, cur) in &mut state.files {
        if cur.kind.trim().is_empty() {
            cur.kind = infer_usage_kind(Path::new(file_path)).to_owned();
        }
    }
    state
}

fn save_cursor_state_atomic(path: &Path, state: &UsageCursorState) -> Result<(), ProviderError> {
    let encoded = encode_cursor_state(state)?;
    write_atomic_mode(path, &encoded, 0o600)?;
    Ok(())
}

#[cfg(test)]
mod tests {
    use std::fs;
    use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
    use std::sync::{Arc, RwLock};

    use core_types::usage::{UsageReportRequest, UsageReportResponse};

    use super::{UsageReporter, UsageSyncer};
    use crate::config::MonitorConfig;
    use crate::{BoxFuture, ProviderError};

    struct MockUsageReporter {
        fail: AtomicBool,
        calls: AtomicUsize,
        uploaded_events: AtomicUsize,
    }

    impl UsageReporter for MockUsageReporter {
        fn report_usage<'a>(
            &'a self,
            req: UsageReportRequest,
        ) -> BoxFuture<'a, Result<UsageReportResponse, ProviderError>> {
            Box::pin(async move {
                self.calls.fetch_add(1, Ordering::SeqCst);
                if self.fail.load(Ordering::SeqCst) {
                    return Err(ProviderError::Config(String::from("simulated HTTP 500")));
                }
                let accepted = req.events.len();
                self.uploaded_events.fetch_add(accepted, Ordering::SeqCst);
                Ok(UsageReportResponse {
                    ok: true,
                    accepted,
                    duplicates: 0,
                })
            })
        }
    }

    #[tokio::test]
    async fn usage_syncer_transactional_commit_and_idle_zero_io(
    ) -> Result<(), Box<dyn std::error::Error>> {
        let dir = tempfile::tempdir()?;
        let claude_dir = dir.path().join("claude-projects");
        fs::create_dir_all(&claude_dir)?;
        let log_path = claude_dir.join("sess-1.jsonl");
        fs::write(
            &log_path,
            "{\"type\":\"assistant\",\"sessionId\":\"sess-1\",\"timestamp\":\"2026-12-14T10:00:00Z\",\"message\":{\"id\":\"m1\",\"role\":\"assistant\",\"model\":\"claude-sonnet-4-6\",\"content\":\"hi\",\"usage\":{\"input_tokens\":500,\"output_tokens\":100}}}\n",
        )?;

        let state_file = dir.path().join("usage-cursors.json");
        let cfg = Arc::new(RwLock::new(MonitorConfig {
            server_url: String::from("https://status.example.com"),
            key: String::from("k"),
            machine_id: String::from("m1"),
            machine_name: String::from("box"),
            platform: String::from("linux"),
            claude_projects_dir: claude_dir.display().to_string(),
            usage_state_file: state_file.display().to_string(),
            usage_enabled: Some(true),
            usage_auto_discover: false,
            ..MonitorConfig::default()
        }));

        let mock = Arc::new(MockUsageReporter {
            fail: AtomicBool::new(true),
            calls: AtomicUsize::new(0),
            uploaded_events: AtomicUsize::new(0),
        });
        let syncer = UsageSyncer::new(Arc::clone(&cfg), mock.clone(), None);

        // 1. HTTP 500 失败绝不推进 offset 且保持 backfill_done == false。
        assert!(syncer.sync_once().await.is_err());
        let snap_fail = syncer.state_snapshot();
        assert!(!snap_fail.backfill_done);
        let cur_fail = snap_fail
            .files
            .get(&log_path.display().to_string())
            .ok_or("missing cursor entry")?;
        assert_eq!(cur_fail.offset, 0);

        // 2. 恢复网络后成功上传并推进游标。
        mock.fail.store(false, Ordering::SeqCst);
        let count = syncer.sync_once().await?;
        assert!(count >= 1);
        assert!(syncer.state_snapshot().backfill_done);
        let mtime1 = fs::metadata(&state_file)?.modified()?;
        let calls_after_ok = mock.calls.load(Ordering::SeqCst);

        // 3. 空闲周期：零网络请求且绝不重写 usage-cursors.json。
        let idle_count = syncer.sync_once().await?;
        assert_eq!(idle_count, 0);
        assert_eq!(mock.calls.load(Ordering::SeqCst), calls_after_ok);
        assert_eq!(fs::metadata(&state_file)?.modified()?, mtime1);
        Ok(())
    }

    #[test]
    fn upgrade_healer_resets_only_dsh_cursors_once() -> Result<(), Box<dyn std::error::Error>> {
        use std::collections::BTreeMap;

        use crate::usage_common::{FileCursor, UsageCursorState};

        use super::apply_upgrade_backfill_healers;

        let mut files = BTreeMap::new();
        files.insert(
            String::from("/home/u/.dsh/sessions/s1/session.v4.jsonl.zstd"),
            FileCursor {
                kind: String::from("dsh"),
                size: 12345,
                mod_unix_ns: 999,
                context_size: 12345,
                context_mod_ns: 999,
                ..FileCursor::default()
            },
        );
        files.insert(
            String::from("/home/u/.claude/projects/p/a.jsonl"),
            FileCursor {
                kind: String::from("claude"),
                offset: 500,
                size: 500,
                mod_unix_ns: 888,
                ..FileCursor::default()
            },
        );

        let mut state = UsageCursorState {
            codex_model_heal_done: true,
            timing_backfill_version: 1,
            context_backfill_version: 1,
            response_model_backfill_version: 1,
            thinking_level_backfill_version: 1,
            dsh_multiframe_backfill_done: false,
            files,
            ..UsageCursorState::default()
        };

        assert!(apply_upgrade_backfill_healers(&mut state));
        assert!(state.dsh_multiframe_backfill_done);
        let dsh_cur = state
            .files
            .get("/home/u/.dsh/sessions/s1/session.v4.jsonl.zstd")
            .ok_or("missing dsh cursor")?;
        assert_eq!(dsh_cur.size, 0);
        assert_eq!(dsh_cur.mod_unix_ns, 0);
        assert_eq!(dsh_cur.context_size, 0);
        let claude_cur = state
            .files
            .get("/home/u/.claude/projects/p/a.jsonl")
            .ok_or("missing claude cursor")?;
        assert_eq!(claude_cur.offset, 500);
        assert_eq!(claude_cur.size, 500);

        // 第二次调用应幂等无变更。
        assert!(!apply_upgrade_backfill_healers(&mut state));
        Ok(())
    }
}
