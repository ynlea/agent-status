package monitor

import (
	"bufio"
	"encoding/json"
	"io"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"time"

	"github.com/ynlea/agent-status/pkg/apitypes"
)

// ParseClaudeUsageFile reads assistant usage lines from a Claude session JSONL.
// fromOffset is a byte offset; returns newly found events and the end offset.
func ParseClaudeUsageFile(path string, fromOffset int64) (events []apitypes.UsageEvent, newOffset int64, err error) {
	return ParseClaudeFamilyUsageFile(path, "claude", fromOffset)
}

// ParseClaudeFamilyUsageFile 解析 Claude Code 及其兼容派生（CodeBuddy / WorkBuddy）的 JSONL 日志。
func ParseClaudeFamilyUsageFile(path, agent string, fromOffset int64) (events []apitypes.UsageEvent, newOffset int64, err error) {
	agent = strings.ToLower(strings.TrimSpace(agent))
	if agent == "" {
		agent = "claude"
	}
	f, err := os.Open(path)
	if err != nil {
		return nil, fromOffset, err
	}
	defer f.Close()
	info, err := f.Stat()
	if err != nil {
		return nil, fromOffset, err
	}
	size := info.Size()
	if fromOffset > size {
		fromOffset = 0
	}
	if fromOffset > 0 {
		if _, err := f.Seek(fromOffset, io.SeekStart); err != nil {
			return nil, fromOffset, err
		}
	}
	seen := map[string]struct{}{}
	r := bufio.NewReader(f)
	var pos = fromOffset
	expectTurnStart := fromOffset == 0
	sessionTitle := ""
	for {
		line, err := r.ReadString('\n')
		if len(line) > 0 {
			pos += int64(len(line))
			trim := strings.TrimSpace(line)
			if trim != "" {
				if ev, userText, isUser, ok := parseClaudeFamilyLine(trim, path, agent); ok {
					if _, dup := seen[ev.DedupeKey]; !dup {
						seen[ev.DedupeKey] = struct{}{}
						if expectTurnStart {
							ev.IsTurnStart = true
							expectTurnStart = false
						}
						if ev.SessionTitle == "" && sessionTitle != "" {
							ev.SessionTitle = sessionTitle
						}
						events = append(events, ev)
					}
				} else if isUser {
					expectTurnStart = true
					if sessionTitle == "" && userText != "" {
						sessionTitle = cleanSessionTitleCandidate(userText, defaultSummaryRunes)
					}
				}
			}
		}
		if err == io.EOF {
			// incomplete trailing line without newline: do not advance past it
			if !strings.HasSuffix(line, "\n") && len(line) > 0 {
				pos -= int64(len(line))
			}
			break
		}
		if err != nil {
			return events, pos, err
		}
	}
	return events, pos, nil
}

func parseClaudeFamilyLine(line, path, agent string) (apitypes.UsageEvent, string, bool, bool) {
	var rec map[string]interface{}
	if err := json.Unmarshal([]byte(line), &rec); err != nil {
		return apitypes.UsageEvent{}, "", false, false
	}
	typ, _ := rec["type"].(string)
	msg, _ := rec["message"].(map[string]interface{})
	if typ == "user" || (msg != nil && strField(msg, "role") == "user") {
		userText := ""
		if _, isToolRes := rec["toolUseResult"]; !isToolRes {
			if isMeta, _ := rec["isMeta"].(bool); !isMeta && msg != nil {
				userText = claudeMessageText(msg)
			}
		}
		return apitypes.UsageEvent{}, userText, true, false
	}
	if typ != "assistant" && (msg == nil || strField(msg, "role") != "assistant") {
		// still allow usage nested under message without type
		if msg == nil {
			return apitypes.UsageEvent{}, "", false, false
		}
	}
	usage := mapField(msg, "usage")
	if usage == nil {
		usage, _ = rec["usage"].(map[string]interface{})
	}
	if usage == nil {
		return apitypes.UsageEvent{}, "", false, false
	}
	in := int64Field(usage, "input_tokens")
	out := int64Field(usage, "output_tokens")
	cw := int64Field(usage, "cache_creation_input_tokens")
	var cw1h int64
	if cc := mapField(usage, "cache_creation"); cc != nil {
		cw5m := maxZero(int64Field(cc, "ephemeral_5m_input_tokens"))
		cw1h = maxZero(int64Field(cc, "ephemeral_1h_input_tokens"))
		if cw == 0 {
			cw = cw5m + cw1h
		} else if cw1h > cw {
			cw = cw1h
		}
	}
	ch := int64Field(usage, "cache_read_input_tokens")
	if in == 0 && out == 0 && cw == 0 && ch == 0 {
		return apitypes.UsageEvent{}, "", false, false
	}
	msgModel := strField(msg, "model")
	model := msgModel
	if model == "" {
		model = strField(rec, "model")
	}
	if model == "" {
		model = "unknown"
	}
	responseModel := firstNonEmptyStr(
		strField(msg, "response_model"),
		strField(msg, "responseModel"),
		strField(rec, "response_model"),
		strField(rec, "responseModel"),
		strField(rec, "resolvedModel"),
	)
	// Claude Code 的 assistant.message.model 直接来源于 Anthropic 响应体，属于上游返回模型。
	if responseModel == "" && agent == "claude" && msgModel != "" && !strings.EqualFold(msgModel, "<synthetic>") && !strings.EqualFold(msgModel, "unknown") {
		responseModel = msgModel
	}
	mid := strField(msg, "id")
	if mid == "" {
		mid = strField(rec, "uuid")
	}
	if mid == "" {
		// fallback: path + timestamp + totals
		mid = filepath.Base(path) + ":" + strField(rec, "timestamp") + ":" + itoa(in) + ":" + itoa(out)
	}
	at := parseTimeField(rec, "timestamp")
	if at.IsZero() {
		at = time.Now().UTC()
	}
	sid := strField(rec, "sessionId")
	if sid == "" {
		sid = strings.TrimSuffix(filepath.Base(path), ".jsonl")
	}
	parentSID := firstNonEmptyStr(strField(rec, "parentSessionId"), strField(rec, "parent_session_id"))
	// Claude Code 子代理目录结构：<projects>/<proj>/<parent_sid>/subagents/agent-<id>.jsonl
	if strings.EqualFold(filepath.Base(filepath.Dir(path)), "subagents") {
		parentFromPath := filepath.Base(filepath.Dir(filepath.Dir(path)))
		if parentFromPath != "" && parentFromPath != "." && !strings.EqualFold(parentFromPath, "projects") {
			if parentSID == "" {
				parentSID = parentFromPath
			}
			if sid == "" || sid == parentSID {
				sid = strings.TrimSuffix(filepath.Base(path), ".jsonl")
			}
		}
	}
	if parentSID == sid {
		parentSID = ""
	}
	repCost := firstFloat64Field(rec, "costUSD", "cost_usd")
	if repCost <= 0 {
		repCost = firstFloat64Field(msg, "costUSD", "cost_usd")
	}
	durMs := maxZero(firstInt64Field(rec, "durationMs", "duration_ms"))
	return apitypes.UsageEvent{
		DedupeKey:          agent + ":" + mid,
		Agent:              agent,
		Model:              model,
		ResponseModel:      responseModel,
		SessionID:          sid,
		ParentSessionID:    parentSID,
		Cwd:                strings.TrimSpace(strField(rec, "cwd")),
		OccurredAt:         at,
		InputTokens:        in,
		OutputTokens:       out,
		CacheWriteTokens:   cw,
		CacheWrite1hTokens: cw1h,
		CacheHitTokens:     ch,
		ReportedCostUSD:    float64PtrIfPositive(repCost),
		DurationMs:         durMs,
	}, "", false, true
}

// codexTotalBaseline is the last seen total_token_usage counters for a rollout.
// Used so mid-file incremental reads can delta against the pre-cursor cumulative.
type codexTotalBaseline struct {
	Input     int64 `json:"input,omitempty"`
	Cached    int64 `json:"cached,omitempty"`
	Output    int64 `json:"output,omitempty"`
	Reasoning int64 `json:"reasoning,omitempty"`
	Valid     bool  `json:"valid,omitempty"`
}

func (b codexTotalBaseline) toPrevMap() map[string]int64 {
	if !b.Valid {
		return nil
	}
	// Only canonical cache key — dual-writing cache_read would make
	// deltaUsageFromPrev see a missing total field as a negative jump.
	return map[string]int64{
		"input_tokens":            b.Input,
		"cached_input_tokens":     b.Cached,
		"output_tokens":           b.Output,
		"reasoning_output_tokens": b.Reasoning,
	}
}

func baselineFromTotalMap(m map[string]interface{}) codexTotalBaseline {
	if m == nil {
		return codexTotalBaseline{}
	}
	cached := int64Field(m, "cached_input_tokens")
	if cached == 0 {
		cached = int64Field(m, "cache_read_input_tokens")
	}
	return codexTotalBaseline{
		Input:     int64Field(m, "input_tokens"),
		Cached:    cached,
		Output:    int64Field(m, "output_tokens"),
		Reasoning: int64Field(m, "reasoning_output_tokens"),
		Valid:     true,
	}
}

// codexTurnState 持久化 Codex 当前未结束轮次的计时归属状态，确保跨 5 秒扫描周期的
// 单步/多步轮次在后续 task_complete 到达时能准确回填首次调用计时，不丢弃也不错位归属。
type codexTurnState struct {
	ExpectTurnStart bool   `json:"expect_turn_start,omitempty"`
	EventCount      int    `json:"event_count,omitempty"`
	DedupeKey       string `json:"dedupe_key,omitempty"`
	Model           string `json:"model,omitempty"`
	SessionID       string `json:"session_id,omitempty"`
	ParentSessionID string `json:"parent_session_id,omitempty"`
	Cwd             string `json:"cwd,omitempty"`
	OccurredAtNs    int64  `json:"occurred_at_ns,omitempty"`
	InputTokens     int64  `json:"input_tokens,omitempty"`
	OutputTokens    int64  `json:"output_tokens,omitempty"`
	ReasoningTokens int64  `json:"reasoning_tokens,omitempty"`
	CacheHitTokens  int64  `json:"cache_hit_tokens,omitempty"`
	IsTurnStart     bool   `json:"is_turn_start,omitempty"`
	FirstTTFTMs     int64  `json:"first_ttft_ms,omitempty"`
	FirstDurationMs int64  `json:"first_duration_ms,omitempty"`
}

// ParseCodexUsageFile reads token_count events from a Codex rollout JSONL.
// Aligned with cc-switch: prefer total_token_usage session deltas; fall back to
// last_token_usage only when total is absent. Unchanged totals emit nothing.
// startModel / startTotal come from the usage cursor (empty → recover from prefix
// when fromOffset > 0).
// skipTokenEvents skips the first N token_count rows for emission only (still
// advances total baseline) — used to drop subagent parent-replay prefixes.
func ParseCodexUsageFile(path string, fromOffset int64, startModel string, startTotal codexTotalBaseline, skipTokenEvents int) (events []apitypes.UsageEvent, newOffset int64, lastModel string, lastTotal codexTotalBaseline, err error) {
	events, newOffset, lastModel, lastTotal, _, err = ParseCodexUsageFileWithState(path, fromOffset, startModel, startTotal, codexTurnState{}, skipTokenEvents)
	return
}

// ParseCodexUsageFileWithState 在增量解析 Codex rollout JSONL 时保留跨周期的轮次计时上下文。
func ParseCodexUsageFileWithState(path string, fromOffset int64, startModel string, startTotal codexTotalBaseline, startTurn codexTurnState, skipTokenEvents int) (events []apitypes.UsageEvent, newOffset int64, lastModel string, lastTotal codexTotalBaseline, nextTurn codexTurnState, err error) {
	f, err := os.Open(path)
	if err != nil {
		return nil, fromOffset, startModel, startTotal, startTurn, err
	}
	defer f.Close()
	info, err := f.Stat()
	if err != nil {
		return nil, fromOffset, startModel, startTotal, startTurn, err
	}
	size := info.Size()
	if fromOffset > size {
		// Truncated/replaced file: restart from 0 and drop stale total baseline.
		fromOffset = 0
		startTotal = codexTotalBaseline{}
		startTurn = codexTurnState{}
	}

	model := strings.TrimSpace(startModel)
	if model == "" {
		model = "unknown"
	}
	prevTotal := startTotal.toPrevMap()
	lastTotal = startTotal
	cwd := ""
	parentSID := ""
	sessionTitle := ""
	turnState := startTurn
	expectTurnStart := startTurn.ExpectTurnStart
	if fromOffset == 0 && startTurn.EventCount == 0 {
		expectTurnStart = true
	}

	needModel := fromOffset > 0 && isUnknownModel(model)
	needTotal := fromOffset > 0 && prevTotal == nil
	if needModel || needTotal {
		if needModel {
			if m, ok := recoverCodexModelPrefix(f, fromOffset); ok {
				model = m
			}
		}
		if needTotal {
			if t, ok := recoverCodexTotalPrefix(f, fromOffset); ok {
				prevTotal = t.toPrevMap()
				lastTotal = t
			}
		}
		if _, err := f.Seek(fromOffset, io.SeekStart); err != nil {
			return nil, fromOffset, model, lastTotal, turnState, err
		}
	} else if fromOffset > 0 {
		if _, err := f.Seek(fromOffset, io.SeekStart); err != nil {
			return nil, fromOffset, model, lastTotal, turnState, err
		}
	}

	r := bufio.NewReader(f)
	var pos = fromOffset
	tokenOrdinal := 0
	firstInBatchIdx := -1
	// skip only applies to full-file reads; mid-file cursors are already past replay.
	if fromOffset > 0 {
		skipTokenEvents = 0
	}
	for {
		line, err := r.ReadString('\n')
		if len(line) > 0 {
			pos += int64(len(line))
			trim := strings.TrimSpace(line)
			if trim == "" {
				goto next
			}
			var rec map[string]interface{}
			if json.Unmarshal([]byte(trim), &rec) != nil {
				goto next
			}
			typ, _ := rec["type"].(string)
			payload := mapField(rec, "payload")
			switch typ {
			case "session_meta":
				if c := strings.TrimSpace(strField(payload, "cwd")); c != "" {
					cwd = c
				}
				if p := codexParentFromSessionMeta(payload); p != "" {
					parentSID = p
				}
			case "turn_context":
				expectTurnStart = true
				turnState = codexTurnState{}
				firstInBatchIdx = -1
				if m := codexModelFromPayload(payload); m != "" {
					model = m
				}
				if c := strings.TrimSpace(strField(payload, "cwd")); c != "" {
					cwd = c
				}
			case "event_msg":
				evSubtype := strField(payload, "type")
				if evSubtype == "user_message" {
					expectTurnStart = true
					turnState = codexTurnState{}
					firstInBatchIdx = -1
					if sessionTitle == "" {
						if txt := cleanSessionTitleCandidate(strField(payload, "message"), defaultSummaryRunes); txt != "" {
							sessionTitle = txt
						}
					}
					break
				}
				if evSubtype == "task_complete" {
					// Codex task_complete 提供轮次级首字与耗时：首字精确归属本轮首次调用，耗时仅在单次调用轮次安全回填。
					if turnState.EventCount > 0 {
						ttftMs := maxZero(firstInt64Field(payload, "time_to_first_token_ms", "ttft_ms"))
						durMs := maxZero(firstInt64Field(payload, "duration_ms", "durationMs"))
						if firstInBatchIdx >= 0 && firstInBatchIdx < len(events) {
							if ttftMs > 0 && events[firstInBatchIdx].TTFTMs == 0 {
								events[firstInBatchIdx].TTFTMs = ttftMs
							}
							if turnState.EventCount == 1 && durMs > 0 && events[firstInBatchIdx].DurationMs == 0 {
								events[firstInBatchIdx].DurationMs = durMs
								if events[firstInBatchIdx].TTFTMs > 0 && durMs > events[firstInBatchIdx].TTFTMs {
									events[firstInBatchIdx].StreamingMs = durMs - events[firstInBatchIdx].TTFTMs
								}
							}
						} else if turnState.DedupeKey != "" {
							// 首条调用已在上一扫描周期上报：按原 DedupeKey 补发计时更新，由服务端 ON CONFLICT 合并回填。
							var updTTFT, updDur, updStream int64
							if ttftMs > 0 && turnState.FirstTTFTMs == 0 {
								updTTFT = ttftMs
							}
							if turnState.EventCount == 1 && durMs > 0 && turnState.FirstDurationMs == 0 {
								updDur = durMs
								effTTFT := updTTFT
								if effTTFT == 0 {
									effTTFT = turnState.FirstTTFTMs
								}
								if effTTFT > 0 && updDur > effTTFT {
									updStream = updDur - effTTFT
								}
							}
							if updTTFT > 0 || updDur > 0 {
								events = append(events, apitypes.UsageEvent{
									DedupeKey:       turnState.DedupeKey,
									Agent:           "codex",
									Model:           turnState.Model,
									SessionID:       turnState.SessionID,
									ParentSessionID: turnState.ParentSessionID,
									Cwd:             turnState.Cwd,
									OccurredAt:      time.Unix(0, turnState.OccurredAtNs).UTC(),
									InputTokens:     turnState.InputTokens,
									OutputTokens:    turnState.OutputTokens,
									ReasoningTokens: turnState.ReasoningTokens,
									CacheHitTokens:  turnState.CacheHitTokens,
									DurationMs:      updDur,
									TTFTMs:          updTTFT,
									StreamingMs:     updStream,
									IsTurnStart:     turnState.IsTurnStart,
								})
							}
						}
					}
					turnState = codexTurnState{}
					firstInBatchIdx = -1
					break
				}
				if evSubtype != "token_count" {
					break
				}
				infoM := mapField(payload, "info")
				if infoM == nil {
					break
				}
				last := mapField(infoM, "last_token_usage")
				total := mapField(infoM, "total_token_usage")
				if total == nil && last == nil {
					break
				}
				tokenOrdinal++
				inReplayPrefix := tokenOrdinal <= skipTokenEvents
				var usage map[string]interface{}
				// Prefer cumulative total deltas (cc-switch); last only if no total.
				if total != nil {
					usage = deltaUsageFromPrev(total, prevTotal)
					prevTotal = intMap(total)
					lastTotal = baselineFromTotalMap(total)
				} else if last != nil {
					usage = last
				} else {
					break
				}
				if usage == nil || inReplayPrefix {
					// Replay prefix: keep baseline, do not emit (cc-switch skip insert).
					break
				}
				if m := strField(infoM, "model"); m != "" {
					model = m
				}
				// Last resort: some rollouts put model only later; if still
				// unknown, keep prior model (may be recovered at start).
				rawIn := int64Field(usage, "input_tokens")
				cached := int64Field(usage, "cached_input_tokens")
				if cached == 0 {
					cached = int64Field(usage, "cache_read_input_tokens")
				}
				out := int64Field(usage, "output_tokens")
				reason := int64Field(usage, "reasoning_output_tokens")
				if rawIn < 0 || out < 0 || cached < 0 || reason < 0 {
					break
				}
				if cached > rawIn {
					cached = rawIn
				}
				billed := rawIn - cached
				if billed < 0 {
					billed = 0
				}
				if billed == 0 && out == 0 && reason == 0 && cached == 0 {
					break
				}
				at := parseTimeField(rec, "timestamp")
				if at.IsZero() {
					at = time.Now().UTC()
				}
				// stable-ish dedupe across re-reads
				totIn := int64Field(total, "input_tokens")
				totOut := int64Field(total, "output_tokens")
				key := "codex:" + filepath.Base(path) + ":" + at.UTC().Format(time.RFC3339Nano) + ":" + itoa(totIn) + "+" + itoa(totOut)
				if total == nil {
					key = "codex:" + filepath.Base(path) + ":" + at.UTC().Format(time.RFC3339Nano) + ":" + itoa(rawIn) + "+" + itoa(out)
				}
				sid := strings.TrimSuffix(strings.TrimPrefix(filepath.Base(path), "rollout-"), ".jsonl")
				evParent := parentSID
				if evParent == sid {
					evParent = ""
				}
				isTurn := expectTurnStart
				expectTurnStart = false
				if isTurn {
					turnState = codexTurnState{}
					firstInBatchIdx = -1
				}
				respModel := firstNonEmptyStr(
					strField(infoM, "served_model"),
					strField(infoM, "response_model"),
					strField(payload, "served_model"),
					strField(payload, "response_model"),
				)
				ev := apitypes.UsageEvent{
					DedupeKey:       key,
					Agent:           "codex",
					Model:           model,
					ResponseModel:   respModel,
					SessionID:       sid,
					ParentSessionID: evParent,
					SessionTitle:    sessionTitle,
					Cwd:             cwd,
					OccurredAt:      at,
					InputTokens:     billed,
					OutputTokens:    out,
					ReasoningTokens: reason,
					CacheHitTokens:  cached,
					IsTurnStart:     isTurn,
				}
				events = append(events, ev)
				if turnState.EventCount == 0 {
					firstInBatchIdx = len(events) - 1
					turnState = codexTurnState{
						EventCount:      1,
						DedupeKey:       ev.DedupeKey,
						Model:           ev.Model,
						SessionID:       ev.SessionID,
						ParentSessionID: ev.ParentSessionID,
						Cwd:             ev.Cwd,
						OccurredAtNs:    ev.OccurredAt.UTC().UnixNano(),
						InputTokens:     ev.InputTokens,
						OutputTokens:    ev.OutputTokens,
						ReasoningTokens: ev.ReasoningTokens,
						CacheHitTokens:  ev.CacheHitTokens,
						IsTurnStart:     ev.IsTurnStart,
					}
				} else {
					turnState.EventCount++
				}
			}
		}
	next:
		if err == io.EOF {
			if !strings.HasSuffix(line, "\n") && len(line) > 0 {
				pos -= int64(len(line))
			}
			break
		}
		if err != nil {
			turnState.ExpectTurnStart = expectTurnStart
			return events, pos, model, lastTotal, turnState, err
		}
	}
	turnState.ExpectTurnStart = expectTurnStart
	return events, pos, model, lastTotal, turnState, nil
}

func isUnknownModel(m string) bool {
	m = strings.TrimSpace(m)
	return m == "" || strings.EqualFold(m, "unknown")
}

func codexParentFromSessionMeta(payload map[string]interface{}) string {
	if payload == nil {
		return ""
	}
	if p := firstNonEmptyStr(strField(payload, "parent_thread_id"), strField(payload, "forked_from_id")); p != "" {
		return p
	}
	if src := mapField(payload, "source"); src != nil {
		if sub := mapField(src, "subagent"); sub != nil {
			if spawn := mapField(sub, "thread_spawn"); spawn != nil {
				if p := strings.TrimSpace(strField(spawn, "parent_thread_id")); p != "" {
					return p
				}
			}
		}
	}
	return ""
}

func codexModelFromPayload(payload map[string]interface{}) string {
	if m := strField(payload, "model"); m != "" {
		return m
	}
	if ts := mapField(payload, "thread_settings"); ts != nil {
		if m := strField(ts, "model"); m != "" {
			return m
		}
		if cm := mapField(ts, "collaboration_mode"); cm != nil {
			if settings := mapField(cm, "settings"); settings != nil {
				if m := strField(settings, "model"); m != "" {
					return m
				}
			}
		}
	}
	if cm := mapField(payload, "collaboration_mode"); cm != nil {
		if settings := mapField(cm, "settings"); settings != nil {
			if m := strField(settings, "model"); m != "" {
				return m
			}
		}
	}
	return ""
}

// recoverCodexModelPrefix scans [0, until) for the last turn_context model.
func recoverCodexModelPrefix(f *os.File, until int64) (string, bool) {
	if until <= 0 {
		return "", false
	}
	if _, err := f.Seek(0, io.SeekStart); err != nil {
		return "", false
	}
	r := bufio.NewReader(f)
	var pos int64
	model := ""
	for pos < until {
		line, err := r.ReadString('\n')
		if len(line) == 0 && err != nil {
			break
		}
		pos += int64(len(line))
		if pos > until {
			// line crossed the cursor boundary; ignore this incomplete-at-cursor line
			break
		}
		trim := strings.TrimSpace(line)
		if trim == "" {
			if err != nil {
				break
			}
			continue
		}
		var rec map[string]interface{}
		if json.Unmarshal([]byte(trim), &rec) != nil {
			if err != nil {
				break
			}
			continue
		}
		if typ, _ := rec["type"].(string); typ == "turn_context" {
			if m := codexModelFromPayload(mapField(rec, "payload")); m != "" {
				model = m
			}
		}
		if err != nil {
			break
		}
	}
	if model == "" {
		return "", false
	}
	return model, true
}

// recoverCodexTotalPrefix scans [0, until) for the last total_token_usage baseline.
func recoverCodexTotalPrefix(f *os.File, until int64) (codexTotalBaseline, bool) {
	if until <= 0 {
		return codexTotalBaseline{}, false
	}
	if _, err := f.Seek(0, io.SeekStart); err != nil {
		return codexTotalBaseline{}, false
	}
	r := bufio.NewReader(f)
	var pos int64
	var found codexTotalBaseline
	for pos < until {
		line, err := r.ReadString('\n')
		if len(line) == 0 && err != nil {
			break
		}
		pos += int64(len(line))
		if pos > until {
			break
		}
		trim := strings.TrimSpace(line)
		if trim == "" {
			if err != nil {
				break
			}
			continue
		}
		var rec map[string]interface{}
		if json.Unmarshal([]byte(trim), &rec) != nil {
			if err != nil {
				break
			}
			continue
		}
		if typ, _ := rec["type"].(string); typ == "event_msg" {
			payload := mapField(rec, "payload")
			if strField(payload, "type") == "token_count" {
				if total := mapField(mapField(payload, "info"), "total_token_usage"); total != nil {
					found = baselineFromTotalMap(total)
				}
			}
		}
		if err != nil {
			break
		}
	}
	if !found.Valid {
		return codexTotalBaseline{}, false
	}
	return found, true
}

func intMap(m map[string]interface{}) map[string]int64 {
	out := map[string]int64{}
	for k := range m {
		out[k] = int64Field(m, k)
	}
	return out
}

func deltaUsageFromPrev(total map[string]interface{}, prev map[string]int64) map[string]interface{} {
	if prev == nil {
		return total
	}
	// Normalize cache aliases so prev/total compare the same dimension.
	prevCached := prev["cached_input_tokens"]
	if prevCached == 0 {
		prevCached = prev["cache_read_input_tokens"]
	}
	curCached := int64Field(total, "cached_input_tokens")
	if curCached == 0 {
		curCached = int64Field(total, "cache_read_input_tokens")
	}
	out := map[string]interface{}{}
	// Saturating sub (cc-switch style). Never re-emit the full cumulative on a
	// temporary total dip — that was double-counting whole sessions.
	for _, k := range []string{"input_tokens", "output_tokens", "reasoning_output_tokens", "total_tokens"} {
		t := int64Field(total, k)
		d := t - prev[k]
		if d < 0 {
			d = 0
		}
		out[k] = d
	}
	dCache := curCached - prevCached
	if dCache < 0 {
		dCache = 0
	}
	out["cached_input_tokens"] = dCache
	return out
}

func mapField(m map[string]interface{}, key string) map[string]interface{} {
	if m == nil {
		return nil
	}
	v, _ := m[key].(map[string]interface{})
	return v
}

func strField(m map[string]interface{}, key string) string {
	if m == nil {
		return ""
	}
	switch v := m[key].(type) {
	case string:
		return v
	default:
		return ""
	}
}

func int64Field(m map[string]interface{}, key string) int64 {
	if m == nil {
		return 0
	}
	switch v := m[key].(type) {
	case float64:
		return int64(v)
	case int64:
		return v
	case int:
		return int64(v)
	case json.Number:
		n, _ := v.Int64()
		return n
	case string:
		n, _ := strconv.ParseInt(v, 10, 64)
		return n
	default:
		return 0
	}
}

func parseTimeField(m map[string]interface{}, key string) time.Time {
	if m == nil {
		return time.Time{}
	}
	switch v := m[key].(type) {
	case string:
		if t, err := time.Parse(time.RFC3339Nano, v); err == nil {
			return t.UTC()
		}
		if t, err := time.Parse(time.RFC3339, v); err == nil {
			return t.UTC()
		}
	case float64:
		// seconds or ms
		if v > 1e12 {
			return time.UnixMilli(int64(v)).UTC()
		}
		return time.Unix(int64(v), 0).UTC()
	}
	return time.Time{}
}

func itoa(n int64) string {
	return strconv.FormatInt(n, 10)
}

// CollectClaudeUsageFiles lists session jsonl under projects dir.
func CollectClaudeUsageFiles(projectsDir string) ([]string, error) {
	var out []string
	if projectsDir == "" {
		return out, nil
	}
	err := filepath.Walk(projectsDir, func(path string, info os.FileInfo, err error) error {
		if err != nil {
			return nil
		}
		if info.IsDir() {
			return nil
		}
		if strings.HasSuffix(info.Name(), ".jsonl") {
			out = append(out, path)
		}
		return nil
	})
	return out, err
}

// CollectCodexUsageFiles lists rollout jsonl under sessions + archived.
func CollectCodexUsageFiles(sessionsDir string) ([]string, error) {
	var out []string
	roots := []string{sessionsDir}
	// sibling archived_sessions
	if sessionsDir != "" {
		roots = append(roots, filepath.Join(filepath.Dir(sessionsDir), "archived_sessions"))
	}
	for _, root := range roots {
		_ = filepath.Walk(root, func(path string, info os.FileInfo, err error) error {
			if err != nil || info == nil || info.IsDir() {
				return nil
			}
			name := info.Name()
			if strings.HasPrefix(name, "rollout-") && strings.HasSuffix(name, ".jsonl") {
				out = append(out, path)
			}
			return nil
		})
	}
	return out, nil
}

