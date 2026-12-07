package store

import (
	"context"
	"database/sql"
	"fmt"
	"strings"
	"time"
)

// sqliteTimeLayout 固定 9 位小数 UTC 格式（30 字符），保证 SQLite TEXT 字典序与纳秒时间序严格一致，
// 避免 RFC3339Nano 省略小数导致的 '.' (46) < 'Z' (90) 边界错判。
const sqliteTimeLayout = "2006-01-02T15:04:05.000000000Z"

func formatSQLiteTime(t time.Time) string {
	return t.UTC().Format(sqliteTimeLayout)
}

func parseSQLiteTime(raw string) (time.Time, error) {
	if t, err := time.Parse(time.RFC3339Nano, raw); err == nil {
		return t.UTC(), nil
	}
	t, err := time.Parse(time.RFC3339, raw)
	if err != nil {
		return time.Time{}, err
	}
	return t.UTC(), nil
}

// sqliteNormTSExpr 将任意 UTC RFC3339 / RFC3339Nano 字符串在 SQL 侧归一为 30 字符定长纳秒格式，
// 兼容历史混存行（如 "16:00:00Z" 与 "16:00:00.123Z"）并保持新格式行零额外切片开销。
func sqliteNormTSExpr(col string) string {
	return "CASE " +
		"WHEN length(" + col + ") = 30 AND substr(" + col + ", 20, 1) = '.' THEN " + col + " " +
		"WHEN length(" + col + ") = 20 AND substr(" + col + ", 20, 1) = 'Z' THEN substr(" + col + ", 1, 19) || '.000000000Z' " +
		"WHEN length(" + col + ") > 20 AND substr(" + col + ", 20, 1) = '.' AND substr(" + col + ", -1, 1) = 'Z' THEN substr(" + col + ", 1, 20) || substr(rtrim(substr(" + col + ", 21), 'Z') || '000000000', 1, 9) || 'Z' " +
		"ELSE " + col + " END"
}

// appendTimeBoundLower 为 SQLite 追加索引友好且无 '.' < 'Z' 漏洞的闭区间下界条件（col >= from）。
func appendTimeBoundLower(where []string, args []interface{}, col string, from time.Time) ([]string, []interface{}) {
	fu := from.UTC()
	secPrefix := fu.Format("2006-01-02T15:04:05")
	// 同秒内 '.' < '.000...Z' < '.123Z' < 'Z'，因此 col >= secPrefix+'.' 精确命中该秒及之后的所有索引行。
	where = append(where, col+" >= ?")
	args = append(args, secPrefix+".")
	if fu.Nanosecond() > 0 {
		where = append(where, sqliteNormTSExpr(col)+" >= ?")
		args = append(args, formatSQLiteTime(fu))
	}
	return where, args
}

// appendTimeBoundUpper 为 SQLite 追加索引友好且无 '.' < 'Z' 漏洞的闭区间上界条件（col <= to）。
func appendTimeBoundUpper(where []string, args []interface{}, col string, to time.Time) ([]string, []interface{}) {
	tu := to.UTC()
	secPrefix := tu.Format("2006-01-02T15:04:05")
	// 同秒内最大文本值为 secPrefix+'Z'，先用索引过滤掉后续整秒，再按纳秒精度排除同秒内超出部分。
	where = append(where, col+" <= ?")
	args = append(args, secPrefix+"Z")
	if tu.Nanosecond() < 999_999_999 {
		where = append(where, sqliteNormTSExpr(col)+" <= ?")
		args = append(args, formatSQLiteTime(tu))
	}
	return where, args
}

// withImmediateTx 在单个 BEGIN IMMEDIATE 写事务内原子执行读+写，防止并发写交错或撕裂快照。
func (s *SQLiteStore) withImmediateTx(fn func(ctx context.Context, conn *sql.Conn) error) error {
	ctx := context.Background()
	conn, err := s.db.Conn(ctx)
	if err != nil {
		return err
	}
	defer conn.Close()
	if _, err := conn.ExecContext(ctx, `BEGIN IMMEDIATE`); err != nil {
		return err
	}
	committed := false
	defer func() {
		if !committed {
			_, _ = conn.ExecContext(ctx, `ROLLBACK`)
		}
	}()
	if err := fn(ctx, conn); err != nil {
		return err
	}
	if _, err := conn.ExecContext(ctx, `COMMIT`); err != nil {
		return err
	}
	committed = true
	return nil
}

func isDuplicateColumnErr(err error) bool {
	if err == nil {
		return false
	}
	return strings.Contains(strings.ToLower(err.Error()), "duplicate column name")
}

// execAddColumn 安全执行 ALTER TABLE ADD COLUMN，仅忽略重复列错误，其余锁/IO/语法错误一律上抛。
func (s *SQLiteStore) execAddColumn(table, columnDef string) (bool, error) {
	_, err := s.db.Exec(`ALTER TABLE ` + table + ` ADD COLUMN ` + columnDef)
	if err == nil {
		return true, nil
	}
	if isDuplicateColumnErr(err) {
		return false, nil
	}
	return false, fmt.Errorf("alter table %s add column %s: %w", table, columnDef, err)
}

func (s *SQLiteStore) getSchemaMeta(key string) (string, error) {
	var val string
	err := s.db.QueryRow(`SELECT value FROM schema_meta WHERE key = ?`, key).Scan(&val)
	if err == sql.ErrNoRows {
		return "", nil
	}
	if err != nil {
		return "", err
	}
	return val, nil
}

func (s *SQLiteStore) setSchemaMeta(key, value string) error {
	_, err := s.db.Exec(`
INSERT INTO schema_meta(key, value, updated_at) VALUES(?, ?, ?)
ON CONFLICT(key) DO UPDATE SET value=excluded.value, updated_at=excluded.updated_at`,
		key, value, formatSQLiteTime(time.Now().UTC()))
	return err
}

func setSchemaMetaConn(ctx context.Context, conn *sql.Conn, key, value string) error {
	_, err := conn.ExecContext(ctx, `
INSERT INTO schema_meta(key, value, updated_at) VALUES(?, ?, ?)
ON CONFLICT(key) DO UPDATE SET value=excluded.value, updated_at=excluded.updated_at`,
		key, value, formatSQLiteTime(time.Now().UTC()))
	return err
}

const (
	metaKeyTimestampsNorm = "timestamps_norm_version"
	metaValTimestampsNorm = "1"
)

// normalizeLegacyTimestamps 一次性将存量混格式时间戳规整为定长 30 字符 UTC 纳秒格式，
// 使所有历史行的索引排序、游标翻页与 MIN/MAX 比较完全准确。
func (s *SQLiteStore) normalizeLegacyTimestamps() error {
	ver, err := s.getSchemaMeta(metaKeyTimestampsNorm)
	if err != nil {
		return err
	}
	if ver == metaValTimestampsNorm {
		return nil
	}
	type tableCol struct {
		table string
		col   string
	}
	targets := []tableCol{
		{"usage_events", "occurred_at"},
		{"usage_events", "created_at"},
		{"session_context_snapshots", "updated_at"},
		{"session_rollups", "first_at"},
		{"session_rollups", "last_at"},
		{"machine_commands", "created_at"},
		{"machine_commands", "updated_at"},
		{"machine_commands", "started_at"},
		{"machine_commands", "finished_at"},
		{"machine_commands", "lease_until"},
		{"pairing_tokens", "created_at"},
		{"pairing_tokens", "expires_at"},
		{"pairing_tokens", "used_at"},
		{"history", "at"},
		{"machines", "last_seen_at"},
	}
	return s.withImmediateTx(func(ctx context.Context, conn *sql.Conn) error {
		for _, tc := range targets {
			normExpr := sqliteNormTSExpr(tc.col)
			if _, err := conn.ExecContext(ctx,
				`UPDATE `+tc.table+` SET `+tc.col+` = `+normExpr+
					` WHERE `+tc.col+` IS NOT NULL AND `+tc.col+` != '' AND substr(`+tc.col+`, -1, 1) = 'Z' AND (length(`+tc.col+`) != 30 OR substr(`+tc.col+`, 20, 1) != '.')`); err != nil {
				return fmt.Errorf("normalize timestamps %s.%s: %w", tc.table, tc.col, err)
			}
			// 兼容极少数带非 Z 时区偏移（如 +08:00）的历史行。
			rows, err := conn.QueryContext(ctx,
				`SELECT rowid, `+tc.col+` FROM `+tc.table+` WHERE `+tc.col+` IS NOT NULL AND `+tc.col+` != '' AND substr(`+tc.col+`, -1, 1) != 'Z'`)
			if err != nil {
				return fmt.Errorf("scan offset timestamps %s.%s: %w", tc.table, tc.col, err)
			}
			type fixRow struct {
				rowid int64
				val   string
			}
			var fixes []fixRow
			for rows.Next() {
				var rid int64
				var raw string
				if rows.Scan(&rid, &raw) == nil {
					if parsed, perr := parseSQLiteTime(raw); perr == nil {
						fixes = append(fixes, fixRow{rowid: rid, val: formatSQLiteTime(parsed)})
					}
				}
			}
			_ = rows.Close()
			for _, f := range fixes {
				if _, err := conn.ExecContext(ctx,
					`UPDATE `+tc.table+` SET `+tc.col+` = ? WHERE rowid = ?`, f.val, f.rowid); err != nil {
					return fmt.Errorf("update offset timestamp %s.%s: %w", tc.table, tc.col, err)
				}
			}
		}
		return setSchemaMetaConn(ctx, conn, metaKeyTimestampsNorm, metaValTimestampsNorm)
	})
}
