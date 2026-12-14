use std::sync::Mutex;
use std::time::{Duration, Instant};

use foldhash::{HashMap, HashMapExt, HashSet, HashSetExt};

pub const MEMORY_CACHE_TTL: Duration = Duration::from_secs(3);
pub const MEMORY_CACHE_IDLE_EVICT: Duration = Duration::from_secs(30);

#[derive(Debug, Default)]
struct ProcessTreeSnapshot {
    alive: HashSet<u32>,
    children: HashMap<u32, Vec<u32>>,
    rss_cache: HashMap<u32, i64>,
}

#[derive(Debug, Default)]
struct MemoryTrackerInner {
    snapshot: Option<ProcessTreeSnapshot>,
    captured_at: Option<Instant>,
    last_queried_at: Option<Instant>,
}

/// 3 秒 TTL 的进程树 RSS 内存缓存：单次扫描 `/proc` 并在多组子进程之间按 PID 去重累计内存。
#[derive(Debug, Default)]
pub struct ProcessMemoryTracker {
    inner: Mutex<MemoryTrackerInner>,
}

impl ProcessMemoryTracker {
    pub fn new() -> Self {
        Self::default()
    }

    /// 计算各根 PID 对应子树的常驻内存以及跨组去重后的总常驻内存（字节）。
    pub fn measure_trees(&self, root_pids: &[u32]) -> (i64, HashMap<u32, i64>) {
        if root_pids.is_empty() {
            self.evict_if_idle();
            return (0, HashMap::new());
        }
        let now = Instant::now();
        let Ok(mut guard) = self.inner.lock() else {
            return (0, HashMap::new());
        };
        let needs_refresh = match guard.captured_at {
            None => true,
            Some(t) => now.saturating_duration_since(t) >= MEMORY_CACHE_TTL,
        };
        if needs_refresh {
            guard.snapshot = Some(platform::capture_process_tree_snapshot());
            guard.captured_at = Some(now);
        }
        guard.last_queried_at = Some(now);

        let Some(snap) = guard.snapshot.as_mut() else {
            return (0, HashMap::new());
        };

        let mut per_root: HashMap<u32, i64> = HashMap::with_capacity(root_pids.len());
        let mut global_seen: HashSet<u32> = HashSet::with_capacity(root_pids.len() * 2);
        let mut total_bytes = 0_i64;

        for &root in root_pids {
            if root <= 1 || per_root.contains_key(&root) {
                continue;
            }
            let mut stack = vec![root];
            let mut tree_seen: HashSet<u32> = HashSet::with_capacity(4);
            let mut tree_bytes = 0_i64;

            while let Some(pid) = stack.pop() {
                if !tree_seen.insert(pid) {
                    continue;
                }
                if !snap.alive.contains(&pid) {
                    continue;
                }
                let rss = match snap.rss_cache.get(&pid) {
                    Some(&cached) => cached,
                    None => {
                        let measured = platform::read_process_memory_bytes(pid).unwrap_or(0);
                        snap.rss_cache.insert(pid, measured);
                        measured
                    }
                };
                tree_bytes = tree_bytes.saturating_add(rss);
                if global_seen.insert(pid) {
                    total_bytes = total_bytes.saturating_add(rss);
                }
                if let Some(kids) = snap.children.get(&pid) {
                    for &kid in kids {
                        if !tree_seen.contains(&kid) {
                            stack.push(kid);
                        }
                    }
                }
            }
            per_root.insert(root, tree_bytes);
        }

        (total_bytes, per_root)
    }

    pub fn evict_if_idle(&self) {
        if let Ok(mut guard) = self.inner.lock() {
            if let Some(last) = guard.last_queried_at {
                if Instant::now().saturating_duration_since(last) >= MEMORY_CACHE_IDLE_EVICT {
                    guard.snapshot = None;
                    guard.captured_at = None;
                }
            }
        }
    }

    pub fn invalidate(&self) {
        if let Ok(mut guard) = self.inner.lock() {
            guard.snapshot = None;
            guard.captured_at = None;
        }
    }
}

#[cfg(target_os = "linux")]
mod platform {
    use std::fs::{self, File};
    use std::io::{BufRead, BufReader};

    use foldhash::{HashMap, HashMapExt, HashSet, HashSetExt};

    use super::ProcessTreeSnapshot;

    pub(super) fn capture_process_tree_snapshot() -> ProcessTreeSnapshot {
        let mut snap = ProcessTreeSnapshot {
            alive: HashSet::with_capacity(128),
            children: HashMap::with_capacity(128),
            rss_cache: HashMap::with_capacity(64),
        };
        let Ok(entries) = fs::read_dir("/proc") else {
            return snap;
        };
        for entry in entries.flatten() {
            let name = entry.file_name();
            let Some(name_str) = name.to_str() else {
                continue;
            };
            let Ok(pid) = name_str.parse::<u32>() else {
                continue;
            };
            if pid == 0 {
                continue;
            }
            let stat_path = entry.path().join("stat");
            let Ok(stat_str) = fs::read_to_string(stat_path) else {
                continue;
            };
            // `comm` 字段可能含空格或括号，必须以最后一个 ')' 为界提取 `state` 与 `ppid`。
            let Some(rparen) = stat_str.rfind(')') else {
                continue;
            };
            let Some(rest) = stat_str.get(rparen + 1..) else {
                continue;
            };
            let mut fields = rest.split_whitespace();
            let _state = fields.next();
            let Some(ppid_str) = fields.next() else {
                continue;
            };
            let Ok(ppid) = ppid_str.parse::<u32>() else {
                continue;
            };
            snap.alive.insert(pid);
            if ppid > 0 {
                snap.children.entry(ppid).or_default().push(pid);
            }
        }
        snap
    }

    pub(super) fn read_process_memory_bytes(pid: u32) -> Option<i64> {
        if pid == 0 {
            return None;
        }
        let file = File::open(format!("/proc/{pid}/status")).ok()?;
        let mut reader = BufReader::new(file);
        let mut line = String::with_capacity(128);
        let mut rss_anon: Option<i64> = None;
        let mut vm_rss: Option<i64> = None;

        loop {
            line.clear();
            let n = reader.read_line(&mut line).ok()?;
            if n == 0 {
                break;
            }
            if line.starts_with("RssAnon:") {
                if let Some(kb) = parse_proc_kb(&line) {
                    rss_anon = Some(kb.saturating_mul(1024));
                }
            } else if line.starts_with("VmRSS:") {
                if let Some(kb) = parse_proc_kb(&line) {
                    vm_rss = Some(kb.saturating_mul(1024));
                }
            }
            if rss_anon.is_some() && vm_rss.is_some() {
                break;
            }
        }

        match (rss_anon, vm_rss) {
            (Some(anon), _) if anon > 0 => Some(anon),
            (_, Some(rss)) => Some(rss),
            _ => None,
        }
    }

    fn parse_proc_kb(line: &str) -> Option<i64> {
        let (_, val) = line.split_once(':')?;
        let first = val.split_whitespace().next()?;
        let kb = first.parse::<i64>().ok()?;
        (kb >= 0).then_some(kb)
    }
}

#[cfg(not(target_os = "linux"))]
mod platform {
    use super::ProcessTreeSnapshot;

    pub(super) fn capture_process_tree_snapshot() -> ProcessTreeSnapshot {
        ProcessTreeSnapshot::default()
    }

    pub(super) fn read_process_memory_bytes(_pid: u32) -> Option<i64> {
        None
    }
}
