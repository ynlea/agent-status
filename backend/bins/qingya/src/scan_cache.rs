//! 监测端本机扫描快照持久化缓存（MCP 客户端与技能扫描）。
//! 采用「启动加载 + 后台预扫 + 定时刷新 + 强制重扫」策略，常规打开直接返回缓存结果。

use std::collections::BTreeMap;
use std::path::{Path, PathBuf};
use std::sync::Mutex;

use serde_json::{Map, Value};
use skills::SkillScanOptions;
use sys::fs_atomic::write_atomic_mode;

const SCAN_CACHE_SCHEMA_VERSION: u64 = 1;

/// 软过期阈值：2 分钟内直接命中返回，无需后台重扫。
pub const SCAN_SOFT_TTL_MS: i64 = 2 * 60 * 1000;
/// 硬过期阈值：30 分钟内可先返回旧快照并触发后台刷新，超时则同步重扫。
pub const SCAN_HARD_TTL_MS: i64 = 30 * 60 * 1000;

#[derive(Debug, Clone)]
struct CachedScanEntry {
    json: String,
    scanned_at_ms: i64,
}

#[derive(Debug, Clone)]
struct ScanCacheFile {
    version: u64,
    mcp_scans: BTreeMap<String, CachedScanEntry>,
    skill_scans: BTreeMap<String, CachedScanEntry>,
}

impl Default for ScanCacheFile {
    fn default() -> Self {
        Self {
            version: SCAN_CACHE_SCHEMA_VERSION,
            mcp_scans: BTreeMap::new(),
            skill_scans: BTreeMap::new(),
        }
    }
}

impl ScanCacheFile {
    fn from_bytes(bytes: &[u8]) -> Option<Self> {
        let root: Value = serde_json::from_slice(bytes).ok()?;
        let obj = root.as_object()?;
        let version = obj.get("version").and_then(Value::as_u64)?;
        if version != SCAN_CACHE_SCHEMA_VERSION {
            return None;
        }
        Some(Self {
            version,
            mcp_scans: parse_entries(obj.get("mcp_scans")),
            skill_scans: parse_entries(obj.get("skill_scans")),
        })
    }

    fn to_bytes(&self) -> Option<Vec<u8>> {
        let mut root = Map::new();
        root.insert(String::from("version"), Value::from(self.version));
        root.insert(String::from("mcp_scans"), encode_entries(&self.mcp_scans));
        root.insert(
            String::from("skill_scans"),
            encode_entries(&self.skill_scans),
        );
        let mut bytes = serde_json::to_vec(&Value::Object(root)).ok()?;
        bytes.push(b'\n');
        Some(bytes)
    }
}

fn parse_entries(raw: Option<&Value>) -> BTreeMap<String, CachedScanEntry> {
    let mut out = BTreeMap::new();
    let Some(obj) = raw.and_then(Value::as_object) else {
        return out;
    };
    for (k, v) in obj {
        let Some(eobj) = v.as_object() else {
            continue;
        };
        let Some(json) = eobj.get("json").and_then(Value::as_str) else {
            continue;
        };
        let Some(scanned_at_ms) = eobj.get("scanned_at_ms").and_then(Value::as_i64) else {
            continue;
        };
        out.insert(
            k.clone(),
            CachedScanEntry {
                json: json.to_owned(),
                scanned_at_ms,
            },
        );
    }
    out
}

fn encode_entries(entries: &BTreeMap<String, CachedScanEntry>) -> Value {
    let mut out = Map::new();
    for (k, entry) in entries {
        let mut item = Map::new();
        item.insert(String::from("json"), Value::from(entry.json.as_str()));
        item.insert(
            String::from("scanned_at_ms"),
            Value::from(entry.scanned_at_ms),
        );
        out.insert(k.clone(), Value::Object(item));
    }
    Value::Object(out)
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum CacheLookup {
    Fresh(String),
    Stale(String),
    Miss,
}

pub fn mcp_scan_cache_key(include_candidates: bool) -> String {
    format!("include_candidates={include_candidates}")
}

pub fn skill_scan_cache_key(opts: &SkillScanOptions) -> String {
    let cid = opts.client_id.as_deref().unwrap_or("").trim();
    let pid = opts.project_id.as_deref().unwrap_or("").trim();
    format!(
        "orca={}|wsl={}|proj={}|unmanaged={}|skip_cands={}|cid={cid}|pid={pid}",
        opts.include_orca,
        opts.include_wsl,
        opts.include_projects,
        opts.include_unmanaged,
        opts.skip_candidates
    )
}

/// 进程内 + 磁盘原子持久化的扫描快照缓存。
pub struct ScanSnapshotCache {
    path: PathBuf,
    state: Mutex<ScanCacheFile>,
}

impl ScanSnapshotCache {
    pub fn load(data_dir: &Path) -> Self {
        let path = data_dir.join("scan_cache.json");
        let loaded = std::fs::read(&path)
            .ok()
            .and_then(|bytes| ScanCacheFile::from_bytes(&bytes))
            .unwrap_or_default();
        Self {
            path,
            state: Mutex::new(loaded),
        }
    }

    pub fn lookup_mcp(&self, key: &str, now_ms: i64) -> CacheLookup {
        self.lookup_inner(true, key, now_ms)
    }

    pub fn lookup_skill(&self, key: &str, now_ms: i64) -> CacheLookup {
        self.lookup_inner(false, key, now_ms)
    }

    fn lookup_inner(&self, is_mcp: bool, key: &str, now_ms: i64) -> CacheLookup {
        let Ok(guard) = self.state.lock() else {
            return CacheLookup::Miss;
        };
        let map = if is_mcp {
            &guard.mcp_scans
        } else {
            &guard.skill_scans
        };
        let Some(entry) = map.get(key) else {
            return CacheLookup::Miss;
        };
        if entry.json.trim().is_empty() {
            return CacheLookup::Miss;
        }
        let age = now_ms.saturating_sub(entry.scanned_at_ms);
        if age <= SCAN_SOFT_TTL_MS {
            CacheLookup::Fresh(entry.json.clone())
        } else if age <= SCAN_HARD_TTL_MS {
            CacheLookup::Stale(entry.json.clone())
        } else {
            CacheLookup::Miss
        }
    }

    pub fn store_mcp(&self, key: String, json: String, scanned_at_ms: i64) {
        self.store_inner(true, key, json, scanned_at_ms);
    }

    pub fn store_skill(&self, key: String, json: String, scanned_at_ms: i64) {
        self.store_inner(false, key, json, scanned_at_ms);
    }

    fn store_inner(&self, is_mcp: bool, key: String, json: String, scanned_at_ms: i64) {
        let serialized = {
            let Ok(mut guard) = self.state.lock() else {
                return;
            };
            let map = if is_mcp {
                &mut guard.mcp_scans
            } else {
                &mut guard.skill_scans
            };
            map.insert(key, CachedScanEntry { json, scanned_at_ms });
            guard.to_bytes()
        };
        if let Some(bytes) = serialized {
            if let Err(err) = write_atomic_mode(&self.path, &bytes, 0o600) {
                tracing::debug!(error = %err, "写入扫描快照缓存失败");
            }
        }
    }

    pub fn invalidate_mcp(&self) {
        self.invalidate_inner(true);
    }

    pub fn invalidate_skill(&self) {
        self.invalidate_inner(false);
    }

    fn invalidate_inner(&self, is_mcp: bool) {
        let serialized = {
            let Ok(mut guard) = self.state.lock() else {
                return;
            };
            let map = if is_mcp {
                &mut guard.mcp_scans
            } else {
                &mut guard.skill_scans
            };
            if map.is_empty() {
                return;
            }
            map.clear();
            guard.to_bytes()
        };
        if let Some(bytes) = serialized {
            if let Err(err) = write_atomic_mode(&self.path, &bytes, 0o600) {
                tracing::debug!(error = %err, "清理扫描快照缓存失败");
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn scan_cache_persists_respects_ttl_and_invalidates() -> Result<(), Box<dyn std::error::Error>>
    {
        let dir = tempfile::tempdir()?;
        let cache = ScanSnapshotCache::load(dir.path());
        let key = mcp_scan_cache_key(true);
        let t0 = 1_700_000_000_000_i64;

        assert_eq!(cache.lookup_mcp(&key, t0), CacheLookup::Miss);
        cache.store_mcp(key.clone(), "{\"ok\":true}".to_owned(), t0);

        // 重启后从磁盘恢复
        let reloaded = ScanSnapshotCache::load(dir.path());
        assert_eq!(
            reloaded.lookup_mcp(&key, t0 + 10_000),
            CacheLookup::Fresh("{\"ok\":true}".to_owned())
        );
        assert_eq!(
            reloaded.lookup_mcp(&key, t0 + SCAN_SOFT_TTL_MS + 1),
            CacheLookup::Stale("{\"ok\":true}".to_owned())
        );
        assert_eq!(
            reloaded.lookup_mcp(&key, t0 + SCAN_HARD_TTL_MS + 1),
            CacheLookup::Miss
        );

        reloaded.invalidate_mcp();
        assert_eq!(reloaded.lookup_mcp(&key, t0 + 10_000), CacheLookup::Miss);
        Ok(())
    }
}
