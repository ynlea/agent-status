package store

import (
	"strings"
	"time"

	"github.com/ynlea/agent-status/pkg/apitypes"
)

type resolvedQuotaWindow struct {
	spec      apitypes.QuotaWindowUsageBucketSpec
	start     time.Time
	end       time.Time
	supported bool
	idle      bool
}

// resolveQuotaBucketWindow 根据限额桶的重置时间与窗口时长反推当前周期的起止区间。
func resolveQuotaBucketWindow(agent string, b apitypes.QuotaWindowUsageBucketSpec, now time.Time) resolvedQuotaWindow {
	res := resolvedQuotaWindow{spec: b, idle: b.Idle}
	ag := strings.ToLower(strings.TrimSpace(agent))
	lid := strings.ToLower(strings.TrimSpace(b.ID))
	llabel := strings.ToLower(strings.TrimSpace(b.Label))

	// ZCode 的 TIME_LIMIT 仅计量 MCP 调用次数，不对应 token 消耗窗口。
	if ag == "zcode" && (strings.Contains(lid, "time_limit") || strings.Contains(llabel, "mcp")) {
		return res
	}
	if b.Idle {
		res.supported = true
		return res
	}

	win := strings.ToLower(strings.TrimSpace(b.Window))
	fallbackDur := quotaWindowFallbackDuration(win, b.WindowMinutes)

	if b.ResetsAt != nil && !b.ResetsAt.IsZero() {
		resetUTC := b.ResetsAt.UTC()
		var start time.Time
		switch {
		case win == apitypes.QuotaWindowMonthly || b.WindowMinutes >= 40000:
			start = resetUTC.AddDate(0, -1, 0)
		case b.WindowMinutes > 0:
			start = resetUTC.Add(-time.Duration(b.WindowMinutes) * time.Minute)
		case fallbackDur > 0:
			start = resetUTC.Add(-fallbackDur)
		default:
			return res
		}
		end := now.UTC()
		if resetUTC.Before(end) {
			end = resetUTC
		}
		if !end.After(start) {
			if fallbackDur > 0 {
				start = end.Add(-fallbackDur)
			} else {
				return res
			}
		}
		res.start = start
		res.end = end
		res.supported = true
		return res
	}

	// 无显式重置时间时，仅对明确周期类窗口（5h/daily/weekly/monthly）按滚动窗口兜底；纯余额池不强行估算。
	if win == apitypes.QuotaWindowCredits {
		return res
	}
	end := now.UTC()
	switch {
	case win == apitypes.QuotaWindowMonthly || b.WindowMinutes >= 40000:
		res.start = end.AddDate(0, -1, 0)
	case fallbackDur > 0:
		res.start = end.Add(-fallbackDur)
	default:
		return res
	}
	res.end = end
	res.supported = true
	return res
}

func quotaWindowFallbackDuration(win string, windowMinutes int) time.Duration {
	if windowMinutes > 0 {
		return time.Duration(windowMinutes) * time.Minute
	}
	switch win {
	case apitypes.QuotaWindow5h:
		return 5 * time.Hour
	case apitypes.QuotaWindowDaily:
		return 24 * time.Hour
	case apitypes.QuotaWindowWeekly:
		return 7 * 24 * time.Hour
	case apitypes.QuotaWindowMonthly:
		return 30 * 24 * time.Hour
	default:
		return 0
	}
}

func isThirdPartyAntigravityModel(model string) bool {
	m := strings.ToLower(strings.TrimSpace(model))
	if m == "" {
		return false
	}
	for _, tok := range []string{"claude", "opus", "sonnet", "haiku", "gpt", "openai", "codex"} {
		if strings.Contains(m, tok) {
			return true
		}
	}
	for _, prefix := range []string{"o1", "o3", "o4"} {
		if m == prefix || strings.HasPrefix(m, prefix+"-") || strings.Contains(m, "/"+prefix) {
			return true
		}
	}
	return false
}

// matchQuotaBucketModel 判断一条用量事件所属模型是否计入目标限额桶对应的模型池。
func matchQuotaBucketModel(agent string, b apitypes.QuotaWindowUsageBucketSpec, model, responseModel string) bool {
	ag := strings.ToLower(strings.TrimSpace(agent))
	id := strings.ToLower(strings.TrimSpace(b.ID))
	group := strings.ToLower(strings.TrimSpace(b.Group))
	label := strings.ToLower(strings.TrimSpace(b.Label))

	m := strings.ToLower(strings.TrimSpace(responseModel))
	if m == "" {
		m = strings.ToLower(strings.TrimSpace(model))
	}
	rawM := strings.ToLower(strings.TrimSpace(model))
	containsModel := func(sub string) bool {
		return strings.Contains(m, sub) || strings.Contains(rawM, sub)
	}

	switch ag {
	case "antigravity":
		if strings.HasPrefix(id, "3p") || strings.Contains(group, "claude") || strings.Contains(group, "gpt") {
			return isThirdPartyAntigravityModel(m) || isThirdPartyAntigravityModel(rawM)
		}
		if strings.HasPrefix(id, "gemini") || strings.Contains(group, "gemini") {
			if m == "" && rawM == "" {
				return true
			}
			return !isThirdPartyAntigravityModel(m) && !isThirdPartyAntigravityModel(rawM)
		}
		return true

	case "claude":
		if strings.Contains(group, "opus") || strings.Contains(id, "opus") || strings.Contains(label, "opus") {
			return containsModel("opus")
		}
		if strings.Contains(group, "sonnet") || strings.Contains(id, "sonnet") || strings.Contains(label, "sonnet") {
			return containsModel("sonnet")
		}
		if strings.Contains(group, "haiku") || strings.Contains(id, "haiku") || strings.Contains(label, "haiku") {
			return containsModel("haiku")
		}
		return true

	case "gemini":
		if strings.Contains(group, "lite") || strings.Contains(id, "lite") {
			return containsModel("lite")
		}
		if strings.Contains(group, "pro") || strings.Contains(id, "pro") {
			return containsModel("pro")
		}
		if strings.Contains(group, "flash") || strings.Contains(id, "flash") {
			return containsModel("flash") && !containsModel("lite")
		}
		return true

	case "codex":
		if group != "" && group != "codex" {
			return containsModel(group)
		}
		return true

	case "zcode":
		if strings.Contains(id, "time_limit") || strings.Contains(label, "mcp") {
			return false
		}
		return true

	default:
		// 其余订阅代理（Copilot / Amp / Kiro / Grok / Cline / Kilo / OpenCode / Kimi / Droid / Hermes）均按账号级共享额度池统计。
		return true
	}
}

func matchQuotaEventAccount(reqAccKey string, machineSet map[string]struct{}, evMachineID, evAccKey string) (matched, exactAcc, fallback bool) {
	reqAcc := strings.ToLower(strings.TrimSpace(reqAccKey))
	evAcc := strings.ToLower(strings.TrimSpace(evAccKey))
	_, onMachine := machineSet[evMachineID]

	if reqAcc != "" && reqAcc != "default" {
		if evAcc != "" {
			if evAcc == reqAcc {
				return true, true, false
			}
			return false, false, false
		}
		// 兼容未打账号标识的历史事件：若发生在当前账号已登录的设备上，则兜底纳入本周期统计。
		if onMachine {
			return true, false, true
		}
		return false, false, false
	}

	if onMachine && (evAcc == "" || evAcc == "default") {
		return true, false, true
	}
	return false, false, false
}

func aggregateQuotaWindowUsage(
	lookup PriceLookup,
	agent string,
	reqAccKey string,
	machineSet map[string]struct{},
	windows []resolvedQuotaWindow,
	events []apitypes.UsageEvent,
) apitypes.QuotaWindowUsageResponse {
	costMaps := make([]map[usageCostKey]usageCostBucket, len(windows))
	exactFlags := make([]bool, len(windows))
	fallbackFlags := make([]bool, len(windows))
	for i, w := range windows {
		if w.supported && !w.idle {
			costMaps[i] = map[usageCostKey]usageCostBucket{}
		}
	}

	for _, ev := range events {
		matched, exactAcc, fallback := matchQuotaEventAccount(reqAccKey, machineSet, ev.MachineID, ev.AccountKey)
		if !matched {
			continue
		}
		evTime := ev.OccurredAt.UTC()
		for i, w := range windows {
			if !w.supported || w.idle {
				continue
			}
			if evTime.Before(w.start) || evTime.After(w.end) {
				continue
			}
			if !matchQuotaBucketModel(agent, w.spec, ev.Model, ev.ResponseModel) {
				continue
			}
			addEventToCostMap(costMaps[i], ev)
			if exactAcc {
				exactFlags[i] = true
			}
			if fallback {
				fallbackFlags[i] = true
			}
		}
	}

	out := make([]apitypes.QuotaWindowBucketUsage, 0, len(windows))
	for i, w := range windows {
		item := apitypes.QuotaWindowBucketUsage{
			BucketID:        w.spec.ID,
			Supported:       w.supported,
			AccountMatched:  exactFlags[i],
			FallbackMatched: fallbackFlags[i],
		}
		if w.supported && !w.idle {
			st := w.start
			en := w.end
			item.WindowStart = &st
			item.WindowEnd = &en
			if m, ok := finalizeMetricsFromCostMap(lookup, costMaps[i]); ok {
				item.RealUsage = m.RealUsage
				item.InputTokens = m.InputTokens
				item.OutputTokens = m.OutputTokens
				item.ReasoningTokens = m.ReasoningTokens
				item.CacheWriteTokens = m.CacheWriteTokens
				item.CacheHitTokens = m.CacheHitTokens
				item.EstimatedCostUSD = m.EstimatedCostUSD
				item.Priced = m.Priced
				item.EventCount = m.EventCount
			} else {
				zero := 0.0
				item.EstimatedCostUSD = &zero
				item.Priced = true
			}
		} else if w.supported && w.idle {
			zero := 0.0
			item.EstimatedCostUSD = &zero
			item.Priced = true
		}
		out = append(out, item)
	}

	return apitypes.QuotaWindowUsageResponse{
		Agent:      agent,
		AccountKey: strings.TrimSpace(reqAccKey),
		Buckets:    out,
	}
}

func prepareQuotaWindowPlan(req apitypes.QuotaWindowUsageRequest) (agent string, now time.Time, windows []resolvedQuotaWindow, minStart, maxEnd time.Time, needQuery bool) {
	agent = strings.ToLower(strings.TrimSpace(req.Agent))
	now = time.Now().UTC()
	if req.Now != nil && !req.Now.IsZero() {
		now = req.Now.UTC()
	}
	windows = make([]resolvedQuotaWindow, len(req.Buckets))
	for i, b := range req.Buckets {
		w := resolveQuotaBucketWindow(agent, b, now)
		windows[i] = w
		if w.supported && !w.idle {
			if !needQuery || w.start.Before(minStart) {
				minStart = w.start
			}
			if !needQuery || w.end.After(maxEnd) {
				maxEnd = w.end
			}
			needQuery = true
		}
	}
	return agent, now, windows, minStart, maxEnd, needQuery
}

// QuotaWindowUsage 统计指定订阅账号在各限额周期内对应的本地监测 token 用量与估算费用。
func (s *SQLiteStore) QuotaWindowUsage(req apitypes.QuotaWindowUsageRequest) apitypes.QuotaWindowUsageResponse {
	agent, _, windows, minStart, maxEnd, needQuery := prepareQuotaWindowPlan(req)
	if agent == "" || len(windows) == 0 {
		return apitypes.QuotaWindowUsageResponse{Agent: agent, AccountKey: strings.TrimSpace(req.AccountKey), Buckets: []apitypes.QuotaWindowBucketUsage{}}
	}

	machineSet := map[string]struct{}{}
	for _, mid := range req.MachineIDs {
		if m := strings.TrimSpace(mid); m != "" {
			machineSet[m] = struct{}{}
		}
	}
	reqAcc := strings.TrimSpace(req.AccountKey)
	if len(machineSet) == 0 && reqAcc != "" && !strings.EqualFold(reqAcc, "default") {
		if rows, err := s.rdb().Query(`SELECT DISTINCT machine_id FROM agent_quotas WHERE agent = ? AND LOWER(account_key) = LOWER(?)`, agent, reqAcc); err == nil {
			for rows.Next() {
				var mid string
				if rows.Scan(&mid) == nil && strings.TrimSpace(mid) != "" {
					machineSet[strings.TrimSpace(mid)] = struct{}{}
				}
			}
			_ = rows.Close()
		}
	}

	var events []apitypes.UsageEvent
	if needQuery {
		where := []string{"agent = ?"}
		args := []interface{}{agent}
		where, args = appendTimeBoundLower(where, args, "occurred_at", minStart)
		where, args = appendTimeBoundUpper(where, args, "occurred_at", maxEnd)
		query := `
SELECT machine_id, COALESCE(account_key,''), model, COALESCE(response_model,''), occurred_at,
       input_tokens, output_tokens, reasoning_tokens, cache_write_tokens, cache_write_1h_tokens,
       cache_hit_tokens, reported_cost_usd
FROM usage_events
WHERE ` + strings.Join(where, " AND ")
		rows, err := s.rdb().Query(query, args...)
		if err == nil {
			defer rows.Close()
			for rows.Next() {
				var ev apitypes.UsageEvent
				var occStr string
				var repCost float64
				if err := rows.Scan(
					&ev.MachineID, &ev.AccountKey, &ev.Model, &ev.ResponseModel, &occStr,
					&ev.InputTokens, &ev.OutputTokens, &ev.ReasoningTokens,
					&ev.CacheWriteTokens, &ev.CacheWrite1hTokens, &ev.CacheHitTokens, &repCost,
				); err != nil {
					continue
				}
				ts, perr := parseSQLiteTime(occStr)
				if perr != nil {
					continue
				}
				ev.Agent = agent
				ev.OccurredAt = ts
				if repCost > 0 {
					c := repCost
					ev.ReportedCostUSD = &c
				}
				events = append(events, ev)
			}
		}
	}

	return aggregateQuotaWindowUsage(s.LookupModelPrice, agent, reqAcc, machineSet, windows, events)
}

// QuotaWindowUsage 内存版限额周期用量统计，与 SQLiteStore 保持一致。
func (m *Memory) QuotaWindowUsage(req apitypes.QuotaWindowUsageRequest) apitypes.QuotaWindowUsageResponse {
	agent, _, windows, minStart, maxEnd, needQuery := prepareQuotaWindowPlan(req)
	if agent == "" || len(windows) == 0 {
		return apitypes.QuotaWindowUsageResponse{Agent: agent, AccountKey: strings.TrimSpace(req.AccountKey), Buckets: []apitypes.QuotaWindowBucketUsage{}}
	}

	m.mu.RLock()
	defer m.mu.RUnlock()

	machineSet := map[string]struct{}{}
	for _, mid := range req.MachineIDs {
		if id := strings.TrimSpace(mid); id != "" {
			machineSet[id] = struct{}{}
		}
	}
	reqAcc := strings.TrimSpace(req.AccountKey)
	if len(machineSet) == 0 && reqAcc != "" && !strings.EqualFold(reqAcc, "default") {
		for k := range m.quotas {
			if k.Agent == agent && strings.EqualFold(k.AccountKey, reqAcc) {
				machineSet[k.MachineID] = struct{}{}
			}
		}
	}

	var events []apitypes.UsageEvent
	if needQuery {
		for _, ev := range m.usage {
			if ev.Agent != agent {
				continue
			}
			ts := ev.OccurredAt.UTC()
			if ts.Before(minStart) || ts.After(maxEnd) {
				continue
			}
			events = append(events, ev)
		}
	}

	return aggregateQuotaWindowUsage(m.LookupModelPrice, agent, reqAcc, machineSet, windows, events)
}
