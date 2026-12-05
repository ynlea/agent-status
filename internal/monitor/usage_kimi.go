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

const kimiDefaultModel = "kimi-for-coding"

// CollectKimiUsageFiles 收集 Kimi CLI 与 Kimi Code 的 wire.jsonl 日志。
func CollectKimiUsageFiles(roots []string) []string {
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
			if strings.EqualFold(info.Name(), "wire.jsonl") {
				if _, dup := seen[path]; !dup {
					seen[path] = struct{}{}
					out = append(out, path)
				}
			}
			return nil
		})
	}
	return out
}

func isKimiCodeWirePath(path string) bool {
	agentDir := filepath.Dir(path)
	agentsDir := filepath.Dir(agentDir)
	return strings.EqualFold(filepath.Base(agentsDir), "agents")
}

func kimiSessionIDFromPath(path string) string {
	if isKimiCodeWirePath(path) {
		// .../sessions/<slug>/<sid>/agents/<agent>/wire.jsonl
		p := filepath.Dir(filepath.Dir(filepath.Dir(path)))
		return firstNonEmptyStr(filepath.Base(p), "unknown")
	}
	// .../sessions/<group>/<sid>/wire.jsonl
	return firstNonEmptyStr(filepath.Base(filepath.Dir(path)), "unknown")
}

func kimiConfigModelFallback(wirePath string) string {
	// .../sessions/<group>/<sid>/wire.jsonl -> <root>/config.json
	root := filepath.Dir(filepath.Dir(filepath.Dir(filepath.Dir(wirePath))))
	raw, err := os.ReadFile(filepath.Join(root, "config.json"))
	if err != nil {
		return kimiDefaultModel
	}
	var cfg map[string]interface{}
	if json.Unmarshal(raw, &cfg) == nil {
		if m := normalizeKimiModel(strField(cfg, "model")); m != "" {
			return m
		}
	}
	return kimiDefaultModel
}

func kimiCodeWorkspaceCwd(wirePath string) string {
	if !isKimiCodeWirePath(wirePath) {
		return ""
	}
	// .../sessions/<slug>/<sid>/agents/<agent>/wire.jsonl
	sessDir := filepath.Dir(filepath.Dir(filepath.Dir(wirePath)))
	slugDir := filepath.Dir(sessDir)
	sessionsDir := filepath.Dir(slugDir)
	root := filepath.Dir(sessionsDir)
	slug := filepath.Base(slugDir)
	sid := filepath.Base(sessDir)

	if raw, err := os.ReadFile(filepath.Join(root, "workspaces.json")); err == nil {
		var doc map[string]interface{}
		if json.Unmarshal(raw, &doc) == nil {
			if ws := mapField(doc, "workspaces"); ws != nil {
				if entry := mapField(ws, slug); entry != nil {
					if r := strings.TrimSpace(strField(entry, "root")); r != "" {
						return r
					}
				}
			}
		}
	}
	if raw, err := os.ReadFile(filepath.Join(root, "session_index.jsonl")); err == nil {
		for _, line := range strings.Split(string(raw), "\n") {
			line = strings.TrimSpace(line)
			if line == "" {
				continue
			}
			var rec map[string]interface{}
			if json.Unmarshal([]byte(line), &rec) != nil {
				continue
			}
			if strField(rec, "sessionId") == sid || filepath.Base(strField(rec, "sessionDir")) == sid {
				if wd := strings.TrimSpace(strField(rec, "workDir")); wd != "" {
					return wd
				}
			}
		}
	}
	return ""
}

func normalizeKimiModel(raw string) string {
	s := strings.TrimSpace(raw)
	s = strings.TrimPrefix(s, "kimi-code/")
	s = strings.TrimSpace(s)
	if len(s) >= 4 && strings.HasPrefix(s, "__") && strings.HasSuffix(s, "__") {
		return ""
	}
	return s
}

// ParseKimiUsageFile 按字节偏移增量解析 Kimi CLI 与 Kimi Code 的 wire.jsonl。
func ParseKimiUsageFile(path string, fromOffset int64, startModel, startCwd string) (events []apitypes.UsageEvent, newOffset int64, lastModel, lastCwd string, err error) {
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
	}
	if fromOffset > 0 {
		if _, err := f.Seek(fromOffset, io.SeekStart); err != nil {
			return nil, fromOffset, startModel, startCwd, err
		}
	}

	sid := kimiSessionIDFromPath(path)
	lastModel = startModel
	if lastModel == "" && !isKimiCodeWirePath(path) {
		lastModel = kimiConfigModelFallback(path)
	}
	lastCwd = startCwd
	if lastCwd == "" {
		lastCwd = kimiCodeWorkspaceCwd(path)
	}

	seen := map[string]struct{}{}
	r := bufio.NewReader(f)
	pos := fromOffset
	for {
		lineStart := pos
		line, readErr := r.ReadString('\n')
		if len(line) > 0 {
			pos += int64(len(line))
			trim := strings.TrimSpace(line)
			if trim != "" {
				if ev, ok := parseKimiWireLine(trim, sid, &lastModel, lastCwd, lineStart, info.ModTime().UTC()); ok {
					if _, dup := seen[ev.DedupeKey]; !dup {
						seen[ev.DedupeKey] = struct{}{}
						events = append(events, ev)
					}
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

func parseKimiWireLine(line, sid string, lastModel *string, cwd string, lineStart int64, fallbackAt time.Time) (apitypes.UsageEvent, bool) {
	var rec map[string]interface{}
	if err := json.Unmarshal([]byte(line), &rec); err != nil {
		return apitypes.UsageEvent{}, false
	}
	var tu map[string]interface{}
	var model, msgID string

	// 格式一：legacy kimi-cli StatusUpdate（外层 message.type == "StatusUpdate"）。
	if msg := mapField(rec, "message"); msg != nil {
		mt := strField(msg, "type")
		payload := mapField(msg, "payload")
		switch mt {
		case "StatusUpdate":
			tu = mapField(payload, "token_usage")
			msgID = strField(payload, "message_id")
			model = normalizeKimiModel(strField(payload, "model"))
		case "usage.record":
			tu = mapField(payload, "usage")
			if tu == nil {
				tu = mapField(payload, "token_usage")
			}
			if tu == nil {
				tu = payload
			}
			msgID = firstNonEmptyStr(strField(payload, "message_id"), strField(payload, "id"))
			model = normalizeKimiModel(strField(payload, "model"))
		}
	}
	// 格式二：kimi-code 顶层 type == "usage.record"。
	if tu == nil && strField(rec, "type") == "usage.record" {
		data := mapField(rec, "data")
		if data == nil {
			data = rec
		}
		tu = mapField(data, "usage")
		if tu == nil {
			tu = mapField(data, "token_usage")
		}
		if tu == nil {
			tu = mapField(data, "tokenUsage")
		}
		if tu == nil {
			tu = data
		}
		msgID = firstNonEmptyStr(strField(data, "id"), strField(data, "messageId"), strField(rec, "id"))
		model = normalizeKimiModel(firstNonEmptyStr(strField(data, "model"), strField(rec, "model")))
	}
	if tu == nil {
		return apitypes.UsageEvent{}, false
	}

	in := maxZero(firstInt64Field(tu, "input_other", "inputOther"))
	out := maxZero(firstInt64Field(tu, "output", "outputTokens"))
	cr := maxZero(firstInt64Field(tu, "input_cache_read", "inputCacheRead"))
	cw := maxZero(firstInt64Field(tu, "input_cache_creation", "inputCacheCreation"))
	if in == 0 && out == 0 && cr == 0 && cw == 0 {
		return apitypes.UsageEvent{}, false
	}
	if model != "" {
		*lastModel = model
	} else {
		model = firstNonEmptyStr(*lastModel, kimiDefaultModel)
	}
	at := parseTimeField(rec, "timestamp")
	if at.IsZero() {
		at = parseTimeField(rec, "time")
	}
	if at.IsZero() {
		at = fallbackAt
	}
	if msgID == "" {
		msgID = "off:" + itoa(lineStart)
	}
	return apitypes.UsageEvent{
		DedupeKey:        "kimi:" + sid + ":" + msgID + ":" + itoa(at.UnixMilli()),
		Agent:            "kimi",
		Model:            model,
		SessionID:        sid,
		Cwd:              strings.TrimSpace(cwd),
		OccurredAt:       at,
		InputTokens:      in,
		OutputTokens:     out,
		CacheWriteTokens: cw,
		CacheHitTokens:   cr,
	}, true
}
