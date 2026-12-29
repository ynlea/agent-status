use std::collections::BTreeMap;
use std::fs;
use std::path::Path;

use core_types::mcp::{
    McpClientPathState, McpClientScanResult, McpClientSetupStatus, McpImportCandidate,
    McpImportCommitRequest, McpImportCommitSecret, McpImportSelection, McpImportTarget,
    McpTransport, McpUpstreamTemplate, MCP_SCOPE_GLOBAL,
};
use foldhash::{HashMap, HashMapExt, HashSet, HashSetExt};
use sha2::{Digest, Sha256};

use crate::clients::dialects::{
    build_enabled_key_set, default_gateway_url, effective_server_key, is_gateway_entry,
    is_loopback_host, lookup_ordered_container, probe_config_entries,
};
use crate::clients::dsh_yaml::extract_dsh_mcp_servers;
use crate::clients::jsonc::{parse_ordered_jsonc, read_bounded_file};
use crate::clients::presets::{
    candidate_targets, is_client_installed, join_rel, normalize_compare_path, normalize_slash_path,
    ClientEnv, ClientSpec, SUPPORTED_CLIENT_SPECS,
};
use crate::clients::toml_edit::extract_toml_mcp_servers;
use crate::redact::{
    is_secret_key, is_template_placeholder, redact_args, redact_config_text, redact_url,
    MASK_DISPLAY,
};
use crate::tokens::now_epoch_ms;
use crate::McpGatewayError;

#[derive(Debug, Clone, Default)]
pub struct ScanOptions {
    pub machine_id: String,
    pub gateway_url: String,
    pub server_key: String,
    pub include_user_files: bool,
    pub include_candidates: bool,
    pub project_roots: Vec<String>,
    pub enabled_upstreams: Vec<String>,
    pub existing_global_ids: HashSet<String>,
    pub existing_device_ids: HashSet<String>,
}

#[derive(Debug, Clone)]
pub struct ScannedCandidate {
    pub candidate: McpImportCandidate,
    pub raw_definition: McpUpstreamTemplate,
    pub fingerprint: String,
    pub scope_kind: String,
    pub suggested_project_id: String,
}

#[derive(Debug, Clone)]
pub struct ScanReport {
    pub result: McpClientScanResult,
    pub raw_candidates: Vec<ScannedCandidate>,
    pub warnings: Vec<String>,
}

struct ProjectJsonSource {
    rel_path: &'static [&'static str],
    container_path: &'static [&'static str],
    client_id: &'static str,
}

const PROJECT_JSON_SOURCES: &[ProjectJsonSource] = &[
    ProjectJsonSource {
        rel_path: &[".mcp.json"],
        container_path: &["mcpServers"],
        client_id: "claude-code",
    },
    ProjectJsonSource {
        rel_path: &["opencode.json"],
        container_path: &["mcp"],
        client_id: "opencode",
    },
    ProjectJsonSource {
        rel_path: &[".pi", "mcp-adapter.json"],
        container_path: &["mcpServers"],
        client_id: "pi",
    },
    ProjectJsonSource {
        rel_path: &[".pi", "mcp.json"],
        container_path: &["mcpServers"],
        client_id: "pi",
    },
    ProjectJsonSource {
        rel_path: &[".zcode", "config.json"],
        container_path: &["mcp", "servers"],
        client_id: "zcode",
    },
    ProjectJsonSource {
        rel_path: &[".qoder", "settings.local.json"],
        container_path: &["mcpServers"],
        client_id: "qoder",
    },
    ProjectJsonSource {
        rel_path: &[".qoder", "mcp.json"],
        container_path: &["mcpServers"],
        client_id: "qoder",
    },
    ProjectJsonSource {
        rel_path: &[".agents", "mcp.json"],
        container_path: &["mcpServers"],
        client_id: "agents",
    },
    ProjectJsonSource {
        rel_path: &[".cursor", "mcp.json"],
        container_path: &["mcpServers"],
        client_id: "cursor",
    },
    ProjectJsonSource {
        rel_path: &[".vscode", "mcp.json"],
        container_path: &["servers"],
        client_id: "vscode",
    },
    ProjectJsonSource {
        rel_path: &[".gemini", "settings.json"],
        container_path: &["mcpServers"],
        client_id: "gemini-cli",
    },
    ProjectJsonSource {
        rel_path: &[".windsurf", "mcp.json"],
        container_path: &["mcpServers"],
        client_id: "windsurf",
    },
    ProjectJsonSource {
        rel_path: &[".workbuddy", "mcp.json"],
        container_path: &["mcpServers"],
        client_id: "workbuddy",
    },
    ProjectJsonSource {
        rel_path: &[".kimi", "mcp.json"],
        container_path: &["mcpServers"],
        client_id: "kimi",
    },
    ProjectJsonSource {
        rel_path: &[".codebuddy", "mcp.json"],
        container_path: &["mcpServers"],
        client_id: "codebuddy",
    },
    ProjectJsonSource {
        rel_path: &[".kiro", "settings", "mcp.json"],
        container_path: &["mcpServers"],
        client_id: "kiro-cli",
    },
    ProjectJsonSource {
        rel_path: &[".trae", "mcp.json"],
        container_path: &["mcpServers"],
        client_id: "trae",
    },
    ProjectJsonSource {
        rel_path: &[".dsh", "mcp.json"],
        container_path: &["mcpServers"],
        client_id: "dsh",
    },
];

pub fn detect_clients(
    env: &ClientEnv,
    gateway_url: &str,
    server_key: &str,
    enabled_upstreams: &[String],
) -> Vec<McpClientSetupStatus> {
    let sk = effective_server_key(server_key);
    let gw_url = if gateway_url.trim().is_empty() {
        default_gateway_url()
    } else {
        gateway_url.trim().to_owned()
    };
    let enabled_set = build_enabled_key_set(enabled_upstreams);

    let mut statuses = Vec::with_capacity(SUPPORTED_CLIENT_SPECS.len());
    for spec in SUPPORTED_CLIENT_SPECS {
        statuses.push(detect_single_client(spec, env, &gw_url, &sk, &enabled_set));
    }
    statuses
}

fn detect_single_client(
    spec: &ClientSpec,
    env: &ClientEnv,
    gw_url: &str,
    server_key: &str,
    enabled_set: &HashSet<String>,
) -> McpClientSetupStatus {
    let Ok(targets) = candidate_targets(spec.id, env) else {
        return McpClientSetupStatus {
            client: spec.id.to_owned(),
            display_name: Some(spec.display_name.to_owned()),
            format: spec.format,
            supported: spec.supported,
            installed: false,
            default_path: None,
            candidate_paths: Vec::new(),
            file_exists: false,
            configured: false,
            server_key: Some(server_key.to_owned()),
            reusable_old_mcps: Vec::new(),
            path_states: Vec::new(),
        };
    };

    let mut candidate_paths = Vec::with_capacity(targets.len());
    let mut path_states = Vec::with_capacity(targets.len());
    let mut any_exists = false;
    let mut any_configured = false;
    let mut default_path: Option<String> = None;
    let mut all_reusable = Vec::new();
    let mut reusable_seen: HashSet<String> = HashSet::new();

    for t in &targets {
        let norm_p = normalize_slash_path(&t.path);
        candidate_paths.push(norm_p.clone());
        let mut state = McpClientPathState {
            path: norm_p.clone(),
            file_exists: false,
            configured: false,
            reusable_old_mcps: Vec::new(),
        };
        if let Ok(Some(raw)) = read_bounded_file(&t.path) {
            state.file_exists = true;
            any_exists = true;
            if default_path.is_none() {
                default_path = Some(norm_p);
            }
            let (cfg, reusable) = probe_config_entries(spec, &raw, server_key, gw_url, enabled_set);
            state.configured = cfg;
            if cfg {
                any_configured = true;
            }
            for r in &reusable {
                if reusable_seen.insert(r.clone()) {
                    all_reusable.push(r.clone());
                }
            }
            state.reusable_old_mcps = reusable;
        }
        path_states.push(state);
    }

    if default_path.is_none() {
        default_path = candidate_paths.first().cloned();
    }

    McpClientSetupStatus {
        client: spec.id.to_owned(),
        display_name: Some(spec.display_name.to_owned()),
        format: spec.format,
        supported: spec.supported,
        installed: is_client_installed(spec, env, &targets),
        default_path,
        candidate_paths,
        file_exists: any_exists,
        configured: any_configured,
        server_key: Some(server_key.to_owned()),
        reusable_old_mcps: all_reusable,
        path_states,
    }
}

/// 扫描全部预设客户端配置及项目级配置，单次读盘并行解析状态与脱敏导入候选。
pub fn scan_detailed(env: &ClientEnv, opts: &ScanOptions) -> Result<ScanReport, McpGatewayError> {
    let server_key = effective_server_key(&opts.server_key);
    let gateway_url = if opts.gateway_url.trim().is_empty() {
        default_gateway_url()
    } else {
        opts.gateway_url.trim().to_owned()
    };
    let enabled_set = build_enabled_key_set(&opts.enabled_upstreams);

    let mut project_filter: HashSet<String> = HashSet::with_capacity(opts.project_roots.len());
    if opts.include_candidates {
        for root in &opts.project_roots {
            let norm = normalize_compare_path(root, env.is_windows);
            if !norm.is_empty() {
                project_filter.insert(norm);
            }
        }
    }

    // 并行扫描全部预设客户端，每个配置文件只读取一次同时产出状态与导入候选。
    let specs = SUPPORTED_CLIENT_SPECS;
    let worker_count = specs.len().clamp(1, 8);
    let chunk_size = specs.len().div_ceil(worker_count).max(1);
    let client_results: Vec<(McpClientSetupStatus, Vec<ScannedCandidate>, Vec<String>)> =
        std::thread::scope(|scope| {
            let handles: Vec<_> = specs
                .chunks(chunk_size)
                .map(|chunk| {
                    let gw_url = gateway_url.as_str();
                    let sk = server_key.as_str();
                    let en = &enabled_set;
                    let pf = &project_filter;
                    scope.spawn(move || {
                        let mut batch = Vec::with_capacity(chunk.len());
                        for spec in chunk {
                            batch.push(scan_single_client_once(
                                spec, env, opts, gw_url, sk, en, pf,
                            ));
                        }
                        batch
                    })
                })
                .collect();
            let mut out = Vec::with_capacity(specs.len());
            for h in handles {
                if let Ok(batch) = h.join() {
                    out.extend(batch);
                }
            }
            out
        });

    let mut clients = Vec::with_capacity(client_results.len());
    let mut all_scanned: Vec<ScannedCandidate> = Vec::new();
    let mut warnings: Vec<String> = Vec::new();
    for (status, cands, warns) in client_results {
        clients.push(status);
        all_scanned.extend(cands);
        warnings.extend(warns);
    }

    let mut report = ScanReport {
        result: McpClientScanResult {
            machine_id: opts.machine_id.clone(),
            mcp_base_url: Some(gateway_url.clone()),
            clients,
            candidates: Vec::new(),
            scanned_at_ms: now_epoch_ms(),
        },
        raw_candidates: Vec::new(),
        warnings,
    };

    if !opts.include_candidates {
        return Ok(report);
    }

    // 并行扫描项目级配置。
    let proj_results: Vec<(Vec<ScannedCandidate>, Vec<String>)> = if opts.project_roots.len() >= 2 {
        let p_workers = opts.project_roots.len().clamp(1, 8);
        let p_chunk = opts.project_roots.len().div_ceil(p_workers).max(1);
        std::thread::scope(|scope| {
            let handles: Vec<_> = opts
                .project_roots
                .chunks(p_chunk)
                .map(|chunk| {
                    let gw_url = gateway_url.as_str();
                    let sk = server_key.as_str();
                    scope.spawn(move || {
                        let mut cands = Vec::new();
                        let mut warns = Vec::new();
                        for root in chunk {
                            scan_single_project_root(
                                root, opts, sk, gw_url, &mut cands, &mut warns,
                            );
                        }
                        (cands, warns)
                    })
                })
                .collect();
            let mut out = Vec::with_capacity(handles.len());
            for h in handles {
                if let Ok(item) = h.join() {
                    out.push(item);
                }
            }
            out
        })
    } else {
        let mut cands = Vec::new();
        let mut warns = Vec::new();
        for root in &opts.project_roots {
            scan_single_project_root(root, opts, &server_key, &gateway_url, &mut cands, &mut warns);
        }
        vec![(cands, warns)]
    };
    for (cands, warns) in proj_results {
        all_scanned.extend(cands);
        report.warnings.extend(warns);
    }

    let mut dedup_seen: HashSet<String> = HashSet::with_capacity(all_scanned.len());
    for sc in &all_scanned {
        let dedup_key = format!("{}\0{}", sc.candidate.suggested_id, sc.fingerprint);
        if dedup_seen.insert(dedup_key) {
            report.result.candidates.push(sc.candidate.clone());
        }
    }
    report.raw_candidates = all_scanned;
    Ok(report)
}

#[expect(
    clippy::too_many_arguments,
    reason = "单次读盘同时提取状态与候选，显式传参避免额外分配"
)]
fn scan_single_client_once(
    spec: &ClientSpec,
    env: &ClientEnv,
    opts: &ScanOptions,
    gw_url: &str,
    server_key: &str,
    enabled_set: &HashSet<String>,
    project_filter: &HashSet<String>,
) -> (McpClientSetupStatus, Vec<ScannedCandidate>, Vec<String>) {
    let mut cands = Vec::new();
    let mut warns = Vec::new();
    let Ok(targets) = candidate_targets(spec.id, env) else {
        let status = McpClientSetupStatus {
            client: spec.id.to_owned(),
            display_name: Some(spec.display_name.to_owned()),
            format: spec.format,
            supported: spec.supported,
            installed: false,
            default_path: None,
            candidate_paths: Vec::new(),
            file_exists: false,
            configured: false,
            server_key: Some(server_key.to_owned()),
            reusable_old_mcps: Vec::new(),
            path_states: Vec::new(),
        };
        return (status, cands, warns);
    };

    let mut candidate_paths = Vec::with_capacity(targets.len());
    let mut path_states = Vec::with_capacity(targets.len());
    let mut any_exists = false;
    let mut any_configured = false;
    let mut default_path: Option<String> = None;
    let mut all_reusable = Vec::new();
    let mut reusable_seen: HashSet<String> = HashSet::new();
    let extract_cands = opts.include_candidates && opts.include_user_files;

    for t in &targets {
        let norm_p = normalize_slash_path(&t.path);
        candidate_paths.push(norm_p.clone());
        let mut state = McpClientPathState {
            path: norm_p.clone(),
            file_exists: false,
            configured: false,
            reusable_old_mcps: Vec::new(),
        };
        let raw = match read_bounded_file(&t.path) {
            Ok(Some(data)) => data,
            Ok(None) => {
                path_states.push(state);
                continue;
            }
            Err(err) => {
                if extract_cands {
                    warns.push(format!("{}: {err}", t.path.display()));
                }
                path_states.push(state);
                continue;
            }
        };

        state.file_exists = true;
        any_exists = true;
        if default_path.is_none() {
            default_path = Some(norm_p.clone());
        }
        let (cfg, reusable) = probe_config_entries(spec, &raw, server_key, gw_url, enabled_set);
        state.configured = cfg;
        if cfg {
            any_configured = true;
        }
        for r in &reusable {
            if reusable_seen.insert(r.clone()) {
                all_reusable.push(r.clone());
            }
        }
        state.reusable_old_mcps = reusable;
        path_states.push(state);

        if !extract_cands {
            continue;
        }
        if spec.format == core_types::mcp::McpClientFormat::Toml {
            match extract_toml_mcp_servers(&raw) {
                Ok(servers) => {
                    for (k, entry_tbl) in servers {
                        let entry_json = toml_table_to_json_map(&entry_tbl);
                        if let Some(sc) = build_scanned_candidate(
                            spec.id,
                            &norm_p,
                            "user",
                            "",
                            &k,
                            &entry_json,
                            server_key,
                            gw_url,
                            opts,
                        ) {
                            cands.push(sc);
                        }
                    }
                }
                Err(err) => warns.push(format!("{norm_p}: {err}")),
            }
            continue;
        }
        if spec.format == core_types::mcp::McpClientFormat::Yaml {
            match extract_dsh_mcp_servers(&raw) {
                Ok(servers) => {
                    for (k, entry_map) in servers {
                        if let Some(sc) = build_scanned_candidate(
                            spec.id,
                            &norm_p,
                            "user",
                            "",
                            &k,
                            &entry_map,
                            server_key,
                            gw_url,
                            opts,
                        ) {
                            cands.push(sc);
                        }
                    }
                }
                Err(err) => warns.push(format!("{norm_p}: {err}")),
            }
            continue;
        }

        let val = match parse_ordered_jsonc(&raw) {
            Ok(v) => v,
            Err(err) => {
                warns.push(format!("{norm_p}: {err}"));
                continue;
            }
        };
        let Some(root_obj) = val.as_object() else {
            continue;
        };
        if let Some(container) = lookup_ordered_container(root_obj, spec.container_path) {
            for (k, entry_val) in container.entries() {
                if let serde_json::Value::Object(map) = entry_val.to_serde_value() {
                    if let Some(sc) = build_scanned_candidate(
                        spec.id,
                        &norm_p,
                        "user",
                        "",
                        k,
                        &map,
                        server_key,
                        gw_url,
                        opts,
                    ) {
                        cands.push(sc);
                    }
                }
            }
        }

        // Claude Code 特有：`~/.claude.json` 内 `projects.<proj_path>.mcpServers`
        if spec.id == "claude-code" {
            if let Some(projects_obj) = root_obj.get("projects").and_then(|v| v.as_object()) {
                for (proj_path, proj_val) in projects_obj.entries() {
                    let pp = proj_path.trim();
                    if pp.is_empty() {
                        continue;
                    }
                    if !project_filter.is_empty()
                        && !project_filter.contains(&normalize_compare_path(pp, env.is_windows))
                    {
                        continue;
                    }
                    let Some(proj_obj) = proj_val.as_object() else {
                        continue;
                    };
                    let Some(mcp_obj) = lookup_ordered_container(proj_obj, &["mcpServers"]) else {
                        continue;
                    };
                    let proj_id = suggest_slug(
                        Path::new(pp)
                            .file_name()
                            .and_then(|s| s.to_str())
                            .unwrap_or(pp),
                    );
                    for (k, entry_val) in mcp_obj.entries() {
                        if let serde_json::Value::Object(map) = entry_val.to_serde_value() {
                            if let Some(sc) = build_scanned_candidate(
                                "claude-code",
                                &norm_p,
                                "project",
                                &proj_id,
                                k,
                                &map,
                                server_key,
                                gw_url,
                                opts,
                            ) {
                                cands.push(sc);
                            }
                        }
                    }
                }
            }
        }
    }

    if default_path.is_none() {
        default_path = candidate_paths.first().cloned();
    }

    let status = McpClientSetupStatus {
        client: spec.id.to_owned(),
        display_name: Some(spec.display_name.to_owned()),
        format: spec.format,
        supported: spec.supported,
        installed: is_client_installed(spec, env, &targets),
        default_path,
        candidate_paths,
        file_exists: any_exists,
        configured: any_configured,
        server_key: Some(server_key.to_owned()),
        reusable_old_mcps: all_reusable,
        path_states,
    };
    (status, cands, warns)
}

fn scan_single_project_root(
    root: &str,
    opts: &ScanOptions,
    server_key: &str,
    gateway_url: &str,
    all_scanned: &mut Vec<ScannedCandidate>,
    warnings: &mut Vec<String>,
) {
    let trimmed = root.trim();
    if trimmed.is_empty() {
        return;
    }
    let root_path = Path::new(trimmed);
    let proj_id = suggest_slug(
        root_path
            .file_name()
            .and_then(|s| s.to_str())
            .unwrap_or(trimmed),
    );

    for src in PROJECT_JSON_SOURCES {
        let file_path = join_rel(root_path, src.rel_path);
        let raw = match read_bounded_file(&file_path) {
            Ok(Some(data)) => data,
            Ok(None) => continue,
            Err(err) => {
                warnings.push(format!("{}: {err}", file_path.display()));
                continue;
            }
        };
        let src_path = normalize_slash_path(&file_path);
        let val = match parse_ordered_jsonc(&raw) {
            Ok(v) => v,
            Err(err) => {
                warnings.push(format!("{src_path}: {err}"));
                continue;
            }
        };
        let Some(root_obj) = val.as_object() else {
            continue;
        };
        let Some(container) = lookup_ordered_container(root_obj, src.container_path) else {
            continue;
        };
        for (k, entry_val) in container.entries() {
            if let serde_json::Value::Object(map) = entry_val.to_serde_value() {
                if let Some(sc) = build_scanned_candidate(
                    src.client_id,
                    &src_path,
                    "project",
                    &proj_id,
                    k,
                    &map,
                    server_key,
                    gateway_url,
                    opts,
                ) {
                    all_scanned.push(sc);
                }
            }
        }
    }

    let codex_proj = join_rel(root_path, &[".codex", "config.toml"]);
    if let Ok(Some(raw)) = read_bounded_file(&codex_proj) {
        let src_path = normalize_slash_path(&codex_proj);
        if let Ok(servers) = extract_toml_mcp_servers(&raw) {
            for (k, tbl) in servers {
                let map = toml_table_to_json_map(&tbl);
                if let Some(sc) = build_scanned_candidate(
                    "codex",
                    &src_path,
                    "project",
                    &proj_id,
                    &k,
                    &map,
                    server_key,
                    gateway_url,
                    opts,
                ) {
                    all_scanned.push(sc);
                }
            }
        }
    }

    let agents_dir = join_rel(root_path, &[".agents", "servers"]);
    if let Ok(entries) = fs::read_dir(&agents_dir) {
        for ent in entries.flatten() {
            let path = ent.path();
            if !path.is_file()
                || !path
                    .extension()
                    .and_then(|e| e.to_str())
                    .is_some_and(|e| e.eq_ignore_ascii_case("json"))
            {
                continue;
            }
            if let Ok(Some(raw)) = read_bounded_file(&path) {
                let src_path = normalize_slash_path(&path);
                if let Ok(val) = parse_ordered_jsonc(&raw) {
                    if let Some(root_obj) = val.as_object() {
                        if let Some(container) =
                            lookup_ordered_container(root_obj, &["mcpServers"])
                        {
                            for (k, entry_val) in container.entries() {
                                if let serde_json::Value::Object(map) = entry_val.to_serde_value()
                                {
                                    if let Some(sc) = build_scanned_candidate(
                                        "agents",
                                        &src_path,
                                        "project",
                                        &proj_id,
                                        k,
                                        &map,
                                        server_key,
                                        gateway_url,
                                        opts,
                                    ) {
                                        all_scanned.push(sc);
                                    }
                                }
                            }
                        } else if let serde_json::Value::Object(map) = val.to_serde_value() {
                            let raw_name = map
                                .get("name")
                                .and_then(serde_json::Value::as_str)
                                .map(str::trim)
                                .filter(|s| !s.is_empty())
                                .map(str::to_owned)
                                .unwrap_or_else(|| {
                                    path.file_stem()
                                        .and_then(|s| s.to_str())
                                        .unwrap_or("mcp")
                                        .to_owned()
                                });
                            if let Some(sc) = build_scanned_candidate(
                                "agents",
                                &src_path,
                                "project",
                                &proj_id,
                                &raw_name,
                                &map,
                                server_key,
                                gateway_url,
                                opts,
                            ) {
                                all_scanned.push(sc);
                            }
                        }
                    }
                }
            }
        }
    }
}

pub fn build_import_commit(
    env: &ClientEnv,
    opts: &ScanOptions,
    selections: &[McpImportSelection],
) -> Result<(McpImportCommitRequest, Vec<String>), McpGatewayError> {
    let report = scan_detailed(env, opts)?;
    let mut by_id: HashMap<&str, &ScannedCandidate> =
        HashMap::with_capacity(report.raw_candidates.len());
    for sc in &report.raw_candidates {
        by_id.entry(sc.candidate.id.as_str()).or_insert(sc);
    }

    let mut req = McpImportCommitRequest {
        machine_id: opts.machine_id.clone(),
        overwrite: selections.iter().any(|s| s.overwrite),
        global_upstreams: Vec::new(),
        device_local_upstreams: Vec::new(),
        project_upstreams: Vec::new(),
        secrets: Vec::new(),
    };
    let mut warnings = Vec::new();
    let mut secret_names: HashSet<String> = HashSet::new();

    for sel in selections {
        let Some(&sc) = by_id.get(sel.candidate_id.as_str()) else {
            warnings.push(format!("candidate {:?} not found on disk", sel.candidate_id));
            continue;
        };
        let mut def = sc.raw_definition.clone();
        let upstream_id = sel
            .upstream_id
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .unwrap_or(&sc.candidate.suggested_id)
            .to_owned();
        def.id = upstream_id.clone();

        if sel.extract_secrets {
            extract_secrets_from_template(&mut def, &upstream_id, &mut req.secrets, &mut secret_names);
        }

        match sel.target {
            McpImportTarget::Global => {
                def.scope = Some(String::from(MCP_SCOPE_GLOBAL));
                req.global_upstreams.push(def);
            }
            McpImportTarget::DeviceOverride => {
                def.scope = Some(String::from(MCP_SCOPE_GLOBAL));
                req.device_local_upstreams.push(def);
            }
            McpImportTarget::Project => {
                let proj = sel
                    .project_id
                    .as_deref()
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                    .unwrap_or(&sc.suggested_project_id);
                def.scope = Some(if proj.is_empty() {
                    String::from(MCP_SCOPE_GLOBAL)
                } else {
                    proj.to_owned()
                });
                req.project_upstreams.push(def);
            }
        }
    }

    Ok((req, warnings))
}

fn extract_secrets_from_template(
    def: &mut McpUpstreamTemplate,
    upstream_id: &str,
    out_secrets: &mut Vec<McpImportCommitSecret>,
    seen: &mut HashSet<String>,
) {
    for (k, v) in &mut def.env {
        if is_secret_key(k) && !v.trim().is_empty() && !is_template_placeholder(v) {
            let sec_name = format!(
                "{}_{}",
                upstream_id.to_ascii_uppercase().replace('-', "_"),
                k.to_ascii_uppercase().replace('-', "_")
            );
            if seen.insert(sec_name.clone()) {
                out_secrets.push(McpImportCommitSecret {
                    name: sec_name.clone(),
                    scope: Some(String::from(MCP_SCOPE_GLOBAL)),
                    description: Some(format!("Imported env {k} for {upstream_id}")),
                    value: v.clone(),
                });
            }
            *v = format!("${{secret:{sec_name}}}");
        }
    }
    for (k, v) in &mut def.headers {
        if (is_secret_key(k) || k.eq_ignore_ascii_case("authorization"))
            && !v.trim().is_empty()
            && !is_template_placeholder(v)
        {
            let sec_name = format!(
                "{}_{}",
                upstream_id.to_ascii_uppercase().replace('-', "_"),
                k.to_ascii_uppercase().replace('-', "_")
            );
            if seen.insert(sec_name.clone()) {
                out_secrets.push(McpImportCommitSecret {
                    name: sec_name.clone(),
                    scope: Some(String::from(MCP_SCOPE_GLOBAL)),
                    description: Some(format!("Imported header {k} for {upstream_id}")),
                    value: v.clone(),
                });
            }
            *v = format!("${{secret:{sec_name}}}");
        }
    }
}

fn toml_table_to_json_map(tbl: &toml::Table) -> serde_json::Map<String, serde_json::Value> {
    match serde_json::to_value(tbl) {
        Ok(serde_json::Value::Object(map)) => map,
        _ => serde_json::Map::new(),
    }
}

#[expect(
    clippy::too_many_arguments,
    reason = "构建导入候选需要来源客户端、路径、作用域、原始定义与冲突上下文"
)]
fn build_scanned_candidate(
    source_client: &str,
    source_path: &str,
    scope_kind: &str,
    suggested_project_id: &str,
    raw_name: &str,
    entry: &serde_json::Map<String, serde_json::Value>,
    server_key: &str,
    gateway_url: &str,
    opts: &ScanOptions,
) -> Option<ScannedCandidate> {
    let raw_url = extract_json_map_url(entry);
    if is_gateway_entry(raw_name, &raw_url, server_key, gateway_url) {
        return None;
    }

    let suggested_id = suggest_slug(raw_name);
    let raw_def = parse_raw_upstream_entry(&suggested_id, scope_kind, suggested_project_id, entry)?;
    let is_remote = raw_def.transport != McpTransport::Stdio
        && raw_def
            .url
            .as_deref()
            .and_then(|u| url::Url::parse(u).ok())
            .and_then(|u| u.host_str().map(|h| !is_loopback_host(h)))
            .unwrap_or(false);

    let default_target = if scope_kind == "project" && !suggested_project_id.is_empty() {
        McpImportTarget::Project
    } else if is_remote {
        McpImportTarget::Global
    } else {
        McpImportTarget::DeviceOverride
    };

    let (redacted_def, detected_secrets) = redact_template_for_preview(&raw_def);
    let fp = candidate_fingerprint(&raw_def);
    let id_hash = hex::encode(Sha256::digest(
        format!("{source_client}|{source_path}|{raw_name}|{fp}").as_bytes(),
    ));
    let cand_id = format!("imp_{}", id_hash.get(..12).unwrap_or(""));

    let conflict = if opts.existing_global_ids.contains(&suggested_id) {
        Some(String::from("global"))
    } else if opts.existing_device_ids.contains(&suggested_id) {
        Some(String::from("device_override"))
    } else {
        None
    };

    Some(ScannedCandidate {
        candidate: McpImportCandidate {
            id: cand_id,
            source_client: source_client.to_owned(),
            source_path: source_path.to_owned(),
            raw_name: raw_name.to_owned(),
            suggested_id,
            transport: raw_def.transport,
            is_remote,
            default_target,
            redacted_definition: redacted_def,
            detected_secrets,
            conflict,
            skipped_reason: None,
        },
        raw_definition: raw_def,
        fingerprint: fp,
        scope_kind: scope_kind.to_owned(),
        suggested_project_id: suggested_project_id.to_owned(),
    })
}

fn parse_raw_upstream_entry(
    suggested_id: &str,
    scope_kind: &str,
    suggested_project_id: &str,
    entry: &serde_json::Map<String, serde_json::Value>,
) -> Option<McpUpstreamTemplate> {
    let url = extract_json_map_url(entry);
    let mut command = entry
        .get("command")
        .and_then(serde_json::Value::as_str)
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(str::to_owned);
    let mut args: Vec<String> = entry
        .get("args")
        .and_then(serde_json::Value::as_array)
        .map(|arr| {
            arr.iter()
                .filter_map(|v| v.as_str().map(str::to_owned))
                .collect()
        })
        .unwrap_or_default();

    // OpenCode 本地命令数组格式：`command: ["npx", "-y", "..."]`
    if command.is_none() {
        if let Some(cmd_arr) = entry.get("command").and_then(serde_json::Value::as_array) {
            let strs: Vec<String> = cmd_arr
                .iter()
                .filter_map(|v| v.as_str().map(str::to_owned))
                .collect();
            if let Some((head, tail)) = strs.split_first() {
                command = Some(head.clone());
                if args.is_empty() {
                    args = tail.to_vec();
                }
            }
        }
    }

    let type_hint = entry
        .get("type")
        .or_else(|| entry.get("transport"))
        .and_then(serde_json::Value::as_str)
        .unwrap_or("")
        .to_ascii_lowercase();

    let transport = if !url.is_empty() {
        if type_hint == "sse" || url.to_ascii_lowercase().ends_with("/sse") {
            McpTransport::Sse
        } else {
            McpTransport::StreamableHttp
        }
    } else if command.is_some() {
        McpTransport::Stdio
    } else {
        return None;
    };

    let mut env = BTreeMap::new();
    for env_key in ["env", "environment"] {
        if let Some(env_obj) = entry.get(env_key).and_then(serde_json::Value::as_object) {
            for (k, v) in env_obj {
                if let Some(s) = v.as_str() {
                    env.insert(k.clone(), s.to_owned());
                }
            }
        }
    }

    let mut headers = BTreeMap::new();
    for hdr_key in ["headers", "http_headers"] {
        if let Some(hdr_obj) = entry.get(hdr_key).and_then(serde_json::Value::as_object) {
            for (k, v) in hdr_obj {
                if let Some(s) = v.as_str() {
                    headers.insert(k.clone(), s.to_owned());
                }
            }
        }
    }

    let cwd = entry
        .get("cwd")
        .and_then(serde_json::Value::as_str)
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(str::to_owned);

    let scope = if scope_kind == "project" && !suggested_project_id.is_empty() {
        Some(suggested_project_id.to_owned())
    } else {
        Some(String::from(MCP_SCOPE_GLOBAL))
    };

    Some(McpUpstreamTemplate {
        id: suggested_id.to_owned(),
        scope,
        title: None,
        description: None,
        icon: None,
        transport,
        command,
        args,
        env,
        cwd,
        url: (!url.is_empty()).then_some(url),
        headers,
        share_scope: None,
        tools: core_types::mcp::McpToolFilterRules::default(),
        agents: core_types::mcp::McpAgentVisibilityRules::default(),
        startup_timeout_sec: 0,
        enabled: true,
        sleep_policy: core_types::mcp::McpSleepPolicy::OnDemand,
        idle_sleep_sec: None,
        managed: None,
        updated_at_ms: None,
    })
}

fn extract_json_map_url(map: &serde_json::Map<String, serde_json::Value>) -> String {
    for k in ["url", "httpUrl", "serverUrl"] {
        if let Some(s) = map.get(k).and_then(serde_json::Value::as_str) {
            let trimmed = s.trim();
            if !trimmed.is_empty() {
                return trimmed.to_owned();
            }
        }
    }
    if let Some(t_obj) = map.get("transport").and_then(serde_json::Value::as_object) {
        if let Some(s) = t_obj.get("url").and_then(serde_json::Value::as_str) {
            let trimmed = s.trim();
            if !trimmed.is_empty() {
                return trimmed.to_owned();
            }
        }
    }
    String::new()
}

fn redact_template_for_preview(tpl: &McpUpstreamTemplate) -> (McpUpstreamTemplate, Vec<String>) {
    let mut out = tpl.clone();
    let mut detected = Vec::new();

    if let Some(ref mut u) = out.url {
        let masked = redact_url(u, MASK_DISPLAY, false, true);
        if masked != *u {
            detected.push(String::from("url"));
            *u = masked;
        }
    }
    out.args = redact_args(&out.args, MASK_DISPLAY, true);
    for (k, v) in &mut out.env {
        if is_secret_key(k) && !v.trim().is_empty() && !is_template_placeholder(v) {
            detected.push(format!("env.{k}"));
            *v = String::from(MASK_DISPLAY);
        } else {
            let masked = redact_config_text(v);
            if masked != *v {
                detected.push(format!("env.{k}"));
                *v = masked;
            }
        }
    }
    for (k, v) in &mut out.headers {
        if (is_secret_key(k) || k.eq_ignore_ascii_case("authorization"))
            && !v.trim().is_empty()
            && !is_template_placeholder(v)
        {
            detected.push(format!("header.{k}"));
            *v = String::from(MASK_DISPLAY);
        } else {
            let masked = redact_config_text(v);
            if masked != *v {
                detected.push(format!("header.{k}"));
                *v = masked;
            }
        }
    }
    (out, detected)
}

fn candidate_fingerprint(tpl: &McpUpstreamTemplate) -> String {
    let mut h = Sha256::new();
    h.update(format!("{:?}|", tpl.transport).as_bytes());
    h.update(tpl.command.as_deref().unwrap_or("").as_bytes());
    h.update(b"|");
    for a in &tpl.args {
        h.update(a.as_bytes());
        h.update(b"\x1f");
    }
    h.update(tpl.url.as_deref().unwrap_or("").as_bytes());
    h.update(b"|");
    for (k, v) in &tpl.env {
        h.update(k.as_bytes());
        h.update(b"=");
        h.update(v.as_bytes());
        h.update(b";");
    }
    hex::encode(h.finalize())
}

pub fn suggest_slug(raw: &str) -> String {
    let mut out = String::new();
    let mut prev_dash = false;
    for ch in raw.trim().to_ascii_lowercase().chars() {
        if ch.is_ascii_lowercase() || ch.is_ascii_digit() || ch == '_' {
            out.push(ch);
            prev_dash = false;
        } else if !prev_dash && !out.is_empty() {
            out.push('-');
            prev_dash = true;
        }
    }
    let trimmed = out.trim_matches(['-', '_']).to_owned();
    let mut slug = if trimmed.is_empty() || trimmed == MCP_SCOPE_GLOBAL || trimmed == "__global__" {
        String::from("mcp-server")
    } else if !trimmed
        .bytes()
        .next()
        .is_some_and(|b| b.is_ascii_lowercase() || b.is_ascii_digit())
    {
        format!("s-{trimmed}")
    } else {
        trimmed
    };
    if slug.len() > 64 {
        slug.truncate(64);
    }
    slug
}
