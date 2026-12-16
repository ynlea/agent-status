use std::collections::BTreeMap;
use std::fs;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::{Arc, Mutex, RwLock};
use std::time::{Duration, Instant};

use core_types::mcp::{
    McpCatalogToolItem, McpLifecycleState, McpManagedServiceStatus, McpShareScope, McpSleepPolicy,
    McpTransport, McpUpstreamHealth, McpUpstreamInstanceInfo, McpUpstreamRuntime,
    McpUpstreamStatus, MCP_DEFAULT_MANAGED_STOP_GRACE_SEC, MCP_SCOPE_GLOBAL,
};
use foldhash::{HashMap, HashMapExt};
use serde::{Deserialize, Serialize};
use tokio::sync::{Mutex as AsyncMutex, Semaphore};

use crate::effective::{
    catalog_fingerprint, resolve_upstream_runtime_fields, runtime_fingerprint, service_data_dir,
    EffectiveConfig, ResolvedUpstream, TemplateExpandContext,
};
use crate::memory::ProcessMemoryTracker;
use crate::naming::{is_project_tool_disabled, is_tool_allowed};
use crate::overrides::resolve_tool_override;
use crate::routing::UpstreamCatalog;
use crate::tokens::now_epoch_ms;
use crate::transport::{
    HttpClientConfig, ManagedProcessConfig, ManagedProcessUpstreamClient, ManagedUpstreamClient,
    ServiceLogStore, SseUpstreamClient, StdioClientConfig, StdioUpstreamClient,
    StreamableHttpUpstreamClient,
};
use crate::{BoxFuture, McpGatewayError};

const DEFAULT_AUTO_PROBE_WORKERS: usize = 3;
const DEFAULT_AUTO_PROBE_TIMEOUT_SEC: u64 = 20;
const MAX_AUTO_PROBE_RETRIES: usize = 2;
const PROBE_BACKOFFS_SEC: [u64; 2] = [5, 20];

/// 已连接上游客户端及其运行指纹。
pub type ConnectedUpstream = (Arc<dyn ManagedUpstreamClient>, String);

/// 上游客户端构造工厂接口，便于测试注入离线确定性上游实现。
pub trait UpstreamClientFactory: Send + Sync {
    fn connect<'a>(
        &'a self,
        cfg: &'a EffectiveConfig,
        ru: &'a ResolvedUpstream,
        project_id: &'a str,
        agent: &'a str,
        data_dir: &'a Path,
        logs: Arc<ServiceLogStore>,
    ) -> BoxFuture<'a, Result<ConnectedUpstream, McpGatewayError>>;
}

/// 生产默认多传输客户端工厂（`stdio` / `sse` / `streamable_http`），显式阻断 `docker` 托管运行时。
#[derive(Debug, Default)]
pub struct DefaultUpstreamClientFactory;

impl UpstreamClientFactory for DefaultUpstreamClientFactory {
    fn connect<'a>(
        &'a self,
        cfg: &'a EffectiveConfig,
        ru: &'a ResolvedUpstream,
        project_id: &'a str,
        agent: &'a str,
        data_dir: &'a Path,
        logs: Arc<ServiceLogStore>,
    ) -> BoxFuture<'a, Result<ConnectedUpstream, McpGatewayError>> {
        Box::pin(async move {
            let proj_root = cfg.project_root_for(project_id);
            let svc_dir = service_data_dir(data_dir, &ru.service_id);
            let svc_dir_str = svc_dir.to_string_lossy().into_owned();
            let ctx = TemplateExpandContext {
                secrets: &cfg.resolved_secrets,
                project_id,
                project_root: &proj_root,
                agent,
                service_data_dir: &svc_dir_str,
            };
            let fields = resolve_upstream_runtime_fields(&ru.def, &ctx);

            // 显式阻断 docker 托管命令，防止容器提权逃逸
            if let Some(ref c) = fields.command {
                let exe = Path::new(c.trim())
                    .file_name()
                    .and_then(|s| s.to_str())
                    .unwrap_or(c.trim())
                    .to_ascii_lowercase();
                if exe == "docker" || exe == "docker.exe" {
                    return Err(McpGatewayError::Upstream(String::from(
                        "docker runtime is explicitly blocked by security policy",
                    )));
                }
            }

            let fp = runtime_fingerprint(&ru.def, &fields, &cfg.proxy);
            let timeout = Duration::from_secs(u64::from(cfg.settings.call_idle_timeout_sec).max(30));
            let connect_timeout = Duration::from_secs(
                u64::from(ru.def.startup_timeout_sec).clamp(5, 45),
            );
            let stop_grace = Duration::from_secs(u64::from(
                ru.def
                    .managed
                    .as_ref()
                    .map(|m| m.stop_grace_sec)
                    .filter(|&s| s > 0)
                    .unwrap_or(MCP_DEFAULT_MANAGED_STOP_GRACE_SEC),
            ));

            let managed_enabled = ru.def.managed.as_ref().is_some_and(|m| m.enabled);
            let managed_start_timeout = Duration::from_secs(u64::from(
                ru.def
                    .managed
                    .as_ref()
                    .map(|m| m.start_timeout_sec)
                    .filter(|&s| s > 0)
                    .unwrap_or(20),
            ));

            let client: Arc<dyn ManagedUpstreamClient> = match ru.def.transport {
                McpTransport::Stdio => {
                    let command = fields.command.unwrap_or_default();
                    let stdio = StdioUpstreamClient::connect(StdioClientConfig {
                        service_id: ru.service_id.clone(),
                        command,
                        args: fields.args,
                        env: fields.env,
                        cwd: fields.cwd,
                        proxy: cfg.proxy.clone(),
                        stop_grace,
                        rpc_timeout: timeout,
                        logs: Some(logs),
                    })
                    .await?;
                    Arc::new(stdio)
                }
                McpTransport::Sse => {
                    let target_url = fields.url.unwrap_or_default();
                    let http_cfg = HttpClientConfig {
                        url: target_url.clone(),
                        headers: fields.headers,
                        proxy: cfg.proxy.clone(),
                        connect_timeout,
                        rpc_timeout: timeout,
                    };
                    if managed_enabled {
                        let m_cfg = ManagedProcessConfig {
                            service_id: ru.service_id.clone(),
                            command: fields.managed_command.unwrap_or_default(),
                            args: fields.managed_args,
                            env: fields.managed_env,
                            cwd: fields.managed_cwd,
                            proxy: cfg.proxy.clone(),
                            ready_url: fields.managed_ready_url,
                            fallback_target_url: Some(target_url),
                            start_timeout: managed_start_timeout,
                            stop_grace,
                            logs: Some(logs),
                        };
                        let wrapped = ManagedProcessUpstreamClient::spawn_and_connect(
                            m_cfg,
                            || async move {
                                let sse = SseUpstreamClient::connect(http_cfg).await?;
                                Ok(Arc::new(sse) as Arc<dyn ManagedUpstreamClient>)
                            },
                        )
                        .await?;
                        Arc::new(wrapped)
                    } else {
                        let sse = SseUpstreamClient::connect(http_cfg).await?;
                        Arc::new(sse)
                    }
                }
                McpTransport::StreamableHttp => {
                    let target_url = fields.url.unwrap_or_default();
                    let http_cfg = HttpClientConfig {
                        url: target_url.clone(),
                        headers: fields.headers,
                        proxy: cfg.proxy.clone(),
                        connect_timeout,
                        rpc_timeout: timeout,
                    };
                    if managed_enabled {
                        let m_cfg = ManagedProcessConfig {
                            service_id: ru.service_id.clone(),
                            command: fields.managed_command.unwrap_or_default(),
                            args: fields.managed_args,
                            env: fields.managed_env,
                            cwd: fields.managed_cwd,
                            proxy: cfg.proxy.clone(),
                            ready_url: fields.managed_ready_url,
                            fallback_target_url: Some(target_url),
                            start_timeout: managed_start_timeout,
                            stop_grace,
                            logs: Some(logs),
                        };
                        let wrapped = ManagedProcessUpstreamClient::spawn_and_connect(
                            m_cfg,
                            || async move {
                                let http = StreamableHttpUpstreamClient::connect(http_cfg).await?;
                                Ok(Arc::new(http) as Arc<dyn ManagedUpstreamClient>)
                            },
                        )
                        .await?;
                        Arc::new(wrapped)
                    } else {
                        let http = StreamableHttpUpstreamClient::connect(http_cfg).await?;
                        Arc::new(http)
                    }
                }
            };

            Ok((client, fp))
        })
    }
}

/// 3 级 `McpShareScope` 实例键：`global:<sid>` / `project:<pid>:<sid>` / `session:<sess_id>:<sid>`。
pub fn instance_pool_key(
    share_scope: McpShareScope,
    service_id: &str,
    project_id: &str,
    session_id: &str,
) -> String {
    match share_scope {
        McpShareScope::Global => format!("global:{service_id}"),
        McpShareScope::Project => {
            let pid = if project_id.is_empty() {
                MCP_SCOPE_GLOBAL
            } else {
                project_id
            };
            format!("project:{pid}:{service_id}")
        }
        McpShareScope::Session => {
            let sid = if session_id.is_empty() {
                "probe"
            } else {
                session_id
            };
            format!("session:{sid}:{service_id}")
        }
    }
}

pub struct PooledInstance {
    pub key: String,
    pub service_id: String,
    pub share_scope: McpShareScope,
    pub sleep_policy: McpSleepPolicy,
    pub idle_sleep_sec: u32,
    pub project_id: Option<String>,
    pub session_id: Option<String>,
    pub agent: String,
    pub transport: McpTransport,
    pub fingerprint: String,
    pub client: Arc<dyn ManagedUpstreamClient>,
    pub started_at_ms: i64,
    in_flight: AtomicUsize,
    last_active: Mutex<(i64, Instant)>,
}

impl PooledInstance {
    pub fn inc_in_flight(&self) {
        self.in_flight.fetch_add(1, Ordering::AcqRel);
        self.touch();
    }

    pub fn dec_in_flight(&self) {
        self.in_flight.fetch_sub(1, Ordering::AcqRel);
        self.touch();
    }

    pub fn in_flight(&self) -> usize {
        self.in_flight.load(Ordering::Acquire)
    }

    pub fn touch(&self) {
        if let Ok(mut g) = self.last_active.lock() {
            *g = (now_epoch_ms(), Instant::now());
        }
    }

    pub fn last_active_ms(&self) -> i64 {
        self.last_active
            .lock()
            .map(|g| g.0)
            .unwrap_or(self.started_at_ms)
    }

    pub fn idle_duration(&self) -> Duration {
        self.last_active
            .lock()
            .map(|g| Instant::now().saturating_duration_since(g.1))
            .unwrap_or_default()
    }
}

#[derive(Debug, Default, Serialize, Deserialize)]
struct CatalogCacheFile {
    catalogs: BTreeMap<String, UpstreamCatalog>,
}

/// 3 级 `McpShareScope` 连接池 + 持久化目录缓存 + 按需休眠回收器。
pub struct UpstreamPool {
    data_dir: PathBuf,
    factory: Arc<dyn UpstreamClientFactory>,
    logs: Arc<ServiceLogStore>,
    instances: RwLock<HashMap<String, Arc<PooledInstance>>>,
    singleflight: Mutex<HashMap<String, Arc<AsyncMutex<()>>>>,
    catalogs: RwLock<BTreeMap<String, UpstreamCatalog>>,
    last_errors: RwLock<HashMap<String, String>>,
    sleeping_services: RwLock<HashMap<String, bool>>,
    restart_counts: RwLock<HashMap<String, (u32, Instant)>>,
}

impl UpstreamPool {
    pub fn new(
        data_dir: PathBuf,
        factory: Arc<dyn UpstreamClientFactory>,
        logs: Arc<ServiceLogStore>,
    ) -> Self {
        let mut catalogs = BTreeMap::new();
        let cache_path = data_dir.join("catalog_cache.json");
        if let Ok(raw) = fs::read(&cache_path) {
            if let Ok(doc) = serde_json::from_slice::<CatalogCacheFile>(&raw) {
                catalogs = doc.catalogs;
            }
        }
        Self {
            data_dir,
            factory,
            logs,
            instances: RwLock::new(HashMap::with_capacity(16)),
            singleflight: Mutex::new(HashMap::with_capacity(16)),
            catalogs: RwLock::new(catalogs),
            last_errors: RwLock::new(HashMap::with_capacity(16)),
            sleeping_services: RwLock::new(HashMap::with_capacity(16)),
            restart_counts: RwLock::new(HashMap::with_capacity(16)),
        }
    }

    pub fn catalog_snapshot(&self) -> BTreeMap<String, UpstreamCatalog> {
        self.catalogs
            .read()
            .map(|g| g.clone())
            .unwrap_or_default()
    }

    pub fn seed_catalog(&self, catalog: UpstreamCatalog) {
        if let Ok(mut g) = self.catalogs.write() {
            g.insert(catalog.service_id.clone(), catalog);
        }
    }

    pub fn has_fresh_catalog(&self, service_id: &str, fingerprint: &str) -> bool {
        self.catalogs
            .read()
            .ok()
            .and_then(|g| g.get(service_id).map(|c| c.fingerprint == fingerprint))
            .unwrap_or(false)
    }

    pub fn persist_catalog_cache(&self) -> Result<(), McpGatewayError> {
        let snapshot = self.catalog_snapshot();
        let doc = CatalogCacheFile { catalogs: snapshot };
        let encoded = serde_json::to_vec_pretty(&doc).map_err(|err| {
            McpGatewayError::ClientConfig(format!("serialize catalog cache: {err}"))
        })?;
        let path = self.data_dir.join("catalog_cache.json");
        sys::fs_atomic::write_atomic_mode(&path, &encoded, 0o600)?;
        Ok(())
    }

    fn key_lock(&self, key: &str) -> Arc<AsyncMutex<()>> {
        if let Ok(mut guard) = self.singleflight.lock() {
            return Arc::clone(
                guard
                    .entry(key.to_owned())
                    .or_insert_with(|| Arc::new(AsyncMutex::new(()))),
            );
        }
        Arc::new(AsyncMutex::new(()))
    }

    /// 获取或按需拉起匹配 3 级共享域与运行指纹的上游实例（同键并发请求经 singleflight 串行化）。
    pub async fn acquire_instance(
        &self,
        cfg: &EffectiveConfig,
        ru: &ResolvedUpstream,
        project_id: &str,
        session_id: &str,
        agent: &str,
    ) -> Result<Arc<PooledInstance>, McpGatewayError> {
        let share_scope = ru.def.effective_share_scope();
        let key = instance_pool_key(share_scope, &ru.service_id, project_id, session_id);

        if let Some(existing) = self.get_live_instance(&key) {
            existing.touch();
            return Ok(existing);
        }

        let lock = self.key_lock(&key);
        let _sf_guard = lock.lock().await;

        if let Some(existing) = self.get_live_instance(&key) {
            existing.touch();
            return Ok(existing);
        }

        let had_closed_prior = self
            .instances
            .read()
            .ok()
            .and_then(|g| g.get(&key).map(|i| i.client.is_closed()))
            .unwrap_or(false);
        if had_closed_prior {
            if let Some(ref m) = ru.def.managed {
                if m.enabled && m.auto_restart == Some(false) {
                    return Err(McpGatewayError::Upstream(format!(
                        "managed service {} exited and auto_restart is disabled",
                        ru.service_id
                    )));
                }
                if m.enabled && m.max_restarts > 0 {
                    if let Ok(mut rg) = self.restart_counts.write() {
                        let now = Instant::now();
                        let entry = rg.entry(ru.service_id.clone()).or_insert((0, now));
                        if now.saturating_duration_since(entry.1) >= Duration::from_secs(300) {
                            *entry = (0, now);
                        }
                        if entry.0 >= m.max_restarts {
                            return Err(McpGatewayError::Upstream(format!(
                                "managed service {} exceeded max_restarts ({})",
                                ru.service_id, m.max_restarts
                            )));
                        }
                        entry.0 += 1;
                        entry.1 = now;
                    }
                }
            }
        }

        let connect_res = self
            .factory
            .connect(
                cfg,
                ru,
                project_id,
                agent,
                &self.data_dir,
                Arc::clone(&self.logs),
            )
            .await;

        let (client, fp) = match connect_res {
            Ok(pair) => {
                if let Ok(mut eg) = self.last_errors.write() {
                    eg.remove(&ru.service_id);
                }
                if let Ok(mut sg) = self.sleeping_services.write() {
                    sg.insert(ru.service_id.clone(), false);
                }
                pair
            }
            Err(err) => {
                if let Ok(mut eg) = self.last_errors.write() {
                    eg.insert(ru.service_id.clone(), err.to_string());
                }
                return Err(err);
            }
        };

        let now_ms = now_epoch_ms();
        let inst = Arc::new(PooledInstance {
            key: key.clone(),
            service_id: ru.service_id.clone(),
            share_scope,
            sleep_policy: ru.def.sleep_policy,
            idle_sleep_sec: ru.def.effective_idle_sleep_sec(),
            project_id: (!project_id.is_empty()).then(|| project_id.to_owned()),
            session_id: (!session_id.is_empty()).then(|| session_id.to_owned()),
            agent: agent.to_owned(),
            transport: ru.def.transport,
            fingerprint: fp,
            client,
            started_at_ms: now_ms,
            in_flight: AtomicUsize::new(0),
            last_active: Mutex::new((now_ms, Instant::now())),
        });

        let old = self
            .instances
            .write()
            .ok()
            .and_then(|mut g| g.insert(key, Arc::clone(&inst)));
        if let Some(prev) = old {
            if let Err(_err) = prev.client.shutdown().await {
                // 旧实例已关闭或正在退出
            }
        }
        Ok(inst)
    }

    fn get_live_instance(&self, key: &str) -> Option<Arc<PooledInstance>> {
        self.instances
            .read()
            .ok()
            .and_then(|g| g.get(key).cloned())
            .filter(|inst| !inst.client.is_closed())
    }

    /// 探测指定上游并更新目录缓存；`on_demand` 策略由调用方（如 `ProbeScheduler`）决定是否立即休眠。
    pub async fn refresh_catalog(
        &self,
        cfg: &EffectiveConfig,
        ru: &ResolvedUpstream,
    ) -> Result<UpstreamCatalog, McpGatewayError> {
        let proj_id = if ru.scope == MCP_SCOPE_GLOBAL {
            ""
        } else {
            ru.scope.as_str()
        };
        let fp = catalog_fingerprint(&ru.def, &cfg.project_root_for(proj_id));
        let inst = self
            .acquire_instance(cfg, ru, proj_id, "probe", "probe")
            .await?;
        inst.inc_in_flight();
        let res = inst.client.fetch_catalog(&ru.service_id, &fp).await;
        inst.dec_in_flight();
        match res {
            Ok(cat) => {
                if let Ok(mut cg) = self.catalogs.write() {
                    cg.insert(ru.service_id.clone(), cat.clone());
                }
                if let Ok(mut eg) = self.last_errors.write() {
                    eg.remove(&ru.service_id);
                }
                Ok(cat)
            }
            Err(err) => {
                if let Ok(mut eg) = self.last_errors.write() {
                    eg.insert(ru.service_id.clone(), err.to_string());
                }
                Err(err)
            }
        }
    }

    pub async fn sleep_service(&self, service_id: &str) -> usize {
        let to_stop: Vec<Arc<PooledInstance>> = self
            .instances
            .write()
            .map(|mut g| {
                let keys: Vec<String> = g
                    .iter()
                    .filter(|(_, inst)| inst.service_id == service_id && inst.in_flight() == 0)
                    .map(|(k, _)| k.clone())
                    .collect();
                keys.into_iter().filter_map(|k| g.remove(&k)).collect()
            })
            .unwrap_or_default();

        let count = to_stop.len();
        for inst in to_stop {
            if let Err(_err) = inst.client.shutdown().await {
                // 上游休眠关闭异常记录即可，不阻断整体休眠流程
            }
        }
        if count > 0 {
            if let Ok(mut sg) = self.sleeping_services.write() {
                sg.insert(service_id.to_owned(), true);
            }
        }
        count
    }

    /// 休眠所有运行实例（`include_always_on == false` 时保留 `AlwaysOn` 服务常驻）。
    pub async fn sleep_all(&self, include_always_on: bool) -> usize {
        let to_stop: Vec<Arc<PooledInstance>> = self
            .instances
            .write()
            .map(|mut g| {
                let keys: Vec<String> = g
                    .iter()
                    .filter(|(_, inst)| {
                        inst.in_flight() == 0
                            && (include_always_on || inst.sleep_policy != McpSleepPolicy::AlwaysOn)
                    })
                    .map(|(k, _)| k.clone())
                    .collect();
                keys.into_iter().filter_map(|k| g.remove(&k)).collect()
            })
            .unwrap_or_default();

        let count = to_stop.len();
        for inst in to_stop {
            let sid = inst.service_id.clone();
            if let Err(_err) = inst.client.shutdown().await {
                // 忽略单实例退出错误以继续回收其他实例
            }
            if let Ok(mut sg) = self.sleeping_services.write() {
                sg.insert(sid, true);
            }
        }
        count
    }

    /// 按空闲时间回收 `OnDemand` 实例，降低闲置进程内存占用；支持使用全局 `default_idle_stop_sec` 作为兜底阈值。
    pub async fn reap_idle_instances_with_default(&self, default_idle_stop_sec: u64) -> usize {
        let to_stop: Vec<Arc<PooledInstance>> = self
            .instances
            .write()
            .map(|mut g| {
                let keys: Vec<String> = g
                    .iter()
                    .filter(|(_, inst)| {
                        let threshold_sec = if inst.idle_sleep_sec > 0 {
                            u64::from(inst.idle_sleep_sec)
                        } else if default_idle_stop_sec > 0 {
                            default_idle_stop_sec
                        } else {
                            600
                        };
                        inst.sleep_policy == McpSleepPolicy::OnDemand
                            && inst.in_flight() == 0
                            && inst.idle_duration() >= Duration::from_secs(threshold_sec.max(1))
                    })
                    .map(|(k, _)| k.clone())
                    .collect();
                keys.into_iter().filter_map(|k| g.remove(&k)).collect()
            })
            .unwrap_or_default();

        let count = to_stop.len();
        for inst in to_stop {
            let sid = inst.service_id.clone();
            if let Err(_err) = inst.client.shutdown().await {
                // 回收空闲实例失败不影响其余服务
            }
            if let Ok(mut sg) = self.sleeping_services.write() {
                sg.insert(sid, true);
            }
        }
        count
    }

    pub async fn reap_idle_instances(&self) -> usize {
        self.reap_idle_instances_with_default(0).await
    }

    pub async fn close_session_instances(&self, session_id: &str) -> usize {
        let to_stop: Vec<Arc<PooledInstance>> = self
            .instances
            .write()
            .map(|mut g| {
                let keys: Vec<String> = g
                    .iter()
                    .filter(|(_, inst)| {
                        inst.share_scope == McpShareScope::Session
                            && inst.session_id.as_deref() == Some(session_id)
                    })
                    .map(|(k, _)| k.clone())
                    .collect();
                keys.into_iter().filter_map(|k| g.remove(&k)).collect()
            })
            .unwrap_or_default();
        let count = to_stop.len();
        for inst in to_stop {
            if let Err(_err) = inst.client.shutdown().await {
                // 会话级实例清理忽略退出错误
            }
        }
        count
    }

    /// 配置热更新时清理已删除、已禁用或运行指纹发生漂移的运行实例。
    pub async fn reconcile_config(&self, cfg: &EffectiveConfig) -> usize {
        let to_stop: Vec<Arc<PooledInstance>> = self
            .instances
            .write()
            .map(|mut g| {
                let mut remove_keys = Vec::new();
                for (k, inst) in g.iter() {
                    let Some(ru) = cfg.upstreams.get(&inst.service_id) else {
                        remove_keys.push(k.clone());
                        continue;
                    };
                    if !ru.def.enabled {
                        remove_keys.push(k.clone());
                        continue;
                    }
                    let proj = inst.project_id.as_deref().unwrap_or("");
                    let proj_root = cfg.project_root_for(proj);
                    let svc_dir = service_data_dir(&self.data_dir, &ru.service_id);
                    let svc_dir_str = svc_dir.to_string_lossy().into_owned();
                    let ctx = TemplateExpandContext {
                        secrets: &cfg.resolved_secrets,
                        project_id: proj,
                        project_root: &proj_root,
                        agent: inst.agent.as_str(),
                        service_data_dir: &svc_dir_str,
                    };
                    let fields = resolve_upstream_runtime_fields(&ru.def, &ctx);
                    let want_fp = runtime_fingerprint(&ru.def, &fields, &cfg.proxy);
                    if want_fp != inst.fingerprint {
                        remove_keys.push(k.clone());
                    }
                }
                remove_keys
                    .into_iter()
                    .filter_map(|k| g.remove(&k))
                    .collect()
            })
            .unwrap_or_default();

        let count = to_stop.len();
        for inst in to_stop {
            if let Err(_err) = inst.client.shutdown().await {
                // 漂移实例退出错误不影响热更新
            }
        }
        count
    }

    pub fn running_instance_count(&self, service_id: &str) -> usize {
        self.instances
            .read()
            .map(|g| {
                g.values()
                    .filter(|inst| inst.service_id == service_id && !inst.client.is_closed())
                    .count()
            })
            .unwrap_or(0)
    }

    pub fn runtime_statuses(
        &self,
        cfg: &EffectiveConfig,
        memory: &ProcessMemoryTracker,
    ) -> (Vec<McpUpstreamRuntime>, i64) {
        let instances_snap: Vec<Arc<PooledInstance>> = self
            .instances
            .read()
            .map(|g| g.values().cloned().collect())
            .unwrap_or_default();
        let root_pids: Vec<u32> = instances_snap
            .iter()
            .filter_map(|inst| inst.client.pid())
            .collect();
        let (total_mem, per_pid_mem) = memory.measure_trees(&root_pids);

        let catalogs = self.catalog_snapshot();
        let errors = self
            .last_errors
            .read()
            .map(|g| g.clone())
            .unwrap_or_default();
        let sleeping = self
            .sleeping_services
            .read()
            .map(|g| g.clone())
            .unwrap_or_default();
        let restarts = self
            .restart_counts
            .read()
            .map(|g| {
                g.iter()
                    .map(|(k, (c, _))| (k.clone(), *c))
                    .collect::<HashMap<_, _>>()
            })
            .unwrap_or_default();

        let mut out = Vec::with_capacity(cfg.upstreams.len());
        for (sid, ru) in &cfg.upstreams {
            let svc_instances: Vec<&Arc<PooledInstance>> = instances_snap
                .iter()
                .filter(|inst| inst.service_id == *sid && !inst.client.is_closed())
                .collect();
            let mut inst_infos = Vec::with_capacity(svc_instances.len());
            let mut svc_mem = 0_i64;
            let mut latest_active: Option<i64> = None;
            let mut first_pid: Option<u32> = None;
            let mut first_started: Option<i64> = None;

            for inst in &svc_instances {
                let pid = inst.client.pid();
                let mem = pid
                    .and_then(|p| per_pid_mem.get(&p).copied())
                    .unwrap_or(0);
                svc_mem = svc_mem.saturating_add(mem);
                if first_pid.is_none() {
                    first_pid = pid;
                }
                if first_started.is_none() {
                    first_started = Some(inst.started_at_ms);
                }
                let act = inst.last_active_ms();
                latest_active = Some(latest_active.map_or(act, |prev| prev.max(act)));
                inst_infos.push(McpUpstreamInstanceInfo {
                    key: inst.key.clone(),
                    share_scope: inst.share_scope,
                    project_id: inst.project_id.clone(),
                    session_id: inst.session_id.clone(),
                    transport: inst.transport,
                    pid,
                    memory_bytes: mem,
                    in_flight_calls: inst.in_flight(),
                    started_at_ms: Some(inst.started_at_ms),
                    last_active_at_ms: Some(act),
                });
            }

            let cat = catalogs.get(sid);
            let mut tool_items: Vec<McpCatalogToolItem> = Vec::new();
            let mut exposed_tools = 0_usize;
            let mut estimated_tokens = 0_usize;
            let mut original_estimated_tokens = 0_usize;

            if let Some(c) = cat {
                for ct in &c.tools {
                    let allowed = is_tool_allowed(&ru.def.tools, &ct.name);
                    let ov = resolve_tool_override(
                        sid,
                        &ru.scope,
                        &ru.def.id,
                        &ct.name,
                        ct.description.as_deref(),
                        "",
                        cfg.settings.tool_name_budget,
                        &cfg.tool_overrides,
                        ct.input_schema.as_ref(),
                    );
                    let proj = cfg.projects.get(&ru.scope);
                    let project_disabled = is_project_tool_disabled(
                        proj,
                        &ru.scope,
                        &ru.def.id,
                        &ct.name,
                        &ov.exposed_name,
                        &ov.effective_name,
                    );
                    let effective_allowed = allowed && !project_disabled;
                    if effective_allowed {
                        exposed_tools += 1;
                        estimated_tokens += ov.estimated_tokens;
                        original_estimated_tokens += ov.original_estimated_tokens;
                    }
                    tool_items.push(McpCatalogToolItem {
                        original_name: ct.name.clone(),
                        exposed_name: ov.exposed_name,
                        effective_name: ov.effective_name,
                        alias_suffix: ov.alias_suffix,
                        description: ct.description.clone(),
                        effective_description: ov.effective_description,
                        override_source: ov.override_source,
                        alias_source: ov.alias_source,
                        description_source: ov.description_source,
                        estimated_tokens: ov.estimated_tokens,
                        original_estimated_tokens: ov.original_estimated_tokens,
                        input_schema: ct.input_schema.clone(),
                        allowed: effective_allowed,
                        project_disabled,
                    });
                }
            }

            let last_error = errors.get(sid).cloned();
            let is_sleeping = sleeping.get(sid).copied().unwrap_or(false);
            let status = if !ru.def.enabled {
                McpUpstreamStatus::Disabled
            } else if !svc_instances.is_empty() {
                McpUpstreamStatus::Running
            } else if last_error.is_some() {
                McpUpstreamStatus::Failed
            } else if cat.is_some() {
                if is_sleeping {
                    McpUpstreamStatus::Sleeping
                } else {
                    McpUpstreamStatus::Ready
                }
            } else {
                McpUpstreamStatus::Unprobed
            };

            let lifecycle_state = match status {
                McpUpstreamStatus::Running => McpLifecycleState::Running,
                McpUpstreamStatus::Sleeping | McpUpstreamStatus::Ready => {
                    McpLifecycleState::Sleeping
                }
                McpUpstreamStatus::Failed => McpLifecycleState::Failed,
                _ => McpLifecycleState::Stopped,
            };

            out.push(McpUpstreamRuntime {
                service_id: sid.clone(),
                scope: ru.scope.clone(),
                upstream_id: ru.def.id.clone(),
                title: ru.def.title.clone(),
                transport: ru.def.transport,
                share_scope: ru.def.effective_share_scope(),
                enabled: ru.def.enabled,
                managed: ru.def.managed.as_ref().is_some_and(|m| m.enabled),
                local_only: ru.local_only,
                status,
                health: McpUpstreamHealth::from(status),
                lifecycle: McpManagedServiceStatus {
                    state: lifecycle_state,
                    managed: ru.def.managed.as_ref().is_some_and(|m| m.enabled),
                    runtime: ru.def.managed.as_ref().map(|m| m.runtime),
                    sleep_policy: Some(ru.def.sleep_policy),
                    idle_sleep_sec: ru.def.effective_idle_sleep_sec(),
                    pid: first_pid,
                    memory_bytes: svc_mem,
                    last_active_at_ms: latest_active,
                    started_at_ms: first_started,
                    restart_count: restarts.get(sid).copied().unwrap_or(0),
                    last_error: last_error.clone(),
                },
                exposed_tools,
                total_tools: tool_items.len(),
                estimated_tokens,
                original_estimated_tokens,
                running_instances: svc_instances.len(),
                memory_bytes: svc_mem,
                catalog_fetched_at_ms: cat.map(|c| c.fetched_at_ms),
                instructions: cat.and_then(|c| c.instructions.clone()),
                last_error,
                instances: inst_infos,
                tools: tool_items,
            });
        }

        (out, total_mem)
    }
}

#[derive(Debug, Clone)]
struct ProbeFailureState {
    fingerprint: String,
    attempts: usize,
    next_retry: Instant,
}

/// 并发受限的后台自动探测调度器：探测完毕后立即休眠 `on_demand` 服务实现“目录就绪、平时零常驻”。
pub struct ProbeScheduler {
    pool: Arc<UpstreamPool>,
    sem: Arc<Semaphore>,
    failures: Mutex<HashMap<String, ProbeFailureState>>,
}

impl ProbeScheduler {
    pub fn new(pool: Arc<UpstreamPool>) -> Self {
        Self {
            pool,
            sem: Arc::new(Semaphore::new(DEFAULT_AUTO_PROBE_WORKERS)),
            failures: Mutex::new(HashMap::with_capacity(16)),
        }
    }

    /// 探测当前配置中所有缺少匹配目录缓存的已启用上游，并在探测成功后立即休眠 `OnDemand` 实例。
    pub async fn probe_missing(&self, cfg: &EffectiveConfig) -> usize {
        if !cfg.enabled {
            return 0;
        }
        let now = Instant::now();
        let mut jobs: Vec<(ResolvedUpstream, String)> = Vec::new();

        for (sid, ru) in &cfg.upstreams {
            if !ru.def.enabled {
                continue;
            }
            let proj = if ru.scope == MCP_SCOPE_GLOBAL {
                ""
            } else {
                ru.scope.as_str()
            };
            let fp = catalog_fingerprint(&ru.def, &cfg.project_root_for(proj));
            if self.pool.has_fresh_catalog(sid, &fp) {
                if let Ok(mut fg) = self.failures.lock() {
                    fg.remove(sid);
                }
                continue;
            }
            if let Ok(fg) = self.failures.lock() {
                if let Some(fail) = fg.get(sid) {
                    if fail.fingerprint == fp
                        && (fail.attempts >= MAX_AUTO_PROBE_RETRIES || now < fail.next_retry)
                    {
                        continue;
                    }
                }
            }
            jobs.push((ru.clone(), fp));
        }

        let mut probed = 0_usize;
        for (ru, fp) in jobs {
            let Ok(_permit) = self.sem.acquire().await else {
                break;
            };
            let timeout_sec = if ru.def.startup_timeout_sec > 0 {
                u64::from(ru.def.startup_timeout_sec).clamp(5, 45)
            } else {
                DEFAULT_AUTO_PROBE_TIMEOUT_SEC
            };
            let probe_res = tokio::time::timeout(
                Duration::from_secs(timeout_sec),
                self.pool.refresh_catalog(cfg, &ru),
            )
            .await;

            match probe_res {
                Ok(Ok(_cat)) => {
                    probed += 1;
                    if let Ok(mut fg) = self.failures.lock() {
                        fg.remove(&ru.service_id);
                    }
                    // 探测完成后立即休眠按需服务，保持平时零常驻 RSS。
                    if ru.def.sleep_policy == McpSleepPolicy::OnDemand {
                        let _ = self.pool.sleep_service(&ru.service_id).await;
                    }
                    if let Err(_err) = self.pool.persist_catalog_cache() {
                        // 目录缓存落盘失败不影响内存视图继续服务
                    }
                }
                Ok(Err(_)) | Err(_) => {
                    if let Ok(mut fg) = self.failures.lock() {
                        let entry = fg
                            .entry(ru.service_id.clone())
                            .or_insert_with(|| ProbeFailureState {
                                fingerprint: fp.clone(),
                                attempts: 0,
                                next_retry: now,
                            });
                        if entry.fingerprint != fp {
                            entry.fingerprint = fp;
                            entry.attempts = 0;
                        }
                        let backoff_idx = entry.attempts.min(PROBE_BACKOFFS_SEC.len() - 1);
                        let backoff = PROBE_BACKOFFS_SEC.get(backoff_idx).copied().unwrap_or(20);
                        entry.attempts += 1;
                        entry.next_retry = Instant::now() + Duration::from_secs(backoff);
                    }
                }
            }
        }
        probed
    }
}
