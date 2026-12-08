package monitor

import (
	"bufio"
	"database/sql"
	"encoding/json"
	"io"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"time"

	"github.com/ynlea/agent-status/pkg/apitypes"
)

// CollectCopilotUsageFiles 收集 Copilot CLI 的 session-state、session-store.db 与 OTEL 导出文件。
func CollectCopilotUsageFiles(roots []string) (stateFiles, storeDBs, otelFiles []string) {
	seenState := map[string]struct{}{}
	seenDB := map[string]struct{}{}
	seenOTEL := map[string]struct{}{}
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
				if _, dup := seenDB[root]; !dup {
					seenDB[root] = struct{}{}
					storeDBs = append(storeDBs, root)
				}
			}
			continue
		}
		dbPath := filepath.Join(root, "session-store.db")
		if st, err := os.Stat(dbPath); err == nil && !st.IsDir() {
			if _, dup := seenDB[dbPath]; !dup {
				seenDB[dbPath] = struct{}{}
				storeDBs = append(storeDBs, dbPath)
			}
		}
		stateDir := filepath.Join(root, "session-state")
		if st, err := os.Stat(stateDir); err == nil && st.IsDir() {
			_ = filepath.Walk(stateDir, func(path string, fi os.FileInfo, err error) error {
				if err != nil || fi == nil || fi.IsDir() {
					return nil
				}
				if strings.EqualFold(fi.Name(), "events.jsonl") {
					if _, dup := seenState[path]; !dup {
						seenState[path] = struct{}{}
						stateFiles = append(stateFiles, path)
					}
				}
				return nil
			})
		}
		otelDir := filepath.Join(root, "otel")
		if st, err := os.Stat(otelDir); err == nil && st.IsDir() {
			_ = filepath.Walk(otelDir, func(path string, fi os.FileInfo, err error) error {
				if err != nil || fi == nil || fi.IsDir() {
					return nil
				}
				if strings.HasSuffix(strings.ToLower(fi.Name()), ".jsonl") {
					if _, dup := seenOTEL[path]; !dup {
						seenOTEL[path] = struct{}{}
						otelFiles = append(otelFiles, path)
					}
				}
				return nil
			})
		}
	}
	return stateFiles, storeDBs, otelFiles
}

// copilotTurnIndex 记录 session-state 已采集的 (sessionID -> 排序毫秒时间戳列表)，
// 避免同一轮调用在 session-store.db 中重复统计。
type copilotTurnIndex struct {
	bySession map[string][]int64
	dirty     bool
}

func newCopilotTurnIndex() *copilotTurnIndex {
	return &copilotTurnIndex{bySession: map[string][]int64{}}
}

func (idx *copilotTurnIndex) add(sid string, tsMs int64) {
	if idx == nil || sid == "" || tsMs <= 0 {
		return
	}
	idx.bySession[sid] = append(idx.bySession[sid], tsMs)
	idx.dirty = true
}

func (idx *copilotTurnIndex) finalize() {
	if idx == nil || !idx.dirty {
		return
	}
	for sid, list := range idx.bySession {
		sort.Slice(list, func(i, j int) bool { return list[i] < list[j] })
		idx.bySession[sid] = list
	}
	idx.dirty = false
}

func (idx *copilotTurnIndex) overlaps(sid string, tsMs int64) bool {
	if idx == nil || sid == "" || tsMs <= 0 {
		return false
	}
	if idx.dirty {
		idx.finalize()
	}
	list := idx.bySession[sid]
	if len(list) == 0 {
		return false
	}
	const jitterMs = int64(20)
	pos := sort.Search(len(list), func(i int) bool { return list[i] >= tsMs-jitterMs })
	if pos < len(list) {
		diff := list[pos] - tsMs
		if diff < 0 {
			diff = -diff
		}
		return diff <= jitterMs
	}
	return false
}

const copilotNanoAIUPerUSD = 1e11

// ParseCopilotSessionStateFile 解析 ~/.copilot/session-state/<sid>/events.jsonl。
// 优先采用逐次 session.usage_record，缺失时回退到 session.shutdown 累计差值。
func ParseCopilotSessionStateFile(path string) ([]apitypes.UsageEvent, error) {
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

	sid := filepath.Base(filepath.Dir(path))
	if sid == "" || sid == "." {
		sid = "unknown"
	}
	cwd := ""
	currentModel := ""
	expectTurnStart := true

	type shutdownSnap struct {
		ts    time.Time
		model string
		in    int64
		out   int64
		cr    int64
		cw    int64
		re    int64
	}
	var usageEvents []apitypes.UsageEvent
	var shutdowns []shutdownSnap

	r := bufio.NewReader(f)
	lineIdx := 0
	for {
		line, readErr := r.ReadString('\n')
		trim := strings.TrimSpace(line)
		if trim != "" {
			var rec map[string]interface{}
			if json.Unmarshal([]byte(trim), &rec) == nil {
				evType := strField(rec, "type")
				data := mapField(rec, "data")
				switch evType {
				case "session.start":
					if s := strings.TrimSpace(strField(data, "sessionId")); s != "" {
						sid = s
					}
					if ctxM := mapField(data, "context"); ctxM != nil {
						if c := firstNonEmptyStr(strField(ctxM, "cwd"), strField(ctxM, "gitRoot")); c != "" {
							cwd = c
						}
					}
				case "user.message":
					expectTurnStart = true
				case "session.model_change":
					if m := strings.TrimSpace(strField(data, "newModel")); m != "" && m != "auto" {
						currentModel = m
					}
				case "session.usage_record":
					if ev, ok := parseCopilotUsageRecord(rec, data, sid, currentModel, cwd, fallbackAt, lineIdx); ok {
						if expectTurnStart {
							ev.IsTurnStart = true
							expectTurnStart = false
						}
						usageEvents = append(usageEvents, ev)
					}
				case "session.shutdown":
					// 兼容旧版 CLI：按 modelMetrics 汇总快照做差值回退。
					if metrics := mapField(data, "modelMetrics"); metrics != nil {
						ts := parseTimeField(rec, "timestamp")
						if ts.IsZero() {
							ts = fallbackAt
						}
						for modelName, rawM := range metrics {
							mm, ok := rawM.(map[string]interface{})
							if !ok {
								continue
							}
							u := mapField(mm, "usage")
							if u == nil {
								u = mm
							}
							shutdowns = append(shutdowns, shutdownSnap{
								ts:    ts,
								model: firstNonEmptyStr(modelName, currentModel, "unknown"),
								in:    firstInt64Field(u, "inputTokens", "input_tokens"),
								out:   firstInt64Field(u, "outputTokens", "output_tokens"),
								cr:    firstInt64Field(u, "cacheReadTokens", "cache_read_tokens"),
								cw:    firstInt64Field(u, "cacheWriteTokens", "cache_write_tokens"),
								re:    firstInt64Field(u, "reasoningTokens", "reasoning_tokens"),
							})
						}
					}
				}
			}
			lineIdx++
		}
		if readErr == io.EOF {
			break
		}
		if readErr != nil {
			return usageEvents, readErr
		}
	}

	if len(usageEvents) > 0 {
		for i := range usageEvents {
			if usageEvents[i].Cwd == "" && cwd != "" {
				usageEvents[i].Cwd = cwd
			}
		}
		return usageEvents, nil
	}

	// 无逐次 usage_record 时回退到 shutdown 快照按模型求增量差值。
	prevByModel := map[string]shutdownSnap{}
	var fallbackEvents []apitypes.UsageEvent
	for i, snap := range shutdowns {
		prev := prevByModel[snap.model]
		prevByModel[snap.model] = snap
		dIn := maxZero(snap.in - prev.in)
		dOut := maxZero(snap.out - prev.out)
		dCR := maxZero(snap.cr - prev.cr)
		dCW := maxZero(snap.cw - prev.cw)
		dRe := maxZero(snap.re - prev.re)
		billedIn := normalizeUncachedInput(dIn, dCR, dCW, true)
		if billedIn == 0 && dOut == 0 && dCR == 0 && dCW == 0 && dRe == 0 {
			continue
		}
		fallbackEvents = append(fallbackEvents, apitypes.UsageEvent{
			DedupeKey:        "copilot:shutdown:" + sid + ":" + snap.model + ":" + itoa(snap.ts.UnixMilli()) + ":" + itoa(int64(i)),
			Agent:            "copilot",
			Model:            snap.model,
			SessionID:        sid,
			Cwd:              cwd,
			OccurredAt:       snap.ts,
			InputTokens:      billedIn,
			OutputTokens:     dOut,
			ReasoningTokens:  dRe,
			CacheWriteTokens: dCW,
			CacheHitTokens:   dCR,
		})
	}
	return fallbackEvents, nil
}

func parseCopilotUsageRecord(rec, data map[string]interface{}, sid, currentModel, cwd string, fallbackAt time.Time, lineIdx int) (apitypes.UsageEvent, bool) {
	u := mapField(data, "usage")
	if u == nil {
		u = data
	}
	if u == nil {
		return apitypes.UsageEvent{}, false
	}
	rawIn := firstInt64Field(u, "input_tokens", "inputTokens")
	out := maxZero(firstInt64Field(u, "output_tokens", "outputTokens"))
	cr := maxZero(firstInt64Field(u, "cache_read_tokens", "cacheReadTokens"))
	cw := maxZero(firstInt64Field(u, "cache_write_tokens", "cacheWriteTokens"))
	re := maxZero(firstInt64Field(u, "reasoning_tokens", "reasoningTokens"))
	in := normalizeUncachedInput(rawIn, cr, cw, true)
	if in == 0 && out == 0 && cr == 0 && cw == 0 && re == 0 {
		return apitypes.UsageEvent{}, false
	}
	reqModel := firstNonEmptyStr(strField(u, "model"), strField(data, "model"), currentModel)
	respModel := firstNonEmptyStr(strField(u, "response_model"), strField(u, "copilot_usage_model"))
	model := pickCopilotDisplayModel(reqModel, respModel)
	at := parseTimeField(rec, "timestamp")
	if at.IsZero() {
		at = parseTimeField(u, "created_at")
	}
	if at.IsZero() {
		at = fallbackAt
	}
	id := firstNonEmptyStr(strField(rec, "id"), strField(u, "id"), itoa(int64(lineIdx))+":"+itoa(at.UnixMilli()))
	// Copilot 的 usage.cost 是配额倍率而非美元；仅从 copilotUsage.totalNanoAiu 换算真实费用。
	var repCostUSD float64
	if cu := mapField(u, "copilotUsage"); cu != nil {
		if nano := firstInt64Field(cu, "totalNanoAiu", "total_nano_aiu"); nano > 0 {
			repCostUSD = float64(nano) / copilotNanoAIUPerUSD
		}
	}
	durMs := maxZero(firstInt64Field(u, "duration", "duration_ms", "durationMs"))
	return apitypes.UsageEvent{
		DedupeKey:        "copilot:state:" + sid + ":" + id,
		Agent:            "copilot",
		Model:            model,
		ResponseModel:    respModel,
		SessionID:        sid,
		Cwd:              cwd,
		OccurredAt:       at,
		InputTokens:      in,
		OutputTokens:     out,
		ReasoningTokens:  re,
		CacheWriteTokens: cw,
		CacheHitTokens:   cr,
		ReportedCostUSD:  float64PtrIfPositive(repCostUSD),
		DurationMs:       durMs,
	}, true
}

// ParseCopilotSessionStoreDB 只读扫描 ~/.copilot/session-store.db，跳过与 session-state 重叠的轮次。
func ParseCopilotSessionStoreDB(dbPath string, watermark int64, turnIdx *copilotTurnIndex) (events []apitypes.UsageEvent, newWatermark int64, err error) {
	db, err := openReadOnlySQLite(dbPath)
	if err != nil {
		return nil, watermark, err
	}
	defer db.Close()

	if !sqliteTableExists(db, "assistant_usage_events") {
		return nil, watermark, nil
	}
	hasSessions := sqliteTableExists(db, "sessions")
	nanoExpr := "0"
	if sqliteColumnExists(db, "assistant_usage_events", "total_nano_aiu") {
		nanoExpr = "COALESCE(e.total_nano_aiu, 0)"
	}
	durExpr := "0"
	if sqliteColumnExists(db, "assistant_usage_events", "duration_ms") {
		durExpr = "COALESCE(e.duration_ms, 0)"
	}
	cwdExpr, sessCreatedExpr, titleExpr, joinClause := "''", "''", "''", ""
	if hasSessions {
		joinClause = " LEFT JOIN sessions s ON s.id = e.session_id"
		if sqliteColumnExists(db, "sessions", "cwd") {
			cwdExpr = "COALESCE(s.cwd, '')"
		}
		if sqliteColumnExists(db, "sessions", "created_at") {
			sessCreatedExpr = "COALESCE(s.created_at, '')"
		}
		if sqliteColumnExists(db, "sessions", "summary") {
			titleExpr = "COALESCE(s.summary, '')"
		} else if sqliteColumnExists(db, "sessions", "title") {
			titleExpr = "COALESCE(s.title, '')"
		}
	}
	query := `
SELECT e.id, COALESCE(e.session_id,''), COALESCE(e.model,''), COALESCE(e.copilot_usage_model,''),
       COALESCE(e.input_tokens,0), COALESCE(e.output_tokens,0), COALESCE(e.cache_read_tokens,0),
       COALESCE(e.cache_write_tokens,0), COALESCE(e.reasoning_tokens,0), ` + nanoExpr + `, ` + durExpr + `,
       COALESCE(e.created_at,''), ` + cwdExpr + `, ` + sessCreatedExpr + `, ` + titleExpr + `
FROM assistant_usage_events e` + joinClause + `
WHERE e.id > ?
ORDER BY e.id ASC`

	rows, err := db.Query(query, watermark)
	if err != nil {
		return nil, watermark, err
	}
	defer rows.Close()

	maxWM := watermark
	for rows.Next() {
		var id, rawIn, out, cr, cw, re, nanoAIU, durMs int64
		var sid, model, copilotModel, createdAt, cwd, sessCreatedAt, title string
		if err := rows.Scan(&id, &sid, &model, &copilotModel, &rawIn, &out, &cr, &cw, &re, &nanoAIU, &durMs, &createdAt, &cwd, &sessCreatedAt, &title); err != nil {
			continue
		}
		if id > maxWM {
			maxWM = id
		}
		sid = strings.TrimSpace(sid)
		if sid == "" {
			continue
		}
		cr = maxZero(cr)
		cw = maxZero(cw)
		out = maxZero(out)
		re = maxZero(re)
		in := normalizeUncachedInput(rawIn, cr, cw, true)
		if in == 0 && out == 0 && cr == 0 && cw == 0 && re == 0 && nanoAIU <= 0 {
			continue
		}
		at := parseTimestampString(createdAt)
		if at.IsZero() {
			at = parseTimestampString(sessCreatedAt)
		}
		if at.IsZero() {
			at = time.Now().UTC()
		}
		if turnIdx != nil && turnIdx.overlaps(sid, at.UnixMilli()) {
			continue
		}
		var repCostUSD float64
		if nanoAIU > 0 {
			repCostUSD = float64(nanoAIU) / copilotNanoAIUPerUSD
		}
		respModel := strings.TrimSpace(copilotModel)
		events = append(events, apitypes.UsageEvent{
			DedupeKey:        "copilot:store:" + sid + ":" + itoa(id),
			Agent:            "copilot",
			Model:            pickCopilotDisplayModel(model, respModel),
			ResponseModel:    respModel,
			SessionID:        sid,
			SessionTitle:     strings.TrimSpace(title),
			Cwd:              strings.TrimSpace(cwd),
			OccurredAt:       at,
			InputTokens:      in,
			OutputTokens:     out,
			ReasoningTokens:  re,
			CacheWriteTokens: cw,
			CacheHitTokens:   cr,
			ReportedCostUSD:  float64PtrIfPositive(repCostUSD),
			DurationMs:       maxZero(durMs),
		})
	}
	return events, maxWM, rows.Err()
}

// ParseCopilotOTELFile 按字节偏移增量解析 Copilot OpenTelemetry JSONL 导出。
func ParseCopilotOTELFile(path string, fromOffset int64) (events []apitypes.UsageEvent, newOffset int64, err error) {
	f, err := os.Open(path)
	if err != nil {
		return nil, fromOffset, err
	}
	defer f.Close()
	info, err := f.Stat()
	if err != nil {
		return nil, fromOffset, err
	}
	if fromOffset > info.Size() {
		fromOffset = 0
	}
	if fromOffset > 0 {
		if _, err := f.Seek(fromOffset, io.SeekStart); err != nil {
			return nil, fromOffset, err
		}
	}
	r := bufio.NewReader(f)
	pos := fromOffset
	seen := map[string]struct{}{}
	for {
		lineStart := pos
		line, readErr := r.ReadString('\n')
		if len(line) > 0 {
			pos += int64(len(line))
			trim := strings.TrimSpace(line)
			if trim != "" && strings.Contains(trim, "gen_ai.usage") {
				if ev, ok := parseCopilotOTELLine(trim, path, lineStart, info.ModTime().UTC()); ok {
					if _, dup := seen[ev.DedupeKey]; !dup {
						seen[ev.DedupeKey] = struct{}{}
						events = append(events, ev)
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
			return events, pos, readErr
		}
	}
	return events, pos, nil
}

func parseCopilotOTELLine(line, path string, lineStart int64, fallbackAt time.Time) (apitypes.UsageEvent, bool) {
	var rec map[string]interface{}
	if err := json.Unmarshal([]byte(line), &rec); err != nil {
		return apitypes.UsageEvent{}, false
	}
	attrs := mapField(rec, "attributes")
	if attrs == nil {
		attrs = rec
	}
	rawIn := firstInt64Field(attrs, "gen_ai.usage.input_tokens", "input_tokens")
	out := maxZero(firstInt64Field(attrs, "gen_ai.usage.output_tokens", "output_tokens"))
	cr := maxZero(firstInt64Field(attrs, "gen_ai.usage.cache_read.input_tokens", "cache_read_tokens"))
	cw := maxZero(firstInt64Field(attrs, "gen_ai.usage.cache_creation.input_tokens", "cache_write_tokens"))
	re := maxZero(firstInt64Field(attrs, "gen_ai.usage.reasoning_tokens", "reasoning_tokens"))
	in := normalizeUncachedInput(rawIn, cr, cw, true)
	if in == 0 && out == 0 && cr == 0 && cw == 0 && re == 0 {
		return apitypes.UsageEvent{}, false
	}
	reqModel := firstNonEmptyStr(strField(attrs, "gen_ai.request.model"), strField(attrs, "model"))
	respModel := firstNonEmptyStr(strField(attrs, "gen_ai.response.model"), strField(attrs, "response_model"))
	model := pickCopilotDisplayModel(reqModel, respModel)
	durMs, ttftMs, streamMs, otelAt := extractOtelTimingFromMap(rec, attrs)
	at := otelAt
	if at.IsZero() {
		at = parseTimeField(rec, "timestamp")
	}
	if at.IsZero() {
		at = fallbackAt
	}
	sid := firstNonEmptyStr(strField(attrs, "session.id"), strField(attrs, "gen_ai.conversation.id"), strings.TrimSuffix(filepath.Base(path), ".jsonl"))
	spanID := firstNonEmptyStr(strField(rec, "spanId"), strField(rec, "span_id"), "off:"+itoa(lineStart))
	return apitypes.UsageEvent{
		DedupeKey:        "copilot:otel:" + filepath.Base(path) + ":" + spanID,
		Agent:            "copilot",
		Model:            model,
		ResponseModel:    respModel,
		SessionID:        sid,
		OccurredAt:       at,
		InputTokens:      in,
		OutputTokens:     out,
		ReasoningTokens:  re,
		CacheWriteTokens: cw,
		CacheHitTokens:   cr,
		DurationMs:       durMs,
		TTFTMs:           ttftMs,
		StreamingMs:      streamMs,
	}, true
}

func parseTimestampString(s string) time.Time {
	s = strings.TrimSpace(s)
	if s == "" {
		return time.Time{}
	}
	for _, layout := range []string{time.RFC3339Nano, time.RFC3339, "2006-01-02 15:04:05.999999999", "2006-01-02 15:04:05"} {
		if t, err := time.Parse(layout, s); err == nil {
			return t.UTC()
		}
	}
	return time.Time{}
}

func pickCopilotDisplayModel(reqModel, respModel string) string {
	req := strings.TrimSpace(reqModel)
	resp := strings.TrimSpace(respModel)
	// 请求为 auto 路由占位时，主模型优先回落到实际计费模型以保障定价匹配；否则保留请求名并在 response_model 保留上游返回名。
	if req != "" && !strings.EqualFold(req, "auto") && !strings.EqualFold(req, "copilot-auto") {
		return req
	}
	return firstNonEmptyStr(resp, req, "unknown")
}

// unused sql import guard when needed
var _ = sql.ErrNoRows
