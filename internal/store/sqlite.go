package store

import (
	"database/sql"
	"encoding/json"
	"fmt"
	"strings"
	"sync"
	"time"

	_ "modernc.org/sqlite"

	"github.com/ynlea/agent-status/pkg/apitypes"
)

// SQLiteStore persists machines, sessions, and short history.
type SQLiteStore struct {
	db                        *sql.DB
	readDB                    *sql.DB
	prices                    *priceCache
	ftsEnabled                bool
	hourlyRollupsNeedRebuild  bool
	sessionRollupsNeedRebuild bool
	mcpKeyMu                  sync.RWMutex
	mcpMasterKey              []byte
}

func (s *SQLiteStore) rdb() *sql.DB {
	if s.readDB != nil {
		return s.readDB
	}
	return s.db
}

func NewSQLite(path string) (*SQLiteStore, error) {
	db, err := sql.Open("sqlite", path)
	if err != nil {
		return nil, err
	}
	db.SetMaxOpenConns(1)
	// 开启 WAL 模式与合理同步/缓存策略，提升大批量上报写入与历史会话检索性能。
	_, _ = db.Exec(`PRAGMA journal_mode=WAL`)
	_, _ = db.Exec(`PRAGMA synchronous=NORMAL`)
	_, _ = db.Exec(`PRAGMA busy_timeout=5000`)
	_, _ = db.Exec(`PRAGMA temp_store=MEMORY`)
	_, _ = db.Exec(`PRAGMA cache_size=-32000`)

	s := &SQLiteStore{db: db, prices: newPriceCache()}
	if err := s.migrate(); err != nil {
		_ = db.Close()
		return nil, err
	}
	if err := s.reloadPriceCache(); err != nil {
		_ = db.Close()
		return nil, err
	}
	if err := s.ensureRollupsPopulated(); err != nil {
		_ = db.Close()
		return nil, err
	}
	if err := s.ensureHourlyRollupsPopulated(); err != nil {
		_ = db.Close()
		return nil, err
	}

	// 文件型 WAL 库启用独立只读多连接池，避免前端并发查询被写连接串行排队阻塞。
	if dsn := sqliteReadOnlyDSN(path); dsn != "" {
		if rdb, rerr := sql.Open("sqlite", dsn); rerr == nil {
			rdb.SetMaxOpenConns(8)
			rdb.SetMaxIdleConns(8)
			if rdb.Ping() == nil {
				s.readDB = rdb
			} else {
				_ = rdb.Close()
			}
		}
	}
	return s, nil
}

func (s *SQLiteStore) Close() error {
	if s.readDB != nil && s.readDB != s.db {
		_ = s.readDB.Close()
	}
	return s.db.Close()
}

func (s *SQLiteStore) migrate() error {
	_, err := s.db.Exec(`
CREATE TABLE IF NOT EXISTS schema_meta (
  key        TEXT PRIMARY KEY,
  value      TEXT NOT NULL,
  updated_at TEXT NOT NULL
);
CREATE TABLE IF NOT EXISTS machines (
  machine_id   TEXT PRIMARY KEY,
  machine_name TEXT NOT NULL,
  platform     TEXT NOT NULL,
  online       INTEGER NOT NULL,
  last_seen_at TEXT NOT NULL
);
CREATE TABLE IF NOT EXISTS sessions (
  machine_id   TEXT NOT NULL,
  agent        TEXT NOT NULL,
  session_id   TEXT NOT NULL,
  machine_name TEXT,
  display_name TEXT,
  state        TEXT NOT NULL,
  message      TEXT,
  updated_at   TEXT NOT NULL,
  PRIMARY KEY (machine_id, agent, session_id)
);
CREATE TABLE IF NOT EXISTS history (
  id           INTEGER PRIMARY KEY AUTOINCREMENT,
  machine_id   TEXT NOT NULL,
  machine_name TEXT,
  agent        TEXT NOT NULL,
  session_id   TEXT NOT NULL,
  display_name TEXT,
  from_state   TEXT,
  to_state     TEXT NOT NULL,
  message      TEXT,
  at           TEXT NOT NULL
);
CREATE INDEX IF NOT EXISTS idx_history_at ON history(at);
CREATE TABLE IF NOT EXISTS usage_events (
  dedupe_key          TEXT PRIMARY KEY,
  machine_id          TEXT NOT NULL,
  agent               TEXT NOT NULL,
  model               TEXT NOT NULL,
  session_id          TEXT,
  occurred_at         TEXT NOT NULL,
  input_tokens        INTEGER NOT NULL DEFAULT 0,
  output_tokens       INTEGER NOT NULL DEFAULT 0,
  reasoning_tokens    INTEGER NOT NULL DEFAULT 0,
  cache_write_tokens  INTEGER NOT NULL DEFAULT 0,
  cache_hit_tokens    INTEGER NOT NULL DEFAULT 0,
  created_at          TEXT NOT NULL
);
CREATE INDEX IF NOT EXISTS idx_usage_machine_at ON usage_events(machine_id, occurred_at);
CREATE INDEX IF NOT EXISTS idx_usage_agent_at ON usage_events(agent, occurred_at);
CREATE INDEX IF NOT EXISTS idx_usage_model_at ON usage_events(model, occurred_at);
CREATE INDEX IF NOT EXISTS idx_usage_session_at ON usage_events(machine_id, session_id, occurred_at);
CREATE TABLE IF NOT EXISTS model_prices (
  model_id             TEXT PRIMARY KEY,
  input_per_mtok       REAL NOT NULL,
  output_per_mtok      REAL NOT NULL,
  cache_read_per_mtok  REAL NOT NULL,
  cache_write_per_mtok REAL NOT NULL,
  currency             TEXT NOT NULL DEFAULT 'USD',
  source               TEXT NOT NULL DEFAULT 'bundled',
  updated_at           TEXT NOT NULL
);
CREATE TABLE IF NOT EXISTS machine_commands (
  id            TEXT PRIMARY KEY,
  machine_id    TEXT NOT NULL,
  app           TEXT NOT NULL,
  type          TEXT NOT NULL,
  payload_json  TEXT NOT NULL,
  status        TEXT NOT NULL,
  error_message TEXT NOT NULL DEFAULT '',
  created_at    TEXT NOT NULL,
  started_at    TEXT,
  finished_at   TEXT,
  lease_until   TEXT
);
CREATE INDEX IF NOT EXISTS idx_machine_commands_machine_status
  ON machine_commands(machine_id, status, created_at);
CREATE TABLE IF NOT EXISTS session_projects (
  machine_id   TEXT NOT NULL,
  agent        TEXT NOT NULL,
  session_id   TEXT NOT NULL,
  machine_name TEXT NOT NULL DEFAULT '',
  cwd          TEXT NOT NULL DEFAULT '',
  display_name TEXT NOT NULL DEFAULT '',
  updated_at   TEXT NOT NULL,
  PRIMARY KEY (machine_id, agent, session_id)
);
`)
	if err != nil {
		return err
	}
	// 增量列升级：仅忽略 duplicate column name，其余锁/IO/语法错误一律上抛。
	addCols := []struct {
		table string
		def   string
	}{
		{"machines", "version TEXT NOT NULL DEFAULT ''"},
		{"machines", "arch TEXT NOT NULL DEFAULT ''"},
		{"machines", "binary_sha256 TEXT NOT NULL DEFAULT ''"},
		{"machines", "name_locked INTEGER NOT NULL DEFAULT 0"},
		{"sessions", "cwd TEXT NOT NULL DEFAULT ''"},
		{"sessions", "last_assistant_message TEXT NOT NULL DEFAULT ''"},
		{"sessions", "started_at TEXT"},
		{"sessions", "parent_session_id TEXT NOT NULL DEFAULT ''"},
		{"sessions", "confidence TEXT NOT NULL DEFAULT ''"},
		{"sessions", "attention_reason TEXT NOT NULL DEFAULT ''"},
		// 扩展状态历史列：记录动作摘要与工作阶段耗时，提升时间线有效信息密度。
		{"history", "detail TEXT NOT NULL DEFAULT ''"},
		{"history", "duration_sec INTEGER NOT NULL DEFAULT 0"},
		// 扩展用量事件列：子代理归并、1h 缓存写、工具实报费用、长上下文档位、耗时与轮次。
		{"usage_events", "parent_session_id TEXT NOT NULL DEFAULT ''"},
		{"usage_events", "cache_write_1h_tokens INTEGER NOT NULL DEFAULT 0"},
		{"usage_events", "reported_cost_usd REAL NOT NULL DEFAULT 0"},
		{"usage_events", "prompt_tier INTEGER NOT NULL DEFAULT 0"},
		{"usage_events", "duration_ms INTEGER NOT NULL DEFAULT 0"},
		{"usage_events", "ttft_ms INTEGER NOT NULL DEFAULT 0"},
		{"usage_events", "streaming_ms INTEGER NOT NULL DEFAULT 0"},
		{"usage_events", "is_turn_start INTEGER NOT NULL DEFAULT 0"},
		{"usage_events", "response_model TEXT NOT NULL DEFAULT ''"},
		{"usage_events", "account_key TEXT NOT NULL DEFAULT ''"},
		// 扩展模型价表列：1h 缓存写、长上下文阶梯价及模型目录元数据。
		{"model_prices", "cache_write_1h_per_mtok REAL NOT NULL DEFAULT 0"},
		{"model_prices", "long_ctx_threshold INTEGER NOT NULL DEFAULT 0"},
		{"model_prices", "input_above_per_mtok REAL NOT NULL DEFAULT 0"},
		{"model_prices", "output_above_per_mtok REAL NOT NULL DEFAULT 0"},
		{"model_prices", "cache_read_above_per_mtok REAL NOT NULL DEFAULT 0"},
		{"model_prices", "cache_write_above_per_mtok REAL NOT NULL DEFAULT 0"},
		{"model_prices", "display_name TEXT NOT NULL DEFAULT ''"},
		{"model_prices", "provider TEXT NOT NULL DEFAULT ''"},
		{"model_prices", "context_window INTEGER NOT NULL DEFAULT 0"},
		{"model_prices", "max_output_tokens INTEGER NOT NULL DEFAULT 0"},
		{"model_prices", "released_at TEXT NOT NULL DEFAULT ''"},
		{"model_prices", "deprecation_date TEXT NOT NULL DEFAULT ''"},
		{"model_prices", "capabilities_json TEXT NOT NULL DEFAULT '[]'"},
		// 扩展远程命令表列。
		{"machine_commands", "result_json TEXT NOT NULL DEFAULT ''"},
		{"machine_commands", "stage TEXT NOT NULL DEFAULT ''"},
		{"machine_commands", "stage_message TEXT NOT NULL DEFAULT ''"},
		{"machine_commands", "progress INTEGER NOT NULL DEFAULT 0"},
		{"machine_commands", "updated_at TEXT"},
	}
	for _, col := range addCols {
		if _, err := s.execAddColumn(col.table, col.def); err != nil {
			return err
		}
	}

	// 兼容旧库：在建立活跃自升级部分唯一索引前，若历史上曾并发写入重复活跃升级行，仅保留最新一条。
	if _, err := s.db.Exec(`
UPDATE machine_commands
SET status = 'cancelled',
    error_message = CASE WHEN error_message = '' THEN 'superseded duplicate self_update' ELSE error_message END,
    finished_at = COALESCE(finished_at, updated_at, created_at)
WHERE type = 'self_update' AND status IN ('queued', 'running')
  AND rowid NOT IN (
    SELECT MAX(rowid)
    FROM machine_commands
    WHERE type = 'self_update' AND status IN ('queued', 'running')
    GROUP BY machine_id
  )
`); err != nil {
		return err
	}

	postDDL := []string{
		`CREATE INDEX IF NOT EXISTS idx_usage_parent_sid ON usage_events(machine_id, agent, parent_session_id)`,
		`CREATE INDEX IF NOT EXISTS idx_usage_at_key ON usage_events(occurred_at DESC, dedupe_key DESC)`,
		`CREATE INDEX IF NOT EXISTS idx_usage_timing_at ON usage_events(occurred_at) WHERE ttft_ms > 0 OR duration_ms > 0 OR streaming_ms > 0`,
		`UPDATE sessions SET started_at = updated_at WHERE started_at IS NULL OR started_at = ''`,
		`INSERT INTO session_projects(machine_id, agent, session_id, machine_name, cwd, display_name, updated_at)
SELECT machine_id, agent, session_id, COALESCE(machine_name,''), COALESCE(cwd,''), COALESCE(display_name,''), updated_at
FROM sessions
WHERE COALESCE(cwd,'') != '' OR COALESCE(display_name,'') != ''
ON CONFLICT(machine_id, agent, session_id) DO UPDATE SET
  machine_name=CASE WHEN excluded.machine_name != '' THEN excluded.machine_name ELSE session_projects.machine_name END,
  cwd=CASE WHEN excluded.cwd != '' THEN excluded.cwd ELSE session_projects.cwd END,
  display_name=CASE WHEN excluded.display_name != '' THEN excluded.display_name ELSE session_projects.display_name END,
  updated_at=excluded.updated_at`,
		`DROP TABLE IF EXISTS provider_snapshots`,
		`DROP TABLE IF EXISTS provider_machine_meta`,
		`CREATE INDEX IF NOT EXISTS idx_machine_commands_type_status ON machine_commands(type, status, created_at DESC)`,
		`CREATE UNIQUE INDEX IF NOT EXISTS idx_machine_commands_active_self_update ON machine_commands(machine_id) WHERE type = 'self_update' AND status IN ('queued', 'running')`,
		`CREATE TABLE IF NOT EXISTS pairing_tokens (
  token_hash      TEXT PRIMARY KEY,
  label           TEXT NOT NULL DEFAULT '',
  created_at      TEXT NOT NULL,
  expires_at      TEXT NOT NULL,
  used_at         TEXT NOT NULL DEFAULT '',
  used_machine_id TEXT NOT NULL DEFAULT ''
)`,
		`CREATE INDEX IF NOT EXISTS idx_pairing_tokens_expires ON pairing_tokens(expires_at)`,
		`CREATE TABLE IF NOT EXISTS session_context_snapshots (
  machine_id         TEXT NOT NULL,
  agent              TEXT NOT NULL,
  session_id         TEXT NOT NULL,
  model              TEXT NOT NULL DEFAULT '',
  context_used       INTEGER NOT NULL DEFAULT 0,
  context_limit      INTEGER NOT NULL DEFAULT 0,
  request_budget     INTEGER NOT NULL DEFAULT 0,
  source             TEXT NOT NULL DEFAULT 'estimated',
  updated_at         TEXT NOT NULL,
  tool_results       INTEGER NOT NULL DEFAULT 0,
  assistant_replies  INTEGER NOT NULL DEFAULT 0,
  subagent_notices   INTEGER NOT NULL DEFAULT 0,
  system_tools       INTEGER NOT NULL DEFAULT 0,
  user_rules         INTEGER NOT NULL DEFAULT 0,
  system_prompt      INTEGER NOT NULL DEFAULT 0,
  compaction_summary INTEGER NOT NULL DEFAULT 0,
  skills             INTEGER NOT NULL DEFAULT 0,
  mcp_tools          INTEGER NOT NULL DEFAULT 0,
  user_messages      INTEGER NOT NULL DEFAULT 0,
  system_overhead    INTEGER NOT NULL DEFAULT 0,
  PRIMARY KEY (machine_id, agent, session_id)
)`,
		`CREATE INDEX IF NOT EXISTS idx_ctx_snap_machine_sid ON session_context_snapshots(machine_id, session_id)`,
	}
	for _, stmt := range postDDL {
		if _, err := s.db.Exec(stmt); err != nil {
			return err
		}
	}
	if err := s.initSessionRollupSchema(); err != nil {
		return err
	}
	if err := s.initHourlyRollupSchema(); err != nil {
		return err
	}
	if err := s.initQuotaSchema(); err != nil {
		return err
	}
	if err := s.initSproutSchema(); err != nil {
		return err
	}
	if err := s.migrateMCP(); err != nil {
		return err
	}
	if err := s.migrateSkills(); err != nil {
		return err
	}
	if err := s.normalizeLegacyTimestamps(); err != nil {
		return err
	}
	return s.seedModelPrices()
}

func encodeCapabilitiesJSON(caps []string) string {
	norm := NormalizeCapabilities(caps)
	if len(norm) == 0 {
		return "[]"
	}
	b, err := json.Marshal(norm)
	if err != nil {
		return "[]"
	}
	return string(b)
}

func decodeCapabilitiesJSON(raw string) []string {
	raw = strings.TrimSpace(raw)
	if raw == "" || raw == "[]" {
		return nil
	}
	var out []string
	if err := json.Unmarshal([]byte(raw), &out); err != nil {
		return nil
	}
	return NormalizeCapabilities(out)
}

func (s *SQLiteStore) seedModelPrices() error {
	now := time.Now().UTC().Format(time.RFC3339Nano)
	for _, p := range bundledPublicPrices {
		id := NormalizeModelID(p.ModelID)
		if id == "" {
			continue
		}
		capsJSON := encodeCapabilitiesJSON(p.Capabilities)
		_, err := s.db.Exec(`
INSERT INTO model_prices(
  model_id, input_per_mtok, output_per_mtok, cache_read_per_mtok, cache_write_per_mtok,
  cache_write_1h_per_mtok, long_ctx_threshold, input_above_per_mtok, output_above_per_mtok,
  cache_read_above_per_mtok, cache_write_above_per_mtok,
  display_name, provider, context_window, max_output_tokens, released_at, deprecation_date, capabilities_json,
  currency, source, updated_at
) VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,'USD',?,?)
ON CONFLICT(model_id) DO UPDATE SET
  display_name = CASE WHEN model_prices.display_name = '' THEN excluded.display_name ELSE model_prices.display_name END,
  provider = CASE WHEN model_prices.provider = '' THEN excluded.provider ELSE model_prices.provider END,
  context_window = CASE WHEN model_prices.context_window = 0 THEN excluded.context_window ELSE model_prices.context_window END,
  max_output_tokens = CASE WHEN model_prices.max_output_tokens = 0 THEN excluded.max_output_tokens ELSE model_prices.max_output_tokens END,
  released_at = CASE WHEN model_prices.released_at = '' THEN excluded.released_at ELSE model_prices.released_at END,
  capabilities_json = CASE WHEN model_prices.capabilities_json IN ('', '[]') THEN excluded.capabilities_json ELSE model_prices.capabilities_json END
`, id, p.InputPerM, p.OutputPerM, p.CacheReadPerM, p.CacheWritePerM,
			p.CacheWrite1hPerM, p.LongContextThreshold, p.InputAbovePerM, p.OutputAbovePerM,
			p.CacheReadAbovePerM, p.CacheWriteAbovePerM,
			p.DisplayName, NormalizeProvider(p.Provider), p.ContextWindow, p.MaxOutputTokens,
			p.ReleasedAt, p.DeprecationDate, capsJSON,
			SourceBundled, now)
		if err != nil {
			return err
		}
	}
	for _, p := range overridePublicPrices {
		id := NormalizeModelID(p.ModelID)
		if id == "" {
			continue
		}
		capsJSON := encodeCapabilitiesJSON(p.Capabilities)
		_, err := s.db.Exec(`
INSERT INTO model_prices(
  model_id, input_per_mtok, output_per_mtok, cache_read_per_mtok, cache_write_per_mtok,
  cache_write_1h_per_mtok, long_ctx_threshold, input_above_per_mtok, output_above_per_mtok,
  cache_read_above_per_mtok, cache_write_above_per_mtok,
  display_name, provider, context_window, max_output_tokens, released_at, deprecation_date, capabilities_json,
  currency, source, updated_at
) VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,'USD',?,?)
ON CONFLICT(model_id) DO UPDATE SET
  input_per_mtok=excluded.input_per_mtok,
  output_per_mtok=excluded.output_per_mtok,
  cache_read_per_mtok=excluded.cache_read_per_mtok,
  cache_write_per_mtok=excluded.cache_write_per_mtok,
  cache_write_1h_per_mtok=excluded.cache_write_1h_per_mtok,
  long_ctx_threshold=excluded.long_ctx_threshold,
  input_above_per_mtok=excluded.input_above_per_mtok,
  output_above_per_mtok=excluded.output_above_per_mtok,
  cache_read_above_per_mtok=excluded.cache_read_above_per_mtok,
  cache_write_above_per_mtok=excluded.cache_write_above_per_mtok,
  display_name=CASE WHEN excluded.display_name != '' THEN excluded.display_name ELSE model_prices.display_name END,
  provider=CASE WHEN excluded.provider != '' THEN excluded.provider ELSE model_prices.provider END,
  context_window=CASE WHEN excluded.context_window > 0 THEN excluded.context_window ELSE model_prices.context_window END,
  max_output_tokens=CASE WHEN excluded.max_output_tokens > 0 THEN excluded.max_output_tokens ELSE model_prices.max_output_tokens END,
  released_at=CASE WHEN excluded.released_at != '' THEN excluded.released_at ELSE model_prices.released_at END,
  deprecation_date=CASE WHEN excluded.deprecation_date != '' THEN excluded.deprecation_date ELSE model_prices.deprecation_date END,
  capabilities_json=CASE WHEN excluded.capabilities_json NOT IN ('', '[]') THEN excluded.capabilities_json ELSE model_prices.capabilities_json END,
  source=excluded.source,
  updated_at=excluded.updated_at
`, id, p.InputPerM, p.OutputPerM, p.CacheReadPerM, p.CacheWritePerM,
			p.CacheWrite1hPerM, p.LongContextThreshold, p.InputAbovePerM, p.OutputAbovePerM,
			p.CacheReadAbovePerM, p.CacheWriteAbovePerM,
			p.DisplayName, NormalizeProvider(p.Provider), p.ContextWindow, p.MaxOutputTokens,
			p.ReleasedAt, p.DeprecationDate, capsJSON,
			SourceOverride, now)
		if err != nil {
			return err
		}
	}
	return nil
}

func (s *SQLiteStore) reloadPriceCache() error {
	rows, err := s.db.Query(`
SELECT model_id, input_per_mtok, output_per_mtok, cache_read_per_mtok, cache_write_per_mtok,
       cache_write_1h_per_mtok, long_ctx_threshold, input_above_per_mtok, output_above_per_mtok,
       cache_read_above_per_mtok, cache_write_above_per_mtok,
       COALESCE(display_name,''), COALESCE(provider,''), COALESCE(context_window,0), COALESCE(max_output_tokens,0),
       COALESCE(released_at,''), COALESCE(deprecation_date,''), COALESCE(capabilities_json,'[]'),
       source, COALESCE(updated_at,'')
FROM model_prices`)
	if err != nil {
		return err
	}
	defer rows.Close()
	var list []ModelPrice
	for rows.Next() {
		var p ModelPrice
		var capsJSON string
		if err := rows.Scan(
			&p.ModelID, &p.InputPerM, &p.OutputPerM, &p.CacheReadPerM, &p.CacheWritePerM,
			&p.CacheWrite1hPerM, &p.LongContextThreshold, &p.InputAbovePerM, &p.OutputAbovePerM,
			&p.CacheReadAbovePerM, &p.CacheWriteAbovePerM,
			&p.DisplayName, &p.Provider, &p.ContextWindow, &p.MaxOutputTokens,
			&p.ReleasedAt, &p.DeprecationDate, &capsJSON,
			&p.Source, &p.UpdatedAt,
		); err != nil {
			return err
		}
		p.Capabilities = decodeCapabilitiesJSON(capsJSON)
		p = sanitizeModelPrice(p)
		list = append(list, p)
	}
	if err := rows.Err(); err != nil {
		return err
	}
	s.prices.loadAll(list)
	return nil
}

func (s *SQLiteStore) LookupModelPrice(model string) (ModelPrice, bool) {
	return s.prices.lookup(model)
}

func (s *SQLiteStore) ListModelPrices() []ModelPrice {
	return s.prices.snapshot()
}

func (s *SQLiteStore) UpsertModelPrice(p ModelPrice, source string) error {
	id := NormalizeModelID(p.ModelID)
	if id == "" {
		return fmt.Errorf("empty model id")
	}
	if err := validateModelPriceFloats(p); err != nil {
		return err
	}
	p = sanitizeModelPrice(p)
	if source == "" {
		source = SourceBundled
	}
	// Check existing source for override protection.
	var existingSource string
	err := s.db.QueryRow(`SELECT source FROM model_prices WHERE model_id=?`, id).Scan(&existingSource)
	if err == nil && !canReplace(existingSource, source) {
		return nil
	}
	if err != nil && err != sql.ErrNoRows {
		return err
	}

	// 外部同步源保护：避免免费包装项覆盖付费单价，并在省略缓存或阶梯价时继承原配置。
	if isExternalPriceSync(source) {
		if old, ok := s.prices.exact(id); ok {
			if isZeroPrice(p) && !isZeroPrice(old) {
				return nil
			}
			mergePriceExtras(&p, old)
		}
	}

	now := formatSQLiteTime(time.Now().UTC())
	p.Provider = NormalizeProvider(p.Provider)
	p.Capabilities = NormalizeCapabilities(p.Capabilities)
	p = sanitizeModelPrice(p)
	capsJSON := encodeCapabilitiesJSON(p.Capabilities)
	_, err = s.db.Exec(`
INSERT INTO model_prices(
  model_id, input_per_mtok, output_per_mtok, cache_read_per_mtok, cache_write_per_mtok,
  cache_write_1h_per_mtok, long_ctx_threshold, input_above_per_mtok, output_above_per_mtok,
  cache_read_above_per_mtok, cache_write_above_per_mtok,
  display_name, provider, context_window, max_output_tokens, released_at, deprecation_date, capabilities_json,
  currency, source, updated_at
) VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,'USD',?,?)
ON CONFLICT(model_id) DO UPDATE SET
  input_per_mtok=excluded.input_per_mtok,
  output_per_mtok=excluded.output_per_mtok,
  cache_read_per_mtok=excluded.cache_read_per_mtok,
  cache_write_per_mtok=excluded.cache_write_per_mtok,
  cache_write_1h_per_mtok=excluded.cache_write_1h_per_mtok,
  long_ctx_threshold=excluded.long_ctx_threshold,
  input_above_per_mtok=excluded.input_above_per_mtok,
  output_above_per_mtok=excluded.output_above_per_mtok,
  cache_read_above_per_mtok=excluded.cache_read_above_per_mtok,
  cache_write_above_per_mtok=excluded.cache_write_above_per_mtok,
  display_name=excluded.display_name,
  provider=excluded.provider,
  context_window=excluded.context_window,
  max_output_tokens=excluded.max_output_tokens,
  released_at=excluded.released_at,
  deprecation_date=excluded.deprecation_date,
  capabilities_json=excluded.capabilities_json,
  source=excluded.source,
  updated_at=excluded.updated_at
WHERE model_prices.source != 'override' OR excluded.source = 'override'
`, id, p.InputPerM, p.OutputPerM, p.CacheReadPerM, p.CacheWritePerM,
		p.CacheWrite1hPerM, p.LongContextThreshold, p.InputAbovePerM, p.OutputAbovePerM,
		p.CacheReadAbovePerM, p.CacheWriteAbovePerM,
		p.DisplayName, p.Provider, p.ContextWindow, p.MaxOutputTokens,
		p.ReleasedAt, p.DeprecationDate, capsJSON,
		source, now)
	if err != nil {
		return err
	}
	p.ModelID = id
	p.Source = source
	p.UpdatedAt = now
	s.prices.upsert(p, source)
	return nil
}

func (s *SQLiteStore) ApplyUsageReport(req apitypes.UsageReportRequest) (accepted, duplicates int) {
	if req.MachineID == "" {
		return 0, 0
	}
	now := req.ReportedAt
	if now.IsZero() {
		now = time.Now().UTC()
	}
	tx, err := s.db.Begin()
	if err != nil {
		return 0, 0
	}
	defer func() { _ = tx.Rollback() }()

	_, _ = tx.Exec(`
INSERT INTO machines(machine_id, machine_name, platform, online, last_seen_at)
VALUES(?,?,?,?,?)
ON CONFLICT(machine_id) DO UPDATE SET
  machine_name=CASE
    WHEN machines.name_locked = 1 THEN machines.machine_name
    WHEN excluded.machine_name != '' THEN excluded.machine_name
    ELSE machines.machine_name
  END,
  platform=CASE WHEN excluded.platform != '' THEN excluded.platform ELSE machines.platform END,
  online=1,
  last_seen_at=excluded.last_seen_at
`, req.MachineID, req.MachineName, req.Platform, 1, formatSQLiteTime(now))

	seenProj := map[string]struct{}{}
	touchedRaw := map[rollupTargetKey]struct{}{}
	touchedRoot := map[rollupTargetKey]struct{}{}
	touchedHours := map[string]struct{}{}
	for _, raw := range req.Events {
		e, ok := sanitizeUsageEvent(req.MachineID, raw)
		if !ok {
			continue
		}
		if e.SessionID != "" && (e.Cwd != "" || e.SessionTitle != "") {
			pk := e.Agent + "\x00" + e.SessionID
			if _, done := seenProj[pk]; !done {
				seenProj[pk] = struct{}{}
				if upsertSessionProjectTx(tx, e.MachineID, e.Agent, e.SessionID, req.MachineName, e.Cwd, e.SessionTitle, formatSQLiteTime(now)) {
					touchedRaw[rollupTargetKey{e.MachineID, e.Agent, e.SessionID}] = struct{}{}
					if e.ParentSessionID != "" {
						touchedRoot[rollupTargetKey{e.MachineID, e.Agent, e.ParentSessionID}] = struct{}{}
					} else {
						touchedRoot[rollupTargetKey{e.MachineID, e.Agent, e.SessionID}] = struct{}{}
					}
				}
			}
		}
		repCost := 0.0
		if e.ReportedCostUSD != nil && *e.ReportedCostUSD > 0 {
			repCost = *e.ReportedCostUSD
		}
		tier := PromptContextTier(e.InputTokens, e.CacheHitTokens, e.CacheWriteTokens)
		isTurn := 0
		if e.IsTurnStart {
			isTurn = 1
		}
		res, err := tx.Exec(`
INSERT OR IGNORE INTO usage_events(
  dedupe_key, machine_id, agent, account_key, model, response_model, session_id, parent_session_id, occurred_at,
  input_tokens, output_tokens, reasoning_tokens, cache_write_tokens, cache_write_1h_tokens,
  cache_hit_tokens, reported_cost_usd, prompt_tier, duration_ms, ttft_ms, streaming_ms, is_turn_start, created_at
) VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)
`, e.DedupeKey, e.MachineID, e.Agent, e.AccountKey, e.Model, e.ResponseModel, e.SessionID, e.ParentSessionID, formatSQLiteTime(e.OccurredAt),
			e.InputTokens, e.OutputTokens, e.ReasoningTokens, e.CacheWriteTokens, e.CacheWrite1hTokens,
			e.CacheHitTokens, repCost, tier, e.DurationMs, e.TTFTMs, e.StreamingMs, isTurn, formatSQLiteTime(now))
		if err != nil {
			continue
		}
		n, _ := res.RowsAffected()
		changedRow := n > 0
		if !changedRow {
			// 重复 dedupe_key：读取既有记录并用 mergeTimingTriple 保持回填三元组内部自洽（绝不写出 ttft_ms > duration_ms）。
			var oldModel, oldRespModel, oldParent, oldAccKey string
			var oldRep float64
			var oldDur, oldTTFT, oldStream int64
			if qErr := tx.QueryRow(`
SELECT model, COALESCE(response_model,''), COALESCE(parent_session_id,''), COALESCE(account_key,''), reported_cost_usd, duration_ms, ttft_ms, streaming_ms
FROM usage_events WHERE dedupe_key = ?`, e.DedupeKey).Scan(&oldModel, &oldRespModel, &oldParent, &oldAccKey, &oldRep, &oldDur, &oldTTFT, &oldStream); qErr == nil {
				newModel := oldModel
				if isUnknownUsageModel(oldModel) && !isUnknownUsageModel(e.Model) {
					newModel = e.Model
				}
				newRespModel := oldRespModel
				if e.ResponseModel != "" && oldRespModel != e.ResponseModel {
					newRespModel = e.ResponseModel
				}
				newParent := oldParent
				if oldParent == "" && e.ParentSessionID != "" {
					newParent = e.ParentSessionID
				}
				newAccKey := oldAccKey
				if oldAccKey == "" && e.AccountKey != "" {
					newAccKey = e.AccountKey
				}
				newRep := oldRep
				if oldRep == 0 && repCost > 0 {
					newRep = repCost
				}
				newDur, newTTFT, newStream, timingChanged := mergeTimingTriple(
					oldDur, oldTTFT, oldStream,
					e.DurationMs, e.TTFTMs, e.StreamingMs,
				)
				if newModel != oldModel || newRespModel != oldRespModel || newParent != oldParent || newAccKey != oldAccKey || newRep != oldRep || timingChanged {
					if uRes, uErr := tx.Exec(`
UPDATE usage_events
SET model = ?, response_model = ?, parent_session_id = ?, account_key = ?, reported_cost_usd = ?, duration_ms = ?, ttft_ms = ?, streaming_ms = ?
WHERE dedupe_key = ?`,
						newModel, newRespModel, newParent, newAccKey, newRep, newDur, newTTFT, newStream, e.DedupeKey); uErr == nil {
						if un, _ := uRes.RowsAffected(); un > 0 {
							changedRow = true
						}
					}
				}
			}
		}
		if !changedRow {
			duplicates++
		} else {
			accepted++
			touchedHours[e.OccurredAt.UTC().Format("2006-01-02T15")] = struct{}{}
			if e.SessionID != "" {
				touchedRaw[rollupTargetKey{e.MachineID, e.Agent, e.SessionID}] = struct{}{}
				rootSID := e.ParentSessionID
				if rootSID == "" {
					rootSID = e.SessionID
				}
				touchedRoot[rollupTargetKey{e.MachineID, e.Agent, rootSID}] = struct{}{}
			}
		}
	}
	if len(req.TimingPatches) > 0 {
		for _, rawPatch := range req.TimingPatches {
			patch, ok := sanitizeTimingPatch(rawPatch)
			if !ok {
				continue
			}
			pWhere := []string{"machine_id = ?", "agent = ?"}
			pArgs := []interface{}{req.MachineID, patch.Agent}
			pWhere, pArgs = appendTimeBoundLower(pWhere, pArgs, "occurred_at", patch.OccurredAt.UTC().Add(-timingPatchMatchWindow))
			pWhere, pArgs = appendTimeBoundUpper(pWhere, pArgs, "occurred_at", patch.OccurredAt.UTC().Add(timingPatchMatchWindow))
			rows, qErr := tx.Query(`
SELECT dedupe_key, model, COALESCE(response_model,''), session_id, parent_session_id, occurred_at, output_tokens, reasoning_tokens, duration_ms, ttft_ms, streaming_ms
FROM usage_events
WHERE `+strings.Join(pWhere, " AND "), pArgs...)
			if qErr != nil {
				continue
			}
			var bestKey, bestRespModel, bestSID, bestParent string
			var bestOcc time.Time
			var bestDur, bestTTFT, bestStream int64
			bestScore := -1
			bestDiff := int64(1<<62 - 1)
			for rows.Next() {
				var dk, model, respModel, sid, parent, occRaw string
				var outTok, reasonTok, durMs, ttftMs, streamMs int64
				if err := rows.Scan(&dk, &model, &respModel, &sid, &parent, &occRaw, &outTok, &reasonTok, &durMs, &ttftMs, &streamMs); err != nil {
					continue
				}
				occ, err := parseSQLiteTime(occRaw)
				if err != nil {
					continue
				}
				sc, diffMs := scoreTimingPatchCandidate(
					patch, model, respModel, sid, occ, outTok, reasonTok, durMs, ttftMs, streamMs,
				)
				if sc < 0 {
					continue
				}
				if sc > bestScore || (sc == bestScore && diffMs < bestDiff) {
					bestScore = sc
					bestDiff = diffMs
					bestKey = dk
					bestRespModel = respModel
					bestSID = sid
					bestParent = parent
					bestOcc = occ
					bestDur = durMs
					bestTTFT = ttftMs
					bestStream = streamMs
				}
			}
			_ = rows.Close()
			if bestKey == "" {
				continue
			}
			newDur, newTTFT, newStream, changed := mergeTimingTriple(
				bestDur, bestTTFT, bestStream,
				patch.DurationMs, patch.TTFTMs, patch.StreamingMs,
			)
			newRespModel := bestRespModel
			if bestRespModel == "" && patch.ResponseModel != "" {
				newRespModel = patch.ResponseModel
				changed = true
			}
			if !changed {
				continue
			}
			res, uErr := tx.Exec(`
UPDATE usage_events
SET duration_ms = ?, ttft_ms = ?, streaming_ms = ?, response_model = ?
WHERE dedupe_key = ?`, newDur, newTTFT, newStream, newRespModel, bestKey)
			if uErr != nil {
				continue
			}
			if n, _ := res.RowsAffected(); n > 0 {
				accepted++
				touchedHours[bestOcc.UTC().Format("2006-01-02T15")] = struct{}{}
				if bestSID != "" {
					touchedRaw[rollupTargetKey{req.MachineID, patch.Agent, bestSID}] = struct{}{}
					rootSID := bestParent
					if rootSID == "" {
						rootSID = bestSID
					}
					touchedRoot[rollupTargetKey{req.MachineID, patch.Agent, rootSID}] = struct{}{}
				}
			}
		}
	}
	if len(req.ContextSnapshots) > 0 {
		for _, rawSnap := range req.ContextSnapshots {
			snap, ok := sanitizeContextBreakdown(rawSnap, now)
			if !ok {
				continue
			}
			if changed, uErr := upsertContextSnapshotTx(tx, req.MachineID, snap); uErr == nil && changed {
				accepted++
			}
		}
	}
	if len(touchedHours) > 0 {
		if err := s.refreshHourlyRollupsTx(tx, touchedHours); err != nil {
			return 0, 0
		}
	}
	if err := tx.Commit(); err != nil {
		return 0, 0
	}
	if len(touchedRaw) > 0 || len(touchedRoot) > 0 {
		s.refreshSessionRollups(touchedRaw, touchedRoot)
	}
	return accepted, duplicates
}

func (s *SQLiteStore) usageWhere(q apitypes.UsageQuery) (string, []interface{}) {
	var (
		args  []interface{}
		where []string
	)
	if !q.From.IsZero() {
		where, args = appendTimeBoundLower(where, args, "occurred_at", q.From)
	}
	if !q.To.IsZero() {
		where, args = appendTimeBoundUpper(where, args, "occurred_at", q.To)
	}
	if q.MachineID != "" {
		where = append(where, "machine_id = ?")
		args = append(args, q.MachineID)
	}
	if q.Agent != "" {
		where = append(where, "agent = ?")
		args = append(args, strings.ToLower(q.Agent))
	}
	if q.Model != "" {
		where = append(where, "model = ?")
		args = append(args, q.Model)
	}
	clause := ""
	if len(where) > 0 {
		clause = " WHERE " + strings.Join(where, " AND ")
	}
	return clause, args
}

// aggregateCostBucketsRaw 按明细表 (model, prompt_tier, has_reported_cost) 聚合（供短窗口或兜底路径使用）。
func (s *SQLiteStore) aggregateCostBucketsRaw(q apitypes.UsageQuery) map[usageCostKey]usageCostBucket {
	clause, args := s.usageWhere(q)
	sqlStr := `SELECT model, prompt_tier, CASE WHEN reported_cost_usd > 0 THEN 1 ELSE 0 END AS has_rep,
 COALESCE(SUM(reported_cost_usd),0), COALESCE(SUM(cache_write_1h_tokens),0),
 COALESCE(SUM(input_tokens),0), COALESCE(SUM(output_tokens),0), COALESCE(SUM(reasoning_tokens),0),
 COALESCE(SUM(cache_write_tokens),0), COALESCE(SUM(cache_hit_tokens),0), COALESCE(COUNT(*),0)
 FROM usage_events` + clause + ` GROUP BY model, prompt_tier, has_rep`
	rows, err := s.rdb().Query(sqlStr, args...)
	if err != nil {
		return map[usageCostKey]usageCostBucket{}
	}
	defer rows.Close()
	out := map[usageCostKey]usageCostBucket{}
	for rows.Next() {
		var model string
		var tier, hasRep int
		var repCost float64
		var cw1h, in, outn, reason, cw, ch, n int64
		if err := rows.Scan(&model, &tier, &hasRep, &repCost, &cw1h, &in, &outn, &reason, &cw, &ch, &n); err != nil {
			continue
		}
		addRowToCostMap(out, model, tier, hasRep == 1, repCost, cw1h, in, outn, reason, cw, ch, n)
	}
	return out
}

func (s *SQLiteStore) UsageSummary(q apitypes.UsageQuery) apitypes.UsageSummaryResponse {
	buckets, ts, usedRollup := s.aggregateCostBucketsFastWithTiming(q)
	resp := finalizeSummaryFromCostMap(s.LookupModelPrice, q, buckets)
	if resp.EventCount > 0 {
		if usedRollup {
			ts.applyAveragesTo(&resp.UsageMetrics)
		}
		s.enrichSummaryTiming(q, &resp.UsageMetrics, ts.totalTimedSamples(), usedRollup)
	}
	return resp
}

func (s *SQLiteStore) UsageBreakdown(q apitypes.UsageQuery) apitypes.UsageBreakdownResponse {
	groupBy := validateGroupBy(q.GroupBy)
	if groupBy == "session" {
		resp := s.usageBreakdownBySession(q)
		s.enrichBreakdownTiming(q, "session", &resp, 0, false)
		return resp
	}
	if groupBy == "project" || groupBy == "day_project" || groupBy == "hour_project" {
		resp := s.usageBreakdownByProject(q, groupBy)
		if groupBy == "project" {
			s.enrichBreakdownTiming(q, "project", &resp, 0, false)
		}
		return resp
	}
	if resp, totalTimed, ok := s.usageBreakdownFast(q, groupBy); ok {
		// 时间桶（day/hour）的均值已由小时物化表直接算好；维度排行补充精确分位数与稳健峰值。
		if groupBy == "model" || groupBy == "agent" || groupBy == "machine" {
			s.enrichBreakdownTiming(q, groupBy, &resp, totalTimed, true)
		}
		return resp
	}
	if groupBy == "machine" {
		resp := s.usageBreakdownByMachine(q)
		s.enrichBreakdownTiming(q, "machine", &resp, 0, false)
		return resp
	}
	clause, args := s.usageWhere(q)

	tzOffset := clampTZOffsetMin(q.TZOffsetMin)
	dayExpr := "substr(occurred_at, 1, 10)"
	hourExpr := "substr(occurred_at, 1, 13)"
	if tzOffset != 0 {
		mod := fmt.Sprintf("%+d minutes", tzOffset)
		dayExpr = "strftime('%Y-%m-%d', substr(occurred_at, 1, 19), '" + mod + "')"
		hourExpr = "strftime('%Y-%m-%dT%H', substr(occurred_at, 1, 19), '" + mod + "')"
	}

	var machineNames map[string]string
	if groupBy == "day_machine" || groupBy == "hour_machine" {
		machineNames = s.loadMachineNameMap()
	}

	var groupExpr string
	switch groupBy {
	case "agent":
		groupExpr = "agent"
	case "day":
		groupExpr = dayExpr
	case "hour":
		groupExpr = hourExpr
	case "day_agent":
		groupExpr = dayExpr + " || '|' || agent"
	case "hour_agent":
		groupExpr = hourExpr + " || '|' || agent"
	case "day_model":
		groupExpr = dayExpr + " || '|' || model"
	case "hour_model":
		groupExpr = hourExpr + " || '|' || model"
	case "day_machine":
		groupExpr = dayExpr + " || '|' || machine_id"
	case "hour_machine":
		groupExpr = hourExpr + " || '|' || machine_id"
	default:
		groupExpr = "model"
	}

	sqlStr := `SELECT ` + groupExpr + ` AS gkey, model, prompt_tier,
 CASE WHEN reported_cost_usd > 0 THEN 1 ELSE 0 END AS has_rep,
 COALESCE(SUM(reported_cost_usd),0), COALESCE(SUM(cache_write_1h_tokens),0),
 COALESCE(SUM(input_tokens),0), COALESCE(SUM(output_tokens),0), COALESCE(SUM(reasoning_tokens),0),
 COALESCE(SUM(cache_write_tokens),0), COALESCE(SUM(cache_hit_tokens),0), COALESCE(COUNT(*),0)
 FROM usage_events` + clause + ` GROUP BY gkey, model, prompt_tier, has_rep`

	rows, err := s.rdb().Query(sqlStr, args...)
	if err != nil {
		return finalizeBreakdownFromCostMap(s.LookupModelPrice, q, groupBy, map[string]map[usageCostKey]usageCostBucket{}, nil)
	}
	defer rows.Close()
	groups := map[string]map[usageCostKey]usageCostBucket{}
	for rows.Next() {
		var gkey, model string
		var tier, hasRep int
		var repCost float64
		var cw1h, in, outn, reason, cw, ch, n int64
		if err := rows.Scan(&gkey, &model, &tier, &hasRep, &repCost, &cw1h, &in, &outn, &reason, &cw, &ch, &n); err != nil {
			continue
		}
		if groupBy == "day_machine" || groupBy == "hour_machine" {
			if parts := strings.SplitN(gkey, "|", 2); len(parts) == 2 {
				mname := strings.TrimSpace(machineNames[parts[1]])
				if mname == "" {
					mname = nonEmptyGroupPart(parts[1])
				}
				gkey = parts[0] + "|" + mname
			}
		} else if groupBy == "day_agent" || groupBy == "hour_agent" || groupBy == "day_model" || groupBy == "hour_model" {
			if parts := strings.SplitN(gkey, "|", 2); len(parts) == 2 {
				gkey = parts[0] + "|" + nonEmptyGroupPart(parts[1])
			}
		}
		if gkey == "" {
			gkey = "unknown"
		}
		if groups[gkey] == nil {
			groups[gkey] = map[usageCostKey]usageCostBucket{}
		}
		addRowToCostMap(groups[gkey], model, tier, hasRep == 1, repCost, cw1h, in, outn, reason, cw, ch, n)
	}
	resp := finalizeBreakdownFromCostMap(s.LookupModelPrice, q, groupBy, groups, nil)
	s.enrichBreakdownTiming(q, groupBy, &resp, 0, false)
	return resp
}

// usageBreakdownBySession 先在明细表按索引单遍聚合，再在内存中合并子代理并关联设备/标题元数据（避免每行多表 JOIN）。
func (s *SQLiteStore) usageBreakdownBySession(q apitypes.UsageQuery) apitypes.UsageBreakdownResponse {
	clause, args := s.usageWhere(q)
	sqlStr := `
SELECT
  machine_id, agent, COALESCE(session_id,''), COALESCE(parent_session_id,''),
  model, prompt_tier, CASE WHEN reported_cost_usd > 0 THEN 1 ELSE 0 END AS has_rep,
  COALESCE(SUM(reported_cost_usd),0), COALESCE(SUM(cache_write_1h_tokens),0),
  COALESCE(SUM(input_tokens),0), COALESCE(SUM(output_tokens),0), COALESCE(SUM(reasoning_tokens),0),
  COALESCE(SUM(cache_write_tokens),0), COALESCE(SUM(cache_hit_tokens),0), COALESCE(COUNT(*),0),
  COALESCE(MIN(occurred_at),''), COALESCE(MAX(occurred_at),''),
  COALESCE(SUM(duration_ms),0), COALESCE(SUM(is_turn_start),0)
FROM usage_events` + clause + `
GROUP BY machine_id, agent, COALESCE(session_id,''), COALESCE(parent_session_id,''), model, prompt_tier, has_rep`

	machineNames, projMeta, liveMeta := s.loadProjectAndSessionMetaMaps()

	rows, err := s.rdb().Query(sqlStr, args...)
	if err != nil {
		return finalizeBreakdownFromCostMap(s.LookupModelPrice, q, "session", map[string]map[usageCostKey]usageCostBucket{}, nil)
	}
	defer rows.Close()

	type sessAgg struct {
		meta     apitypes.UsageSessionMeta
		subIDs   map[string]struct{}
		durMsSum int64
		turnSum  int64
		eventSum int64
		buckets  map[usageCostKey]usageCostBucket
	}
	byID := map[string]*sessAgg{}
	for rows.Next() {
		var mid, agent, sid, pid, model, minAtS, maxAtS string
		var tier, hasRep int
		var repCost float64
		var cw1h, in, outn, reason, cw, ch, n, durMs, turns int64
		if err := rows.Scan(
			&mid, &agent, &sid, &pid,
			&model, &tier, &hasRep, &repCost, &cw1h,
			&in, &outn, &reason, &cw, &ch, &n,
			&minAtS, &maxAtS, &durMs, &turns,
		); err != nil {
			continue
		}
		// 若事件未带 parent_session_id，兜底查实时会话表。
		if pid == "" && sid != "" {
			if lm, ok := liveMeta[rollupTargetKey{mid, agent, sid}]; ok && lm.parentSessionID != "" {
				pid = lm.parentSessionID
			}
		}
		if pid == sid {
			pid = ""
		}
		rootSID := sid
		if pid != "" {
			rootSID = pid
		}
		if rootSID == "" {
			rootSID = "unknown"
		}
		idKey := mid + "\x00" + agent + "\x00" + rootSID
		agg := byID[idKey]
		if agg == nil {
			rk := rollupTargetKey{mid, agent, rootSID}
			sp := projMeta[rk]
			ls := liveMeta[rk]
			mname := machineNames[mid]
			if mname == "" {
				if sp.machineName != "" {
					mname = sp.machineName
				} else if ls.machineName != "" {
					mname = ls.machineName
				} else {
					mname = mid
				}
			}
			title := sp.title
			if title == "" {
				title = ls.title
			}
			cwd := sp.cwd
			if cwd == "" {
				cwd = ls.cwd
			}
			agg = &sessAgg{
				meta: apitypes.UsageSessionMeta{
					MachineID:   mid,
					MachineName: mname,
					Agent:       agent,
					SessionID:   rootSID,
					Title:       title,
					Cwd:         cwd,
				},
				subIDs:  map[string]struct{}{},
				buckets: map[usageCostKey]usageCostBucket{},
			}
			byID[idKey] = agg
		}
		if pid != "" && sid != "" && sid != rootSID {
			agg.subIDs[sid] = struct{}{}
		}
		if t1, err := time.Parse(time.RFC3339Nano, minAtS); err == nil {
			if agg.meta.FirstAt.IsZero() || t1.Before(agg.meta.FirstAt) {
				agg.meta.FirstAt = t1.UTC()
			}
		}
		if t2, err := time.Parse(time.RFC3339Nano, maxAtS); err == nil {
			if agg.meta.LastAt.IsZero() || t2.After(agg.meta.LastAt) {
				agg.meta.LastAt = t2.UTC()
			}
		}
		agg.durMsSum += durMs
		agg.turnSum += turns
		agg.eventSum += n
		addRowToCostMap(agg.buckets, model, tier, hasRep == 1, repCost, cw1h, in, outn, reason, cw, ch, n)
	}

	groups := map[string]map[usageCostKey]usageCostBucket{}
	metaByKey := map[string]*apitypes.UsageSessionMeta{}
	for _, agg := range byID {
		m := agg.meta
		m.SubagentCount = int64(len(agg.subIDs))
		if m.Title == "" && m.Cwd != "" {
			norm := strings.ReplaceAll(m.Cwd, "\\", "/")
			parts := strings.Split(strings.Trim(norm, "/"), "/")
			if len(parts) > 0 && parts[len(parts)-1] != "" {
				m.Title = parts[len(parts)-1]
			}
		}
		if agg.durMsSum > 0 {
			m.DurationSec = (agg.durMsSum + 500) / 1000
		} else if !m.FirstAt.IsZero() && !m.LastAt.IsZero() && m.LastAt.After(m.FirstAt) {
			m.DurationSec = int64(m.LastAt.Sub(m.FirstAt).Seconds())
		}
		if agg.turnSum > 0 {
			m.TurnCount = agg.turnSum
		} else {
			m.TurnCount = agg.eventSum
		}
		gkey := sessionBreakdownKey(m.MachineName, m.Agent, m.SessionID, m.Title)
		groups[gkey] = agg.buckets
		metaCopy := m
		metaByKey[gkey] = &metaCopy
	}
	return finalizeBreakdownFromCostMap(s.LookupModelPrice, q, "session", groups, metaByKey)
}

// usageBreakdownByMachine groups by renamed machine_name (fallback machine_id).
func (s *SQLiteStore) usageBreakdownByMachine(q apitypes.UsageQuery) apitypes.UsageBreakdownResponse {
	clause, args := s.usageWhere(q)
	sqlStr := `
SELECT machine_id, model, prompt_tier,
 CASE WHEN reported_cost_usd > 0 THEN 1 ELSE 0 END AS has_rep,
 COALESCE(SUM(reported_cost_usd),0), COALESCE(SUM(cache_write_1h_tokens),0),
 COALESCE(SUM(input_tokens),0), COALESCE(SUM(output_tokens),0), COALESCE(SUM(reasoning_tokens),0),
 COALESCE(SUM(cache_write_tokens),0), COALESCE(SUM(cache_hit_tokens),0), COALESCE(COUNT(*),0)
FROM usage_events` + clause + `
GROUP BY machine_id, model, prompt_tier, has_rep`
	machineNames := s.loadMachineNameMap()
	rows, err := s.rdb().Query(sqlStr, args...)
	if err != nil {
		return finalizeBreakdownFromCostMap(s.LookupModelPrice, q, "machine", map[string]map[usageCostKey]usageCostBucket{}, nil)
	}
	defer rows.Close()
	groups := map[string]map[usageCostKey]usageCostBucket{}
	for rows.Next() {
		var mid, model string
		var tier, hasRep int
		var repCost float64
		var cw1h, in, outn, reason, cw, ch, n int64
		if err := rows.Scan(&mid, &model, &tier, &hasRep, &repCost, &cw1h, &in, &outn, &reason, &cw, &ch, &n); err != nil {
			continue
		}
		gkey := machineNames[mid]
		if gkey == "" {
			gkey = mid
		}
		if gkey == "" {
			gkey = "unknown"
		}
		if groups[gkey] == nil {
			groups[gkey] = map[usageCostKey]usageCostBucket{}
		}
		addRowToCostMap(groups[gkey], model, tier, hasRep == 1, repCost, cw1h, in, outn, reason, cw, ch, n)
	}
	return finalizeBreakdownFromCostMap(s.LookupModelPrice, q, "machine", groups, nil)
}

// usageBreakdownByProject 先按 (时间桶可选, machine_id, agent, session_id, model) 聚合，再在内存中映射项目目录（避免每行三表 JOIN）。
func (s *SQLiteStore) usageBreakdownByProject(q apitypes.UsageQuery, groupBy string) apitypes.UsageBreakdownResponse {
	clause, args := s.usageWhere(q)
	bucketExpr := "''"
	groupByBucket := ""
	if groupBy == "day_project" || groupBy == "hour_project" {
		tzOffset := clampTZOffsetMin(q.TZOffsetMin)
		if groupBy == "day_project" {
			bucketExpr = "substr(occurred_at, 1, 10)"
			if tzOffset != 0 {
				bucketExpr = fmt.Sprintf("strftime('%%Y-%%m-%%d', substr(occurred_at, 1, 19), '%+d minutes')", tzOffset)
			}
		} else {
			bucketExpr = "substr(occurred_at, 1, 13)"
			if tzOffset != 0 {
				bucketExpr = fmt.Sprintf("strftime('%%Y-%%m-%%dT%%H', substr(occurred_at, 1, 19), '%+d minutes')", tzOffset)
			}
		}
		groupByBucket = "bucket, "
	}

	sqlStr := `
SELECT
  ` + bucketExpr + ` AS bucket,
  machine_id, agent, COALESCE(session_id,''), model, prompt_tier,
  CASE WHEN reported_cost_usd > 0 THEN 1 ELSE 0 END AS has_rep,
  COALESCE(SUM(reported_cost_usd),0), COALESCE(SUM(cache_write_1h_tokens),0),
  COALESCE(SUM(input_tokens),0), COALESCE(SUM(output_tokens),0), COALESCE(SUM(reasoning_tokens),0),
  COALESCE(SUM(cache_write_tokens),0), COALESCE(SUM(cache_hit_tokens),0), COALESCE(COUNT(*),0)
FROM usage_events` + clause + `
GROUP BY ` + groupByBucket + `machine_id, agent, COALESCE(session_id,''), model, prompt_tier, has_rep`

	machineNames, projMeta, liveMeta := s.loadProjectAndSessionMetaMaps()
	rows, err := s.rdb().Query(sqlStr, args...)
	if err != nil {
		return finalizeBreakdownFromCostMap(s.LookupModelPrice, q, groupBy, map[string]map[usageCostKey]usageCostBucket{}, nil)
	}
	defer rows.Close()
	groups := map[string]map[usageCostKey]usageCostBucket{}
	for rows.Next() {
		var bucket, mid, agent, sid, model string
		var tier, hasRep int
		var repCost float64
		var cw1h, in, outn, reason, cw, ch, n int64
		if err := rows.Scan(&bucket, &mid, &agent, &sid, &model, &tier, &hasRep, &repCost, &cw1h, &in, &outn, &reason, &cw, &ch, &n); err != nil {
			continue
		}
		rk := rollupTargetKey{mid, agent, sid}
		sp := projMeta[rk]
		ls := liveMeta[rk]
		mname := machineNames[mid]
		if mname == "" {
			if sp.machineName != "" {
				mname = sp.machineName
			} else if ls.machineName != "" {
				mname = ls.machineName
			} else if mid != "" {
				mname = mid
			} else {
				mname = "unknown"
			}
		}
		cwd := sp.cwd
		if cwd == "" {
			cwd = ls.cwd
		}
		if cwd == "" {
			cwd = "未知项目"
		}
		gkey := mname + "\x1f" + cwd
		if groupBy == "day_project" || groupBy == "hour_project" {
			gkey = bucket + "|" + gkey
		}
		if groups[gkey] == nil {
			groups[gkey] = map[usageCostKey]usageCostBucket{}
		}
		addRowToCostMap(groups[gkey], model, tier, hasRep == 1, repCost, cw1h, in, outn, reason, cw, ch, n)
	}
	return finalizeBreakdownFromCostMap(s.LookupModelPrice, q, groupBy, groups, nil)
}

// usageWherePrefixed is like usageWhere but qualifies columns with a table prefix (e.g. "e.").
func (s *SQLiteStore) usageWherePrefixed(q apitypes.UsageQuery, prefix string) (string, []interface{}) {
	var (
		args  []interface{}
		where []string
	)
	if !q.From.IsZero() {
		where, args = appendTimeBoundLower(where, args, prefix+"occurred_at", q.From)
	}
	if !q.To.IsZero() {
		where, args = appendTimeBoundUpper(where, args, prefix+"occurred_at", q.To)
	}
	if q.MachineID != "" {
		where = append(where, prefix+"machine_id = ?")
		args = append(args, q.MachineID)
	}
	if q.Agent != "" {
		where = append(where, prefix+"agent = ?")
		args = append(args, strings.ToLower(q.Agent))
	}
	if q.Model != "" {
		where = append(where, prefix+"model = ?")
		args = append(args, q.Model)
	}
	clause := ""
	if len(where) > 0 {
		clause = " WHERE " + strings.Join(where, " AND ")
	}
	return clause, args
}

func (s *SQLiteStore) ApplyReport(req apitypes.ReportRequest) (changed []apitypes.Session, wasOnline bool) {
	now := req.ReportedAt
	if now.IsZero() {
		now = time.Now().UTC()
	}

	tx, err := s.db.Begin()
	if err != nil {
		return nil, false
	}
	defer func() { _ = tx.Rollback() }()

	var online int
	var prevName string
	err = tx.QueryRow(`SELECT online, machine_name FROM machines WHERE machine_id = ?`, req.MachineID).Scan(&online, &prevName)
	if err == nil {
		wasOnline = online == 1
	} else if err != sql.ErrNoRows {
		return nil, false
	}

	arch := strings.ToLower(strings.TrimSpace(req.Arch))
	binSHA := strings.ToLower(strings.TrimSpace(req.BinarySHA256))
	_, err = tx.Exec(`
INSERT INTO machines(machine_id, machine_name, platform, arch, version, binary_sha256, online, last_seen_at)
VALUES(?,?,?,?,?,?,?,?)
ON CONFLICT(machine_id) DO UPDATE SET
  machine_name=CASE WHEN machines.name_locked = 1 THEN machines.machine_name ELSE excluded.machine_name END,
  platform=excluded.platform,
  arch=CASE WHEN excluded.arch != '' THEN excluded.arch ELSE machines.arch END,
  version=CASE WHEN excluded.version != '' THEN excluded.version ELSE machines.version END,
  binary_sha256=CASE WHEN excluded.binary_sha256 != '' THEN excluded.binary_sha256 ELSE machines.binary_sha256 END,
  online=1,
  last_seen_at=excluded.last_seen_at
`, req.MachineID, req.MachineName, req.Platform, arch, req.Version, binSHA, 1, formatSQLiteTime(now))
	if err != nil {
		return nil, false
	}
	if req.MCPGateway != nil {
		if err := upsertMCPMachineSummaryTx(tx, req.MachineID, *req.MCPGateway, now); err != nil {
			return nil, false
		}
	}

	// Prefer locked/custom display name for sessions, history, and notifications.
	effectiveName := req.MachineName
	if err = tx.QueryRow(`SELECT machine_name FROM machines WHERE machine_id = ?`, req.MachineID).Scan(&effectiveName); err != nil {
		effectiveName = req.MachineName
	}

	// Report is a full snapshot for this machine: upsert present sessions, drop the rest.
	keep := make(map[string]struct{}, len(req.Sessions))
	dirtyMetaRaw := map[rollupTargetKey]struct{}{}
	dirtyMetaRoot := map[rollupTargetKey]struct{}{}
	for _, sess := range req.Sessions {
		if sess.SessionID == "" || sess.Agent == "" || !sess.State.Valid() {
			continue
		}
		keep[sess.Agent+"\x00"+sess.SessionID] = struct{}{}
		sess.MachineID = req.MachineID
		sess.MachineName = effectiveName
		if sess.UpdatedAt.IsZero() {
			sess.UpdatedAt = now
		}

		var oldState string
		var oldStarted sql.NullString
		err = tx.QueryRow(`
SELECT state, started_at FROM sessions WHERE machine_id=? AND agent=? AND session_id=?
`, req.MachineID, sess.Agent, sess.SessionID).Scan(&oldState, &oldStarted)
		exists := err == nil
		if err != nil && err != sql.ErrNoRows {
			return nil, false
		}
		// started_at = start of current working streak only; null otherwise.
		var startedSQL interface{}
		sess.StartedAt = nil
		if sess.State == apitypes.StateWorking {
			enteringWorking := !exists || oldState != string(apitypes.StateWorking)
			if !enteringWorking && exists && oldStarted.Valid && oldStarted.String != "" {
				if tt, perr := parseSQLiteTime(oldStarted.String); perr == nil {
					startedSQL = formatSQLiteTime(tt)
					sess.StartedAt = &tt
				}
			}
			if sess.StartedAt == nil {
				tt := sess.UpdatedAt
				if tt.IsZero() {
					tt = now
				}
				startedSQL = formatSQLiteTime(tt)
				sess.StartedAt = &tt
			}
		}

		// 优先保留已有真实会话标题，同时提炼本次状态流转的实际摘要与工作耗时。
		statusTitle := extractSessionTitleFromStatus(sess)
		effectiveTitle := statusTitle
		if effectiveTitle == "" {
			effectiveTitle = sess.Message
		}
		var durationSec int64
		if exists && oldState == string(apitypes.StateWorking) &&
			(sess.State == apitypes.StateDone || sess.State == apitypes.StateConfirm) &&
			oldStarted.Valid && oldStarted.String != "" {
			if st, perr := parseSQLiteTime(oldStarted.String); perr == nil {
				endAt := sess.UpdatedAt
				if endAt.IsZero() {
					endAt = now
				}
				if d := int64(endAt.Sub(st).Seconds()); d > 0 && d < 24*3600 {
					durationSec = d
				}
			}
		}

		if !exists || oldState != string(sess.State) {
			from := apitypes.SessionState("")
			if exists {
				from = apitypes.SessionState(oldState)
			}
			histDetail := buildHistoryTransitionDetail(sess, sess.State, effectiveTitle)
			_, err = tx.Exec(`
INSERT INTO history(machine_id, machine_name, agent, session_id, display_name, from_state, to_state, message, detail, duration_sec, at)
VALUES(?,?,?,?,?,?,?,?,?,?,?)
`, sess.MachineID, sess.MachineName, sess.Agent, sess.SessionID, sess.DisplayName, string(from), string(sess.State), effectiveTitle, histDetail, durationSec, formatSQLiteTime(sess.UpdatedAt))
			if err != nil {
				return nil, false
			}
			changed = append(changed, sess)
		}
		_, err = tx.Exec(`
INSERT INTO sessions(machine_id, agent, session_id, machine_name, display_name, state, confidence, attention_reason, message, cwd, last_assistant_message, parent_session_id, started_at, updated_at)
VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?)
ON CONFLICT(machine_id, agent, session_id) DO UPDATE SET
  machine_name=excluded.machine_name,
  display_name=excluded.display_name,
  state=excluded.state,
  confidence=excluded.confidence,
  attention_reason=excluded.attention_reason,
  message=excluded.message,
  cwd=CASE WHEN excluded.cwd != '' THEN excluded.cwd ELSE sessions.cwd END,
  last_assistant_message=CASE WHEN excluded.last_assistant_message != '' THEN excluded.last_assistant_message ELSE sessions.last_assistant_message END,
  parent_session_id=excluded.parent_session_id,
  started_at=excluded.started_at,
  updated_at=excluded.updated_at
`, sess.MachineID, sess.Agent, sess.SessionID, sess.MachineName, sess.DisplayName, string(sess.State), sess.Confidence, sess.AttentionReason, sess.Message, sess.Cwd, sess.LastAssistantMessage, sess.ParentSessionID, startedSQL, formatSQLiteTime(sess.UpdatedAt))
		if err != nil {
			return nil, false
		}
		// Durable project map: keep cwd & protected real session title (never overwrite real title with project dir name).
		if strings.TrimSpace(sess.Cwd) != "" || statusTitle != "" || strings.TrimSpace(sess.MachineName) != "" {
			if upsertSessionProjectTx(tx, sess.MachineID, sess.Agent, sess.SessionID, sess.MachineName, sess.Cwd, statusTitle, formatSQLiteTime(sess.UpdatedAt)) {
				rk := rollupTargetKey{sess.MachineID, sess.Agent, sess.SessionID}
				dirtyMetaRaw[rk] = struct{}{}
				if strings.TrimSpace(sess.ParentSessionID) != "" {
					dirtyMetaRoot[rollupTargetKey{sess.MachineID, sess.Agent, sess.ParentSessionID}] = struct{}{}
				} else {
					dirtyMetaRoot[rk] = struct{}{}
				}
			}
		}
	}

	// Partial reporters (e.g. the pi extension) upsert without pruning: only a
	// true full snapshot may drop sessions absent from the report.
	if req.FullSnapshot == nil || *req.FullSnapshot {
		// Remove sessions no longer reported by this machine (prevents forever-zombies).
		rows, err := tx.Query(`
SELECT agent, session_id, display_name, state, message FROM sessions WHERE machine_id=?
`, req.MachineID)
		if err != nil {
			return nil, false
		}
		type staleRow struct {
			agent, sid, display, state, message string
		}
		var stale []staleRow
		for rows.Next() {
			var r staleRow
			if err := rows.Scan(&r.agent, &r.sid, &r.display, &r.state, &r.message); err != nil {
				rows.Close()
				return nil, false
			}
			if _, ok := keep[r.agent+"\x00"+r.sid]; !ok {
				stale = append(stale, r)
			}
		}
		rows.Close()
		for _, r := range stale {
			if r.state != string(apitypes.StateIdle) {
				gone := apitypes.Session{
					MachineID:   req.MachineID,
					MachineName: effectiveName,
					Agent:       r.agent,
					SessionID:   r.sid,
					DisplayName: r.display,
					State:       apitypes.StateIdle,
					Message:     r.message,
					UpdatedAt:   now,
				}
				_, err = tx.Exec(`
INSERT INTO history(machine_id, machine_name, agent, session_id, display_name, from_state, to_state, message, at)
VALUES(?,?,?,?,?,?,?,?,?)
`, req.MachineID, effectiveName, r.agent, r.sid, r.display, r.state, string(apitypes.StateIdle), r.message, formatSQLiteTime(now))
				if err != nil {
					return nil, false
				}
				changed = append(changed, gone)
			}
			if _, err = tx.Exec(`
DELETE FROM sessions WHERE machine_id=? AND agent=? AND session_id=?
`, req.MachineID, r.agent, r.sid); err != nil {
				return nil, false
			}
		}
	}

	if err := tx.Commit(); err != nil {
		return nil, false
	}
	if len(dirtyMetaRaw) > 0 || len(dirtyMetaRoot) > 0 {
		s.refreshSessionRollups(dirtyMetaRaw, dirtyMetaRoot)
	}
	s.attachRealUsage(changed)
	return changed, wasOnline
}

func (s *SQLiteStore) RenameMachine(machineID, name string) (apitypes.Machine, error) {
	name = strings.TrimSpace(name)
	if machineID == "" {
		return apitypes.Machine{}, fmt.Errorf("machine_id required")
	}
	if name == "" {
		return apitypes.Machine{}, fmt.Errorf("name required")
	}
	res, err := s.db.Exec(`
UPDATE machines SET machine_name=?, name_locked=1 WHERE machine_id=?
`, name, machineID)
	if err != nil {
		return apitypes.Machine{}, err
	}
	n, _ := res.RowsAffected()
	if n == 0 {
		return apitypes.Machine{}, fmt.Errorf("machine not found")
	}
	_, _ = s.db.Exec(`UPDATE sessions SET machine_name=? WHERE machine_id=?`, name, machineID)
	_, _ = s.db.Exec(`UPDATE session_projects SET machine_name=? WHERE machine_id=?`, name, machineID)
	_, _ = s.db.Exec(`UPDATE session_rollups SET machine_name=? WHERE machine_id=?`, name, machineID)
	if s.ftsEnabled {
		_, _ = s.db.Exec(`INSERT INTO session_rollups_fts(session_rollups_fts) VALUES('rebuild')`)
	}
	var m apitypes.Machine
	var online int
	var last string
	var mcpSummaryJSON string
	err = s.db.QueryRow(`
SELECT m.machine_id, m.machine_name, m.platform, COALESCE(m.arch,''), COALESCE(m.version,''), COALESCE(m.binary_sha256,''), m.online, m.last_seen_at, COALESCE(ms.summary_json,'')
FROM machines m
LEFT JOIN mcp_machine_status ms ON ms.machine_id = m.machine_id
WHERE m.machine_id=?
`, machineID).Scan(&m.MachineID, &m.MachineName, &m.Platform, &m.Arch, &m.Version, &m.BinarySHA256, &online, &last, &mcpSummaryJSON)
	if err != nil {
		return apitypes.Machine{}, err
	}
	m.Online = online == 1
	m.LastSeenAt, _ = time.Parse(time.RFC3339Nano, last)
	if strings.TrimSpace(mcpSummaryJSON) != "" {
		var summary apitypes.MCPMachineSummary
		if json.Unmarshal([]byte(mcpSummaryJSON), &summary) == nil {
			m.MCPGateway = &summary
		}
	}
	return m, nil
}

// DeleteMachine 在单个事务内永久删除设备及其关联的全部表数据并重建检索索引。
func (s *SQLiteStore) DeleteMachine(machineID string) error {
	machineID = strings.TrimSpace(machineID)
	if machineID == "" {
		return fmt.Errorf("machine_id required")
	}
	tx, err := s.db.Begin()
	if err != nil {
		return err
	}
	defer func() { _ = tx.Rollback() }()

	res, err := tx.Exec(`DELETE FROM machines WHERE machine_id=?`, machineID)
	if err != nil {
		return err
	}
	n, _ := res.RowsAffected()
	if n == 0 {
		return ErrMachineNotFound
	}

	cleanupStmts := []string{
		`DELETE FROM sessions WHERE machine_id=?`,
		`DELETE FROM history WHERE machine_id=?`,
		`DELETE FROM usage_events WHERE machine_id=?`,
		`DELETE FROM usage_hourly_rollups WHERE machine_id=?`,
		`DELETE FROM session_projects WHERE machine_id=?`,
		`DELETE FROM session_rollups WHERE machine_id=?`,
		`DELETE FROM machine_commands WHERE machine_id=?`,
		`DELETE FROM agent_quotas WHERE machine_id=?`,
		`DELETE FROM machine_quota_diagnostics WHERE machine_id=?`,
		`DELETE FROM session_context_snapshots WHERE machine_id=?`,
	}
	for _, stmt := range cleanupStmts {
		if _, err := tx.Exec(stmt, machineID); err != nil {
			return err
		}
	}
	if err := deleteMCPMachineDataTx(tx, machineID); err != nil {
		return err
	}
	if err := deleteSkillMachineDataTx(tx, machineID); err != nil {
		return err
	}
	if s.ftsEnabled {
		if _, err := tx.Exec(`INSERT INTO session_rollups_fts(session_rollups_fts) VALUES('rebuild')`); err != nil {
			return err
		}
	}
	return tx.Commit()
}

func (s *SQLiteStore) ListMachines() []apitypes.Machine {
	rows, err := s.rdb().Query(`
SELECT m.machine_id, m.machine_name, m.platform, COALESCE(m.arch,''), COALESCE(m.version,''), COALESCE(m.binary_sha256,''), m.online, m.last_seen_at, COALESCE(ms.summary_json,'')
FROM machines m
LEFT JOIN mcp_machine_status ms ON ms.machine_id = m.machine_id`)
	if err != nil {
		return nil
	}
	defer rows.Close()
	var out []apitypes.Machine
	for rows.Next() {
		var m apitypes.Machine
		var online int
		var last string
		var mcpSummaryJSON string
		if err := rows.Scan(&m.MachineID, &m.MachineName, &m.Platform, &m.Arch, &m.Version, &m.BinarySHA256, &online, &last, &mcpSummaryJSON); err != nil {
			continue
		}
		m.Online = online == 1
		m.LastSeenAt, _ = time.Parse(time.RFC3339Nano, last)
		if strings.TrimSpace(mcpSummaryJSON) != "" {
			var summary apitypes.MCPMachineSummary
			if json.Unmarshal([]byte(mcpSummaryJSON), &summary) == nil {
				m.MCPGateway = &summary
			}
		}
		out = append(out, m)
	}
	if out == nil {
		out = []apitypes.Machine{}
	}
	return out
}

func (s *SQLiteStore) ListSessions(machineID string) []apitypes.Session {
	var rows *sql.Rows
	var err error
	if machineID == "" {
		rows, err = s.rdb().Query(`SELECT machine_id, agent, session_id, machine_name, display_name, state, COALESCE(confidence,''), COALESCE(attention_reason,''), message, COALESCE(cwd,''), COALESCE(last_assistant_message,''), COALESCE(parent_session_id,''), COALESCE(started_at,''), updated_at FROM sessions`)
	} else {
		rows, err = s.rdb().Query(`SELECT machine_id, agent, session_id, machine_name, display_name, state, COALESCE(confidence,''), COALESCE(attention_reason,''), message, COALESCE(cwd,''), COALESCE(last_assistant_message,''), COALESCE(parent_session_id,''), COALESCE(started_at,''), updated_at FROM sessions WHERE machine_id=?`, machineID)
	}
	if err != nil {
		return nil
	}
	defer rows.Close()
	var out []apitypes.Session
	for rows.Next() {
		var sess apitypes.Session
		var st, parentID, started, updated string
		if err := rows.Scan(&sess.MachineID, &sess.Agent, &sess.SessionID, &sess.MachineName, &sess.DisplayName, &st, &sess.Confidence, &sess.AttentionReason, &sess.Message, &sess.Cwd, &sess.LastAssistantMessage, &parentID, &started, &updated); err != nil {
			continue
		}
		sess.State = apitypes.SessionState(st)
		sess.ParentSessionID = parentID
		sess.UpdatedAt, _ = time.Parse(time.RFC3339Nano, updated)
		if started != "" {
			if t, perr := time.Parse(time.RFC3339Nano, started); perr == nil {
				sess.StartedAt = &t
			} else if t, perr := time.Parse(time.RFC3339, started); perr == nil {
				sess.StartedAt = &t
			}
		}
		out = append(out, sess)
	}
	if out == nil {
		out = []apitypes.Session{}
	}
	s.attachRealUsage(out)
	return out
}

// attachRealUsage 按主键点查 session_rollups（回退索引查 usage_events），避免全表扫描 30 万行用量事件。
func (s *SQLiteStore) attachRealUsage(list []apitypes.Session) {
	if len(list) == 0 {
		return
	}
	rdb := s.rdb()
	for i := range list {
		mid := list[i].MachineID
		ag := strings.ToLower(list[i].Agent)
		sid := list[i].SessionID
		if mid == "" || sid == "" {
			continue
		}
		var sum int64
		err := rdb.QueryRow(`
SELECT real_usage FROM session_rollups
WHERE rollup_kind=0 AND machine_id=? AND agent=? AND session_id=?`,
			mid, ag, sid).Scan(&sum)
		if err == nil {
			list[i].RealUsage = sum
			continue
		}
		// 汇总表尚无该会话时，按 idx_usage_session_at 索引点查（+agent 避免 SQLite 误选 idx_usage_parent_sid）。
		_ = rdb.QueryRow(`
SELECT COALESCE(SUM(input_tokens + output_tokens + cache_write_tokens + cache_hit_tokens), 0)
FROM usage_events
WHERE machine_id=? AND session_id=? AND +agent=?`,
			mid, sid, ag).Scan(&sum)
		list[i].RealUsage = sum
	}
}

func (s *SQLiteStore) SessionUsage(q apitypes.SessionUsageQuery) apitypes.SessionUsageResponse {
	machineID := strings.TrimSpace(q.MachineID)
	agent := strings.ToLower(strings.TrimSpace(q.Agent))
	sessionID := strings.TrimSpace(q.SessionID)
	if machineID == "" || sessionID == "" {
		return buildSessionUsageResponse(s.LookupModelPrice, q, nil)
	}
	// 使用 UNION ALL 分别命中 idx_usage_session_at 与 idx_usage_parent_sid；
	// 不在 SQL 外层加 ORDER BY occurred_at（避免 SQLite 为归并排序改走 idx_usage_agent_at 全扫描），交由 buildSessionUsageResponse 按时间排序。
	var sqlStr string
	var args []interface{}
	if agent != "" {
		sqlStr = `
SELECT agent, model, session_id, parent_session_id, occurred_at,
       input_tokens, output_tokens, reasoning_tokens, cache_write_tokens, cache_write_1h_tokens,
       cache_hit_tokens, reported_cost_usd, duration_ms, ttft_ms, streaming_ms, is_turn_start
FROM usage_events
WHERE machine_id = ? AND session_id = ? AND +agent = ?
UNION ALL
SELECT agent, model, session_id, parent_session_id, occurred_at,
       input_tokens, output_tokens, reasoning_tokens, cache_write_tokens, cache_write_1h_tokens,
       cache_hit_tokens, reported_cost_usd, duration_ms, ttft_ms, streaming_ms, is_turn_start
FROM usage_events
WHERE machine_id = ? AND agent = ? AND parent_session_id = ? AND session_id != ?`
		args = []interface{}{machineID, sessionID, agent, machineID, agent, sessionID, sessionID}
	} else {
		sqlStr = `
SELECT agent, model, session_id, parent_session_id, occurred_at,
       input_tokens, output_tokens, reasoning_tokens, cache_write_tokens, cache_write_1h_tokens,
       cache_hit_tokens, reported_cost_usd, duration_ms, ttft_ms, streaming_ms, is_turn_start
FROM usage_events
WHERE machine_id = ? AND session_id = ?
UNION ALL
SELECT agent, model, session_id, parent_session_id, occurred_at,
       input_tokens, output_tokens, reasoning_tokens, cache_write_tokens, cache_write_1h_tokens,
       cache_hit_tokens, reported_cost_usd, duration_ms, ttft_ms, streaming_ms, is_turn_start
FROM usage_events
WHERE machine_id = ? AND parent_session_id = ? AND session_id != ?`
		args = []interface{}{machineID, sessionID, machineID, sessionID, sessionID}
	}
	rows, err := s.rdb().Query(sqlStr, args...)
	if err != nil {
		return buildSessionUsageResponse(s.LookupModelPrice, q, nil)
	}
	defer rows.Close()
	var events []apitypes.UsageEvent
	for rows.Next() {
		var e apitypes.UsageEvent
		var at string
		var repCost float64
		var isTurn int
		if err := rows.Scan(&e.Agent, &e.Model, &e.SessionID, &e.ParentSessionID, &at,
			&e.InputTokens, &e.OutputTokens, &e.ReasoningTokens, &e.CacheWriteTokens, &e.CacheWrite1hTokens,
			&e.CacheHitTokens, &repCost, &e.DurationMs, &e.TTFTMs, &e.StreamingMs, &isTurn); err != nil {
			continue
		}
		t, err := time.Parse(time.RFC3339Nano, at)
		if err != nil {
			t, _ = time.Parse(time.RFC3339, at)
		}
		e.MachineID = machineID
		e.OccurredAt = t.UTC()
		if repCost > 0 {
			c := repCost
			e.ReportedCostUSD = &c
		}
		e.IsTurnStart = isTurn != 0
		if e.Model == "" {
			e.Model = "unknown"
		}
		events = append(events, e)
	}
	resp := buildSessionUsageResponse(s.LookupModelPrice, q, events)
	if resp.Meta != nil {
		ag := resp.Meta.Agent
		if ag == "" {
			ag = agent
		}
		mname, title, cwd := s.lookupSessionMetaDB(machineID, ag, sessionID)
		resp.Meta.MachineName = mname
		resp.Meta.Title = fallbackSessionTitle(title, cwd, sessionID)
		resp.Meta.Cwd = cwd
		for i := range resp.Subagents {
			_, stitle, scwd := s.lookupSessionMetaDB(machineID, ag, resp.Subagents[i].SessionID)
			resp.Subagents[i].Title = fallbackSessionTitle(firstNonEmptyStrStore(resp.Subagents[i].Title, stitle), scwd, resp.Subagents[i].SessionID)
		}
		if snap := s.lookupContextBreakdownDB(machineID, ag, sessionID); snap != nil {
			enrichContextBreakdownLimit(s.LookupModelPrice, snap, &resp)
			resp.ContextBreakdown = snap
		}
	} else if snap := s.lookupContextBreakdownDB(machineID, agent, sessionID); snap != nil {
		enrichContextBreakdownLimit(s.LookupModelPrice, snap, &resp)
		resp.ContextBreakdown = snap
	}
	return resp
}

func firstNonEmptyStrStore(vals ...string) string {
	for _, v := range vals {
		if s := strings.TrimSpace(v); s != "" {
			return s
		}
	}
	return ""
}

// upsertSessionProjectTx 安全写入或升级 session_projects，确保目录兜底名不会覆盖已有的真实会话标题。
func upsertSessionProjectTx(tx *sql.Tx, machineID, agent, sessionID, machineName, cwd, incomingTitle, nowSQL string) bool {
	if strings.TrimSpace(machineID) == "" || strings.TrimSpace(sessionID) == "" {
		return false
	}
	var curName, curCwd, curTitle string
	err := tx.QueryRow(`
SELECT COALESCE(machine_name,''), COALESCE(cwd,''), COALESCE(display_name,'')
FROM session_projects WHERE machine_id=? AND agent=? AND session_id=?`,
		machineID, agent, sessionID).Scan(&curName, &curCwd, &curTitle)

	nextName := strings.TrimSpace(curName)
	if m := strings.TrimSpace(machineName); m != "" {
		nextName = m
	}
	nextCwd := strings.TrimSpace(curCwd)
	if c := strings.TrimSpace(cwd); c != "" {
		nextCwd = c
	}
	nextTitle := pickBestSessionTitle(curTitle, incomingTitle, nextCwd, sessionID)

	if err == sql.ErrNoRows {
		if nextName == "" && nextCwd == "" && nextTitle == "" {
			return false
		}
		_, insErr := tx.Exec(`
INSERT INTO session_projects(machine_id, agent, session_id, machine_name, cwd, display_name, updated_at)
VALUES(?,?,?,?,?,?,?)`,
			machineID, agent, sessionID, nextName, nextCwd, nextTitle, nowSQL)
		return insErr == nil && (nextTitle != "" || nextCwd != "")
	}
	if err != nil {
		return false
	}
	if nextName == curName && nextCwd == curCwd && nextTitle == curTitle {
		return false
	}
	_, updErr := tx.Exec(`
UPDATE session_projects
SET machine_name=?, cwd=?, display_name=?, updated_at=?
WHERE machine_id=? AND agent=? AND session_id=?`,
		nextName, nextCwd, nextTitle, nowSQL, machineID, agent, sessionID)
	return updErr == nil && (nextTitle != curTitle || nextCwd != curCwd)
}

func (s *SQLiteStore) ListHistory(limit int) []apitypes.HistoryEntry {
	return s.ListHistoryFiltered(apitypes.HistoryQuery{Limit: limit})
}

func (s *SQLiteStore) ListHistoryFiltered(q apitypes.HistoryQuery) []apitypes.HistoryEntry {
	limit := q.Limit
	if limit <= 0 {
		limit = 50
	}
	var where []string
	var args []interface{}
	if id := strings.TrimSpace(q.MachineID); id != "" {
		where = append(where, "machine_id = ?")
		args = append(args, id)
	}
	if ag := strings.ToLower(strings.TrimSpace(q.Agent)); ag != "" {
		where = append(where, "LOWER(agent) = ?")
		args = append(args, ag)
	}
	if sid := strings.TrimSpace(q.SessionID); sid != "" {
		where = append(where, "session_id = ?")
		args = append(args, sid)
	}
	clause := ""
	if len(where) > 0 {
		clause = " WHERE " + strings.Join(where, " AND ")
	}
	args = append(args, limit)
	rows, err := s.rdb().Query(`
SELECT machine_id, machine_name, agent, session_id, display_name, from_state, to_state, message, COALESCE(detail,''), COALESCE(duration_sec,0), at
FROM history`+clause+` ORDER BY id DESC LIMIT ?
`, args...)
	if err != nil {
		return []apitypes.HistoryEntry{}
	}
	defer rows.Close()
	var out []apitypes.HistoryEntry
	for rows.Next() {
		var e apitypes.HistoryEntry
		var from, to, at string
		if err := rows.Scan(&e.MachineID, &e.MachineName, &e.Agent, &e.SessionID, &e.DisplayName, &from, &to, &e.Message, &e.Detail, &e.DurationSec, &at); err != nil {
			continue
		}
		e.FromState = apitypes.SessionState(from)
		e.ToState = apitypes.SessionState(to)
		e.At, _ = time.Parse(time.RFC3339Nano, at)
		out = append(out, e)
	}
	if out == nil {
		out = []apitypes.HistoryEntry{}
	}
	return out
}

func (s *SQLiteStore) Cleanup(maxAgeSeconds int64, maxCount int, machineOfflineAfter int64) (historyDeleted int, machinesOffline int) {
	res := s.CleanupReturning(maxAgeSeconds, maxCount, machineOfflineAfter)
	return res.HistoryDeleted, len(res.OfflineMachines)
}

func (s *SQLiteStore) CleanupReturning(maxAgeSeconds int64, maxCount int, machineOfflineAfter int64) CleanupResult {
	now := time.Now().UTC()
	var res CleanupResult
	if maxAgeSeconds > 0 {
		cut := formatSQLiteTime(now.Add(-time.Duration(maxAgeSeconds) * time.Second))
		r, err := s.db.Exec(`DELETE FROM history WHERE `+sqliteNormTSExpr("at")+` < ?`, cut)
		if err == nil {
			n, _ := r.RowsAffected()
			res.HistoryDeleted += int(n)
		}
	}
	if maxCount > 0 {
		var total int
		_ = s.db.QueryRow(`SELECT COUNT(*) FROM history`).Scan(&total)
		if total > maxCount {
			extra := total - maxCount
			r, err := s.db.Exec(`DELETE FROM history WHERE id IN (SELECT id FROM history ORDER BY id ASC LIMIT ?)`, extra)
			if err == nil {
				n, _ := r.RowsAffected()
				res.HistoryDeleted += int(n)
			}
		}
	}

	tx, err := s.db.Begin()
	if err == nil {
		committed := false
		defer func() {
			if !committed {
				_ = tx.Rollback()
			}
		}()

		if machineOfflineAfter > 0 {
			cut := formatSQLiteTime(now.Add(-time.Duration(machineOfflineAfter) * time.Second))
			rows, qerr := tx.Query(`
SELECT m.machine_id, m.machine_name, m.platform, COALESCE(m.arch,''), COALESCE(m.version,''), COALESCE(m.binary_sha256,''), m.last_seen_at, COALESCE(ms.summary_json,'')
FROM machines m
LEFT JOIN mcp_machine_status ms ON ms.machine_id = m.machine_id
WHERE m.online = 1 AND `+sqliteNormTSExpr("m.last_seen_at")+` < ?`, cut)
			if qerr == nil {
				for rows.Next() {
					var mac apitypes.Machine
					var last, mcpSummaryJSON string
					if err := rows.Scan(&mac.MachineID, &mac.MachineName, &mac.Platform, &mac.Arch, &mac.Version, &mac.BinarySHA256, &last, &mcpSummaryJSON); err != nil {
						continue
					}
					mac.Online = false
					mac.LastSeenAt, _ = parseSQLiteTime(last)
					if strings.TrimSpace(mcpSummaryJSON) != "" {
						var summary apitypes.MCPMachineSummary
						if json.Unmarshal([]byte(mcpSummaryJSON), &summary) == nil {
							mac.MCPGateway = &summary
						}
					}
					res.OfflineMachines = append(res.OfflineMachines, mac)
				}
				rows.Close()
			}
			if len(res.OfflineMachines) > 0 {
				if _, uerr := tx.Exec(`UPDATE machines SET online=0 WHERE online=1 AND `+sqliteNormTSExpr("last_seen_at")+` < ?`, cut); uerr != nil {
					res.OfflineMachines = nil
				}
			}
		}

		// 设备离线后，将其停留在「工作中 / 需确认」的会话重置为空闲并清空计时，保留「已完成」记录。
		type stuckSession struct {
			sess apitypes.Session
			from apitypes.SessionState
		}
		var stuck []stuckSession
		srows, sqerr := tx.Query(`
SELECT s.machine_id, s.agent, s.session_id,
       CASE WHEN m.machine_name != '' THEN m.machine_name ELSE s.machine_name END,
       s.display_name, s.state, COALESCE(s.confidence,''), COALESCE(s.attention_reason,''),
       s.message, COALESCE(s.cwd,''), COALESCE(s.last_assistant_message,''),
       COALESCE(s.parent_session_id,''), s.updated_at
FROM sessions s
JOIN machines m ON m.machine_id = s.machine_id
WHERE m.online = 0 AND s.state IN (?, ?)`,
			string(apitypes.StateWorking), string(apitypes.StateConfirm))
		if sqerr == nil {
			for srows.Next() {
				var sess apitypes.Session
				var st, updated string
				if err := srows.Scan(
					&sess.MachineID, &sess.Agent, &sess.SessionID, &sess.MachineName,
					&sess.DisplayName, &st, &sess.Confidence, &sess.AttentionReason,
					&sess.Message, &sess.Cwd, &sess.LastAssistantMessage,
					&sess.ParentSessionID, &updated,
				); err != nil {
					continue
				}
				sess.UpdatedAt, _ = parseSQLiteTime(updated)
				stuck = append(stuck, stuckSession{
					sess: sess,
					from: apitypes.SessionState(st),
				})
			}
			srows.Close()
		}

		nowText := formatSQLiteTime(now)
		for _, item := range stuck {
			sess := item.sess
			effectiveTitle := extractSessionTitleFromStatus(sess)
			if effectiveTitle == "" {
				effectiveTitle = sess.Message
			}
			if _, uerr := tx.Exec(`
UPDATE sessions
SET state = ?, attention_reason = '', started_at = NULL
WHERE machine_id = ? AND agent = ? AND session_id = ?`,
				string(apitypes.StateIdle), sess.MachineID, sess.Agent, sess.SessionID); uerr != nil {
				continue
			}
			_, _ = tx.Exec(`
INSERT INTO history(machine_id, machine_name, agent, session_id, display_name, from_state, to_state, message, detail, duration_sec, at)
VALUES(?,?,?,?,?,?,?,?,?,?,?)`,
				sess.MachineID, sess.MachineName, sess.Agent, sess.SessionID, sess.DisplayName,
				string(item.from), string(apitypes.StateIdle), effectiveTitle,
				"设备离线，已自动结束运行中状态", 0, nowText)
			sess.State = apitypes.StateIdle
			sess.AttentionReason = ""
			sess.StartedAt = nil
			res.ResetSessions = append(res.ResetSessions, sess)
		}

		if cerr := tx.Commit(); cerr == nil {
			committed = true
		} else {
			res.OfflineMachines = nil
			res.ResetSessions = nil
		}
	}

	s.attachRealUsage(res.ResetSessions)
	s.pruneExpiredMCPCalls(now)
	return res
}

// Ensure compile-time check.
var _ Store = (*SQLiteStore)(nil)
var _ Store = (*Memory)(nil)

// Path helper for tests.
func MustSQLite(path string) *SQLiteStore {
	s, err := NewSQLite(path)
	if err != nil {
		panic(fmt.Sprintf("sqlite: %v", err))
	}
	return s
}
