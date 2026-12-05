package monitor

import (
	"database/sql"
	"os"
	"path/filepath"
	"strings"
	"time"

	"github.com/ynlea/agent-status/pkg/apitypes"
)

// hermesBaseline 记录累计表上次上报的基线，用于对进行中会话按差值增量上报（Hermes / Goose / Grok 等共用）。
type hermesBaseline struct {
	Input      int64   `json:"input,omitempty"`
	Output     int64   `json:"output,omitempty"`
	Reasoning  int64   `json:"reasoning,omitempty"`
	CacheRead  int64   `json:"cache_read,omitempty"`
	CacheWrite int64   `json:"cache_write,omitempty"`
	CostUSD    float64 `json:"cost_usd,omitempty"`
}

// CollectHermesUsageDBs 收集 Hermes Agent 根目录及 profiles/*/ 下的 state.db。
func CollectHermesUsageDBs(roots []string) []string {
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
		addFile(filepath.Join(root, "state.db"))
		profDir := filepath.Join(root, "profiles")
		if entries, err := os.ReadDir(profDir); err == nil {
			for _, ent := range entries {
				if ent.IsDir() {
					addFile(filepath.Join(profDir, ent.Name(), "state.db"))
				}
			}
		}
	}
	return out
}

type hermesUsageRow struct {
	sessionID       string
	model           string
	billingProvider string
	startedAt       float64
	input           int64
	output          int64
	reasoning       int64
	cacheRead       int64
	cacheWrite      int64
	costUSD         float64
	title           string
}

// ParseHermesSQLite 只读扫描 Hermes state.db，并与上次基线求正差值生成增量事件。
// 返回的 updatedBaselines 仅在事件上报成功后才应持久化到本地游标中。
func ParseHermesSQLite(dbPath string, baselines map[string]hermesBaseline) (events []apitypes.UsageEvent, updated map[string]hermesBaseline, err error) {
	db, err := openReadOnlySQLite(dbPath)
	if err != nil {
		return nil, nil, err
	}
	defer db.Close()

	if !sqliteTableExists(db, "sessions") {
		return nil, nil, nil
	}

	var rows []hermesUsageRow
	covered := map[string]struct{}{}

	if sqliteTableExists(db, "session_model_usage") {
		if perModel, qErr := queryHermesPerModel(db); qErr == nil {
			for _, r := range perModel {
				covered[r.sessionID] = struct{}{}
				rows = append(rows, r)
			}
		}
	}
	if sessTotals, qErr := queryHermesSessionTotals(db); qErr == nil {
		for _, r := range sessTotals {
			if _, ok := covered[r.sessionID]; ok {
				continue
			}
			rows = append(rows, r)
		}
	}

	updated = map[string]hermesBaseline{}
	for _, r := range rows {
		in := maxZero(r.input)
		// Hermes 的 reasoning_tokens 为 output_tokens 的子集，拆为非重叠桶防重复计费。
		out, re := normalizeDisjointOutput(r.output, r.reasoning, true)
		cr := maxZero(r.cacheRead)
		cw := maxZero(r.cacheWrite)
		if in == 0 && out == 0 && re == 0 && cr == 0 && cw == 0 {
			continue
		}

		provKey := strings.TrimSpace(r.billingProvider)
		if provKey == "" {
			provKey = "default"
		}
		baseKey := dbPath + "|" + r.sessionID + "|" + r.model + "|" + provKey
		prev := baselines[baseKey]

		// 若数据库被重置导致累计值回退，则从 0 重新计算本轮增量。
		if in < prev.Input || out < prev.Output || re < prev.Reasoning || cr < prev.CacheRead || cw < prev.CacheWrite {
			prev = hermesBaseline{}
		}
		dIn := in - prev.Input
		dOut := out - prev.Output
		dRe := re - prev.Reasoning
		dCR := cr - prev.CacheRead
		dCW := cw - prev.CacheWrite
		cost := r.costUSD
		if cost < 0 {
			cost = 0
		}
		dCost := cost - prev.CostUSD
		if dCost < 0 {
			dCost = 0
		}
		if dIn == 0 && dOut == 0 && dRe == 0 && dCR == 0 && dCW == 0 {
			continue
		}

		at := hermesTimeFromUnixFloat(r.startedAt)
		if at.IsZero() {
			at = time.Now().UTC()
		}
		dedupeKey := "hermes:" + r.sessionID + ":" + r.model + ":" + provKey + ":" +
			itoa(in) + "+" + itoa(out) + "+" + itoa(re) + "+" + itoa(cr) + "+" + itoa(cw)
		events = append(events, apitypes.UsageEvent{
			DedupeKey:        dedupeKey,
			Agent:            "hermes",
			Model:            r.model,
			SessionID:        r.sessionID,
			SessionTitle:     strings.TrimSpace(r.title),
			OccurredAt:       at,
			InputTokens:      dIn,
			OutputTokens:     dOut,
			ReasoningTokens:  dRe,
			CacheWriteTokens: dCW,
			CacheHitTokens:   dCR,
			ReportedCostUSD:  float64PtrIfPositive(dCost),
		})
		updated[baseKey] = hermesBaseline{
			Input:      in,
			Output:     out,
			Reasoning:  re,
			CacheRead:  cr,
			CacheWrite: cw,
			CostUSD:    cost,
		}
	}
	return events, updated, nil
}

func queryHermesPerModel(db *sql.DB) ([]hermesUsageRow, error) {
	reasonExpr := "0"
	if sqliteColumnExists(db, "session_model_usage", "reasoning_tokens") {
		reasonExpr = "COALESCE(SUM(smu.reasoning_tokens), 0)"
	}
	provExpr := "''"
	provGroup := ""
	if sqliteColumnExists(db, "session_model_usage", "billing_provider") {
		provExpr = "COALESCE(smu.billing_provider, '')"
		provGroup = ", COALESCE(smu.billing_provider, '')"
	}
	hasActual := sqliteColumnExists(db, "session_model_usage", "actual_cost_usd")
	hasEst := sqliteColumnExists(db, "session_model_usage", "estimated_cost_usd")
	costExpr := "0.0"
	switch {
	case hasActual && hasEst:
		costExpr = "COALESCE(SUM(COALESCE(NULLIF(smu.actual_cost_usd, 0), smu.estimated_cost_usd, 0)), 0.0)"
	case hasActual:
		costExpr = "COALESCE(SUM(smu.actual_cost_usd), 0.0)"
	case hasEst:
		costExpr = "COALESCE(SUM(smu.estimated_cost_usd), 0.0)"
	}
	titleExpr := "''"
	titleGroup := ""
	if sqliteColumnExists(db, "sessions", "title") {
		titleExpr = "COALESCE(s.title, '')"
		titleGroup = ", COALESCE(s.title, '')"
	}
	query := `
SELECT smu.session_id, smu.model, ` + provExpr + `, COALESCE(s.started_at, 0),
       COALESCE(SUM(smu.input_tokens), 0), COALESCE(SUM(smu.output_tokens), 0), ` + reasonExpr + `,
       COALESCE(SUM(smu.cache_read_tokens), 0), COALESCE(SUM(smu.cache_write_tokens), 0),
       ` + costExpr + `, ` + titleExpr + `
FROM session_model_usage smu
JOIN sessions s ON s.id = smu.session_id
WHERE smu.model IS NOT NULL AND TRIM(smu.model) != ''
GROUP BY smu.session_id, smu.model, s.started_at` + provGroup + titleGroup

	rows, err := db.Query(query)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	return scanHermesRows(rows)
}

func queryHermesSessionTotals(db *sql.DB) ([]hermesUsageRow, error) {
	if !sqliteColumnExists(db, "sessions", "input_tokens") || !sqliteColumnExists(db, "sessions", "model") {
		return nil, nil
	}
	reasonExpr := "0"
	if sqliteColumnExists(db, "sessions", "reasoning_tokens") {
		reasonExpr = "COALESCE(reasoning_tokens, 0)"
	}
	cacheReadExpr := "0"
	if sqliteColumnExists(db, "sessions", "cache_read_tokens") {
		cacheReadExpr = "COALESCE(cache_read_tokens, 0)"
	}
	cacheWriteExpr := "0"
	if sqliteColumnExists(db, "sessions", "cache_write_tokens") {
		cacheWriteExpr = "COALESCE(cache_write_tokens, 0)"
	}
	provExpr := "''"
	if sqliteColumnExists(db, "sessions", "billing_provider") {
		provExpr = "COALESCE(billing_provider, '')"
	}
	hasActual := sqliteColumnExists(db, "sessions", "actual_cost_usd")
	hasEst := sqliteColumnExists(db, "sessions", "estimated_cost_usd")
	costExpr := "0.0"
	switch {
	case hasActual && hasEst:
		costExpr = "COALESCE(NULLIF(actual_cost_usd, 0), estimated_cost_usd, 0.0)"
	case hasActual:
		costExpr = "COALESCE(actual_cost_usd, 0.0)"
	case hasEst:
		costExpr = "COALESCE(estimated_cost_usd, 0.0)"
	}
	titleExpr := "''"
	if sqliteColumnExists(db, "sessions", "title") {
		titleExpr = "COALESCE(title, '')"
	}
	query := `
SELECT id, model, ` + provExpr + `, COALESCE(started_at, 0),
       COALESCE(input_tokens, 0), COALESCE(output_tokens, 0), ` + reasonExpr + `,
       ` + cacheReadExpr + `, ` + cacheWriteExpr + `, ` + costExpr + `, ` + titleExpr + `
FROM sessions
WHERE model IS NOT NULL AND TRIM(model) != ''`

	rows, err := db.Query(query)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	return scanHermesRows(rows)
}

func scanHermesRows(rows *sql.Rows) ([]hermesUsageRow, error) {
	var out []hermesUsageRow
	for rows.Next() {
		var r hermesUsageRow
		if err := rows.Scan(&r.sessionID, &r.model, &r.billingProvider, &r.startedAt,
			&r.input, &r.output, &r.reasoning, &r.cacheRead, &r.cacheWrite, &r.costUSD, &r.title); err != nil {
			continue
		}
		r.sessionID = strings.TrimSpace(r.sessionID)
		r.model = strings.TrimSpace(r.model)
		if r.sessionID == "" || r.model == "" {
			continue
		}
		out = append(out, r)
	}
	return out, rows.Err()
}

func hermesTimeFromUnixFloat(ts float64) time.Time {
	if ts <= 0 {
		return time.Time{}
	}
	if ts > 1e12 {
		return time.UnixMilli(int64(ts)).UTC()
	}
	sec := int64(ts)
	nsec := int64((ts - float64(sec)) * 1e9)
	return time.Unix(sec, nsec).UTC()
}
