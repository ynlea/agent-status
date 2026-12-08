package monitor

import (
	"database/sql"
	"encoding/json"
	"os"
	"path/filepath"
	"strings"
	"time"

	"github.com/ynlea/agent-status/pkg/apitypes"
)

// CollectOpenCodeUsageFiles 收集 OpenCode 的 SQLite 数据库（1.2+）与旧版 storage/message JSON 文件。
func CollectOpenCodeUsageFiles(roots []string) (dbs []string, legacyJSONs []string) {
	seenDB := map[string]struct{}{}
	seenJSON := map[string]struct{}{}
	for _, root := range roots {
		if strings.TrimSpace(root) == "" {
			continue
		}
		info, err := os.Stat(root)
		if err != nil {
			continue
		}
		if !info.IsDir() {
			if strings.HasSuffix(strings.ToLower(info.Name()), ".db") {
				if _, ok := seenDB[root]; !ok {
					seenDB[root] = struct{}{}
					dbs = append(dbs, root)
				}
			}
			continue
		}
		entries, err := os.ReadDir(root)
		if err == nil {
			for _, ent := range entries {
				if ent.IsDir() {
					continue
				}
				low := strings.ToLower(ent.Name())
				if strings.HasPrefix(low, "opencode") && strings.HasSuffix(low, ".db") {
					p := filepath.Join(root, ent.Name())
					if _, ok := seenDB[p]; !ok {
						seenDB[p] = struct{}{}
						dbs = append(dbs, p)
					}
				}
			}
		}
		msgDir := filepath.Join(root, "storage", "message")
		if st, err := os.Stat(msgDir); err == nil && st.IsDir() {
			_ = filepath.Walk(msgDir, func(path string, fi os.FileInfo, err error) error {
				if err != nil || fi == nil || fi.IsDir() {
					return nil
				}
				if strings.HasSuffix(strings.ToLower(fi.Name()), ".json") {
					if _, ok := seenJSON[path]; !ok {
						seenJSON[path] = struct{}{}
						legacyJSONs = append(legacyJSONs, path)
					}
				}
				return nil
			})
		}
	}
	return dbs, legacyJSONs
}

// ParseOpenCodeSQLite 按 time_updated 水位线只读扫描 OpenCode SQLite（含子会话独立调用）。
func ParseOpenCodeSQLite(dbPath string, watermark int64) (events []apitypes.UsageEvent, newWatermark int64, err error) {
	return ParseOpenCodeSchemaSQLite(dbPath, "opencode", watermark)
}

// ParseOpenCodeSchemaSQLite 解析 OpenCode 及其派生（Kilo CLI / ZCode）共享的 SQLite 会话结构。
func ParseOpenCodeSchemaSQLite(dbPath, agent string, watermark int64) (events []apitypes.UsageEvent, newWatermark int64, err error) {
	agent = strings.ToLower(strings.TrimSpace(agent))
	if agent == "" {
		agent = "opencode"
	}
	db, err := openReadOnlySQLite(dbPath)
	if err != nil {
		return nil, watermark, err
	}
	defer db.Close()

	newWatermark = watermark
	if sqliteTableExists(db, "message") {
		ev, wm, qErr := queryOpenCodeMessageTable(db, agent, watermark)
		if qErr != nil {
			return nil, watermark, qErr
		}
		events = append(events, ev...)
		if wm > newWatermark {
			newWatermark = wm
		}
	}
	return events, newWatermark, nil
}

func queryOpenCodeMessageTable(db *sql.DB, agent string, watermark int64) ([]apitypes.UsageEvent, int64, error) {
	hasSession := sqliteTableExists(db, "session")
	hasDir := hasSession && sqliteColumnExists(db, "session", "directory")
	hasParent := hasSession && sqliteColumnExists(db, "session", "parent_id")
	hasTitle := hasSession && sqliteColumnExists(db, "session", "title")

	// 加载父会话映射链，确保多层子代理都能归并到根会话。
	parentChain := map[string]string{}
	if hasParent {
		if prows, perr := db.Query(`SELECT id, COALESCE(parent_id, '') FROM session WHERE parent_id IS NOT NULL AND parent_id != ''`); perr == nil {
			for prows.Next() {
				var id, pid string
				if prows.Scan(&id, &pid) == nil && id != "" && pid != "" {
					parentChain[id] = pid
				}
			}
			_ = prows.Close()
		}
	}
	resolveRootParent := func(sid, directParent string) string {
		cur := strings.TrimSpace(directParent)
		if cur == "" {
			cur = parentChain[sid]
		}
		if cur == "" || cur == sid {
			return ""
		}
		seen := map[string]struct{}{sid: {}, cur: {}}
		for depth := 0; depth < 8; depth++ {
			next := parentChain[cur]
			if next == "" {
				break
			}
			if _, loop := seen[next]; loop {
				break
			}
			seen[next] = struct{}{}
			cur = next
		}
		if cur == sid {
			return ""
		}
		return cur
	}

	dirExpr := "''"
	if hasDir {
		dirExpr = "COALESCE(s.directory, '')"
	}
	parentExpr := "''"
	if hasParent {
		parentExpr = "COALESCE(s.parent_id, '')"
	}
	titleExpr := "''"
	if hasTitle {
		titleExpr = "COALESCE(s.title, '')"
	}
	joinClause := ""
	if hasSession {
		joinClause = " LEFT JOIN session s ON s.id = m.session_id"
	}
	query := `SELECT m.id, m.session_id, m.time_created, m.time_updated, m.data, ` +
		dirExpr + `, ` + parentExpr + `, ` + titleExpr +
		` FROM message m` + joinClause + ` WHERE m.time_updated >= ? ORDER BY m.time_updated ASC`

	rows, err := db.Query(query, watermark)
	if err != nil {
		return nil, watermark, err
	}
	defer rows.Close()

	var events []apitypes.UsageEvent
	lastUserMsgBySession := map[string]string{}
	maxWM := watermark
	for rows.Next() {
		var id, sessionID, dataRaw, sessDir, sessParent, sessTitle string
		var timeCreated, timeUpdated int64
		if err := rows.Scan(&id, &sessionID, &timeCreated, &timeUpdated, &dataRaw, &sessDir, &sessParent, &sessTitle); err != nil {
			continue
		}
		if timeUpdated > maxWM {
			maxWM = timeUpdated
		}
		rootParent := resolveRootParent(sessionID, sessParent)
		if ev, userMsgID, ok := parseOpenCodeMessageJSON([]byte(dataRaw), agent, id, sessionID, timeCreated, sessDir, rootParent, sessTitle); ok {
			if userMsgID != "" {
				if lastUserMsgBySession[ev.SessionID] != userMsgID {
					ev.IsTurnStart = true
					lastUserMsgBySession[ev.SessionID] = userMsgID
				}
			}
			events = append(events, ev)
		}
	}
	return events, maxWM, rows.Err()
}

// ParseOpenCodeLegacyJSON 解析旧版 storage/message/*.json，使用与 SQLite 一致的 message.id 去重键。
func ParseOpenCodeLegacyJSON(path string) ([]apitypes.UsageEvent, error) {
	data, err := os.ReadFile(path)
	if err != nil {
		return nil, err
	}
	ev, _, ok := parseOpenCodeMessageJSON(data, "opencode", "", "", 0, "", "", "")
	if !ok {
		return nil, nil
	}
	return []apitypes.UsageEvent{ev}, nil
}

func parseOpenCodeMessageJSON(raw []byte, agent, rowID, rowSessionID string, rowCreatedMs int64, sessionDir, parentSessionID, sessionTitle string) (apitypes.UsageEvent, string, bool) {
	var rec map[string]interface{}
	if err := json.Unmarshal(raw, &rec); err != nil {
		return apitypes.UsageEvent{}, "", false
	}
	role := strField(rec, "role")
	if role != "" && role != "assistant" {
		return apitypes.UsageEvent{}, "", false
	}
	tokens := mapField(rec, "tokens")
	if tokens == nil {
		return apitypes.UsageEvent{}, "", false
	}
	in := int64Field(tokens, "input")
	out := int64Field(tokens, "output")
	reason := int64Field(tokens, "reasoning")
	var ch, cw int64
	if cache := mapField(tokens, "cache"); cache != nil {
		ch = int64Field(cache, "read")
		cw = int64Field(cache, "write")
	}
	if in < 0 {
		in = 0
	}
	if out < 0 {
		out = 0
	}
	if reason < 0 {
		reason = 0
	}
	if ch < 0 {
		ch = 0
	}
	if cw < 0 {
		cw = 0
	}
	if in == 0 && out == 0 && reason == 0 && ch == 0 && cw == 0 {
		return apitypes.UsageEvent{}, "", false
	}

	model := strField(rec, "modelID")
	if model == "" {
		if mObj := mapField(rec, "model"); mObj != nil {
			model = strField(mObj, "id")
		}
	}
	if model == "" {
		model = "unknown"
	}
	responseModel := firstNonEmptyStr(
		strField(rec, "responseModelID"),
		strField(rec, "response_model"),
		strField(rec, "responseModel"),
	)

	msgID := firstNonEmptyStr(strField(rec, "id"), rowID)
	sid := firstNonEmptyStr(strField(rec, "sessionID"), strField(rec, "session_id"), rowSessionID, "unknown")
	var at time.Time
	var durMs int64
	if tm := mapField(rec, "time"); tm != nil {
		at = parseTimeField(tm, "created")
		completedAt := parseTimeField(tm, "completed")
		if !at.IsZero() && !completedAt.IsZero() && completedAt.After(at) {
			d := completedAt.Sub(at).Milliseconds()
			if d > 0 && d <= 3600*1000 {
				durMs = d
			}
		}
	}
	if at.IsZero() && rowCreatedMs > 0 {
		if rowCreatedMs > 1e12 {
			at = time.UnixMilli(rowCreatedMs).UTC()
		} else {
			at = time.Unix(rowCreatedMs, 0).UTC()
		}
	}
	if at.IsZero() {
		at = time.Now().UTC()
	}
	if msgID == "" {
		msgID = sid + ":" + itoa(at.UnixMilli()) + ":" + itoa(in) + "+" + itoa(out)
	}

	cwd := ""
	if pObj := mapField(rec, "path"); pObj != nil {
		cwd = firstNonEmptyStr(strField(pObj, "cwd"), sessionDir, strField(pObj, "root"))
	} else {
		cwd = strings.TrimSpace(sessionDir)
	}
	if cwd == "/" {
		cwd = strings.TrimSpace(sessionDir)
	}

	parent := strings.TrimSpace(parentSessionID)
	if parent == sid {
		parent = ""
	}
	repCost := float64Field(rec, "cost")
	userMsgID := strings.TrimSpace(strField(rec, "parentID"))

	return apitypes.UsageEvent{
		DedupeKey:        agent + ":" + msgID,
		Agent:            agent,
		Model:            model,
		ResponseModel:    responseModel,
		SessionID:        sid,
		ParentSessionID:  parent,
		SessionTitle:     strings.TrimSpace(sessionTitle),
		Cwd:              cwd,
		OccurredAt:       at,
		InputTokens:      in,
		OutputTokens:     out,
		ReasoningTokens:  reason,
		CacheWriteTokens: cw,
		CacheHitTokens:   ch,
		ReportedCostUSD:  float64PtrIfPositive(repCost),
		DurationMs:       durMs,
	}, userMsgID, true
}
