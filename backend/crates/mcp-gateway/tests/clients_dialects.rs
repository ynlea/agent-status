use std::fs;

use core_types::mcp::{McpImportSelection, McpImportTarget, McpSnapshotKind};
use mcp_gateway::clients::jsonc::{parse_ordered_jsonc, strip_jsonc};
use mcp_gateway::clients::presets::{ClientEnv, SUPPORTED_CLIENT_SPECS};
use mcp_gateway::clients::scanner::{build_import_commit, scan_detailed, ScanOptions};
use mcp_gateway::clients::snapshots::{sha256_hex, MAX_SNAPSHOTS_PER_TARGET};
use mcp_gateway::clients::{LocalClientDialectManager, SetupRequest};
use mcp_gateway::{McpClientDialectManager, McpGatewayError};

type TestResult = Result<(), Box<dyn std::error::Error>>;

#[test]
fn all_17_presets_across_8_dialects_apply_idempotently() -> TestResult {
    assert_eq!(SUPPORTED_CLIENT_SPECS.len(), 17);
    let dir = tempfile::tempdir()?;
    let env = ClientEnv::for_test_root(dir.path());
    let mgr = LocalClientDialectManager::new(
        env,
        dir.path().join("snapshots"),
        String::from("m1"),
        String::from("http://127.0.0.1:18790/mcp"),
        String::from("qy_ent_0123456789abcdef0123456789abcdef"),
    );

    for spec in SUPPORTED_CLIENT_SPECS {
        let preview = mgr.preview_client(spec.id, None, "qingya")?;
        assert!(preview.ok);
        assert!(!preview.up_to_date);
        assert!(preview.diff_text.as_deref().is_some_and(|d| !d.is_empty()));

        let applied = mgr.apply_client(spec.id, None, "qingya", false)?;
        assert!(applied.ok);
        assert!(applied.configured);
        assert!(!applied.unchanged);
        assert!(applied.snapshot.is_some());

        // 二次写入完全幂等
        let second = mgr.apply_client(spec.id, None, "qingya", false)?;
        assert!(second.unchanged);
        assert!(second.snapshot.is_none());
    }

    let scan = mgr.scan_clients(false)?;
    assert_eq!(scan.clients.len(), 17);
    assert!(scan.clients.iter().all(|c| c.configured && c.file_exists));
    Ok(())
}

#[test]
fn dsh_cordis_yaml_preserves_comments_js_tags_and_is_idempotent() -> TestResult {
    use mcp_gateway::clients::dsh_yaml::{extract_dsh_mcp_servers, remove_dsh_cordis_entry};
    use mcp_gateway::clients::presets::candidate_targets;

    let dir = tempfile::tempdir()?;
    let dsh_home = dir.path().join("custom-dsh");
    let profile_dir = dsh_home.join("profiles").join("desktop");
    fs::create_dir_all(&profile_dir)?;
    let patch_path = profile_dir.join("cordis.patch.yml");
    let initial = concat!(
        "# user comment kept\n",
        "- id: ui-theme\n",
        "  name: \"@deepseek-ai/dsh-client-ui-theme\"\n",
        "  config:\n",
        "    preference: dark\n",
        "- insert:\n",
        "    - id: browser-use\n",
        "      name: '@deepseek-ai/dsh-browser-use'\n",
        "    - id: mcp-github\n",
        "      name: '@deepseek-ai/dsh-mcp-client'\n",
        "      config:\n",
        "        serverName: github\n",
        "        transport: stdio\n",
        "        command: npx\n",
        "        args:\n",
        "          - '-y'\n",
        "          - '@modelcontextprotocol/server-github'\n",
        "        env:\n",
        "          GITHUB_TOKEN: !!js process.env.GITHUB_TOKEN\n",
    );
    fs::write(&patch_path, initial)?;

    let mut env = ClientEnv::for_test_root(dir.path());
    env.dsh_home = Some(dsh_home.clone());

    let targets = candidate_targets("dsh", &env)?;
    assert_eq!(targets.len(), 1);
    assert_eq!(targets[0].path, patch_path);

    let extracted = extract_dsh_mcp_servers(initial.as_bytes())?;
    assert!(extracted.contains_key("github"));
    assert_eq!(
        extracted["github"].get("command").and_then(|v| v.as_str()),
        Some("npx")
    );
    assert_eq!(
        extracted["github"]
            .get("env")
            .and_then(|v| v.get("GITHUB_TOKEN"))
            .and_then(|v| v.as_str()),
        Some("!!js process.env.GITHUB_TOKEN")
    );

    let mgr = LocalClientDialectManager::new(
        env,
        dir.path().join("snapshots"),
        String::from("m1"),
        String::from("http://127.0.0.1:18790/mcp"),
        String::from("qy_ent_0123456789abcdef0123456789abcdef"),
    );

    let applied = mgr.apply_client("dsh", None, "qingya", false)?;
    assert!(applied.ok && applied.configured && !applied.unchanged);
    let after = fs::read_to_string(&patch_path)?;
    assert!(after.contains("# user comment kept"));
    assert!(after.contains("GITHUB_TOKEN: !!js process.env.GITHUB_TOKEN"));
    assert!(after.contains("name: '@deepseek-ai/dsh-mcp-client'"));
    assert!(after.contains("transport: streamable-http"));
    assert!(after.contains("url: \"http://127.0.0.1:18790/mcp\""));

    let second = mgr.apply_client("dsh", None, "qingya", false)?;
    assert!(second.unchanged);

    let (removed, changed, empty_doc) = remove_dsh_cordis_entry(after.as_bytes(), "qingya")?;
    assert!(changed && !empty_doc);
    let removed_text = String::from_utf8(removed)?;
    assert!(removed_text.contains("# user comment kept"));
    assert!(removed_text.contains("mcp-github"));
    assert!(!removed_text.contains("mcp-qingya"));

    let (only_empty, ch2, emp2) = remove_dsh_cordis_entry(
        b"- insert:\n    - id: mcp-qingya\n      name: '@deepseek-ai/dsh-mcp-client'\n      config:\n        serverName: \"qingya\"\n        transport: streamable-http\n        url: \"http://127.0.0.1:18790/mcp\"\n",
        "qingya",
    )?;
    assert!(ch2 && emp2 && only_empty.is_empty());
    Ok(())
}

#[test]
fn jsonc_comment_stripping_preserves_urls_and_key_order() -> TestResult {
    let raw = "\u{FEFF}{\n  // user comment\n  \"theme\": \"dark\",\n  /* block\n     comment */\n  \"mcp\": {\n    \"legacy\": {\n      \"url\": \"http://example.com/mcp\", // inline\n    },\n  },\n}\n";
    let stripped = strip_jsonc(raw);
    let parsed = parse_ordered_jsonc(stripped.as_bytes())?;
    let root = parsed.as_object().ok_or("root not obj")?;
    assert_eq!(
        root.entries().first().map(|(k, _)| k.as_str()),
        Some("theme")
    );

    let dir = tempfile::tempdir()?;
    let env = ClientEnv::for_test_root(dir.path());
    let opencode_path = env
        .home_dir
        .join(".config")
        .join("opencode")
        .join("opencode.jsonc");
    if let Some(parent) = opencode_path.parent() {
        fs::create_dir_all(parent)?;
    }
    fs::write(&opencode_path, raw)?;

    let mgr = LocalClientDialectManager::new(
        env,
        dir.path().join("snapshots"),
        String::from("m1"),
        String::from("http://127.0.0.1:18790/mcp"),
        String::from("qy_ent_aabbccddeeff00112233445566778899"),
    );
    let path_str = opencode_path.to_string_lossy().into_owned();
    let res = mgr.apply_client("opencode", Some(&path_str), "qingya", false)?;
    assert!(res.configured);

    let written = fs::read_to_string(&opencode_path)?;
    let doc: serde_json::Value = serde_json::from_str(&written)?;
    assert_eq!(
        doc.get("theme").and_then(serde_json::Value::as_str),
        Some("dark")
    );
    assert_eq!(
        doc.get("mcp")
            .and_then(|m| m.get("qingya"))
            .and_then(|q| q.get("type"))
            .and_then(serde_json::Value::as_str),
        Some("remote")
    );
    assert_eq!(
        doc.get("mcp")
            .and_then(|m| m.get("qingya"))
            .and_then(|q| q.get("enabled"))
            .and_then(serde_json::Value::as_bool),
        Some(true)
    );
    // 保留旧条目
    assert!(doc.get("mcp").and_then(|m| m.get("legacy")).is_some());
    Ok(())
}

#[test]
fn codex_toml_preserves_user_sections_comments_and_cas_snapshot_restore() -> TestResult {
    let dir = tempfile::tempdir()?;
    let env = ClientEnv::for_test_root(dir.path());
    let codex_path = env.home_dir.join(".codex").join("config.toml");
    if let Some(parent) = codex_path.parent() {
        fs::create_dir_all(parent)?;
    }
    let original_toml = r#"# User top-level comment
model = "o3"

[features]
multiline_note = """
[mcp_servers.fake_inside_string]
url = "should-not-be-touched"
"""

[mcp_servers.old_ctx]
command = "npx"
args = ["-y", "old-ctx-mcp"]
"#;
    fs::write(&codex_path, original_toml)?;

    let mut mgr = LocalClientDialectManager::new(
        env.clone(),
        dir.path().join("snapshots"),
        String::from("m1"),
        String::from("http://127.0.0.1:18790/mcp"),
        String::from("qy_ent_11223344556677889900aabbccddeeff"),
    );
    mgr.enabled_upstreams = vec![String::from("old_ctx")];

    // Apply 并归档已迁移的 old_ctx
    let applied = mgr.apply_client("codex", None, "qingya", true)?;
    assert!(applied.configured);
    assert_eq!(applied.archived_upstreams, vec![String::from("old_ctx")]);
    let snap = applied.snapshot.ok_or("expected apply snapshot")?;
    assert_eq!(snap.kind, McpSnapshotKind::Apply);

    let after_apply = fs::read_to_string(&codex_path)?;
    // 保留用户注释与无关配置段及多行字符串
    assert!(after_apply.contains("# User top-level comment"));
    assert!(after_apply.contains("model = \"o3\""));
    assert!(after_apply.contains("should-not-be-touched"));
    // 合法 TOML 且含新 qingya 段落，已归档 old_ctx
    let parsed: toml::Value = toml::from_str(&after_apply)?;
    let ms = parsed
        .get("mcp_servers")
        .and_then(toml::Value::as_table)
        .ok_or("missing mcp_servers")?;
    assert!(ms.contains_key("qingya"));
    assert!(!ms.contains_key("old_ctx"));

    // CAS 保护：传入错误 expected_sha256 必须拦截返回 SnapshotCasMismatch
    let cas_err = mgr.restore_snapshot(&snap.id, Some("0000000000000000"));
    assert!(matches!(cas_err, Err(McpGatewayError::SnapshotCasMismatch(_))));

    // 传入正确当前文件 SHA-256 精准还原字节
    let current_hash = sha256_hex(after_apply.as_bytes());
    mgr.restore_snapshot(&snap.id, Some(&current_hash))?;
    assert_eq!(fs::read_to_string(&codex_path)?, original_toml);

    // 验证滚动 10 快照淘汰策略（针对同一目标连续产生 12 个不同内容的快照）
    for i in 0..12_u32 {
        fs::write(
            &codex_path,
            format!("model = \"m-{i}\"\n\n[mcp_servers.old_ctx]\ncommand = \"echo\"\n"),
        )?;
        let _ = mgr.apply_with_request(&SetupRequest {
            client: String::from("codex"),
            gateway_url: String::from("http://127.0.0.1:18790/mcp"),
            token: format!("qy_ent_000000000000000000000000000000{i:02x}"),
            server_key: String::from("qingya"),
            ..SetupRequest::default()
        })?;
    }
    let snaps = mgr.list_snapshots(Some("codex"))?;
    assert!(snaps.len() <= MAX_SNAPSHOTS_PER_TARGET);

    Ok(())
}

#[test]
fn upstream_import_scanner_redacts_secrets_and_builds_commit() -> TestResult {
    let dir = tempfile::tempdir()?;
    let env = ClientEnv::for_test_root(dir.path());

    // 在 Cursor 用户配置中写入一个含密钥的第三方上游 + 一个轻芽网关自身（应自动跳过）
    let cursor_path = env.home_dir.join(".cursor").join("mcp.json");
    if let Some(parent) = cursor_path.parent() {
        fs::create_dir_all(parent)?;
    }
    fs::write(
        &cursor_path,
        r#"{
  "mcpServers": {
    "qingya": {
      "url": "http://127.0.0.1:18790/mcp"
    },
    "github_helper": {
      "command": "npx",
      "args": ["-y", "@modelcontextprotocol/server-github"],
      "env": {
        "GITHUB_TOKEN": "ghp_1234567890abcdef1234567890"
      }
    }
  }
}"#,
    )?;

    let opts = ScanOptions {
        machine_id: String::from("m1"),
        gateway_url: String::from("http://127.0.0.1:18790/mcp"),
        server_key: String::from("qingya"),
        include_user_files: true,
        include_candidates: true,
        ..ScanOptions::default()
    };
    let report = scan_detailed(&env, &opts)?;
    assert_eq!(report.result.candidates.len(), 1);
    let cand = report
        .result
        .candidates
        .first()
        .ok_or("missing candidate")?;
    assert_eq!(cand.raw_name, "github_helper");
    assert_eq!(cand.suggested_id, "github_helper");
    assert!(cand.detected_secrets.iter().any(|s| s == "env.GITHUB_TOKEN"));
    // 预览定义中的明文密钥已被脱敏
    assert_ne!(
        cand.redacted_definition
            .env
            .get("GITHUB_TOKEN")
            .map(String::as_str),
        Some("ghp_1234567890abcdef1234567890")
    );

    // 提交导入并抽离密钥为 ${secret:...}
    let (commit_req, warnings) = build_import_commit(
        &env,
        &opts,
        &[McpImportSelection {
            candidate_id: cand.id.clone(),
            source_client: None,
            source_path: None,
            raw_name: None,
            target: McpImportTarget::Global,
            project_id: None,
            upstream_id: None,
            overwrite: false,
            extract_secrets: true,
        }],
    )?;
    assert!(warnings.is_empty());
    assert_eq!(commit_req.global_upstreams.len(), 1);
    assert_eq!(commit_req.secrets.len(), 1);
    let imported = commit_req
        .global_upstreams
        .first()
        .ok_or("missing global upstream")?;
    assert_eq!(
        imported.env.get("GITHUB_TOKEN").map(String::as_str),
        Some("${secret:GITHUB_HELPER_GITHUB_TOKEN}")
    );
    assert_eq!(
        commit_req.secrets.first().map(|s| s.value.as_str()),
        Some("ghp_1234567890abcdef1234567890")
    );

    Ok(())
}

#[test]
fn newly_created_file_rollback_deletes_empty_or_preserves_user_edits() -> TestResult {
    let dir = tempfile::tempdir()?;
    let env = ClientEnv::for_test_root(dir.path());
    let mgr = LocalClientDialectManager::new(
        env.clone(),
        dir.path().join("snapshots"),
        String::from("m1"),
        String::from("http://127.0.0.1:18790/mcp"),
        String::from("qy_ent_0123456789abcdef0123456789abcdef"),
    );

    // 场景 A：新建文件后未做其他修改，回滚应干净删除该新建文件
    let cursor_path = env.home_dir.join(".cursor").join("mcp.json");
    assert!(!cursor_path.exists());
    let res1 = mgr.apply_client("cursor", None, "qingya", false)?;
    assert!(cursor_path.is_file());
    let snap1 = res1.snapshot.ok_or("missing snapshot")?;
    assert!(!snap1.existed_before);
    mgr.restore_snapshot(&snap1.id, None)?;
    assert!(!cursor_path.exists());

    // 场景 B：新建文件后用户追加了自定义配置键，回滚仅剥离网关条目并保留用户键
    let res2 = mgr.apply_client("cursor", None, "qingya", false)?;
    let snap2 = res2.snapshot.ok_or("missing snapshot 2")?;
    let mut doc: serde_json::Value = serde_json::from_str(&fs::read_to_string(&cursor_path)?)?;
    if let Some(obj) = doc.as_object_mut() {
        obj.insert(
            String::from("customUserKey"),
            serde_json::Value::String(String::from("keep-me")),
        );
    }
    fs::write(&cursor_path, serde_json::to_string_pretty(&doc)?)?;
    mgr.restore_snapshot(&snap2.id, None)?;
    assert!(cursor_path.is_file());
    let after: serde_json::Value = serde_json::from_str(&fs::read_to_string(&cursor_path)?)?;
    assert_eq!(
        after.get("customUserKey").and_then(serde_json::Value::as_str),
        Some("keep-me")
    );
    assert!(after.get("mcpServers").is_none());

    // 路径穿越 target_path 必须被白名单拒绝
    assert!(mgr
        .apply_client("cursor", Some("/tmp/../etc/passwd"), "qingya", false)
        .is_err());

    Ok(())
}

#[cfg(unix)]
#[test]
fn apply_client_preserves_dotfile_symlink() -> TestResult {
    use std::os::unix::fs::symlink;

    let dir = tempfile::tempdir()?;
    let env = ClientEnv::for_test_root(dir.path());
    let real_file = dir.path().join("dotfiles").join("cursor-mcp.json");
    if let Some(parent) = real_file.parent() {
        fs::create_dir_all(parent)?;
    }
    fs::write(&real_file, r#"{"mcpServers":{"other":{"command":"echo"}}}"#)?;

    let cursor_path = env.home_dir.join(".cursor").join("mcp.json");
    if let Some(parent) = cursor_path.parent() {
        fs::create_dir_all(parent)?;
    }
    symlink(&real_file, &cursor_path)?;

    let mgr = LocalClientDialectManager::new(
        env,
        dir.path().join("snapshots"),
        String::from("m1"),
        String::from("http://127.0.0.1:18790/mcp"),
        String::from("qy_ent_0123456789abcdef0123456789abcdef"),
    );
    let res = mgr.apply_client("cursor", None, "qingya", false)?;
    assert!(res.configured);
    assert!(fs::symlink_metadata(&cursor_path)?.file_type().is_symlink());
    let real_content = fs::read_to_string(&real_file)?;
    assert!(real_content.contains("\"qingya\""));
    assert!(real_content.contains("\"other\""));
    Ok(())
}
