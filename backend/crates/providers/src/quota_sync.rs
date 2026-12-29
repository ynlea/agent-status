//! 15 渠道订阅额度异步调度器：信号量限流（并发上限 4）、原子落盘缓存、429 退避跳过、降级桶合并与空卡片抑制。

use std::collections::BTreeMap;
use std::fs;
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex, RwLock};

use core_types::common::{now_timestamp_ms, TimestampMs};
use core_types::quota::{AgentQuotaSnapshot, QuotaDiagnostic, QuotaReportRequest, QuotaStatus};
use serde::{Deserialize, Serialize};
use sys::fs_atomic::write_atomic_mode;
use tokio::sync::Semaphore;

use crate::config::{MonitorConfig, SharedMonitorConfig};
use crate::quota_common::QuotaFetchEnv;
use crate::quotas::{default_quota_probes, non_empty_opt, EnvQuotaProbe};
use crate::{ProviderError, QuotaProbeOutcome};

/// 并发额度探测信号量上限，防止同时拉起过多 CLI 子进程或外部 HTTP 请求。
pub const MAX_CONCURRENT_QUOTA_PROBES: usize = 4;

/// 限流或瞬时失败后的指数退避参数：5 分钟起步，每次 ×3，上限 2 小时，并叠加最多 +15% 抖动。
const BACKOFF_BASE_MS: i64 = 5 * 60 * 1000;
const BACKOFF_MAX_MS: i64 = 2 * 60 * 60 * 1000;
const BACKOFF_JITTER_MAX_PCT: u64 = 15;

/// `~/.agent-status/quota-cache.json` 磁盘持久化缓存结构。
#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize)]
pub struct QuotaDiskCache {
    #[serde(default)]
    pub snapshots: BTreeMap<String, AgentQuotaSnapshot>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub diagnostics: Vec<QuotaDiagnostic>,
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    pub backoff_until_ms: BTreeMap<String, TimestampMs>,
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    pub consecutive_failures: BTreeMap<String, u32>,
}

/// 根据连续失败次数与服务端 `Retry-After` 计算退避时长（含 0..=15% 抖动）。
fn compute_backoff_duration_ms(
    slug: &str,
    failures: u32,
    retry_after: Option<std::time::Duration>,
    now_ms: TimestampMs,
) -> i64 {
    let shift = failures.saturating_sub(1).min(6);
    let mut exp_ms = BACKOFF_BASE_MS;
    for _ in 0..shift {
        exp_ms = exp_ms.saturating_mul(3).min(BACKOFF_MAX_MS);
    }
    let ra_ms = retry_after
        .filter(|d| !d.is_zero())
        .map(|d| i64::try_from(d.as_millis()).unwrap_or(i64::MAX))
        .unwrap_or(0);
    let base_ms = exp_ms.max(ra_ms);
    let jitter_pct = deterministic_jitter_pct(slug, now_ms, failures);
    let jitter_ms = (base_ms.saturating_mul(jitter_pct as i64)) / 100;
    base_ms.saturating_add(jitter_ms)
}

fn deterministic_jitter_pct(slug: &str, now_ms: TimestampMs, failures: u32) -> u64 {
    let mut h: u64 = 0xcbf2_9ce4_8422_2325;
    for b in slug.as_bytes() {
        h ^= u64::from(*b);
        h = h.wrapping_mul(0x0000_0100_0000_01b3);
    }
    h ^= (now_ms as u64).rotate_left(17);
    h = h.wrapping_mul(0x0000_0100_0000_01b3);
    h ^= u64::from(failures);
    h % (BACKOFF_JITTER_MAX_PCT + 1)
}

/// 独立订阅额度采集调度器，与会话状态与用量扫描完全解耦。
pub struct QuotaSyncer {
    cfg: SharedMonitorConfig,
    probes: Arc<Vec<Box<dyn EnvQuotaProbe>>>,
    cache: Mutex<QuotaDiskCache>,
    cache_path: PathBuf,
}

impl QuotaSyncer {
    /// 使用静态配置与自定义探针列表构造调度器（传入空列表时自动注册全部 15 个默认探针）。
    pub fn new(cfg: MonitorConfig, probes: Vec<Box<dyn EnvQuotaProbe>>) -> Self {
        let shared = Arc::new(RwLock::new(cfg));
        Self::from_shared_config(shared, probes)
    }

    /// 使用默认全部 15 个订阅额度探针构造调度器。
    pub fn with_default_probes(cfg: MonitorConfig) -> Self {
        Self::new(cfg, default_quota_probes())
    }

    /// 使用可热更新共享配置句柄构造调度器。
    pub fn from_shared_config(
        cfg: SharedMonitorConfig,
        probes: Vec<Box<dyn EnvQuotaProbe>>,
    ) -> Self {
        let effective_probes = if probes.is_empty() {
            default_quota_probes()
        } else {
            probes
        };
        let cache_path = cfg
            .read()
            .map(|guard| guard.effective_quota_state_file())
            .unwrap_or_else(|_| PathBuf::from(".agent-status").join("quota-cache.json"));

        let initial_cache = load_disk_cache(&cache_path).unwrap_or_default();
        Self {
            cfg,
            probes: Arc::new(effective_probes),
            cache: Mutex::new(initial_cache),
            cache_path,
        }
    }

    pub fn config_snapshot(&self) -> MonitorConfig {
        self.cfg
            .read()
            .map(|guard| guard.clone())
            .unwrap_or_default()
    }

    pub fn update_config(&self, next: MonitorConfig) {
        if let Ok(mut guard) = self.cfg.write() {
            *guard = next;
        }
    }

    pub fn cache_path(&self) -> &Path {
        &self.cache_path
    }

    /// 返回最近一次全量采集得到的全部代理诊断列表。
    pub fn diagnostics(&self) -> Vec<QuotaDiagnostic> {
        self.cache
            .lock()
            .map(|guard| guard.diagnostics.clone())
            .unwrap_or_default()
    }

    /// 返回当前磁盘缓存中的所有快照副本。
    pub fn cached_snapshots(&self) -> BTreeMap<String, AgentQuotaSnapshot> {
        self.cache
            .lock()
            .map(|guard| guard.snapshots.clone())
            .unwrap_or_default()
    }

    /// 零开销返回本机最近已识别的代理账号主键（排除空值与 `"default"`），供用量归属复用。
    pub fn current_account_key(&self, agent: &str) -> Option<String> {
        let slug = agent.trim().to_ascii_lowercase();
        if slug.is_empty() {
            return None;
        }
        let guard = self.cache.lock().ok()?;
        let snap = guard.snapshots.get(&slug)?;
        let key = snap.account_key.trim();
        if key.is_empty() || key == "default" {
            None
        } else {
            Some(key.to_owned())
        }
    }

    /// 并发采集全部（或单个指定）代理的订阅额度，并更新本地缓存与退避状态。
    pub async fn collect(
        &self,
        env_override: Option<QuotaFetchEnv>,
        agent_filter: &str,
        force: bool,
    ) -> (Vec<AgentQuotaSnapshot>, Vec<QuotaDiagnostic>) {
        let cfg = self.config_snapshot();
        let mut base_env = env_override.unwrap_or_else(|| QuotaFetchEnv::from_config(&cfg, force));
        if base_env.cfg.is_none() {
            base_env.cfg = Some(cfg.clone());
        }
        base_env.force = force;
        let now_ms = if base_env.now_ms > 0 {
            base_env.now_ms
        } else {
            now_timestamp_ms()
        };
        base_env.now_ms = now_ms;

        let filter = agent_filter.trim().to_ascii_lowercase();
        let probe_count = self.probes.len();
        let mut results: Vec<Option<QuotaProbeOutcome>> = vec![None; probe_count];
        let mut skipped_backoff: Vec<bool> = vec![false; probe_count];
        let mut active_indices = Vec::new();

        // 1) 预过滤：禁用渠道与 429 退避期内渠道不消耗并发槽位也不触发外部探针。
        {
            let cache_guard = self.cache.lock().ok();
            for (idx, probe) in self.probes.iter().enumerate() {
                let slug = probe.agent_slug();
                if !filter.is_empty() && slug != filter {
                    continue;
                }
                if cfg.quota_agent_disabled(slug) {
                    if let Some(slot) = results.get_mut(idx) {
                        *slot = Some(QuotaProbeOutcome {
                            snapshot: None,
                            diagnostic: QuotaDiagnostic {
                                agent: slug.to_owned(),
                                installed: false,
                                logged_in: false,
                                disabled: true,
                                source: None,
                                status: QuotaStatus::Disabled,
                                message: Some(String::from("已在配置中关闭该代理额度采集")),
                            },
                            reportable: false,
                            retry_after: None,
                        });
                    }
                    continue;
                }

                let backoff_until = cache_guard
                    .as_ref()
                    .and_then(|c| c.backoff_until_ms.get(slug))
                    .copied()
                    .filter(|&until| !force && now_ms < until);
                if let Some(until) = backoff_until {
                    let rem_mins = ((until - now_ms) + 59_999) / 60_000;
                    let is_failure_backoff = cache_guard
                        .as_ref()
                        .and_then(|c| c.consecutive_failures.get(slug))
                        .copied()
                        .unwrap_or(0)
                        > 0;
                    let cached_snap = cache_guard
                        .as_ref()
                        .and_then(|c| c.snapshots.get(slug))
                        .cloned();
                    let outcome = match cached_snap {
                        Some(snap) => {
                            let is_rate_limited =
                                is_failure_backoff || snap.status == QuotaStatus::RateLimited;
                            let msg = if is_rate_limited {
                                format!("处于限流退避期（约 {rem_mins} 分钟后重试），沿用上次缓存")
                            } else {
                                format!("缓存有效期内（约 {rem_mins} 分钟后刷新）")
                            };
                            QuotaProbeOutcome {
                                diagnostic: QuotaDiagnostic {
                                    agent: slug.to_owned(),
                                    installed: true,
                                    logged_in: true,
                                    disabled: false,
                                    source: non_empty_opt(&snap.source),
                                    status: snap.status,
                                    message: Some(msg),
                                },
                                snapshot: Some(snap),
                                reportable: true,
                                retry_after: None,
                            }
                        }
                        None => QuotaProbeOutcome {
                            snapshot: None,
                            diagnostic: QuotaDiagnostic {
                                agent: slug.to_owned(),
                                installed: true,
                                logged_in: true,
                                disabled: false,
                                source: None,
                                status: QuotaStatus::RateLimited,
                                message: Some(format!("处于限流退避期（约 {rem_mins} 分钟后重试）")),
                            },
                            reportable: false,
                            retry_after: None,
                        },
                    };
                    if let Some(slot) = results.get_mut(idx) {
                        *slot = Some(outcome);
                    }
                    if let Some(flag) = skipped_backoff.get_mut(idx) {
                        *flag = true;
                    }
                    continue;
                }

                active_indices.push(idx);
            }
        }

        // 2) 信号量有界并发执行活跃探针（锁已释放，不在 .await 间持有任何同步锁）。
        let sem = Arc::new(Semaphore::new(MAX_CONCURRENT_QUOTA_PROBES));
        let mut handles = Vec::with_capacity(active_indices.len());
        for idx in active_indices {
            let sem_cloned = Arc::clone(&sem);
            let probes_cloned = Arc::clone(&self.probes);
            let env_cloned = base_env.clone();
            handles.push(tokio::spawn(async move {
                let Ok(_permit) = sem_cloned.acquire_owned().await else {
                    return (idx, None);
                };
                let outcome = match probes_cloned.get(idx) {
                    Some(probe) => Some(probe.fetch(&env_cloned).await),
                    None => None,
                };
                (idx, outcome)
            }));
        }

        for handle in handles {
            if let Ok((idx, Some(outcome))) = handle.await {
                if let Some(slot) = results.get_mut(idx) {
                    *slot = Some(outcome);
                }
            }
        }

        // 3) 严格按规范注册顺序合并缓存、更新退避窗口并执行空卡片抑制。
        let mut snapshots = Vec::new();
        let mut diagnostics = Vec::new();
        let cache_to_save = if let Ok(mut cache) = self.cache.lock() {
            for (idx, probe) in self.probes.iter().enumerate() {
                let slug = probe.agent_slug();
                if !filter.is_empty() && slug != filter {
                    continue;
                }
                let Some(mut outcome) = results.get_mut(idx).and_then(Option::take) else {
                    continue;
                };
                if outcome.diagnostic.agent.trim().is_empty() {
                    outcome.diagnostic.agent = slug.to_owned();
                }
                diagnostics.push(outcome.diagnostic.clone());

                let was_skipped_backoff = skipped_backoff.get(idx).copied().unwrap_or(false);
                let is_ok_snap = outcome.reportable
                    && outcome
                        .snapshot
                        .as_ref()
                        .is_some_and(|s| s.status == QuotaStatus::Ok);
                let is_transient_failure = outcome.diagnostic.status == QuotaStatus::RateLimited
                    || (outcome.diagnostic.logged_in
                        && outcome.diagnostic.status == QuotaStatus::Error);

                if was_skipped_backoff {
                    // 退避跳过复用缓存，保留原有 backoff_until_ms 与 consecutive_failures。
                } else if is_ok_snap {
                    cache.consecutive_failures.remove(slug);
                    if let Some(ra) = outcome.retry_after.filter(|d| !d.is_zero()) {
                        let add_ms = i64::try_from(ra.as_millis()).unwrap_or(i64::MAX);
                        cache
                            .backoff_until_ms
                            .insert(slug.to_owned(), now_ms.saturating_add(add_ms));
                    } else {
                        cache.backoff_until_ms.remove(slug);
                    }
                } else if is_transient_failure {
                    let failures = cache
                        .consecutive_failures
                        .get(slug)
                        .copied()
                        .unwrap_or(0)
                        .saturating_add(1);
                    cache.consecutive_failures.insert(slug.to_owned(), failures);
                    let wait_ms =
                        compute_backoff_duration_ms(slug, failures, outcome.retry_after, now_ms);
                    cache
                        .backoff_until_ms
                        .insert(slug.to_owned(), now_ms.saturating_add(wait_ms));
                } else if let Some(ra) = outcome.retry_after.filter(|d| !d.is_zero()) {
                    let add_ms = i64::try_from(ra.as_millis()).unwrap_or(i64::MAX);
                    cache
                        .backoff_until_ms
                        .insert(slug.to_owned(), now_ms.saturating_add(add_ms));
                }

                if outcome.reportable {
                    if let Some(mut snap) = outcome.snapshot {
                        if snap.agent.trim().is_empty() {
                            snap.agent = slug.to_owned();
                        }
                        if snap.account_key.trim().is_empty() {
                            snap.account_key = String::from("default");
                        }
                        if snap.captured_at_ms <= 0 {
                            snap.captured_at_ms = now_ms;
                        }
                        if snap.updated_at_ms <= 0 {
                            snap.updated_at_ms = now_ms;
                        }
                        if snap.machine_id.trim().is_empty() && !cfg.machine_id.trim().is_empty() {
                            snap.machine_id = cfg.machine_id.trim().to_owned();
                        }
                        if snap.machine_name.is_none() && !cfg.machine_name.trim().is_empty() {
                            snap.machine_name = Some(cfg.machine_name.trim().to_owned());
                        }

                        // 降级空桶合并与空卡片抑制：仅有历史非空桶时沿用历史桶，否则不输出空卡片。
                        if snap.buckets.is_empty() && snap.status != QuotaStatus::Ok {
                            if let Some(prev) = cache
                                .snapshots
                                .get(slug)
                                .filter(|p| !p.buckets.is_empty())
                            {
                                snap.buckets = prev.buckets.clone();
                                if snap.plan_tier.is_none() {
                                    snap.plan_tier = prev.plan_tier.clone();
                                }
                                if (snap.account_key.is_empty() || snap.account_key == "default")
                                    && !prev.account_key.is_empty()
                                    && prev.account_key != "default"
                                {
                                    snap.account_key = prev.account_key.clone();
                                }
                                if snap.account_label.is_none() {
                                    snap.account_label = prev.account_label.clone();
                                }
                                if prev.captured_at_ms > 0 {
                                    snap.captured_at_ms = prev.captured_at_ms;
                                }
                            } else {
                                cache.snapshots.remove(slug);
                                continue;
                            }
                        }

                        cache.snapshots.insert(slug.to_owned(), snap.clone());
                        snapshots.push(snap);
                    } else {
                        cache.snapshots.remove(slug);
                    }
                } else if is_transient_failure {
                    // 限流或瞬时网络异常时保留上次有效快照，避免卡片抖动消失。
                    if let Some(prev) = cache
                        .snapshots
                        .get(slug)
                        .filter(|p| !p.buckets.is_empty())
                        .cloned()
                    {
                        let mut kept = prev;
                        kept.status = outcome.diagnostic.status;
                        kept.updated_at_ms = now_ms;
                        kept.error_reason = outcome
                            .diagnostic
                            .message
                            .clone()
                            .or_else(|| Some(String::from("接口暂不可用，沿用上次缓存")));
                        cache.snapshots.insert(slug.to_owned(), kept.clone());
                        snapshots.push(kept);
                    }
                } else {
                    // 已登出或关闭的代理立即清理旧缓存，确保主界面不再保留失效卡片。
                    cache.snapshots.remove(slug);
                    cache.consecutive_failures.remove(slug);
                    cache.backoff_until_ms.remove(slug);
                }
            }

            if filter.is_empty() {
                cache.diagnostics = diagnostics.clone();
            }
            Some(cache.clone())
        } else {
            None
        };

        if let Some(cache_snapshot) = cache_to_save {
            let path = self.cache_path.clone();
            if let Err(err) = save_disk_cache(&path, &cache_snapshot) {
                tracing::warn!(error = %err, "持久化订阅额度缓存失败");
            }
        }

        (snapshots, diagnostics)
    }

    /// 将采集结果组装为 `POST /api/v2/quotas/report` 标准请求体。
    pub fn build_report_request(
        &self,
        agent_filter: &str,
        mut snapshots: Vec<AgentQuotaSnapshot>,
        diagnostics: Vec<QuotaDiagnostic>,
        reported_at_ms: TimestampMs,
    ) -> QuotaReportRequest {
        let cfg = self.config_snapshot();
        let eff_reported_at = if reported_at_ms > 0 {
            reported_at_ms
        } else {
            now_timestamp_ms()
        };
        let machine_id = cfg.machine_id.trim().to_owned();
        let machine_name = cfg.machine_name.trim().to_owned();
        let platform = cfg.platform.trim().to_owned();

        for snap in &mut snapshots {
            if snap.machine_id.trim().is_empty() && !machine_id.is_empty() {
                snap.machine_id = machine_id.clone();
            }
            if snap.machine_name.is_none() && !machine_name.is_empty() {
                snap.machine_name = Some(machine_name.clone());
            }
            if snap.updated_at_ms <= 0 {
                snap.updated_at_ms = eff_reported_at;
            }
        }

        QuotaReportRequest {
            machine_id,
            machine_name,
            platform,
            reported_at_ms: eff_reported_at,
            full_snapshot: agent_filter.trim().is_empty(),
            snapshots,
            diagnostics,
        }
    }
}

pub fn load_disk_cache(path: &Path) -> Result<QuotaDiskCache, ProviderError> {
    let raw = fs::read(path).map_err(|source| ProviderError::Io {
        path: path.to_path_buf(),
        source,
    })?;
    let cache: QuotaDiskCache = serde_json::from_slice(&raw)?;
    Ok(cache)
}

pub fn save_disk_cache(path: &Path, cache: &QuotaDiskCache) -> Result<(), ProviderError> {
    if path.as_os_str().is_empty() {
        return Ok(());
    }
    if let Some(parent) = path.parent().filter(|p| !p.as_os_str().is_empty()) {
        fs::create_dir_all(parent).map_err(|source| ProviderError::Io {
            path: parent.to_path_buf(),
            source,
        })?;
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            if let Err(_err) = fs::set_permissions(parent, fs::Permissions::from_mode(0o700)) {
                // 个别挂载文件系统不支持目录 chmod 时放行
            }
        }
    }
    let mut encoded = serde_json::to_vec_pretty(cache)?;
    encoded.push(b'\n');
    write_atomic_mode(path, &encoded, 0o600)?;
    Ok(())
}

#[cfg(test)]
mod tests {
    use std::sync::atomic::{AtomicUsize, Ordering};
    use std::sync::Arc;
    use std::time::Duration;

    use core_types::quota::{AgentQuotaSnapshot, QuotaDiagnostic, QuotaStatus, QuotaWindowKind};

    use super::{load_disk_cache, QuotaSyncer};
    use crate::config::MonitorConfig;
    use crate::quota_common::{make_bucket_from_remaining, QuotaFetchEnv};
    use crate::quotas::EnvQuotaProbe;
    use crate::{BoxFuture, QuotaProbeOutcome};

    struct StubProbe {
        slug: &'static str,
        handler: Arc<dyn Fn(&QuotaFetchEnv) -> QuotaProbeOutcome + Send + Sync>,
    }

    impl EnvQuotaProbe for StubProbe {
        fn agent_slug(&self) -> &'static str {
            self.slug
        }

        fn fetch<'a>(&'a self, env: &'a QuotaFetchEnv) -> BoxFuture<'a, QuotaProbeOutcome> {
            let h = Arc::clone(&self.handler);
            Box::pin(async move { h(env) })
        }
    }

    fn make_ok_snap(slug: &str, key: &str, rem: f64, now_ms: i64) -> AgentQuotaSnapshot {
        AgentQuotaSnapshot {
            machine_id: String::new(),
            machine_name: None,
            machine_online: false,
            agent: slug.to_owned(),
            account_key: key.to_owned(),
            account_label: Some(String::from("al***@example.com")),
            plan_tier: Some(String::from("Pro")),
            source: String::from("api"),
            status: QuotaStatus::Ok,
            error_reason: None,
            buckets: vec![make_bucket_from_remaining(
                "g-5h",
                Some(String::from("Gemini")),
                "5h",
                QuotaWindowKind::FiveHours,
                300,
                rem,
                None,
                None,
            )],
            captured_at_ms: now_ms,
            updated_at_ms: now_ms,
        }
    }

    #[tokio::test]
    async fn syncer_filters_unauthenticated_respects_backoff_and_suppresses_empty_cards(
    ) -> Result<(), Box<dyn std::error::Error>> {
        let tmp = tempfile::tempdir()?;
        let cache_file = tmp.path().join("quota-cache.json");
        let cfg = MonitorConfig {
            machine_id: String::from("m1"),
            machine_name: String::from("Box"),
            platform: String::from("linux"),
            quota_state_file: cache_file.display().to_string(),
            quota_disabled_agents: vec![String::from("amp")],
            ..MonitorConfig::default()
        };

        let ag_calls = Arc::new(AtomicUsize::new(0));
        let ag_calls_cb = Arc::clone(&ag_calls);
        let codex_calls = Arc::new(AtomicUsize::new(0));
        let codex_calls_cb = Arc::clone(&codex_calls);

        let probes: Vec<Box<dyn EnvQuotaProbe>> = vec![
            Box::new(StubProbe {
                slug: "antigravity",
                handler: Arc::new(move |env| {
                    ag_calls_cb.fetch_add(1, Ordering::SeqCst);
                    QuotaProbeOutcome {
                        snapshot: Some(make_ok_snap(
                            "antigravity",
                            "email:1111222233334444",
                            90.0,
                            env.now_ms,
                        )),
                        diagnostic: QuotaDiagnostic {
                            agent: String::from("antigravity"),
                            installed: true,
                            logged_in: true,
                            disabled: false,
                            source: Some(String::from("cli")),
                            status: QuotaStatus::Ok,
                            message: None,
                        },
                        reportable: true,
                        retry_after: Some(Duration::from_secs(600)),
                    }
                }),
            }),
            Box::new(StubProbe {
                slug: "claude",
                handler: Arc::new(|_env| QuotaProbeOutcome {
                    snapshot: None,
                    diagnostic: QuotaDiagnostic {
                        agent: String::from("claude"),
                        installed: true,
                        logged_in: false,
                        disabled: false,
                        source: None,
                        status: QuotaStatus::NotLoggedIn,
                        message: None,
                    },
                    reportable: false,
                    retry_after: None,
                }),
            }),
            // 首次返回空桶 401（无历史桶）必须被抑制；第二轮先写入历史桶再降级则合并历史桶
            Box::new(StubProbe {
                slug: "codex",
                handler: Arc::new(move |env| {
                    let n = codex_calls_cb.fetch_add(1, Ordering::SeqCst);
                    if n == 0 {
                        QuotaProbeOutcome {
                            snapshot: Some(AgentQuotaSnapshot {
                                machine_id: String::new(),
                                machine_name: None,
                                machine_online: false,
                                agent: String::from("codex"),
                                account_key: String::from("default"),
                                account_label: None,
                                plan_tier: None,
                                source: String::from("oauth"),
                                status: QuotaStatus::AuthExpired,
                                error_reason: Some(String::from("expired")),
                                buckets: Vec::new(),
                                captured_at_ms: env.now_ms,
                                updated_at_ms: env.now_ms,
                            }),
                            diagnostic: QuotaDiagnostic {
                                agent: String::from("codex"),
                                installed: true,
                                logged_in: false,
                                disabled: false,
                                source: Some(String::from("oauth")),
                                status: QuotaStatus::AuthExpired,
                                message: Some(String::from("expired")),
                            },
                            reportable: true,
                            retry_after: None,
                        }
                    } else if n == 1 {
                        QuotaProbeOutcome {
                            snapshot: Some(make_ok_snap(
                                "codex",
                                "email:aaaa1111bbbb2222",
                                60.0,
                                env.now_ms,
                            )),
                            diagnostic: QuotaDiagnostic {
                                agent: String::from("codex"),
                                installed: true,
                                logged_in: true,
                                disabled: false,
                                source: Some(String::from("oauth")),
                                status: QuotaStatus::Ok,
                                message: None,
                            },
                            reportable: true,
                            retry_after: None,
                        }
                    } else {
                        QuotaProbeOutcome {
                            snapshot: Some(AgentQuotaSnapshot {
                                machine_id: String::new(),
                                machine_name: None,
                                machine_online: false,
                                agent: String::from("codex"),
                                account_key: String::from("default"),
                                account_label: None,
                                plan_tier: None,
                                source: String::from("oauth"),
                                status: QuotaStatus::RateLimited,
                                error_reason: Some(String::from("429")),
                                buckets: Vec::new(),
                                captured_at_ms: env.now_ms,
                                updated_at_ms: env.now_ms,
                            }),
                            diagnostic: QuotaDiagnostic {
                                agent: String::from("codex"),
                                installed: true,
                                logged_in: true,
                                disabled: false,
                                source: Some(String::from("oauth")),
                                status: QuotaStatus::RateLimited,
                                message: Some(String::from("429")),
                            },
                            reportable: true,
                            retry_after: None,
                        }
                    }
                }),
            }),
            Box::new(StubProbe {
                slug: "amp",
                handler: Arc::new(|_env| QuotaProbeOutcome {
                    snapshot: None,
                    diagnostic: QuotaDiagnostic {
                        agent: String::from("amp"),
                        installed: false,
                        logged_in: false,
                        disabled: false,
                        source: None,
                        status: QuotaStatus::NotInstalled,
                        message: None,
                    },
                    reportable: false,
                    retry_after: None,
                }),
            }),
        ];

        let syncer = QuotaSyncer::new(cfg, probes);
        let t0 = 1_796_565_600_000_i64;

        // 第 1 轮：仅 antigravity 上报，codex 首次空桶 401 被抑制，amp 禁用，claude 未登录
        let env1 = QuotaFetchEnv {
            now_ms: t0,
            ..QuotaFetchEnv::default()
        };
        let (snaps1, diags1) = syncer.collect(Some(env1), "", false).await;
        assert_eq!(snaps1.len(), 1);
        assert_eq!(snaps1.first().ok_or("missing snap0")?.agent, "antigravity");
        assert_eq!(diags1.len(), 4);
        assert!(diags1.get(3).ok_or("missing amp diag")?.disabled);
        assert_eq!(
            syncer.current_account_key("antigravity").as_deref(),
            Some("email:1111222233334444")
        );
        assert!(syncer.current_account_key("claude").is_none());

        let report = syncer.build_report_request("", snaps1, diags1, t0);
        assert!(report.full_snapshot);
        assert_eq!(report.machine_id, "m1");
        assert_eq!(report.snapshots.len(), 1);
        assert_eq!(report.diagnostics.len(), 4);

        // 验证 quota-cache.json 已原子落盘且保留 backoff_until_ms
        let persisted = load_disk_cache(&cache_file)?;
        assert!(persisted.backoff_until_ms.contains_key("antigravity"));
        assert!(!persisted.snapshots.contains_key("codex"));

        // 第 2 轮（退避期内 +2m，非强制）：antigravity 必须跳过探针复用缓存（calls 仍为 1）；codex 首次成功落盘
        let env2 = QuotaFetchEnv {
            now_ms: t0 + 120_000,
            ..QuotaFetchEnv::default()
        };
        let (snaps2, _) = syncer.collect(Some(env2), "", false).await;
        assert_eq!(ag_calls.load(Ordering::SeqCst), 1);
        assert_eq!(snaps2.len(), 2);
        assert_eq!(
            syncer.current_account_key("codex").as_deref(),
            Some("email:aaaa1111bbbb2222")
        );

        // 第 3 轮：codex 返回空桶 RateLimited，应合并第 2 轮的历史桶与账号信息而不丢失卡片
        let env3 = QuotaFetchEnv {
            now_ms: t0 + 240_000,
            ..QuotaFetchEnv::default()
        };
        let (snaps3, _) = syncer.collect(Some(env3), "codex", true).await;
        assert_eq!(snaps3.len(), 1);
        let merged = snaps3.first().ok_or("missing merged codex")?;
        assert_eq!(merged.status, QuotaStatus::RateLimited);
        assert_eq!(merged.buckets.len(), 1);
        assert_eq!(merged.account_key, "email:aaaa1111bbbb2222");
        assert_eq!(merged.plan_tier.as_deref(), Some("Pro"));
        assert_eq!(merged.captured_at_ms, t0 + 120_000);

        // 重启后从 quota-cache.json 恢复缓存，且 force=true 强制绕过退避期
        let reloaded = QuotaSyncer::new(
            MonitorConfig {
                quota_state_file: cache_file.display().to_string(),
                ..MonitorConfig::default()
            },
            vec![Box::new(StubProbe {
                slug: "antigravity",
                handler: Arc::new(|env| QuotaProbeOutcome {
                    snapshot: Some(make_ok_snap(
                        "antigravity",
                        "email:1111222233334444",
                        50.0,
                        env.now_ms,
                    )),
                    diagnostic: QuotaDiagnostic {
                        agent: String::from("antigravity"),
                        installed: true,
                        logged_in: true,
                        disabled: false,
                        source: Some(String::from("cli")),
                        status: QuotaStatus::Ok,
                        message: None,
                    },
                    reportable: true,
                    retry_after: None,
                }),
            })],
        );
        assert_eq!(
            reloaded.current_account_key("antigravity").as_deref(),
            Some("email:1111222233334444")
        );
        let env_force = QuotaFetchEnv {
            now_ms: t0 + 180_000,
            ..QuotaFetchEnv::default()
        };
        let (forced_snaps, _) = reloaded.collect(Some(env_force), "antigravity", true).await;
        assert_eq!(
            forced_snaps
                .first()
                .and_then(|s| s.buckets.first())
                .and_then(|b| b.remaining_pct),
            Some(50.0)
        );
        Ok(())
    }

    #[tokio::test]
    async fn syncer_bounds_parallelism_to_semaphore_4() -> Result<(), Box<dyn std::error::Error>> {
        struct SlowProbe {
            slug: &'static str,
            active: Arc<AtomicUsize>,
            peak: Arc<AtomicUsize>,
        }

        impl EnvQuotaProbe for SlowProbe {
            fn agent_slug(&self) -> &'static str {
                self.slug
            }

            fn fetch<'a>(&'a self, _env: &'a QuotaFetchEnv) -> BoxFuture<'a, QuotaProbeOutcome> {
                let active = Arc::clone(&self.active);
                let peak = Arc::clone(&self.peak);
                let slug = self.slug;
                Box::pin(async move {
                    let cur = active.fetch_add(1, Ordering::SeqCst) + 1;
                    peak.fetch_max(cur, Ordering::SeqCst);
                    tokio::time::sleep(Duration::from_millis(30)).await;
                    active.fetch_sub(1, Ordering::SeqCst);
                    QuotaProbeOutcome {
                        snapshot: None,
                        diagnostic: QuotaDiagnostic {
                            agent: slug.to_owned(),
                            installed: false,
                            logged_in: false,
                            disabled: false,
                            source: None,
                            status: QuotaStatus::NotInstalled,
                            message: None,
                        },
                        reportable: false,
                        retry_after: None,
                    }
                })
            }
        }

        let tmp = tempfile::tempdir()?;
        let active = Arc::new(AtomicUsize::new(0));
        let peak = Arc::new(AtomicUsize::new(0));
        let slugs = [
            "antigravity",
            "codex",
            "claude",
            "amp",
            "kiro",
            "grok",
            "copilot",
            "cline",
        ];
        let probes: Vec<Box<dyn EnvQuotaProbe>> = slugs
            .into_iter()
            .map(|slug| -> Box<dyn EnvQuotaProbe> {
                Box::new(SlowProbe {
                    slug,
                    active: Arc::clone(&active),
                    peak: Arc::clone(&peak),
                })
            })
            .collect();

        let syncer = QuotaSyncer::new(
            MonitorConfig {
                quota_state_file: tmp.path().join("q.json").display().to_string(),
                ..MonitorConfig::default()
            },
            probes,
        );
        let (_, diags) = syncer.collect(None, "", true).await;
        assert_eq!(diags.len(), 8);
        let observed_peak = peak.load(Ordering::SeqCst);
        assert!((2..=super::MAX_CONCURRENT_QUOTA_PROBES).contains(&observed_peak));
        Ok(())
    }

    #[tokio::test]
    async fn syncer_applies_exponential_backoff_and_keeps_last_good_on_transient_error(
    ) -> Result<(), Box<dyn std::error::Error>> {
        let tmp = tempfile::tempdir()?;
        let cache_file = tmp.path().join("quota-cache.json");
        let cfg = MonitorConfig {
            machine_id: String::from("m1"),
            machine_name: String::from("Box"),
            platform: String::from("linux"),
            quota_state_file: cache_file.display().to_string(),
            ..MonitorConfig::default()
        };

        let calls = Arc::new(AtomicUsize::new(0));
        let calls_cb = Arc::clone(&calls);
        let probes: Vec<Box<dyn EnvQuotaProbe>> = vec![Box::new(StubProbe {
            slug: "claude",
            handler: Arc::new(move |env| {
                let n = calls_cb.fetch_add(1, Ordering::SeqCst);
                if n == 0 || n == 3 {
                    QuotaProbeOutcome {
                        snapshot: Some(make_ok_snap(
                            "claude",
                            "email:cccc1111dddd2222",
                            75.0,
                            env.now_ms,
                        )),
                        diagnostic: QuotaDiagnostic {
                            agent: String::from("claude"),
                            installed: true,
                            logged_in: true,
                            disabled: false,
                            source: Some(String::from("oauth")),
                            status: QuotaStatus::Ok,
                            message: None,
                        },
                        reportable: true,
                        retry_after: None,
                    }
                } else if n == 1 {
                    // 瞬时网络异常（diag_only），应保留上次有效快照并进入 5m+ 退避
                    QuotaProbeOutcome {
                        snapshot: None,
                        diagnostic: QuotaDiagnostic {
                            agent: String::from("claude"),
                            installed: true,
                            logged_in: true,
                            disabled: false,
                            source: Some(String::from("oauth")),
                            status: QuotaStatus::Error,
                            message: Some(String::from("timeout")),
                        },
                        reportable: false,
                        retry_after: None,
                    }
                } else {
                    // 第 2 次失败（限流）：退避应升级到 15m+
                    QuotaProbeOutcome {
                        snapshot: None,
                        diagnostic: QuotaDiagnostic {
                            agent: String::from("claude"),
                            installed: true,
                            logged_in: true,
                            disabled: false,
                            source: Some(String::from("oauth")),
                            status: QuotaStatus::RateLimited,
                            message: Some(String::from("429")),
                        },
                        reportable: false,
                        retry_after: None,
                    }
                }
            }),
        })];

        let syncer = QuotaSyncer::new(cfg, probes);
        let t0 = 1_796_565_600_000_i64;

        // 1) 成功获取基线
        let (s0, _) = syncer
            .collect(
                Some(QuotaFetchEnv {
                    now_ms: t0,
                    ..QuotaFetchEnv::default()
                }),
                "claude",
                false,
            )
            .await;
        assert_eq!(s0.len(), 1);
        assert_eq!(s0[0].status, QuotaStatus::Ok);

        // 2) 瞬时网络失败：应保留上次快照，并进入 5m..=5m45s 退避
        let (s1, _) = syncer
            .collect(
                Some(QuotaFetchEnv {
                    now_ms: t0 + 60_000,
                    ..QuotaFetchEnv::default()
                }),
                "claude",
                false,
            )
            .await;
        assert_eq!(s1.len(), 1);
        assert_eq!(s1[0].status, QuotaStatus::Error);
        assert_eq!(s1[0].buckets.len(), 1);
        assert_eq!(s1[0].captured_at_ms, t0);
        let c1 = load_disk_cache(&cache_file)?;
        assert_eq!(c1.consecutive_failures.get("claude"), Some(&1));
        let wait1 = c1.backoff_until_ms["claude"] - (t0 + 60_000);
        assert!((300_000..=345_000).contains(&wait1), "wait1={wait1}");

        // 3) 退避期内再次调用不应触发探针，且不应清空退避窗口
        let (s_skip, d_skip) = syncer
            .collect(
                Some(QuotaFetchEnv {
                    now_ms: t0 + 120_000,
                    ..QuotaFetchEnv::default()
                }),
                "claude",
                false,
            )
            .await;
        assert_eq!(calls.load(Ordering::SeqCst), 2);
        assert_eq!(s_skip.len(), 1);
        assert!(d_skip[0]
            .message
            .as_deref()
            .unwrap_or("")
            .contains("限流退避期"));
        let c_skip = load_disk_cache(&cache_file)?;
        assert_eq!(c_skip.backoff_until_ms["claude"], c1.backoff_until_ms["claude"]);

        // 4) 强制重试遇到 429：连续失败变为 2，退避升级至 15m..=17m15s
        let t2 = t0 + 180_000;
        let _ = syncer
            .collect(
                Some(QuotaFetchEnv {
                    now_ms: t2,
                    ..QuotaFetchEnv::default()
                }),
                "claude",
                true,
            )
            .await;
        let c2 = load_disk_cache(&cache_file)?;
        assert_eq!(c2.consecutive_failures.get("claude"), Some(&2));
        let wait2 = c2.backoff_until_ms["claude"] - t2;
        assert!((900_000..=1_035_000).contains(&wait2), "wait2={wait2}");

        // 5) 恢复成功后清零失败计数与退避窗口
        let _ = syncer
            .collect(
                Some(QuotaFetchEnv {
                    now_ms: t2 + 60_000,
                    ..QuotaFetchEnv::default()
                }),
                "claude",
                true,
            )
            .await;
        let c3 = load_disk_cache(&cache_file)?;
        assert!(!c3.consecutive_failures.contains_key("claude"));
        assert!(!c3.backoff_until_ms.contains_key("claude"));
        Ok(())
    }

    #[test]
    fn backoff_duration_caps_and_respects_retry_after() {
        use super::{compute_backoff_duration_ms, BACKOFF_MAX_MS};
        let d_cap = compute_backoff_duration_ms("claude", 10, None, 1_000);
        assert!(d_cap >= BACKOFF_MAX_MS);
        assert!(d_cap <= (BACKOFF_MAX_MS * 115) / 100);

        let d_ra = compute_backoff_duration_ms("claude", 1, Some(Duration::from_secs(1800)), 1_000);
        assert!(d_ra >= 1_800_000);
        assert!(d_ra <= (1_800_000 * 115) / 100);
    }
}
