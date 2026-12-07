package store

import (
	"database/sql"
	"strings"
	"time"

	"github.com/ynlea/agent-status/pkg/apitypes"
)

func clampNonNegative(v int64) int64 {
	if v < 0 {
		return 0
	}
	return v
}

// sanitizeContextBreakdown 校验并规范化单会话上下文窗口构成快照。
func sanitizeContextBreakdown(raw apitypes.SessionContextBreakdown, now time.Time) (apitypes.SessionContextBreakdown, bool) {
	b := raw
	b.Agent = strings.ToLower(strings.TrimSpace(b.Agent))
	b.SessionID = strings.TrimSpace(b.SessionID)
	b.Model = strings.TrimSpace(b.Model)
	if !isValidUsageAgent(b.Agent) || b.SessionID == "" {
		return b, false
	}
	b.ContextUsed = clampNonNegative(b.ContextUsed)
	b.ContextLimit = clampNonNegative(b.ContextLimit)
	b.RequestBudget = clampNonNegative(b.RequestBudget)
	b.ToolResults = clampNonNegative(b.ToolResults)
	b.AssistantReplies = clampNonNegative(b.AssistantReplies)
	b.SubagentNotices = clampNonNegative(b.SubagentNotices)
	b.SystemTools = clampNonNegative(b.SystemTools)
	b.UserRules = clampNonNegative(b.UserRules)
	b.SystemPrompt = clampNonNegative(b.SystemPrompt)
	b.CompactionSummary = clampNonNegative(b.CompactionSummary)
	b.Skills = clampNonNegative(b.Skills)
	b.MCPTools = clampNonNegative(b.MCPTools)
	b.UserMessages = clampNonNegative(b.UserMessages)
	b.SystemOverhead = clampNonNegative(b.SystemOverhead)

	sum := b.TotalBucketTokens()
	if b.ContextUsed == 0 {
		b.ContextUsed = sum
	}
	if b.ContextUsed == 0 && sum == 0 {
		return b, false
	}
	switch strings.ToLower(strings.TrimSpace(b.Source)) {
	case apitypes.ContextBreakdownExact:
		b.Source = apitypes.ContextBreakdownExact
	case apitypes.ContextBreakdownHybrid:
		b.Source = apitypes.ContextBreakdownHybrid
	default:
		b.Source = apitypes.ContextBreakdownEstimated
	}
	if b.UpdatedAt.IsZero() {
		b.UpdatedAt = now.UTC()
	} else {
		b.UpdatedAt = b.UpdatedAt.UTC()
	}
	return b, true
}

func contextBreakdownEqual(a, b apitypes.SessionContextBreakdown) bool {
	return a.Model == b.Model &&
		a.ContextUsed == b.ContextUsed &&
		a.ContextLimit == b.ContextLimit &&
		a.RequestBudget == b.RequestBudget &&
		a.Source == b.Source &&
		a.ToolResults == b.ToolResults &&
		a.AssistantReplies == b.AssistantReplies &&
		a.SubagentNotices == b.SubagentNotices &&
		a.SystemTools == b.SystemTools &&
		a.UserRules == b.UserRules &&
		a.SystemPrompt == b.SystemPrompt &&
		a.CompactionSummary == b.CompactionSummary &&
		a.Skills == b.Skills &&
		a.MCPTools == b.MCPTools &&
		a.UserMessages == b.UserMessages &&
		a.SystemOverhead == b.SystemOverhead
}

// enrichContextBreakdownLimit 优先保留快照自带的上下文上限，缺失时按模型价表补齐。
func enrichContextBreakdownLimit(lookup PriceLookup, snap *apitypes.SessionContextBreakdown, resp *apitypes.SessionUsageResponse) {
	if snap == nil {
		return
	}
	if snap.Model == "" && resp != nil {
		if n := len(resp.ContextTrace); n > 0 && !isUnknownUsageModel(resp.ContextTrace[n-1].Model) {
			snap.Model = resp.ContextTrace[n-1].Model
		} else if len(resp.Models) > 0 && !isUnknownUsageModel(resp.Models[0].Key) {
			snap.Model = resp.Models[0].Key
		}
	}
	if snap.ContextLimit <= 0 && lookup != nil && snap.Model != "" && !isUnknownUsageModel(snap.Model) {
		if p, ok := lookup(snap.Model); ok && p.ContextWindow > 0 {
			snap.ContextLimit = p.ContextWindow
		}
	}
}

func upsertContextSnapshotTx(tx *sql.Tx, machineID string, b apitypes.SessionContextBreakdown) (bool, error) {
	res, err := tx.Exec(`
INSERT INTO session_context_snapshots(
  machine_id, agent, session_id, model, context_used, context_limit, request_budget, source, updated_at,
  tool_results, assistant_replies, subagent_notices, system_tools, user_rules, system_prompt,
  compaction_summary, skills, mcp_tools, user_messages, system_overhead
) VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)
ON CONFLICT(machine_id, agent, session_id) DO UPDATE SET
  model = CASE WHEN excluded.model != '' THEN excluded.model ELSE session_context_snapshots.model END,
  context_used = excluded.context_used,
  context_limit = CASE WHEN excluded.context_limit > 0 THEN excluded.context_limit ELSE session_context_snapshots.context_limit END,
  request_budget = CASE WHEN excluded.request_budget > 0 THEN excluded.request_budget ELSE session_context_snapshots.request_budget END,
  source = excluded.source,
  updated_at = excluded.updated_at,
  tool_results = excluded.tool_results,
  assistant_replies = excluded.assistant_replies,
  subagent_notices = excluded.subagent_notices,
  system_tools = excluded.system_tools,
  user_rules = excluded.user_rules,
  system_prompt = excluded.system_prompt,
  compaction_summary = excluded.compaction_summary,
  skills = excluded.skills,
  mcp_tools = excluded.mcp_tools,
  user_messages = excluded.user_messages,
  system_overhead = excluded.system_overhead
WHERE `+sqliteNormTSExpr("excluded.updated_at")+` >= `+sqliteNormTSExpr("session_context_snapshots.updated_at")+`
  AND (
    session_context_snapshots.context_used != excluded.context_used OR
    session_context_snapshots.context_limit != CASE WHEN excluded.context_limit > 0 THEN excluded.context_limit ELSE session_context_snapshots.context_limit END OR
    session_context_snapshots.request_budget != CASE WHEN excluded.request_budget > 0 THEN excluded.request_budget ELSE session_context_snapshots.request_budget END OR
    session_context_snapshots.source != excluded.source OR
    session_context_snapshots.model != CASE WHEN excluded.model != '' THEN excluded.model ELSE session_context_snapshots.model END OR
    session_context_snapshots.tool_results != excluded.tool_results OR
    session_context_snapshots.assistant_replies != excluded.assistant_replies OR
    session_context_snapshots.subagent_notices != excluded.subagent_notices OR
    session_context_snapshots.system_tools != excluded.system_tools OR
    session_context_snapshots.user_rules != excluded.user_rules OR
    session_context_snapshots.system_prompt != excluded.system_prompt OR
    session_context_snapshots.compaction_summary != excluded.compaction_summary OR
    session_context_snapshots.skills != excluded.skills OR
    session_context_snapshots.mcp_tools != excluded.mcp_tools OR
    session_context_snapshots.user_messages != excluded.user_messages OR
    session_context_snapshots.system_overhead != excluded.system_overhead
  )
`, machineID, b.Agent, b.SessionID, b.Model, b.ContextUsed, b.ContextLimit, b.RequestBudget, b.Source, formatSQLiteTime(b.UpdatedAt),
		b.ToolResults, b.AssistantReplies, b.SubagentNotices, b.SystemTools, b.UserRules, b.SystemPrompt,
		b.CompactionSummary, b.Skills, b.MCPTools, b.UserMessages, b.SystemOverhead)
	if err != nil {
		return false, err
	}
	n, _ := res.RowsAffected()
	return n > 0, nil
}

func (s *SQLiteStore) lookupContextBreakdownDB(machineID, agent, sessionID string) *apitypes.SessionContextBreakdown {
	var row *sql.Row
	if agent != "" {
		row = s.rdb().QueryRow(`
SELECT agent, session_id, model, context_used, context_limit, request_budget, source, updated_at,
       tool_results, assistant_replies, subagent_notices, system_tools, user_rules, system_prompt,
       compaction_summary, skills, mcp_tools, user_messages, system_overhead
FROM session_context_snapshots
WHERE machine_id = ? AND agent = ? AND session_id = ?
LIMIT 1`, machineID, agent, sessionID)
	} else {
		row = s.rdb().QueryRow(`
SELECT agent, session_id, model, context_used, context_limit, request_budget, source, updated_at,
       tool_results, assistant_replies, subagent_notices, system_tools, user_rules, system_prompt,
       compaction_summary, skills, mcp_tools, user_messages, system_overhead
FROM session_context_snapshots
WHERE machine_id = ? AND session_id = ?
ORDER BY `+sqliteNormTSExpr("updated_at")+` DESC
LIMIT 1`, machineID, sessionID)
	}
	var b apitypes.SessionContextBreakdown
	var updatedRaw string
	if err := row.Scan(
		&b.Agent, &b.SessionID, &b.Model, &b.ContextUsed, &b.ContextLimit, &b.RequestBudget, &b.Source, &updatedRaw,
		&b.ToolResults, &b.AssistantReplies, &b.SubagentNotices, &b.SystemTools, &b.UserRules, &b.SystemPrompt,
		&b.CompactionSummary, &b.Skills, &b.MCPTools, &b.UserMessages, &b.SystemOverhead,
	); err != nil {
		return nil
	}
	if t, err := time.Parse(time.RFC3339Nano, updatedRaw); err == nil {
		b.UpdatedAt = t.UTC()
	} else if t, err := time.Parse(time.RFC3339, updatedRaw); err == nil {
		b.UpdatedAt = t.UTC()
	}
	return &b
}
