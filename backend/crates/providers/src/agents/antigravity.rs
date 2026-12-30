//! Antigravity `transcript.jsonl`、`conversation_summaries.db` 与 Protobuf `conversations/<id>.db` 元数据、用量与上下文提取器。

use std::fs::{self, File};
use std::io::{BufRead, BufReader, Read};
use std::path::{Path, PathBuf};

use core_types::common::{now_timestamp_ms, TimestampMs};
use core_types::usage::{
    extract_thinking_level_from_model, sanitize_thinking_level, ContextBreakdownSource,
    SessionContextBreakdown, UsageEvent,
};
use foldhash::{HashMap, HashMapExt};
use serde_json::Value;
use url::Url;

use crate::antigravity_pb::{
    load_antigravity_conv_timing, parse_antigravity_native_context_breakdown,
};
use crate::context_estimate::{
    estimate_text_tokens, reconcile_context_breakdown, ContextBucketAccumulator,
    MAX_CONTEXT_SCAN_BYTES,
};
use crate::summary::{choose_preferred_session_title, has_cjk};
use crate::usage_common::{
    file_mtime_ms, first_i64, first_str, open_readonly_sqlite, parse_flexible_timestamp_ms,
    parse_time_field_ms, probe_sqlite_fingerprint, read_jsonl_incremental, sanitize_response_model,
    sqlite_column_exists, sqlite_table_exists, stat_with_wal, SqliteFingerprint,
};
use crate::ProviderError;

/// `conversation_summaries.db` 中单条对话的元数据快照（同时供状态引擎与用量归集使用）。
#[derive(Debug, Clone, Default)]
pub struct AntigravityConvMeta {
    pub conversation_id: String,
    pub cwd: String,
    pub title: String,
    pub agent_name: String,
    pub parent_conversation_id: String,
    pub status: String,
    pub not_fully_idle: bool,
    pub has_not_fully_idle_col: bool,
    pub killed: bool,
    pub last_modified_ms: TimestampMs,
}

/// 收集 Antigravity 全部根目录下 `<brain>/<convID>/.system_generated/logs/transcript.jsonl` 文件。
pub fn collect_antigravity_usage_files(roots: &[PathBuf]) -> Vec<PathBuf> {
    let mut out = Vec::new();
    for root in roots {
        let brain_dir = if root
            .file_name()
            .and_then(|n| n.to_str())
            .is_some_and(|n| n.eq_ignore_ascii_case("brain"))
        {
            root.clone()
        } else {
            let sub = root.join("brain");
            if sub.is_dir() { sub } else { continue }
        };
        let Ok(entries) = fs::read_dir(&brain_dir) else {
            continue;
        };
        for entry in entries.flatten() {
            let p = entry.path();
            if !fs::metadata(&p).is_ok_and(|m| m.is_dir()) {
                continue;
            }
            let transcript = p.join(".system_generated").join("logs").join("transcript.jsonl");
            if fs::metadata(&transcript).is_ok_and(|m| m.is_file()) {
                out.push(transcript);
            }
        }
    }
    out.sort();
    out.dedup();
    out
}

/// 从 `.../brain/<convID>/.system_generated/logs/transcript.jsonl` 推导 `<convID>` 与应用根目录 `<appDir>`。
pub fn antigravity_conv_and_app_dir(transcript_path: &Path) -> Option<(String, PathBuf)> {
    let logs_dir = transcript_path.parent()?;
    let sys_dir = logs_dir.parent()?;
    let conv_dir = sys_dir.parent()?;
    let conv_id = conv_dir.file_name()?.to_str()?.trim().to_owned();
    if conv_id.is_empty() {
        return None;
    }
    let brain_dir = conv_dir.parent()?;
    let app_dir = brain_dir.parent()?.to_path_buf();
    Some((conv_id, app_dir))
}

/// 计算 Antigravity 上下文变更复合指纹（合并 `transcript.jsonl` 与兄弟 `conversations/<id>.db` + `-wal`）。
pub fn antigravity_context_signature(transcript_path: &Path) -> Option<(i64, u64)> {
    let meta = fs::metadata(transcript_path).ok()?;
    let mut mod_ns = crate::usage_common::file_mtime_ns(&meta);
    let mut size = meta.len();
    if let Some((conv_id, app_dir)) = antigravity_conv_and_app_dir(transcript_path) {
        let conv_db = app_dir.join("conversations").join(format!("{conv_id}.db"));
        if let Some(st) = stat_with_wal(&conv_db) {
            mod_ns = mod_ns.max(st.max_mod_ns());
            size = size.saturating_add(st.combined_size());
        }
    }
    Some((mod_ns, size))
}

/// 跨多个 Antigravity 槽位根目录加载并合并 `conversation_summaries.db` 元数据（较新的 `last_modified_time` 胜出）。
pub fn load_antigravity_meta_across_roots(
    roots: &[PathBuf],
    fp_cache: &mut HashMap<PathBuf, (SqliteFingerprint, HashMap<String, AntigravityConvMeta>)>,
    now_ms: TimestampMs,
) -> HashMap<String, AntigravityConvMeta> {
    let mut merged: HashMap<String, AntigravityConvMeta> = HashMap::with_capacity(64);
    let mut parent_edges: HashMap<String, String> = HashMap::with_capacity(32);

    for root in roots {
        let app_dir = if root
            .file_name()
            .and_then(|n| n.to_str())
            .is_some_and(|n| n.eq_ignore_ascii_case("brain"))
        {
            root.parent().unwrap_or(root)
        } else {
            root.as_path()
        };
        let db_path = app_dir.join("conversation_summaries.db");
        if !db_path.is_file() {
            continue;
        }

        let prev_fp = fp_cache.get(&db_path).map(|(fp, _)| fp);
        let Some((next_fp, changed)) = probe_sqlite_fingerprint(&db_path, prev_fp, now_ms) else {
            continue;
        };

        if changed {
            let loaded = read_single_antigravity_summaries_db(&db_path);
            if fp_cache.len() >= 512 && !fp_cache.contains_key(&db_path) {
                let drop_count = (fp_cache.len() / 4).max(1);
                let mut entries: Vec<(i64, PathBuf)> = fp_cache
                    .iter()
                    .map(|(p, (fp, _))| (fp.mod_ns.max(fp.wal_mod_ns), p.clone()))
                    .collect();
                entries.sort_by_key(|(mtime_ns, _)| *mtime_ns);
                for (_, old_path) in entries.into_iter().take(drop_count) {
                    fp_cache.remove(&old_path);
                }
            }
            fp_cache.insert(db_path.clone(), (next_fp, loaded));
        }

        if let Some((_, db_rows)) = fp_cache.get(&db_path) {
            for (cid, row) in db_rows {
                if !row.parent_conversation_id.is_empty() {
                    parent_edges.insert(cid.clone(), row.parent_conversation_id.clone());
                }
                let replace = match merged.get(cid) {
                    None => true,
                    Some(prev) => row.last_modified_ms >= prev.last_modified_ms,
                };
                if replace {
                    merged.insert(cid.clone(), row.clone());
                }
            }
        }
    }

    // 多跳父链归集到根对话（最多 8 跳含环保护），并让缺失 cwd 的子代理继承根对话 cwd。
    let keys: Vec<String> = merged.keys().cloned().collect();
    for cid in keys {
        let root_id = crate::agents::opencode_family::resolve_root_parent(&cid, &parent_edges);
        if !root_id.is_empty() {
            let root_cwd = merged.get(&root_id).map(|m| m.cwd.clone()).unwrap_or_default();
            if let Some(entry) = merged.get_mut(&cid) {
                entry.parent_conversation_id = root_id;
                if entry.cwd.is_empty() && !root_cwd.is_empty() {
                    entry.cwd = root_cwd;
                }
            }
        }
    }

    merged
}

fn read_single_antigravity_summaries_db(db_path: &Path) -> HashMap<String, AntigravityConvMeta> {
    let mut out = HashMap::new();
    let Ok(conn) = open_readonly_sqlite(db_path) else {
        return out;
    };
    if !sqlite_table_exists(&conn, "conversation_summaries") {
        return out;
    }

    let has_ws = sqlite_column_exists(&conn, "conversation_summaries", "workspace_uris");
    let has_title = sqlite_column_exists(&conn, "conversation_summaries", "title");
    let has_agent = sqlite_column_exists(&conn, "conversation_summaries", "agent_name");
    let has_parent = sqlite_column_exists(&conn, "conversation_summaries", "parent_conversation_id");
    let has_status = sqlite_column_exists(&conn, "conversation_summaries", "status");
    let has_nfi = sqlite_column_exists(&conn, "conversation_summaries", "not_fully_idle");
    let has_killed = sqlite_column_exists(&conn, "conversation_summaries", "killed");
    let has_lmt = sqlite_column_exists(&conn, "conversation_summaries", "last_modified_time");

    let sql = format!(
        "SELECT conversation_id, {}, {}, {}, {}, {}, {}, {}, {} FROM conversation_summaries",
        if has_ws { "COALESCE(workspace_uris, '')" } else { "''" },
        if has_title { "COALESCE(title, '')" } else { "''" },
        if has_agent { "COALESCE(agent_name, '')" } else { "''" },
        if has_parent { "COALESCE(parent_conversation_id, '')" } else { "''" },
        if has_status { "COALESCE(status, '')" } else { "''" },
        if has_nfi { "COALESCE(CAST(not_fully_idle AS TEXT), '')" } else { "''" },
        if has_killed { "COALESCE(CAST(killed AS TEXT), '')" } else { "''" },
        if has_lmt { "COALESCE(CAST(last_modified_time AS TEXT), '')" } else { "''" },
    );

    if let Ok(mut stmt) = conn.prepare(&sql) {
        if let Ok(rows) = stmt.query_map([], |row| {
            Ok((
                row.get::<_, String>(0)?,
                row.get::<_, String>(1)?,
                row.get::<_, String>(2)?,
                row.get::<_, String>(3)?,
                row.get::<_, String>(4)?,
                row.get::<_, String>(5)?,
                row.get::<_, String>(6)?,
                row.get::<_, String>(7)?,
                row.get::<_, String>(8)?,
            ))
        }) {
            for (cid, ws, title, agent_name, parent_id, status, nfi, killed, lmt) in rows.flatten()
            {
                let cid_clean = cid.trim().to_owned();
                if cid_clean.is_empty() {
                    continue;
                }
                let meta = AntigravityConvMeta {
                    conversation_id: cid_clean.clone(),
                    cwd: first_workspace_path_from_uris(&ws),
                    title: title.trim().to_owned(),
                    agent_name: agent_name.trim().to_owned(),
                    parent_conversation_id: parent_id.trim().to_owned(),
                    status: status.trim().to_owned(),
                    not_fully_idle: parse_sqlite_bool(&nfi),
                    has_not_fully_idle_col: has_nfi,
                    killed: parse_sqlite_bool(&killed),
                    last_modified_ms: parse_flexible_timestamp_ms(&lmt).unwrap_or(0),
                };
                out.insert(cid_clean, meta);
            }
        }
    }

    if sqlite_table_exists(&conn, "conversation_parents") {
        if let Ok(mut stmt) = conn.prepare(
            "SELECT conversation_id, parent_id FROM conversation_parents WHERE parent_id IS NOT NULL AND parent_id != ''",
        ) {
            if let Ok(rows) = stmt.query_map([], |row| {
                Ok((row.get::<_, String>(0)?, row.get::<_, String>(1)?))
            }) {
                for (cid, pid) in rows.flatten() {
                    let cid_c = cid.trim().to_owned();
                    let pid_c = pid.trim().to_owned();
                    if cid_c.is_empty() || pid_c.is_empty() {
                        continue;
                    }
                    let entry = out.entry(cid_c.clone()).or_insert_with(|| AntigravityConvMeta {
                        conversation_id: cid_c,
                        ..AntigravityConvMeta::default()
                    });
                    if entry.parent_conversation_id.is_empty() {
                        entry.parent_conversation_id = pid_c;
                    }
                }
            }
        }
    }

    out
}

fn parse_sqlite_bool(raw: &str) -> bool {
    matches!(
        raw.trim().to_ascii_lowercase().as_str(),
        "1" | "true" | "yes" | "t"
    )
}

/// 从 JSON 数组或逗号分隔的 `workspace_uris` 解析首个本地文件路径（Windows 上剥离 `/C:/` 前导斜杠）。
pub fn first_workspace_path_from_uris(raw: &str) -> String {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return String::new();
    }
    let uris: Vec<String> = if trimmed.starts_with('[') {
        serde_json::from_str::<Vec<String>>(trimmed).unwrap_or_default()
    } else {
        trimmed.split(',').map(|s| s.trim().to_owned()).collect()
    };
    for uri in uris {
        let u = uri.trim();
        if u.is_empty() {
            continue;
        }
        if u.to_ascii_lowercase().starts_with("file://") {
            if let Ok(parsed) = Url::parse(u) {
                let mut path_str = parsed.path().to_owned();
                if let Ok(decoded) = urlencoding_decode(&path_str) {
                    path_str = decoded;
                }
                // 识别 `/C:/...` 形式并去掉 Windows 盘符前导斜杠。
                let bytes = path_str.as_bytes();
                if bytes.len() >= 3
                    && bytes.first() == Some(&b'/')
                    && bytes.get(1).is_some_and(u8::is_ascii_alphabetic)
                    && bytes.get(2) == Some(&b':')
                {
                    return path_str.get(1..).unwrap_or(&path_str).to_owned();
                }
                if !path_str.is_empty() {
                    return path_str;
                }
            }
        } else {
            return u.to_owned();
        }
    }
    String::new()
}

fn urlencoding_decode(input: &str) -> Result<String, std::string::FromUtf8Error> {
    let bytes = input.as_bytes();
    let mut out = Vec::with_capacity(bytes.len());
    let mut i = 0_usize;
    while i < bytes.len() {
        if bytes.get(i) == Some(&b'%') {
            if let (Some(h1), Some(h2)) = (bytes.get(i + 1), bytes.get(i + 2)) {
                let hex_str = [*h1, *h2];
                if let Ok(s) = std::str::from_utf8(&hex_str) {
                    if let Ok(val) = u8::from_str_radix(s, 16) {
                        out.push(val);
                        i = i.saturating_add(3);
                        continue;
                    }
                }
            }
        }
        if let Some(&b) = bytes.get(i) {
            out.push(b);
        }
        i = i.saturating_add(1);
    }
    String::from_utf8(out)
}

/// 探测 `transcript.jsonl` 前 24 行 / 64 KiB 中的首条用户提示词（供中文标题优先策略使用）。
pub fn first_antigravity_user_prompt(transcript_path: &Path) -> String {
    let Ok(file) = File::open(transcript_path) else {
        return String::new();
    };
    let mut reader = BufReader::new(file.take(64 * 1024));
    let mut line = String::new();
    for _ in 0..24 {
        line.clear();
        let Ok(n) = reader.read_line(&mut line) else {
            break;
        };
        if n == 0 {
            break;
        }
        let trimmed = line.trim();
        if trimmed.is_empty() {
            continue;
        }
        let Ok(Value::Object(rec)) = serde_json::from_str::<Value>(trimmed) else {
            continue;
        };
        let typ = rec
            .get("type")
            .and_then(Value::as_str)
            .unwrap_or("")
            .to_ascii_lowercase();
        let role = rec
            .get("role")
            .and_then(Value::as_str)
            .unwrap_or("")
            .to_ascii_lowercase();
        if typ == "user" || typ == "user_input" || role == "user" {
            if let Some(txt) = first_str(&rec, &["content", "text", "prompt"]) {
                return txt;
            }
        }
    }
    String::new()
}

/// 增量解析 Antigravity `transcript.jsonl` 并融合 `conversation_summaries.db` 与 Protobuf 计时元数据。
pub fn parse_antigravity_usage_file_with_meta(
    transcript_path: &Path,
    from_offset: u64,
    last_cwd: &str,
    last_parent: &str,
    meta: Option<&AntigravityConvMeta>,
    line_buf: &mut String,
) -> Result<(Vec<UsageEvent>, u64, u64, String, String), ProviderError> {
    let (conv_id, app_dir) = antigravity_conv_and_app_dir(transcript_path).unwrap_or_else(|| {
        let stem = transcript_path
            .file_stem()
            .and_then(|s| s.to_str())
            .unwrap_or("unknown")
            .to_owned();
        (stem, transcript_path.parent().unwrap_or(Path::new(".")).to_path_buf())
    });

    let conv_db = app_dir.join("conversations").join(format!("{conv_id}.db"));
    let pb_timings = load_antigravity_conv_timing(&conv_db).unwrap_or_default();

    let cur_cwd = meta
        .map(|m| m.cwd.as_str())
        .filter(|s| !s.is_empty())
        .unwrap_or(last_cwd)
        .to_owned();
    let cur_parent = meta
        .map(|m| m.parent_conversation_id.as_str())
        .filter(|s| !s.is_empty() && *s != conv_id)
        .unwrap_or(last_parent)
        .to_owned();

    let session_title = if cur_parent.is_empty() {
        let db_title = meta.map(|m| m.title.as_str()).unwrap_or("");
        if db_title.is_empty() || !has_cjk(db_title) {
            let prompt = first_antigravity_user_prompt(transcript_path);
            choose_preferred_session_title(db_title, &prompt, 48)
        } else {
            choose_preferred_session_title(db_title, "", 48)
        }
    } else {
        String::new()
    };

    let mut events = Vec::new();
    let mut expect_turn_start = false;

    let (new_offset, file_size) =
        read_jsonl_incremental(transcript_path, from_offset, line_buf, |line_start, line| {
            let has_tok = line.contains("input_tokens") || line.contains("output_tokens");
            if !has_tok {
                if line.contains("\"user\"") || line.contains("USER_INPUT") || line.contains("user_input") {
                    if let Ok(Value::Object(rec)) = serde_json::from_str::<Value>(line) {
                        let typ = rec
                            .get("type")
                            .and_then(Value::as_str)
                            .unwrap_or("")
                            .to_ascii_lowercase();
                        let role = rec
                            .get("role")
                            .and_then(Value::as_str)
                            .unwrap_or("")
                            .to_ascii_lowercase();
                        if typ == "user" || typ == "user_input" || role == "user" {
                            expect_turn_start = true;
                        }
                    }
                }
                return;
            }

            let Ok(Value::Object(rec)) = serde_json::from_str::<Value>(line) else {
                return;
            };
            let in_tok = first_i64(&rec, &["input_tokens"]).unwrap_or(0).max(0);
            let out_tok = first_i64(&rec, &["output_tokens"]).unwrap_or(0).max(0);
            let ch = first_i64(&rec, &["cache_read_tokens"]).unwrap_or(0).max(0);
            let cw = first_i64(&rec, &["cache_write_tokens"]).unwrap_or(0).max(0);
            let re = first_i64(&rec, &["reasoning_tokens"]).unwrap_or(0).max(0);
            if in_tok == 0 && out_tok == 0 && ch == 0 && cw == 0 && re == 0 {
                return;
            }

            let step_idx = first_i64(&rec, &["step_index"]);
            let step_key = match step_idx {
                Some(si) => format!("step:{si}"),
                None => format!("off:{line_start}"),
            };
            // 路径无关去重键：旧版 ~/.gemini/antigravity-cli 与 Orca agy-sessions/<slot> 产出一致去重键。
            let dedupe_key = format!("antigravity:{conv_id}:{step_key}");

            let mut dur_ms = first_i64(&rec, &["duration_ms", "latency_ms"])
                .unwrap_or(0)
                .max(0);
            let mut ttft_ms = first_i64(&rec, &["ttft_ms", "time_to_first_token_ms"])
                .unwrap_or(0)
                .max(0);
            let mut stream_ms = first_i64(&rec, &["streaming_ms", "generation_ms"])
                .unwrap_or(0)
                .max(0);
            let mut resp_model = first_str(&rec, &["response_model", "served_model"])
                .as_deref()
                .and_then(sanitize_response_model);

            if let Some(si) = step_idx {
                if let Some(pb) = pb_timings.get(&si) {
                    if dur_ms == 0 {
                        dur_ms = pb.duration_ms;
                    }
                    if ttft_ms == 0 {
                        ttft_ms = pb.ttft_ms;
                    }
                    if stream_ms == 0 {
                        stream_ms = pb.streaming_ms;
                    }
                    if resp_model.is_none() {
                        resp_model = pb.response_model.clone();
                    }
                }
            }

            let model = first_str(&rec, &["model"])
                .or_else(|| resp_model.clone())
                .unwrap_or_else(|| String::from("unknown"));
            let thinking_level = first_str(&rec, &["thinking_level", "reasoning_effort"])
                .and_then(|s| sanitize_thinking_level(&s))
                .or_else(|| extract_thinking_level_from_model(&model));
            let occurred_at_ms = parse_time_field_ms(&rec, "created_at")
                .or_else(|| parse_time_field_ms(&rec, "timestamp"))
                .unwrap_or_else(now_timestamp_ms);

            let is_turn_start = std::mem::take(&mut expect_turn_start);

            events.push(UsageEvent {
                dedupe_key,
                machine_id: None,
                agent: String::from("antigravity"),
                account_key: None,
                model: Some(model),
                response_model: resp_model,
                thinking_level,
                session_id: Some(conv_id.clone()),
                parent_session_id: (!cur_parent.is_empty()).then(|| cur_parent.clone()),
                session_title: (!session_title.is_empty()).then(|| session_title.clone()),
                cwd: (!cur_cwd.is_empty()).then(|| cur_cwd.clone()),
                occurred_at_ms,
                input_tokens: in_tok,
                output_tokens: out_tok,
                reasoning_tokens: re,
                cache_write_tokens: cw,
                cache_write_1h_tokens: 0,
                cache_read_tokens: ch,
                reported_cost_usd: None,
                duration_ms: dur_ms,
                ttft_ms,
                streaming_ms: stream_ms,
                is_turn_start,
            });
        })?;

    Ok((events, new_offset, file_size, cur_cwd, cur_parent))
}

/// 提取 Antigravity 上下文窗口快照：优先解析 `conversations/<id>.db` 原生 Protobuf，缺失时回落 `transcript.jsonl` 估算。
pub fn parse_antigravity_context_breakdown(
    transcript_path: &Path,
    now_ms: TimestampMs,
    line_buf: &mut String,
) -> Result<Option<SessionContextBreakdown>, ProviderError> {
    let Some((conv_id, app_dir)) = antigravity_conv_and_app_dir(transcript_path) else {
        return Ok(None);
    };
    let conv_db = app_dir.join("conversations").join(format!("{conv_id}.db"));
    if conv_db.is_file() {
        // SQLite 锁冲突/IO 错误必须向上传播，阻止 UsageSyncer 提前推进 context_mod_ns。
        if let Some(native) =
            parse_antigravity_native_context_breakdown(&conv_db, &conv_id, now_ms)?
        {
            return Ok(Some(native));
        }
    }

    let meta = fs::metadata(transcript_path).map_err(|source| ProviderError::Io {
        path: transcript_path.to_path_buf(),
        source,
    })?;
    if meta.len() == 0 || meta.len() > MAX_CONTEXT_SCAN_BYTES {
        return Ok(None);
    }

    let file = File::open(transcript_path).map_err(|source| ProviderError::Io {
        path: transcript_path.to_path_buf(),
        source,
    })?;
    let mut reader = BufReader::new(file);
    let mut acc = ContextBucketAccumulator::default();
    let mut anchor = 0_i64;
    let mut latest_model = String::new();
    let mut latest_ts = file_mtime_ms(&meta);

    loop {
        line_buf.clear();
        let n = reader
            .read_line(line_buf)
            .map_err(|source| ProviderError::Io {
                path: transcript_path.to_path_buf(),
                source,
            })?;
        if n == 0 {
            break;
        }
        let trimmed = line_buf.trim();
        if trimmed.is_empty() {
            continue;
        }
        let Ok(Value::Object(rec)) = serde_json::from_str::<Value>(trimmed) else {
            continue;
        };
        if let Some(ts) = parse_time_field_ms(&rec, "created_at")
            .or_else(|| parse_time_field_ms(&rec, "timestamp"))
        {
            latest_ts = latest_ts.max(ts);
        }
        if let Some(m) = first_str(&rec, &["model", "response_model"]) {
            latest_model = m;
        }
        let in_tok = first_i64(&rec, &["input_tokens"]).unwrap_or(0).max(0);
        let cr = first_i64(&rec, &["cache_read_tokens"]).unwrap_or(0).max(0);
        let cw = first_i64(&rec, &["cache_write_tokens"]).unwrap_or(0).max(0);
        let sum = in_tok.saturating_add(cr).saturating_add(cw);
        if sum > 0 {
            anchor = sum;
        }

        let typ = rec
            .get("type")
            .and_then(Value::as_str)
            .unwrap_or("")
            .to_ascii_lowercase();
        let txt = first_str(&rec, &["content", "text", "prompt"]).unwrap_or_default();
        if !txt.is_empty() {
            let toks = estimate_text_tokens(&txt);
            if typ == "user" || typ == "user_input" {
                acc.add_user_text_tokens(&txt);
            } else if typ.contains("tool") {
                acc.tool_results = acc.tool_results.saturating_add(toks);
            } else {
                acc.assistant_replies = acc.assistant_replies.saturating_add(toks);
            }
        }
    }

    let mut snap = SessionContextBreakdown {
        agent: String::from("antigravity"),
        session_id: conv_id,
        model: (!latest_model.is_empty()).then_some(latest_model),
        context_used: 0,
        context_limit: 0,
        request_budget: 0,
        source: ContextBreakdownSource::Estimated,
        updated_at_ms: latest_ts,
        tool_results: 0,
        assistant_replies: 0,
        subagent_notices: 0,
        system_tools: 0,
        user_rules: 0,
        system_prompt: 0,
        compaction_summary: 0,
        skills: 0,
        mcp_tools: 0,
        user_messages: 0,
        system_overhead: 0,
    };
    acc.copy_into(&mut snap);
    Ok(reconcile_context_breakdown(&mut snap, anchor, true).then_some(snap))
}

#[cfg(test)]
mod tests {
    use std::fs;

    use foldhash::{HashMap, HashMapExt};

    use super::{
        first_workspace_path_from_uris, load_antigravity_meta_across_roots,
        parse_antigravity_usage_file_with_meta,
    };

    #[test]
    fn antigravity_multislot_migration_dedupe_and_newer_meta_wins(
    ) -> Result<(), Box<dyn std::error::Error>> {
        let dir = tempfile::tempdir()?;
        let legacy_root = dir.path().join("legacy");
        let orca_slot = dir.path().join("orca-slot");
        fs::create_dir_all(
            legacy_root
                .join("brain")
                .join("conv-99")
                .join(".system_generated")
                .join("logs"),
        )?;
        fs::create_dir_all(
            orca_slot
                .join("brain")
                .join("conv-99")
                .join(".system_generated")
                .join("logs"),
        )?;

        let line = "{\"type\":\"user_input\",\"content\":\"优化用量扫描性能\"}\n{\"step_index\":2,\"model\":\"gemini-3-pro\",\"input_tokens\":500,\"output_tokens\":100,\"cache_read_tokens\":1500,\"created_at\":\"2026-12-14T10:00:00Z\"}\n";
        let tr_legacy = legacy_root
            .join("brain")
            .join("conv-99")
            .join(".system_generated")
            .join("logs")
            .join("transcript.jsonl");
        let tr_orca = orca_slot
            .join("brain")
            .join("conv-99")
            .join(".system_generated")
            .join("logs")
            .join("transcript.jsonl");
        fs::write(&tr_legacy, line)?;
        fs::write(&tr_orca, line)?;

        // 两个槽位均有 conversation_summaries.db，orca_slot 修改时间更新，必须胜出。
        for (root, title, ts) in [
            (&legacy_root, "Old English Title", "2026-12-10T10:00:00Z"),
            (&orca_slot, "New English Title", "2026-12-14T12:00:00Z"),
        ] {
            let conn = rusqlite::Connection::open(root.join("conversation_summaries.db"))?;
            conn.execute(
                "CREATE TABLE conversation_summaries (conversation_id TEXT PRIMARY KEY, workspace_uris TEXT, title TEXT, last_modified_time TEXT)",
                [],
            )?;
            conn.execute(
                "INSERT INTO conversation_summaries VALUES ('conv-99', '[\"file:///C:/work/proj\"]', ?1, ?2)",
                rusqlite::params![title, ts],
            )?;
        }

        let mut fp_cache = HashMap::new();
        let meta_map = load_antigravity_meta_across_roots(
            &[orca_slot, legacy_root],
            &mut fp_cache,
            1_765_720_000_000,
        );
        let meta = meta_map.get("conv-99").ok_or("missing conv meta")?;
        assert_eq!(meta.title, "New English Title");
        assert_eq!(meta.cwd, "C:/work/proj");
        assert_eq!(
            first_workspace_path_from_uris("[\"file:///home/u/my%20app\"]"),
            "/home/u/my app"
        );

        let mut buf = String::new();
        let (ev_legacy, _, _, _, _) =
            parse_antigravity_usage_file_with_meta(&tr_legacy, 0, "", "", Some(meta), &mut buf)?;
        let (ev_orca, _, _, _, _) =
            parse_antigravity_usage_file_with_meta(&tr_orca, 0, "", "", Some(meta), &mut buf)?;
        assert_eq!(ev_legacy.len(), 1);
        assert_eq!(ev_orca.len(), 1);
        assert_eq!(
            ev_legacy.first().map(|e| &e.dedupe_key),
            ev_orca.first().map(|e| &e.dedupe_key)
        );
        // 中文用户提示词优先于英文自动标题
        assert_eq!(
            ev_orca.first().and_then(|e| e.session_title.as_deref()),
            Some("优化用量扫描性能")
        );
        // Antigravity 从模型名后缀兜底解析思考等级（无后缀时保持 None）。
        assert_eq!(
            ev_orca.first().and_then(|e| e.thinking_level.as_deref()),
            None
        );
        assert_eq!(
            core_types::usage::extract_thinking_level_from_model("gemini-helium-high").as_deref(),
            Some("high")
        );
        assert_eq!(
            core_types::usage::extract_thinking_level_from_model("Gemini 4 Neon (XHigh)").as_deref(),
            Some("xhigh")
        );
        Ok(())
    }
}
