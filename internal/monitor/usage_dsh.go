package monitor

import (
	"bufio"
	"encoding/json"
	"io"
	"os"
	"path/filepath"
	"strings"
	"time"

	"github.com/ynlea/agent-status/pkg/apitypes"
)

// CollectDSHUsageFiles 收集 DeepSeek Harness 会话日志（session*.jsonl 与 session*.jsonl.zstd）。
func CollectDSHUsageFiles(roots []string) []string {
	var out []string
	seen := map[string]struct{}{}
	for _, root := range roots {
		if strings.TrimSpace(root) == "" {
			continue
		}
		_ = filepath.Walk(root, func(path string, info os.FileInfo, err error) error {
			if err != nil || info == nil || info.IsDir() {
				return nil
			}
			low := strings.ToLower(info.Name())
			if !strings.HasPrefix(low, "session") {
				return nil
			}
			if !strings.HasSuffix(low, ".jsonl") && !strings.HasSuffix(low, ".jsonl.zstd") && !strings.HasSuffix(low, ".jsonl.zst") {
				return nil
			}
			if _, dup := seen[path]; dup {
				return nil
			}
			seen[path] = struct{}{}
			out = append(out, path)
			return nil
		})
	}
	return out
}

// ParseDSHUsageFile 解析 DeepSeek Harness 日志（自动识别 zstd 压缩或明文 JSONL）。
// 对分支会话按 seedLength 跳过父会话前缀，对同 (turn, step) 的重复结算按覆盖语义处理。
func ParseDSHUsageFile(path string) ([]apitypes.UsageEvent, error) {
	rc, _, err := openMaybeZstd(path)
	if err != nil {
		return nil, err
	}
	defer rc.Close()

	sid := filepath.Base(filepath.Dir(path))
	if sid == "" || sid == "." {
		sid = "unknown"
	}
	cwd := ""
	var seedLength int64
	fallbackModel := ""

	type slotRef struct {
		turn  int64
		step  int64
		index int
	}
	type stepKey struct {
		turn int64
		step int64
	}
	var lastSlot *slotRef
	stepStartMs := map[stepKey]int64{}
	turnStarted := map[int64]bool{}
	pendingUserTurn := false
	var events []apitypes.UsageEvent
	seen := map[string]struct{}{}

	r := bufio.NewReader(rc)
	for {
		line, readErr := r.ReadString('\n')
		trim := strings.TrimSpace(line)
		if trim != "" {
			var rec map[string]interface{}
			if json.Unmarshal([]byte(trim), &rec) == nil {
				evType := strField(rec, "type")
				data := mapField(rec, "data")
				switch evType {
				case "session":
					if s := strings.TrimSpace(strField(rec, "id")); s != "" {
						sid = s
					}
					if c := strings.TrimSpace(strField(rec, "cwd")); c != "" {
						cwd = c
					}
					if sl := int64Field(rec, "seedLength"); sl > 0 {
						seedLength = sl
					}
				case "request/header":
					if cfg := mapField(mapField(data, "header"), "config"); cfg != nil {
						if m := strings.TrimSpace(strField(cfg, "model")); m != "" {
							fallbackModel = m
						}
					}
				case "user/message":
					pendingUserTurn = true
				case "step/start":
					if _, hasTurn := data["turn"]; hasTurn {
						if _, hasStep := data["step"]; hasStep {
							if ts := int64Field(rec, "time"); ts > 0 {
								stepStartMs[stepKey{turn: int64Field(data, "turn"), step: int64Field(data, "step")}] = ts
							}
						}
					}
				case "llm/retry-started":
					rt := int64Field(data, "turn")
					rs := int64Field(data, "step")
					if ts := int64Field(rec, "time"); ts > 0 {
						stepStartMs[stepKey{turn: rt, step: rs}] = ts
					}
					if lastSlot != nil && lastSlot.turn == rt && lastSlot.step == rs {
						lastSlot = nil
					}
				case "assistant/message", "assistant/attempt", "compaction/summary":
					// 分支继承的父会话前缀事件必须跳过，避免跨文件重复统计。
					if seedLength > 0 {
						if _, hasSeq := rec["seq"]; hasSeq && int64Field(rec, "seq") < seedLength {
							break
						}
					}
					usage := dshUsageForEvent(data, evType)
					if usage == nil {
						break
					}
					in := maxZero(int64Field(usage, "inputTokens"))
					rawOut := maxZero(int64Field(usage, "outputTokens"))
					rawRe := maxZero(int64Field(usage, "reasoningTokens"))
					ch := maxZero(int64Field(usage, "cacheReadTokens"))
					cw := maxZero(int64Field(usage, "cacheWriteTokens"))
					// DSH 中 reasoningTokens 是 outputTokens 的子集，拆为非重叠桶避免计费翻倍。
					out, re := normalizeDisjointOutput(rawOut, rawRe, true)
					if in == 0 && out == 0 && re == 0 && ch == 0 && cw == 0 {
						break
					}
					tsMs := int64Field(rec, "time")
					if tsMs <= 0 {
						break
					}
					at := time.UnixMilli(tsMs).UTC()

					msg := mapField(data, "message")
					source := mapField(msg, "source")
					model := firstNonEmptyStr(
						dshServedModel(source),
						fallbackModel,
						"unknown",
					)

					isSummary := evType == "compaction/summary"
					isAttempt := evType == "assistant/attempt"
					kind := ""
					if isSummary {
						kind = "summary:"
					} else if isAttempt {
						kind = "attempt:"
					}
					ident := dshEventIdentity(rec, data, msg, sid, isSummary, isAttempt, tsMs)
					key := "dsh:" + kind + ident + ":" + itoa(tsMs) + ":" + model + ":" +
						itoa(in) + ":" + itoa(out) + ":" + itoa(ch) + ":" + itoa(cw) + ":" + itoa(re)
					if _, dup := seen[key]; dup {
						break
					}
					seen[key] = struct{}{}

					var durMs, ttftMs, streamMs int64
					var isTurnStart bool
					_, hasTurn := data["turn"]
					_, hasStep := data["step"]
					var startMs int64
					if hasTurn && hasStep {
						sk := stepKey{turn: int64Field(data, "turn"), step: int64Field(data, "step")}
						startMs = stepStartMs[sk]
						if startMs > 0 && tsMs > startMs && tsMs-startMs <= 3600*1000 {
							durMs = tsMs - startMs
						}
					}
					// 解析 DSH assistant/message 的 stream 分片首片时间，精准拆分首字延时与纯流式耗时。
					if firstChunkMs := dshFirstStreamTimeMs(data); firstChunkMs > 0 {
						if startMs > 0 && firstChunkMs >= startMs && firstChunkMs-startMs <= 3600*1000 {
							ttftMs = firstChunkMs - startMs
						}
						if tsMs > firstChunkMs && tsMs-firstChunkMs <= 3600*1000 {
							streamMs = tsMs - firstChunkMs
						}
					}
					if !isSummary && !isAttempt {
						if hasTurn {
							t := int64Field(data, "turn")
							if !turnStarted[t] {
								turnStarted[t] = true
								isTurnStart = true
							}
						} else if pendingUserTurn {
							isTurnStart = true
							pendingUserTurn = false
						}
					}
					ev := apitypes.UsageEvent{
						DedupeKey:        key,
						Agent:            "dsh",
						Model:            model,
						SessionID:        sid,
						Cwd:              cwd,
						OccurredAt:       at,
						InputTokens:      in,
						OutputTokens:     out,
						ReasoningTokens:  re,
						CacheWriteTokens: cw,
						CacheHitTokens:   ch,
						DurationMs:       durMs,
						TTFTMs:           ttftMs,
						StreamingMs:      streamMs,
						IsTurnStart:      isTurnStart,
					}
					if isSummary {
						events = append(events, ev)
						break
					}
					if hasTurn && hasStep {
						turn := int64Field(data, "turn")
						step := int64Field(data, "step")
						if lastSlot != nil && lastSlot.turn == turn && lastSlot.step == step {
							events[lastSlot.index] = ev
							break
						}
						idx := len(events)
						events = append(events, ev)
						lastSlot = &slotRef{turn: turn, step: step, index: idx}
					} else {
						events = append(events, ev)
						lastSlot = nil
					}
				}
			}
		}
		if readErr == io.EOF {
			break
		}
		if readErr != nil {
			// 允许损坏尾行前已解析出的有效事件落库。
			return events, nil
		}
	}
	return events, nil
}

// dshFirstStreamTimeMs 从 DSH assistant/message.stream 分片记录中提取最早的首片时间戳（Unix 毫秒）。
func dshFirstStreamTimeMs(data map[string]interface{}) int64 {
	if data == nil {
		return 0
	}
	rawStream, ok := data["stream"].([]interface{})
	if !ok || len(rawStream) == 0 {
		return 0
	}
	var earliest int64
	for _, item := range rawStream {
		m, ok := item.(map[string]interface{})
		if !ok {
			continue
		}
		ts := firstInt64Field(m, "time0", "time")
		if ts <= 0 {
			continue
		}
		if earliest == 0 || ts < earliest {
			earliest = ts
		}
	}
	return earliest
}

func dshUsageForEvent(data map[string]interface{}, evType string) map[string]interface{} {
	if data == nil {
		return nil
	}
	switch evType {
	case "assistant/message":
		if u := mapField(data, "usage"); u != nil {
			return u
		}
		return dshLastStreamUsage(data)
	case "assistant/attempt":
		return dshLastStreamUsage(data)
	case "compaction/summary":
		return mapField(data, "usage")
	default:
		return nil
	}
}

func dshLastStreamUsage(data map[string]interface{}) map[string]interface{} {
	stream, _ := data["stream"].([]interface{})
	for i := len(stream) - 1; i >= 0; i-- {
		rec, ok := stream[i].(map[string]interface{})
		if !ok || strField(rec, "type") != "chunk" {
			continue
		}
		chunk := mapField(rec, "chunk")
		if chunk != nil && strField(chunk, "type") == "usage" {
			if u := mapField(chunk, "usage"); u != nil {
				return u
			}
		}
	}
	return nil
}

func dshServedModel(source map[string]interface{}) string {
	if source == nil {
		return ""
	}
	if rs := mapField(source, "replayState"); rs != nil {
		if resp := mapField(rs, "response"); resp != nil {
			if m := strings.TrimSpace(strField(resp, "responseModel")); m != "" {
				return m
			}
		}
	}
	return strings.TrimSpace(strField(source, "model"))
}

func dshEventIdentity(rec, data, msg map[string]interface{}, sid string, isSummary, isAttempt bool, tsMs int64) string {
	if isAttempt {
		if id := firstNonEmptyStr(strField(data, "attemptId"), strField(data, "retryId")); id != "" {
			return "attempt-id:" + id
		}
		if _, hasSeq := rec["seq"]; hasSeq {
			return "attempt-session:" + sid + ":seq:" + itoa(int64Field(rec, "seq"))
		}
		return "attempt-session:" + sid + ":" + itoa(tsMs)
	}
	if id := strings.TrimSpace(strField(msg, "id")); id != "" {
		return "msg:" + id
	}
	if isSummary {
		if id := strings.TrimSpace(strField(data, "compactionId")); id != "" {
			return "cmp:" + id
		}
	}
	if _, hasSeq := rec["seq"]; hasSeq {
		return "seq:" + itoa(int64Field(rec, "seq"))
	}
	return "sid:" + sid
}
