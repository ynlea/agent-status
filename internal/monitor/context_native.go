package monitor

import (
	"bufio"
	"database/sql"
	"encoding/json"
	"io"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"time"

	"github.com/ynlea/agent-status/pkg/apitypes"
)

// ==================== Antigravity 原生数据库上下文明细 ====================

// Protobuf 字段辅助读取（复用 antigravity_pb.go 的 decodePBFields）。
func pbLastBytes(m map[int][]pbFieldVal, field int) []byte {
	vals := m[field]
	for i := len(vals) - 1; i >= 0; i-- {
		if vals[i].wire == 2 {
			return vals[i].bytes
		}
	}
	return nil
}

func pbAllBytes(m map[int][]pbFieldVal, field int) [][]byte {
	vals := m[field]
	var out [][]byte
	for _, v := range vals {
		if v.wire == 2 {
			out = append(out, v.bytes)
		}
	}
	return out
}

func pbLastInt64(m map[int][]pbFieldVal, field int) (int64, bool) {
	vals := m[field]
	for i := len(vals) - 1; i >= 0; i-- {
		if vals[i].wire == 0 {
			return int64(vals[i].varint), true
		}
	}
	return 0, false
}

func pbLastSigned32(m map[int][]pbFieldVal, field int) int64 {
	v, ok := pbLastInt64(m, field)
	if !ok {
		return 0
	}
	return int64(int32(v))
}

func pbLastString(m map[int][]pbFieldVal, field int) string {
	b := pbLastBytes(m, field)
	if len(b) == 0 {
		return ""
	}
	return string(b)
}

// Antigravity CortexStepType 关键枚举值（用于将 chat_items 和 steps 归类到 10 项语义桶）。
const (
	agStepUnspecified     = 0
	agStepFinish          = 2
	agStepUserInput       = 14
	agStepPlannerResponse = 15
	agStepCheckpoint      = 23
	agStepMCPTool         = 38
	agStepListResources   = 51
	agStepReadResource    = 52
	agStepBrowserSubagent = 85
	agStepSystemMessage   = 101
	agStepInvokeSubagent  = 127
	agStepStatusDone      = 3

	agPayloadUserInput       = 19
	agPayloadPlannerResponse = 20
	agPayloadCheckpoint      = 30

	agTokenSystemPrompt = 1
	agTokenTools        = 2
	agTokenRules        = 3
	agTokenMCPTools     = 4
	agTokenSkills       = 5
	agTokenSubagents    = 6
	agTokenChatMessages = 7
	agTokenWorkflows    = 8
	agTokenPlugins      = 9
	agTokenFlows        = 10
)

func agStepBucket(stepTypeName string, stepTypeID int64) string {
	name := strings.ToUpper(strings.TrimSpace(stepTypeName))
	if name != "" {
		switch name {
		case "USER_INPUT":
			return "user"
		case "PLANNER_RESPONSE":
			return "assistant"
		case "CHECKPOINT":
			return "compaction"
		case "INVOKE_SUBAGENT", "BROWSER_SUBAGENT":
			return "subagent"
		case "MCP_TOOL", "LIST_RESOURCES", "READ_RESOURCE":
			return "mcp"
		case "UNSPECIFIED", "FINISH", "SYSTEM_MESSAGE":
			return "system_msg"
		default:
			return "tool"
		}
	}
	switch stepTypeID {
	case agStepUserInput:
		return "user"
	case agStepPlannerResponse:
		return "assistant"
	case agStepCheckpoint:
		return "compaction"
	case agStepInvokeSubagent, agStepBrowserSubagent:
		return "subagent"
	case agStepMCPTool, agStepListResources, agStepReadResource:
		return "mcp"
	case agStepUnspecified, agStepFinish, agStepSystemMessage:
		return "system_msg"
	default:
		return "tool"
	}
}

func agNativeContextLimit(modelSlug string, requestBudget int64) int64 {
	low := strings.ToLower(strings.TrimSpace(modelSlug))
	switch {
	case strings.HasPrefix(low, "claude-opus-4-6"), strings.HasPrefix(low, "claude-sonnet-4-6"):
		return 250_000
	case strings.HasPrefix(low, "claude-"):
		return 1_000_000
	case strings.HasPrefix(low, "gpt-oss-"):
		return 131_072
	case strings.HasPrefix(low, "gemini-"):
		return 1_048_576
	default:
		return requestBudget
	}
}

type agDecodedStep struct {
	stepType int64
	status   int64
	pb       map[int][]pbFieldVal
	md       map[int][]pbFieldVal
}

func agStepEstimateTokens(s agDecodedStep) int64 {
	if md := s.md; md != nil {
		if usage := decodePBFields(pbLastBytes(md, 9)); len(usage) > 0 {
			if out, ok := pbLastInt64(usage, 3); ok && out > 0 {
				return out
			}
		}
		if outTok := pbLastSigned32(md, 23); outTok > 0 {
			return outTok
		}
	}
	var rawLen int
	if ui := decodePBFields(pbLastBytes(s.pb, agPayloadUserInput)); len(ui) > 0 {
		rawLen = len(pbLastBytes(ui, 2))
	} else if pr := decodePBFields(pbLastBytes(s.pb, agPayloadPlannerResponse)); len(pr) > 0 {
		rawLen = len(pbLastBytes(pr, 1))
	} else if s.md != nil {
		if tc := decodePBFields(pbLastBytes(s.md, 4)); len(tc) > 0 {
			rawLen = len(pbLastBytes(tc, 3))
		}
	}
	if rawLen <= 0 {
		return 0
	}
	v := int64(rawLen / 4)
	if v < 1 {
		return 1
	}
	return v
}

func agCheckpointSummaryTokens(s agDecodedStep) int64 {
	if s.md != nil {
		retries := pbAllBytes(s.md, 28)
		for i := len(retries) - 1; i >= 0; i-- {
			ri := decodePBFields(retries[i])
			usage := decodePBFields(pbLastBytes(ri, 2))
			if len(usage) == 0 {
				continue
			}
			if resp, ok := pbLastInt64(usage, 10); ok && resp > 0 {
				return resp
			}
			out, _ := pbLastInt64(usage, 3)
			think, _ := pbLastInt64(usage, 9)
			if out > think {
				return out - think
			}
		}
	}
	if ck := decodePBFields(pbLastBytes(s.pb, agPayloadCheckpoint)); len(ck) > 0 {
		n := len(pbLastBytes(ck, 4)) + len(pbLastBytes(ck, 5)) + len(pbLastBytes(ck, 6))
		if n > 0 {
			return int64(n / 4)
		}
	}
	return 0
}

// ParseAntigravityContextBreakdown 优先从 Antigravity 本地 conversations/<id>.db 解码原生分类明细，
// 若数据库缺失或无明细字段则回退到 transcript.jsonl 估算并按最后一次实报输入校准。
func ParseAntigravityContextBreakdown(transcriptPath string) (*apitypes.SessionContextBreakdown, bool) {
	convID := antigravityConvIDFromPath(transcriptPath)
	if convID == "" {
		return nil, false
	}
	if snap, ok := parseAntigravityDBContextBreakdown(antigravityConvDBPath(transcriptPath), convID); ok {
		return snap, true
	}
	return parseAntigravityTranscriptContextBreakdown(transcriptPath, convID)
}

func parseAntigravityDBContextBreakdown(dbPath, convID string) (*apitypes.SessionContextBreakdown, bool) {
	if dbPath == "" {
		return nil, false
	}
	info, err := os.Stat(dbPath)
	if err != nil || info.IsDir() {
		return nil, false
	}
	db, err := openReadOnlySQLite(dbPath)
	if err != nil {
		return nil, false
	}
	defer db.Close()

	if !sqliteTableExists(db, "gen_metadata") {
		return nil, false
	}
	var genBlob []byte
	if err := db.QueryRow(`SELECT data FROM gen_metadata ORDER BY idx DESC LIMIT 1`).Scan(&genBlob); err != nil || len(genBlob) == 0 {
		return nil, false
	}
	gen := decodePBFields(genBlob)
	chat := decodePBFields(pbLastBytes(gen, 1))
	if len(chat) == 0 {
		return nil, false
	}
	chatStart := decodePBFields(pbLastBytes(chat, 9))
	cwm := decodePBFields(pbLastBytes(chatStart, 10))
	breakdown := decodePBFields(pbLastBytes(cwm, 3))
	if len(breakdown) == 0 {
		return nil, false
	}

	var steps []agDecodedStep
	if sqliteTableExists(db, "steps") {
		hasPayload := sqliteColumnExists(db, "steps", "step_payload")
		q := `SELECT step_type, status, metadata, NULL FROM steps ORDER BY idx`
		if hasPayload {
			q = `SELECT step_type, status, metadata, step_payload FROM steps ORDER BY idx`
		}
		if rows, qErr := db.Query(q); qErr == nil {
			for rows.Next() {
				var stType, stStatus int64
				var metaBytes, payloadBytes []byte
				if rows.Scan(&stType, &stStatus, &metaBytes, &payloadBytes) != nil {
					continue
				}
				pb := decodePBFields(payloadBytes)
				if v, ok := pbLastInt64(pb, 1); ok && v > 0 {
					stType = v
				}
				if v, ok := pbLastInt64(pb, 4); ok && v > 0 {
					stStatus = v
				}
				md := decodePBFields(pbLastBytes(pb, 5))
				if len(md) == 0 {
					md = decodePBFields(metaBytes)
				}
				steps = append(steps, agDecodedStep{stepType: stType, status: stStatus, pb: pb, md: md})
			}
			_ = rows.Close()
		}
	}

	// 判断最新检查点是否发生在最近一次 gen_metadata 之后。
	newerCkPos := -1
	genCkIdx := int64(-1)
	if len(chatStart) > 0 {
		if _, hasCk := chatStart[2]; hasCk {
			genCkIdx = pbLastSigned32(chatStart, 2)
		}
	}
	for i := len(steps) - 1; i >= 0; i-- {
		if ck := decodePBFields(pbLastBytes(steps[i].pb, agPayloadCheckpoint)); len(ck) > 0 && steps[i].status == agStepStatusDone {
			hasLaterPlanner := false
			for j := i + 1; j < len(steps); j++ {
				if len(pbLastBytes(steps[j].pb, agPayloadPlannerResponse)) > 0 && steps[j].status == agStepStatusDone {
					hasLaterPlanner = true
					break
				}
			}
			if !hasLaterPlanner {
				ckIdx, _ := pbLastInt64(ck, 1)
				if genCkIdx < ckIdx {
					newerCkPos = i
				}
			}
			break
		}
	}

	var acc contextBucketAcc
	var seenPrompt, seenTools bool
	var chatTok int64
	var chatItems [][]byte

	for _, gRaw := range pbAllBytes(breakdown, 1) {
		g := decodePBFields(gRaw)
		gType, _ := pbLastInt64(g, 2)
		gTok := maxZero(pbLastSigned32(g, 4))
		switch gType {
		case agTokenSystemPrompt:
			var extracted int64
			for _, cRaw := range pbAllBytes(g, 5) {
				child := decodePBFields(cRaw)
				name := strings.ToLower(strings.TrimSpace(pbLastString(child, 1)))
				cTok := maxZero(pbLastSigned32(child, 3))
				switch name {
				case "skills":
					acc.skills += cTok
					extracted += cTok
				case "subagents":
					acc.subagentNotices += cTok
					extracted += cTok
				case "flows":
					acc.systemOverhead += cTok
					extracted += cTok
				}
			}
			acc.systemPrompt += maxZero(gTok - extracted)
			seenPrompt = true
		case agTokenTools:
			acc.systemTools += gTok
			seenTools = true
		case agTokenRules:
			acc.userRules += gTok
		case agTokenMCPTools:
			acc.mcpTools += gTok
		case agTokenSkills:
			acc.skills += gTok
		case agTokenSubagents:
			acc.subagentNotices += gTok
		case agTokenChatMessages:
			chatTok = gTok
			chatItems = pbAllBytes(g, 5)
		case agTokenWorkflows, agTokenPlugins, agTokenFlows:
			acc.systemOverhead += gTok
		}
	}

	if !seenPrompt && !seenTools && chatTok > 0 {
		if usage := decodePBFields(pbLastBytes(chat, 4)); len(usage) > 0 {
			inTok, _ := pbLastInt64(usage, 2)
			cacheRead, _ := pbLastInt64(usage, 5)
			apiInput := maxZero(inTok) + maxZero(cacheRead)
			if chatTok < apiInput {
				acc.systemOverhead += apiInput - chatTok
			}
		}
	}

	// 将 chat_messages 拆分为用户消息、模型回复、工具结果、压缩摘要与子代理通知。
	if newerCkPos >= 0 {
		acc.compactionSummary += agCheckpointSummaryTokens(steps[newerCkPos])
		for i := newerCkPos + 1; i < len(steps); i++ {
			tok := agStepEstimateTokens(steps[i])
			switch agStepBucket("", steps[i].stepType) {
			case "user":
				acc.userMessages += tok
			case "assistant":
				acc.assistantReplies += tok
			case "subagent":
				acc.subagentNotices += tok
			case "mcp":
				acc.mcpTools += tok
			case "compaction":
				acc.compactionSummary += tok
			case "system_msg":
				acc.systemOverhead += tok
			default:
				acc.toolResults += tok
			}
		}
	} else if chatTok > 0 {
		parsedChat := false
		if len(chatItems) > 0 {
			var u, a, t, ck, sub, mcp, sys int64
			okAll := true
			for _, itRaw := range chatItems {
				it := decodePBFields(itRaw)
				label := pbLastString(it, 1)
				left, right, found := strings.Cut(label, ": ")
				if !found {
					okAll = false
					break
				}
				if _, err := strconv.Atoi(strings.TrimSpace(left)); err != nil {
					okAll = false
					break
				}
				tok := maxZero(pbLastSigned32(it, 3))
				switch agStepBucket(right, -1) {
				case "user":
					u += tok
				case "assistant":
					a += tok
				case "compaction":
					ck += tok
				case "subagent":
					sub += tok
				case "mcp":
					mcp += tok
				case "system_msg":
					sys += tok
				default:
					t += tok
				}
			}
			if okAll && (u+a+t+ck+sub+mcp+sys) > 0 {
				acc.userMessages += u
				acc.assistantReplies += a
				acc.toolResults += t
				acc.compactionSummary += ck
				acc.subagentNotices += sub
				acc.mcpTools += mcp
				acc.systemOverhead += sys
				parsedChat = true
			}
		}
		if !parsedChat {
			// 无细粒度 chat_items 时，按 steps 估算比例分配 chatTok。
			var su, sa, st, sck, ssub, smcp int64
			for _, s := range steps {
				tok := agStepEstimateTokens(s)
				switch agStepBucket("", s.stepType) {
				case "user":
					su += tok
				case "assistant":
					sa += tok
				case "compaction":
					sck += tok
				case "subagent":
					ssub += tok
				case "mcp":
					smcp += tok
				case "tool":
					st += tok
				}
			}
			estSum := su + sa + st + sck + ssub + smcp
			if estSum <= 0 {
				acc.assistantReplies += chatTok
			} else {
				f := float64(chatTok) / float64(estSum)
				acc.userMessages += int64(float64(su) * f)
				acc.assistantReplies += int64(float64(sa) * f)
				acc.toolResults += int64(float64(st) * f)
				acc.compactionSummary += int64(float64(sck) * f)
				acc.subagentNotices += int64(float64(ssub) * f)
				acc.mcpTools += int64(float64(smcp) * f)
			}
		}
	}

	total := acc.total()
	if total <= 0 {
		return nil, false
	}

	planner := decodePBFields(pbLastBytes(gen, 3))
	modelSlug := strings.TrimSpace(pbLastString(planner, 28))
	modelName := firstNonEmptyStr(modelSlug, strings.TrimSpace(pbLastString(chat, 19)), strings.TrimSpace(pbLastString(chat, 21)))
	reqBudget := maxZero(pbLastSigned32(cwm, 4))
	limit := agNativeContextLimit(modelSlug, reqBudget)

	src := apitypes.ContextBreakdownExact
	if newerCkPos >= 0 {
		src = apitypes.ContextBreakdownHybrid
	}
	snap := apitypes.SessionContextBreakdown{
		Agent:             "antigravity",
		SessionID:         convID,
		Model:             modelName,
		ContextUsed:       total,
		ContextLimit:      limit,
		RequestBudget:     reqBudget,
		Source:            src,
		UpdatedAt:         info.ModTime().UTC(),
		ToolResults:       acc.toolResults,
		AssistantReplies:  acc.assistantReplies,
		SubagentNotices:   acc.subagentNotices,
		SystemTools:       acc.systemTools,
		UserRules:         acc.userRules,
		SystemPrompt:      acc.systemPrompt,
		CompactionSummary: acc.compactionSummary,
		Skills:            acc.skills,
		MCPTools:          acc.mcpTools,
		UserMessages:      acc.userMessages,
		SystemOverhead:    acc.systemOverhead,
	}
	return &snap, true
}

func parseAntigravityTranscriptContextBreakdown(path, convID string) (*apitypes.SessionContextBreakdown, bool) {
	info, err := os.Stat(path)
	if err != nil || info.IsDir() || info.Size() == 0 || info.Size() > maxContextScanBytes {
		return nil, false
	}
	f, err := os.Open(path)
	if err != nil {
		return nil, false
	}
	defer f.Close()

	var acc contextBucketAcc
	var anchor int64
	var model string
	var lastAt time.Time

	r := bufio.NewReader(f)
	for {
		line, readErr := r.ReadString('\n')
		trim := strings.TrimSpace(line)
		if trim != "" {
			var rec map[string]interface{}
			if json.Unmarshal([]byte(trim), &rec) == nil {
				if m := strings.TrimSpace(strField(rec, "model")); m != "" {
					model = m
				}
				if ts := parseTimeField(rec, "created_at"); !ts.IsZero() {
					lastAt = ts
				} else if ts := parseTimeField(rec, "timestamp"); !ts.IsZero() {
					lastAt = ts
				}
				in := maxZero(int64Field(rec, "input_tokens"))
				cr := maxZero(int64Field(rec, "cache_read_tokens"))
				cw := maxZero(int64Field(rec, "cache_write_tokens"))
				if in+cr+cw > 0 {
					anchor = in + cr + cw
				}
				typ := strings.ToUpper(strings.TrimSpace(firstNonEmptyStr(strField(rec, "step_type"), strField(rec, "type"))))
				role := strings.ToLower(strings.TrimSpace(strField(rec, "role")))
				tok := estimateAnyTokens(rec["content"]) + estimateAnyTokens(rec["text"]) + estimateAnyTokens(rec["output"]) + estimateAnyTokens(rec["response"])
				switch {
				case typ == "CHECKPOINT" || strings.Contains(typ, "COMPACT"):
					acc.resetForCompaction(tok)
				case typ == "USER_INPUT" || role == "user":
					acc.userMessages += tok
				case typ == "PLANNER_RESPONSE" || role == "assistant" || role == "model":
					acc.assistantReplies += tok
				case strings.Contains(typ, "SUBAGENT"):
					acc.subagentNotices += tok
				case strings.Contains(typ, "MCP") || strings.Contains(typ, "RESOURCE"):
					acc.mcpTools += tok
				default:
					if tok > 0 {
						acc.toolResults += tok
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
	if lastAt.IsZero() {
		lastAt = info.ModTime().UTC()
	}
	out, ok := reconcileContextBreakdown(acc, anchor, true, apitypes.SessionContextBreakdown{
		Agent:        "antigravity",
		SessionID:    convID,
		Model:        model,
		ContextLimit: agNativeContextLimit(model, 0),
		Source:       apitypes.ContextBreakdownEstimated,
		UpdatedAt:    lastAt,
	})
	if !ok {
		return nil, false
	}
	return &out, true
}

// ==================== OpenClaw 半原生上下文明细 ====================

type openClawPromptOverhead struct {
	systemPrompt int64
	userRules    int64
	skills       int64
	systemTools  int64
	mcpTools     int64
	model        string
	contextLimit int64
	updatedAt    time.Time
}

func parseOpenClawSystemPromptReport(raw map[string]interface{}) (openClawPromptOverhead, bool) {
	if raw == nil {
		return openClawPromptOverhead{}, false
	}
	sp := mapField(raw, "systemPrompt")
	skills := mapField(raw, "skills")
	tools := mapField(raw, "tools")
	if sp == nil && skills == nil && tools == nil {
		return openClawPromptOverhead{}, false
	}
	var out openClawPromptOverhead
	out.model = strings.TrimSpace(strField(raw, "model"))
	if ts := parseTimeField(raw, "generatedAt"); !ts.IsZero() {
		out.updatedAt = ts
	}

	spChars := maxZero(int64Field(sp, "chars"))
	projChars := maxZero(int64Field(sp, "projectContextChars"))
	skillChars := maxZero(int64Field(skills, "promptChars"))
	toolListChars := maxZero(int64Field(tools, "listChars"))
	toolSchemaChars := maxZero(int64Field(tools, "schemaChars"))

	// OpenClaw 的 systemPrompt.chars 已包含 projectContextChars、skills.promptChars 与 tools.listChars，拆成互斥桶避免重复计入。
	pureSPChars := maxZero(spChars - projChars - skillChars - toolListChars)
	out.systemPrompt = (pureSPChars + 3) / 4
	out.userRules = (projChars + 3) / 4
	out.skills = (skillChars + 3) / 4

	var builtinToolChars, mcpToolChars int64
	if entries, ok := tools["entries"].([]interface{}); ok && len(entries) > 0 {
		for _, item := range entries {
			m, ok := item.(map[string]interface{})
			if !ok {
				continue
			}
			c := maxZero(int64Field(m, "schemaChars")) + maxZero(int64Field(m, "summaryChars"))
			if isMCPToolName(strField(m, "name")) {
				mcpToolChars += c
			} else {
				builtinToolChars += c
			}
		}
	}
	if builtinToolChars+mcpToolChars > 0 {
		out.systemTools = (builtinToolChars + toolListChars + 3) / 4
		out.mcpTools = (mcpToolChars + 3) / 4
	} else if toolSchemaChars+toolListChars > 0 {
		out.systemTools = (toolSchemaChars + toolListChars + 3) / 4
	}
	return out, out.systemPrompt+out.userRules+out.skills+out.systemTools+out.mcpTools > 0
}

func loadOpenClawPromptReports(db *sql.DB, dbPath string) map[string]openClawPromptOverhead {
	reports := map[string]openClawPromptOverhead{}
	recordReport := func(sid string, obj map[string]interface{}) {
		if obj == nil {
			return
		}
		repMap := mapField(obj, "systemPromptReport")
		if repMap == nil && (mapField(obj, "systemPrompt") != nil || mapField(obj, "tools") != nil) {
			repMap = obj
		}
		if repMap == nil {
			return
		}
		parsed, ok := parseOpenClawSystemPromptReport(repMap)
		if !ok {
			return
		}
		resolvedSID := firstNonEmptyStr(strField(repMap, "sessionId"), strField(obj, "sessionId"), sid)
		if resolvedSID == "" {
			return
		}
		if cw := maxZero(firstInt64Field(obj, "contextTokens", "contextWindow", "context_window")); cw > 0 {
			parsed.contextLimit = cw
		}
		if prev, exists := reports[resolvedSID]; !exists || parsed.updatedAt.After(prev.updatedAt) {
			reports[resolvedSID] = parsed
		}
	}

	// 1. schema 24+ 独立快照表 session_entry_snapshots
	if sqliteTableExists(db, "session_entry_snapshots") {
		cols := sqliteTableColumns(db, "session_entry_snapshots")
		jsonCol := firstMatchingCol(cols, "snapshot_json", "payload_json", "data", "value_json", "entry_json")
		sidCol := firstMatchingCol(cols, "session_id", "session_key", "node_id", "id")
		if jsonCol != "" {
			selSID := "''"
			if sidCol != "" {
				selSID = "COALESCE(" + sidCol + ", '')"
			}
			if rows, err := db.Query(`SELECT ` + selSID + `, COALESCE(` + jsonCol + `, '') FROM session_entry_snapshots`); err == nil {
				for rows.Next() {
					var sid, raw string
					if rows.Scan(&sid, &raw) == nil && strings.Contains(raw, "systemPrompt") {
						var obj map[string]interface{}
						if json.Unmarshal([]byte(raw), &obj) == nil {
							recordReport(sid, obj)
						}
					}
				}
				_ = rows.Close()
			}
		}
	}

	// 2. session_nodes / sessions 表中的 entry_json
	for _, tbl := range []string{"session_nodes", "sessions"} {
		if !sqliteTableExists(db, tbl) {
			continue
		}
		cols := sqliteTableColumns(db, tbl)
		jsonCol := firstMatchingCol(cols, "entry_json", "data", "metadata_json")
		sidCol := firstMatchingCol(cols, "session_id", "id", "session_key")
		if jsonCol == "" {
			continue
		}
		selSID := "''"
		if sidCol != "" {
			selSID = "COALESCE(" + sidCol + ", '')"
		}
		if rows, err := db.Query(`SELECT ` + selSID + `, COALESCE(` + jsonCol + `, '') FROM ` + tbl); err == nil {
			for rows.Next() {
				var sid, raw string
				if rows.Scan(&sid, &raw) == nil && strings.Contains(raw, "systemPromptReport") {
					var obj map[string]interface{}
					if json.Unmarshal([]byte(raw), &obj) == nil {
						recordReport(sid, obj)
					}
				}
			}
			_ = rows.Close()
		}
	}

	// 3. 兼容旧版 sessions/sessions.json
	legacyJSON := filepath.Join(filepath.Dir(filepath.Dir(dbPath)), "sessions", "sessions.json")
	if raw, err := os.ReadFile(legacyJSON); err == nil && len(raw) > 0 && len(raw) <= 8*1024*1024 {
		var root map[string]interface{}
		if json.Unmarshal(raw, &root) == nil {
			for k, v := range root {
				if m, ok := v.(map[string]interface{}); ok {
					recordReport(k, m)
				}
			}
		}
	}
	return reports
}

func sqliteTableColumns(db *sql.DB, table string) []string {
	rows, err := db.Query(`PRAGMA table_info(` + table + `)`)
	if err != nil {
		return nil
	}
	defer rows.Close()
	var cols []string
	for rows.Next() {
		var cid, notnull, pk int
		var name, ctype string
		var dflt sql.NullString
		if rows.Scan(&cid, &name, &ctype, &notnull, &dflt, &pk) == nil {
			cols = append(cols, name)
		}
	}
	return cols
}

func firstMatchingCol(cols []string, candidates ...string) string {
	for _, want := range candidates {
		for _, c := range cols {
			if strings.EqualFold(c, want) {
				return c
			}
		}
	}
	return ""
}

// ParseOpenClawContextBreakdowns 从 openclaw-agent.sqlite 提取近期会话的半原生上下文窗口构成快照。
func ParseOpenClawContextBreakdowns(dbPath string, cutoff time.Time) ([]apitypes.SessionContextBreakdown, error) {
	db, err := openReadOnlySQLite(dbPath)
	if err != nil {
		return nil, err
	}
	defer db.Close()

	if !sqliteTableExists(db, "transcript_events") {
		return nil, nil
	}
	reports := loadOpenClawPromptReports(db, dbPath)
	hasZstd := sqliteColumnExists(db, "transcript_events", "event_zstd")
	q := `SELECT COALESCE(session_id,''), COALESCE(event_json,''), NULL FROM transcript_events ORDER BY rowid ASC`
	if hasZstd {
		q = `SELECT COALESCE(session_id,''), COALESCE(event_json,''), event_zstd FROM transcript_events ORDER BY rowid ASC`
	}
	rows, err := db.Query(q)
	if err != nil {
		return nil, err
	}
	defer rows.Close()

	type sessState struct {
		acc    contextBucketAcc
		anchor int64
		model  string
		lastAt time.Time
	}
	bySess := map[string]*sessState{}

	for rows.Next() {
		var sid, eventJSON string
		var eventZstd []byte
		if rows.Scan(&sid, &eventJSON, &eventZstd) != nil {
			continue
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
		var rec map[string]interface{}
		if json.Unmarshal([]byte(rawLine), &rec) != nil {
			continue
		}
		sid = firstNonEmptyStr(strings.TrimSpace(sid), strField(rec, "sessionId"), strField(rec, "session_id"))
		if sid == "" {
			continue
		}
		st := bySess[sid]
		if st == nil {
			st = &sessState{}
			bySess[sid] = st
		}
		applyPiFamilyContextRecord(rec, &st.acc, &st.anchor, &st.model, &st.lastAt, nil)
	}

	var out []apitypes.SessionContextBreakdown
	for sid, st := range bySess {
		if !cutoff.IsZero() && !st.lastAt.IsZero() && st.lastAt.Before(cutoff) {
			continue
		}
		source := apitypes.ContextBreakdownEstimated
		var ctxLimit int64
		if rep, ok := reports[sid]; ok {
			st.acc.systemPrompt = rep.systemPrompt
			st.acc.userRules = rep.userRules
			st.acc.skills = rep.skills
			st.acc.systemTools = rep.systemTools
			st.acc.mcpTools += rep.mcpTools
			if st.model == "" && rep.model != "" {
				st.model = rep.model
			}
			if rep.contextLimit > 0 {
				ctxLimit = rep.contextLimit
			}
			source = apitypes.ContextBreakdownHybrid
		}
		snap, ok := reconcileContextBreakdown(st.acc, st.anchor, true, apitypes.SessionContextBreakdown{
			Agent:        "openclaw",
			SessionID:    sid,
			Model:        st.model,
			ContextLimit: ctxLimit,
			Source:       source,
			UpdatedAt:    st.lastAt,
		})
		if ok {
			out = append(out, snap)
		}
	}
	return out, rows.Err()
}
