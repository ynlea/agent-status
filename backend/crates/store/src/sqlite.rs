//! `SqliteStore` 连接池拓扑（单写锁 + 有界只读池 + 价表缓存 + 主密钥状态）与事务辅助。

use std::fs;
use std::ops::{Deref, DerefMut};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Condvar, Mutex, MutexGuard, RwLock};

use core_types::usage::ModelPriceInfo;
use foldhash::{HashMap, HashMapExt};
use rusqlite::{Connection, OpenFlags, Transaction, TransactionBehavior};

use crate::crypto::derive_master_key;
use crate::pricing::{seed_model_prices, PriceCache};
use crate::schema::init_schema;
use crate::StoreError;

pub const DEFAULT_READER_COUNT: usize = 8;
const MAX_READER_COUNT: usize = 16;

static MEM_DB_SEQ: AtomicU64 = AtomicU64::new(1);

struct ReaderPool {
    state: Mutex<Vec<Connection>>,
    available: Condvar,
}

impl ReaderPool {
    fn new(conns: Vec<Connection>) -> Self {
        Self {
            state: Mutex::new(conns),
            available: Condvar::new(),
        }
    }

    fn acquire(&self) -> Result<ReaderGuard<'_>, StoreError> {
        let mut guard = self
            .state
            .lock()
            .map_err(|_| StoreError::InvalidInput(String::from("reader pool mutex poisoned")))?;
        loop {
            if let Some(conn) = guard.pop() {
                return Ok(ReaderGuard {
                    pool: self,
                    conn: Some(conn),
                });
            }
            guard = self.available.wait(guard).map_err(|_| {
                StoreError::InvalidInput(String::from("reader pool condvar poisoned"))
            })?;
        }
    }
}

/// RAII 只读连接租借句柄，离开作用域时自动归还至只读连接池并唤醒等待者。
pub struct ReaderGuard<'a> {
    pool: &'a ReaderPool,
    conn: Option<Connection>,
}

impl Deref for ReaderGuard<'_> {
    type Target = Connection;

    fn deref(&self) -> &Self::Target {
        // 仅在 Drop 时才 take，正常存活期间必然为 Some。
        match self.conn.as_ref() {
            Some(c) => c,
            None => unreachable!("ReaderGuard connection already returned"),
        }
    }
}

impl Drop for ReaderGuard<'_> {
    fn drop(&mut self) {
        if let Some(conn) = self.conn.take() {
            if let Ok(mut guard) = self.pool.state.lock() {
                guard.push(conn);
                self.pool.available.notify_one();
            }
        }
    }
}

/// 轻芽 v2 生产级 `SQLite` 存储实现（单串行写连接 + 有界只读 WAL 快照池）。
pub struct SqliteStore {
    writer: Mutex<Connection>,
    readers: ReaderPool,
    price_cache: RwLock<PriceCache>,
    secret_key: RwLock<Option<[u8; 32]>>,
    fts_enabled: bool,
    db_dir: Option<PathBuf>,
    mem_bundles: RwLock<HashMap<String, Vec<u8>>>,
}

impl SqliteStore {
    /// 打开磁盘数据库文件（默认启用 8 条 WAL 只读连接）。
    pub fn open(db_path: &Path) -> Result<Self, StoreError> {
        Self::open_with_readers(db_path, DEFAULT_READER_COUNT)
    }

    /// 打开磁盘数据库文件并指定只读连接池容量（自动钳位到 `1..=16`）。
    pub fn open_with_readers(db_path: &Path, reader_count: usize) -> Result<Self, StoreError> {
        if db_path == Path::new(":memory:") {
            return Self::open_in_memory_with_readers(reader_count);
        }

        let parent = db_path
            .parent()
            .filter(|p| !p.as_os_str().is_empty())
            .unwrap_or_else(|| Path::new("."));
        ensure_private_dir(parent)?;

        let writer_flags = OpenFlags::SQLITE_OPEN_READ_WRITE
            | OpenFlags::SQLITE_OPEN_CREATE
            | OpenFlags::SQLITE_OPEN_NO_MUTEX;
        let writer = Connection::open_with_flags(db_path, writer_flags)?;
        enforce_private_file(db_path);
        apply_writer_pragmas(&writer, true)?;

        let fts_enabled = init_schema(&writer)?;
        let price_cache = seed_model_prices(&writer)?;

        let pool_size = reader_count.clamp(1, MAX_READER_COUNT);
        let reader_flags = OpenFlags::SQLITE_OPEN_READ_ONLY | OpenFlags::SQLITE_OPEN_NO_MUTEX;
        let mut readers = Vec::with_capacity(pool_size);
        for _ in 0..pool_size {
            let conn = Connection::open_with_flags(db_path, reader_flags)?;
            apply_reader_pragmas(&conn, false)?;
            readers.push(conn);
        }

        Ok(Self {
            writer: Mutex::new(writer),
            readers: ReaderPool::new(readers),
            price_cache: RwLock::new(price_cache),
            secret_key: RwLock::new(None),
            fts_enabled,
            db_dir: Some(parent.to_path_buf()),
            mem_bundles: RwLock::new(HashMap::new()),
        })
    }

    /// 打开隔离的共享缓存内存数据库（用于单元测试与无落盘沙箱），读写连接共享同一内存实例。
    pub fn open_in_memory() -> Result<Self, StoreError> {
        Self::open_in_memory_with_readers(4)
    }

    fn open_in_memory_with_readers(reader_count: usize) -> Result<Self, StoreError> {
        let seq = MEM_DB_SEQ.fetch_add(1, Ordering::Relaxed);
        let pid = std::process::id();
        let uri = format!("file:qy_mem_{pid}_{seq}?mode=memory&cache=shared");

        let writer_flags = OpenFlags::SQLITE_OPEN_READ_WRITE
            | OpenFlags::SQLITE_OPEN_CREATE
            | OpenFlags::SQLITE_OPEN_URI
            | OpenFlags::SQLITE_OPEN_NO_MUTEX;
        let writer = Connection::open_with_flags(&uri, writer_flags)?;
        apply_writer_pragmas(&writer, false)?;

        let fts_enabled = init_schema(&writer)?;
        let price_cache = seed_model_prices(&writer)?;

        let pool_size = reader_count.clamp(1, MAX_READER_COUNT);
        let reader_flags = OpenFlags::SQLITE_OPEN_READ_ONLY
            | OpenFlags::SQLITE_OPEN_URI
            | OpenFlags::SQLITE_OPEN_NO_MUTEX;
        let mut readers = Vec::with_capacity(pool_size);
        for _ in 0..pool_size {
            let conn = Connection::open_with_flags(&uri, reader_flags)?;
            apply_reader_pragmas(&conn, true)?;
            readers.push(conn);
        }

        Ok(Self {
            writer: Mutex::new(writer),
            readers: ReaderPool::new(readers),
            price_cache: RwLock::new(price_cache),
            secret_key: RwLock::new(None),
            fts_enabled,
            db_dir: None,
            mem_bundles: RwLock::new(HashMap::new()),
        })
    }

    /// 链式配置主密钥材料（`HKDF-SHA256` 派生 32 字节 AES-256 主密钥）。
    pub fn with_secret_key(self, ikm: &str) -> Result<Self, StoreError> {
        self.set_master_key_inner(ikm)?;
        Ok(self)
    }

    pub fn db_dir(&self) -> Option<&Path> {
        self.db_dir.as_deref()
    }

    pub fn fts_enabled(&self) -> bool {
        self.fts_enabled
    }

    pub(crate) fn set_master_key_inner(&self, ikm: &str) -> Result<(), StoreError> {
        if ikm.trim().is_empty() {
            if let Ok(mut guard) = self.secret_key.write() {
                *guard = None;
            }
            return Err(StoreError::SecretKeyMissing);
        }
        let key = derive_master_key(ikm)?;
        let mut guard = self
            .secret_key
            .write()
            .map_err(|_| StoreError::Crypto(String::from("secret key lock poisoned")))?;
        *guard = Some(key);
        Ok(())
    }

    pub(crate) fn get_master_key(&self) -> Result<[u8; 32], StoreError> {
        let guard = self
            .secret_key
            .read()
            .map_err(|_| StoreError::Crypto(String::from("secret key lock poisoned")))?;
        guard.ok_or(StoreError::SecretKeyMissing)
    }

    pub(crate) fn lock_writer(&self) -> Result<MutexGuard<'_, Connection>, StoreError> {
        self.writer
            .lock()
            .map_err(|_| StoreError::InvalidInput(String::from("writer mutex poisoned")))
    }

    pub(crate) fn borrow_reader(&self) -> Result<ReaderGuard<'_>, StoreError> {
        self.readers.acquire()
    }

    /// 在单写连接上执行 `BEGIN IMMEDIATE` 事务，确保多写并发安全与失败自动回滚。
    pub(crate) fn with_immediate_tx<F, T>(&self, f: F) -> Result<T, StoreError>
    where
        F: FnOnce(&Transaction<'_>) -> Result<T, StoreError>,
    {
        let mut conn = self.lock_writer()?;
        let tx = conn
            .deref_mut()
            .transaction_with_behavior(TransactionBehavior::Immediate)?;
        let res = f(&tx)?;
        tx.commit()?;
        Ok(res)
    }

    pub(crate) fn lookup_price_cached(&self, model: &str) -> Option<ModelPriceInfo> {
        self.price_cache
            .read()
            .ok()
            .and_then(|guard| guard.lookup(model))
    }

    pub(crate) fn exact_price_cached(&self, model: &str) -> Option<ModelPriceInfo> {
        self.price_cache
            .read()
            .ok()
            .and_then(|guard| guard.exact(model))
    }

    pub(crate) fn price_cache_snapshot(&self) -> Vec<ModelPriceInfo> {
        self.price_cache
            .read()
            .map(|guard| guard.snapshot())
            .unwrap_or_default()
    }

    pub(crate) fn replace_price_cache(&self, rows: Vec<ModelPriceInfo>) {
        if let Ok(mut guard) = self.price_cache.write() {
            guard.load_all(rows);
        }
    }

    pub(crate) fn mem_bundles_read(
        &self,
    ) -> Result<std::sync::RwLockReadGuard<'_, HashMap<String, Vec<u8>>>, StoreError> {
        self.mem_bundles
            .read()
            .map_err(|_| StoreError::InvalidInput(String::from("mem bundle lock poisoned")))
    }

    pub(crate) fn mem_bundles_write(
        &self,
    ) -> Result<std::sync::RwLockWriteGuard<'_, HashMap<String, Vec<u8>>>, StoreError> {
        self.mem_bundles
            .write()
            .map_err(|_| StoreError::InvalidInput(String::from("mem bundle lock poisoned")))
    }
}

fn apply_writer_pragmas(conn: &Connection, enable_wal: bool) -> Result<(), StoreError> {
    if enable_wal {
        let _: String = conn.pragma_update_and_check(None, "journal_mode", "WAL", |row| {
            row.get(0)
        })?;
    }
    conn.execute_batch(
        "PRAGMA synchronous = NORMAL;
         PRAGMA busy_timeout = 5000;
         PRAGMA foreign_keys = ON;
         PRAGMA temp_store = MEMORY;
         PRAGMA cache_size = -4000;",
    )?;
    Ok(())
}

fn apply_reader_pragmas(conn: &Connection, shared_memory: bool) -> Result<(), StoreError> {
    conn.execute_batch(
        "PRAGMA busy_timeout = 5000;
         PRAGMA foreign_keys = ON;
         PRAGMA temp_store = MEMORY;
         PRAGMA cache_size = -2000;
         PRAGMA query_only = 1;",
    )?;
    if shared_memory {
        // 共享缓存内存库不支持 WAL，开启 read_uncommitted 防止读写连接同时访问同表时触发 SQLITE_LOCKED。
        conn.execute_batch("PRAGMA read_uncommitted = 1;")?;
    }
    Ok(())
}

fn ensure_private_dir(dir: &Path) -> Result<(), StoreError> {
    fs::create_dir_all(dir)?;
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        if let Err(err) = fs::set_permissions(dir, fs::Permissions::from_mode(0o700)) {
            tracing::warn!(path = %dir.display(), error = %err, "设置数据库目录 0700 权限失败");
        }
    }
    Ok(())
}

fn enforce_private_file(path: &Path) {
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        if path.exists() {
            if let Err(err) = fs::set_permissions(path, fs::Permissions::from_mode(0o600)) {
                tracing::warn!(path = %path.display(), error = %err, "设置数据库文件 0600 权限失败");
            }
        }
    }
    #[cfg(not(unix))]
    {
        let _ = path;
    }
}

/// 将字符串按最大 UTF-8 字节数在合法字符边界安全截断。
pub(crate) fn truncate_utf8_bytes(s: &str, max_bytes: usize) -> String {
    if s.len() <= max_bytes {
        return s.to_owned();
    }
    if max_bytes == 0 {
        return String::new();
    }
    let mut end = 0;
    for (idx, _) in s.char_indices() {
        if idx > max_bytes {
            break;
        }
        end = idx;
    }
    s.get(..end).unwrap_or("").to_owned()
}
