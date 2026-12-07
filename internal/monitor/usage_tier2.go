package monitor

import (
	"bufio"
	"database/sql"
	"encoding/json"
	"io"
	"os"
	"path/filepath"
	"sort"
	"strconv"
	"strings"
	"time"

	"github.com/ynlea/agent-status/pkg/apitypes"
)

// ==================== Amp (Sourcegraph) ====================

// CollectAmpUsageFiles 收集 Amp 线程 JSON（T-*.json）。
func CollectAmpUsageFiles(roots []string) []string {
	var out []string
	seen := map[string]struct{}{}
	for _, root := range roots {
		if strings.TrimSpace(root) == "" {
			continue
		}
		_ = filepath.Walk(root, func(path string, fi os.FileInfo, err error) error {
			if err != nil || fi == nil || fi.IsDir() {
				return nil
			}
			name := fi.Name()
			if strings.HasPrefix(name, "T-") && strings.HasSuffix(strings.ToLower(name), ".json") {
				if _, dup := seen[path]; !dup {
					seen[path] = struct{}{}
					out = append(out, path)
				}
			}
			return nil
		})
	}
	return out
}

// ParseAmpThreadFile 解析 Amp 线程 JSON，对 usageLedger.events 与 messages[].usage 合并去重。
func ParseAmpThreadFile(path string) ([]apitypes.UsageEvent, error) {
	raw, err := os.ReadFile(path)
	if err != nil {
		return nil, err
	}
	var thread map[string]interface{}
	if err := json.Unmarshal(raw, &thread); err != nil {
		return nil, nil
	}
	info, _ := os.Stat(path)
	fileModAt := time.Now().UTC()
	if info != nil {
		fileModAt = info.ModTime().UTC()
	}

	threadID := firstNonEmptyStr(strField(thread, "id"), strings.TrimSuffix(filepath.Base(path), ".json"), "unknown")
	title := strings.TrimSpace(strField(thread, "title"))
	createdAt := parseTimeField(thread, "created")
	baseAt := createdAt
	if baseAt.IsZero() {
		baseAt = fileModAt
	}

	type ampRec struct {
		model       string
		at          time.Time
		hasExplicit bool
		msgID       int64
		toMsgID     int64
		in          int64
		out         int64
		cr          int64
		cw          int64
		credits     float64
	}

	var ledgerRecs []ampRec
	if ul := mapField(thread, "usageLedger"); ul != nil {
		if evs, ok := ul["events"].([]interface{}); ok {
			for _, item := range evs {
				m, ok := item.(map[string]interface{})
				if !ok {
					continue
				}
				model := strings.TrimSpace(strField(m, "model"))
				if model == "" {
					continue
				}
				tok := mapField(m, "tokens")
				in := maxZero(int64Field(tok, "input"))
				out := maxZero(int64Field(tok, "output"))
				cr := maxZero(int64Field(tok, "cacheReadInputTokens"))
				cw := maxZero(int64Field(tok, "cacheCreationInputTokens"))
				credits := float64Field(m, "credits")
				if in == 0 && out == 0 && cr == 0 && cw == 0 && credits <= 0 {
					continue
				}
				ts := parseTimeField(m, "timestamp")
				hasExp := !ts.IsZero()
				if !hasExp {
					ts = baseAt
				}
				ledgerRecs = append(ledgerRecs, ampRec{
					model:       model,
					at:          ts,
					hasExplicit: hasExp,
					toMsgID:     int64Field(m, "toMessageId"),
					in:          in,
					out:         out,
					cr:          cr,
					cw:          cw,
					credits:     credits,
				})
			}
		}
	}

	var msgRecs []ampRec
	if msgs, ok := thread["messages"].([]interface{}); ok {
		for _, item := range msgs {
			m, ok := item.(map[string]interface{})
			if !ok || strField(m, "role") != "assistant" {
				continue
			}
			u := mapField(m, "usage")
			if u == nil {
				continue
			}
			model := strings.TrimSpace(strField(u, "model"))
			if model == "" {
				continue
			}
			in := maxZero(int64Field(u, "inputTokens"))
			out := maxZero(int64Field(u, "outputTokens"))
			cr := maxZero(int64Field(u, "cacheReadInputTokens"))
			cw := maxZero(int64Field(u, "cacheCreationInputTokens"))
			credits := float64Field(u, "credits")
			if in == 0 && out == 0 && cr == 0 && cw == 0 && credits <= 0 {
				continue
			}
			mid := maxZero(int64Field(m, "messageId"))
			ts := parseTimeField(u, "timestamp")
			hasExp := !ts.IsZero()
			if !hasExp {
				ts = baseAt.Add(time.Duration(mid) * time.Second)
			}
			msgRecs = append(msgRecs, ampRec{
				model:       model,
				at:          ts,
				hasExplicit: hasExp,
				msgID:       mid,
				in:          in,
				out:         out,
				cr:          cr,
				cw:          cw,
				credits:     credits,
			})
		}
	}

	// 将 ledger 与 message 记录对齐合并，避免重复统计。
	var merged []ampRec
	if len(ledgerRecs) == 0 {
		merged = msgRecs
	} else {
		consumed := make([]bool, len(ledgerRecs))
		merged = append(merged, ledgerRecs...)
		var extra []ampRec
		for _, mr := range msgRecs {
			matchIdx := -1
			if mr.msgID > 0 {
				for i := range merged {
					if !consumed[i] && merged[i].toMsgID == mr.msgID {
						matchIdx = i
						break
					}
				}
			}
			if matchIdx < 0 {
				for i := range merged {
					if !consumed[i] && merged[i].model == mr.model &&
						merged[i].in == mr.in && merged[i].out == mr.out &&
						merged[i].cr == mr.cr && merged[i].cw == mr.cw {
						matchIdx = i
						break
					}
				}
			}
			if matchIdx >= 0 {
				consumed[matchIdx] = true
				if !merged[matchIdx].hasExplicit {
					merged[matchIdx].at = mr.at
					merged[matchIdx].hasExplicit = mr.hasExplicit
				}
				if merged[matchIdx].credits <= 0 && mr.credits > 0 {
					merged[matchIdx].credits = mr.credits
				}
				if merged[matchIdx].msgID == 0 {
					merged[matchIdx].msgID = mr.msgID
				}
			} else {
				extra = append(extra, mr)
			}
		}
		merged = append(merged, extra...)
	}
	sort.Slice(merged, func(i, j int) bool { return merged[i].at.Before(merged[j].at) })

	var events []apitypes.UsageEvent
	for idx, r := range merged {
		idPart := itoa(int64(idx))
		if r.msgID > 0 {
			idPart = "m" + itoa(r.msgID)
		} else if r.toMsgID > 0 {
			idPart = "tm" + itoa(r.toMsgID)
		}
		events = append(events, apitypes.UsageEvent{
			DedupeKey:        "amp:" + threadID + ":" + idPart + ":" + itoa(r.at.UnixMilli()),
			Agent:            "amp",
			Model:            r.model,
			SessionID:        threadID,
			SessionTitle:     title,
			OccurredAt:       r.at,
			InputTokens:      r.in,
			OutputTokens:     r.out,
			CacheWriteTokens: r.cw,
			CacheHitTokens:   r.cr,
			ReportedCostUSD:  float64PtrIfPositive(r.credits),
		})
	}
	return events, nil
}

// ==================== Factory Droid ====================

// CollectDroidUsageFiles 收集 Factory Droid 的 *.settings.json 会话用量文件。
func CollectDroidUsageFiles(roots []string) []string {
	var out []string
	seen := map[string]struct{}{}
	for _, root := range roots {
		if strings.TrimSpace(root) == "" {
			continue
		}
		_ = filepath.Walk(root, func(path string, fi os.FileInfo, err error) error {
			if err != nil || fi == nil || fi.IsDir() {
				return nil
			}
			if strings.HasSuffix(strings.ToLower(fi.Name()), ".settings.json") {
				if _, dup := seen[path]; !dup {
					seen[path] = struct{}{}
					out = append(out, path)
				}
			}
			return nil
		})
	}
	return out
}

func normalizeDroidModel(raw string) string {
	s := strings.TrimSpace(raw)
	s = strings.TrimPrefix(s, "custom:")
	var b strings.Builder
	inBracket := false
	for _, ch := range s {
		if ch == '[' {
			inBracket = true
			continue
		}
		if ch == ']' {
			inBracket = false
			continue
		}
		if !inBracket {
			b.WriteRune(ch)
		}
	}
	s = strings.TrimRight(strings.ToLower(strings.TrimSpace(b.String())), "-")
	s = strings.ReplaceAll(s, ".", "-")
	for strings.Contains(s, "--") {
		s = strings.ReplaceAll(s, "--", "-")
	}
	return s
}

// ParseDroidSettingsFile 读取 Droid *.settings.json 累计 tokenUsage，相对上次基线输出增量事件。
func ParseDroidSettingsFile(path string, baselines map[string]hermesBaseline) ([]apitypes.UsageEvent, map[string]hermesBaseline, error) {
	raw, err := os.ReadFile(path)
	if err != nil {
		return nil, nil, err
	}
	var doc map[string]interface{}
	if err := json.Unmarshal(raw, &doc); err != nil {
		return nil, nil, nil
	}
	tu := mapField(doc, "tokenUsage")
	if tu == nil {
		return nil, nil, nil
	}
	in := maxZero(int64Field(tu, "inputTokens"))
	out := maxZero(int64Field(tu, "outputTokens"))
	cw := maxZero(int64Field(tu, "cacheCreationTokens"))
	cr := maxZero(int64Field(tu, "cacheReadTokens"))
	re := maxZero(int64Field(tu, "thinkingTokens"))
	if in == 0 && out == 0 && cw == 0 && cr == 0 && re == 0 {
		return nil, nil, nil
	}

	rawModel := strings.TrimSpace(strField(doc, "model"))
	if rawModel == "" || strings.EqualFold(rawModel, "auto") {
		if rm := mapField(doc, "effectiveFactoryRouterModel"); rm != nil {
			if m := strings.TrimSpace(strField(rm, "modelId")); m != "" {
				rawModel = m
			}
		}
	}
	model := normalizeDroidModel(rawModel)
	if model == "" {
		model = "unknown"
	}

	sid := strings.TrimSuffix(filepath.Base(path), ".settings.json")
	if sid == "" {
		sid = "unknown"
	}
	baseKey := "droid|" + path
	prev := baselines[baseKey]
	if in < prev.Input || out < prev.Output || re < prev.Reasoning || cr < prev.CacheRead || cw < prev.CacheWrite {
		prev = hermesBaseline{}
	}
	dIn := in - prev.Input
	dOut := out - prev.Output
	dRe := re - prev.Reasoning
	dCR := cr - prev.CacheRead
	dCW := cw - prev.CacheWrite
	if dIn == 0 && dOut == 0 && dRe == 0 && dCR == 0 && dCW == 0 {
		return nil, nil, nil
	}

	at := time.Now().UTC()
	if info, statErr := os.Stat(path); statErr == nil {
		at = info.ModTime().UTC()
	}
	if lockAt := parseTimeField(doc, "providerLockTimestamp"); !lockAt.IsZero() && lockAt.After(at) {
		at = lockAt
	}

	ev := apitypes.UsageEvent{
		DedupeKey:        "droid:" + sid + ":" + itoa(in) + "+" + itoa(out) + "+" + itoa(re) + "+" + itoa(cr) + "+" + itoa(cw),
		Agent:            "droid",
		Model:            model,
		SessionID:        sid,
		OccurredAt:       at,
		InputTokens:      dIn,
		OutputTokens:     dOut,
		ReasoningTokens:  dRe,
		CacheWriteTokens: dCW,
		CacheHitTokens:   dCR,
	}
	updated := map[string]hermesBaseline{
		baseKey: {
			Input:      in,
			Output:     out,
			Reasoning:  re,
			CacheRead:  cr,
			CacheWrite: cw,
		},
	}
	return []apitypes.UsageEvent{ev}, updated, nil
}

// ==================== Goose ====================

// CollectGooseUsageDBs 收集 Goose 的 sessions.db 数据库路径。
func CollectGooseUsageDBs(roots []string) []string {
	var out []string
	seen := map[string]struct{}{}
	addFile := func(p string) {
		if st, err := os.Stat(p); err == nil && !st.IsDir() {
			if _, dup := seen[p]; !dup {
				seen[p] = struct{}{}
				out = append(out, p)
			}
		}
	}
	for _, root := range roots {
		if strings.TrimSpace(root) == "" {
			continue
		}
		st, err := os.Stat(root)
		if err != nil {
			continue
		}
		if !st.IsDir() {
			if strings.HasSuffix(strings.ToLower(st.Name()), ".db") {
				addFile(root)
			}
			continue
		}
		addFile(filepath.Join(root, "sessions.db"))
		addFile(filepath.Join(root, "sessions", "sessions.db"))
		addFile(filepath.Join(root, "data", "sessions", "sessions.db"))
	}
	return out
}

func parseGooseModelConfig(raw string) string {
	var m map[string]interface{}
	if json.Unmarshal([]byte(raw), &m) != nil {
		return ""
	}
	return strings.TrimSpace(strField(m, "model_name"))
}

// ParseGooseSQLite 只读解析 Goose sessions.db（支持 usage_ledger 逐条流水与 sessions 累计剩余差值）。
func ParseGooseSQLite(dbPath string, watermark int64, baselines map[string]hermesBaseline) (events []apitypes.UsageEvent, newWM int64, updated map[string]hermesBaseline, err error) {
	db, err := openReadOnlySQLite(dbPath)
	if err != nil {
		return nil, watermark, nil, err
	}
	defer db.Close()

	if !sqliteTableExists(db, "sessions") {
		return nil, watermark, nil, nil
	}

	newWM = watermark
	updated = map[string]hermesBaseline{}
	hasLedger := sqliteTableExists(db, "usage_ledger")
	type tokTriple struct{ in, out, tot int64 }
	ledgerAll := map[string]tokTriple{}
	ledgerDated := map[string]tokTriple{}

	if hasLedger {
		costSrcExpr := "''"
		if sqliteColumnExists(db, "usage_ledger", "cost_source") {
			costSrcExpr = "COALESCE(l.cost_source, '')"
		}
		q := `
SELECT l.id, l.session_id, COALESCE(l.created_timestamp, 0), COALESCE(l.model, ''),
       COALESCE(l.input_tokens, 0), COALESCE(l.output_tokens, 0), COALESCE(l.total_tokens, 0),
       COALESCE(s.model_config_json, ''), ` + costSrcExpr + `
FROM usage_ledger l
JOIN sessions s ON s.id = l.session_id
ORDER BY l.id ASC`
		if rows, qErr := db.Query(q); qErr == nil {
			for rows.Next() {
				var lid, tsSec, in, out, tot int64
				var sid, lmodel, mcfg, csrc string
				if rows.Scan(&lid, &sid, &tsSec, &lmodel, &in, &out, &tot, &mcfg, &csrc) != nil {
					continue
				}
				in, out, tot = maxZero(in), maxZero(out), maxZero(tot)
				a := ledgerAll[sid]
				a.in += in
				a.out += out
				a.tot += tot
				ledgerAll[sid] = a

				dated := tsSec > 0 && csrc != "carried_forward"
				if !dated {
					continue
				}
				model := firstNonEmptyStr(lmodel, parseGooseModelConfig(mcfg))
				if model == "" {
					continue
				}
				d := ledgerDated[sid]
				d.in += in
				d.out += out
				d.tot += tot
				ledgerDated[sid] = d

				if lid <= watermark {
					continue
				}
				if lid > newWM {
					newWM = lid
				}
				re := int64(0)
				if tot > in+out {
					re = tot - in - out
				}
				if in == 0 && out == 0 && re == 0 {
					continue
				}
				at := time.Unix(tsSec, 0).UTC()
				if tsSec > 1e12 {
					at = time.UnixMilli(tsSec).UTC()
				}
				events = append(events, apitypes.UsageEvent{
					DedupeKey:       "goose:ledger:" + sid + ":" + itoa(lid),
					Agent:           "goose",
					Model:           model,
					SessionID:       sid,
					OccurredAt:      at,
					InputTokens:     in,
					OutputTokens:    out,
					ReasoningTokens: re,
				})
			}
			_ = rows.Close()
		}
	}

	// 读取 sessions 表未覆盖的剩余累计值，相对基线求增量。
	if sqliteColumnExists(db, "sessions", "model_config_json") {
		accInExpr := "COALESCE(input_tokens, 0)"
		if sqliteColumnExists(db, "sessions", "accumulated_input_tokens") {
			accInExpr = "COALESCE(accumulated_input_tokens, input_tokens, 0)"
		}
		accOutExpr := "COALESCE(output_tokens, 0)"
		if sqliteColumnExists(db, "sessions", "accumulated_output_tokens") {
			accOutExpr = "COALESCE(accumulated_output_tokens, output_tokens, 0)"
		}
		accTotExpr := "COALESCE(total_tokens, 0)"
		if sqliteColumnExists(db, "sessions", "accumulated_total_tokens") {
			accTotExpr = "COALESCE(accumulated_total_tokens, total_tokens, 0)"
		}
		cwdExpr := "''"
		if sqliteColumnExists(db, "sessions", "working_dir") {
			cwdExpr = "COALESCE(working_dir, '')"
		}
		descExpr := "''"
		if sqliteColumnExists(db, "sessions", "description") {
			descExpr = "COALESCE(description, '')"
		}
		sq := `
SELECT id, COALESCE(model_config_json, ''), COALESCE(created_at, ''),
       ` + accInExpr + `, ` + accOutExpr + `, ` + accTotExpr + `, ` + cwdExpr + `, ` + descExpr + `
FROM sessions
WHERE model_config_json IS NOT NULL AND TRIM(model_config_json) != ''`
		if srows, qErr := db.Query(sq); qErr == nil {
			for srows.Next() {
				var sid, mcfg, createdAt, cwd, desc string
				var in, out, tot int64
				if srows.Scan(&sid, &mcfg, &createdAt, &in, &out, &tot, &cwd, &desc) != nil {
					continue
				}
				model := parseGooseModelConfig(mcfg)
				if model == "" {
					continue
				}
				in, out, tot = maxZero(in), maxZero(out), maxZero(tot)
				if hasLedger {
					all := ledgerAll[sid]
					dated := ledgerDated[sid]
					if all.in > in {
						in = all.in
					}
					if all.out > out {
						out = all.out
					}
					if all.tot > tot {
						tot = all.tot
					}
					in = maxZero(in - dated.in)
					out = maxZero(out - dated.out)
					tot = maxZero(tot - dated.tot)
				}
				re := int64(0)
				if tot > in+out {
					re = tot - in - out
				}
				if in == 0 && out == 0 && re == 0 {
					continue
				}
				baseKey := "goose|" + dbPath + "|" + sid
				prev := baselines[baseKey]
				if in < prev.Input || out < prev.Output || re < prev.Reasoning {
					prev = hermesBaseline{}
				}
				dIn, dOut, dRe := in-prev.Input, out-prev.Output, re-prev.Reasoning
				if dIn == 0 && dOut == 0 && dRe == 0 {
					continue
				}
				at := parseTimestampString(createdAt)
				if at.IsZero() {
					if t, perr := time.Parse("2006-01-02", strings.TrimSpace(createdAt)); perr == nil {
						at = t.UTC()
					}
				}
				if at.IsZero() {
					at = time.Now().UTC()
				}
				events = append(events, apitypes.UsageEvent{
					DedupeKey:       "goose:sess:" + sid + ":" + itoa(in) + "+" + itoa(out) + "+" + itoa(re),
					Agent:           "goose",
					Model:           model,
					SessionID:       sid,
					SessionTitle:    strings.TrimSpace(desc),
					Cwd:             strings.TrimSpace(cwd),
					OccurredAt:      at,
					InputTokens:     dIn,
					OutputTokens:    dOut,
					ReasoningTokens: dRe,
				})
				updated[baseKey] = hermesBaseline{Input: in, Output: out, Reasoning: re}
			}
			_ = srows.Close()
		}
	}
	return events, newWM, updated, nil
}

// ==================== Zed Agent ====================

// CollectZedUsageDBs 收集 Zed threads.db。
func CollectZedUsageDBs(roots []string) []string {
	var out []string
	seen := map[string]struct{}{}
	addFile := func(p string) {
		if st, err := os.Stat(p); err == nil && !st.IsDir() {
			if _, dup := seen[p]; !dup {
				seen[p] = struct{}{}
				out = append(out, p)
			}
		}
	}
	for _, root := range roots {
		if strings.TrimSpace(root) == "" {
			continue
		}
		st, err := os.Stat(root)
		if err != nil {
			continue
		}
		if !st.IsDir() {
			if strings.HasSuffix(strings.ToLower(st.Name()), ".db") {
				addFile(root)
			}
			continue
		}
		addFile(filepath.Join(root, "threads.db"))
		addFile(filepath.Join(root, "threads", "threads.db"))
	}
	return out
}

// ParseZedSQLite 只读解析 Zed threads.db（支持 zstd 与 json 载荷，跳过外部 ACP 导入线程）。
func ParseZedSQLite(dbPath string, baselines map[string]hermesBaseline) ([]apitypes.UsageEvent, map[string]hermesBaseline, error) {
	db, err := openReadOnlySQLite(dbPath)
	if err != nil {
		return nil, nil, err
	}
	defer db.Close()

	if !sqliteTableExists(db, "threads") {
		return nil, nil, nil
	}
	createdExpr := "''"
	if sqliteColumnExists(db, "threads", "created_at") {
		createdExpr = "COALESCE(created_at, '')"
	}
	foldersExpr := "''"
	if sqliteColumnExists(db, "threads", "folder_paths") {
		foldersExpr = "COALESCE(folder_paths, '')"
	}
	orderExpr := "''"
	if sqliteColumnExists(db, "threads", "folder_paths_order") {
		orderExpr = "COALESCE(folder_paths_order, '')"
	}
	parentExpr := "''"
	if sqliteColumnExists(db, "threads", "parent_id") {
		parentExpr = "COALESCE(parent_id, '')"
	}
	q := `SELECT id, COALESCE(updated_at, ''), ` + createdExpr + `, ` + foldersExpr + `, ` + orderExpr + `, ` + parentExpr + `, COALESCE(data_type, ''), data FROM threads`
	rows, err := db.Query(q)
	if err != nil {
		return nil, nil, err
	}
	defer rows.Close()

	var events []apitypes.UsageEvent
	updated := map[string]hermesBaseline{}
	for rows.Next() {
		var id, updatedAt, createdAt, folders, order, parentID, dataType string
		var blob []byte
		if rows.Scan(&id, &updatedAt, &createdAt, &folders, &order, &parentID, &dataType, &blob) != nil {
			continue
		}
		var payload []byte
		switch strings.ToLower(strings.TrimSpace(dataType)) {
		case "json":
			payload = blob
		case "zstd":
			dec, dErr := decompressZstdBytes(blob)
			if dErr != nil {
				continue
			}
			payload = dec
		default:
			continue
		}
		if len(payload) == 0 || len(payload) > 32*1024*1024 {
			continue
		}
		var thread map[string]interface{}
		if json.Unmarshal(payload, &thread) != nil {
			continue
		}
		if imported, _ := thread["imported"].(bool); imported {
			continue
		}
		modelObj := mapField(thread, "model")
		model := strings.TrimSpace(strField(modelObj, "model"))
		if model == "" {
			continue
		}
		provider := strings.ToLower(strings.TrimSpace(strField(modelObj, "provider")))
		preferCum := provider == "openai-subscribed"
		in, out, cw, cr := extractZedThreadTokens(thread, preferCum)
		if in == 0 && out == 0 && cw == 0 && cr == 0 {
			continue
		}

		baseKey := "zed|" + dbPath + "|" + id
		prev := baselines[baseKey]
		if in < prev.Input || out < prev.Output || cw < prev.CacheWrite || cr < prev.CacheRead {
			prev = hermesBaseline{}
		}
		dIn, dOut, dCW, dCR := in-prev.Input, out-prev.Output, cw-prev.CacheWrite, cr-prev.CacheRead
		if dIn == 0 && dOut == 0 && dCW == 0 && dCR == 0 {
			continue
		}
		at := parseTimestampString(createdAt)
		if at.IsZero() {
			at = parseTimestampString(updatedAt)
		}
		if at.IsZero() {
			at = parseTimeField(thread, "updated_at")
		}
		if at.IsZero() {
			at = time.Now().UTC()
		}
		parent := strings.TrimSpace(parentID)
		if parent == id {
			parent = ""
		}
		events = append(events, apitypes.UsageEvent{
			DedupeKey:        "zed:" + id + ":" + itoa(in) + "+" + itoa(out) + "+" + itoa(cw) + "+" + itoa(cr),
			Agent:            "zed",
			Model:            model,
			SessionID:        id,
			ParentSessionID:  parent,
			SessionTitle:     strings.TrimSpace(strField(thread, "title")),
			Cwd:              zedPrimaryFolder(folders, order),
			OccurredAt:       at,
			InputTokens:      dIn,
			OutputTokens:     dOut,
			CacheWriteTokens: dCW,
			CacheHitTokens:   dCR,
		})
		updated[baseKey] = hermesBaseline{Input: in, Output: out, CacheWrite: cw, CacheRead: cr}
	}
	return events, updated, rows.Err()
}

func extractZedThreadTokens(thread map[string]interface{}, preferCum bool) (in, out, cw, cr int64) {
	readOne := func(m map[string]interface{}) (int64, int64, int64, int64) {
		if m == nil {
			return 0, 0, 0, 0
		}
		return maxZero(int64Field(m, "input_tokens")),
			maxZero(int64Field(m, "output_tokens")),
			maxZero(int64Field(m, "cache_creation_input_tokens")),
			maxZero(int64Field(m, "cache_read_input_tokens"))
	}
	cIn, cOut, cCW, cCR := readOne(mapField(thread, "cumulative_token_usage"))
	hasCum := cIn+cOut+cCW+cCR > 0
	if preferCum && hasCum {
		return cIn, cOut, cCW, cCR
	}
	var rIn, rOut, rCW, rCR int64
	switch raw := thread["request_token_usage"].(type) {
	case map[string]interface{}:
		for _, v := range raw {
			if m, ok := v.(map[string]interface{}); ok {
				a, b, c, d := readOne(m)
				rIn += a
				rOut += b
				rCW += c
				rCR += d
			}
		}
	case []interface{}:
		for _, v := range raw {
			if m, ok := v.(map[string]interface{}); ok {
				a, b, c, d := readOne(m)
				rIn += a
				rOut += b
				rCW += c
				rCR += d
			}
		}
	}
	if rIn+rOut+rCW+rCR > 0 {
		return rIn, rOut, rCW, rCR
	}
	if hasCum {
		return cIn, cOut, cCW, cCR
	}
	return 0, 0, 0, 0
}

func zedPrimaryFolder(folders, order string) string {
	var paths []string
	for _, line := range strings.Split(folders, "\n") {
		if s := strings.TrimSpace(line); s != "" {
			paths = append(paths, s)
		}
	}
	if len(paths) == 0 {
		return ""
	}
	bestIdx := 0
	bestOrd := int(^uint(0) >> 1)
	if strings.TrimSpace(order) != "" {
		for idx, tok := range strings.Split(order, ",") {
			if idx >= len(paths) {
				break
			}
			if n, err := strconv.Atoi(strings.TrimSpace(tok)); err == nil && n < bestOrd {
				bestOrd = n
				bestIdx = idx
			}
		}
	}
	return paths[bestIdx]
}

// ==================== Kiro ====================

const kiroCreditToUSD = 0.04

// CollectKiroUsageFiles 收集 Kiro CLI 会话 JSON（sessions/cli/*.json）与 SQLite（data.sqlite3）。
func CollectKiroUsageFiles(roots []string) (cliJSONs, dbs []string) {
	seenJ := map[string]struct{}{}
	seenDB := map[string]struct{}{}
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
			if strings.HasSuffix(low, ".sqlite3") || strings.HasSuffix(low, ".db") {
				if _, dup := seenDB[root]; !dup {
					seenDB[root] = struct{}{}
					dbs = append(dbs, root)
				}
			} else if strings.HasSuffix(low, ".json") {
				if _, dup := seenJ[root]; !dup {
					seenJ[root] = struct{}{}
					cliJSONs = append(cliJSONs, root)
				}
			}
			continue
		}
		dbPath := filepath.Join(root, "data.sqlite3")
		if st, err := os.Stat(dbPath); err == nil && !st.IsDir() {
			if _, dup := seenDB[dbPath]; !dup {
				seenDB[dbPath] = struct{}{}
				dbs = append(dbs, dbPath)
			}
		}
		cliDir := root
		if st, err := os.Stat(filepath.Join(root, "sessions", "cli")); err == nil && st.IsDir() {
			cliDir = filepath.Join(root, "sessions", "cli")
		}
		_ = filepath.Walk(cliDir, func(path string, fi os.FileInfo, walkErr error) error {
			if walkErr != nil || fi == nil || fi.IsDir() {
				return nil
			}
			low := strings.ToLower(fi.Name())
			if strings.HasSuffix(low, ".json") {
				if _, dup := seenJ[path]; !dup {
					seenJ[path] = struct{}{}
					cliJSONs = append(cliJSONs, path)
				}
			} else if low == "data.sqlite3" {
				if _, dup := seenDB[path]; !dup {
					seenDB[path] = struct{}{}
					dbs = append(dbs, path)
				}
			}
			return nil
		})
	}
	return cliJSONs, dbs
}

// ParseKiroCLISessionJSON 解析 ~/.kiro/sessions/cli/*.json 的逐轮元数据与 credit 计费。
func ParseKiroCLISessionJSON(path string) ([]apitypes.UsageEvent, error) {
	raw, err := os.ReadFile(path)
	if err != nil {
		return nil, err
	}
	var hdr map[string]interface{}
	if err := json.Unmarshal(raw, &hdr); err != nil {
		return nil, nil
	}
	state := mapField(hdr, "session_state")
	if state == nil {
		return nil, nil
	}
	conv := mapField(state, "conversation_metadata")
	turnsRaw, _ := conv["user_turn_metadatas"].([]interface{})
	if len(turnsRaw) == 0 {
		return nil, nil
	}

	info, _ := os.Stat(path)
	fallbackAt := time.Now().UTC()
	if info != nil {
		fallbackAt = info.ModTime().UTC()
	}

	sid := firstNonEmptyStr(strField(hdr, "session_id"), strings.TrimSuffix(filepath.Base(path), ".json"), "unknown")
	cwd := strings.TrimSpace(strField(hdr, "cwd"))
	model := "auto"
	ctxWindow := int64(200000)
	if rts := mapField(state, "rts_model_state"); rts != nil {
		if mi := mapField(rts, "model_info"); mi != nil {
			if m := strings.TrimSpace(strField(mi, "model_id")); m != "" {
				model = m
			}
			if cw := int64Field(mi, "context_window_tokens"); cw > 0 {
				ctxWindow = cw
			}
		}
	}

	var events []apitypes.UsageEvent
	for idx, rawTurn := range turnsRaw {
		turn, ok := rawTurn.(map[string]interface{})
		if !ok {
			continue
		}
		in := maxZero(int64Field(turn, "input_token_count"))
		out := maxZero(int64Field(turn, "output_token_count"))
		cr := maxZero(int64Field(turn, "cache_read_input_token_count"))
		cw := maxZero(int64Field(turn, "cache_write_input_token_count"))
		if in == 0 {
			if promptLen := maxZero(int64Field(turn, "user_prompt_length")); promptLen > 0 {
				in = (promptLen + 3) / 4
			}
		}
		if out == 0 {
			if respLen := maxZero(int64Field(turn, "assistant_response_length")); respLen > 0 {
				out = (respLen + 3) / 4
			}
		}
		if cr == 0 {
			if pct := float64Field(turn, "context_usage_percentage"); pct > 0 {
				totCtx := int64(float64(ctxWindow) * pct / 100.0)
				if totCtx > in {
					cr = totCtx - in
				}
			}
		}
		var credits float64
		if mu, ok := turn["metering_usage"].([]interface{}); ok {
			for _, item := range mu {
				mm, ok := item.(map[string]interface{})
				if ok && strField(mm, "unit") == "credit" {
					if v := float64Field(mm, "value"); v > 0 {
						credits += v
					}
				}
			}
		}
		if in == 0 && out == 0 && cr == 0 && cw == 0 && credits <= 0 {
			continue
		}
		startAt := parseTimeField(turn, "prompt_timestamp")
		if startAt.IsZero() {
			startAt = parseTimeField(turn, "prompt_timestamp_ms")
		}
		if startAt.IsZero() {
			startAt = parseTimeField(turn, "start_timestamp")
		}
		at := parseTimeField(turn, "end_timestamp")
		if at.IsZero() {
			at = parseTimeField(turn, "end_timestamp_ms")
		}
		if at.IsZero() {
			at = fallbackAt
		}
		var durMs int64
		if !startAt.IsZero() && !at.IsZero() && at.After(startAt) {
			if d := at.Sub(startAt).Milliseconds(); d > 0 && d <= 3600*1000 {
				durMs = d
			}
		}
		events = append(events, apitypes.UsageEvent{
			DedupeKey:        "kiro:cli:" + sid + ":" + itoa(int64(idx)),
			Agent:            "kiro",
			Model:            model,
			SessionID:        sid,
			Cwd:              cwd,
			OccurredAt:       at,
			InputTokens:      in,
			OutputTokens:     out,
			CacheWriteTokens: cw,
			CacheHitTokens:   cr,
			ReportedCostUSD:  float64PtrIfPositive(credits * kiroCreditToUSD),
			DurationMs:       durMs,
			IsTurnStart:      true,
		})
	}
	return events, nil
}

// ParseKiroSQLite 只读解析 kiro-cli data.sqlite3（conversations_v2 表）。
func ParseKiroSQLite(dbPath string) ([]apitypes.UsageEvent, error) {
	db, err := openReadOnlySQLite(dbPath)
	if err != nil {
		return nil, err
	}
	defer db.Close()

	if !sqliteTableExists(db, "conversations_v2") {
		return nil, nil
	}
	rows, err := db.Query(`SELECT key, conversation_id, value FROM conversations_v2`)
	if err != nil {
		return nil, err
	}
	defer rows.Close()

	var events []apitypes.UsageEvent
	for rows.Next() {
		var key, convID, valRaw string
		if rows.Scan(&key, &convID, &valRaw) != nil {
			continue
		}
		var doc map[string]interface{}
		if json.Unmarshal([]byte(valRaw), &doc) != nil {
			continue
		}
		history, _ := doc["history"].([]interface{})
		if len(history) == 0 {
			continue
		}
		sid := firstNonEmptyStr(convID, key, "unknown")
		cwd := strings.TrimSpace(key)
		if !strings.HasPrefix(cwd, "/") && !(len(cwd) >= 2 && cwd[1] == ':') {
			cwd = ""
		}
		for idx, item := range history {
			entry, ok := item.(map[string]interface{})
			if !ok {
				continue
			}
			rm := mapField(entry, "request_metadata")
			if rm == nil {
				continue
			}
			in := maxZero(firstInt64Field(rm, "input_token_count", "inputTokens"))
			out := maxZero(firstInt64Field(rm, "output_token_count", "outputTokens"))
			cr := maxZero(firstInt64Field(rm, "cache_read_input_token_count", "cacheReadTokens"))
			cw := maxZero(firstInt64Field(rm, "cache_write_input_token_count", "cacheWriteTokens"))
			var credits float64
			if ui := mapField(rm, "usage_info"); ui != nil {
				credits = float64Field(ui, "credits")
			}
			if in == 0 && out == 0 && cr == 0 && cw == 0 && credits <= 0 {
				continue
			}
			model := firstNonEmptyStr(strField(rm, "model_id"), strField(rm, "model"), "auto")
			startAt := parseTimeField(rm, "request_start_timestamp_ms")
			endAt := parseTimeField(rm, "stream_end_timestamp_ms")
			at := startAt
			if at.IsZero() {
				at = endAt
			}
			if at.IsZero() {
				at = time.Now().UTC()
			}
			var durMs, ttftMs, streamMs int64
			if !startAt.IsZero() && !endAt.IsZero() && endAt.After(startAt) {
				if d := endAt.Sub(startAt).Milliseconds(); d > 0 && d <= 3600*1000 {
					durMs = d
				}
			}
			// Kiro request_metadata.time_to_first_chunk 支持 Rust Duration 对象 {secs, nanos} 或毫秒数值。
			if ttfc := mapField(rm, "time_to_first_chunk"); ttfc != nil {
				secs := maxZero(int64Field(ttfc, "secs"))
				nanos := maxZero(int64Field(ttfc, "nanos"))
				if v := secs*1000 + nanos/1_000_000; v > 0 && v <= 3600*1000 {
					ttftMs = v
				}
			} else if v := maxZero(firstInt64Field(rm, "time_to_first_chunk", "time_to_first_chunk_ms", "ttft_ms")); v > 0 && v <= 3600*1000 {
				ttftMs = v
			}
			if durMs > 0 && ttftMs > 0 && durMs > ttftMs {
				streamMs = durMs - ttftMs
			}
			events = append(events, apitypes.UsageEvent{
				DedupeKey:        "kiro:db:" + sid + ":" + itoa(int64(idx)),
				Agent:            "kiro",
				Model:            model,
				SessionID:        sid,
				Cwd:              cwd,
				OccurredAt:       at,
				InputTokens:      in,
				OutputTokens:     out,
				CacheWriteTokens: cw,
				CacheHitTokens:   cr,
				ReportedCostUSD:  float64PtrIfPositive(credits * kiroCreditToUSD),
				DurationMs:       durMs,
				TTFTMs:           ttftMs,
				StreamingMs:      streamMs,
				IsTurnStart:      true,
			})
		}
	}
	return events, rows.Err()
}

// ==================== Grok Build ====================

// CollectGrokUsageFiles 收集 Grok Build 的 sessions/*/*/updates.jsonl 与 logs/unified.jsonl。
func CollectGrokUsageFiles(roots []string) (updateFiles, unifiedFiles []string) {
	seenUp := map[string]struct{}{}
	seenUn := map[string]struct{}{}
	for _, root := range roots {
		if strings.TrimSpace(root) == "" {
			continue
		}
		info, err := os.Stat(root)
		if err != nil {
			continue
		}
		if !info.IsDir() {
			if info.Name() == "updates.jsonl" {
				if _, dup := seenUp[root]; !dup {
					seenUp[root] = struct{}{}
					updateFiles = append(updateFiles, root)
				}
			} else if info.Name() == "unified.jsonl" {
				if _, dup := seenUn[root]; !dup {
					seenUn[root] = struct{}{}
					unifiedFiles = append(unifiedFiles, root)
				}
			}
			continue
		}
		uniPath := filepath.Join(root, "logs", "unified.jsonl")
		if st, err := os.Stat(uniPath); err == nil && !st.IsDir() {
			if _, dup := seenUn[uniPath]; !dup {
				seenUn[uniPath] = struct{}{}
				unifiedFiles = append(unifiedFiles, uniPath)
			}
		}
		sessRoot := root
		if st, err := os.Stat(filepath.Join(root, "sessions")); err == nil && st.IsDir() {
			sessRoot = filepath.Join(root, "sessions")
		}
		_ = filepath.Walk(sessRoot, func(path string, fi os.FileInfo, walkErr error) error {
			if walkErr != nil || fi == nil || fi.IsDir() {
				return nil
			}
			if fi.Name() == "updates.jsonl" {
				if _, dup := seenUp[path]; !dup {
					seenUp[path] = struct{}{}
					updateFiles = append(updateFiles, path)
				}
			}
			return nil
		})
	}
	return updateFiles, unifiedFiles
}

// ParseGrokUpdatesFile 解析 Grok Build 会话的 updates.jsonl（优先 turn_completed 精细 usage，否则按 totalTokens 差值回退）。
func ParseGrokUpdatesFile(path string) ([]apitypes.UsageEvent, error) {
	f, err := os.Open(path)
	if err != nil {
		return nil, err
	}
	defer f.Close()
	info, _ := f.Stat()
	fallbackAt := time.Now().UTC()
	if info != nil {
		fallbackAt = info.ModTime().UTC()
	}

	sessDir := filepath.Dir(path)
	sid := filepath.Base(sessDir)
	if sid == "" || sid == "." {
		sid = "unknown"
	}
	cwd := ""
	currentModel := "grok-unknown"
	// 尝试从同目录 summary.json 获取会话模型与工作目录。
	if sRaw, err := os.ReadFile(filepath.Join(sessDir, "summary.json")); err == nil {
		var sum map[string]interface{}
		if json.Unmarshal(sRaw, &sum) == nil {
			if m := firstNonEmptyStr(strField(sum, "model"), strField(sum, "modelId")); m != "" {
				currentModel = m
			}
			if c := firstNonEmptyStr(strField(sum, "cwd"), strField(sum, "workspace")); c != "" {
				cwd = c
			}
		}
	}

	var usageEvents []apitypes.UsageEvent
	var fallbackEvents []apitypes.UsageEvent
	var lastTotal int64
	hasLastTotal := false
	turnIdx := 0
	usageIdx := 0

	r := bufio.NewReader(f)
	for {
		line, readErr := r.ReadString('\n')
		trim := strings.TrimSpace(line)
		if trim != "" {
			var rec map[string]interface{}
			if json.Unmarshal([]byte(trim), &rec) == nil {
				params := mapField(rec, "params")
				update := mapField(params, "update")
				if m := firstNonEmptyStr(strField(update, "model"), strField(update, "modelId"), strField(rec, "model")); m != "" {
					currentModel = m
				}
				at := parseTimeField(rec, "timestamp")
				if at.IsZero() {
					at = parseTimeField(update, "timestamp")
				}
				if at.IsZero() {
					at = fallbackAt
				}
				if update != nil && strField(update, "sessionUpdate") == "turn_completed" {
					if u := mapField(update, "usage"); u != nil {
						rawIn := maxZero(firstInt64Field(u, "inputTokens", "input_tokens", "promptTokens"))
						rawOut := maxZero(firstInt64Field(u, "outputTokens", "output_tokens", "completionTokens"))
						cr := maxZero(firstInt64Field(u, "cachedReadTokens", "cacheReadTokens", "cache_read_input_tokens"))
						cw := maxZero(firstInt64Field(u, "cachedWriteTokens", "cacheWriteTokens", "cacheCreationTokens", "cache_creation_input_tokens"))
						rawRe := maxZero(firstInt64Field(u, "reasoningTokens", "thoughtTokens", "thinkingTokens"))
						in := normalizeUncachedInput(rawIn, cr, 0, true)
						out, re := normalizeDisjointOutput(rawOut, rawRe, true)
						var repCost float64
						untrustworthy, _ := u["costIsPartial"].(bool)
						incomplete, _ := u["usageIsIncomplete"].(bool)
						if !untrustworthy && !incomplete {
							if ticks := firstInt64Field(u, "costUsdTicks", "cost_usd_ticks", "costInUsdTicks"); ticks > 0 {
								repCost = float64(ticks) * 1e-10
							}
						}
						if in > 0 || out > 0 || cr > 0 || cw > 0 || re > 0 {
							pid := firstNonEmptyStr(strField(update, "promptId"), strField(update, "prompt_id"), "u"+itoa(int64(usageIdx)))
							usageEvents = append(usageEvents, apitypes.UsageEvent{
								DedupeKey:        "grok:" + sid + ":prompt:" + pid,
								Agent:            "grok",
								Model:            currentModel,
								SessionID:        sid,
								Cwd:              cwd,
								OccurredAt:       at,
								InputTokens:      in,
								OutputTokens:     out,
								ReasoningTokens:  re,
								CacheWriteTokens: cw,
								CacheHitTokens:   cr,
								ReportedCostUSD:  float64PtrIfPositive(repCost),
								IsTurnStart:      true,
							})
							usageIdx++
						}
					}
				}
				// 回退：跟踪累计 totalTokens 增量。
				tot := firstInt64Field(update, "totalTokens", "total_tokens")
				if tot == 0 {
					tot = firstInt64Field(rec, "totalTokens", "total_tokens")
				}
				if tot > 0 {
					if !hasLastTotal {
						fallbackEvents = append(fallbackEvents, apitypes.UsageEvent{
							DedupeKey:   "grok:" + sid + ":tot:" + itoa(int64(turnIdx)),
							Agent:       "grok",
							Model:       currentModel,
							SessionID:   sid,
							Cwd:         cwd,
							OccurredAt:  at,
							InputTokens: tot,
							IsTurnStart: true,
						})
						turnIdx++
						lastTotal = tot
						hasLastTotal = true
					} else if tot > lastTotal {
						delta := tot - lastTotal
						fallbackEvents = append(fallbackEvents, apitypes.UsageEvent{
							DedupeKey:   "grok:" + sid + ":tot:" + itoa(int64(turnIdx)),
							Agent:       "grok",
							Model:       currentModel,
							SessionID:   sid,
							Cwd:         cwd,
							OccurredAt:  at,
							InputTokens: delta,
							IsTurnStart: true,
						})
						turnIdx++
						lastTotal = tot
					}
				}
			}
		}
		if readErr == io.EOF {
			break
		}
		if readErr != nil {
			break
		}
	}
	if len(usageEvents) > 0 {
		return usageEvents, nil
	}
	return fallbackEvents, nil
}

// ParseGrokUnifiedLogFile 按字节偏移增量解析 ~/.grok/logs/unified.jsonl（shell.turn.inference_done）。
func ParseGrokUnifiedLogFile(path string, fromOffset int64, startModel string) ([]apitypes.UsageEvent, int64, string, error) {
	f, err := os.Open(path)
	if err != nil {
		return nil, fromOffset, startModel, err
	}
	defer f.Close()
	info, err := f.Stat()
	if err != nil {
		return nil, fromOffset, startModel, err
	}
	if fromOffset > info.Size() {
		fromOffset = 0
		startModel = ""
	}
	if fromOffset > 0 {
		if _, err := f.Seek(fromOffset, io.SeekStart); err != nil {
			return nil, fromOffset, startModel, err
		}
	}
	lastModel := startModel
	if lastModel == "" {
		lastModel = "grok-unknown"
	}
	var events []apitypes.UsageEvent
	seen := map[string]struct{}{}
	r := bufio.NewReader(f)
	pos := fromOffset
	for {
		lineStart := pos
		line, readErr := r.ReadString('\n')
		if len(line) > 0 {
			pos += int64(len(line))
			trim := strings.TrimSpace(line)
			if trim != "" && (strings.Contains(trim, "inference_done") || strings.Contains(trim, "model")) {
				var rec map[string]interface{}
				if json.Unmarshal([]byte(trim), &rec) == nil {
					msg := strField(rec, "msg")
					ctx := mapField(rec, "ctx")
					if msg == "model changed" || msg == "model catalog: notifying clients" || msg == "backend_search: model switch" {
						if m := firstNonEmptyStr(strField(ctx, "new_model"), strField(ctx, "model"), strField(ctx, "current_model_id")); m != "" {
							lastModel = m
						}
					} else if msg == "shell.turn.inference_done" && ctx != nil {
						sid := firstNonEmptyStr(strField(rec, "sid"), "unknown")
						promptTok := maxZero(int64Field(ctx, "prompt_tokens"))
						compTok := maxZero(int64Field(ctx, "completion_tokens"))
						cr := maxZero(int64Field(ctx, "cached_prompt_tokens"))
						rawRe := maxZero(int64Field(ctx, "reasoning_tokens"))
						in := normalizeUncachedInput(promptTok, cr, 0, true)
						out, re := normalizeDisjointOutput(compTok, rawRe, true)
						if in > 0 || out > 0 || cr > 0 || re > 0 {
							at := parseTimeField(rec, "ts")
							if at.IsZero() {
								at = info.ModTime().UTC()
							}
							evID := firstNonEmptyStr(strField(rec, "event_id"), strField(rec, "id"), strField(ctx, "event_id"), "off:"+itoa(lineStart))
							dk := "grok-unified:" + sid + ":" + evID
							if _, dup := seen[dk]; !dup {
								seen[dk] = struct{}{}
								durMs := maxZero(int64Field(ctx, "model_elapsed_ms"))
								loopIdx := int64Field(ctx, "loop_index")
								events = append(events, apitypes.UsageEvent{
									DedupeKey:       dk,
									Agent:           "grok",
									Model:           firstNonEmptyStr(strField(ctx, "model"), lastModel, "grok-unknown"),
									SessionID:       sid,
									OccurredAt:      at,
									InputTokens:     in,
									OutputTokens:    out,
									ReasoningTokens: re,
									CacheHitTokens:  cr,
									DurationMs:      durMs,
									IsTurnStart:     loopIdx <= 1,
								})
							}
						}
					}
				}
			}
		}
		if readErr == io.EOF {
			if !strings.HasSuffix(line, "\n") && len(line) > 0 {
				pos -= int64(len(line))
			}
			break
		}
		if readErr != nil {
			return events, pos, lastModel, readErr
		}
	}
	return events, pos, lastModel, nil
}

// ==================== ZCode (Z.ai) ====================

// CollectZCodeUsageFiles 收集 ZCode SQLite（cli/db/db.sqlite）与项目 JSONL。
func CollectZCodeUsageFiles(roots []string) (dbs, jsonls []string) {
	seenDB := map[string]struct{}{}
	seenJ := map[string]struct{}{}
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
			} else if strings.HasSuffix(low, ".jsonl") {
				if _, dup := seenJ[root]; !dup {
					seenJ[root] = struct{}{}
					jsonls = append(jsonls, root)
				}
			}
			continue
		}
		dbCand := filepath.Join(root, "cli", "db", "db.sqlite")
		if st, err := os.Stat(dbCand); err == nil && !st.IsDir() {
			if _, dup := seenDB[dbCand]; !dup {
				seenDB[dbCand] = struct{}{}
				dbs = append(dbs, dbCand)
			}
		}
		projDir := filepath.Join(root, "projects")
		if st, err := os.Stat(projDir); err == nil && st.IsDir() {
			for _, p := range collectJSONLFilesUnder([]string{projDir}) {
				if _, dup := seenJ[p]; !dup {
					seenJ[p] = struct{}{}
					jsonls = append(jsonls, p)
				}
			}
		}
	}
	return dbs, jsonls
}

// unused sql guard
var _ = sql.ErrNoRows
