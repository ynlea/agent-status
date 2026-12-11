package store

import (
	"context"
	"database/sql"
	"encoding/json"
	"fmt"
	"strings"
	"time"

	"github.com/ynlea/agent-status/internal/mcp"
	"github.com/ynlea/agent-status/pkg/apitypes"
)

// migrateMCP 创建原生多设备 MCP 网关所需的全部 SQLite 数据表、索引及默认配置行。
func (s *SQLiteStore) migrateMCP() error {
	_, err := s.db.Exec(`
CREATE TABLE IF NOT EXISTS mcp_settings (
  id             INTEGER PRIMARY KEY CHECK (id = 1),
  config_version INTEGER NOT NULL DEFAULT 1,
  settings_json  TEXT NOT NULL,
  updated_at     TEXT NOT NULL
);

CREATE TABLE IF NOT EXISTS mcp_upstreams (
  scope        TEXT NOT NULL,
  upstream_id  TEXT NOT NULL,
  def_json     TEXT NOT NULL,
  updated_at   TEXT NOT NULL,
  PRIMARY KEY (scope, upstream_id)
);

CREATE TABLE IF NOT EXISTS mcp_projects (
  project_id   TEXT PRIMARY KEY,
  project_json TEXT NOT NULL,
  updated_at   TEXT NOT NULL
);

CREATE TABLE IF NOT EXISTS mcp_device_overrides (
  machine_id    TEXT PRIMARY KEY,
  override_json TEXT NOT NULL,
  updated_at    TEXT NOT NULL
);

CREATE TABLE IF NOT EXISTS mcp_secrets (
  scope        TEXT NOT NULL,
  name         TEXT NOT NULL,
  description  TEXT NOT NULL DEFAULT '',
  masked_hint  TEXT NOT NULL,
  enc_version  INTEGER NOT NULL DEFAULT 1,
  nonce        TEXT NOT NULL,
  ciphertext   TEXT NOT NULL,
  updated_at   TEXT NOT NULL,
  PRIMARY KEY (scope, name)
);

CREATE TABLE IF NOT EXISTS mcp_entry_tokens (
  id               TEXT PRIMARY KEY,
  name             TEXT NOT NULL,
  token_hash       TEXT NOT NULL UNIQUE,
  token_suffix     TEXT NOT NULL,
  enc_version      INTEGER NOT NULL DEFAULT 1,
  token_nonce      TEXT NOT NULL,
  token_ciphertext TEXT NOT NULL,
  agent            TEXT NOT NULL DEFAULT '',
  client_kind      TEXT NOT NULL DEFAULT '',
  color            TEXT NOT NULL DEFAULT '',
  machine_id       TEXT NOT NULL DEFAULT '',
  is_default       INTEGER NOT NULL DEFAULT 0,
  created_at       TEXT NOT NULL,
  updated_at       TEXT NOT NULL
);
CREATE INDEX IF NOT EXISTS idx_mcp_entry_tokens_machine ON mcp_entry_tokens(machine_id);

CREATE TABLE IF NOT EXISTS mcp_tool_overrides (
  service_id         TEXT NOT NULL,
  original_tool_name TEXT NOT NULL,
  scope_type         TEXT NOT NULL,
  scope_id           TEXT NOT NULL DEFAULT '',
  alias_suffix       TEXT NOT NULL DEFAULT '',
  description        TEXT NOT NULL DEFAULT '',
  updated_at         TEXT NOT NULL,
  PRIMARY KEY (service_id, original_tool_name, scope_type, scope_id)
);

CREATE TABLE IF NOT EXISTS mcp_machine_status (
  machine_id     TEXT PRIMARY KEY,
  summary_json   TEXT NOT NULL,
  upstreams_json TEXT NOT NULL DEFAULT '[]',
  sessions_json  TEXT NOT NULL DEFAULT '[]',
  clients_json   TEXT NOT NULL DEFAULT '[]',
  updated_at     TEXT NOT NULL
);

CREATE TABLE IF NOT EXISTS mcp_call_summaries (
  call_id            TEXT PRIMARY KEY,
  machine_id         TEXT NOT NULL,
  machine_name       TEXT NOT NULL DEFAULT '',
  session_id         TEXT NOT NULL DEFAULT '',
  agent_session_id   TEXT NOT NULL DEFAULT '',
  client_name        TEXT NOT NULL DEFAULT '',
  client_kind        TEXT NOT NULL DEFAULT '',
  token_name         TEXT NOT NULL DEFAULT '',
  project_id         TEXT NOT NULL DEFAULT '',
  upstream_id        TEXT NOT NULL,
  service_id         TEXT NOT NULL,
  tool_name          TEXT NOT NULL,
  original_tool_name TEXT NOT NULL DEFAULT '',
  status             TEXT NOT NULL,
  duration_ms        INTEGER NOT NULL DEFAULT 0,
  error_summary      TEXT NOT NULL DEFAULT '',
  has_detail         INTEGER NOT NULL DEFAULT 0,
  request_bytes      INTEGER NOT NULL DEFAULT 0,
  response_bytes     INTEGER NOT NULL DEFAULT 0,
  occurred_at        TEXT NOT NULL
);
CREATE INDEX IF NOT EXISTS idx_mcp_calls_occurred ON mcp_call_summaries(occurred_at);
CREATE INDEX IF NOT EXISTS idx_mcp_calls_machine_at ON mcp_call_summaries(machine_id, occurred_at);
CREATE INDEX IF NOT EXISTS idx_mcp_calls_agent_sess ON mcp_call_summaries(agent_session_id, occurred_at);
CREATE INDEX IF NOT EXISTS idx_mcp_calls_session ON mcp_call_summaries(session_id, occurred_at);
CREATE INDEX IF NOT EXISTS idx_mcp_calls_upstream_at ON mcp_call_summaries(upstream_id, occurred_at);
CREATE INDEX IF NOT EXISTS idx_mcp_calls_project_at ON mcp_call_summaries(project_id, occurred_at);
`)
	if err != nil {
		return err
	}

	now := time.Now().UTC()
	def := apitypes.DefaultMCPGatewaySettings()
	def.UpdatedAt = now
	b, err := json.Marshal(def)
	if err != nil {
		return err
	}
	_, err = s.db.Exec(`
INSERT OR IGNORE INTO mcp_settings(id, config_version, settings_json, updated_at)
VALUES(1, 1, ?, ?)`, string(b), formatSQLiteTime(now))
	return err
}

// SetMCPSecretKey 配置用于加密 MCP 密钥与入口令牌的输入密钥材料（经 HKDF-SHA256 派生为 32 字节主密钥）。
func (s *SQLiteStore) SetMCPSecretKey(ikm string) {
	key, err := DeriveMCPMasterKey(ikm)
	s.mcpKeyMu.Lock()
	defer s.mcpKeyMu.Unlock()
	if err != nil {
		s.mcpMasterKey = nil
		return
	}
	s.mcpMasterKey = key
}

// HasMCPSecretKey 返回当前存储是否已配置有效的 MCP 加密主密钥。
func (s *SQLiteStore) HasMCPSecretKey() bool {
	s.mcpKeyMu.RLock()
	defer s.mcpKeyMu.RUnlock()
	return len(s.mcpMasterKey) == 32
}

func (s *SQLiteStore) getMCPMasterKey() ([]byte, error) {
	s.mcpKeyMu.RLock()
	defer s.mcpKeyMu.RUnlock()
	if len(s.mcpMasterKey) != 32 {
		return nil, ErrMCPSecretKeyNotSet
	}
	cp := make([]byte, 32)
	copy(cp, s.mcpMasterKey)
	return cp, nil
}

// upsertMCPMachineSummaryTx 在设备心跳事务中增量合并轻量 MCP 摘要，保留既有 upstreams/sessions/clients 详情。
func upsertMCPMachineSummaryTx(tx *sql.Tx, machineID string, summary apitypes.MCPMachineSummary, now time.Time) error {
	if strings.TrimSpace(machineID) == "" {
		return nil
	}
	if summary.UpdatedAt.IsZero() {
		summary.UpdatedAt = now
	}
	b, err := json.Marshal(summary)
	if err != nil {
		return err
	}
	_, err = tx.Exec(`
INSERT INTO mcp_machine_status(machine_id, summary_json, upstreams_json, sessions_json, clients_json, updated_at)
VALUES(?, ?, '[]', '[]', '[]', ?)
ON CONFLICT(machine_id) DO UPDATE SET
  summary_json = excluded.summary_json,
  updated_at = excluded.updated_at
`, machineID, string(b), formatSQLiteTime(now))
	return err
}

// deleteMCPMachineDataTx 在删除设备事务中级联清理该设备的 MCP 覆写、状态、调用摘要、机级密钥与机级令牌。
func deleteMCPMachineDataTx(tx *sql.Tx, machineID string) error {
	stmts := []struct {
		query string
		arg   string
	}{
		{`DELETE FROM mcp_device_overrides WHERE machine_id=?`, machineID},
		{`DELETE FROM mcp_machine_status WHERE machine_id=?`, machineID},
		{`DELETE FROM mcp_call_summaries WHERE machine_id=?`, machineID},
		{`DELETE FROM mcp_secrets WHERE scope=?`, "machine:" + machineID},
		{`DELETE FROM mcp_entry_tokens WHERE machine_id=?`, machineID},
	}
	for _, st := range stmts {
		if _, err := tx.Exec(st.query, st.arg); err != nil {
			return err
		}
	}
	return nil
}

func (s *SQLiteStore) pruneExpiredMCPCalls(now time.Time) {
	_, settings, _, err := s.readMCPSettingsDB(s.db)
	if err != nil {
		return
	}
	days := settings.CallLogRetentionDays
	if days <= 0 {
		days = apitypes.MCPDefaultCallLogRetentionDays
	}
	cut := formatSQLiteTime(now.UTC().Add(-time.Duration(days) * 24 * time.Hour))
	_, _ = s.db.Exec(`DELETE FROM mcp_call_summaries WHERE occurred_at < ?`, cut)
}

type sqlQueryer interface {
	QueryRow(query string, args ...interface{}) *sql.Row
	Query(query string, args ...interface{}) (*sql.Rows, error)
}

type sqlConnQueryer struct {
	ctx  context.Context
	conn *sql.Conn
}

func (q sqlConnQueryer) QueryRow(query string, args ...interface{}) *sql.Row {
	return q.conn.QueryRowContext(q.ctx, query, args...)
}

func (q sqlConnQueryer) Query(query string, args ...interface{}) (*sql.Rows, error) {
	return q.conn.QueryContext(q.ctx, query, args...)
}

func (s *SQLiteStore) readMCPSettingsDB(q sqlQueryer) (int64, apitypes.MCPGatewaySettings, time.Time, error) {
	var ver int64
	var rawJSON, updatedStr string
	err := q.QueryRow(`SELECT config_version, settings_json, updated_at FROM mcp_settings WHERE id = 1`).
		Scan(&ver, &rawJSON, &updatedStr)
	if err == sql.ErrNoRows {
		def := apitypes.DefaultMCPGatewaySettings()
		return 1, def, time.Time{}, nil
	}
	if err != nil {
		return 0, apitypes.MCPGatewaySettings{}, time.Time{}, err
	}
	settings := apitypes.DefaultMCPGatewaySettings()
	if strings.TrimSpace(rawJSON) != "" {
		_ = json.Unmarshal([]byte(rawJSON), &settings)
	}
	updatedAt, _ := parseSQLiteTime(updatedStr)
	if settings.UpdatedAt.IsZero() && !updatedAt.IsZero() {
		settings.UpdatedAt = updatedAt
	}
	return ver, settings, updatedAt, nil
}

func bumpMCPConfigVersionConn(ctx context.Context, conn *sql.Conn, now time.Time) (int64, error) {
	nowStr := formatSQLiteTime(now)
	if _, err := conn.ExecContext(ctx, `
UPDATE mcp_settings SET config_version = config_version + 1, updated_at = ? WHERE id = 1`, nowStr); err != nil {
		return 0, err
	}
	var ver int64
	if err := conn.QueryRowContext(ctx, `SELECT config_version FROM mcp_settings WHERE id = 1`).Scan(&ver); err != nil {
		return 0, err
	}
	return ver, nil
}

func readMCPUpstreamsByScope(q sqlQueryer, scope string) ([]apitypes.MCPUpstreamTemplate, error) {
	rows, err := q.Query(`SELECT def_json, updated_at FROM mcp_upstreams WHERE scope = ? ORDER BY upstream_id ASC`, scope)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	out := make([]apitypes.MCPUpstreamTemplate, 0)
	for rows.Next() {
		var raw, upd string
		if err := rows.Scan(&raw, &upd); err != nil {
			return nil, err
		}
		var u apitypes.MCPUpstreamTemplate
		if err := json.Unmarshal([]byte(raw), &u); err != nil {
			continue
		}
		if u.UpdatedAt.IsZero() {
			u.UpdatedAt, _ = parseSQLiteTime(upd)
		}
		out = append(out, u)
	}
	return out, rows.Err()
}

func readAllMCPProjects(q sqlQueryer) ([]apitypes.MCPProject, error) {
	rows, err := q.Query(`SELECT project_id, project_json, updated_at FROM mcp_projects ORDER BY project_id ASC`)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	projects := make([]apitypes.MCPProject, 0)
	for rows.Next() {
		var pid, raw, upd string
		if err := rows.Scan(&pid, &raw, &upd); err != nil {
			return nil, err
		}
		var p apitypes.MCPProject
		if err := json.Unmarshal([]byte(raw), &p); err != nil {
			continue
		}
		p.ID = pid
		if p.UpdatedAt.IsZero() {
			p.UpdatedAt, _ = parseSQLiteTime(upd)
		}
		projects = append(projects, p)
	}
	if err := rows.Err(); err != nil {
		_ = rows.Close()
		return nil, err
	}
	_ = rows.Close()
	// 一次性读取全部项目级上游，按 scope 归并到对应项目。
	uRows, err := q.Query(`SELECT scope, def_json, updated_at FROM mcp_upstreams WHERE scope != ? ORDER BY scope ASC, upstream_id ASC`, apitypes.MCPScopeGlobal)
	if err != nil {
		return nil, err
	}
	defer uRows.Close()
	byProject := make(map[string][]apitypes.MCPUpstreamTemplate)
	for uRows.Next() {
		var sc, raw, upd string
		if err := uRows.Scan(&sc, &raw, &upd); err != nil {
			return nil, err
		}
		var u apitypes.MCPUpstreamTemplate
		if err := json.Unmarshal([]byte(raw), &u); err != nil {
			continue
		}
		if u.UpdatedAt.IsZero() {
			u.UpdatedAt, _ = parseSQLiteTime(upd)
		}
		byProject[sc] = append(byProject[sc], u)
	}
	if err := uRows.Err(); err != nil {
		return nil, err
	}
	for i := range projects {
		if list, ok := byProject[projects[i].ID]; ok {
			projects[i].Upstreams = list
		} else {
			projects[i].Upstreams = []apitypes.MCPUpstreamTemplate{}
		}
	}
	return projects, nil
}

func readAllMCPDeviceOverrides(q sqlQueryer) ([]apitypes.MCPDeviceOverride, error) {
	rows, err := q.Query(`SELECT machine_id, override_json, updated_at FROM mcp_device_overrides ORDER BY machine_id ASC`)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	out := make([]apitypes.MCPDeviceOverride, 0)
	for rows.Next() {
		var mid, raw, upd string
		if err := rows.Scan(&mid, &raw, &upd); err != nil {
			return nil, err
		}
		var o apitypes.MCPDeviceOverride
		if err := json.Unmarshal([]byte(raw), &o); err != nil {
			continue
		}
		o.MachineID = mid
		if o.UpdatedAt.IsZero() {
			o.UpdatedAt, _ = parseSQLiteTime(upd)
		}
		out = append(out, o)
	}
	return out, rows.Err()
}

func readMCPDeviceOverride(q sqlQueryer, machineID string) (apitypes.MCPDeviceOverride, bool, error) {
	var raw, upd string
	err := q.QueryRow(`SELECT override_json, updated_at FROM mcp_device_overrides WHERE machine_id = ?`, machineID).
		Scan(&raw, &upd)
	if err == sql.ErrNoRows {
		return apitypes.MCPDeviceOverride{MachineID: machineID}, false, nil
	}
	if err != nil {
		return apitypes.MCPDeviceOverride{}, false, err
	}
	var o apitypes.MCPDeviceOverride
	if err := json.Unmarshal([]byte(raw), &o); err != nil {
		return apitypes.MCPDeviceOverride{}, false, err
	}
	o.MachineID = machineID
	if o.UpdatedAt.IsZero() {
		o.UpdatedAt, _ = parseSQLiteTime(upd)
	}
	return o, true, nil
}

func readMCPSecretsMeta(q sqlQueryer, scope string) ([]apitypes.MCPSecretMeta, error) {
	var (
		rows *sql.Rows
		err  error
	)
	if scope == "" {
		rows, err = q.Query(`SELECT scope, name, description, masked_hint, updated_at FROM mcp_secrets ORDER BY scope ASC, name ASC`)
	} else {
		rows, err = q.Query(`SELECT scope, name, description, masked_hint, updated_at FROM mcp_secrets WHERE scope = ? ORDER BY name ASC`, scope)
	}
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	out := make([]apitypes.MCPSecretMeta, 0)
	for rows.Next() {
		var item apitypes.MCPSecretMeta
		var upd string
		if err := rows.Scan(&item.Scope, &item.Name, &item.Description, &item.MaskedHint, &upd); err != nil {
			return nil, err
		}
		item.HasValue = true
		item.UpdatedAt, _ = parseSQLiteTime(upd)
		out = append(out, item)
	}
	return out, rows.Err()
}

func readMCPEntryTokensMeta(q sqlQueryer) ([]apitypes.MCPEntryToken, error) {
	rows, err := q.Query(`
SELECT id, name, token_suffix, agent, client_kind, color, machine_id, is_default, created_at, updated_at
FROM mcp_entry_tokens
ORDER BY is_default DESC, created_at ASC, id ASC`)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	out := make([]apitypes.MCPEntryToken, 0)
	for rows.Next() {
		var tok apitypes.MCPEntryToken
		var isDef int
		var createdStr, updatedStr string
		if err := rows.Scan(&tok.ID, &tok.Name, &tok.TokenSuffix, &tok.Agent, &tok.ClientKind, &tok.Color, &tok.MachineID, &isDef, &createdStr, &updatedStr); err != nil {
			return nil, err
		}
		tok.IsDefault = isDef != 0
		tok.CreatedAt, _ = parseSQLiteTime(createdStr)
		tok.UpdatedAt, _ = parseSQLiteTime(updatedStr)
		out = append(out, tok)
	}
	return out, rows.Err()
}

func readMCPToolOverridesDB(q sqlQueryer, serviceID string) ([]apitypes.MCPToolOverride, error) {
	var (
		rows *sql.Rows
		err  error
	)
	if strings.TrimSpace(serviceID) == "" {
		rows, err = q.Query(`
SELECT service_id, original_tool_name, scope_type, scope_id, alias_suffix, description, updated_at
FROM mcp_tool_overrides
ORDER BY service_id ASC, original_tool_name ASC, scope_type ASC, scope_id ASC`)
	} else {
		rows, err = q.Query(`
SELECT service_id, original_tool_name, scope_type, scope_id, alias_suffix, description, updated_at
FROM mcp_tool_overrides
WHERE service_id = ?
ORDER BY original_tool_name ASC, scope_type ASC, scope_id ASC`, strings.TrimSpace(serviceID))
	}
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	out := make([]apitypes.MCPToolOverride, 0)
	for rows.Next() {
		var item apitypes.MCPToolOverride
		var upd string
		if err := rows.Scan(&item.ServiceID, &item.OriginalToolName, &item.ScopeType, &item.ScopeID, &item.AliasSuffix, &item.Description, &upd); err != nil {
			return nil, err
		}
		item.UpdatedAt, _ = parseSQLiteTime(upd)
		out = append(out, item)
	}
	return out, rows.Err()
}

func (s *SQLiteStore) GetMCPConfigVersion() int64 {
	ver, _, _, err := s.readMCPSettingsDB(s.rdb())
	if err != nil || ver <= 0 {
		return 1
	}
	return ver
}

func (s *SQLiteStore) GetMCPConfigSnapshot() (apitypes.MCPConfigSnapshot, error) {
	rdb := s.rdb()
	ver, settings, updatedAt, err := s.readMCPSettingsDB(rdb)
	if err != nil {
		return apitypes.MCPConfigSnapshot{}, err
	}
	upstreams, err := readMCPUpstreamsByScope(rdb, apitypes.MCPScopeGlobal)
	if err != nil {
		return apitypes.MCPConfigSnapshot{}, err
	}
	projects, err := readAllMCPProjects(rdb)
	if err != nil {
		return apitypes.MCPConfigSnapshot{}, err
	}
	overrides, err := readAllMCPDeviceOverrides(rdb)
	if err != nil {
		return apitypes.MCPConfigSnapshot{}, err
	}
	tokens, err := readMCPEntryTokensMeta(rdb)
	if err != nil {
		return apitypes.MCPConfigSnapshot{}, err
	}
	toolOverrides, err := readMCPToolOverridesDB(rdb, "")
	if err != nil {
		return apitypes.MCPConfigSnapshot{}, err
	}
	secrets, err := readMCPSecretsMeta(rdb, "")
	if err != nil {
		return apitypes.MCPConfigSnapshot{}, err
	}
	return apitypes.MCPConfigSnapshot{
		Version:         ver,
		Settings:        settings,
		Upstreams:       upstreams,
		Projects:        projects,
		DeviceOverrides: overrides,
		EntryTokens:     tokens,
		ToolOverrides:   toolOverrides,
		Secrets:         secrets,
		UpdatedAt:       updatedAt,
	}, nil
}

func insertMCPEntryTokenConn(ctx context.Context, conn *sql.Conn, masterKey []byte, req apitypes.MCPEntryTokenUpsertRequest, isDefault bool, now time.Time) (apitypes.MCPEntryToken, error) {
	name := strings.TrimSpace(req.Name)
	if name == "" {
		if isDefault {
			name = "default"
		} else {
			return apitypes.MCPEntryToken{}, mcpInvalidErr("token name required")
		}
	}
	id, err := newMCPEntryTokenID()
	if err != nil {
		return apitypes.MCPEntryToken{}, err
	}
	rawToken, tokenHash, tokenSuffix, err := GenerateMCPEntryToken()
	if err != nil {
		return apitypes.MCPEntryToken{}, err
	}
	nonce, ct, err := EncryptMCPSecret(masterKey, mcpEntryTokenAAD(id), rawToken)
	if err != nil {
		return apitypes.MCPEntryToken{}, err
	}
	nowStr := formatSQLiteTime(now)
	isDefInt := 0
	if isDefault {
		isDefInt = 1
	}
	tok := apitypes.MCPEntryToken{
		ID:          id,
		Name:        name,
		TokenSuffix: tokenSuffix,
		Token:       rawToken,
		Agent:       strings.ToLower(strings.TrimSpace(req.Agent)),
		ClientKind:  strings.ToLower(strings.TrimSpace(req.ClientKind)),
		Color:       strings.TrimSpace(req.Color),
		MachineID:   strings.TrimSpace(req.MachineID),
		IsDefault:   isDefault,
		CreatedAt:   now,
		UpdatedAt:   now,
	}
	_, err = conn.ExecContext(ctx, `
INSERT INTO mcp_entry_tokens(
  id, name, token_hash, token_suffix, enc_version, token_nonce, token_ciphertext,
  agent, client_kind, color, machine_id, is_default, created_at, updated_at
) VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)`,
		tok.ID, tok.Name, tokenHash, tok.TokenSuffix, mcpEncVersionV1, nonce, ct,
		tok.Agent, tok.ClientKind, tok.Color, tok.MachineID, isDefInt, nowStr, nowStr)
	if err != nil {
		return apitypes.MCPEntryToken{}, err
	}
	return tok, nil
}

func (s *SQLiteStore) UpdateMCPSettings(in apitypes.MCPGatewaySettings) (apitypes.MCPGatewaySettings, int64, error) {
	norm, err := ValidateAndNormalizeMCPSettings(in)
	if err != nil {
		return apitypes.MCPGatewaySettings{}, 0, err
	}
	now := time.Now().UTC()
	norm.UpdatedAt = now
	b, err := json.Marshal(norm)
	if err != nil {
		return apitypes.MCPGatewaySettings{}, 0, err
	}

	var ver int64
	err = s.withImmediateTx(func(ctx context.Context, conn *sql.Conn) error {
		nowStr := formatSQLiteTime(now)
		if _, err := conn.ExecContext(ctx, `
INSERT INTO mcp_settings(id, config_version, settings_json, updated_at)
VALUES(1, 1, ?, ?)
ON CONFLICT(id) DO UPDATE SET
  settings_json = excluded.settings_json,
  config_version = mcp_settings.config_version + 1,
  updated_at = excluded.updated_at`, string(b), nowStr); err != nil {
			return err
		}
		if norm.DefaultEnabled {
			var globalCount int
			if err := conn.QueryRowContext(ctx, `SELECT COUNT(*) FROM mcp_entry_tokens WHERE machine_id = ''`).Scan(&globalCount); err != nil {
				return err
			}
			if globalCount == 0 {
				if masterKey, kerr := s.getMCPMasterKey(); kerr == nil {
					if _, err := insertMCPEntryTokenConn(ctx, conn, masterKey, apitypes.MCPEntryTokenUpsertRequest{Name: "default"}, true, now); err != nil {
						return err
					}
				}
			}
		}
		return conn.QueryRowContext(ctx, `SELECT config_version FROM mcp_settings WHERE id = 1`).Scan(&ver)
	})
	if err != nil {
		return apitypes.MCPGatewaySettings{}, 0, err
	}
	return norm, ver, nil
}

func (s *SQLiteStore) UpsertMCPUpstream(in apitypes.MCPUpstreamTemplate) (apitypes.MCPUpstreamTemplate, int64, error) {
	u, err := ValidateAndNormalizeMCPUpstream(in, "")
	if err != nil {
		return apitypes.MCPUpstreamTemplate{}, 0, err
	}
	now := time.Now().UTC()
	u.UpdatedAt = now
	b, err := json.Marshal(u)
	if err != nil {
		return apitypes.MCPUpstreamTemplate{}, 0, err
	}

	var ver int64
	err = s.withImmediateTx(func(ctx context.Context, conn *sql.Conn) error {
		if u.Scope != apitypes.MCPScopeGlobal {
			var exists int
			if err := conn.QueryRowContext(ctx, `SELECT COUNT(*) FROM mcp_projects WHERE project_id = ?`, u.Scope).Scan(&exists); err != nil {
				return err
			}
			if exists == 0 {
				return mcpNotFoundErr("project %q not found", u.Scope)
			}
		}
		if _, err := conn.ExecContext(ctx, `
INSERT INTO mcp_upstreams(scope, upstream_id, def_json, updated_at)
VALUES(?, ?, ?, ?)
ON CONFLICT(scope, upstream_id) DO UPDATE SET
  def_json = excluded.def_json,
  updated_at = excluded.updated_at`, u.Scope, u.ID, string(b), formatSQLiteTime(now)); err != nil {
			return err
		}
		ver, err = bumpMCPConfigVersionConn(ctx, conn, now)
		return err
	})
	if err != nil {
		return apitypes.MCPUpstreamTemplate{}, 0, err
	}
	return u, ver, nil
}

func (s *SQLiteStore) DeleteMCPUpstream(scope, upstreamID string) (int64, error) {
	sc := strings.ToLower(strings.TrimSpace(scope))
	if sc == "" {
		sc = apitypes.MCPScopeGlobal
	}
	uid := strings.ToLower(strings.TrimSpace(upstreamID))
	if uid == "" {
		return 0, mcpInvalidErr("upstream_id required")
	}
	now := time.Now().UTC()
	var ver int64
	err := s.withImmediateTx(func(ctx context.Context, conn *sql.Conn) error {
		res, err := conn.ExecContext(ctx, `DELETE FROM mcp_upstreams WHERE scope = ? AND upstream_id = ?`, sc, uid)
		if err != nil {
			return err
		}
		n, _ := res.RowsAffected()
		if n == 0 {
			return mcpNotFoundErr("upstream %s/%s not found", sc, uid)
		}
		if _, err := conn.ExecContext(ctx, `DELETE FROM mcp_tool_overrides WHERE service_id = ?`, apitypes.MCPServiceID(sc, uid)); err != nil {
			return err
		}
		ver, err = bumpMCPConfigVersionConn(ctx, conn, now)
		return err
	})
	return ver, err
}

func (s *SQLiteStore) UpsertMCPProject(in apitypes.MCPProject) (apitypes.MCPProject, int64, error) {
	p, err := ValidateAndNormalizeMCPProject(in)
	if err != nil {
		return apitypes.MCPProject{}, 0, err
	}
	now := time.Now().UTC()
	p.UpdatedAt = now
	nowStr := formatSQLiteTime(now)

	// project_json 仅存项目元数据与 disabled_tools，项目级上游统一存入 mcp_upstreams。
	metaOnly := p
	metaOnly.Upstreams = nil
	metaBytes, err := json.Marshal(metaOnly)
	if err != nil {
		return apitypes.MCPProject{}, 0, err
	}

	var ver int64
	err = s.withImmediateTx(func(ctx context.Context, conn *sql.Conn) error {
		if _, err := conn.ExecContext(ctx, `
INSERT INTO mcp_projects(project_id, project_json, updated_at)
VALUES(?, ?, ?)
ON CONFLICT(project_id) DO UPDATE SET
  project_json = excluded.project_json,
  updated_at = excluded.updated_at`, p.ID, string(metaBytes), nowStr); err != nil {
			return err
		}

		if p.Upstreams != nil {
			keep := make(map[string]struct{}, len(p.Upstreams))
			for i := range p.Upstreams {
				p.Upstreams[i].Scope = p.ID
				p.Upstreams[i].UpdatedAt = now
				keep[p.Upstreams[i].ID] = struct{}{}
				ub, merr := json.Marshal(p.Upstreams[i])
				if merr != nil {
					return merr
				}
				if _, err := conn.ExecContext(ctx, `
INSERT INTO mcp_upstreams(scope, upstream_id, def_json, updated_at)
VALUES(?, ?, ?, ?)
ON CONFLICT(scope, upstream_id) DO UPDATE SET
  def_json = excluded.def_json,
  updated_at = excluded.updated_at`, p.ID, p.Upstreams[i].ID, string(ub), nowStr); err != nil {
					return err
				}
			}
			// 清理已从内嵌列表中移除的项目级上游及其孤立工具覆写。
			rows, err := conn.QueryContext(ctx, `SELECT upstream_id FROM mcp_upstreams WHERE scope = ?`, p.ID)
			if err != nil {
				return err
			}
			var stale []string
			for rows.Next() {
				var uid string
				if err := rows.Scan(&uid); err == nil {
					if _, ok := keep[uid]; !ok {
						stale = append(stale, uid)
					}
				}
			}
			_ = rows.Close()
			for _, uid := range stale {
				if _, err := conn.ExecContext(ctx, `DELETE FROM mcp_upstreams WHERE scope = ? AND upstream_id = ?`, p.ID, uid); err != nil {
					return err
				}
				if _, err := conn.ExecContext(ctx, `DELETE FROM mcp_tool_overrides WHERE service_id = ?`, apitypes.MCPServiceID(p.ID, uid)); err != nil {
					return err
				}
			}
		}

		upstreams, err := readMCPUpstreamsByScope(sqlConnQueryer{ctx: ctx, conn: conn}, p.ID)
		if err != nil {
			return err
		}
		p.Upstreams = upstreams
		ver, err = bumpMCPConfigVersionConn(ctx, conn, now)
		return err
	})
	if err != nil {
		return apitypes.MCPProject{}, 0, err
	}
	return p, ver, nil
}

func (s *SQLiteStore) DeleteMCPProject(projectID string) (int64, error) {
	pid := strings.ToLower(strings.TrimSpace(projectID))
	if pid == "" {
		return 0, mcpInvalidErr("project_id required")
	}
	now := time.Now().UTC()
	prefix := pid + "/"
	var ver int64
	err := s.withImmediateTx(func(ctx context.Context, conn *sql.Conn) error {
		res, err := conn.ExecContext(ctx, `DELETE FROM mcp_projects WHERE project_id = ?`, pid)
		if err != nil {
			return err
		}
		n, _ := res.RowsAffected()
		if n == 0 {
			return mcpNotFoundErr("project %q not found", pid)
		}
		if _, err := conn.ExecContext(ctx, `DELETE FROM mcp_upstreams WHERE scope = ?`, pid); err != nil {
			return err
		}
		// 使用定长前缀比较替代 LIKE，避免项目名包含 '_' 时误匹配。
		if _, err := conn.ExecContext(ctx, `DELETE FROM mcp_tool_overrides WHERE substr(service_id, 1, ?) = ?`, len(prefix), prefix); err != nil {
			return err
		}
		ver, err = bumpMCPConfigVersionConn(ctx, conn, now)
		return err
	})
	return ver, err
}

func (s *SQLiteStore) GetMCPDeviceOverride(machineID string) (apitypes.MCPDeviceOverride, error) {
	mid := strings.TrimSpace(machineID)
	if mid == "" {
		return apitypes.MCPDeviceOverride{}, mcpInvalidErr("machine_id required")
	}
	ov, _, err := readMCPDeviceOverride(s.rdb(), mid)
	return ov, err
}

func (s *SQLiteStore) UpsertMCPDeviceOverride(in apitypes.MCPDeviceOverride) (apitypes.MCPDeviceOverride, int64, error) {
	o, err := ValidateAndNormalizeMCPDeviceOverride(in)
	if err != nil {
		return apitypes.MCPDeviceOverride{}, 0, err
	}
	now := time.Now().UTC()
	o.UpdatedAt = now
	b, err := json.Marshal(o)
	if err != nil {
		return apitypes.MCPDeviceOverride{}, 0, err
	}
	var ver int64
	err = s.withImmediateTx(func(ctx context.Context, conn *sql.Conn) error {
		if _, err := conn.ExecContext(ctx, `
INSERT INTO mcp_device_overrides(machine_id, override_json, updated_at)
VALUES(?, ?, ?)
ON CONFLICT(machine_id) DO UPDATE SET
  override_json = excluded.override_json,
  updated_at = excluded.updated_at`, o.MachineID, string(b), formatSQLiteTime(now)); err != nil {
			return err
		}
		ver, err = bumpMCPConfigVersionConn(ctx, conn, now)
		return err
	})
	if err != nil {
		return apitypes.MCPDeviceOverride{}, 0, err
	}
	return o, ver, nil
}

func (s *SQLiteStore) BatchUpdateMCPAgentVisibility(req apitypes.MCPAgentVisibilityBatchRequest) (apitypes.MCPAgentVisibilityBatchResponse, error) {
	clientID, items, err := normalizeMCPAgentVisibilityBatchRequest(req)
	if err != nil {
		return apitypes.MCPAgentVisibilityBatchResponse{}, err
	}
	now := time.Now().UTC()
	nowStr := formatSQLiteTime(now)

	var (
		ver              int64
		updatedUpstreams []apitypes.MCPUpstreamTemplate
		updatedOverrides []apitypes.MCPDeviceOverride
	)
	localByMachine := make(map[string][]normalizedMCPVisibilityItem)
	localMachineOrder := make([]string, 0)
	globalItems := make([]normalizedMCPVisibilityItem, 0, len(items))
	for _, item := range items {
		if item.Scope == "device_local" {
			if _, seen := localByMachine[item.MachineID]; !seen {
				localMachineOrder = append(localMachineOrder, item.MachineID)
			}
			localByMachine[item.MachineID] = append(localByMachine[item.MachineID], item)
			continue
		}
		globalItems = append(globalItems, item)
	}

	err = s.withImmediateTx(func(ctx context.Context, conn *sql.Conn) error {
		q := sqlConnQueryer{ctx: ctx, conn: conn}
		for _, item := range globalItems {
			var rawJSON string
			qerr := conn.QueryRowContext(
				ctx,
				`SELECT def_json FROM mcp_upstreams WHERE scope = ? AND upstream_id = ?`,
				apitypes.MCPScopeGlobal,
				item.UpstreamID,
			).Scan(&rawJSON)
			if qerr == sql.ErrNoRows {
				continue
			}
			if qerr != nil {
				return qerr
			}
			var cur apitypes.MCPUpstreamTemplate
			if uerr := json.Unmarshal([]byte(rawJSON), &cur); uerr != nil {
				return uerr
			}
			cur.Agents = mcp.WithAgentVisibility(cur.Agents, clientID, item.Enabled)
			norm, verr := ValidateAndNormalizeMCPUpstream(cur, apitypes.MCPScopeGlobal)
			if verr != nil {
				return verr
			}
			norm.UpdatedAt = now
			encoded, merr := json.Marshal(norm)
			if merr != nil {
				return merr
			}
			if _, eerr := conn.ExecContext(ctx, `
UPDATE mcp_upstreams SET def_json = ?, updated_at = ? WHERE scope = ? AND upstream_id = ?`,
				string(encoded), nowStr, apitypes.MCPScopeGlobal, norm.ID); eerr != nil {
				return eerr
			}
			updatedUpstreams = append(updatedUpstreams, norm)
		}

		for _, mid := range localMachineOrder {
			curOv, exists, rerr := readMCPDeviceOverride(q, mid)
			if rerr != nil {
				return rerr
			}
			if !exists {
				continue
			}
			targetEnabled := make(map[string]bool, len(localByMachine[mid]))
			for _, item := range localByMachine[mid] {
				targetEnabled[item.UpstreamID] = item.Enabled
			}
			touched := false
			for i := range curOv.LocalUpstreams {
				uid := strings.ToLower(strings.TrimSpace(curOv.LocalUpstreams[i].ID))
				enabled, matched := targetEnabled[uid]
				if !matched {
					continue
				}
				curOv.LocalUpstreams[i].Agents = mcp.WithAgentVisibility(curOv.LocalUpstreams[i].Agents, clientID, enabled)
				curOv.LocalUpstreams[i].UpdatedAt = now
				touched = true
			}
			if !touched {
				continue
			}
			normOv, verr := ValidateAndNormalizeMCPDeviceOverride(curOv)
			if verr != nil {
				return verr
			}
			normOv.UpdatedAt = now
			encoded, merr := json.Marshal(normOv)
			if merr != nil {
				return merr
			}
			if _, eerr := conn.ExecContext(ctx, `
INSERT INTO mcp_device_overrides(machine_id, override_json, updated_at)
VALUES(?, ?, ?)
ON CONFLICT(machine_id) DO UPDATE SET
  override_json = excluded.override_json,
  updated_at = excluded.updated_at`, normOv.MachineID, string(encoded), nowStr); eerr != nil {
				return eerr
			}
			updatedOverrides = append(updatedOverrides, normOv)
		}

		if len(updatedUpstreams) > 0 || len(updatedOverrides) > 0 {
			ver, err = bumpMCPConfigVersionConn(ctx, conn, now)
			return err
		}
		ver, _, _, err = s.readMCPSettingsDB(q)
		return err
	})
	if err != nil {
		return apitypes.MCPAgentVisibilityBatchResponse{}, err
	}
	return apitypes.MCPAgentVisibilityBatchResponse{
		OK:               true,
		Version:          ver,
		UpdatedUpstreams: updatedUpstreams,
		UpdatedOverrides: updatedOverrides,
	}, nil
}

func (s *SQLiteStore) ListMCPSecrets(scope string) ([]apitypes.MCPSecretMeta, error) {
	sc := strings.TrimSpace(scope)
	if sc != "" {
		var err error
		sc, err = ValidateMCPSecretScope(sc)
		if err != nil {
			return nil, err
		}
	}
	return readMCPSecretsMeta(s.rdb(), sc)
}

func (s *SQLiteStore) UpsertMCPSecret(scope, name, description, plaintext string) (apitypes.MCPSecretMeta, int64, error) {
	sc, err := ValidateMCPSecretScope(scope)
	if err != nil {
		return apitypes.MCPSecretMeta{}, 0, err
	}
	n, err := ValidateMCPSecretName(name)
	if err != nil {
		return apitypes.MCPSecretMeta{}, 0, err
	}
	if strings.TrimSpace(plaintext) == "" {
		return apitypes.MCPSecretMeta{}, 0, mcpInvalidErr("secret value must not be empty")
	}
	masterKey, err := s.getMCPMasterKey()
	if err != nil {
		return apitypes.MCPSecretMeta{}, 0, err
	}
	nonce, ct, err := EncryptMCPSecret(masterKey, mcpSecretAAD(sc, n), plaintext)
	if err != nil {
		return apitypes.MCPSecretMeta{}, 0, err
	}
	now := time.Now().UTC()
	meta := apitypes.MCPSecretMeta{
		Name:        n,
		Scope:       sc,
		Description: strings.TrimSpace(description),
		MaskedHint:  MaskSecret(plaintext),
		HasValue:    true,
		UpdatedAt:   now,
	}

	var ver int64
	err = s.withImmediateTx(func(ctx context.Context, conn *sql.Conn) error {
		if _, err := conn.ExecContext(ctx, `
INSERT INTO mcp_secrets(scope, name, description, masked_hint, enc_version, nonce, ciphertext, updated_at)
VALUES(?, ?, ?, ?, ?, ?, ?, ?)
ON CONFLICT(scope, name) DO UPDATE SET
  description = excluded.description,
  masked_hint = excluded.masked_hint,
  enc_version = excluded.enc_version,
  nonce = excluded.nonce,
  ciphertext = excluded.ciphertext,
  updated_at = excluded.updated_at`,
			meta.Scope, meta.Name, meta.Description, meta.MaskedHint, mcpEncVersionV1, nonce, ct, formatSQLiteTime(now)); err != nil {
			return err
		}
		ver, err = bumpMCPConfigVersionConn(ctx, conn, now)
		return err
	})
	if err != nil {
		return apitypes.MCPSecretMeta{}, 0, err
	}
	return meta, ver, nil
}

func (s *SQLiteStore) DeleteMCPSecret(scope, name string) (int64, error) {
	sc, err := ValidateMCPSecretScope(scope)
	if err != nil {
		return 0, err
	}
	n, err := ValidateMCPSecretName(name)
	if err != nil {
		return 0, err
	}
	now := time.Now().UTC()
	var ver int64
	err = s.withImmediateTx(func(ctx context.Context, conn *sql.Conn) error {
		res, err := conn.ExecContext(ctx, `DELETE FROM mcp_secrets WHERE scope = ? AND name = ?`, sc, n)
		if err != nil {
			return err
		}
		affected, _ := res.RowsAffected()
		if affected == 0 {
			return mcpNotFoundErr("secret %s/%s not found", sc, n)
		}
		ver, err = bumpMCPConfigVersionConn(ctx, conn, now)
		return err
	})
	return ver, err
}

func (s *SQLiteStore) ListMCPEntryTokens() ([]apitypes.MCPEntryToken, error) {
	return readMCPEntryTokensMeta(s.rdb())
}

func (s *SQLiteStore) CreateMCPEntryToken(req apitypes.MCPEntryTokenUpsertRequest, isDefault bool) (apitypes.MCPEntryToken, int64, error) {
	masterKey, err := s.getMCPMasterKey()
	if err != nil {
		return apitypes.MCPEntryToken{}, 0, err
	}
	now := time.Now().UTC()
	var tok apitypes.MCPEntryToken
	var ver int64
	err = s.withImmediateTx(func(ctx context.Context, conn *sql.Conn) error {
		var ierr error
		tok, ierr = insertMCPEntryTokenConn(ctx, conn, masterKey, req, isDefault, now)
		if ierr != nil {
			return ierr
		}
		ver, ierr = bumpMCPConfigVersionConn(ctx, conn, now)
		return ierr
	})
	if err != nil {
		return apitypes.MCPEntryToken{}, 0, err
	}
	return tok, ver, nil
}

func (s *SQLiteStore) UpdateMCPEntryToken(id string, req apitypes.MCPEntryTokenUpsertRequest) (apitypes.MCPEntryToken, int64, error) {
	tid := strings.TrimSpace(id)
	if tid == "" {
		return apitypes.MCPEntryToken{}, 0, mcpInvalidErr("token id required")
	}
	now := time.Now().UTC()
	var tok apitypes.MCPEntryToken
	var ver int64
	err := s.withImmediateTx(func(ctx context.Context, conn *sql.Conn) error {
		var isDef int
		var createdStr string
		err := conn.QueryRowContext(ctx, `
SELECT id, name, token_suffix, agent, client_kind, color, machine_id, is_default, created_at
FROM mcp_entry_tokens WHERE id = ?`, tid).
			Scan(&tok.ID, &tok.Name, &tok.TokenSuffix, &tok.Agent, &tok.ClientKind, &tok.Color, &tok.MachineID, &isDef, &createdStr)
		if err == sql.ErrNoRows {
			return mcpNotFoundErr("entry token %q not found", tid)
		}
		if err != nil {
			return err
		}
		tok.IsDefault = isDef != 0
		tok.CreatedAt, _ = parseSQLiteTime(createdStr)

		nextMachineID := strings.TrimSpace(req.MachineID)
		if tok.MachineID == "" && nextMachineID != "" {
			_, settings, _, serr := s.readMCPSettingsDB(sqlConnQueryer{ctx: ctx, conn: conn})
			if serr != nil {
				return serr
			}
			if settings.DefaultEnabled {
				var globalCount int
				if err := conn.QueryRowContext(ctx, `SELECT COUNT(*) FROM mcp_entry_tokens WHERE machine_id = ''`).Scan(&globalCount); err != nil {
					return err
				}
				if globalCount <= 1 {
					return mcpConflictErr("cannot scope the last remaining global entry token to a single machine while gateway is enabled")
				}
			}
		}

		if name := strings.TrimSpace(req.Name); name != "" {
			tok.Name = name
		}
		tok.Agent = strings.ToLower(strings.TrimSpace(req.Agent))
		tok.ClientKind = strings.ToLower(strings.TrimSpace(req.ClientKind))
		tok.Color = strings.TrimSpace(req.Color)
		tok.MachineID = nextMachineID
		tok.UpdatedAt = now

		if _, err := conn.ExecContext(ctx, `
UPDATE mcp_entry_tokens
SET name = ?, agent = ?, client_kind = ?, color = ?, machine_id = ?, updated_at = ?
WHERE id = ?`, tok.Name, tok.Agent, tok.ClientKind, tok.Color, tok.MachineID, formatSQLiteTime(now), tid); err != nil {
			return err
		}
		ver, err = bumpMCPConfigVersionConn(ctx, conn, now)
		return err
	})
	if err != nil {
		return apitypes.MCPEntryToken{}, 0, err
	}
	return tok, ver, nil
}

func (s *SQLiteStore) RotateMCPEntryToken(id string) (apitypes.MCPEntryToken, int64, error) {
	tid := strings.TrimSpace(id)
	if tid == "" {
		return apitypes.MCPEntryToken{}, 0, mcpInvalidErr("token id required")
	}
	masterKey, err := s.getMCPMasterKey()
	if err != nil {
		return apitypes.MCPEntryToken{}, 0, err
	}
	rawToken, tokenHash, tokenSuffix, err := GenerateMCPEntryToken()
	if err != nil {
		return apitypes.MCPEntryToken{}, 0, err
	}
	nonce, ct, err := EncryptMCPSecret(masterKey, mcpEntryTokenAAD(tid), rawToken)
	if err != nil {
		return apitypes.MCPEntryToken{}, 0, err
	}
	now := time.Now().UTC()
	var tok apitypes.MCPEntryToken
	var ver int64
	err = s.withImmediateTx(func(ctx context.Context, conn *sql.Conn) error {
		var isDef int
		var createdStr string
		err := conn.QueryRowContext(ctx, `
SELECT id, name, agent, client_kind, color, machine_id, is_default, created_at
FROM mcp_entry_tokens WHERE id = ?`, tid).
			Scan(&tok.ID, &tok.Name, &tok.Agent, &tok.ClientKind, &tok.Color, &tok.MachineID, &isDef, &createdStr)
		if err == sql.ErrNoRows {
			return mcpNotFoundErr("entry token %q not found", tid)
		}
		if err != nil {
			return err
		}
		tok.TokenSuffix = tokenSuffix
		tok.Token = rawToken
		tok.IsDefault = isDef != 0
		tok.CreatedAt, _ = parseSQLiteTime(createdStr)
		tok.UpdatedAt = now
		if _, err := conn.ExecContext(ctx, `
UPDATE mcp_entry_tokens
SET token_hash = ?, token_suffix = ?, enc_version = ?, token_nonce = ?, token_ciphertext = ?, updated_at = ?
WHERE id = ?`, tokenHash, tokenSuffix, mcpEncVersionV1, nonce, ct, formatSQLiteTime(now), tid); err != nil {
			return err
		}
		ver, err = bumpMCPConfigVersionConn(ctx, conn, now)
		return err
	})
	if err != nil {
		return apitypes.MCPEntryToken{}, 0, err
	}
	return tok, ver, nil
}

func (s *SQLiteStore) RevealMCPEntryToken(id string) (apitypes.MCPEntryToken, error) {
	tid := strings.TrimSpace(id)
	if tid == "" {
		return apitypes.MCPEntryToken{}, mcpInvalidErr("token id required")
	}
	masterKey, err := s.getMCPMasterKey()
	if err != nil {
		return apitypes.MCPEntryToken{}, err
	}
	var tok apitypes.MCPEntryToken
	var nonce, ct, createdStr, updatedStr string
	var isDef int
	err = s.rdb().QueryRow(`
SELECT id, name, token_suffix, token_nonce, token_ciphertext, agent, client_kind, color, machine_id, is_default, created_at, updated_at
FROM mcp_entry_tokens WHERE id = ?`, tid).
		Scan(&tok.ID, &tok.Name, &tok.TokenSuffix, &nonce, &ct, &tok.Agent, &tok.ClientKind, &tok.Color, &tok.MachineID, &isDef, &createdStr, &updatedStr)
	if err == sql.ErrNoRows {
		return apitypes.MCPEntryToken{}, mcpNotFoundErr("entry token %q not found", tid)
	}
	if err != nil {
		return apitypes.MCPEntryToken{}, err
	}
	plain, err := DecryptMCPSecret(masterKey, mcpEntryTokenAAD(tid), nonce, ct)
	if err != nil {
		return apitypes.MCPEntryToken{}, err
	}
	tok.Token = plain
	tok.IsDefault = isDef != 0
	tok.CreatedAt, _ = parseSQLiteTime(createdStr)
	tok.UpdatedAt, _ = parseSQLiteTime(updatedStr)
	return tok, nil
}

func (s *SQLiteStore) DeleteMCPEntryToken(id string) (int64, error) {
	tid := strings.TrimSpace(id)
	if tid == "" {
		return 0, mcpInvalidErr("token id required")
	}
	now := time.Now().UTC()
	var ver int64
	err := s.withImmediateTx(func(ctx context.Context, conn *sql.Conn) error {
		var machineID string
		err := conn.QueryRowContext(ctx, `SELECT machine_id FROM mcp_entry_tokens WHERE id = ?`, tid).Scan(&machineID)
		if err == sql.ErrNoRows {
			return mcpNotFoundErr("entry token %q not found", tid)
		}
		if err != nil {
			return err
		}
		if machineID == "" {
			_, settings, _, serr := s.readMCPSettingsDB(sqlConnQueryer{ctx: ctx, conn: conn})
			if serr != nil {
				return serr
			}
			if settings.DefaultEnabled {
				var globalCount int
				if err := conn.QueryRowContext(ctx, `SELECT COUNT(*) FROM mcp_entry_tokens WHERE machine_id = ''`).Scan(&globalCount); err != nil {
					return err
				}
				if globalCount <= 1 {
					return mcpConflictErr("cannot delete the last remaining global entry token while gateway is enabled")
				}
			}
		}
		if _, err := conn.ExecContext(ctx, `DELETE FROM mcp_entry_tokens WHERE id = ?`, tid); err != nil {
			return err
		}
		ver, err = bumpMCPConfigVersionConn(ctx, conn, now)
		return err
	})
	return ver, err
}

func (s *SQLiteStore) EnsureDefaultMCPEntryToken() (apitypes.MCPEntryToken, int64, bool, error) {
	now := time.Now().UTC()
	var tok apitypes.MCPEntryToken
	var ver int64
	var created bool
	err := s.withImmediateTx(func(ctx context.Context, conn *sql.Conn) error {
		q := sqlConnQueryer{ctx: ctx, conn: conn}
		var err error
		ver, _, _, err = s.readMCPSettingsDB(q)
		if err != nil {
			return err
		}
		var isDef int
		var createdStr, updatedStr string
		err = conn.QueryRowContext(ctx, `
SELECT id, name, token_suffix, agent, client_kind, color, machine_id, is_default, created_at, updated_at
FROM mcp_entry_tokens WHERE machine_id = ''
ORDER BY is_default DESC, created_at ASC, id ASC LIMIT 1`).
			Scan(&tok.ID, &tok.Name, &tok.TokenSuffix, &tok.Agent, &tok.ClientKind, &tok.Color, &tok.MachineID, &isDef, &createdStr, &updatedStr)
		if err == nil {
			tok.IsDefault = isDef != 0
			tok.CreatedAt, _ = parseSQLiteTime(createdStr)
			tok.UpdatedAt, _ = parseSQLiteTime(updatedStr)
			return nil
		}
		if err != sql.ErrNoRows {
			return err
		}
		masterKey, kerr := s.getMCPMasterKey()
		if kerr != nil {
			return kerr
		}
		tok, err = insertMCPEntryTokenConn(ctx, conn, masterKey, apitypes.MCPEntryTokenUpsertRequest{Name: "default"}, true, now)
		if err != nil {
			return err
		}
		created = true
		ver, err = bumpMCPConfigVersionConn(ctx, conn, now)
		return err
	})
	if err != nil {
		return apitypes.MCPEntryToken{}, 0, false, err
	}
	return tok, ver, created, nil
}

func (s *SQLiteStore) ListMCPToolOverrides(serviceID string) ([]apitypes.MCPToolOverride, error) {
	return readMCPToolOverridesDB(s.rdb(), serviceID)
}

func (s *SQLiteStore) UpsertMCPToolOverride(in apitypes.MCPToolOverride) (apitypes.MCPToolOverride, int64, error) {
	o, err := ValidateAndNormalizeMCPToolOverride(in)
	if err != nil {
		return apitypes.MCPToolOverride{}, 0, err
	}
	now := time.Now().UTC()
	o.UpdatedAt = now
	var ver int64
	err = s.withImmediateTx(func(ctx context.Context, conn *sql.Conn) error {
		if _, err := conn.ExecContext(ctx, `
INSERT INTO mcp_tool_overrides(service_id, original_tool_name, scope_type, scope_id, alias_suffix, description, updated_at)
VALUES(?, ?, ?, ?, ?, ?, ?)
ON CONFLICT(service_id, original_tool_name, scope_type, scope_id) DO UPDATE SET
  alias_suffix = excluded.alias_suffix,
  description = excluded.description,
  updated_at = excluded.updated_at`,
			o.ServiceID, o.OriginalToolName, o.ScopeType, o.ScopeID, o.AliasSuffix, o.Description, formatSQLiteTime(now)); err != nil {
			return err
		}
		ver, err = bumpMCPConfigVersionConn(ctx, conn, now)
		return err
	})
	if err != nil {
		return apitypes.MCPToolOverride{}, 0, err
	}
	return o, ver, nil
}

func (s *SQLiteStore) DeleteMCPToolOverride(serviceID, originalToolName, scopeType, scopeID string) (int64, error) {
	sc, uid, ok := apitypes.ParseMCPServiceID(serviceID)
	if !ok {
		return 0, mcpInvalidErr("invalid service_id %q", serviceID)
	}
	sid := apitypes.MCPServiceID(sc, uid)
	orig := strings.TrimSpace(originalToolName)
	st := strings.ToLower(strings.TrimSpace(scopeType))
	scopeVal := strings.ToLower(strings.TrimSpace(scopeID))
	if orig == "" || !apitypes.ValidMCPOverrideScope(st) {
		return 0, mcpInvalidErr("original_tool_name and valid scope_type required")
	}
	now := time.Now().UTC()
	var ver int64
	err := s.withImmediateTx(func(ctx context.Context, conn *sql.Conn) error {
		res, err := conn.ExecContext(ctx, `
DELETE FROM mcp_tool_overrides
WHERE service_id = ? AND original_tool_name = ? AND scope_type = ? AND scope_id = ?`,
			sid, orig, st, scopeVal)
		if err != nil {
			return err
		}
		n, _ := res.RowsAffected()
		if n == 0 {
			return mcpNotFoundErr("tool override not found")
		}
		ver, err = bumpMCPConfigVersionConn(ctx, conn, now)
		return err
	})
	return ver, err
}

// BuildMCPSyncEnvelope 为已鉴权监测端组装版本化配置同步包，并即时解密本机生效的密钥与入口令牌。
func (s *SQLiteStore) BuildMCPSyncEnvelope(machineID string) (apitypes.MCPConfigSyncEnvelope, error) {
	mid := strings.TrimSpace(machineID)
	if mid == "" {
		return apitypes.MCPConfigSyncEnvelope{}, mcpInvalidErr("machine_id required")
	}
	_, settings, _, err := s.readMCPSettingsDB(s.rdb())
	if err != nil {
		return apitypes.MCPConfigSyncEnvelope{}, err
	}
	if settings.DefaultEnabled {
		if _, _, _, err := s.EnsureDefaultMCPEntryToken(); err != nil {
			return apitypes.MCPConfigSyncEnvelope{}, err
		}
	}

	// 读取一致快照并解密本机生效的入口令牌与密钥（机级覆盖全局）。
	q := s.db
	ver, settings, _, err := s.readMCPSettingsDB(q)
	if err != nil {
		return apitypes.MCPConfigSyncEnvelope{}, err
	}
	upstreams, err := readMCPUpstreamsByScope(q, apitypes.MCPScopeGlobal)
	if err != nil {
		return apitypes.MCPConfigSyncEnvelope{}, err
	}
	projects, err := readAllMCPProjects(q)
	if err != nil {
		return apitypes.MCPConfigSyncEnvelope{}, err
	}
	override, _, err := readMCPDeviceOverride(q, mid)
	if err != nil {
		return apitypes.MCPConfigSyncEnvelope{}, err
	}
	toolOverrides, err := readMCPToolOverridesDB(q, "")
	if err != nil {
		return apitypes.MCPConfigSyncEnvelope{}, err
	}

	// 解密适用于该设备的入口令牌（全局 + 绑定本机）。
	tRows, err := q.Query(`
SELECT id, name, token_suffix, token_nonce, token_ciphertext, agent, client_kind, color, machine_id, is_default, created_at, updated_at
FROM mcp_entry_tokens
WHERE machine_id = '' OR machine_id = ?
ORDER BY is_default DESC, created_at ASC, id ASC`, mid)
	if err != nil {
		return apitypes.MCPConfigSyncEnvelope{}, err
	}
	defer tRows.Close()
	tokens := make([]apitypes.MCPEntryToken, 0)
	var masterKey []byte
	ensureKey := func() ([]byte, error) {
		if len(masterKey) == 32 {
			return masterKey, nil
		}
		var kerr error
		masterKey, kerr = s.getMCPMasterKey()
		return masterKey, kerr
	}
	for tRows.Next() {
		var tok apitypes.MCPEntryToken
		var nonce, ct, createdStr, updatedStr string
		var isDef int
		if err := tRows.Scan(&tok.ID, &tok.Name, &tok.TokenSuffix, &nonce, &ct, &tok.Agent, &tok.ClientKind, &tok.Color, &tok.MachineID, &isDef, &createdStr, &updatedStr); err != nil {
			return apitypes.MCPConfigSyncEnvelope{}, err
		}
		key, kerr := ensureKey()
		if kerr != nil {
			return apitypes.MCPConfigSyncEnvelope{}, kerr
		}
		plain, derr := DecryptMCPSecret(key, mcpEntryTokenAAD(tok.ID), nonce, ct)
		if derr != nil {
			return apitypes.MCPConfigSyncEnvelope{}, derr
		}
		tok.Token = plain
		tok.IsDefault = isDef != 0
		tok.CreatedAt, _ = parseSQLiteTime(createdStr)
		tok.UpdatedAt, _ = parseSQLiteTime(updatedStr)
		tokens = append(tokens, tok)
	}
	if err := tRows.Err(); err != nil {
		return apitypes.MCPConfigSyncEnvelope{}, err
	}

	// 解密全局与机级密钥；机级同名密钥覆盖全局密钥。
	machineScope := "machine:" + mid
	sRows, err := q.Query(`
SELECT scope, name, nonce, ciphertext
FROM mcp_secrets
WHERE scope = ? OR scope = ?
ORDER BY CASE WHEN scope = ? THEN 0 ELSE 1 END, name ASC`, apitypes.MCPScopeGlobal, machineScope, apitypes.MCPScopeGlobal)
	if err != nil {
		return apitypes.MCPConfigSyncEnvelope{}, err
	}
	defer sRows.Close()
	resolvedSecrets := make(map[string]string)
	for sRows.Next() {
		var sc, name, nonce, ct string
		if err := sRows.Scan(&sc, &name, &nonce, &ct); err != nil {
			return apitypes.MCPConfigSyncEnvelope{}, err
		}
		key, kerr := ensureKey()
		if kerr != nil {
			return apitypes.MCPConfigSyncEnvelope{}, kerr
		}
		plain, derr := DecryptMCPSecret(key, mcpSecretAAD(sc, name), nonce, ct)
		if derr != nil {
			return apitypes.MCPConfigSyncEnvelope{}, derr
		}
		resolvedSecrets[name] = plain
	}
	if err := sRows.Err(); err != nil {
		return apitypes.MCPConfigSyncEnvelope{}, err
	}
	if len(resolvedSecrets) == 0 {
		resolvedSecrets = nil
	}

	env := apitypes.MCPConfigSyncEnvelope{
		Version:         ver,
		MachineID:       mid,
		GeneratedAt:     time.Now().UTC(),
		Settings:        settings,
		DeviceOverride:  override,
		Upstreams:       upstreams,
		Projects:        projects,
		EntryTokens:     tokens,
		ToolOverrides:   toolOverrides,
		ResolvedSecrets: resolvedSecrets,
	}
	env.ConfigHash = ComputeMCPConfigHash(env)
	return env, nil
}

// CommitMCPImport 原子提交从客户端配置文件扫描导入的全局/项目/设备本地上游与提取密钥。
func (s *SQLiteStore) CommitMCPImport(req apitypes.MCPImportCommitRequest) (apitypes.MCPClientImportResult, error) {
	mid := strings.TrimSpace(req.MachineID)
	if len(req.DeviceLocalUpstreams) > 0 && mid == "" {
		return apitypes.MCPClientImportResult{}, mcpInvalidErr("machine_id required for device_local_upstreams")
	}

	// 在开启事务前预先校验全部模板与密钥，避免部分落库。
	globalUpstreams := make([]apitypes.MCPUpstreamTemplate, 0, len(req.GlobalUpstreams))
	for _, raw := range req.GlobalUpstreams {
		u, err := ValidateAndNormalizeMCPUpstream(raw, apitypes.MCPScopeGlobal)
		if err != nil {
			return apitypes.MCPClientImportResult{}, err
		}
		globalUpstreams = append(globalUpstreams, u)
	}
	projectUpstreams := make([]apitypes.MCPUpstreamTemplate, 0, len(req.ProjectUpstreams))
	for _, raw := range req.ProjectUpstreams {
		sc := strings.ToLower(strings.TrimSpace(raw.Scope))
		if sc == "" || sc == apitypes.MCPScopeGlobal || !apitypes.ValidMCPSlug(sc) {
			return apitypes.MCPClientImportResult{}, mcpInvalidErr("project upstream requires valid project scope")
		}
		u, err := ValidateAndNormalizeMCPUpstream(raw, sc)
		if err != nil {
			return apitypes.MCPClientImportResult{}, err
		}
		projectUpstreams = append(projectUpstreams, u)
	}
	localUpstreams := make([]apitypes.MCPUpstreamTemplate, 0, len(req.DeviceLocalUpstreams))
	for _, raw := range req.DeviceLocalUpstreams {
		u, err := ValidateAndNormalizeMCPUpstream(raw, "")
		if err != nil {
			return apitypes.MCPClientImportResult{}, err
		}
		localUpstreams = append(localUpstreams, u)
	}

	type preparedSecret struct {
		scope       string
		name        string
		description string
		maskedHint  string
		nonce       string
		ciphertext  string
	}
	var preparedSecrets []preparedSecret
	if len(req.Secrets) > 0 {
		masterKey, err := s.getMCPMasterKey()
		if err != nil {
			return apitypes.MCPClientImportResult{}, err
		}
		preparedSecrets = make([]preparedSecret, 0, len(req.Secrets))
		for _, sec := range req.Secrets {
			sc, err := ValidateMCPSecretScope(sec.Scope)
			if err != nil {
				return apitypes.MCPClientImportResult{}, err
			}
			name, err := ValidateMCPSecretName(sec.Name)
			if err != nil {
				return apitypes.MCPClientImportResult{}, err
			}
			if strings.TrimSpace(sec.Value) == "" {
				return apitypes.MCPClientImportResult{}, mcpInvalidErr("secret %q value must not be empty", name)
			}
			nonce, ct, err := EncryptMCPSecret(masterKey, mcpSecretAAD(sc, name), sec.Value)
			if err != nil {
				return apitypes.MCPClientImportResult{}, err
			}
			preparedSecrets = append(preparedSecrets, preparedSecret{
				scope:       sc,
				name:        name,
				description: strings.TrimSpace(sec.Description),
				maskedHint:  MaskSecret(sec.Value),
				nonce:       nonce,
				ciphertext:  ct,
			})
		}
	}

	now := time.Now().UTC()
	nowStr := formatSQLiteTime(now)
	res := apitypes.MCPClientImportResult{OK: true}

	err := s.withImmediateTx(func(ctx context.Context, conn *sql.Conn) error {
		q := sqlConnQueryer{ctx: ctx, conn: conn}
		mutated := false

		// 1. 导入全局模板。
		for _, u := range globalUpstreams {
			u.UpdatedAt = now
			var exists int
			if err := conn.QueryRowContext(ctx, `SELECT COUNT(*) FROM mcp_upstreams WHERE scope = ? AND upstream_id = ?`, apitypes.MCPScopeGlobal, u.ID).Scan(&exists); err != nil {
				return err
			}
			sid := apitypes.MCPServiceID(apitypes.MCPScopeGlobal, u.ID)
			if exists > 0 && !req.Overwrite {
				res.Skipped++
				res.Warnings = append(res.Warnings, fmt.Sprintf("%s already exists, skipped", sid))
				continue
			}
			b, err := json.Marshal(u)
			if err != nil {
				return err
			}
			if _, err := conn.ExecContext(ctx, `
INSERT INTO mcp_upstreams(scope, upstream_id, def_json, updated_at)
VALUES(?, ?, ?, ?)
ON CONFLICT(scope, upstream_id) DO UPDATE SET def_json = excluded.def_json, updated_at = excluded.updated_at`,
				apitypes.MCPScopeGlobal, u.ID, string(b), nowStr); err != nil {
				return err
			}
			res.Imported++
			if exists > 0 {
				res.Updated++
			} else {
				res.Created++
			}
			res.ImportedIDs = append(res.ImportedIDs, sid)
			mutated = true
		}

		// 2. 导入项目级模板（若目标项目尚未创建则自动补建壳项目）。
		for _, u := range projectUpstreams {
			u.UpdatedAt = now
			var projExists int
			if err := conn.QueryRowContext(ctx, `SELECT COUNT(*) FROM mcp_projects WHERE project_id = ?`, u.Scope).Scan(&projExists); err != nil {
				return err
			}
			if projExists == 0 {
				shell := apitypes.MCPProject{ID: u.Scope, Name: u.Scope, UpdatedAt: now}
				pb, err := json.Marshal(shell)
				if err != nil {
					return err
				}
				if _, err := conn.ExecContext(ctx, `INSERT INTO mcp_projects(project_id, project_json, updated_at) VALUES(?, ?, ?)`, u.Scope, string(pb), nowStr); err != nil {
					return err
				}
			}
			var exists int
			if err := conn.QueryRowContext(ctx, `SELECT COUNT(*) FROM mcp_upstreams WHERE scope = ? AND upstream_id = ?`, u.Scope, u.ID).Scan(&exists); err != nil {
				return err
			}
			sid := apitypes.MCPServiceID(u.Scope, u.ID)
			if exists > 0 && !req.Overwrite {
				res.Skipped++
				res.Warnings = append(res.Warnings, fmt.Sprintf("%s already exists, skipped", sid))
				continue
			}
			b, err := json.Marshal(u)
			if err != nil {
				return err
			}
			if _, err := conn.ExecContext(ctx, `
INSERT INTO mcp_upstreams(scope, upstream_id, def_json, updated_at)
VALUES(?, ?, ?, ?)
ON CONFLICT(scope, upstream_id) DO UPDATE SET def_json = excluded.def_json, updated_at = excluded.updated_at`,
				u.Scope, u.ID, string(b), nowStr); err != nil {
				return err
			}
			res.Imported++
			if exists > 0 {
				res.Updated++
			} else {
				res.Created++
			}
			res.ImportedIDs = append(res.ImportedIDs, sid)
			mutated = true
		}

		// 3. 导入设备本地服务到 mcp_device_overrides.local_upstreams。
		if len(localUpstreams) > 0 {
			ov, _, err := readMCPDeviceOverride(q, mid)
			if err != nil {
				return err
			}
			indexByKey := make(map[string]int, len(ov.LocalUpstreams))
			for idx, existing := range ov.LocalUpstreams {
				indexByKey[apitypes.MCPServiceID(existing.Scope, existing.ID)] = idx
			}
			ovChanged := false
			for _, u := range localUpstreams {
				u.UpdatedAt = now
				sid := apitypes.MCPServiceID(u.Scope, u.ID)
				if idx, exists := indexByKey[sid]; exists {
					if !req.Overwrite {
						res.Skipped++
						res.Warnings = append(res.Warnings, fmt.Sprintf("device %s local %s already exists, skipped", mid, sid))
						continue
					}
					ov.LocalUpstreams[idx] = u
					res.Imported++
					res.Updated++
					res.ImportedIDs = append(res.ImportedIDs, sid)
					ovChanged = true
					mutated = true
				} else {
					indexByKey[sid] = len(ov.LocalUpstreams)
					ov.LocalUpstreams = append(ov.LocalUpstreams, u)
					res.Imported++
					res.Created++
					res.ImportedIDs = append(res.ImportedIDs, sid)
					ovChanged = true
					mutated = true
				}
			}
			if ovChanged {
				ov.MachineID = mid
				ov.UpdatedAt = now
				ob, err := json.Marshal(ov)
				if err != nil {
					return err
				}
				if _, err := conn.ExecContext(ctx, `
INSERT INTO mcp_device_overrides(machine_id, override_json, updated_at)
VALUES(?, ?, ?)
ON CONFLICT(machine_id) DO UPDATE SET override_json = excluded.override_json, updated_at = excluded.updated_at`,
					mid, string(ob), nowStr); err != nil {
					return err
				}
			}
		}

		// 4. 加密入库提取出的敏感密钥。
		for _, sec := range preparedSecrets {
			var exists int
			if err := conn.QueryRowContext(ctx, `SELECT COUNT(*) FROM mcp_secrets WHERE scope = ? AND name = ?`, sec.scope, sec.name).Scan(&exists); err != nil {
				return err
			}
			if exists > 0 && !req.Overwrite {
				res.Warnings = append(res.Warnings, fmt.Sprintf("secret %s/%s already exists, kept existing", sec.scope, sec.name))
				continue
			}
			if _, err := conn.ExecContext(ctx, `
INSERT INTO mcp_secrets(scope, name, description, masked_hint, enc_version, nonce, ciphertext, updated_at)
VALUES(?, ?, ?, ?, ?, ?, ?, ?)
ON CONFLICT(scope, name) DO UPDATE SET
  description = excluded.description,
  masked_hint = excluded.masked_hint,
  enc_version = excluded.enc_version,
  nonce = excluded.nonce,
  ciphertext = excluded.ciphertext,
  updated_at = excluded.updated_at`,
				sec.scope, sec.name, sec.description, sec.maskedHint, mcpEncVersionV1, sec.nonce, sec.ciphertext, nowStr); err != nil {
				return err
			}
			res.SecretsCreated++
			mutated = true
		}

		if mutated {
			ver, err := bumpMCPConfigVersionConn(ctx, conn, now)
			if err != nil {
				return err
			}
			res.ConfigVersion = ver
		} else {
			ver, _, _, err := s.readMCPSettingsDB(q)
			if err != nil {
				return err
			}
			res.ConfigVersion = ver
		}
		return nil
	})
	if err != nil {
		return apitypes.MCPClientImportResult{}, err
	}
	return res, nil
}

// ApplyMCPGatewayReport 持久化监测端上报的完整网关运行态、目录缓存与去重后的紧凑调用摘要。
func (s *SQLiteStore) ApplyMCPGatewayReport(req apitypes.MCPGatewayReportRequest) (int, int64, error) {
	mid := strings.TrimSpace(req.MachineID)
	if mid == "" {
		return 0, 0, mcpInvalidErr("machine_id required")
	}
	now := req.ReportedAt
	if now.IsZero() {
		now = time.Now().UTC()
	} else {
		now = now.UTC()
	}
	nowStr := formatSQLiteTime(now)
	summary := req.Summary
	if summary.UpdatedAt.IsZero() {
		summary.UpdatedAt = now
	}
	summaryBytes, err := json.Marshal(summary)
	if err != nil {
		return 0, 0, err
	}

	var upstreamsJSON, sessionsJSON, clientsJSON string
	hasUpstreams := req.Upstreams != nil
	if hasUpstreams {
		b, err := json.Marshal(req.Upstreams)
		if err != nil {
			return 0, 0, err
		}
		upstreamsJSON = string(b)
	}
	hasSessions := req.ActiveSessions != nil
	if hasSessions {
		b, err := json.Marshal(req.ActiveSessions)
		if err != nil {
			return 0, 0, err
		}
		sessionsJSON = string(b)
	}
	hasClients := req.ClientStatuses != nil
	if hasClients {
		b, err := json.Marshal(req.ClientStatuses)
		if err != nil {
			return 0, 0, err
		}
		clientsJSON = string(b)
	}

	callsAccepted := 0
	var ver int64

	err = s.withImmediateTx(func(ctx context.Context, conn *sql.Conn) error {
		// 更新或创建设备基础行，同时遵守用户手动重命名锁定。
		mName := strings.TrimSpace(req.MachineName)
		plat := strings.TrimSpace(req.Platform)
		if plat == "" {
			plat = "linux"
		}
		var prevName string
		var nameLocked int
		if qerr := conn.QueryRowContext(ctx, `SELECT machine_name, name_locked FROM machines WHERE machine_id = ?`, mid).Scan(&prevName, &nameLocked); qerr == nil {
			if nameLocked == 1 && prevName != "" {
				mName = prevName
			} else if mName == "" {
				mName = prevName
			}
			_, _ = conn.ExecContext(ctx, `UPDATE machines SET last_seen_at = ?, online = 1 WHERE machine_id = ?`, nowStr, mid)
		} else {
			if mName == "" {
				mName = mid
			}
			_, _ = conn.ExecContext(ctx, `
INSERT INTO machines(machine_id, machine_name, platform, online, last_seen_at)
VALUES(?, ?, ?, 1, ?)
ON CONFLICT(machine_id) DO UPDATE SET last_seen_at = excluded.last_seen_at, online = 1`, mid, mName, plat, nowStr)
		}

		// 若本次上报未携带某字段（为 nil），保留数据库中既有值，避免周期性心跳覆盖客户端扫描结果。
		prevUpstreams, prevSessions, prevClients := "[]", "[]", "[]"
		_ = conn.QueryRowContext(ctx, `
SELECT upstreams_json, sessions_json, clients_json FROM mcp_machine_status WHERE machine_id = ?`, mid).
			Scan(&prevUpstreams, &prevSessions, &prevClients)
		if !hasUpstreams {
			upstreamsJSON = prevUpstreams
		}
		if !hasSessions {
			sessionsJSON = prevSessions
		}
		if !hasClients {
			clientsJSON = prevClients
		}

		if _, err := conn.ExecContext(ctx, `
INSERT INTO mcp_machine_status(machine_id, summary_json, upstreams_json, sessions_json, clients_json, updated_at)
VALUES(?, ?, ?, ?, ?, ?)
ON CONFLICT(machine_id) DO UPDATE SET
  summary_json = excluded.summary_json,
  upstreams_json = excluded.upstreams_json,
  sessions_json = excluded.sessions_json,
  clients_json = excluded.clients_json,
  updated_at = excluded.updated_at`,
			mid, string(summaryBytes), upstreamsJSON, sessionsJSON, clientsJSON, nowStr); err != nil {
			return err
		}

		for _, raw := range req.Calls {
			c, ok := normalizeMCPCallSummary(mid, mName, now, raw)
			if !ok {
				continue
			}
			hasDetail := 0
			if c.HasDetail {
				hasDetail = 1
			}
			res, err := conn.ExecContext(ctx, `
INSERT OR IGNORE INTO mcp_call_summaries(
  call_id, machine_id, machine_name, session_id, agent_session_id,
  client_name, client_kind, token_name, project_id, upstream_id, service_id,
  tool_name, original_tool_name, status, duration_ms, error_summary,
  has_detail, request_bytes, response_bytes, occurred_at
) VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)`,
				c.CallID, c.MachineID, c.MachineName, c.SessionID, c.AgentSessionID,
				c.ClientName, c.ClientKind, c.TokenName, c.ProjectID, c.UpstreamID, c.ServiceID,
				c.ToolName, c.OriginalToolName, c.Status, c.DurationMs, c.ErrorSummary,
				hasDetail, c.RequestBytes, c.ResponseBytes, formatSQLiteTime(c.OccurredAt))
			if err != nil {
				return err
			}
			if n, _ := res.RowsAffected(); n > 0 {
				callsAccepted++
			}
		}

		ver, _, _, err = s.readMCPSettingsDB(sqlConnQueryer{ctx: ctx, conn: conn})
		return err
	})
	if err != nil {
		return 0, 0, err
	}
	return callsAccepted, ver, nil
}

func (s *SQLiteStore) ListMCPMachines() (apitypes.MCPMachinesOverviewResponse, error) {
	rdb := s.rdb()
	ver, settings, _, err := s.readMCPSettingsDB(rdb)
	if err != nil {
		return apitypes.MCPMachinesOverviewResponse{}, err
	}

	itemsByID := make(map[string]*apitypes.MCPMachineOverviewItem)
	hasStatus := make(map[string]bool)
	overridesByID := make(map[string]apitypes.MCPDeviceOverride)

	// 1. 加载设备基础表。
	mRows, err := rdb.Query(`SELECT machine_id, machine_name, platform, online FROM machines`)
	if err != nil {
		return apitypes.MCPMachinesOverviewResponse{}, err
	}
	for mRows.Next() {
		var mid, name, plat string
		var online int
		if err := mRows.Scan(&mid, &name, &plat, &online); err != nil {
			continue
		}
		itemsByID[mid] = &apitypes.MCPMachineOverviewItem{
			MachineID:   mid,
			MachineName: firstNonEmptyStrStore(name, mid),
			Platform:    plat,
			Online:      online == 1,
		}
	}
	_ = mRows.Close()

	// 2. 加载单机覆写（仅补充仍存在于设备表中的设备，忽略已删除设备的残留覆写）。
	overrides, err := readAllMCPDeviceOverrides(rdb)
	if err != nil {
		return apitypes.MCPMachinesOverviewResponse{}, err
	}
	for _, ov := range overrides {
		if _, ok := itemsByID[ov.MachineID]; !ok {
			continue
		}
		overridesByID[ov.MachineID] = ov
	}

	// 3. 加载网关运行态摘要（仅补充仍存在于设备表中的设备）。
	sRows, err := rdb.Query(`SELECT machine_id, summary_json FROM mcp_machine_status`)
	if err != nil {
		return apitypes.MCPMachinesOverviewResponse{}, err
	}
	for sRows.Next() {
		var mid, raw string
		if err := sRows.Scan(&mid, &raw); err != nil {
			continue
		}
		it, ok := itemsByID[mid]
		if !ok {
			continue
		}
		var sum apitypes.MCPMachineSummary
		if json.Unmarshal([]byte(raw), &sum) != nil {
			continue
		}
		it.Summary = sum
		hasStatus[mid] = true
	}
	_ = sRows.Close()

	out := make([]apitypes.MCPMachineOverviewItem, 0, len(itemsByID))
	for mid, it := range itemsByID {
		if !hasStatus[mid] {
			it.Summary = defaultMCPMachineSummary(settings, overridesByID[mid])
		}
		out = append(out, *it)
	}
	sortMCPMachinesOverview(out)
	return apitypes.MCPMachinesOverviewResponse{
		ConfigVersion: ver,
		Machines:      out,
	}, nil
}

func (s *SQLiteStore) GetMCPMachineDetail(machineID string) (apitypes.MCPMachineDetailResponse, error) {
	mid := strings.TrimSpace(machineID)
	if mid == "" {
		return apitypes.MCPMachineDetailResponse{}, mcpInvalidErr("machine_id required")
	}
	rdb := s.rdb()
	ver, settings, _, err := s.readMCPSettingsDB(rdb)
	if err != nil {
		return apitypes.MCPMachineDetailResponse{}, err
	}

	var name, plat string
	var online int
	foundMachine := false
	if qerr := rdb.QueryRow(`SELECT machine_name, platform, online FROM machines WHERE machine_id = ?`, mid).
		Scan(&name, &plat, &online); qerr == nil {
		foundMachine = true
	} else if qerr != sql.ErrNoRows {
		return apitypes.MCPMachineDetailResponse{}, qerr
	}

	ov, foundOverride, err := readMCPDeviceOverride(rdb, mid)
	if err != nil {
		return apitypes.MCPMachineDetailResponse{}, err
	}

	var sumJSON, upJSON, sessJSON, cliJSON, updStr string
	foundStatus := false
	if qerr := rdb.QueryRow(`
SELECT summary_json, upstreams_json, sessions_json, clients_json, updated_at
FROM mcp_machine_status WHERE machine_id = ?`, mid).
		Scan(&sumJSON, &upJSON, &sessJSON, &cliJSON, &updStr); qerr == nil {
		foundStatus = true
	} else if qerr != sql.ErrNoRows {
		return apitypes.MCPMachineDetailResponse{}, qerr
	}

	if !foundMachine && !foundOverride && !foundStatus {
		return apitypes.MCPMachineDetailResponse{}, mcpNotFoundErr("machine %q not found", mid)
	}

	resp := apitypes.MCPMachineDetailResponse{
		MachineID:      mid,
		MachineName:    firstNonEmptyStrStore(name, mid),
		Platform:       plat,
		Online:         online == 1,
		ConfigVersion:  ver,
		Override:       ov,
		Upstreams:      []apitypes.MCPUpstreamRuntime{},
		ActiveSessions: []apitypes.MCPActiveSession{},
	}
	if foundStatus {
		_ = json.Unmarshal([]byte(sumJSON), &resp.Summary)
		var ups []apitypes.MCPUpstreamRuntime
		if json.Unmarshal([]byte(upJSON), &ups) == nil && ups != nil {
			resp.Upstreams = ups
		}
		var sess []apitypes.MCPActiveSession
		if json.Unmarshal([]byte(sessJSON), &sess) == nil && sess != nil {
			resp.ActiveSessions = sess
		}
		var clis []apitypes.MCPClientSetupStatus
		if json.Unmarshal([]byte(cliJSON), &clis) == nil && len(clis) > 0 {
			resp.ClientStatuses = clis
		}
		resp.UpdatedAt, _ = parseSQLiteTime(updStr)
	} else {
		resp.Summary = defaultMCPMachineSummary(settings, ov)
	}
	return resp, nil
}

func buildMCPCallsWhereSQL(q apitypes.MCPCallsQuery, includeStatus bool) (string, []interface{}) {
	var where []string
	var args []interface{}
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
	if q.AgentSessionID != "" {
		where = append(where, "agent_session_id = ?")
		args = append(args, q.AgentSessionID)
		if q.SessionID != "" {
			where = append(where, "session_id = ?")
			args = append(args, q.SessionID)
		}
	} else if q.SessionID != "" {
		where = append(where, "(session_id = ? OR agent_session_id = ?)")
		args = append(args, q.SessionID, q.SessionID)
	}
	if q.Client != "" {
		where = append(where, "(LOWER(client_kind) = ? OR LOWER(client_name) = ?)")
		args = append(args, q.Client, q.Client)
	}
	if q.ProjectID != "" {
		where = append(where, "LOWER(project_id) = ?")
		args = append(args, q.ProjectID)
	}
	if q.UpstreamID != "" {
		where = append(where, "(upstream_id = ? OR service_id = ?)")
		args = append(args, q.UpstreamID, q.UpstreamID)
	}
	if q.Tool != "" {
		where = append(where, "(tool_name = ? OR original_tool_name = ?)")
		args = append(args, q.Tool, q.Tool)
	}
	if includeStatus && q.Status != "" {
		where = append(where, "status = ?")
		args = append(args, q.Status)
	}
	if q.Keyword != "" {
		pat := "%" + q.Keyword + "%"
		where = append(where, `(
LOWER(tool_name) LIKE ? OR LOWER(original_tool_name) LIKE ? OR
LOWER(upstream_id) LIKE ? OR LOWER(service_id) LIKE ? OR
LOWER(client_name) LIKE ? OR LOWER(client_kind) LIKE ? OR
LOWER(project_id) LIKE ? OR LOWER(machine_name) LIKE ? OR
LOWER(error_summary) LIKE ? OR LOWER(session_id) LIKE ? OR LOWER(agent_session_id) LIKE ?)`)
		for i := 0; i < 11; i++ {
			args = append(args, pat)
		}
	}
	if len(where) == 0 {
		return "", nil
	}
	return " WHERE " + strings.Join(where, " AND "), args
}

func scanMCPCallSummary(rows *sql.Rows) (apitypes.MCPCallSummary, error) {
	var c apitypes.MCPCallSummary
	var hasDetail int
	var occStr string
	if err := rows.Scan(
		&c.CallID, &c.MachineID, &c.MachineName, &c.SessionID, &c.AgentSessionID,
		&c.ClientName, &c.ClientKind, &c.TokenName, &c.ProjectID, &c.UpstreamID, &c.ServiceID,
		&c.ToolName, &c.OriginalToolName, &c.Status, &c.DurationMs, &c.ErrorSummary,
		&hasDetail, &c.RequestBytes, &c.ResponseBytes, &occStr,
	); err != nil {
		return apitypes.MCPCallSummary{}, err
	}
	c.HasDetail = hasDetail != 0
	c.OccurredAt, _ = parseSQLiteTime(occStr)
	return c, nil
}

func (s *SQLiteStore) ListMCPCalls(raw apitypes.MCPCallsQuery) (apitypes.MCPCallsListResponse, error) {
	q := normalizeMCPCallsQuery(raw)
	rdb := s.rdb()

	// 先统计非 status 维度的各状态计数分布。
	nonStatusClause, nonStatusArgs := buildMCPCallsWhereSQL(q, false)
	var counts apitypes.MCPCallStatusCounts
	cRows, err := rdb.Query(`SELECT status, COUNT(*) FROM mcp_call_summaries`+nonStatusClause+` GROUP BY status`, nonStatusArgs...)
	if err != nil {
		return apitypes.MCPCallsListResponse{}, err
	}
	for cRows.Next() {
		var st string
		var cnt int64
		if err := cRows.Scan(&st, &cnt); err != nil {
			continue
		}
		counts.All += cnt
		switch st {
		case apitypes.MCPCallStatusOK:
			counts.OK += cnt
		case apitypes.MCPCallStatusToolError:
			counts.ToolError += cnt
		case apitypes.MCPCallStatusFailed:
			counts.Failed += cnt
		case apitypes.MCPCallStatusBlocked:
			counts.Blocked += cnt
		case apitypes.MCPCallStatusCancelled:
			counts.Cancelled += cnt
		}
	}
	_ = cRows.Close()

	// 计算筛选后总数并查询分页明细（最新优先）。
	fullClause, fullArgs := buildMCPCallsWhereSQL(q, true)
	var total int64
	if q.Status == "" {
		total = counts.All
	} else {
		if err := rdb.QueryRow(`SELECT COUNT(*) FROM mcp_call_summaries`+fullClause, fullArgs...).Scan(&total); err != nil {
			return apitypes.MCPCallsListResponse{}, err
		}
	}

	pageArgs := append(append([]interface{}{}, fullArgs...), q.Limit, q.Offset)
	rows, err := rdb.Query(`
SELECT call_id, machine_id, machine_name, session_id, agent_session_id,
       client_name, client_kind, token_name, project_id, upstream_id, service_id,
       tool_name, original_tool_name, status, duration_ms, error_summary,
       has_detail, request_bytes, response_bytes, occurred_at
FROM mcp_call_summaries`+fullClause+`
ORDER BY occurred_at DESC, call_id DESC
LIMIT ? OFFSET ?`, pageArgs...)
	if err != nil {
		return apitypes.MCPCallsListResponse{}, err
	}
	defer rows.Close()
	items := make([]apitypes.MCPCallSummary, 0)
	for rows.Next() {
		c, err := scanMCPCallSummary(rows)
		if err != nil {
			continue
		}
		items = append(items, c)
	}
	if err := rows.Err(); err != nil {
		return apitypes.MCPCallsListResponse{}, err
	}
	return apitypes.MCPCallsListResponse{
		Items:   items,
		Total:   total,
		Limit:   q.Limit,
		Offset:  q.Offset,
		HasMore: int64(q.Offset+len(items)) < total,
		Counts:  counts,
	}, nil
}

func (s *SQLiteStore) DeleteMCPCalls(machineID string, before *time.Time) (int64, error) {
	mid := strings.TrimSpace(machineID)
	var where []string
	var args []interface{}
	if mid != "" {
		where = append(where, "machine_id = ?")
		args = append(args, mid)
	}
	if before != nil && !before.IsZero() {
		where = append(where, "occurred_at < ?")
		args = append(args, formatSQLiteTime(*before))
	}
	clause := ""
	if len(where) > 0 {
		clause = " WHERE " + strings.Join(where, " AND ")
	}
	res, err := s.db.Exec(`DELETE FROM mcp_call_summaries`+clause, args...)
	if err != nil {
		return 0, err
	}
	n, _ := res.RowsAffected()
	return n, nil
}

func (s *SQLiteStore) MCPAnalytics(raw apitypes.MCPAnalyticsQuery) (apitypes.MCPAnalyticsResponse, error) {
	q, err := normalizeMCPAnalyticsQuery(raw)
	if err != nil {
		return apitypes.MCPAnalyticsResponse{}, err
	}
	rdb := s.rdb()

	callQ := normalizeMCPCallsQuery(apitypes.MCPCallsQuery{
		MachineID:      q.MachineID,
		SessionID:      q.SessionID,
		AgentSessionID: q.AgentSessionID,
		Client:         q.Client,
		ProjectID:      q.ProjectID,
		UpstreamID:     q.UpstreamID,
		From:           q.From,
		To:             q.To,
	})
	clause, args := buildMCPCallsWhereSQL(callQ, false)
	rows, err := rdb.Query(`
SELECT call_id, machine_id, machine_name, session_id, agent_session_id,
       client_name, client_kind, token_name, project_id, upstream_id, service_id,
       tool_name, original_tool_name, status, duration_ms, error_summary,
       has_detail, request_bytes, response_bytes, occurred_at
FROM mcp_call_summaries`+clause, args...)
	if err != nil {
		return apitypes.MCPAnalyticsResponse{}, err
	}
	defer rows.Close()
	calls := make([]apitypes.MCPCallSummary, 0)
	for rows.Next() {
		c, err := scanMCPCallSummary(rows)
		if err != nil {
			continue
		}
		calls = append(calls, c)
	}
	if err := rows.Err(); err != nil {
		_ = rows.Close()
		return apitypes.MCPAnalyticsResponse{}, err
	}
	_ = rows.Close()

	machineNames := s.loadMachineNameMap()
	projectNames := make(map[string]string)
	if projects, perr := readAllMCPProjects(rdb); perr == nil {
		for _, p := range projects {
			projectNames[p.ID] = p.Name
		}
	}
	return buildMCPAnalyticsResponse(q, calls, machineNames, projectNames), nil
}
