package monitor

import (
	"bufio"
	"database/sql"
	"encoding/json"
	"io"
	"os"
	"path/filepath"
	"strings"
	"time"

	"github.com/ynlea/agent-status/pkg/apitypes"
)

// ==================== 共享辅助 ====================

// classifyAnthropicBlocks 按 Anthropic/Claude 内容块数组拆解用户、回复、工具调用与工具结果词元。
func classifyAnthropicBlocks(role string, content interface{}, toolNames map[string]string, acc *contextBucketAcc) {
	switch c := content.(type) {
	case string:
		tok := estimateTextTokens(c)
		if tok <= 0 {
			return
		}
		if role == "user" {
			switch {
			case isSubagentNotificationText(c):
				acc.subagentNotices += tok
			case isInjectedRulesText(c):
				acc.userRules += tok
			default:
				acc.userMessages += tok
			}
		} else {
			acc.assistantReplies += tok
		}
	case []interface{}:
		for _, item := range c {
			m, ok := item.(map[string]interface{})
			if !ok {
				if s, ok := item.(string); ok {
					classifyAnthropicBlocks(role, s, toolNames, acc)
				}
				continue
			}
			bt := strings.ToLower(strField(m, "type"))
			switch bt {
			case "tool_use", "toolcall", "tool-call", "server_tool_use":
				id := firstNonEmptyStr(strField(m, "id"), strField(m, "callId"), strField(m, "toolCallId"))
				name := firstNonEmptyStr(strField(m, "name"), strField(m, "toolName"))
				if id != "" && name != "" && toolNames != nil {
					toolNames[id] = name
				}
				tok := estimateTextTokens(name) + estimateAnyTokens(m["input"]) + estimateAnyTokens(m["arguments"])
				acc.addToolTokens(name, tok)
			case "tool_result", "tool-result":
				id := firstNonEmptyStr(strField(m, "tool_use_id"), strField(m, "toolCallId"), strField(m, "callId"))
				name := firstNonEmptyStr(strField(m, "name"), strField(m, "toolName"))
				if name == "" && id != "" && toolNames != nil {
					name = toolNames[id]
				}
				tok := estimateAnyTokens(m["content"]) + estimateAnyTokens(m["output"]) + estimateAnyTokens(m["result"])
				acc.addToolTokens(name, tok)
			case "thinking", "reasoning", "think":
				tok := estimateTextTokens(firstNonEmptyStr(strField(m, "thinking"), strField(m, "text"), strField(m, "think")))
				acc.assistantReplies += tok
			case "text", "input_text", "output_text":
				txt := strField(m, "text")
				tok := estimateTextTokens(txt)
				if tok <= 0 {
					continue
				}
				if role == "user" {
					switch {
					case isSubagentNotificationText(txt):
						acc.subagentNotices += tok
					case isInjectedRulesText(txt):
						acc.userRules += tok
					default:
						acc.userMessages += tok
					}
				} else {
					acc.assistantReplies += tok
				}
			case "image", "image_url", "input_image":
				if role == "user" {
					acc.userMessages += estimatedImageTokens
				} else {
					acc.assistantReplies += estimatedImageTokens
				}
			default:
				tok := estimateAnyTokens(m)
				if role == "user" {
					acc.userMessages += tok
				} else {
					acc.assistantReplies += tok
				}
			}
		}
	}
}

// ==================== Claude Code / CodeBuddy / WorkBuddy ====================

// ParseClaudeFamilyContextBreakdown 从 Claude Code / CodeBuddy / WorkBuddy 会话 JSONL 估算最新窗口构成。
func ParseClaudeFamilyContextBreakdown(path, agent string) (*apitypes.SessionContextBreakdown, bool) {
	info, err := os.Stat(path)
	if err != nil || info.IsDir() || info.Size() == 0 || info.Size() > maxContextScanBytes {
		return nil, false
	}
	f, err := os.Open(path)
	if err != nil {
		return nil, false
	}
	defer f.Close()

	agent = strings.ToLower(strings.TrimSpace(agent))
	if agent == "" {
		agent = "claude"
	}

	var acc contextBucketAcc
	toolNames := map[string]string{}
	var anchor int64
	var sid, model string
	var lastAt time.Time
	var pendingCompactBoundary bool

	r := bufio.NewReader(f)
	for {
		line, readErr := r.ReadString('\n')
		trim := strings.TrimSpace(line)
		if trim != "" {
			var rec map[string]interface{}
			if json.Unmarshal([]byte(trim), &rec) == nil {
				if s := firstNonEmptyStr(strField(rec, "sessionId"), strField(rec, "session_id")); s != "" {
					sid = s
				}
				if ts := parseTimeField(rec, "timestamp"); !ts.IsZero() {
					lastAt = ts
				}
				typ := strings.ToLower(strField(rec, "type"))
				subtype := strings.ToLower(strField(rec, "subtype"))

				switch typ {
				case "system":
					if subtype == "compact_boundary" {
						pendingCompactBoundary = true
						acc.resetForCompaction(0)
					}
				case "summary":
					// CodeBuddy / WorkBuddy 压缩摘要记录
					tok := estimateAnyTokens(rec["summary"]) + estimateAnyTokens(rec["content"]) + estimateAnyTokens(rec["text"])
					acc.resetForCompaction(tok)
				case "attachment":
					att := mapField(rec, "attachment")
					at := strings.ToLower(strField(att, "type"))
					tok := estimateAnyTokens(att)
					switch {
					case strings.Contains(at, "skill"):
						acc.skills += tok
					case strings.Contains(at, "mcp"):
						acc.mcpTools += tok
					case strings.Contains(at, "instruction") || strings.Contains(at, "rule"):
						acc.userRules += tok
					case strings.Contains(at, "agent"):
						acc.subagentNotices += tok
					}
				case "user":
					msg := mapField(rec, "message")
					isCompact, _ := rec["isCompactSummary"].(bool)
					if isCompact || pendingCompactBoundary {
						pendingCompactBoundary = false
						tok := estimateAnyTokens(msg["content"])
						acc.resetForCompaction(tok)
					} else if msg != nil {
						if isMeta, _ := rec["isMeta"].(bool); isMeta {
							acc.systemOverhead += estimateAnyTokens(msg["content"])
						} else {
							classifyAnthropicBlocks("user", msg["content"], toolNames, &acc)
						}
					}
				case "assistant":
					msg := mapField(rec, "message")
					if m := firstNonEmptyStr(strField(msg, "model"), strField(rec, "model")); m != "" {
						model = m
					}
					if msg != nil {
						classifyAnthropicBlocks("assistant", msg["content"], toolNames, &acc)
					}
					usage := mapField(msg, "usage")
					if usage == nil {
						usage = mapField(rec, "usage")
					}
					if usage != nil {
						in := maxZero(int64Field(usage, "input_tokens"))
						cr := maxZero(int64Field(usage, "cache_read_input_tokens"))
						cw := maxZero(int64Field(usage, "cache_creation_input_tokens"))
						if cc := mapField(usage, "cache_creation"); cc != nil {
							cw5m := maxZero(int64Field(cc, "ephemeral_5m_input_tokens"))
							cw1h := maxZero(int64Field(cc, "ephemeral_1h_input_tokens"))
							if cw == 0 {
								cw = cw5m + cw1h
							} else if cw1h > cw {
								cw = cw1h
							}
						}
						if in+cr+cw > 0 {
							anchor = in + cr + cw
						}
					}
				case "message":
					// CodeBuddy / WorkBuddy OpenAI-Responses 风格条目
					role := strings.ToLower(strField(rec, "role"))
					isSummary, _ := rec["isSummary"].(bool)
					isCompacted, _ := rec["isCompacted"].(bool)
					if isSummary || isCompacted {
						acc.resetForCompaction(estimateAnyTokens(rec["content"]))
					} else if role == "user" || role == "assistant" {
						if tm, _ := rec["teammateMessage"].(bool); tm {
							acc.subagentNotices += estimateAnyTokens(rec["content"])
						} else {
							classifyAnthropicBlocks(role, rec["content"], toolNames, &acc)
						}
					}
					if usage := mapField(rec, "usage"); usage != nil {
						if m := strField(rec, "model"); m != "" {
							model = m
						}
						in := maxZero(firstInt64Field(usage, "input_tokens", "inputTokens"))
						cr := maxZero(firstInt64Field(usage, "cache_read_input_tokens", "cacheReadTokens"))
						cw := maxZero(firstInt64Field(usage, "cache_creation_input_tokens", "cacheWriteTokens"))
						if in+cr+cw > 0 {
							anchor = in + cr + cw
						}
					}
				case "function_call":
					cid := firstNonEmptyStr(strField(rec, "callId"), strField(rec, "call_id"), strField(rec, "id"))
					name := strField(rec, "name")
					if cid != "" && name != "" {
						toolNames[cid] = name
					}
					acc.addToolTokens(name, estimateTextTokens(name)+estimateAnyTokens(rec["arguments"]))
				case "function_call_result":
					cid := firstNonEmptyStr(strField(rec, "callId"), strField(rec, "call_id"))
					name := firstNonEmptyStr(strField(rec, "name"), toolNames[cid])
					acc.addToolTokens(name, estimateAnyTokens(rec["output"]))
				case "reasoning":
					acc.assistantReplies += estimateAnyTokens(rec["content"]) + estimateAnyTokens(rec["summary"]) + estimateTextTokens(strField(rec, "text"))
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

	if sid == "" {
		sid = strings.TrimSuffix(filepath.Base(path), ".jsonl")
	}
	if strings.EqualFold(filepath.Base(filepath.Dir(path)), "subagents") {
		sid = strings.TrimSuffix(filepath.Base(path), ".jsonl")
	}
	if lastAt.IsZero() {
		lastAt = info.ModTime().UTC()
	}

	var ctxLimit int64
	if agent == "workbuddy" {
		ctxLimit = lookupWorkBuddyContextWindow(path, sid)
	}

	out, ok := reconcileContextBreakdown(acc, anchor, true, apitypes.SessionContextBreakdown{
		Agent:        agent,
		SessionID:    sid,
		Model:        model,
		ContextLimit: ctxLimit,
		Source:       apitypes.ContextBreakdownEstimated,
		UpdatedAt:    lastAt,
	})
	if !ok {
		return nil, false
	}
	return &out, true
}

func lookupWorkBuddyContextWindow(jsonlPath, sid string) int64 {
	// .../projects/<proj>/<sid>.jsonl -> <root>/workbuddy.db
	root := filepath.Dir(filepath.Dir(filepath.Dir(jsonlPath)))
	dbPath := filepath.Join(root, "workbuddy.db")
	st, err := os.Stat(dbPath)
	if err != nil || st.IsDir() {
		return 0
	}
	db, err := openReadOnlySQLite(dbPath)
	if err != nil {
		return 0
	}
	defer db.Close()
	if !sqliteTableExists(db, "sessions") || !sqliteColumnExists(db, "sessions", "context_window") {
		return 0
	}
	var cw int64
	if err := db.QueryRow(`SELECT COALESCE(context_window, 0) FROM sessions WHERE id = ? LIMIT 1`, sid).Scan(&cw); err == nil && cw > 0 {
		return cw
	}
	return 0
}

// ==================== Codex CLI ====================

// ParseCodexContextBreakdown 从 Codex rollout JSONL 估算最新窗口构成并按实报 input_tokens 校准。
func ParseCodexContextBreakdown(path string) (*apitypes.SessionContextBreakdown, bool) {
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
	toolNames := map[string]string{}
	var anchor, ctxLimit int64
	var model string
	var lastAt time.Time
	var baseSysPromptSet bool

	r := bufio.NewReader(f)
	for {
		line, readErr := r.ReadString('\n')
		trim := strings.TrimSpace(line)
		if trim != "" {
			var rec map[string]interface{}
			if json.Unmarshal([]byte(trim), &rec) == nil {
				if ts := parseTimeField(rec, "timestamp"); !ts.IsZero() {
					lastAt = ts
				}
				typ := strField(rec, "type")
				payload := mapField(rec, "payload")
				switch typ {
				case "session_meta":
					if !baseSysPromptSet && payload != nil {
						if bi := payload["base_instructions"]; bi != nil {
							if tok := estimateAnyTokens(bi); tok > 0 {
								acc.systemPrompt = tok
								baseSysPromptSet = true
							}
						}
					}
				case "turn_context":
					if m := codexModelFromPayload(payload); m != "" {
						model = m
					}
					if ui := strField(payload, "user_instructions"); ui != "" {
						acc.userRules = estimateTextTokens(ui)
					}
					if cm := mapField(payload, "collaboration_mode"); cm != nil {
						if settings := mapField(cm, "settings"); settings != nil {
							if dev := strField(settings, "developer_instructions"); dev != "" && acc.systemPrompt == 0 {
								acc.systemPrompt = estimateTextTokens(dev)
							}
						}
					}
				case "compacted":
					tok := estimateTextTokens(strField(payload, "message")) + estimateAnyTokens(payload["replacement_history"])
					acc.resetForCompaction(tok)
				case "response_item":
					if payload == nil {
						break
					}
					itemType := strings.ToLower(strField(payload, "type"))
					switch itemType {
					case "message":
						role := strings.ToLower(strField(payload, "role"))
						switch role {
						case "developer", "system":
							tok := estimateAnyTokens(payload["content"])
							if isInjectedRulesText(extractPlainText(payload["content"])) {
								acc.userRules += tok
							} else {
								acc.systemPrompt += tok
							}
						case "user":
							classifyAnthropicBlocks("user", payload["content"], toolNames, &acc)
						case "assistant":
							classifyAnthropicBlocks("assistant", payload["content"], toolNames, &acc)
						}
					case "reasoning":
						acc.assistantReplies += estimateAnyTokens(payload["summary"]) + estimateAnyTokens(payload["content"])
					case "function_call", "custom_tool_call":
						cid := firstNonEmptyStr(strField(payload, "call_id"), strField(payload, "id"))
						name := strField(payload, "name")
						if cid != "" && name != "" {
							toolNames[cid] = name
						}
						acc.addToolTokens(name, estimateTextTokens(name)+estimateAnyTokens(payload["arguments"])+estimateAnyTokens(payload["input"]))
					case "mcp_tool_call":
						cid := firstNonEmptyStr(strField(payload, "call_id"), strField(payload, "id"))
						name := firstNonEmptyStr(strField(payload, "name"), "mcp_tool")
						if cid != "" {
							toolNames[cid] = "mcp__" + name
						}
						acc.mcpTools += estimateTextTokens(name) + estimateAnyTokens(payload["arguments"]) + estimateAnyTokens(payload["output"])
					case "function_call_output", "custom_tool_call_output":
						cid := strField(payload, "call_id")
						name := toolNames[cid]
						acc.addToolTokens(name, estimateAnyTokens(payload["output"]))
					}
				case "event_msg":
					if payload == nil {
						break
					}
					if strField(payload, "type") == "token_count" {
						if infoM := mapField(payload, "info"); infoM != nil {
							if cw := maxZero(int64Field(infoM, "model_context_window")); cw > 0 {
								ctxLimit = cw
							}
							if m := strField(infoM, "model"); m != "" {
								model = m
							}
							if last := mapField(infoM, "last_token_usage"); last != nil {
								// Codex 的 last_token_usage.input_tokens 已包含 cached_input_tokens，直接代表当次完整上下文输入。
								if in := maxZero(int64Field(last, "input_tokens")); in > 0 {
									anchor = in
								}
							}
						}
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

	sid := strings.TrimSuffix(strings.TrimPrefix(filepath.Base(path), "rollout-"), ".jsonl")
	if lastAt.IsZero() {
		lastAt = info.ModTime().UTC()
	}
	out, ok := reconcileContextBreakdown(acc, anchor, true, apitypes.SessionContextBreakdown{
		Agent:        "codex",
		SessionID:    sid,
		Model:        model,
		ContextLimit: ctxLimit,
		Source:       apitypes.ContextBreakdownEstimated,
		UpdatedAt:    lastAt,
	})
	if !ok {
		return nil, false
	}
	return &out, true
}

func extractPlainText(v interface{}) string {
	switch x := v.(type) {
	case string:
		return x
	case map[string]interface{}:
		return firstNonEmptyStr(strField(x, "text"), strField(x, "content"))
	case []interface{}:
		var b strings.Builder
		for _, item := range x {
			if m, ok := item.(map[string]interface{}); ok {
				if t := strField(m, "text"); t != "" {
					b.WriteString(t)
					if b.Len() > 300 {
						break
					}
				}
			}
		}
		return b.String()
	default:
		return ""
	}
}

// ==================== OpenCode / Kilo DB / ZCode DB ====================

// ParseOpenCodeSchemaContextBreakdowns 从 OpenCode / Kilo / ZCode SQLite 提取近期会话的上下文构成。
func ParseOpenCodeSchemaContextBreakdowns(dbPath, agent string, cutoff time.Time) ([]apitypes.SessionContextBreakdown, error) {
	db, err := openReadOnlySQLite(dbPath)
	if err != nil {
		return nil, err
	}
	defer db.Close()

	hasMsg, err := sqliteTableExistsErr(db, "message")
	if err != nil {
		return nil, err
	}
	if !hasMsg {
		return nil, nil
	}
	agent = strings.ToLower(strings.TrimSpace(agent))
	if agent == "" {
		agent = "opencode"
	}

	// 1. 找出近期有更新的会话 ID 列表（同时兼容毫秒与秒级 Unix 时间戳）
	var sRows *sql.Rows
	if cutoff.IsZero() {
		sRows, err = db.Query(`SELECT DISTINCT session_id FROM message`)
	} else {
		cutoffMs := cutoff.UnixMilli()
		cutoffSec := cutoff.Unix()
		sRows, err = db.Query(
			`SELECT DISTINCT session_id FROM message WHERE time_updated >= ? OR (time_updated < 1000000000000 AND time_updated >= ?)`,
			cutoffMs, cutoffSec,
		)
	}
	if err != nil {
		return nil, err
	}
	var sessionIDs []string
	for sRows.Next() {
		var sid string
		if sRows.Scan(&sid) == nil && strings.TrimSpace(sid) != "" {
			sessionIDs = append(sessionIDs, strings.TrimSpace(sid))
		}
	}
	if sErr := sRows.Err(); sErr != nil {
		_ = sRows.Close()
		return nil, sErr
	}
	_ = sRows.Close()
	if len(sessionIDs) == 0 {
		return nil, nil
	}

	hasPart, err := sqliteTableExistsErr(db, "part")
	if err != nil {
		return nil, err
	}
	hasMsgSeq := sqliteColumnExists(db, "message", "sequence")
	hasPartSeq := hasPart && sqliteColumnExists(db, "part", "sequence")

	msgOrder := "ORDER BY time_created ASC, id ASC"
	if hasMsgSeq {
		msgOrder = "ORDER BY sequence ASC, time_created ASC"
	}
	partOrder := "ORDER BY time_created ASC, id ASC"
	if hasPartSeq {
		partOrder = "ORDER BY sequence ASC, time_created ASC"
	}

	var out []apitypes.SessionContextBreakdown
	for _, sid := range sessionIDs {
		msgRoles := map[string]string{}
		msgSemanticsKind := map[string]string{}
		msgSemanticsOrigin := map[string]string{}
		var acc contextBucketAcc
		var anchor int64
		var model string
		var lastAt time.Time

		// 读取会话所有消息头（获取 role、model、实报 tokens 及 ZCode semantics）
		mRows, mErr := db.Query(`SELECT id, time_created, time_updated, data FROM message WHERE session_id = ? `+msgOrder, sid)
		if mErr != nil {
			return nil, mErr
		}
		type msgEntry struct {
			id   string
			role string
		}
		var msgList []msgEntry
		for mRows.Next() {
			var mid, raw string
			var tc, tu int64
			if mRows.Scan(&mid, &tc, &tu, &raw) != nil {
				continue
			}
			ts := time.UnixMilli(tu).UTC()
			if tu < 1e12 && tu > 0 {
				ts = time.Unix(tu, 0).UTC()
			}
			if ts.After(lastAt) {
				lastAt = ts
			}
			var rec map[string]interface{}
			if json.Unmarshal([]byte(raw), &rec) != nil {
				continue
			}
			role := strings.ToLower(strField(rec, "role"))
			msgRoles[mid] = role
			msgList = append(msgList, msgEntry{id: mid, role: role})

			if sys := strField(rec, "system"); sys != "" {
				acc.systemPrompt = estimateTextTokens(sys)
			}
			if sem := mapField(rec, "semantics"); sem != nil {
				msgSemanticsKind[mid] = strings.ToLower(strField(sem, "kind"))
				msgSemanticsOrigin[mid] = strings.ToLower(strField(sem, "origin"))
			}
			if role == "assistant" {
				if m := strField(rec, "modelID"); m != "" {
					model = m
				} else if mObj := mapField(rec, "model"); mObj != nil {
					if m := strField(mObj, "id"); m != "" {
						model = m
					}
				}
				if toks := mapField(rec, "tokens"); toks != nil {
					in := maxZero(int64Field(toks, "input"))
					var cr, cw int64
					if cache := mapField(toks, "cache"); cache != nil {
						cr = maxZero(int64Field(cache, "read"))
						cw = maxZero(int64Field(cache, "write"))
					}
					if in+cr+cw > 0 {
						anchor = in + cr + cw
					}
				}
			}
		}
		if mrErr := mRows.Err(); mrErr != nil {
			_ = mRows.Close()
			return nil, mrErr
		}
		_ = mRows.Close()

		if hasPart {
			pRows, pErr := db.Query(`SELECT message_id, data FROM part WHERE session_id = ? `+partOrder, sid)
			if pErr != nil {
				return nil, pErr
			}
			for pRows.Next() {
				var mid, raw string
				if pRows.Scan(&mid, &raw) != nil {
					continue
				}
				var part map[string]interface{}
				if json.Unmarshal([]byte(raw), &part) != nil {
					continue
				}
				pt := strings.ToLower(strField(part, "type"))
				role := msgRoles[mid]
				semKind := msgSemanticsKind[mid]
				semOrigin := msgSemanticsOrigin[mid]

				switch pt {
				case "compaction":
					tok := estimateAnyTokens(part["summary"]) + estimateAnyTokens(part["text"])
					acc.resetForCompaction(tok)
				case "subtask":
					acc.subagentNotices += estimateTextTokens(strField(part, "prompt")) + estimateTextTokens(strField(part, "description"))
				case "reasoning":
					acc.assistantReplies += estimateTextTokens(strField(part, "text"))
				case "tool":
					tName := strField(part, "tool")
					st := mapField(part, "state")
					tok := estimateTextTokens(tName)
					if st != nil {
						tok += estimateAnyTokens(st["input"]) + estimateAnyTokens(st["output"]) + estimateAnyTokens(st["error"])
					}
					acc.addToolTokens(tName, tok)
				case "text":
					txt := strField(part, "text")
					tok := estimateTextTokens(txt)
					if tok <= 0 {
						continue
					}
					switch {
					case semKind == "compact_summary":
						acc.resetForCompaction(tok)
					case semKind == "background_notification":
						acc.subagentNotices += tok
					case semOrigin == "system" || semOrigin == "agent_runtime":
						acc.systemOverhead += tok
					case role == "user":
						if syn, _ := part["synthetic"].(bool); syn {
							acc.systemOverhead += tok
						} else if isSubagentNotificationText(txt) {
							acc.subagentNotices += tok
						} else if isInjectedRulesText(txt) {
							acc.userRules += tok
						} else {
							acc.userMessages += tok
						}
					default:
						acc.assistantReplies += tok
					}
				case "file":
					tok := estimateAnyTokens(part["source"]) + estimateTextTokens(strField(part, "filename"))
					if tok == 0 {
						tok = 200
					}
					acc.toolResults += tok
				}
			}
			if prErr := pRows.Err(); prErr != nil {
				_ = pRows.Close()
				return nil, prErr
			}
			_ = pRows.Close()
		} else if len(msgList) == 0 {
			continue
		}

		snap, ok := reconcileContextBreakdown(acc, anchor, true, apitypes.SessionContextBreakdown{
			Agent:     agent,
			SessionID: sid,
			Model:     model,
			Source:    apitypes.ContextBreakdownEstimated,
			UpdatedAt: lastAt,
		})
		if ok {
			out = append(out, snap)
		}
	}
	return out, nil
}

// ==================== Copilot CLI ====================

// ParseCopilotContextBreakdown 从 ~/.copilot/session-state/<sid>/events.jsonl 解析上下文构成。
func ParseCopilotContextBreakdown(path string) (*apitypes.SessionContextBreakdown, bool) {
	info, err := os.Stat(path)
	if err != nil || info.IsDir() || info.Size() == 0 || info.Size() > maxContextScanBytes {
		return nil, false
	}
	f, err := os.Open(path)
	if err != nil {
		return nil, false
	}
	defer f.Close()

	sid := filepath.Base(filepath.Dir(path))
	var acc contextBucketAcc
	type toolMeta struct {
		name      string
		mcpServer string
	}
	toolMap := map[string]toolMeta{}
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
				if ts := parseTimeField(rec, "timestamp"); !ts.IsZero() {
					lastAt = ts
				}
				evType := strField(rec, "type")
				data := mapField(rec, "data")
				switch evType {
				case "session.start":
					if s := strings.TrimSpace(strField(data, "sessionId")); s != "" {
						sid = s
					}
				case "session.model_change":
					if m := strings.TrimSpace(strField(data, "newModel")); m != "" && m != "auto" {
						model = m
					}
				case "system.message":
					txt := strField(data, "content")
					tok := estimateTextTokens(txt)
					if strings.EqualFold(strField(data, "role"), "developer") && isInjectedRulesText(txt) {
						acc.userRules += tok
					} else {
						acc.systemPrompt += tok
					}
				case "user.message":
					tok := estimateAnyTokens(data["content"]) + estimateAnyTokens(data["transformedContent"]) + estimateAnyTokens(data["attachments"])
					acc.userMessages += tok
				case "assistant.message":
					acc.assistantReplies += estimateAnyTokens(data["content"]) + estimateAnyTokens(data["reasoningText"])
				case "tool.execution_start":
					cid := strField(data, "toolCallId")
					tName := strField(data, "toolName")
					mcpSrv := firstNonEmptyStr(strField(data, "mcpServerName"), strField(data, "mcpConfigServerName"))
					if cid != "" {
						toolMap[cid] = toolMeta{name: tName, mcpServer: mcpSrv}
					}
					tok := estimateTextTokens(tName) + estimateAnyTokens(data["arguments"])
					if mcpSrv != "" {
						acc.mcpTools += tok
					} else {
						acc.addToolTokens(tName, tok)
					}
				case "tool.execution_complete":
					cid := strField(data, "toolCallId")
					tm := toolMap[cid]
					var tok int64
					if res := mapField(data, "result"); res != nil {
						tok = estimateAnyTokens(res["content"]) + estimateAnyTokens(res["contents"])
					}
					if errM := mapField(data, "error"); errM != nil {
						tok += estimateTextTokens(strField(errM, "message"))
					}
					if tm.mcpServer != "" {
						acc.mcpTools += tok
					} else {
						acc.addToolTokens(tm.name, tok)
					}
				case "skill.invoked":
					acc.skills += estimateAnyTokens(data["content"]) + estimateTextTokens(strField(data, "skillName")) + estimateTextTokens(strField(data, "name"))
				case "subagent.started", "subagent.completed":
					acc.subagentNotices += estimateAnyTokens(data["summary"]) + estimateAnyTokens(data["result"]) + estimateTextTokens(strField(data, "agentDescription"))
				case "session.compaction_complete":
					acc.resetForCompaction(estimateTextTokens(strField(data, "summaryContent")))
					if post := maxZero(int64Field(data, "postCompactionTokens")); post > 0 {
						anchor = post
					}
				case "session.usage_record":
					u := mapField(data, "usage")
					if u == nil {
						u = data
					}
					if m := firstNonEmptyStr(strField(u, "copilot_usage_model"), strField(u, "model"), strField(data, "model")); m != "" {
						model = m
					}
					// Copilot usage_record.input_tokens 已包含 cache_read 与 cache_write。
					if rawIn := maxZero(firstInt64Field(u, "input_tokens", "inputTokens")); rawIn > 0 {
						anchor = rawIn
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
		Agent:     "copilot",
		SessionID: sid,
		Model:     model,
		Source:    apitypes.ContextBreakdownEstimated,
		UpdatedAt: lastAt,
	})
	if !ok {
		return nil, false
	}
	return &out, true
}

// ==================== Pi / OMP / OMO / OpenClaw JSONL ====================

// applyPiFamilyContextRecord 将单条 Pi 家族 JSONL 记录累加到上下文构成状态中。
func applyPiFamilyContextRecord(rec map[string]interface{}, acc *contextBucketAcc, anchor *int64, model *string, lastAt *time.Time, exactNonMsg *int64) {
	if ts := parseTimeField(rec, "timestamp"); !ts.IsZero() && ts.After(*lastAt) {
		*lastAt = ts
	}
	typ := strField(rec, "type")
	switch typ {
	case "compaction":
		tok := estimateTextTokens(strField(rec, "summary"))
		acc.resetForCompaction(tok)
		if after := maxZero(int64Field(rec, "tokensAfter")); after > 0 {
			*anchor = after
		}
	case "branch_summary":
		acc.compactionSummary += estimateTextTokens(strField(rec, "summary"))
	case "custom_message":
		acc.systemOverhead += estimateAnyTokens(rec["content"])
	case "message":
		msg := mapField(rec, "message")
		if msg == nil {
			return
		}
		if ts := parseTimeField(msg, "timestamp"); !ts.IsZero() && ts.After(*lastAt) {
			*lastAt = ts
		}
		role := strField(msg, "role")
		switch role {
		case "user":
			classifyAnthropicBlocks("user", msg["content"], nil, acc)
		case "assistant":
			if m := strField(msg, "model"); m != "" {
				*model = m
			}
			classifyAnthropicBlocks("assistant", msg["content"], nil, acc)
			if usage := mapField(msg, "usage"); usage != nil {
				in := maxZero(firstInt64Field(usage, "input", "inputTokens"))
				cr := maxZero(firstInt64Field(usage, "cacheRead", "cacheReadTokens"))
				cw := maxZero(firstInt64Field(usage, "cacheWrite", "cacheWriteTokens"))
				if in+cr+cw > 0 {
					*anchor = in + cr + cw
				}
			}
			// OMP 新版会在 assistant.contextSnapshot 落盘精确 nonMessageTokens。
			if exactNonMsg != nil {
				if cs := mapField(msg, "contextSnapshot"); cs != nil {
					if nm := maxZero(int64Field(cs, "nonMessageTokens")); nm > 0 {
						*exactNonMsg = nm
					}
					if pt := maxZero(int64Field(cs, "promptTokens")); pt > 0 && *anchor == 0 {
						*anchor = pt
					}
				}
			}
		case "toolResult":
			tName := firstNonEmptyStr(strField(msg, "toolName"), strField(msg, "name"))
			tok := estimateAnyTokens(msg["content"])
			acc.addToolTokens(tName, tok)
		case "bashExecution":
			acc.toolResults += estimateTextTokens(strField(msg, "command")) + estimateTextTokens(strField(msg, "output"))
		}
	}
}

// ParsePiFamilyContextBreakdown 解析 Pi / OMP / OMO / OpenClaw JSONL 最新上下文窗口构成。
func ParsePiFamilyContextBreakdown(path, agent string) (*apitypes.SessionContextBreakdown, bool) {
	info, err := os.Stat(path)
	if err != nil || info.IsDir() || info.Size() == 0 || info.Size() > maxContextScanBytes {
		return nil, false
	}
	f, err := os.Open(path)
	if err != nil {
		return nil, false
	}
	defer f.Close()

	sid := piSessionIDFromPath(path)
	var acc contextBucketAcc
	var anchor, exactNonMsg int64
	var model string
	var lastAt time.Time

	r := bufio.NewReader(f)
	for {
		line, readErr := r.ReadString('\n')
		trim := strings.TrimSpace(line)
		if trim != "" {
			var rec map[string]interface{}
			if json.Unmarshal([]byte(trim), &rec) == nil {
				if strField(rec, "type") == "session" && agent != "pi" {
					if s := strings.TrimSpace(strField(rec, "id")); s != "" {
						sid = s
					}
				}
				var nonMsgPtr *int64
				if agent == "omp" {
					nonMsgPtr = &exactNonMsg
				}
				applyPiFamilyContextRecord(rec, &acc, &anchor, &model, &lastAt, nonMsgPtr)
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

	// OMP 若落盘了精确 nonMessageTokens，则直接锚定系统固定开销，再把剩余部分分配给对话桶。
	if agent == "omp" && exactNonMsg > 0 && anchor > exactNonMsg {
		msgTarget := anchor - exactNonMsg
		msgSnap, ok := reconcileContextBreakdown(acc, msgTarget, false, apitypes.SessionContextBreakdown{
			Agent:     agent,
			SessionID: sid,
			Model:     model,
			Source:    apitypes.ContextBreakdownEstimated,
			UpdatedAt: lastAt,
		})
		if ok {
			msgSnap.SystemOverhead += exactNonMsg
			msgSnap.ContextUsed = anchor
			return &msgSnap, true
		}
	}

	out, ok := reconcileContextBreakdown(acc, anchor, true, apitypes.SessionContextBreakdown{
		Agent:     agent,
		SessionID: sid,
		Model:     model,
		Source:    apitypes.ContextBreakdownEstimated,
		UpdatedAt: lastAt,
	})
	if !ok {
		return nil, false
	}
	return &out, true
}

// ==================== DeepSeek Harness (DSH) ====================

// ParseDSHContextBreakdown 解析 DeepSeek Harness 会话日志（自动兼容 zstd 压缩与明文 JSONL）。
func ParseDSHContextBreakdown(path string) (*apitypes.SessionContextBreakdown, bool) {
	info, err := os.Stat(path)
	if err != nil || info.IsDir() || info.Size() == 0 || info.Size() > maxContextScanBytes {
		return nil, false
	}
	rc, _, err := openMaybeZstd(path)
	if err != nil {
		return nil, false
	}
	defer rc.Close()

	sid := filepath.Base(filepath.Dir(path))
	var acc contextBucketAcc
	toolNames := map[string]string{}
	var anchor, ctxLimit, lastHeaderMCPTools int64
	var model string
	var lastAt time.Time

	r := bufio.NewReader(io.LimitReader(rc, maxContextScanBytes))
	for {
		line, readErr := r.ReadString('\n')
		trim := strings.TrimSpace(line)
		if trim != "" {
			var rec map[string]interface{}
			if json.Unmarshal([]byte(trim), &rec) == nil {
				if tsMs := int64Field(rec, "time"); tsMs > 0 {
					lastAt = time.UnixMilli(tsMs).UTC()
				}
				evType := strField(rec, "type")
				data := mapField(rec, "data")
				switch evType {
				case "session":
					if s := strings.TrimSpace(strField(rec, "id")); s != "" {
						sid = s
					}
				case "request/context":
					if cw := maxZero(int64Field(data, "contextWindow")); cw > 0 {
						ctxLimit = cw
					}
					if m := strField(data, "model"); m != "" {
						model = m
					}
				case "request/header":
					hdr := mapField(data, "header")
					if cfg := mapField(hdr, "config"); cfg != nil {
						if m := strField(cfg, "model"); m != "" {
							model = m
						}
					}
					if sys := strField(hdr, "system"); sys != "" {
						acc.systemPrompt = estimateTextTokens(sys)
					}
					if toolsRaw, ok := hdr["tools"].([]interface{}); ok {
						var sysT, mcpT int64
						for _, t := range toolsRaw {
							if tm, ok := t.(map[string]interface{}); ok {
								tok := estimateAnyTokens(tm)
								tName := firstNonEmptyStr(strField(tm, "name"), strField(mapField(tm, "function"), "name"))
								if isMCPToolName(tName) {
									mcpT += tok
								} else {
									sysT += tok
								}
							} else if s, ok := t.(string); ok {
								// 仅记录工具名称时按约 120 词元/工具定义保守估算，后续会被实报输入校准。
								if isMCPToolName(s) {
									mcpT += 120
								} else {
									sysT += 120
								}
							}
						}
						if sysT > 0 {
							acc.systemTools = sysT
						}
						// 仅替换上一轮 header 带来的 MCP 工具定义估算，保留对话中已累计的 MCP 工具调用结果。
						acc.mcpTools = maxZero(acc.mcpTools-lastHeaderMCPTools) + mcpT
						lastHeaderMCPTools = mcpT
					}
				case "system/message":
					if msg := mapField(data, "message"); msg != nil {
						if tok := estimateAnyTokens(msg["content"]); tok > 0 {
							acc.systemPrompt = tok
						}
					}
				case "user/message":
					classifyAnthropicBlocks("user", data["content"], toolNames, &acc)
				case "assistant/message":
					if msg := mapField(data, "message"); msg != nil {
						if src := mapField(msg, "source"); src != nil {
							if m := dshServedModel(src); m != "" {
								model = m
							}
						}
						classifyAnthropicBlocks("assistant", msg["content"], toolNames, &acc)
					}
					if u := dshUsageForEvent(data, evType); u != nil {
						in := maxZero(int64Field(u, "inputTokens"))
						cr := maxZero(int64Field(u, "cacheReadTokens"))
						cw := maxZero(int64Field(u, "cacheWriteTokens"))
						if in+cr+cw > 0 {
							anchor = in + cr + cw
						}
					}
				case "tool/call":
					cid := firstNonEmptyStr(strField(data, "callId"), strField(data, "id"))
					name := strField(data, "name")
					if cid != "" && name != "" {
						toolNames[cid] = name
					}
				case "tool/result":
					if msg := mapField(data, "message"); msg != nil {
						cid := strField(msg, "toolCallId")
						name := toolNames[cid]
						acc.addToolTokens(name, estimateAnyTokens(msg["content"]))
					}
				case "compaction/summary":
					tok := estimateAnyTokens(data["summary"]) + estimateAnyTokens(data["content"])
					acc.resetForCompaction(tok)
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
		Agent:        "dsh",
		SessionID:    sid,
		Model:        model,
		ContextLimit: ctxLimit,
		Source:       apitypes.ContextBreakdownEstimated,
		UpdatedAt:    lastAt,
	})
	if !ok {
		return nil, false
	}
	return &out, true
}

// ==================== Kimi CLI / Kimi Code ====================

// ParseKimiContextBreakdown 解析 Kimi CLI（context.jsonl + wire.jsonl）与 Kimi Code（wire.jsonl）的上下文构成。
func ParseKimiContextBreakdown(wirePath string) (*apitypes.SessionContextBreakdown, bool) {
	info, err := os.Stat(wirePath)
	if err != nil || info.IsDir() || info.Size() == 0 || info.Size() > maxContextScanBytes {
		return nil, false
	}
	sid := kimiSessionIDFromPath(wirePath)
	var acc contextBucketAcc
	toolNames := map[string]string{}
	var anchor int64
	var model string
	var lastAt time.Time

	// 旧版 kimi-cli 若同目录存在 context.jsonl，先从中读取系统提示词与完整消息正文。
	hasContextFile := false
	if !isKimiCodeWirePath(wirePath) {
		ctxPath := filepath.Join(filepath.Dir(wirePath), "context.jsonl")
		if cInfo, cErr := os.Stat(ctxPath); cErr == nil && !cInfo.IsDir() && cInfo.Size() > 0 && cInfo.Size() <= maxContextScanBytes {
			if cf, openErr := os.Open(ctxPath); openErr == nil {
				hasContextFile = true
				cr := bufio.NewReader(cf)
				for {
					line, rErr := cr.ReadString('\n')
					trim := strings.TrimSpace(line)
					if trim != "" {
						var rec map[string]interface{}
						if json.Unmarshal([]byte(trim), &rec) == nil {
							role := strField(rec, "role")
							switch role {
							case "_system_prompt":
								acc.systemPrompt = estimateAnyTokens(rec["content"])
							case "_usage":
								if tc := maxZero(int64Field(rec, "token_count")); tc > 0 {
									anchor = tc
								}
							case "user":
								txt := extractPlainText(rec["content"])
								if strings.Contains(txt, "Previous context has been compacted") {
									acc.resetForCompaction(estimateAnyTokens(rec["content"]))
								} else {
									classifyAnthropicBlocks("user", rec["content"], toolNames, &acc)
								}
							case "assistant":
								classifyAnthropicBlocks("assistant", rec["content"], toolNames, &acc)
								if tcs, ok := rec["tool_calls"].([]interface{}); ok {
									for _, item := range tcs {
										if tc, ok := item.(map[string]interface{}); ok {
											fn := mapField(tc, "function")
											id := strField(tc, "id")
											name := firstNonEmptyStr(strField(fn, "name"), strField(tc, "name"))
											if id != "" && name != "" {
												toolNames[id] = name
											}
											acc.addToolTokens(name, estimateTextTokens(name)+estimateAnyTokens(fn["arguments"]))
										}
									}
								}
							case "tool":
								cid := strField(rec, "tool_call_id")
								name := firstNonEmptyStr(strField(rec, "name"), toolNames[cid])
								acc.addToolTokens(name, estimateAnyTokens(rec["content"]))
							}
						}
					}
					if rErr == io.EOF || rErr != nil {
						break
					}
				}
				_ = cf.Close()
			}
		}
	}

	// 读取 wire.jsonl（提取实报用量锚点；对新版 Kimi Code 同时提取消息与工具事件）。
	wf, err := os.Open(wirePath)
	if err != nil {
		return nil, false
	}
	defer wf.Close()
	wr := bufio.NewReader(wf)
	for {
		line, rErr := wr.ReadString('\n')
		trim := strings.TrimSpace(line)
		if trim != "" {
			var rec map[string]interface{}
			if json.Unmarshal([]byte(trim), &rec) == nil {
				if ts := parseTimeField(rec, "timestamp"); !ts.IsZero() {
					lastAt = ts
				} else if ts := parseTimeField(rec, "time"); !ts.IsZero() {
					lastAt = ts
				}
				// 旧版外层 message.type == StatusUpdate
				if msg := mapField(rec, "message"); msg != nil {
					mt := strField(msg, "type")
					payload := mapField(msg, "payload")
					if mt == "StatusUpdate" || mt == "usage.record" {
						tu := mapField(payload, "token_usage")
						if tu == nil {
							tu = mapField(payload, "usage")
						}
						if m := normalizeKimiModel(strField(payload, "model")); m != "" {
							model = m
						}
						if tu != nil {
							in := maxZero(firstInt64Field(tu, "input_other", "inputOther"))
							cr := maxZero(firstInt64Field(tu, "input_cache_read", "inputCacheRead"))
							cw := maxZero(firstInt64Field(tu, "input_cache_creation", "inputCacheCreation"))
							if in+cr+cw > 0 {
								anchor = in + cr + cw
							}
						}
					}
				}
				if hasContextFile {
					goto nextLine
				}
				// 新版 Kimi Code 扁平 wire 记录
				evType := strField(rec, "type")
				switch evType {
				case "profile.bind":
					acc.systemPrompt = estimateAnyTokens(rec["systemPrompt"]) + estimateAnyTokens(rec["prompt"]) + estimateAnyTokens(rec["content"])
				case "context.apply_compaction":
					acc.resetForCompaction(estimateTextTokens(strField(rec, "summary")))
				case "context.append_message":
					origin := mapField(rec, "origin")
					okind := strings.ToLower(strField(origin, "kind"))
					msg := mapField(rec, "message")
					tok := estimateAnyTokens(msg["content"]) + estimateAnyTokens(rec["content"])
					switch okind {
					case "task":
						acc.subagentNotices += tok
					case "injection":
						acc.systemOverhead += tok
					default:
						acc.userMessages += tok
					}
				case "context.append_loop_event":
					ev := mapField(rec, "event")
					if ev == nil {
						break
					}
					switch strField(ev, "type") {
					case "content.part":
						part := mapField(ev, "part")
						acc.assistantReplies += estimateAnyTokens(part["text"]) + estimateAnyTokens(part["think"])
					case "tool.call":
						cid := strField(ev, "toolCallId")
						name := strField(ev, "name")
						if cid != "" && name != "" {
							toolNames[cid] = name
						}
						acc.addToolTokens(name, estimateTextTokens(name)+estimateAnyTokens(ev["args"]))
					case "tool.result":
						cid := strField(ev, "toolCallId")
						name := toolNames[cid]
						res := mapField(ev, "result")
						acc.addToolTokens(name, estimateAnyTokens(res["output"]))
					case "step.end":
						if u := mapField(ev, "usage"); u != nil {
							in := maxZero(firstInt64Field(u, "inputOther", "input_other"))
							cr := maxZero(firstInt64Field(u, "inputCacheRead", "input_cache_read"))
							cw := maxZero(firstInt64Field(u, "inputCacheCreation", "input_cache_creation"))
							if in+cr+cw > 0 {
								anchor = in + cr + cw
							}
						}
					}
				case "usage.record":
					data := mapField(rec, "data")
					if data == nil {
						data = rec
					}
					if m := normalizeKimiModel(firstNonEmptyStr(strField(data, "model"), strField(rec, "model"))); m != "" {
						model = m
					}
					tu := mapField(data, "usage")
					if tu == nil {
						tu = mapField(data, "token_usage")
					}
					if tu == nil {
						tu = mapField(data, "tokenUsage")
					}
					if tu != nil {
						in := maxZero(firstInt64Field(tu, "input_other", "inputOther"))
						cr := maxZero(firstInt64Field(tu, "input_cache_read", "inputCacheRead"))
						cw := maxZero(firstInt64Field(tu, "input_cache_creation", "inputCacheCreation"))
						if in+cr+cw > 0 {
							anchor = in + cr + cw
						}
					}
				}
			}
		}
	nextLine:
		if rErr == io.EOF || rErr != nil {
			break
		}
	}
	if model == "" && !isKimiCodeWirePath(wirePath) {
		model = kimiConfigModelFallback(wirePath)
	}
	if lastAt.IsZero() {
		lastAt = info.ModTime().UTC()
	}
	out, ok := reconcileContextBreakdown(acc, anchor, true, apitypes.SessionContextBreakdown{
		Agent:     "kimi",
		SessionID: sid,
		Model:     model,
		Source:    apitypes.ContextBreakdownEstimated,
		UpdatedAt: lastAt,
	})
	if !ok {
		return nil, false
	}
	return &out, true
}

// ==================== Gemini CLI / Qwen Code ====================

func applyGeminiStyleMessage(msg map[string]interface{}, acc *contextBucketAcc, anchor, ctxLimit *int64, model *string, lastAt *time.Time) {
	if ts := parseTimeField(msg, "timestamp"); !ts.IsZero() && ts.After(*lastAt) {
		*lastAt = ts
	}
	if m := strings.TrimSpace(strField(msg, "model")); m != "" {
		*model = m
	}
	if cw := maxZero(int64Field(msg, "contextWindowSize")); cw > 0 {
		*ctxLimit = cw
	}
	toks := mapField(msg, "tokens")
	if toks == nil {
		toks = mapField(msg, "usageMetadata")
	}
	if toks != nil {
		rawIn := maxZero(firstInt64Field(toks, "input", "prompt", "input_tokens", "prompt_tokens", "promptTokenCount"))
		toolTok := maxZero(firstInt64Field(toks, "tool", "tool_tokens"))
		if rawIn+toolTok > 0 {
			*anchor = rawIn + toolTok
		}
	}

	typ := strings.ToLower(firstNonEmptyStr(strField(msg, "type"), strField(msg, "role")))
	switch typ {
	case "user":
		if mObj := mapField(msg, "message"); mObj != nil {
			applyGeminiParts("user", mObj["parts"], acc)
		}
		acc.userMessages += estimateAnyTokens(msg["content"])
	case "gemini", "model", "assistant":
		acc.assistantReplies += estimateAnyTokens(msg["content"]) + estimateAnyTokens(msg["thoughts"])
		if mObj := mapField(msg, "message"); mObj != nil {
			applyGeminiParts("assistant", mObj["parts"], acc)
		}
		if tcs, ok := msg["toolCalls"].([]interface{}); ok {
			for _, item := range tcs {
				if tc, ok := item.(map[string]interface{}); ok {
					name := strField(tc, "name")
					tok := estimateTextTokens(name) + estimateAnyTokens(tc["args"]) + estimateAnyTokens(tc["result"]) + estimateAnyTokens(tc["resultDisplay"])
					acc.addToolTokens(name, tok)
				}
			}
		}
	case "system":
		if strings.Contains(strings.ToLower(strField(msg, "subtype")), "compact") || strings.Contains(strings.ToLower(strField(msg, "subtype")), "compress") {
			acc.resetForCompaction(estimateAnyTokens(msg["content"]))
		}
	}
}

func applyGeminiParts(role string, rawParts interface{}, acc *contextBucketAcc) {
	parts, ok := rawParts.([]interface{})
	if !ok {
		return
	}
	for _, item := range parts {
		p, ok := item.(map[string]interface{})
		if !ok {
			continue
		}
		if fc := mapField(p, "functionCall"); fc != nil {
			name := strField(fc, "name")
			acc.addToolTokens(name, estimateTextTokens(name)+estimateAnyTokens(fc["args"]))
		} else if fr := mapField(p, "functionResponse"); fr != nil {
			name := strField(fr, "name")
			acc.addToolTokens(name, estimateTextTokens(name)+estimateAnyTokens(fr["response"]))
		} else if thought, _ := p["thought"].(bool); thought {
			acc.assistantReplies += estimateTextTokens(strField(p, "text"))
		} else if txt := strField(p, "text"); txt != "" {
			tok := estimateTextTokens(txt)
			if role == "user" {
				if isSubagentNotificationText(txt) {
					acc.subagentNotices += tok
				} else if isInjectedRulesText(txt) {
					acc.userRules += tok
				} else {
					acc.userMessages += tok
				}
			} else {
				acc.assistantReplies += tok
			}
		} else if _, hasInline := p["inlineData"]; hasInline {
			if role == "user" {
				acc.userMessages += estimatedImageTokens
			} else {
				acc.assistantReplies += estimatedImageTokens
			}
		}
	}
}

// ParseGeminiSessionJSONContextBreakdown 从 Gemini CLI 单会话 JSON 估算上下文构成。
func ParseGeminiSessionJSONContextBreakdown(path string) (*apitypes.SessionContextBreakdown, bool) {
	info, err := os.Stat(path)
	if err != nil || info.IsDir() || info.Size() == 0 || info.Size() > maxContextScanBytes {
		return nil, false
	}
	raw, err := os.ReadFile(path)
	if err != nil {
		return nil, false
	}
	var doc map[string]interface{}
	if json.Unmarshal(raw, &doc) != nil {
		return nil, false
	}
	sid := firstNonEmptyStr(strField(doc, "sessionId"), strField(doc, "session_id"), strings.TrimSuffix(filepath.Base(path), filepath.Ext(path)))
	var acc contextBucketAcc
	var anchor, ctxLimit int64
	var model string
	var lastAt time.Time
	if rawMsgs, ok := doc["messages"].([]interface{}); ok {
		for _, item := range rawMsgs {
			if m, ok := item.(map[string]interface{}); ok {
				applyGeminiStyleMessage(m, &acc, &anchor, &ctxLimit, &model, &lastAt)
			}
		}
	}
	if lastAt.IsZero() {
		lastAt = info.ModTime().UTC()
	}
	out, ok := reconcileContextBreakdown(acc, anchor, true, apitypes.SessionContextBreakdown{
		Agent:        "gemini",
		SessionID:    sid,
		Model:        model,
		ContextLimit: ctxLimit,
		Source:       apitypes.ContextBreakdownEstimated,
		UpdatedAt:    lastAt,
	})
	if !ok {
		return nil, false
	}
	return &out, true
}

// ParseGeminiOrQwenJSONLContextBreakdown 解析 Gemini JSONL 或 Qwen Code JSONL 的上下文构成。
func ParseGeminiOrQwenJSONLContextBreakdown(path, agent string) (*apitypes.SessionContextBreakdown, bool) {
	info, err := os.Stat(path)
	if err != nil || info.IsDir() || info.Size() == 0 || info.Size() > maxContextScanBytes {
		return nil, false
	}
	f, err := os.Open(path)
	if err != nil {
		return nil, false
	}
	defer f.Close()

	sid := strings.TrimSuffix(filepath.Base(path), filepath.Ext(path))
	if agent == "qwen" {
		sid = qwenSessionIDFallback(path)
	}
	var acc contextBucketAcc
	var anchor, ctxLimit int64
	var model string
	var lastAt time.Time

	r := bufio.NewReader(f)
	for {
		line, rErr := r.ReadString('\n')
		trim := strings.TrimSpace(line)
		if trim != "" {
			var rec map[string]interface{}
			if json.Unmarshal([]byte(trim), &rec) == nil {
				if s := firstNonEmptyStr(strField(rec, "sessionId"), strField(rec, "session_id")); s != "" {
					sid = s
				}
				applyGeminiStyleMessage(rec, &acc, &anchor, &ctxLimit, &model, &lastAt)
			}
		}
		if rErr == io.EOF || rErr != nil {
			break
		}
	}
	if lastAt.IsZero() {
		lastAt = info.ModTime().UTC()
	}
	out, ok := reconcileContextBreakdown(acc, anchor, true, apitypes.SessionContextBreakdown{
		Agent:        agent,
		SessionID:    sid,
		Model:        model,
		ContextLimit: ctxLimit,
		Source:       apitypes.ContextBreakdownEstimated,
		UpdatedAt:    lastAt,
	})
	if !ok {
		return nil, false
	}
	return &out, true
}

// ==================== Cline / Roo Code / Kilo UI + Cline CLI ====================

// ParseClineUIContextBreakdown 结合 ui_messages.json 实报锚点与 api_conversation_history.json 正文估算上下文构成。
func ParseClineUIContextBreakdown(uiPath, agent string) (*apitypes.SessionContextBreakdown, bool) {
	info, err := os.Stat(uiPath)
	if err != nil || info.IsDir() || info.Size() == 0 || info.Size() > maxContextScanBytes {
		return nil, false
	}
	raw, err := os.ReadFile(uiPath)
	if err != nil {
		return nil, false
	}
	var entries []map[string]interface{}
	if json.Unmarshal(raw, &entries) != nil {
		return nil, false
	}

	taskDir := filepath.Dir(uiPath)
	taskID := filepath.Base(taskDir)
	var anchor int64
	var model string
	var lastAt time.Time
	for _, entry := range entries {
		if strField(entry, "type") != "say" || strField(entry, "say") != "api_req_started" {
			continue
		}
		textRaw := strings.TrimSpace(strField(entry, "text"))
		if !strings.HasPrefix(textRaw, "{") {
			continue
		}
		var payload map[string]interface{}
		if json.Unmarshal([]byte(textRaw), &payload) != nil {
			continue
		}
		in := maxZero(firstInt64Field(payload, "tokensIn", "inputTokens", "input_tokens"))
		cr := maxZero(firstInt64Field(payload, "cacheReads", "cacheReadTokens", "cache_read_tokens"))
		cw := maxZero(firstInt64Field(payload, "cacheWrites", "cacheWriteTokens", "cache_write_tokens"))
		// Roo/Kilo 新版 tokensIn 已含缓存；Cline 互斥。按保守规则取上下文总输入。
		ctxIn := in + cr + cw
		if (agent == "roo" || agent == "kilo") && in >= cr+cw && cr+cw > 0 {
			ctxIn = in
		}
		if ctxIn > 0 {
			anchor = ctxIn
		}
		if m := firstNonEmptyStr(strField(payload, "model"), strField(payload, "modelId")); m != "" {
			model = m
		}
		if ts := parseTimeField(entry, "ts"); !ts.IsZero() {
			lastAt = ts
		}
	}
	if anchor <= 0 {
		return nil, false
	}

	var acc contextBucketAcc
	toolNames := map[string]string{}
	histPath := filepath.Join(taskDir, "api_conversation_history.json")
	if hInfo, hErr := os.Stat(histPath); hErr == nil && !hInfo.IsDir() && hInfo.Size() <= maxContextScanBytes {
		if hRaw, rErr := os.ReadFile(histPath); rErr == nil {
			var msgs []map[string]interface{}
			if json.Unmarshal(hRaw, &msgs) == nil {
				for _, m := range msgs {
					// 跳过被 Roo/Cline 非破坏性压缩或滑动窗口隐藏的历史消息。
					if strField(m, "condenseParent") != "" || strField(m, "truncationParent") != "" {
						continue
					}
					if model == "" {
						if mm := firstNonEmptyStr(strField(m, "model"), strField(m, "modelId")); mm != "" {
							model = mm
						}
					}
					if isSum, _ := m["isSummary"].(bool); isSum || strField(m, "condenseId") != "" {
						acc.compactionSummary += estimateAnyTokens(m["content"])
						continue
					}
					role := strings.ToLower(strField(m, "role"))
					classifyAnthropicBlocks(role, m["content"], toolNames, &acc)
					if rc := strField(m, "reasoning_content"); rc != "" {
						acc.assistantReplies += estimateTextTokens(rc)
					}
				}
			}
		}
	}
	if lastAt.IsZero() {
		lastAt = info.ModTime().UTC()
	}
	out, ok := reconcileContextBreakdown(acc, anchor, true, apitypes.SessionContextBreakdown{
		Agent:     agent,
		SessionID: taskID,
		Model:     model,
		Source:    apitypes.ContextBreakdownEstimated,
		UpdatedAt: lastAt,
	})
	if !ok {
		return nil, false
	}
	return &out, true
}

// ParseClineCLIContextBreakdown 解析 Cline CLI 3.x (*.messages.json，含顶层 system_prompt)。
func ParseClineCLIContextBreakdown(path string) (*apitypes.SessionContextBreakdown, bool) {
	info, err := os.Stat(path)
	if err != nil || info.IsDir() || info.Size() == 0 || info.Size() > maxContextScanBytes {
		return nil, false
	}
	raw, err := os.ReadFile(path)
	if err != nil {
		return nil, false
	}
	var doc map[string]interface{}
	if json.Unmarshal(raw, &doc) != nil {
		return nil, false
	}
	stem := strings.TrimSuffix(filepath.Base(path), ".messages.json")
	sid := firstNonEmptyStr(strField(doc, "sessionId"), stem)
	var acc contextBucketAcc
	if sp := strField(doc, "system_prompt"); sp != "" {
		acc.systemPrompt = estimateTextTokens(sp)
	}
	toolNames := map[string]string{}
	var anchor int64
	var model string
	var lastAt time.Time

	if msgs, ok := doc["messages"].([]interface{}); ok {
		for _, item := range msgs {
			m, ok := item.(map[string]interface{})
			if !ok {
				continue
			}
			if ts := parseTimeField(m, "ts"); !ts.IsZero() {
				lastAt = ts
			} else if ts := parseTimeField(m, "timestamp"); !ts.IsZero() {
				lastAt = ts
			}
			if mi := mapField(m, "modelInfo"); mi != nil {
				if mm := strField(mi, "id"); mm != "" {
					model = mm
				}
			}
			if metrics := mapField(m, "metrics"); metrics != nil {
				// Cline CLI metrics.inputTokens 已包含缓存读/写。
				if rawIn := maxZero(firstInt64Field(metrics, "inputTokens", "input_tokens")); rawIn > 0 {
					anchor = rawIn
				}
			}
			role := strings.ToLower(strField(m, "role"))
			if role == "user" || role == "assistant" {
				classifyAnthropicBlocks(role, m["content"], toolNames, &acc)
			}
		}
	}
	if lastAt.IsZero() {
		lastAt = info.ModTime().UTC()
	}
	out, ok := reconcileContextBreakdown(acc, anchor, true, apitypes.SessionContextBreakdown{
		Agent:     "cline",
		SessionID: sid,
		Model:     model,
		Source:    apitypes.ContextBreakdownEstimated,
		UpdatedAt: lastAt,
	})
	if !ok {
		return nil, false
	}
	return &out, true
}

// ==================== Goose / Hermes SQLite ====================

// ParseGooseContextBreakdowns 从 Goose sessions.db 提取近期会话上下文构成。
func ParseGooseContextBreakdowns(dbPath string, cutoff time.Time) ([]apitypes.SessionContextBreakdown, error) {
	db, err := openReadOnlySQLite(dbPath)
	if err != nil {
		return nil, err
	}
	defer db.Close()
	hasSessions, err := sqliteTableExistsErr(db, "sessions")
	if err != nil {
		return nil, err
	}
	hasMessages, err := sqliteTableExistsErr(db, "messages")
	if err != nil {
		return nil, err
	}
	if !hasSessions || !hasMessages {
		return nil, nil
	}

	hasLedger, err := sqliteTableExistsErr(db, "usage_ledger")
	if err != nil {
		return nil, err
	}
	hasModelCfg := sqliteColumnExists(db, "sessions", "model_config_json")
	hasUpdated := sqliteColumnExists(db, "sessions", "updated_at")
	hasSysOverride := sqliteColumnExists(db, "sessions", "system_prompt_override")

	modelExpr := "''"
	if hasModelCfg {
		modelExpr = "COALESCE(model_config_json, '')"
	}
	updExpr := "COALESCE(created_at, '')"
	if hasUpdated {
		updExpr = "COALESCE(updated_at, created_at, '')"
	}
	sysExpr := "''"
	if hasSysOverride {
		sysExpr = "COALESCE(system_prompt_override, '')"
	}

	sRows, err := db.Query(`SELECT id, ` + modelExpr + `, ` + updExpr + `, ` + sysExpr + ` FROM sessions`)
	if err != nil {
		return nil, err
	}
	type gooseSess struct {
		id, model, sysOverride string
		updatedAt              time.Time
	}
	var sessions []gooseSess
	for sRows.Next() {
		var sid, mcfg, updRaw, sysOv string
		if sRows.Scan(&sid, &mcfg, &updRaw, &sysOv) != nil || strings.TrimSpace(sid) == "" {
			continue
		}
		at := parseTimestampString(updRaw)
		if !cutoff.IsZero() && !at.IsZero() && at.Before(cutoff) {
			continue
		}
		sessions = append(sessions, gooseSess{
			id:          strings.TrimSpace(sid),
			model:       parseGooseModelConfig(mcfg),
			sysOverride: sysOv,
			updatedAt:   at,
		})
	}
	if srErr := sRows.Err(); srErr != nil {
		_ = sRows.Close()
		return nil, srErr
	}
	_ = sRows.Close()

	var out []apitypes.SessionContextBreakdown
	for _, s := range sessions {
		var acc contextBucketAcc
		if s.sysOverride != "" {
			acc.systemPrompt = estimateTextTokens(s.sysOverride)
		}
		var anchor int64
		model := s.model
		if hasLedger {
			crExpr, cwExpr := "0", "0"
			if sqliteColumnExists(db, "usage_ledger", "cache_read_tokens") {
				crExpr = "COALESCE(cache_read_tokens, 0)"
			}
			if sqliteColumnExists(db, "usage_ledger", "cache_write_tokens") {
				cwExpr = "COALESCE(cache_write_tokens, 0)"
			}
			var lin, lcr, lcw int64
			var lmodel string
			if db.QueryRow(`SELECT COALESCE(model,''), COALESCE(input_tokens,0), `+crExpr+`, `+cwExpr+` FROM usage_ledger WHERE session_id = ? ORDER BY id DESC LIMIT 1`, s.id).Scan(&lmodel, &lin, &lcr, &lcw) == nil {
				if lmodel != "" {
					model = lmodel
				}
				if maxZero(lin)+maxZero(lcr)+maxZero(lcw) > 0 {
					anchor = maxZero(lin) + maxZero(lcr) + maxZero(lcw)
				}
			}
		}

		mRows, mErr := db.Query(`SELECT COALESCE(role,''), COALESCE(content_json,'') FROM messages WHERE session_id = ? ORDER BY id ASC`, s.id)
		if mErr != nil {
			return nil, mErr
		}
		toolNames := map[string]string{}
		for mRows.Next() {
			var role, contentRaw string
			if mRows.Scan(&role, &contentRaw) != nil {
				continue
			}
			var content interface{}
			if json.Unmarshal([]byte(contentRaw), &content) != nil {
				content = contentRaw
			}
			// Goose 内容块支持 text / toolRequest / toolResponse / thinking
			if arr, ok := content.([]interface{}); ok {
				for _, item := range arr {
					m, ok := item.(map[string]interface{})
					if !ok {
						continue
					}
					bt := strings.ToLower(strField(m, "type"))
					switch bt {
					case "toolrequest":
						id := strField(m, "id")
						tc := mapField(mapField(m, "toolCall"), "value")
						name := strField(tc, "name")
						if id != "" && name != "" {
							toolNames[id] = name
						}
						acc.addToolTokens(name, estimateTextTokens(name)+estimateAnyTokens(tc["arguments"]))
					case "toolresponse":
						id := strField(m, "id")
						name := toolNames[id]
						acc.addToolTokens(name, estimateAnyTokens(m["toolResult"]))
					case "thinking":
						acc.assistantReplies += estimateTextTokens(strField(m, "thinking"))
					default:
						classifyAnthropicBlocks(strings.ToLower(role), []interface{}{m}, toolNames, &acc)
					}
				}
			} else {
				classifyAnthropicBlocks(strings.ToLower(role), content, toolNames, &acc)
			}
		}
		if mrErr := mRows.Err(); mrErr != nil {
			_ = mRows.Close()
			return nil, mrErr
		}
		_ = mRows.Close()

		snap, ok := reconcileContextBreakdown(acc, anchor, true, apitypes.SessionContextBreakdown{
			Agent:     "goose",
			SessionID: s.id,
			Model:     model,
			Source:    apitypes.ContextBreakdownEstimated,
			UpdatedAt: s.updatedAt,
		})
		if ok {
			out = append(out, snap)
		}
	}
	return out, nil
}

// ParseHermesContextBreakdowns 从 Hermes state.db 的有效消息行估算上下文构成（纯文本估算，无逐次实报基线）。
func ParseHermesContextBreakdowns(dbPath string, cutoff time.Time) ([]apitypes.SessionContextBreakdown, error) {
	db, err := openReadOnlySQLite(dbPath)
	if err != nil {
		return nil, err
	}
	defer db.Close()
	hasSessions, err := sqliteTableExistsErr(db, "sessions")
	if err != nil {
		return nil, err
	}
	hasMessages, err := sqliteTableExistsErr(db, "messages")
	if err != nil {
		return nil, err
	}
	if !hasSessions || !hasMessages {
		return nil, nil
	}

	hasLastAct := sqliteColumnExists(db, "sessions", "last_activity_at")
	tsCol := "COALESCE(started_at, 0)"
	if hasLastAct {
		tsCol = "COALESCE(last_activity_at, started_at, 0)"
	}
	sRows, err := db.Query(`SELECT id, COALESCE(model, ''), ` + tsCol + ` FROM sessions`)
	if err != nil {
		return nil, err
	}
	type hSess struct {
		id, model string
		at        time.Time
	}
	var sessions []hSess
	for sRows.Next() {
		var sid, model string
		var ts float64
		if sRows.Scan(&sid, &model, &ts) != nil || strings.TrimSpace(sid) == "" {
			continue
		}
		at := hermesTimeFromUnixFloat(ts)
		if !cutoff.IsZero() && !at.IsZero() && at.Before(cutoff) {
			continue
		}
		sessions = append(sessions, hSess{id: strings.TrimSpace(sid), model: strings.TrimSpace(model), at: at})
	}
	if srErr := sRows.Err(); srErr != nil {
		_ = sRows.Close()
		return nil, srErr
	}
	_ = sRows.Close()

	hasActive := sqliteColumnExists(db, "messages", "active")
	hasCompressed := sqliteColumnExists(db, "messages", "_compressed_summary")
	hasDisplayKind := sqliteColumnExists(db, "messages", "display_kind")
	hasReasoning := sqliteColumnExists(db, "messages", "reasoning")
	hasToolCalls := sqliteColumnExists(db, "messages", "tool_calls")
	hasToolName := sqliteColumnExists(db, "messages", "tool_name")

	compExpr := "0"
	if hasCompressed {
		compExpr = "COALESCE(_compressed_summary, 0)"
	}
	dkExpr := "''"
	if hasDisplayKind {
		dkExpr = "COALESCE(display_kind, '')"
	}
	reExpr := "''"
	if hasReasoning {
		reExpr = "COALESCE(reasoning, '')"
	}
	tcExpr := "''"
	if hasToolCalls {
		tcExpr = "COALESCE(tool_calls, '')"
	}
	tnExpr := "''"
	if hasToolName {
		tnExpr = "COALESCE(tool_name, '')"
	}
	whereActive := ""
	if hasActive {
		whereActive = " AND active = 1"
	}

	var out []apitypes.SessionContextBreakdown
	for _, s := range sessions {
		q := `SELECT COALESCE(role,''), COALESCE(content,''), ` + compExpr + `, ` + dkExpr + `, ` + reExpr + `, ` + tcExpr + `, ` + tnExpr + `
FROM messages WHERE session_id = ?` + whereActive + ` ORDER BY id ASC`
		mRows, mErr := db.Query(q, s.id)
		if mErr != nil {
			return nil, mErr
		}
		var acc contextBucketAcc
		for mRows.Next() {
			var role, content, dk, reasoning, toolCalls, toolName string
			var compressed int
			if mRows.Scan(&role, &content, &compressed, &dk, &reasoning, &toolCalls, &toolName) != nil {
				continue
			}
			// Hermes 多模态内容带 \x00json: 前缀：解析为结构化 JSON 以折叠 base64 图片载荷，防止词元暴涨。
			var tok int64
			classifyText := content
			if strings.HasPrefix(content, "\x00json:") {
				rawJSON := strings.TrimPrefix(content, "\x00json:")
				var parsed interface{}
				if json.Unmarshal([]byte(rawJSON), &parsed) == nil {
					tok = estimateAnyTokens(parsed)
					classifyText = extractPlainText(parsed)
				} else {
					tok = estimateTextTokens(rawJSON)
					classifyText = rawJSON
				}
			} else {
				tok = estimateTextTokens(content)
			}
			if reasoning != "" {
				acc.assistantReplies += estimateTextTokens(reasoning)
			}
			if toolCalls != "" {
				acc.toolResults += estimateTextTokens(toolCalls)
			}
			if compressed != 0 {
				acc.compactionSummary += tok
				continue
			}
			lowDK := strings.ToLower(strings.TrimSpace(dk))
			if lowDK == "async_delegation_complete" || lowDK == "process_complete" || lowDK == "internal_notification" {
				acc.subagentNotices += tok
				continue
			}
			switch strings.ToLower(strings.TrimSpace(role)) {
			case "system":
				acc.systemPrompt += tok
			case "tool":
				acc.addToolTokens(toolName, tok)
			case "assistant":
				acc.assistantReplies += tok
			case "user":
				if isSubagentNotificationText(classifyText) {
					acc.subagentNotices += tok
				} else if isInjectedRulesText(classifyText) {
					acc.userRules += tok
				} else {
					acc.userMessages += tok
				}
			}
		}
		if mrErr := mRows.Err(); mrErr != nil {
			_ = mRows.Close()
			return nil, mrErr
		}
		_ = mRows.Close()

		// Hermes 缺乏逐次上下文输入快照，anchor 传 0 保留诚实纯文本估算。
		snap, ok := reconcileContextBreakdown(acc, 0, false, apitypes.SessionContextBreakdown{
			Agent:     "hermes",
			SessionID: s.id,
			Model:     s.model,
			Source:    apitypes.ContextBreakdownEstimated,
			UpdatedAt: s.at,
		})
		if ok {
			out = append(out, snap)
		}
	}
	return out, nil
}

// ==================== 统一路由入口 ====================

// extractContextSnapshotsForPath 按渠道类型为单文件或单数据库提取最新有效上下文构成快照。
// 若底层 SQLite 遇到短暂锁冲突或 I/O 错误会向上透传，调用方不得推进上下文游标。
func extractContextSnapshotsForPath(kind, path string, cutoff time.Time) ([]apitypes.SessionContextBreakdown, error) {
	var single *apitypes.SessionContextBreakdown
	var ok bool
	var err error

	switch kind {
	case "antigravity":
		single, ok, err = parseAntigravityContextBreakdownWithErr(path)
		if err != nil {
			return nil, err
		}
	case "openclaw-db":
		return ParseOpenClawContextBreakdowns(path, cutoff)
	case "openclaw-jsonl":
		single, ok = ParsePiFamilyContextBreakdown(path, "openclaw")
	case "claude":
		single, ok = ParseClaudeFamilyContextBreakdown(path, "claude")
	case "codebuddy", "workbuddy":
		single, ok = ParseClaudeFamilyContextBreakdown(path, kind)
	case "zcode-jsonl":
		single, ok = ParseClaudeFamilyContextBreakdown(path, "zcode")
	case "codex":
		single, ok = ParseCodexContextBreakdown(path)
	case "opencode-db":
		return ParseOpenCodeSchemaContextBreakdowns(path, "opencode", cutoff)
	case "kilo-db":
		return ParseOpenCodeSchemaContextBreakdowns(path, "kilo", cutoff)
	case "zcode-db":
		return ParseOpenCodeSchemaContextBreakdowns(path, "zcode", cutoff)
	case "copilot-state":
		single, ok = ParseCopilotContextBreakdown(path)
	case "pi", "omp", "omo":
		single, ok = ParsePiFamilyContextBreakdown(path, kind)
	case "dsh":
		single, ok = ParseDSHContextBreakdown(path)
	case "kimi":
		single, ok = ParseKimiContextBreakdown(path)
	case "gemini-json":
		single, ok = ParseGeminiSessionJSONContextBreakdown(path)
	case "gemini-jsonl":
		single, ok = ParseGeminiOrQwenJSONLContextBreakdown(path, "gemini")
	case "qwen":
		single, ok = ParseGeminiOrQwenJSONLContextBreakdown(path, "qwen")
	case "cline-ui":
		single, ok = ParseClineUIContextBreakdown(path, "cline")
	case "roo-ui":
		single, ok = ParseClineUIContextBreakdown(path, "roo")
	case "kilo-ui":
		single, ok = ParseClineUIContextBreakdown(path, "kilo")
	case "cline-cli":
		single, ok = ParseClineCLIContextBreakdown(path)
	case "goose-db":
		return ParseGooseContextBreakdowns(path, cutoff)
	case "hermes-db":
		return ParseHermesContextBreakdowns(path, cutoff)
	default:
		return nil, nil
	}

	if ok && single != nil {
		return []apitypes.SessionContextBreakdown{*single}, nil
	}
	return nil, nil
}

// supportsContextBreakdownKind 判断渠道类型是否支持提取上下文窗口构成快照。
func supportsContextBreakdownKind(kind string) bool {
	switch kind {
	case "antigravity", "openclaw-db", "openclaw-jsonl",
		"claude", "codebuddy", "workbuddy", "zcode-jsonl",
		"codex", "opencode-db", "kilo-db", "zcode-db",
		"copilot-state", "pi", "omp", "omo",
		"dsh", "kimi", "gemini-json", "gemini-jsonl", "qwen",
		"cline-ui", "roo-ui", "kilo-ui", "cline-cli",
		"goose-db", "hermes-db":
		return true
	default:
		return false
	}
}
