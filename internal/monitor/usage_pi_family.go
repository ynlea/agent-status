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

// ParsePiUsageFile 保持对现有测试与调用方兼容，按 pi 渠道解析会话日志。
func ParsePiUsageFile(path string, fromOffset int64, startModel string) (events []apitypes.UsageEvent, newOffset int64, lastModel string, err error) {
	events, newOffset, lastModel, _, err = ParsePiFamilyUsageFile(path, "pi", fromOffset, startModel, "")
	return events, newOffset, lastModel, err
}

// ParsePiFamilyUsageFile 解析 Pi 生态共享格式（pi / omp / omo），支持字节偏移增量续读与 cwd 延续。
func ParsePiFamilyUsageFile(path, agent string, fromOffset int64, startModel, startCwd string) (events []apitypes.UsageEvent, newOffset int64, lastModel, lastCwd string, err error) {
	if agent == "" {
		agent = "pi"
	}
	f, err := os.Open(path)
	if err != nil {
		return nil, fromOffset, startModel, startCwd, err
	}
	defer f.Close()
	info, err := f.Stat()
	if err != nil {
		return nil, fromOffset, startModel, startCwd, err
	}
	size := info.Size()
	if fromOffset > size {
		fromOffset = 0
		startModel = ""
		startCwd = ""
	}
	if fromOffset > 0 {
		if _, err := f.Seek(fromOffset, io.SeekStart); err != nil {
			return nil, fromOffset, startModel, startCwd, err
		}
	}
	lastModel = startModel
	lastCwd = startCwd
	sessionID := piSessionIDFromPath(path)
	seen := map[string]struct{}{}
	r := bufio.NewReader(f)
	var pos = fromOffset
	expectTurnStart := fromOffset == 0
	for {
		line, readErr := r.ReadString('\n')
		if len(line) > 0 {
			pos += int64(len(line))
			trim := strings.TrimSpace(line)
			if trim != "" {
				if ev, isUser, ok := parsePiFamilyLineWithTurn(trim, path, agent, &sessionID, &lastModel, &lastCwd); ok {
					if _, dup := seen[ev.DedupeKey]; !dup {
						seen[ev.DedupeKey] = struct{}{}
						if expectTurnStart {
							ev.IsTurnStart = true
							expectTurnStart = false
						}
						events = append(events, ev)
					}
				} else if isUser {
					expectTurnStart = true
				}
			}
		}
		if readErr == io.EOF {
			// 未落盘完整行不推进偏移量，等下一轮补全后再读。
			if !strings.HasSuffix(line, "\n") && len(line) > 0 {
				pos -= int64(len(line))
			}
			break
		}
		if readErr != nil {
			return events, pos, lastModel, lastCwd, readErr
		}
	}
	return events, pos, lastModel, lastCwd, nil
}

// parsePiFamilyLine 解析单条 Pi 家族记录（供 pi / omp / omo / openclaw 复用）。
func parsePiFamilyLine(line, path, agent string, sessionID, lastModel, lastCwd *string) (apitypes.UsageEvent, bool) {
	ev, _, ok := parsePiFamilyLineWithTurn(line, path, agent, sessionID, lastModel, lastCwd)
	return ev, ok
}

func parsePiFamilyLineWithTurn(line, path, agent string, sessionID, lastModel, lastCwd *string) (apitypes.UsageEvent, bool, bool) {
	var rec map[string]interface{}
	if err := json.Unmarshal([]byte(line), &rec); err != nil {
		return apitypes.UsageEvent{}, false, false
	}
	typ, _ := rec["type"].(string)
	if typ == "session" {
		if c := strings.TrimSpace(strField(rec, "cwd")); c != "" {
			*lastCwd = c
		}
		if sid := strings.TrimSpace(strField(rec, "id")); sid != "" && agent != "pi" {
			// pi 维持文件名提取 session_id 的既有契约以与扩展对齐；其他衍生版优先取首行 session.id。
			*sessionID = sid
		}
		return apitypes.UsageEvent{}, false, false
	}
	var usage map[string]interface{}
	var msg map[string]interface{}
	model := ""
	switch typ {
	case "message":
		msg = mapField(rec, "message")
		role := strField(msg, "role")
		if role == "user" {
			return apitypes.UsageEvent{}, true, false
		}
		if role != "assistant" && role != "toolResult" {
			return apitypes.UsageEvent{}, false, false
		}
		model = strField(msg, "model")
		usage = mapField(msg, "usage")
	case "compaction":
		usage = mapField(rec, "usage")
	default:
		return apitypes.UsageEvent{}, false, false
	}
	if usage == nil {
		return apitypes.UsageEvent{}, false, false
	}
	in := int64Field(usage, "input")
	if in == 0 {
		in = int64Field(usage, "inputTokens")
	}
	rawOut := int64Field(usage, "output")
	if rawOut == 0 {
		rawOut = int64Field(usage, "outputTokens")
	}
	cw := int64Field(usage, "cacheWrite")
	if cw == 0 {
		cw = int64Field(usage, "cacheWriteTokens")
	}
	ch := int64Field(usage, "cacheRead")
	if ch == 0 {
		ch = int64Field(usage, "cacheReadTokens")
	}
	rawRe := int64Field(usage, "reasoning")
	if rawRe == 0 {
		rawRe = int64Field(usage, "reasoningTokens")
	}
	if in == 0 && rawOut == 0 && cw == 0 && ch == 0 && rawRe == 0 {
		return apitypes.UsageEvent{}, false, false
	}

	// omp / omo 中 reasoningTokens 是 output 的子集，拆为非重叠桶防止费用和输出总量重复计数；
	// 保持已有 pi 渠道原始口径不变以兼容现有回归测试。
	reasoningSubset := rawRe > 0 && (agent == "omp" || agent == "omo")
	out, re := normalizeDisjointOutput(rawOut, rawRe, reasoningSubset)

	if model == "" {
		model = *lastModel
	} else {
		*lastModel = model
	}
	if model == "" {
		model = "unknown"
	}

	id := ""
	if typ == "message" {
		if ts, ok := msg["timestamp"].(float64); ok && ts > 0 {
			id = strconv.FormatInt(int64(ts), 10)
		}
	}
	if id == "" {
		id = strField(rec, "id")
	}
	if id == "" {
		id = strField(rec, "timestamp")
	}
	at := parseTimeField(rec, "timestamp")
	if at.IsZero() && msg != nil {
		at = parseTimeField(msg, "timestamp")
	}
	if at.IsZero() {
		at = time.Now().UTC()
	}

	sid := *sessionID
	if sid == "" {
		sid = piSessionIDFromPath(path)
	}
	var dedupeKey string
	if agent == "openclaw" {
		// OpenClaw 在 SQLite 与历史 JSONL 间可能并存同一会话，使用跨存储稳定主键防迁移重算。
		dedupeKey = "openclaw:" + sid + ":" + id
	} else {
		dedupeKey = agent + ":" + filepath.Base(path) + ":" + id
	}
	var durMs, ttftMs, streamMs int64
	if msg != nil {
		durMs = maxZero(firstInt64Field(msg, "duration", "durationMs", "duration_ms"))
		ttftMs = maxZero(firstInt64Field(msg, "ttft", "ttftMs", "ttft_ms"))
	}
	if durMs == 0 {
		durMs = maxZero(firstInt64Field(rec, "duration", "durationMs", "duration_ms"))
	}
	if ttftMs == 0 {
		ttftMs = maxZero(firstInt64Field(rec, "ttft", "ttftMs", "ttft_ms"))
	}
	if durMs > 0 && ttftMs > 0 && durMs > ttftMs {
		streamMs = durMs - ttftMs
	}
	responseModel := firstNonEmptyStr(
		strField(msg, "responseModel"),
		strField(msg, "response_model"),
		strField(rec, "responseModel"),
		strField(rec, "response_model"),
	)
	if responseModel == "" && agent == "openclaw" {
		if m := strField(msg, "model"); m != "" && !strings.EqualFold(m, "unknown") {
			responseModel = m
		}
	}
	return apitypes.UsageEvent{
		DedupeKey:        dedupeKey,
		Agent:            agent,
		Model:            model,
		ResponseModel:    responseModel,
		SessionID:        sid,
		Cwd:              *lastCwd,
		OccurredAt:       at,
		InputTokens:      in,
		OutputTokens:     out,
		ReasoningTokens:  re,
		CacheWriteTokens: cw,
		CacheHitTokens:   ch,
		DurationMs:       durMs,
		TTFTMs:           ttftMs,
		StreamingMs:      streamMs,
	}, false, true
}

// piSessionIDFromPath 从 <timestamp>_<uuid>.jsonl 文件名中提取会话标识。
func piSessionIDFromPath(path string) string {
	stem := strings.TrimSuffix(filepath.Base(path), ".jsonl")
	if i := strings.LastIndex(stem, "_"); i >= 0 && i < len(stem)-1 {
		return stem[i+1:]
	}
	return stem
}

// CollectPiUsageFiles 递归列出单个目录下的 .jsonl 会话文件。
func CollectPiUsageFiles(sessionsDir string) ([]string, error) {
	return collectJSONLFilesUnder([]string{sessionsDir}), nil
}

func collectJSONLFilesUnder(roots []string) []string {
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
			if !strings.HasSuffix(strings.ToLower(info.Name()), ".jsonl") {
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
