use std::collections::BTreeMap;
use std::net::IpAddr;
use std::path::{Path, PathBuf};

use core_types::mcp::{
    format_mcp_service_id, McpConfigSyncEnvelope, McpDeviceOverride, McpEntryToken,
    McpGatewaySettings, McpManagedProcessConfig, McpProject, McpProxyConfig, McpProxyMode,
    McpToolOverride, McpUpstreamOverride, McpUpstreamTemplate, MCP_DEFAULT_LISTEN_HOST,
    MCP_DEFAULT_SERVER_KEY, MCP_SCOPE_GLOBAL,
};
use foldhash::{HashMap, HashMapExt};
use sha2::{Digest, Sha256};

use crate::routing::resolve_visible_upstreams;
use crate::session_linker::{is_sub_path_normalized, normalize_fs_path_for_match};
use crate::tokens::{compile_entry_tokens, CompiledEntryToken};

/// 经模板层、单机覆写层和设备本地服务合并后的有效上游定义。
#[derive(Debug, Clone)]
pub struct ResolvedUpstream {
    pub service_id: String,
    pub scope: String,
    pub local_only: bool,
    pub def: McpUpstreamTemplate,
}

#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct ResolvedProxy {
    pub mode: McpProxyMode,
    pub url: Option<String>,
    pub no_proxy: Option<String>,
}

/// 监测端本机由 `McpConfigSyncEnvelope` 解析生成的不可变配置快照。
#[derive(Debug, Clone)]
pub struct EffectiveConfig {
    pub version: i64,
    pub config_hash: String,
    pub machine_id: String,
    pub generated_at_ms: i64,
    pub settings: McpGatewaySettings,
    pub device_override: McpDeviceOverride,
    pub enabled: bool,
    pub listen_host: String,
    pub listen_port: u16,
    pub listen_addr: String,
    pub endpoint_url: String,
    pub server_key: String,
    pub proxy: ResolvedProxy,
    pub projects: BTreeMap<String, McpProject>,
    pub project_ids: Vec<String>,
    pub project_roots: BTreeMap<String, String>,
    pub upstreams: BTreeMap<String, ResolvedUpstream>,
    pub global_upstreams: BTreeMap<String, ResolvedUpstream>,
    pub project_upstreams: BTreeMap<String, BTreeMap<String, ResolvedUpstream>>,
    pub entry_tokens: Vec<CompiledEntryToken>,
    pub tool_overrides: Vec<McpToolOverride>,
    pub resolved_secrets: BTreeMap<String, String>,
    pub known_secrets: Vec<String>,
}

impl EffectiveConfig {
    pub fn has_project(&self, project_id: &str) -> bool {
        !project_id.is_empty() && self.projects.contains_key(project_id)
    }

    pub fn find_project_case_insensitive(&self, raw: &str) -> Option<&McpProject> {
        let target = raw.trim();
        if target.is_empty() {
            return None;
        }
        if let Some(proj) = self.projects.get(target) {
            return Some(proj);
        }
        for pid in &self.project_ids {
            if pid.eq_ignore_ascii_case(target) {
                return self.projects.get(pid);
            }
        }
        None
    }

    pub fn project_root_for(&self, project_id: &str) -> String {
        if project_id.is_empty() {
            return String::new();
        }
        self.project_roots
            .get(project_id)
            .map(|s| s.trim().to_owned())
            .unwrap_or_default()
    }

    /// 按最长目录前缀匹配本机绝对路径所属的已注册项目；若同一最长前缀命中多个项目则保守返回 `None`。
    pub fn match_project_by_path(
        &self,
        raw_path: &str,
        visibility_agent: &str,
        only_eligible: bool,
    ) -> Option<String> {
        if self.project_roots.is_empty() {
            return None;
        }
        let norm_path = normalize_fs_path_for_match(raw_path)?;
        let mut best_len = 0_usize;
        let mut best_ids: Vec<&str> = Vec::new();

        for pid in &self.project_ids {
            let root_raw = self.project_root_for(pid);
            let Some(root) = normalize_fs_path_for_match(&root_raw) else {
                continue;
            };
            if norm_path != root && !is_sub_path_normalized(&norm_path, &root) {
                continue;
            }
            if only_eligible
                && resolve_visible_upstreams(self, false, pid, visibility_agent).is_empty()
            {
                continue;
            }
            let root_len = root.len();
            if root_len > best_len {
                best_len = root_len;
                best_ids.clear();
                best_ids.push(pid.as_str());
            } else if root_len == best_len {
                best_ids.push(pid.as_str());
            }
        }
        if best_ids.len() == 1 {
            best_ids.first().map(|s| (*s).to_owned())
        } else {
            None
        }
    }

    pub fn match_project_by_paths(
        &self,
        raw_paths: &[String],
        visibility_agent: &str,
        only_eligible: bool,
    ) -> Option<String> {
        let mut matched: Option<String> = None;
        for path in raw_paths {
            let Some(pid) = self.match_project_by_path(path, visibility_agent, only_eligible)
            else {
                continue;
            };
            match &matched {
                None => matched = Some(pid),
                Some(prev) if prev != &pid => return None,
                Some(_) => {}
            }
        }
        matched
    }
}

pub fn normalize_settings(input: &McpGatewaySettings) -> McpGatewaySettings {
    let def = McpGatewaySettings::default();
    let mut s = input.clone();
    if s.default_server_key.trim().is_empty() {
        s.default_server_key = def.default_server_key;
    }
    if s.default_listen_port < 1024 {
        s.default_listen_port = def.default_listen_port;
    }
    if !(16..=64).contains(&s.tool_name_budget) {
        s.tool_name_budget = def.tool_name_budget;
    }
    if !(1..=1440).contains(&s.idle_stop_minutes) {
        s.idle_stop_minutes = def.idle_stop_minutes;
    }
    if !(1..=1440).contains(&s.session_idle_minutes) {
        s.session_idle_minutes = def.session_idle_minutes;
    }
    if !(30..=3600).contains(&s.call_idle_timeout_sec) {
        s.call_idle_timeout_sec = def.call_idle_timeout_sec;
    }
    if !(1..=3650).contains(&s.call_log_retention_days) {
        s.call_log_retention_days = def.call_log_retention_days;
    }
    if !(1..=60).contains(&s.drain_timeout_sec) {
        s.drain_timeout_sec = def.drain_timeout_sec;
    }
    s
}

/// 严格限制网关仅绑定本机回环地址（`127.0.0.1` / `::1`），非回环一律回落 `127.0.0.1`。
pub fn normalize_loopback_host(raw: Option<&str>) -> String {
    let Some(h) = raw.map(str::trim).filter(|s| !s.is_empty()) else {
        return String::from(MCP_DEFAULT_LISTEN_HOST);
    };
    let clean = h.trim_matches(['[', ']']);
    if clean.eq_ignore_ascii_case("localhost") {
        return String::from(MCP_DEFAULT_LISTEN_HOST);
    }
    match clean.parse::<IpAddr>() {
        Ok(ip) if ip.is_loopback() => ip.to_string(),
        _ => String::from(MCP_DEFAULT_LISTEN_HOST),
    }
}

pub fn format_listen_addr(host: &str, port: u16) -> String {
    if host.contains(':') {
        format!("[{host}]:{port}")
    } else {
        format!("{host}:{port}")
    }
}

pub fn resolve_effective_proxy(cfg: Option<&McpProxyConfig>) -> ResolvedProxy {
    let Some(p) = cfg else {
        return ResolvedProxy {
            mode: McpProxyMode::System,
            url: None,
            no_proxy: None,
        };
    };
    match p.mode {
        McpProxyMode::Direct => ResolvedProxy {
            mode: McpProxyMode::Direct,
            url: None,
            no_proxy: None,
        },
        McpProxyMode::Custom => ResolvedProxy {
            mode: McpProxyMode::Custom,
            url: p
                .url
                .as_deref()
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .map(str::to_owned),
            no_proxy: p
                .no_proxy
                .as_deref()
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .map(str::to_owned),
        },
        McpProxyMode::System => ResolvedProxy {
            mode: McpProxyMode::System,
            url: None,
            no_proxy: p
                .no_proxy
                .as_deref()
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .map(str::to_owned),
        },
    }
}

pub fn apply_upstream_override(
    base: &McpUpstreamTemplate,
    ov: &McpUpstreamOverride,
) -> McpUpstreamTemplate {
    let mut u = base.clone();
    if let Some(enabled) = ov.enabled {
        u.enabled = enabled;
    }
    if let Some(cmd) = &ov.command {
        u.command = Some(cmd.clone());
    }
    if let Some(args) = &ov.args {
        u.args = args.clone();
    }
    if let Some(cwd) = &ov.cwd {
        u.cwd = Some(cwd.clone());
    }
    if let Some(url) = &ov.url {
        u.url = Some(url.clone());
    }
    for (k, v) in &ov.env {
        u.env.insert(k.clone(), v.clone());
    }
    for k in &ov.unset_env {
        u.env.remove(k);
    }
    for (k, v) in &ov.headers {
        u.headers.insert(k.clone(), v.clone());
    }
    for k in &ov.unset_headers {
        u.headers.remove(k);
    }
    if ov.managed_command.is_some()
        || ov.managed_args.is_some()
        || ov.managed_cwd.is_some()
        || !ov.managed_env.is_empty()
        || ov.managed_ready_url.is_some()
    {
        let managed = u.managed.get_or_insert_with(|| McpManagedProcessConfig {
            enabled: true,
            runtime: core_types::mcp::McpManagedRuntime::default(),
            command: None,
            args: Vec::new(),
            cwd: None,
            env: BTreeMap::new(),
            ready_url: None,
            start_timeout_sec: 0,
            stop_grace_sec: 0,
            auto_restart: None,
            max_restarts: 0,
        });
        if let Some(cmd) = &ov.managed_command {
            managed.command = Some(cmd.clone());
        }
        if let Some(args) = &ov.managed_args {
            managed.args = args.clone();
        }
        if let Some(cwd) = &ov.managed_cwd {
            managed.cwd = Some(cwd.clone());
        }
        for (k, v) in &ov.managed_env {
            managed.env.insert(k.clone(), v.clone());
        }
        if let Some(ready) = &ov.managed_ready_url {
            managed.ready_url = Some(ready.clone());
        }
    }
    if !ov.agent_overrides.is_empty() {
        for (client_id, enabled) in &ov.agent_overrides {
            u.agents = core_types::mcp::with_agent_visibility(&u.agents, client_id, *enabled);
        }
    }
    u
}

pub fn resolve_effective_config(
    envelope: Option<&McpConfigSyncEnvelope>,
    fallback_tokens: &[McpEntryToken],
) -> EffectiveConfig {
    let settings = envelope
        .map(|e| normalize_settings(&e.settings))
        .unwrap_or_default();
    let ov = envelope
        .map(|e| e.device_override.clone())
        .unwrap_or_default();

    let enabled = ov.enabled.unwrap_or(settings.default_enabled);
    let listen_host = normalize_loopback_host(ov.listen_host.as_deref());
    let listen_port = ov
        .listen_port
        .filter(|&p| p >= 1024)
        .unwrap_or(settings.default_listen_port);
    let listen_addr = format_listen_addr(&listen_host, listen_port);
    let endpoint_url = format!("http://{listen_addr}/mcp");

    let server_key = ov
        .server_key
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .or_else(|| {
            let k = settings.default_server_key.trim();
            (!k.is_empty()).then_some(k)
        })
        .unwrap_or(MCP_DEFAULT_SERVER_KEY)
        .to_owned();

    let proxy = resolve_effective_proxy(ov.proxy.as_ref());

    let mut project_roots = BTreeMap::new();
    for (pid, root) in &ov.project_roots {
        project_roots.insert(pid.clone(), root.trim().to_owned());
    }

    let mut upstreams = BTreeMap::new();
    let mut global_upstreams = BTreeMap::new();
    let mut project_upstreams: BTreeMap<String, BTreeMap<String, ResolvedUpstream>> =
        BTreeMap::new();
    let mut projects = BTreeMap::new();

    let register_upstream = |scope: &str,
                             tpl: &McpUpstreamTemplate,
                             local_only: bool,
                             overrides: &BTreeMap<String, McpUpstreamOverride>,
                             upstreams: &mut BTreeMap<String, ResolvedUpstream>,
                             global_upstreams: &mut BTreeMap<String, ResolvedUpstream>,
                             project_upstreams: &mut BTreeMap<
        String,
        BTreeMap<String, ResolvedUpstream>,
    >| {
        let sc = if scope.trim().is_empty() {
            MCP_SCOPE_GLOBAL
        } else {
            scope.trim()
        };
        let id = tpl.id.trim();
        if id.is_empty() {
            return;
        }
        let sid = format_mcp_service_id(sc, id);
        let mut def = tpl.clone();
        def.id = id.to_owned();
        def.scope = Some(sc.to_owned());
        if !local_only {
            if let Some(u_ov) = overrides.get(&sid).or_else(|| {
                if sc == MCP_SCOPE_GLOBAL {
                    overrides.get(id)
                } else {
                    None
                }
            }) {
                def = apply_upstream_override(&def, u_ov);
            }
        }
        let ru = ResolvedUpstream {
            service_id: sid.clone(),
            scope: sc.to_owned(),
            local_only,
            def,
        };
        upstreams.insert(sid, ru.clone());
        if sc == MCP_SCOPE_GLOBAL {
            global_upstreams.insert(id.to_owned(), ru);
        } else {
            project_upstreams
                .entry(sc.to_owned())
                .or_default()
                .insert(id.to_owned(), ru);
        }
    };

    if let Some(env) = envelope {
        for tpl in &env.upstreams {
            let sc = tpl.scope.as_deref().unwrap_or(MCP_SCOPE_GLOBAL);
            register_upstream(
                sc,
                tpl,
                false,
                &ov.upstream_overrides,
                &mut upstreams,
                &mut global_upstreams,
                &mut project_upstreams,
            );
        }
        for proj in &env.projects {
            let pid = proj.id.trim();
            if pid.is_empty() {
                continue;
            }
            projects.insert(pid.to_owned(), proj.clone());
            for tpl in &proj.upstreams {
                register_upstream(
                    pid,
                    tpl,
                    false,
                    &ov.upstream_overrides,
                    &mut upstreams,
                    &mut global_upstreams,
                    &mut project_upstreams,
                );
            }
        }
        for local_tpl in &ov.local_upstreams {
            let sc = local_tpl.scope.as_deref().unwrap_or(MCP_SCOPE_GLOBAL);
            register_upstream(
                sc,
                local_tpl,
                true,
                &ov.upstream_overrides,
                &mut upstreams,
                &mut global_upstreams,
                &mut project_upstreams,
            );
        }
    }

    let project_ids: Vec<String> = projects.keys().cloned().collect();

    let mut entry_tokens = envelope
        .map(|e| compile_entry_tokens(&e.entry_tokens))
        .unwrap_or_default();
    if entry_tokens.is_empty() {
        entry_tokens = compile_entry_tokens(fallback_tokens);
    }

    let resolved_secrets = envelope
        .map(|e| e.resolved_secrets.clone())
        .unwrap_or_default();
    let mut known_secrets: Vec<String> = resolved_secrets.values().cloned().collect();
    for tok in &entry_tokens {
        known_secrets.push(tok.raw.clone());
    }

    EffectiveConfig {
        version: envelope.map_or(0, |e| e.version),
        config_hash: envelope.map_or_else(String::new, |e| e.config_hash.clone()),
        machine_id: envelope.map_or_else(String::new, |e| e.machine_id.clone()),
        generated_at_ms: envelope.map_or(0, |e| e.generated_at_ms),
        settings,
        device_override: ov,
        enabled,
        listen_host,
        listen_port,
        listen_addr,
        endpoint_url,
        server_key,
        proxy,
        projects,
        project_ids,
        project_roots,
        upstreams,
        global_upstreams,
        project_upstreams,
        entry_tokens,
        tool_overrides: envelope
            .map(|e| e.tool_overrides.clone())
            .unwrap_or_default(),
        resolved_secrets,
        known_secrets,
    }
}

/// 模板占位符展开上下文，支持 `${secret:NAME}`、`${env:VAR}`、`${PROJECT_ROOT}`、`${WORKSPACE}`、`${project}`、`${agent}`、`${serviceDataDir}` 与 `${VAR:-default}`。
#[derive(Debug, Clone)]
pub struct TemplateExpandContext<'a> {
    pub secrets: &'a BTreeMap<String, String>,
    pub project_id: &'a str,
    pub project_root: &'a str,
    pub agent: &'a str,
    pub service_data_dir: &'a str,
}

pub fn service_data_dir(data_dir: &Path, service_id: &str) -> PathBuf {
    let safe: String = service_id
        .chars()
        .map(|c| {
            if c.is_ascii_alphanumeric() || c == '-' || c == '_' {
                c
            } else {
                '_'
            }
        })
        .collect();
    data_dir.join("services").join(safe)
}

pub fn expand_template_string(input: &str, ctx: &TemplateExpandContext<'_>) -> String {
    if !input.contains("${") {
        return input.to_owned();
    }
    let mut out = String::with_capacity(input.len());
    let mut cursor = 0_usize;
    while let Some(rel_start) = input.get(cursor..).and_then(|s| s.find("${")) {
        let start = cursor + rel_start;
        out.push_str(input.get(cursor..start).unwrap_or(""));
        let expr_start = start + 2;
        let Some(rel_end) = input.get(expr_start..).and_then(|s| s.find('}')) else {
            out.push_str(input.get(start..).unwrap_or(""));
            return out;
        };
        let end = expr_start + rel_end;
        let expr = input.get(expr_start..end).unwrap_or("");
        let (key_expr, default_val) = match expr.split_once(":-") {
            Some((k, def)) => (k.trim(), Some(def)),
            None => (expr.trim(), None),
        };

        let resolved: Option<String> = if let Some(secret_name) = key_expr.strip_prefix("secret:") {
            ctx.secrets.get(secret_name.trim()).cloned()
        } else if let Some(env_name) = key_expr.strip_prefix("env:") {
            std::env::var(env_name.trim()).ok()
        } else {
            match key_expr {
                "PROJECT_ROOT" | "WORKSPACE" => {
                    (!ctx.project_root.is_empty()).then(|| ctx.project_root.to_owned())
                }
                "project" => (!ctx.project_id.is_empty()).then(|| ctx.project_id.to_owned()),
                "agent" => (!ctx.agent.is_empty()).then(|| ctx.agent.to_owned()),
                "serviceDataDir" => {
                    (!ctx.service_data_dir.is_empty()).then(|| ctx.service_data_dir.to_owned())
                }
                other => std::env::var(other).ok(),
            }
        };

        match resolved.filter(|v| !v.is_empty()) {
            Some(val) => out.push_str(&val),
            None => {
                if let Some(def) = default_val {
                    out.push_str(def);
                } else {
                    out.push_str(input.get(start..=end).unwrap_or(""));
                }
            }
        }
        cursor = end + 1;
    }
    out.push_str(input.get(cursor..).unwrap_or(""));
    out
}

/// 生成上游目录缓存指纹，仅包含影响工具清单的稳定字段。
pub fn catalog_fingerprint(tpl: &McpUpstreamTemplate, project_root: &str) -> String {
    let mut h = Sha256::new();
    h.update(format!("{:?}|", tpl.transport).as_bytes());
    h.update(tpl.command.as_deref().unwrap_or("").as_bytes());
    h.update(b"|");
    for arg in &tpl.args {
        h.update(arg.as_bytes());
        h.update(b"\x1f");
    }
    h.update(tpl.url.as_deref().unwrap_or("").as_bytes());
    h.update(b"|");
    h.update(tpl.cwd.as_deref().unwrap_or("").as_bytes());
    h.update(b"|");
    h.update(project_root.as_bytes());
    h.update(b"|");
    for (k, v) in &tpl.env {
        h.update(k.as_bytes());
        h.update(b"=");
        h.update(v.as_bytes());
        h.update(b";");
    }
    for (k, v) in &tpl.headers {
        h.update(k.as_bytes());
        h.update(b":");
        h.update(v.as_bytes());
        h.update(b";");
    }
    hex::encode(h.finalize())
}

/// 经占位符展开后的上游运行时参数集合。
#[derive(Debug, Clone)]
pub struct ResolvedRuntimeFields {
    pub url: Option<String>,
    pub command: Option<String>,
    pub args: Vec<String>,
    pub env: HashMap<String, String>,
    pub headers: BTreeMap<String, String>,
    pub cwd: Option<String>,
    pub managed_command: Option<String>,
    pub managed_args: Vec<String>,
    pub managed_cwd: Option<String>,
    pub managed_env: HashMap<String, String>,
    pub managed_ready_url: Option<String>,
}

/// 生成运行实例指纹（含展开后的密钥与代理配置），配置热更新时仅重建指纹漂移的实例。
pub fn runtime_fingerprint(
    tpl: &McpUpstreamTemplate,
    fields: &ResolvedRuntimeFields,
    proxy: &ResolvedProxy,
) -> String {
    let mut h = Sha256::new();
    h.update(format!("{:?}|{:?}|", tpl.transport, proxy.mode).as_bytes());
    h.update(proxy.url.as_deref().unwrap_or("").as_bytes());
    h.update(b"|");
    h.update(proxy.no_proxy.as_deref().unwrap_or("").as_bytes());
    h.update(b"|");
    h.update(fields.url.as_deref().unwrap_or("").as_bytes());
    h.update(b"|");
    h.update(fields.command.as_deref().unwrap_or("").as_bytes());
    h.update(b"|");
    for arg in &fields.args {
        h.update(arg.as_bytes());
        h.update(b"\x1f");
    }
    h.update(fields.cwd.as_deref().unwrap_or("").as_bytes());
    h.update(b"|");
    let mut env_keys: Vec<&str> = fields.env.keys().map(String::as_str).collect();
    env_keys.sort_unstable();
    for k in env_keys {
        h.update(k.as_bytes());
        h.update(b"=");
        if let Some(v) = fields.env.get(k) {
            h.update(v.as_bytes());
        }
        h.update(b";");
    }
    for (k, v) in &fields.headers {
        h.update(k.as_bytes());
        h.update(b":");
        h.update(v.as_bytes());
        h.update(b";");
    }
    if let Some(ref mc) = fields.managed_command {
        h.update(b"|mc=");
        h.update(mc.as_bytes());
    }
    for ma in &fields.managed_args {
        h.update(ma.as_bytes());
        h.update(b"\x1f");
    }
    if let Some(ref m_cwd) = fields.managed_cwd {
        h.update(b"|mcwd=");
        h.update(m_cwd.as_bytes());
    }
    if let Some(ref m_ready) = fields.managed_ready_url {
        h.update(b"|mr=");
        h.update(m_ready.as_bytes());
    }
    let mut menv_keys: Vec<&str> = fields.managed_env.keys().map(String::as_str).collect();
    menv_keys.sort_unstable();
    for k in menv_keys {
        h.update(k.as_bytes());
        h.update(b"=");
        if let Some(v) = fields.managed_env.get(k) {
            h.update(v.as_bytes());
        }
        h.update(b";");
    }
    hex::encode(h.finalize())
}

/// 辅助按展开上下文生成展开后的 `env`（`foldhash::HashMap`）与 `headers`。
pub fn resolve_upstream_runtime_fields(
    tpl: &McpUpstreamTemplate,
    ctx: &TemplateExpandContext<'_>,
) -> ResolvedRuntimeFields {
    let url = tpl
        .url
        .as_deref()
        .map(|u| expand_template_string(u, ctx));
    let command = tpl
        .command
        .as_deref()
        .map(|c| expand_template_string(c, ctx));
    let args: Vec<String> = tpl
        .args
        .iter()
        .map(|a| expand_template_string(a, ctx))
        .collect();
    let mut env = HashMap::with_capacity(tpl.env.len());
    for (k, v) in &tpl.env {
        env.insert(k.clone(), expand_template_string(v, ctx));
    }
    let mut headers = BTreeMap::new();
    for (k, v) in &tpl.headers {
        headers.insert(k.clone(), expand_template_string(v, ctx));
    }
    let cwd = tpl
        .cwd
        .as_deref()
        .map(|c| expand_template_string(c, ctx))
        .filter(|s| !s.trim().is_empty())
        .or_else(|| (!ctx.project_root.is_empty()).then(|| ctx.project_root.to_owned()));

    let (managed_command, managed_args, managed_cwd, managed_env, managed_ready_url) =
        if let Some(ref m) = tpl.managed {
            if m.enabled {
                let mc = m
                    .command
                    .as_deref()
                    .map(|c| expand_template_string(c, ctx))
                    .filter(|s| !s.trim().is_empty());
                let margs: Vec<String> = m
                    .args
                    .iter()
                    .map(|a| expand_template_string(a, ctx))
                    .collect();
                let mcwd = m
                    .cwd
                    .as_deref()
                    .map(|c| expand_template_string(c, ctx))
                    .filter(|s| !s.trim().is_empty())
                    .or_else(|| cwd.clone());
                let mut menv = HashMap::with_capacity(m.env.len());
                for (k, v) in &m.env {
                    menv.insert(k.clone(), expand_template_string(v, ctx));
                }
                let mready = m
                    .ready_url
                    .as_deref()
                    .map(|r| expand_template_string(r, ctx))
                    .filter(|s| !s.trim().is_empty());
                (mc, margs, mcwd, menv, mready)
            } else {
                (None, Vec::new(), None, HashMap::default(), None)
            }
        } else {
            (None, Vec::new(), None, HashMap::default(), None)
        };

    ResolvedRuntimeFields {
        url,
        command,
        args,
        env,
        headers,
        cwd,
        managed_command,
        managed_args,
        managed_cwd,
        managed_env,
        managed_ready_url,
    }
}
