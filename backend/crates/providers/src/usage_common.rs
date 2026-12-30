//! 用量采集公共基础设施：只读 SQLite+WAL 探测、2 秒热表头 44 字节计数器检查、Zstd 解压、零分配增量 JSONL 扫描与五维词元归一化。

use std::collections::BTreeMap;
use std::fs::{self, File};
use std::io::{BufRead, BufReader, Read, Seek, SeekFrom};
use std::path::{Path, PathBuf};
use std::time::{Duration, UNIX_EPOCH};

use chrono::{DateTime, NaiveDate, NaiveDateTime, Utc};
use rusqlite::{Connection, OpenFlags};
use ruzstd::decoding::errors::{FrameDecoderError, ReadFrameHeaderError};
use ruzstd::decoding::{BlockDecodingStrategy, FrameDecoder};
use serde::{Deserialize, Serialize};
use serde_json::{Map, Value};

use crate::ProviderError;

pub const ZSTD_MAGIC: [u8; 4] = [0x28, 0xB5, 0x2F, 0xFD];
pub const DEFAULT_ZSTD_MAX_BYTES: usize = 32 * 1024 * 1024;
pub const DEFAULT_ZSTD_STREAM_MAX_BYTES: usize = 256 * 1024 * 1024;
pub const SQLITE_HOT_CHECK_WINDOW_MS: i64 = 2_000;

/// 判断 4 字节文件头是否为 Zstd 标准帧或可跳过帧魔数（RFC 8878）。
pub const fn is_zstd_magic(magic: [u8; 4]) -> bool {
    matches!(magic, ZSTD_MAGIC)
        || ((magic[0] & 0xF0) == 0x50
            && magic[1] == 0x2A
            && magic[2] == 0x4D
            && magic[3] == 0x18)
}

/// 文件及可选同名 `-wal` 文件的大小与纳秒级修改时间指纹。
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub struct FileWalStat {
    pub size: u64,
    pub mod_ns: i64,
    pub wal_size: u64,
    pub wal_mod_ns: i64,
}

impl FileWalStat {
    pub fn max_mod_ns(&self) -> i64 {
        self.mod_ns.max(self.wal_mod_ns)
    }

    pub fn combined_size(&self) -> u64 {
        self.size.saturating_add(self.wal_size)
    }
}

/// 热写 SQLite 缓存指纹（包含文件头偏移 `24` 变更计数器与偏移 `40` 模式版本号）。
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub struct SqliteFingerprint {
    pub size: u64,
    pub mod_ns: i64,
    pub wal_size: u64,
    pub wal_mod_ns: i64,
    pub change_counter: u32,
    pub schema_cookie: u32,
}

/// Codex 累计 `total_token_usage` 基线快照。
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct CodexTotalBaseline {
    #[serde(default)]
    pub input: i64,
    #[serde(default)]
    pub cached: i64,
    #[serde(default)]
    pub output: i64,
    #[serde(default)]
    pub reasoning: i64,
    #[serde(default)]
    pub valid: bool,
}

/// Codex 跨轮询周期 `task_complete` 耗时回填状态。
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct CodexTurnState {
    #[serde(default)]
    pub expect_turn_start: bool,
    #[serde(default)]
    pub event_count: i64,
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub dedupe_key: String,
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub model: String,
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub thinking_level: String,
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub session_id: String,
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub parent_session_id: String,
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub cwd: String,
    #[serde(default)]
    pub occurred_at_ns: i64,
    #[serde(default)]
    pub input_tokens: i64,
    #[serde(default)]
    pub output_tokens: i64,
    #[serde(default)]
    pub reasoning_tokens: i64,
    #[serde(default)]
    pub cache_hit_tokens: i64,
    #[serde(default)]
    pub is_turn_start: bool,
    #[serde(default)]
    pub first_ttft_ms: i64,
    #[serde(default)]
    pub first_duration_ms: i64,
    /// 本回合开始时间（task_started 事件时间戳，纳秒）。
    #[serde(default)]
    pub turn_start_ns: i64,
    /// 当前步骤的起始锚点（回合开始或上一步工具输出，纳秒）。
    #[serde(default)]
    pub step_start_ns: i64,
    /// 当前步骤内第一条模型输出事件时间（≈ 首字到达，纳秒）。
    #[serde(default)]
    pub step_first_item_ns: i64,
    /// 当前步骤内最后一条模型输出事件时间（≈ 本步结束，纳秒）。
    #[serde(default)]
    pub step_last_item_ns: i64,
    /// 最近一次工具输出事件时间（下一步骤的起点，纳秒）。
    #[serde(default)]
    pub last_tool_output_ns: i64,
}

/// Hermes / Droid / Goose / Zed 累计差值持久化基线。
#[derive(Debug, Clone, Copy, Default, PartialEq, Serialize, Deserialize)]
pub struct CumulativeBaseline {
    #[serde(default)]
    pub input: i64,
    #[serde(default)]
    pub output: i64,
    #[serde(default)]
    pub reasoning: i64,
    #[serde(default)]
    pub cache_read: i64,
    #[serde(default)]
    pub cache_write: i64,
    #[serde(default, skip_serializing_if = "is_zero_f64")]
    pub cost_usd: f64,
}

fn is_zero_f64(v: &f64) -> bool {
    *v == 0.0
}

/// `usage-cursors.json` 中单文件持久化游标条目。
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct FileCursor {
    #[serde(default)]
    pub offset: u64,
    #[serde(default)]
    pub size: u64,
    #[serde(default)]
    pub mod_unix_ns: i64,
    #[serde(default)]
    pub wal_size: u64,
    #[serde(default)]
    pub wal_mod_ns: i64,
    #[serde(default)]
    pub watermark: i64,
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub kind: String,
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub last_model: String,
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub last_thinking_level: String,
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub last_cwd: String,
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub last_parent: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub last_total: Option<CodexTotalBaseline>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub codex_turn: Option<CodexTurnState>,
    #[serde(default)]
    pub context_mod_ns: i64,
    #[serde(default)]
    pub context_size: u64,
}

/// `usage-cursors.json` 顶层持久化结构。
#[derive(Debug, Clone, Default, Serialize, Deserialize)]
pub struct UsageCursorState {
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub server_url: String,
    #[serde(default)]
    pub backfill_done: bool,
    #[serde(default)]
    pub last_discover_unix: i64,
    #[serde(default)]
    pub codex_model_heal_done: bool,
    #[serde(default)]
    pub timing_backfill_version: i32,
    #[serde(default)]
    pub context_backfill_version: i32,
    #[serde(default)]
    pub response_model_backfill_version: i32,
    #[serde(default)]
    pub thinking_level_backfill_version: i32,
    #[serde(default)]
    pub dsh_multiframe_backfill_done: bool,
    #[serde(default)]
    pub files: BTreeMap<String, FileCursor>,
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    pub hermes_totals: BTreeMap<String, CumulativeBaseline>,
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    pub cumulative_totals: BTreeMap<String, CumulativeBaseline>,
}

/// 以严格只读模式打开第三方代理本地 SQLite，绝不触碰或创建 `-wal` / `-shm` 文件。
pub fn open_readonly_sqlite(path: &Path) -> Result<Connection, ProviderError> {
    let flags = OpenFlags::SQLITE_OPEN_READ_ONLY | OpenFlags::SQLITE_OPEN_NO_MUTEX;
    let conn = Connection::open_with_flags(path, flags)?;
    conn.busy_timeout(Duration::from_millis(2_000))?;
    conn.pragma_update(None, "query_only", "ON")?;
    let _ping: i64 = conn.query_row("SELECT 1", [], |row| row.get(0))?;
    Ok(conn)
}

/// 读取文件及其可选同名 `-wal` 侧车文件的大小和纳秒级修改时间。
pub fn stat_with_wal(path: &Path) -> Option<FileWalStat> {
    let meta = fs::metadata(path).ok()?;
    let size = meta.len();
    let mod_ns = file_mtime_ns(&meta);
    let wal_path = PathBuf::from(format!("{}-wal", path.display()));
    let (wal_size, wal_mod_ns) = match fs::metadata(&wal_path) {
        Ok(wm) => (wm.len(), file_mtime_ns(&wm)),
        Err(_) => (0, 0),
    };
    Some(FileWalStat {
        size,
        mod_ns,
        wal_size,
        wal_mod_ns,
    })
}

/// 读取 SQLite 44 字节文件头中的 `file_change_counter`（偏移 24）与 `schema_cookie`（偏移 40）。
pub fn read_sqlite_header_counters(path: &Path) -> Option<(u32, u32)> {
    let mut file = File::open(path).ok()?;
    let mut hdr = [0_u8; 44];
    file.read_exact(&mut hdr).ok()?;
    let cc_bytes: [u8; 4] = hdr.get(24..28)?.try_into().ok()?;
    let sc_bytes: [u8; 4] = hdr.get(40..44)?.try_into().ok()?;
    Some((
        u32::from_be_bytes(cc_bytes),
        u32::from_be_bytes(sc_bytes),
    ))
}

/// WAL 感知 + 2 秒热写窗口 SQLite 文件头计数器探测：避免同一毫秒内原地更新被漏检，冷库零文件打开。
pub fn probe_sqlite_fingerprint(
    path: &Path,
    prev: Option<&SqliteFingerprint>,
    now_ms: i64,
) -> Option<(SqliteFingerprint, bool)> {
    let st = stat_with_wal(path)?;
    let max_mod_ms = st.max_mod_ns() / 1_000_000;
    let is_hot = now_ms.saturating_sub(max_mod_ms) <= SQLITE_HOT_CHECK_WINDOW_MS;

    if let Some(p) = prev {
        let meta_same = p.size == st.size
            && p.mod_ns == st.mod_ns
            && p.wal_size == st.wal_size
            && p.wal_mod_ns == st.wal_mod_ns
            && p.mod_ns != 0;
        if meta_same && !is_hot {
            return Some((*p, false));
        }
        if meta_same && is_hot {
            if st.wal_size > 0 {
                let (cc, sc) = read_sqlite_header_counters(path)
                    .unwrap_or((p.change_counter, p.schema_cookie));
                let next = SqliteFingerprint {
                    size: st.size,
                    mod_ns: st.mod_ns,
                    wal_size: st.wal_size,
                    wal_mod_ns: st.wal_mod_ns,
                    change_counter: cc,
                    schema_cookie: sc,
                };
                return Some((next, true));
            }
            if let Some((cc, sc)) = read_sqlite_header_counters(path) {
                let next = SqliteFingerprint {
                    size: st.size,
                    mod_ns: st.mod_ns,
                    wal_size: st.wal_size,
                    wal_mod_ns: st.wal_mod_ns,
                    change_counter: cc,
                    schema_cookie: sc,
                };
                let changed = cc != p.change_counter || sc != p.schema_cookie;
                return Some((next, changed));
            }
        }
    }

    let (cc, sc) = read_sqlite_header_counters(path).unwrap_or((0, 0));
    let next = SqliteFingerprint {
        size: st.size,
        mod_ns: st.mod_ns,
        wal_size: st.wal_size,
        wal_mod_ns: st.wal_mod_ns,
        change_counter: cc,
        schema_cookie: sc,
    };
    Some((next, true))
}

/// 检查 SQLite 数据库是否存在指定表。
pub fn sqlite_table_exists(conn: &Connection, table: &str) -> bool {
    let res: Result<i64, _> = conn.query_row(
        "SELECT 1 FROM sqlite_master WHERE type='table' AND name=?1 LIMIT 1",
        [table],
        |row| row.get(0),
    );
    res.is_ok()
}

/// 检查 SQLite 指定表是否包含指定列（仅允许安全标识符字符以防拼接注入）。
pub fn sqlite_column_exists(conn: &Connection, table: &str, column: &str) -> bool {
    if !is_safe_sqlite_ident(table) || column.trim().is_empty() {
        return false;
    }
    let sql = format!("PRAGMA table_info({table})");
    let Ok(mut stmt) = conn.prepare(&sql) else {
        return false;
    };
    let Ok(rows) = stmt.query_map([], |row| row.get::<_, String>(1)) else {
        return false;
    };
    for name in rows.flatten() {
        if name.eq_ignore_ascii_case(column) {
            return true;
        }
    }
    false
}

fn is_safe_sqlite_ident(s: &str) -> bool {
    !s.is_empty()
        && s.bytes()
            .all(|b| b.is_ascii_alphanumeric() || b == b'_')
}

/// 兼容多帧拼接与可跳过帧的流式 Zstd 解码器，并记录最后完整帧在源流中的结束字节偏移。
pub struct MultiFrameZstdReader<R: BufRead> {
    source: R,
    decoder: FrameDecoder,
    in_frame: bool,
    eof: bool,
    frames_decoded: usize,
    committed_source_bytes: u64,
}

impl<R: BufRead> MultiFrameZstdReader<R> {
    /// 创建多帧 Zstd 流式解码器并预检首个有效帧头。
    pub fn new(source: R) -> Result<Self, ProviderError> {
        let mut reader = Self::new_lazy(source);
        if !reader
            .advance_to_next_frame()
            .map_err(|err| ProviderError::Decompress(format!("初始化 Zstd 解码器失败: {err}")))?
        {
            return Err(ProviderError::Decompress(String::from("Zstd 输入流为空")));
        }
        Ok(reader)
    }

    /// 创建惰性多帧 Zstd 流式解码器（适用于增量尾扫，允许从恰好位于 EOF 的偏移处启动）。
    pub fn new_lazy(source: R) -> Self {
        Self {
            source,
            decoder: FrameDecoder::new(),
            in_frame: false,
            eof: false,
            frames_decoded: 0,
            committed_source_bytes: 0,
        }
    }

    /// 返回已完成解码的所有完整帧（含已跳过帧）在当前源流中消耗的总字节数。
    pub const fn committed_source_bytes(&self) -> u64 {
        self.committed_source_bytes
    }

    fn advance_to_next_frame(&mut self) -> std::io::Result<bool> {
        loop {
            if self.source.fill_buf()?.is_empty() {
                self.eof = true;
                return Ok(false);
            }
            match self.decoder.reset(&mut self.source) {
                Ok(()) => {
                    self.in_frame = true;
                    return Ok(true);
                }
                Err(FrameDecoderError::ReadFrameHeaderError(
                    ReadFrameHeaderError::SkipFrame { length, .. },
                )) => {
                    let want = u64::from(length);
                    let skipped = std::io::copy(
                        &mut self.source.by_ref().take(want),
                        &mut std::io::sink(),
                    )?;
                    if skipped < want {
                        return Err(std::io::Error::new(
                            std::io::ErrorKind::UnexpectedEof,
                            "Zstd 可跳过帧在结尾处被截断",
                        ));
                    }
                    self.committed_source_bytes = self
                        .committed_source_bytes
                        .saturating_add(8_u64.saturating_add(want));
                }
                Err(err) => {
                    return Err(std::io::Error::other(err));
                }
            }
        }
    }
}

impl<R: BufRead> Read for MultiFrameZstdReader<R> {
    fn read(&mut self, buf: &mut [u8]) -> std::io::Result<usize> {
        if buf.is_empty() || self.eof {
            return Ok(0);
        }
        loop {
            if !self.in_frame && !self.advance_to_next_frame()? {
                return Ok(0);
            }
            if self.decoder.is_finished() && self.decoder.can_collect() == 0 {
                self.committed_source_bytes = self
                    .committed_source_bytes
                    .saturating_add(self.decoder.bytes_read_from_source());
                self.frames_decoded = self.frames_decoded.saturating_add(1);
                self.in_frame = false;
                continue;
            }
            while self.decoder.can_collect() < buf.len() && !self.decoder.is_finished() {
                let need = buf.len().saturating_sub(self.decoder.can_collect());
                self.decoder
                    .decode_blocks(&mut self.source, BlockDecodingStrategy::UptoBytes(need))
                    .map_err(std::io::Error::other)?;
            }
            let n = self.decoder.read(buf)?;
            if n > 0 {
                if self.decoder.is_finished() && self.decoder.can_collect() == 0 {
                    self.committed_source_bytes = self
                        .committed_source_bytes
                        .saturating_add(self.decoder.bytes_read_from_source());
                    self.frames_decoded = self.frames_decoded.saturating_add(1);
                    self.in_frame = false;
                }
                return Ok(n);
            }
            if self.decoder.is_finished() {
                self.committed_source_bytes = self
                    .committed_source_bytes
                    .saturating_add(self.decoder.bytes_read_from_source());
                self.frames_decoded = self.frames_decoded.saturating_add(1);
                self.in_frame = false;
            }
        }
    }
}

/// 纯 Rust `ruzstd` 有界流式解压 Zstd 字节块（兼容多帧拼接），超出 `max_bytes` 立即拒收防止内存放大。
pub fn decompress_zstd_bytes(data: &[u8], max_bytes: usize) -> Result<Vec<u8>, ProviderError> {
    let decoder = MultiFrameZstdReader::new(std::io::Cursor::new(data))?;
    let mut out = Vec::new();
    let limit = u64::try_from(max_bytes).unwrap_or(u64::MAX);
    decoder
        .take(limit.saturating_add(1))
        .read_to_end(&mut out)
        .map_err(|err| ProviderError::Decompress(format!("Zstd 流解压失败: {err}")))?;
    if out.len() > max_bytes {
        return Err(ProviderError::Decompress(format!(
            "Zstd 解压内容超过上限 {max_bytes} 字节"
        )));
    }
    Ok(out)
}

/// 自动嗅探前 4 字节魔数透明打开明文 JSONL 或多帧拼接 Zstd 压缩 JSONL 文件。
pub fn open_maybe_zstd(
    path: &Path,
    max_bytes: usize,
) -> Result<Box<dyn BufRead>, ProviderError> {
    let mut file = File::open(path).map_err(|source| ProviderError::Io {
        path: path.to_path_buf(),
        source,
    })?;
    let mut magic = [0_u8; 4];
    let n = file.read(&mut magic).map_err(|source| ProviderError::Io {
        path: path.to_path_buf(),
        source,
    })?;
    file.seek(SeekFrom::Start(0))
        .map_err(|source| ProviderError::Io {
            path: path.to_path_buf(),
            source,
        })?;
    let limit = u64::try_from(max_bytes).unwrap_or(u64::MAX);
    if n == 4 && is_zstd_magic(magic) {
        let decoder = MultiFrameZstdReader::new(BufReader::new(file))?;
        return Ok(Box::new(BufReader::new(decoder.take(limit))));
    }
    Ok(Box::new(BufReader::new(file.take(limit))))
}

/// 按字节偏移增量扫描追加写 JSONL：复用调用方 `line_buf`，对尾部未写完的无换行符残行自动回退偏移。
pub fn read_jsonl_incremental<F>(
    path: &Path,
    from_offset: u64,
    line_buf: &mut String,
    mut on_line: F,
) -> Result<(u64, u64), ProviderError>
where
    F: FnMut(u64, &str),
{
    let mut file = File::open(path).map_err(|source| ProviderError::Io {
        path: path.to_path_buf(),
        source,
    })?;
    let file_size = file
        .metadata()
        .map_err(|source| ProviderError::Io {
            path: path.to_path_buf(),
            source,
        })?
        .len();
    let start_offset = if from_offset > file_size {
        0
    } else {
        from_offset
    };
    file.seek(SeekFrom::Start(start_offset))
        .map_err(|source| ProviderError::Io {
            path: path.to_path_buf(),
            source,
        })?;

    let mut reader = BufReader::new(file);
    let mut pos = start_offset;
    loop {
        line_buf.clear();
        let bytes_read = reader
            .read_line(line_buf)
            .map_err(|source| ProviderError::Io {
                path: path.to_path_buf(),
                source,
            })?;
        if bytes_read == 0 {
            break;
        }
        // 尾部无换行符说明宿主代理正写到一半，回退偏移留待下次轮询完整读取。
        if !line_buf.ends_with('\n') {
            break;
        }
        let line_start = pos;
        pos = pos.saturating_add(u64::try_from(bytes_read).unwrap_or(0));
        let trimmed = line_buf.trim();
        if !trimmed.is_empty() {
            on_line(line_start, trimmed);
        }
    }
    Ok((pos, file_size))
}

/// 归一化未命中缓存的新增输入词元：区分 Anthropic 加法口径与 OpenAI/Gemini 包含缓存的减法口径。
pub fn normalize_uncached_input(
    raw_in: i64,
    cache_read: i64,
    cache_write: i64,
    input_includes_cache: bool,
) -> i64 {
    let clamped_in = raw_in.max(0);
    if !input_includes_cache {
        return clamped_in;
    }
    clamped_in
        .saturating_sub(cache_read.max(0))
        .saturating_sub(cache_write.max(0))
        .max(0)
}

/// 归一化互斥输出与推理词元：当渠道的 `raw_out` 内含 `raw_reasoning` 时将其拆分避免双计。
pub fn normalize_disjoint_output(
    raw_out: i64,
    raw_reasoning: i64,
    reasoning_is_subset: bool,
) -> (i64, i64) {
    let out = raw_out.max(0);
    let re = raw_reasoning.max(0);
    if reasoning_is_subset && re > 0 {
        let clamped_re = re.min(out);
        (out.saturating_sub(clamped_re), clamped_re)
    } else {
        (out, re)
    }
}

/// 清洗上游实际服务模型名（过滤空值、`unknown`、`<synthetic>`，并截断至 160 字符）。
pub fn sanitize_response_model(raw: &str) -> Option<String> {
    let trimmed = raw.trim();
    if trimmed.is_empty()
        || trimmed.eq_ignore_ascii_case("unknown")
        || trimmed.eq_ignore_ascii_case("<synthetic>")
    {
        return None;
    }
    let truncated: String = trimmed.chars().take(160).collect();
    Some(truncated)
}

/// 规范化模型标识用于跨渠道与价表匹配。
pub fn normalize_model_id(raw: &str) -> String {
    let lowered = raw.trim().to_ascii_lowercase();
    if lowered.is_empty() || lowered == "unknown" || lowered == "<synthetic>" {
        return String::new();
    }
    let without_provider = lowered
        .rsplit_once('/')
        .map_or(lowered.as_str(), |(_, tail)| tail);
    let without_variant = without_provider
        .split_once(':')
        .map_or(without_provider, |(head, _)| head);
    let mut normalized = without_variant.replace(['@', '.'], "-");
    if let Some(stripped) = normalized.strip_suffix("[1m]") {
        normalized = stripped.to_owned();
    }

    let parts: Vec<&str> = normalized.split('-').collect();
    if parts.len() >= 2 {
        if let Some(last) = parts.last() {
            if last.len() == 8 && last.bytes().all(|b| b.is_ascii_digit()) {
                let keep_len = parts.len().saturating_sub(1);
                normalized = parts.get(..keep_len).unwrap_or(&[]).join("-");
            }
        }
    }

    while normalized.contains("--") {
        normalized = normalized.replace("--", "-");
    }
    normalized.trim_matches('-').to_owned()
}

pub fn positive_finite_f64(val: f64) -> Option<f64> {
    if val.is_finite() && val > 0.0 {
        Some(val)
    } else {
        None
    }
}

pub fn file_mtime_ns(meta: &fs::Metadata) -> i64 {
    meta.modified()
        .ok()
        .and_then(|t| t.duration_since(UNIX_EPOCH).ok())
        .and_then(|d| i64::try_from(d.as_nanos()).ok())
        .unwrap_or(0)
}

pub fn file_mtime_ms(meta: &fs::Metadata) -> i64 {
    file_mtime_ns(meta) / 1_000_000
}

/// 将任意量级 Unix 整型时间戳（秒 / 毫秒 / 微秒 / 纳秒）转为 UTC 毫秒时间戳。
pub fn unix_smart_time_ms(n: i64) -> Option<i64> {
    if n <= 0 {
        return None;
    }
    let ms = if n > 100_000_000_000_000_000 {
        n / 1_000_000
    } else if n > 100_000_000_000_000 {
        n / 1_000
    } else if n > 100_000_000_000 {
        n
    } else if n > 1_000_000_000 {
        n.saturating_mul(1_000)
    } else {
        return None;
    };
    if ms <= 63_072_000_000 {
        None
    } else {
        Some(ms)
    }
}

pub fn parse_timestamp_str_ms(raw: &str) -> Option<i64> {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return None;
    }
    if let Ok(dt) = DateTime::parse_from_rfc3339(trimmed) {
        let ms = dt.with_timezone(&Utc).timestamp_millis();
        return (ms > 63_072_000_000).then_some(ms);
    }
    for fmt in [
        "%Y-%m-%d %H:%M:%S%.f",
        "%Y-%m-%d %H:%M:%S",
        "%Y-%m-%dT%H:%M:%S%.f",
        "%Y-%m-%dT%H:%M:%S",
    ] {
        if let Ok(ndt) = NaiveDateTime::parse_from_str(trimmed, fmt) {
            let ms = ndt.and_utc().timestamp_millis();
            return (ms > 63_072_000_000).then_some(ms);
        }
    }
    if let Ok(date) = NaiveDate::parse_from_str(trimmed, "%Y-%m-%d") {
        if let Some(ndt) = date.and_hms_opt(0, 0, 0) {
            let ms = ndt.and_utc().timestamp_millis();
            return (ms > 63_072_000_000).then_some(ms);
        }
    }
    None
}

pub fn parse_flexible_timestamp_ms(raw: &str) -> Option<i64> {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return None;
    }
    if let Ok(i) = trimmed.parse::<i64>() {
        return unix_smart_time_ms(i);
    }
    if let Ok(f) = trimmed.parse::<f64>() {
        if f.is_finite() && f > 1_000_000_000.0 {
            let ms = if f > 1_000_000_000_000.0 {
                f as i64
            } else {
                (f * 1000.0) as i64
            };
            return (ms > 63_072_000_000).then_some(ms);
        }
    }
    if let Ok(dt) = DateTime::parse_from_str(trimmed, "%Y-%m-%d %H:%M:%S%.f%:z") {
        let ms = dt.with_timezone(&Utc).timestamp_millis();
        return (ms > 63_072_000_000).then_some(ms);
    }
    if let Ok(dt) = DateTime::parse_from_str(trimmed, "%Y-%m-%d %H:%M:%S%:z") {
        let ms = dt.with_timezone(&Utc).timestamp_millis();
        return (ms > 63_072_000_000).then_some(ms);
    }
    parse_timestamp_str_ms(trimmed)
}

pub fn parse_time_field_ms(map: &Map<String, Value>, key: &str) -> Option<i64> {
    let val = map.get(key)?;
    match val {
        Value::String(s) => parse_flexible_timestamp_ms(s),
        Value::Number(num) => {
            if let Some(i) = num.as_i64() {
                unix_smart_time_ms(i)
            } else if let Some(f) = num.as_f64() {
                if !f.is_finite() || f <= 0.0 {
                    return None;
                }
                let ms = if f > 1_000_000_000_000.0 {
                    f as i64
                } else {
                    (f * 1000.0) as i64
                };
                (ms > 63_072_000_000).then_some(ms)
            } else {
                None
            }
        }
        _ => None,
    }
}

pub fn first_str(map: &Map<String, Value>, keys: &[&str]) -> Option<String> {
    for key in keys {
        if let Some(s) = map.get(*key).and_then(Value::as_str) {
            let trimmed = s.trim();
            if !trimmed.is_empty() {
                return Some(trimmed.to_owned());
            }
        }
    }
    None
}

pub fn first_i64(map: &Map<String, Value>, keys: &[&str]) -> Option<i64> {
    for key in keys {
        if let Some(val) = map.get(*key) {
            if let Some(n) = value_as_i64(val) {
                return Some(n);
            }
        }
    }
    None
}

pub fn first_f64(map: &Map<String, Value>, keys: &[&str]) -> Option<f64> {
    for key in keys {
        if let Some(val) = map.get(*key) {
            if let Some(n) = value_as_f64(val) {
                return Some(n);
            }
        }
    }
    None
}

pub fn value_as_i64(val: &Value) -> Option<i64> {
    match val {
        Value::Number(n) => n
            .as_i64()
            .or_else(|| n.as_u64().and_then(|u| i64::try_from(u).ok()))
            .or_else(|| {
                n.as_f64()
                    .filter(|f| f.is_finite())
                    .map(|f| f as i64)
            }),
        Value::String(s) => {
            let t = s.trim();
            if t.is_empty() {
                None
            } else {
                t.parse::<i64>()
                    .ok()
                    .or_else(|| t.parse::<f64>().ok().filter(|f| f.is_finite()).map(|f| f as i64))
            }
        }
        _ => None,
    }
}

pub fn value_as_f64(val: &Value) -> Option<f64> {
    match val {
        Value::Number(n) => n.as_f64().filter(|f| f.is_finite()),
        Value::String(s) => s.trim().parse::<f64>().ok().filter(|f| f.is_finite()),
        _ => None,
    }
}

pub fn first_non_empty<'a>(items: &[&'a str]) -> Option<&'a str> {
    items
        .iter()
        .map(|s| s.trim())
        .find(|s| !s.is_empty())
}

pub fn usage_kind_agent(kind: &str) -> String {
    let trimmed = kind.trim().to_ascii_lowercase();
    if let Some(rest) = trimmed.strip_prefix("otel-") {
        return rest.to_owned();
    }
    if let Some((prefix, _)) = trimmed.split_once('-') {
        return prefix.to_owned();
    }
    trimmed
}

pub fn is_sqlite_usage_kind(kind: &str) -> bool {
    matches!(
        kind,
        "opencode-db"
            | "copilot-db"
            | "openclaw-db"
            | "hermes-db"
            | "kilo-db"
            | "goose-db"
            | "zed-db"
            | "kiro-db"
            | "zcode-db"
    )
}

pub fn is_full_rescan_usage_kind(kind: &str) -> bool {
    matches!(
        kind,
        "opencode-json"
            | "gemini-json"
            | "dsh"
            | "copilot-state"
            | "cline-ui"
            | "cline-cli"
            | "roo-ui"
            | "kilo-ui"
            | "amp"
            | "droid"
            | "kiro-cli"
            | "grok-updates"
    )
}

pub fn supports_context_breakdown_kind(kind: &str) -> bool {
    matches!(
        kind,
        "claude"
            | "codebuddy"
            | "workbuddy"
            | "zcode-jsonl"
            | "codex"
            | "antigravity"
            | "gemini-json"
            | "gemini-jsonl"
            | "qwen"
            | "copilot-state"
            | "opencode-db"
            | "kilo-db"
            | "zcode-db"
            | "pi"
            | "omp"
            | "omo"
            | "openclaw-jsonl"
            | "openclaw-db"
            | "dsh"
            | "kimi"
            | "cline-ui"
            | "cline-cli"
            | "roo-ui"
            | "kilo-ui"
            | "goose-db"
            | "hermes-db"
    )
}

/// 扫描排序优先级：`copilot-state` 最先以构建去重索引，其次主用量源，再 `copilot-db`，最后 `otel-*` 以匹配同批事件。
pub fn usage_kind_priority(kind: &str) -> u8 {
    if kind == "copilot-state" {
        0
    } else if kind == "copilot-db" {
        2
    } else if kind.starts_with("otel-") {
        3
    } else {
        1
    }
}

pub fn infer_usage_kind(path: &Path) -> &'static str {
    let base = path
        .file_name()
        .and_then(|n| n.to_str())
        .unwrap_or("")
        .to_ascii_lowercase();
    if base.starts_with("rollout-") && base.ends_with(".jsonl") {
        "codex"
    } else {
        "claude"
    }
}

/// 递归收集满足谓词条件的常规文件并按字典序排序（用于各类 JSON/JSONL/SQLite 发现器）。
pub fn collect_files_recursive<F>(root: &Path, predicate: F) -> Vec<PathBuf>
where
    F: Fn(&Path) -> bool,
{
    let mut out = Vec::new();
    let mut stack = vec![root.to_path_buf()];
    while let Some(dir) = stack.pop() {
        let Ok(meta) = fs::metadata(&dir) else {
            continue;
        };
        if meta.is_file() {
            if predicate(&dir) {
                out.push(dir);
            }
            continue;
        }
        if !meta.is_dir() {
            continue;
        }
        let Ok(entries) = fs::read_dir(&dir) else {
            continue;
        };
        for entry in entries.flatten() {
            let p = entry.path();
            if let Ok(m) = fs::metadata(&p) {
                if m.is_dir() {
                    stack.push(p);
                } else if m.is_file() && predicate(&p) {
                    out.push(p);
                }
            }
        }
    }
    out.sort();
    out.dedup();
    out
}

#[cfg(test)]
pub(crate) fn wrap_zstd_raw_frame(data: &[u8]) -> Vec<u8> {
    const MAX_BLOCK: usize = 128 * 1024;
    let mut out = Vec::with_capacity(data.len() + 16);
    out.extend_from_slice(&ZSTD_MAGIC);
    // FHD = 0xA0: Single_Segment_Flag=1, FCS_Field_Size=4 bytes
    out.push(0xA0);
    let len_u32 = u32::try_from(data.len()).unwrap_or(0);
    out.extend_from_slice(&len_u32.to_le_bytes());

    if data.is_empty() {
        out.extend_from_slice(&[1, 0, 0]);
        return out;
    }
    let mut offset = 0usize;
    while offset < data.len() {
        let end = (offset + MAX_BLOCK).min(data.len());
        let chunk = data.get(offset..end).unwrap_or(&[]);
        let is_last = u32::from(end == data.len());
        let block_len = u32::try_from(chunk.len()).unwrap_or(0);
        let hdr = is_last | (block_len << 3);
        out.push((hdr & 0xFF) as u8);
        out.push(((hdr >> 8) & 0xFF) as u8);
        out.push(((hdr >> 16) & 0xFF) as u8);
        out.extend_from_slice(chunk);
        offset = end;
    }
    out
}

#[cfg(test)]
mod tests {
    use std::fs;
    use std::io::{BufRead, Read, Write};

    use super::{
        decompress_zstd_bytes, normalize_disjoint_output, normalize_model_id,
        normalize_uncached_input, open_maybe_zstd, probe_sqlite_fingerprint,
        read_jsonl_incremental, wrap_zstd_raw_frame, MultiFrameZstdReader,
    };

    #[test]
    fn token_normalization_and_model_id_normalization() {
        // Anthropic 加法口径 vs OpenAI/Copilot 减法口径
        assert_eq!(normalize_uncached_input(1000, 800, 100, false), 1000);
        assert_eq!(normalize_uncached_input(1000, 800, 100, true), 100);
        assert_eq!(normalize_uncached_input(50, 80, 0, true), 0);

        // 推理词元子集拆分 vs 独立计数
        assert_eq!(normalize_disjoint_output(500, 200, true), (300, 200));
        assert_eq!(normalize_disjoint_output(500, 700, true), (0, 500));
        assert_eq!(normalize_disjoint_output(500, 200, false), (500, 200));

        assert_eq!(
            normalize_model_id("anthropic/claude-sonnet-4.6-20260501[1m]:free"),
            "claude-sonnet-4-6"
        );
        assert_eq!(
            normalize_model_id("anthropic/claude-sonnet-4-6-20260501"),
            "claude-sonnet-4-6"
        );
    }

    #[test]
    fn incremental_jsonl_rewinds_partial_trailing_line() -> Result<(), Box<dyn std::error::Error>> {
        let dir = tempfile::tempdir()?;
        let path = dir.path().join("log.jsonl");
        fs::write(&path, "{\"a\":1}\n{\"b\":2")?;

        let mut buf = String::new();
        let mut lines = Vec::new();
        let (off1, _) = read_jsonl_incremental(&path, 0, &mut buf, |off, line| {
            lines.push((off, line.to_owned()));
        })?;
        assert_eq!(lines, vec![(0, String::from("{\"a\":1}"))]);
        assert_eq!(off1, 8);

        let mut file = fs::OpenOptions::new().append(true).open(&path)?;
        file.write_all(b"}\n")?;
        drop(file);

        let mut lines2 = Vec::new();
        let (off2, _) = read_jsonl_incremental(&path, off1, &mut buf, |off, line| {
            lines2.push((off, line.to_owned()));
        })?;
        assert_eq!(lines2, vec![(8, String::from("{\"b\":2}"))]);
        assert_eq!(off2, 16);
        Ok(())
    }

    #[test]
    fn hot_sqlite_header_counter_detects_in_place_update() -> Result<(), Box<dyn std::error::Error>>
    {
        let dir = tempfile::tempdir()?;
        let db_path = dir.path().join("test.db");
        let conn = rusqlite::Connection::open(&db_path)?;
        conn.execute("CREATE TABLE t (id INTEGER PRIMARY KEY, v TEXT)", [])?;
        conn.execute("INSERT INTO t VALUES (1, 'a')", [])?;

        let now_ms = chrono::Utc::now().timestamp_millis();
        let (fp1, changed1) = probe_sqlite_fingerprint(&db_path, None, now_ms)
            .ok_or("expected fingerprint 1")?;
        assert!(changed1);

        let (fp2, changed2) = probe_sqlite_fingerprint(&db_path, Some(&fp1), now_ms)
            .ok_or("expected fingerprint 2")?;
        assert!(!changed2);
        assert_eq!(fp1, fp2);

        // 原地更新同一长度数据（即使文件大小与毫秒级 mtime 相同，偏移 24 change_counter 仍会递增）。
        conn.execute("UPDATE t SET v = 'b' WHERE id = 1", [])?;
        let (fp3, changed3) = probe_sqlite_fingerprint(&db_path, Some(&fp2), now_ms)
            .ok_or("expected fingerprint 3")?;
        assert!(changed3);
        assert_ne!(fp2.change_counter, fp3.change_counter);
        Ok(())
    }

    #[test]
    fn multi_frame_zstd_reads_concatenated_and_skippable_frames(
    ) -> Result<(), Box<dyn std::error::Error>> {
        let f0 = wrap_zstd_raw_frame(b"{\"line\":0}\n");
        let f1 = wrap_zstd_raw_frame(b"");
        // 标准 RFC 8878 可跳过帧（magic = 0x184D2A50, payload = 4 bytes）
        let mut skip_frame = Vec::new();
        skip_frame.extend_from_slice(&[0x50, 0x2A, 0x4D, 0x18]);
        skip_frame.extend_from_slice(&4_u32.to_le_bytes());
        skip_frame.extend_from_slice(b"SKIP");
        let f2 = wrap_zstd_raw_frame(b"{\"line\":1}\n{\"line\":2}\n");

        let mut combined = Vec::new();
        combined.extend_from_slice(&f0);
        combined.extend_from_slice(&f1);
        combined.extend_from_slice(&skip_frame);
        combined.extend_from_slice(&f2);

        let decoded = decompress_zstd_bytes(&combined, 1024)?;
        assert_eq!(
            String::from_utf8(decoded)?,
            "{\"line\":0}\n{\"line\":1}\n{\"line\":2}\n"
        );

        let mut reader = MultiFrameZstdReader::new(std::io::Cursor::new(combined.as_slice()))?;
        let mut out = String::new();
        reader.read_to_string(&mut out)?;
        assert_eq!(out, "{\"line\":0}\n{\"line\":1}\n{\"line\":2}\n");
        assert_eq!(
            reader.committed_source_bytes(),
            u64::try_from(combined.len()).unwrap_or(0)
        );

        let dir = tempfile::tempdir()?;
        let path = dir.path().join("multi.jsonl.zstd");
        fs::write(&path, &combined)?;
        let mut file_reader = open_maybe_zstd(&path, 1024)?;
        let mut lines = Vec::new();
        let mut buf = String::new();
        while file_reader.read_line(&mut buf)? > 0 {
            lines.push(buf.trim().to_owned());
            buf.clear();
        }
        assert_eq!(lines, vec!["{\"line\":0}", "{\"line\":1}", "{\"line\":2}"]);
        Ok(())
    }
}
