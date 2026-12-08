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

// CollectGeminiUsageFiles 收集 Gemini CLI 的单会话 JSON 与 headless JSONL 记录。
func CollectGeminiUsageFiles(roots []string) (jsonFiles []string, jsonlFiles []string) {
	seen := map[string]struct{}{}
	for _, root := range roots {
		if strings.TrimSpace(root) == "" {
			continue
		}
		_ = filepath.Walk(root, func(path string, info os.FileInfo, err error) error {
			if err != nil || info == nil || info.IsDir() {
				return nil
			}
			name := info.Name()
			low := strings.ToLower(name)
			if !strings.HasSuffix(low, ".json") && !strings.HasSuffix(low, ".jsonl") {
				return nil
			}
			inChats := strings.EqualFold(filepath.Base(filepath.Dir(path)), "chats")
			if !inChats && !strings.HasPrefix(low, "session-") {
				return nil
			}
			if _, dup := seen[path]; dup {
				return nil
			}
			seen[path] = struct{}{}
			if strings.HasSuffix(low, ".jsonl") {
				jsonlFiles = append(jsonlFiles, path)
			} else {
				jsonFiles = append(jsonFiles, path)
			}
			return nil
		})
	}
	return jsonFiles, jsonlFiles
}

// ParseGeminiSessionJSON 解析 Gemini CLI 单文件会话 JSON（文件可能被原地重写）。
func ParseGeminiSessionJSON(path string) ([]apitypes.UsageEvent, error) {
	data, err := os.ReadFile(path)
	if err != nil {
		return nil, err
	}
	info, _ := os.Stat(path)
	fallbackAt := time.Now().UTC()
	if info != nil {
		fallbackAt = info.ModTime().UTC()
	}

	var doc map[string]interface{}
	if err := json.Unmarshal(data, &doc); err != nil {
		return nil, err
	}
	sid := firstNonEmptyStr(
		strField(doc, "sessionId"),
		strField(doc, "session_id"),
		strings.TrimSuffix(filepath.Base(path), filepath.Ext(path)),
	)
	cwd := strings.TrimSpace(strField(doc, "cwd"))
	rawMsgs, _ := doc["messages"].([]interface{})
	var events []apitypes.UsageEvent
	for idx, raw := range rawMsgs {
		msg, ok := raw.(map[string]interface{})
		if !ok {
			continue
		}
		if ev, ok := buildGeminiEvent(msg, sid, "", cwd, idx, fallbackAt); ok {
			events = append(events, ev)
		}
	}
	return events, nil
}

// ParseGeminiUsageJSONL 按字节偏移续读 Gemini headless JSONL 会话日志。
func ParseGeminiUsageJSONL(path string, fromOffset int64, startModel, startCwd string) (events []apitypes.UsageEvent, newOffset int64, lastModel, lastCwd string, err error) {
	f, err := os.Open(path)
	if err != nil {
		return nil, fromOffset, startModel, startCwd, err
	}
	defer f.Close()
	info, err := f.Stat()
	if err != nil {
		return nil, fromOffset, startModel, startCwd, err
	}
	if fromOffset > info.Size() {
		fromOffset = 0
		startModel = ""
		startCwd = ""
	}
	if fromOffset > 0 {
		if _, err := f.Seek(fromOffset, io.SeekStart); err != nil {
			return nil, fromOffset, startModel, startCwd, err
		}
	}
	sid := strings.TrimSuffix(filepath.Base(path), filepath.Ext(path))
	lastModel = startModel
	lastCwd = startCwd
	r := bufio.NewReader(f)
	pos := fromOffset
	idx := 0
	for {
		line, readErr := r.ReadString('\n')
		if len(line) > 0 {
			pos += int64(len(line))
			trim := strings.TrimSpace(line)
			if trim != "" {
				var rec map[string]interface{}
				if json.Unmarshal([]byte(trim), &rec) == nil {
					if s := firstNonEmptyStr(strField(rec, "session_id"), strField(rec, "sessionId")); s != "" {
						sid = s
					}
					if c := strings.TrimSpace(strField(rec, "cwd")); c != "" {
						lastCwd = c
					}
					if strField(rec, "type") == "init" {
						if m := strField(rec, "model"); m != "" {
							lastModel = m
						}
					} else if ev, ok := buildGeminiEvent(rec, sid, lastModel, lastCwd, idx, info.ModTime().UTC()); ok {
						if ev.Model != "" && ev.Model != "unknown" {
							lastModel = ev.Model
						}
						events = append(events, ev)
					}
					idx++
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
			return events, pos, lastModel, lastCwd, readErr
		}
	}
	return events, pos, lastModel, lastCwd, nil
}

func buildGeminiEvent(msg map[string]interface{}, sid, modelHint, cwd string, idx int, fallbackAt time.Time) (apitypes.UsageEvent, bool) {
	toks := mapField(msg, "tokens")
	if toks == nil {
		toks = mapField(msg, "usageMetadata")
	}
	if toks == nil {
		return apitypes.UsageEvent{}, false
	}
	msgModel := strField(msg, "model")
	responseModel := firstNonEmptyStr(
		strField(msg, "modelVersion"),
		strField(msg, "responseModel"),
		strField(msg, "response_model"),
	)
	// Gemini CLI 会话消息上的 model 字段已记录响应 modelVersion（回落到会话级 modelHint 时不视为上游返回）。
	if responseModel == "" && msgModel != "" && !strings.EqualFold(msgModel, "unknown") {
		responseModel = msgModel
	}
	model := firstNonEmptyStr(msgModel, responseModel, modelHint)
	if model == "" {
		return apitypes.UsageEvent{}, false
	}
	rawIn := firstInt64Field(toks, "input", "prompt", "input_tokens", "prompt_tokens", "promptTokenCount")
	rawOut := firstInt64Field(toks, "output", "candidates", "output_tokens", "completion_tokens", "candidatesTokenCount")
	cached := firstInt64Field(toks, "cached", "cached_tokens", "cachedContentTokenCount")
	thoughts := firstInt64Field(toks, "thoughts", "reasoning", "thoughts_tokens", "thoughtsTokenCount")
	tool := firstInt64Field(toks, "tool", "tool_tokens")

	// Gemini 的 input 通常包含 cached；当 cached <= rawIn 时拆出非缓存输入，tool 计入输入。
	in := normalizeUncachedInput(rawIn, cached, 0, cached <= rawIn) + maxZero(tool)
	out := maxZero(rawOut)
	re := maxZero(thoughts)
	ch := maxZero(cached)
	if in == 0 && out == 0 && re == 0 && ch == 0 {
		return apitypes.UsageEvent{}, false
	}
	at := parseTimeField(msg, "timestamp")
	if at.IsZero() {
		at = fallbackAt
	}
	msgID := firstNonEmptyStr(strField(msg, "id"), "idx-"+itoa(int64(idx)))
	return apitypes.UsageEvent{
		DedupeKey:       "gemini:" + sid + ":" + msgID + ":" + itoa(at.UnixMilli()),
		Agent:           "gemini",
		Model:           model,
		ResponseModel:   responseModel,
		SessionID:       sid,
		Cwd:             cwd,
		OccurredAt:      at,
		InputTokens:     in,
		OutputTokens:    out,
		ReasoningTokens: re,
		CacheHitTokens:  ch,
	}, true
}

func firstInt64Field(m map[string]interface{}, keys ...string) int64 {
	for _, k := range keys {
		if _, exists := m[k]; exists {
			return int64Field(m, k)
		}
	}
	return 0
}

func maxZero(v int64) int64 {
	if v < 0 {
		return 0
	}
	return v
}
