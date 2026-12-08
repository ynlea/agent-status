package monitor

import (
	"bufio"
	"encoding/json"
	"io"
	"math"
	"os"
	"path/filepath"
	"sort"
	"strconv"
	"strings"
	"time"

	"github.com/ynlea/agent-status/pkg/apitypes"
)

var otelSupportedAgents = []string{"qwen", "gemini", "codex", "copilot", "claude"}

// DiscoverLocalOtelFiles 发现可选的本地 OTel 遥测导出文件（自动探测各工具配置 + monitor.json 手动覆盖）。
// 仅返回本机真实存在的文件路径，未配置时静默跳过。
func DiscoverLocalOtelFiles(cfg *Config) map[string][]string {
	home, _ := os.UserHomeDir()
	return discoverLocalOtelFilesWithHome(home, cfg, os.Getenv, cfg != nil && cfg.usageAutoDiscover)
}

func discoverLocalOtelFilesWithHome(
	home string,
	cfg *Config,
	getenv func(string) string,
	autoDiscover bool,
) map[string][]string {
	out := map[string][]string{}
	seen := map[string]map[string]struct{}{}
	addCandidate := func(agent, rawPath string) {
		agent = strings.ToLower(strings.TrimSpace(agent))
		rawPath = strings.TrimSpace(rawPath)
		if agent == "" || rawPath == "" {
			return
		}
		if cfg != nil && cfg.UsageAgentDisabled(agent) {
			return
		}
		p := expandTildePath(home, rawPath)
		info, err := os.Stat(p)
		if err != nil {
			return
		}
		if seen[agent] == nil {
			seen[agent] = map[string]struct{}{}
		}
		addFile := func(fp string) {
			if _, dup := seen[agent][fp]; dup {
				return
			}
			seen[agent][fp] = struct{}{}
			out[agent] = append(out[agent], fp)
		}
		if !info.IsDir() {
			addFile(p)
			return
		}
		_ = filepath.Walk(p, func(path string, fi os.FileInfo, walkErr error) error {
			if walkErr != nil || fi == nil || fi.IsDir() {
				return nil
			}
			lower := strings.ToLower(fi.Name())
			if strings.HasSuffix(lower, ".jsonl") || strings.HasSuffix(lower, ".log") || strings.HasSuffix(lower, ".json") {
				addFile(path)
			}
			return nil
		})
	}

	// 1. monitor.json 手动覆盖（支持 otel_files 与 usage_dirs["<agent>-otel"]）
	if cfg != nil {
		type otelCand struct {
			agent string
			path  string
		}
		var cands []otelCand
		cfg.mu.RLock()
		for ag, p := range cfg.OtelFiles {
			cands = append(cands, otelCand{agent: ag, path: p})
		}
		for k, p := range cfg.UsageDirs {
			lk := strings.ToLower(strings.TrimSpace(k))
			if strings.HasSuffix(lk, "-otel") && p != "" {
				if ag := strings.TrimSuffix(lk, "-otel"); ag != "" {
					cands = append(cands, otelCand{agent: ag, path: p})
				}
			}
		}
		cfg.mu.RUnlock()
		for _, c := range cands {
			addCandidate(c.agent, c.path)
		}
	}

	// 2. 自动读取各工具本地配置文件与标准环境变量
	if autoDiscover {
		if getenv != nil {
			addCandidate("qwen", getenv("QWEN_TELEMETRY_OUTFILE"))
			addCandidate("gemini", getenv("GEMINI_TELEMETRY_OUTFILE"))
			addCandidate("codex", getenv("CODEX_OTEL_FILE"))
			addCandidate("copilot", getenv("COPILOT_OTEL_FILE_EXPORTER_PATH"))
			addCandidate("claude", getenv("CLAUDE_OTEL_FILE"))
		}
		if home != "" {
			if p := readTelemetryOutfileFromJSON(filepath.Join(home, ".qwen", "settings.json")); p != "" {
				addCandidate("qwen", p)
			}
			if p := readTelemetryOutfileFromJSON(filepath.Join(home, ".gemini", "settings.json")); p != "" {
				addCandidate("gemini", p)
			}
			if p := readCodexOtelFileFromTOML(filepath.Join(home, ".codex", "config.toml")); p != "" {
				addCandidate("codex", p)
			}
		}
	}

	for ag := range out {
		sort.Strings(out[ag])
	}
	return out
}

func expandTildePath(home, p string) string {
	p = strings.TrimSpace(p)
	if home == "" || !strings.HasPrefix(p, "~") {
		return p
	}
	if p == "~" {
		return home
	}
	if strings.HasPrefix(p, "~/") || strings.HasPrefix(p, "~\\") {
		return filepath.Join(home, p[2:])
	}
	return p
}

func readTelemetryOutfileFromJSON(path string) string {
	data, err := os.ReadFile(path)
	if err != nil || len(data) == 0 {
		return ""
	}
	var root map[string]interface{}
	if json.Unmarshal(data, &root) != nil {
		return ""
	}
	tel := mapField(root, "telemetry")
	if tel == nil {
		return ""
	}
	if enabled, ok := tel["enabled"].(bool); ok && !enabled {
		return ""
	}
	return firstNonEmptyStr(strField(tel, "outfile"), strField(tel, "outFile"), strField(tel, "file"))
}

// readCodexOtelFileFromTOML 轻量解析 ~/.codex/config.toml 中 [otel] / [otel.*] 段落的本地导出文件路径。
func readCodexOtelFileFromTOML(path string) string {
	data, err := os.ReadFile(path)
	if err != nil || len(data) == 0 {
		return ""
	}
	inOtel := false
	sc := bufio.NewScanner(strings.NewReader(string(data)))
	for sc.Scan() {
		line := strings.TrimSpace(sc.Text())
		if idx := strings.IndexByte(line, '#'); idx >= 0 {
			line = strings.TrimSpace(line[:idx])
		}
		if line == "" {
			continue
		}
		if strings.HasPrefix(line, "[") && strings.HasSuffix(line, "]") {
			sec := strings.ToLower(strings.TrimSpace(line[1 : len(line)-1]))
			inOtel = sec == "otel" || strings.HasPrefix(sec, "otel.")
			continue
		}
		if !inOtel {
			continue
		}
		eq := strings.IndexByte(line, '=')
		if eq <= 0 {
			continue
		}
		key := strings.ToLower(strings.TrimSpace(line[:eq]))
		val := strings.TrimSpace(line[eq+1:])
		if key == "outfile" || key == "file" || key == "file_path" || key == "path" {
			val = strings.Trim(val, `"'`)
			if val != "" {
				return val
			}
		}
	}
	return ""
}

// ParseOtelTimingFile 按字节偏移增量解析本地 OTel JSONL 导出文件，返回仅供绑定的计时补丁。
func ParseOtelTimingFile(path, agent string, fromOffset int64) (patches []apitypes.UsageTimingPatch, newOffset int64, err error) {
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
	fallbackAt := info.ModTime().UTC()
	for {
		line, readErr := r.ReadString('\n')
		if len(line) > 0 {
			trim := strings.TrimSpace(line)
			if readErr == io.EOF && !strings.HasSuffix(line, "\n") {
				// 文件末尾无换行：仅当已是完整有效 JSON（或纯空白）时消费并推进偏移，
				// 若仍处于写入中的半截 JSON 则保持偏移不变等待下轮读取，严防重复上报。
				if trim == "" {
					pos += int64(len(line))
				} else if strings.HasPrefix(trim, "{") && json.Valid([]byte(trim)) {
					pos += int64(len(line))
					patches = append(patches, extractOtelPatchesFromLine(trim, agent, fallbackAt)...)
				}
				break
			}
			pos += int64(len(line))
			if trim != "" && strings.HasPrefix(trim, "{") {
				patches = append(patches, extractOtelPatchesFromLine(trim, agent, fallbackAt)...)
			}
		}
		if readErr == io.EOF {
			break
		}
		if readErr != nil {
			return patches, pos, readErr
		}
	}
	return patches, pos, nil
}

func extractOtelPatchesFromLine(line, agent string, fallbackAt time.Time) []apitypes.UsageTimingPatch {
	var rec map[string]interface{}
	if json.Unmarshal([]byte(line), &rec) != nil {
		return nil
	}
	var out []apitypes.UsageTimingPatch
	// 1. OTLP resourceSpans / resourceLogs 嵌套格式
	if rsList, ok := rec["resourceSpans"].([]interface{}); ok {
		for _, rsRaw := range rsList {
			rs, _ := rsRaw.(map[string]interface{})
			ssList, _ := rs["scopeSpans"].([]interface{})
			for _, ssRaw := range ssList {
				ss, _ := ssRaw.(map[string]interface{})
				spans, _ := ss["spans"].([]interface{})
				for _, spRaw := range spans {
					sp, _ := spRaw.(map[string]interface{})
					if p, ok := extractTimingPatchFromRecord(sp, otelAttrMap(sp), agent, fallbackAt); ok {
						out = append(out, p)
					}
				}
			}
		}
	}
	if rlList, ok := rec["resourceLogs"].([]interface{}); ok {
		for _, rlRaw := range rlList {
			rl, _ := rlRaw.(map[string]interface{})
			slList, _ := rl["scopeLogs"].([]interface{})
			for _, slRaw := range slList {
				sl, _ := slRaw.(map[string]interface{})
				logs, _ := sl["logRecords"].([]interface{})
				for _, lrRaw := range logs {
					lr, _ := lrRaw.(map[string]interface{})
					if p, ok := extractTimingPatchFromRecord(lr, otelAttrMap(lr), agent, fallbackAt); ok {
						out = append(out, p)
					}
				}
			}
		}
	}
	if len(out) > 0 {
		return out
	}
	// 2. 扁平单行 span / log JSON
	if p, ok := extractTimingPatchFromRecord(rec, otelAttrMap(rec), agent, fallbackAt); ok {
		out = append(out, p)
	}
	return out
}

// otelAttrMap 兼容 JSON 对象与 OTLP KeyValue 数组两种 attributes 表示。
func otelAttrMap(rec map[string]interface{}) map[string]interface{} {
	if rec == nil {
		return nil
	}
	if m := mapField(rec, "attributes"); m != nil {
		return m
	}
	if arr, ok := rec["attributes"].([]interface{}); ok {
		out := make(map[string]interface{}, len(arr))
		for _, item := range arr {
			kv, _ := item.(map[string]interface{})
			k := strField(kv, "key")
			if k == "" {
				continue
			}
			valMap := mapField(kv, "value")
			if valMap == nil {
				out[k] = kv["value"]
				continue
			}
			switch {
			case valMap["stringValue"] != nil:
				out[k] = valMap["stringValue"]
			case valMap["intValue"] != nil:
				out[k] = valMap["intValue"]
			case valMap["doubleValue"] != nil:
				out[k] = valMap["doubleValue"]
			case valMap["boolValue"] != nil:
				out[k] = valMap["boolValue"]
			}
		}
		return out
	}
	return rec
}

func extractTimingPatchFromRecord(rec, attrs map[string]interface{}, agent string, fallbackAt time.Time) (apitypes.UsageTimingPatch, bool) {
	if rec == nil {
		return apitypes.UsageTimingPatch{}, false
	}
	if attrs == nil {
		attrs = rec
	}
	// 过滤掉明显无关的 span（例如纯文件系统/工具执行），除非带有 LLM 模型、词元或首字计时字段。
	name := strings.ToLower(firstNonEmptyStr(strField(rec, "name"), strField(attrs, "event.name"), strField(rec, "event")))
	reqModel := strField(attrs, "gen_ai.request.model")
	respModel := firstNonEmptyStr(strField(attrs, "gen_ai.response.model"), strField(attrs, "response_model"))
	model := firstNonEmptyStr(
		reqModel,
		respModel,
		strField(attrs, "model"),
		strField(rec, "model"),
	)
	inTok := maxZero(firstInt64Field(attrs, "gen_ai.usage.input_tokens", "input_tokens", "input_token_count", "prompt_tokens"))
	outTok := maxZero(firstInt64Field(attrs, "gen_ai.usage.output_tokens", "output_tokens", "output_token_count", "completion_tokens"))
	durMs, ttftMs, streamMs, at := extractOtelTimingFromMap(rec, attrs)
	if durMs == 0 && ttftMs == 0 && streamMs == 0 && respModel == "" {
		return apitypes.UsageTimingPatch{}, false
	}
	isLLMEvent := model != "" || inTok > 0 || outTok > 0 || ttftMs > 0 ||
		strings.Contains(name, "llm") ||
		strings.Contains(name, "api_response") ||
		strings.Contains(name, "api_request") ||
		strings.Contains(name, "api.request") ||
		strings.Contains(name, "gen_ai") ||
		strings.Contains(name, "chat") ||
		strings.Contains(name, "sse_event") ||
		strings.Contains(name, "response.completed")
	if !isLLMEvent {
		return apitypes.UsageTimingPatch{}, false
	}
	if at.IsZero() {
		at = fallbackAt
	}
	sid := firstNonEmptyStr(
		strField(attrs, "session.id"),
		strField(attrs, "gen_ai.conversation.id"),
		strField(attrs, "conversation.id"),
		strField(attrs, "session_id"),
		strField(rec, "session_id"),
	)
	return apitypes.UsageTimingPatch{
		Agent:         strings.ToLower(strings.TrimSpace(agent)),
		Model:         model,
		ResponseModel: respModel,
		SessionID:     sid,
		OccurredAt:    at.UTC(),
		InputTokens:   inTok,
		OutputTokens:  outTok,
		DurationMs:    durMs,
		TTFTMs:        ttftMs,
		StreamingMs:   streamMs,
	}, true
}

// extractOtelTimingFromMap 从 OTel span/log 对象中统一提取总耗时、首字延时、流式耗时与发生时刻。
func extractOtelTimingFromMap(rec, attrs map[string]interface{}) (durMs, ttftMs, streamMs int64, at time.Time) {
	if attrs == nil {
		attrs = rec
	}
	// 1. 首字延时（毫秒键优先，其次 GenAI 语义规范的秒级键）
	ttftMs = maxZero(firstInt64Field(attrs,
		"ttft_ms", "ttftMs", "time_to_first_token_ms", "first_token_ms",
		"duration_to_first_token_ms", "copilot_chat.time_to_first_token", "qwen.ttft_ms",
	))
	if ttftMs == 0 {
		ttftMs = maxZero(firstInt64Field(rec, "ttft_ms", "ttftMs", "time_to_first_token_ms"))
	}
	if ttftMs == 0 {
		for _, k := range []string{
			"gen_ai.server.time_to_first_token",
			"gen_ai.response.time_to_first_chunk",
			"github.copilot.time_to_first_chunk",
			"time_to_first_chunk",
		} {
			if sec, ok := otelFloatField(attrs, k); ok && sec > 0 {
				ttftMs = int64(math.Round(sec * 1000.0))
				break
			}
		}
	}

	// 2. 总耗时（毫秒键 -> HRTime [s, ns] -> 起止时间戳差 -> GenAI 秒级键）
	durMs = maxZero(firstInt64Field(attrs, "duration_ms", "durationMs", "latency_ms", "api_latency_ms", "total_duration_ms"))
	if durMs == 0 {
		durMs = maxZero(firstInt64Field(rec, "duration_ms", "durationMs", "latency_ms"))
	}
	if durMs == 0 {
		if d := parseOtelHRDurationMs(rec["duration"]); d > 0 {
			durMs = d
		} else if d := parseOtelHRDurationMs(attrs["duration"]); d > 0 {
			durMs = d
		}
	}
	startT := firstOtelTime(rec, "startTime", "startTimeUnixNano", "start_time")
	endT := firstOtelTime(rec, "endTime", "endTimeUnixNano", "end_time")
	if durMs == 0 && !startT.IsZero() && !endT.IsZero() && endT.After(startT) {
		durMs = endT.Sub(startT).Milliseconds()
	}
	if durMs == 0 {
		for _, k := range []string{"gen_ai.client.operation.duration", "http.client.duration", "duration_sec"} {
			if sec, ok := otelFloatField(attrs, k); ok && sec > 0 {
				durMs = int64(math.Round(sec * 1000.0))
				break
			}
		}
	}

	// 3. 流式耗时
	streamMs = maxZero(firstInt64Field(attrs, "streaming_ms", "streamingMs", "decode_ms", "generation_ms"))
	if streamMs == 0 && ttftMs > 0 && durMs > ttftMs {
		streamMs = durMs - ttftMs
	}
	if durMs == 0 && ttftMs > 0 && streamMs > 0 {
		durMs = ttftMs + streamMs
	}

	// 4. 发生时刻：优先取结束时间或事件时间戳，与会话日志落盘时间更对齐
	at = endT
	if at.IsZero() {
		at = firstOtelTime(rec, "timestamp", "timeUnixNano", "observedTimeUnixNano")
	}
	if at.IsZero() {
		at = startT
	}
	return durMs, ttftMs, streamMs, at
}

func otelFloatField(m map[string]interface{}, key string) (float64, bool) {
	if m == nil {
		return 0, false
	}
	raw, exists := m[key]
	if !exists || raw == nil {
		return 0, false
	}
	switch v := raw.(type) {
	case float64:
		return v, true
	case int64:
		return float64(v), true
	case json.Number:
		f, err := v.Float64()
		return f, err == nil
	case string:
		f, err := strconv.ParseFloat(strings.TrimSpace(v), 64)
		return f, err == nil
	default:
		return 0, false
	}
}

func parseOtelHRDurationMs(raw interface{}) int64 {
	if raw == nil {
		return 0
	}
	switch v := raw.(type) {
	case []interface{}:
		if len(v) == 2 {
			sec := anyToInt64(v[0])
			nsec := anyToInt64(v[1])
			if sec > 0 || nsec > 0 {
				return sec*1000 + nsec/1_000_000
			}
		}
	case float64:
		if v > 0 {
			return int64(math.Round(v))
		}
	case int64:
		if v > 0 {
			return v
		}
	}
	return 0
}

func firstOtelTime(m map[string]interface{}, keys ...string) time.Time {
	if m == nil {
		return time.Time{}
	}
	for _, k := range keys {
		raw, exists := m[k]
		if !exists || raw == nil {
			continue
		}
		if t := parseOtelTimeValue(raw); !t.IsZero() {
			return t
		}
	}
	return time.Time{}
}

func parseOtelTimeValue(raw interface{}) time.Time {
	switch v := raw.(type) {
	case []interface{}:
		if len(v) == 2 {
			sec := anyToInt64(v[0])
			nsec := anyToInt64(v[1])
			if sec > 1_000_000_000 {
				return time.Unix(sec, nsec).UTC()
			}
		}
	case string:
		s := strings.TrimSpace(v)
		if s == "" {
			return time.Time{}
		}
		if n, err := strconv.ParseInt(s, 10, 64); err == nil && n > 0 {
			return unixSmartTime(n)
		}
		return parseTimestampString(s)
	case float64:
		if v > 0 {
			return unixSmartTime(int64(v))
		}
	case int64:
		if v > 0 {
			return unixSmartTime(v)
		}
	}
	return time.Time{}
}

func unixSmartTime(n int64) time.Time {
	switch {
	case n > 1e17:
		return time.Unix(0, n).UTC()
	case n > 1e14:
		return time.UnixMicro(n).UTC()
	case n > 1e11:
		return time.UnixMilli(n).UTC()
	case n > 1e9:
		return time.Unix(n, 0).UTC()
	default:
		return time.Time{}
	}
}

func anyToInt64(raw interface{}) int64 {
	switch v := raw.(type) {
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
		n, _ := strconv.ParseInt(strings.TrimSpace(v), 10, 64)
		return n
	default:
		return 0
	}
}

// bindTimingPatchesToEvents 在上报前优先将 OTel 计时补丁绑定到同批次的既有调用事件上；
// 未命中的补丁（对应事件已在更早一轮上报）原样返回，由服务端以仅更新模式补全，彻底杜绝双计。
func bindTimingPatchesToEvents(events []apitypes.UsageEvent, patches []apitypes.UsageTimingPatch) []apitypes.UsageTimingPatch {
	if len(patches) == 0 {
		return nil
	}
	if len(events) == 0 {
		return patches
	}
	const maxWindow = 15 * time.Second
	var remaining []apitypes.UsageTimingPatch
	for _, p := range patches {
		pAgent := strings.ToLower(strings.TrimSpace(p.Agent))
		if pAgent == "" || p.OccurredAt.IsZero() {
			continue
		}
		bestIdx := -1
		bestScore := -1
		bestDiff := int64(1<<62 - 1)
		for i := range events {
			ev := &events[i]
			if !strings.EqualFold(ev.Agent, pAgent) {
				continue
			}
			canFill := (ev.DurationMs == 0 && p.DurationMs > 0) ||
				(ev.TTFTMs == 0 && p.TTFTMs > 0) ||
				(ev.StreamingMs == 0 && p.StreamingMs > 0) ||
				(ev.ResponseModel == "" && p.ResponseModel != "")
			if !canFill {
				continue
			}
			diff := ev.OccurredAt.Sub(p.OccurredAt)
			if diff < 0 {
				diff = -diff
			}
			if diff > maxWindow {
				continue
			}
			if p.SessionID != "" && ev.SessionID != "" && p.SessionID != ev.SessionID {
				continue
			}
			modelMatch := (p.Model == "" && p.ResponseModel == "") || ev.Model == "" ||
				(p.Model != "" && otelModelsCompatible(p.Model, ev.Model)) ||
				(p.ResponseModel != "" && otelModelsCompatible(p.ResponseModel, ev.Model))
			if !modelMatch {
				continue
			}
			score := 100
			if p.SessionID != "" && ev.SessionID == p.SessionID {
				score += 500
			}
			if (p.Model != "" && strings.EqualFold(p.Model, ev.Model)) ||
				(p.ResponseModel != "" && strings.EqualFold(p.ResponseModel, ev.Model)) {
				score += 300
			}
			effOut := ev.OutputTokens + ev.ReasoningTokens
			if p.OutputTokens > 0 && effOut > 0 {
				if p.OutputTokens == ev.OutputTokens || p.OutputTokens == effOut {
					score += 1000
				} else {
					tol := effOut / 10
					if tol < 10 {
						tol = 10
					}
					d1 := absInt64(p.OutputTokens - ev.OutputTokens)
					d2 := absInt64(p.OutputTokens - effOut)
					if d1 <= tol || d2 <= tol {
						score += 200
					} else {
						continue
					}
				}
			}
			diffMs := diff.Milliseconds()
			if score > bestScore || (score == bestScore && diffMs < bestDiff) {
				bestScore = score
				bestDiff = diffMs
				bestIdx = i
			}
		}
		if bestIdx >= 0 {
			ev := &events[bestIdx]
			if ev.DurationMs == 0 && p.DurationMs > 0 {
				ev.DurationMs = p.DurationMs
			}
			if ev.TTFTMs == 0 && p.TTFTMs > 0 {
				ev.TTFTMs = p.TTFTMs
			}
			if ev.StreamingMs == 0 && p.StreamingMs > 0 {
				ev.StreamingMs = p.StreamingMs
			}
			if ev.ResponseModel == "" && p.ResponseModel != "" {
				ev.ResponseModel = p.ResponseModel
			}
		} else {
			remaining = append(remaining, p)
		}
	}
	return remaining
}

func otelModelsCompatible(a, b string) bool {
	la := strings.ToLower(strings.TrimSpace(a))
	lb := strings.ToLower(strings.TrimSpace(b))
	if la == "" || lb == "" || la == "unknown" || lb == "unknown" {
		return true
	}
	if la == lb {
		return true
	}
	if i := strings.LastIndex(la, "/"); i >= 0 {
		la = la[i+1:]
	}
	if i := strings.LastIndex(lb, "/"); i >= 0 {
		lb = lb[i+1:]
	}
	return la == lb || strings.HasPrefix(la, lb) || strings.HasPrefix(lb, la)
}

func absInt64(n int64) int64 {
	if n < 0 {
		return -n
	}
	return n
}
