package monitor

import (
	"database/sql"
	"os"
	"path/filepath"
	"strings"

	"github.com/ynlea/agent-status/pkg/apitypes"
)

// CollectOpenClawUsageFiles 收集 OpenClaw 的 SQLite 数据库（2026.8+）与历史 sessions/*.jsonl。
func CollectOpenClawUsageFiles(roots []string) (dbs []string, jsonlFiles []string) {
	seenDB := map[string]struct{}{}
	seenJSONL := map[string]struct{}{}
	for _, root := range roots {
		if strings.TrimSpace(root) == "" {
			continue
		}
		info, err := os.Stat(root)
		if err != nil {
			continue
		}
		if !info.IsDir() {
			low := strings.ToLower(info.Name())
			if strings.HasSuffix(low, ".sqlite") || strings.HasSuffix(low, ".db") {
				if _, dup := seenDB[root]; !dup {
					seenDB[root] = struct{}{}
					dbs = append(dbs, root)
				}
			}
			continue
		}
		_ = filepath.Walk(root, func(path string, fi os.FileInfo, err error) error {
			if err != nil || fi == nil || fi.IsDir() {
				return nil
			}
			low := strings.ToLower(fi.Name())
			if low == "openclaw-agent.sqlite" {
				if _, dup := seenDB[path]; !dup {
					seenDB[path] = struct{}{}
					dbs = append(dbs, path)
				}
				return nil
			}
			if strings.HasSuffix(low, ".jsonl") && strings.EqualFold(filepath.Base(filepath.Dir(path)), "sessions") {
				if _, dup := seenJSONL[path]; !dup {
					seenJSONL[path] = struct{}{}
					jsonlFiles = append(jsonlFiles, path)
				}
			}
			return nil
		})
	}
	return dbs, jsonlFiles
}

// ParseOpenClawJSONL 解析历史 OpenClaw JSONL（Pi 家族格式，与 SQLite 共享去重主键）。
func ParseOpenClawJSONL(path string, fromOffset int64, startModel, startCwd string) (events []apitypes.UsageEvent, newOffset int64, lastModel, lastCwd string, err error) {
	return ParsePiFamilyUsageFile(path, "openclaw", fromOffset, startModel, startCwd)
}

// ParseOpenClawSQLite 按 rowid 水位线只读扫描 openclaw-agent.sqlite 中的 transcript_events。
// 支持明文 event_json 与 zstd 压缩的 event_zstd BLOB。
func ParseOpenClawSQLite(dbPath string, watermark int64) (events []apitypes.UsageEvent, newWatermark int64, err error) {
	db, err := openReadOnlySQLite(dbPath)
	if err != nil {
		return nil, watermark, err
	}
	defer db.Close()

	if !sqliteTableExists(db, "transcript_events") {
		return nil, watermark, nil
	}
	hasZstd := sqliteColumnExists(db, "transcript_events", "event_zstd")
	query := `SELECT rowid, COALESCE(session_id,''), COALESCE(event_json,''), NULL FROM transcript_events WHERE rowid > ? ORDER BY rowid ASC`
	if hasZstd {
		query = `SELECT rowid, COALESCE(session_id,''), COALESCE(event_json,''), event_zstd FROM transcript_events WHERE rowid > ? ORDER BY rowid ASC`
	}

	rows, err := db.Query(query, watermark)
	if err != nil {
		return nil, watermark, err
	}
	defer rows.Close()

	maxWM := watermark
	modelBySess := map[string]string{}
	cwdBySess := map[string]string{}
	seen := map[string]struct{}{}

	for rows.Next() {
		var rowID int64
		var sid, eventJSON string
		var eventZstd []byte
		if err := rows.Scan(&rowID, &sid, &eventJSON, &eventZstd); err != nil {
			continue
		}
		if rowID > maxWM {
			maxWM = rowID
		}
		rawLine := strings.TrimSpace(eventJSON)
		if rawLine == "" && len(eventZstd) > 0 {
			if dec, decErr := decompressZstdBytes(eventZstd); decErr == nil {
				rawLine = strings.TrimSpace(string(dec))
			}
		}
		if rawLine == "" {
			continue
		}
		sessID := strings.TrimSpace(sid)
		lm := modelBySess[sessID]
		lc := cwdBySess[sessID]
		if ev, ok := parsePiFamilyLine(rawLine, dbPath, "openclaw", &sessID, &lm, &lc); ok {
			if _, dup := seen[ev.DedupeKey]; !dup {
				seen[ev.DedupeKey] = struct{}{}
				events = append(events, ev)
			}
		}
		if sessID != "" {
			if lm != "" {
				modelBySess[sessID] = lm
			}
			if lc != "" {
				cwdBySess[sessID] = lc
			}
		}
	}
	return events, maxWM, rows.Err()
}

var _ = sql.ErrNoRows
