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

// CollectQwenUsageFiles 收集 Qwen CLI / Qwen Code 的 chats/*.jsonl 日志。
func CollectQwenUsageFiles(roots []string) []string {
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
			if _, dup := seen[path]; !dup {
				seen[path] = struct{}{}
				out = append(out, path)
			}
			return nil
		})
	}
	return out
}

func qwenSessionIDFallback(path string) string {
	fileStem := strings.TrimSuffix(filepath.Base(path), filepath.Ext(path))
	chatsDir := filepath.Dir(path)
	projDir := filepath.Base(filepath.Dir(chatsDir))
	if strings.EqualFold(filepath.Base(chatsDir), "chats") && projDir != "" && projDir != "." {
		return projDir + "-" + fileStem
	}
	return fileStem
}

// ParseQwenUsageFile 按字节偏移增量读取 Qwen CLI 会话 JSONL。
func ParseQwenUsageFile(path string, fromOffset int64, startCwd string) (events []apitypes.UsageEvent, newOffset int64, lastCwd string, err error) {
	f, err := os.Open(path)
	if err != nil {
		return nil, fromOffset, startCwd, err
	}
	defer f.Close()
	info, err := f.Stat()
	if err != nil {
		return nil, fromOffset, startCwd, err
	}
	if fromOffset > info.Size() {
		fromOffset = 0
		startCwd = ""
	}
	if fromOffset > 0 {
		if _, err := f.Seek(fromOffset, io.SeekStart); err != nil {
			return nil, fromOffset, startCwd, err
		}
	}

	lastCwd = startCwd
	fallbackSID := qwenSessionIDFallback(path)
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
				if ev, ok := parseQwenLine(trim, fallbackSID, &lastCwd, lineStart, info.ModTime().UTC()); ok {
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
			return events, pos, lastCwd, readErr
		}
	}
	return events, pos, lastCwd, nil
}

func parseQwenLine(line, fallbackSID string, lastCwd *string, lineStart int64, fallbackAt time.Time) (apitypes.UsageEvent, bool) {
	var rec map[string]interface{}
	if err := json.Unmarshal([]byte(line), &rec); err != nil {
		return apitypes.UsageEvent{}, false
	}
	if c := strings.TrimSpace(strField(rec, "cwd")); c != "" {
		*lastCwd = c
	}
	if strField(rec, "type") != "assistant" {
		return apitypes.UsageEvent{}, false
	}
	usage := mapField(rec, "usageMetadata")
	if usage == nil {
		return apitypes.UsageEvent{}, false
	}
	prompt := maxZero(int64Field(usage, "promptTokenCount"))
	candidates := maxZero(int64Field(usage, "candidatesTokenCount"))
	thoughts := maxZero(int64Field(usage, "thoughtsTokenCount"))
	cached := maxZero(int64Field(usage, "cachedContentTokenCount"))

	// promptTokenCount 包含 cachedContentTokenCount；若缓存计数不超过总输入则拆出非缓存输入。
	in := normalizeUncachedInput(prompt, cached, 0, cached <= prompt)

	// OpenAI 兼容转换器把 thoughts 含在 candidates 内（total == 0 或 total == prompt+candidates）；
	// Gemini 原生响应中 thoughts 与 candidates 独立计数。
	_, hasTotal := usage["totalTokenCount"]
	total := int64Field(usage, "totalTokenCount")
	thoughtsInCandidates := thoughts > 0 && hasTotal &&
		((total == 0 && candidates > 0) || (total > 0 && total == prompt+candidates))
	out, re := normalizeDisjointOutput(candidates, thoughts, thoughtsInCandidates)
	if in == 0 && out == 0 && re == 0 && cached == 0 {
		return apitypes.UsageEvent{}, false
	}

	sid := firstNonEmptyStr(strField(rec, "sessionId"), strField(rec, "session_id"), fallbackSID)
	model := firstNonEmptyStr(strField(rec, "model"), "unknown")
	at := parseTimeField(rec, "timestamp")
	if at.IsZero() {
		at = fallbackAt
	}
	ident := firstNonEmptyStr(strField(rec, "uuid"), strField(rec, "id"), "off:"+itoa(lineStart))
	return apitypes.UsageEvent{
		DedupeKey:       "qwen:" + sid + ":" + ident,
		Agent:           "qwen",
		Model:           model,
		SessionID:       sid,
		Cwd:             *lastCwd,
		OccurredAt:      at,
		InputTokens:     in,
		OutputTokens:    out,
		ReasoningTokens: re,
		CacheHitTokens:  cached,
	}, true
}
