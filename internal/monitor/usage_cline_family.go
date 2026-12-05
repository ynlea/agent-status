package monitor

import (
	"encoding/json"
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"time"

	"github.com/ynlea/agent-status/pkg/apitypes"
)

// vsCodeGlobalStorageTaskRoots 返回指定 VS Code 系扩展（Cline / Roo / Kilo）在多编辑器下的 tasks 根目录。
func vsCodeGlobalStorageTaskRoots(home, extID string) []string {
	if strings.TrimSpace(home) == "" || strings.TrimSpace(extID) == "" {
		return nil
	}
	editors := []string{"Code", "Code - Insiders", "Cursor", "Windsurf", "VSCodium"}
	var out []string
	seen := map[string]struct{}{}
	add := func(p string) {
		out = appendUniquePath(out, seen, p)
	}
	switch runtime.GOOS {
	case "darwin":
		for _, ed := range editors {
			add(filepath.Join(home, "Library", "Application Support", ed, "User", "globalStorage", extID, "tasks"))
		}
	case "windows":
		appData := strings.TrimSpace(os.Getenv("APPDATA"))
		if appData == "" {
			appData = filepath.Join(home, "AppData", "Roaming")
		}
		for _, ed := range editors {
			add(filepath.Join(appData, ed, "User", "globalStorage", extID, "tasks"))
		}
	default:
		for _, ed := range editors {
			add(filepath.Join(home, ".config", ed, "User", "globalStorage", extID, "tasks"))
		}
	}
	// 远程开发服务端（SSH / WSL Remote）也统一纳入探测。
	for _, srv := range []string{".vscode-server", ".vscode-server-insiders", ".cursor-server"} {
		add(filepath.Join(home, srv, "data", "User", "globalStorage", extID, "tasks"))
	}
	return out
}

// CollectClineFamilyFiles 收集 Cline / Roo Code / Kilo Code 的任务日志、Cline CLI 会话与 Kilo CLI SQLite。
func CollectClineFamilyFiles(roots []string, agent string) (uiFiles, cliMsgFiles, kiloDBs []string) {
	seenUI := map[string]struct{}{}
	seenCLI := map[string]struct{}{}
	seenDB := map[string]struct{}{}

	for _, root := range roots {
		if strings.TrimSpace(root) == "" {
			continue
		}
		info, err := os.Stat(root)
		if err != nil {
			continue
		}
		if !info.IsDir() {
			low := strings.ToLower(info.Name())
			switch {
			case low == "ui_messages.json":
				if _, dup := seenUI[root]; !dup {
					seenUI[root] = struct{}{}
					uiFiles = append(uiFiles, root)
				}
			case strings.HasSuffix(low, ".messages.json"):
				if _, dup := seenCLI[root]; !dup {
					seenCLI[root] = struct{}{}
					cliMsgFiles = append(cliMsgFiles, root)
				}
			case agent == "kilo" && strings.HasSuffix(low, ".db"):
				if _, dup := seenDB[root]; !dup {
					seenDB[root] = struct{}{}
					kiloDBs = append(kiloDBs, root)
				}
			}
			continue
		}

		// 若根目录直接指向 ~/.local/share/kilo，探测 kilo.db。
		if agent == "kilo" {
			dbPath := filepath.Join(root, "kilo.db")
			if st, err := os.Stat(dbPath); err == nil && !st.IsDir() {
				if _, dup := seenDB[dbPath]; !dup {
					seenDB[dbPath] = struct{}{}
					kiloDBs = append(kiloDBs, dbPath)
				}
			}
		}

		_ = filepath.Walk(root, func(path string, fi os.FileInfo, walkErr error) error {
			if walkErr != nil || fi == nil || fi.IsDir() {
				return nil
			}
			low := strings.ToLower(fi.Name())
			switch {
			case low == "ui_messages.json":
				if _, dup := seenUI[path]; !dup {
					seenUI[path] = struct{}{}
					uiFiles = append(uiFiles, path)
				}
			case agent == "cline" && strings.HasSuffix(low, ".messages.json"):
				if _, dup := seenCLI[path]; !dup {
					seenCLI[path] = struct{}{}
					cliMsgFiles = append(cliMsgFiles, path)
				}
			case agent == "kilo" && low == "kilo.db":
				if _, dup := seenDB[path]; !dup {
					seenDB[path] = struct{}{}
					kiloDBs = append(kiloDBs, path)
				}
			}
			return nil
		})
	}
	return uiFiles, cliMsgFiles, kiloDBs
}

// ParseClineVSCodeUIMessages 解析 VS Code globalStorage 下 Cline / Roo / Kilo 的 ui_messages.json。
// 只统计 type=="say" && say=="api_req_started" 的事件，避免与其它 UI 消息重复计数。
func ParseClineVSCodeUIMessages(path, agent string) ([]apitypes.UsageEvent, error) {
	agent = strings.ToLower(strings.TrimSpace(agent))
	if agent == "" {
		agent = "cline"
	}
	raw, err := os.ReadFile(path)
	if err != nil {
		return nil, err
	}
	var entries []map[string]interface{}
	if err := json.Unmarshal(raw, &entries); err != nil {
		return nil, nil
	}
	info, _ := os.Stat(path)
	fallbackAt := time.Now().UTC()
	if info != nil {
		fallbackAt = info.ModTime().UTC()
	}

	taskDir := filepath.Dir(path)
	taskID := filepath.Base(taskDir)
	if taskID == "" || taskID == "." {
		taskID = "unknown"
	}
	fallbackModel := readClineHistoryModel(filepath.Join(taskDir, "api_conversation_history.json"))

	// Cline 上游落盘时 tokensIn 与 cacheReads/cacheWrites 已互斥；Roo/Kilo 沿用非负原值并优先保留上报费用。
	var events []apitypes.UsageEvent
	expectTurnStart := true
	for idx, entry := range entries {
		typ := strField(entry, "type")
		say := strField(entry, "say")
		if say == "user_feedback" || say == "user_feedback_diff" || (typ == "say" && say == "task") {
			expectTurnStart = true
			continue
		}
		if typ != "say" || say != "api_req_started" {
			continue
		}
		textRaw := strings.TrimSpace(strField(entry, "text"))
		if textRaw == "" || !strings.HasPrefix(textRaw, "{") {
			continue
		}
		var payload map[string]interface{}
		if json.Unmarshal([]byte(textRaw), &payload) != nil {
			continue
		}
		in := maxZero(firstInt64Field(payload, "tokensIn", "inputTokens", "input_tokens"))
		out := maxZero(firstInt64Field(payload, "tokensOut", "outputTokens", "output_tokens"))
		cr := maxZero(firstInt64Field(payload, "cacheReads", "cacheReadTokens", "cache_read_tokens"))
		cw := maxZero(firstInt64Field(payload, "cacheWrites", "cacheWriteTokens", "cache_write_tokens"))
		re := maxZero(firstInt64Field(payload, "reasoningTokens", "reasoning_tokens"))
		cost := firstFloat64Field(payload, "cost", "totalCost")
		if in == 0 && out == 0 && cr == 0 && cw == 0 && re == 0 && cost <= 0 {
			continue
		}
		model := firstNonEmptyStr(
			strField(payload, "model"),
			strField(payload, "modelId"),
			fallbackModel,
			"unknown",
		)
		at := parseTimeField(entry, "ts")
		if at.IsZero() {
			at = parseTimeField(entry, "timestamp")
		}
		if at.IsZero() {
			at = fallbackAt
		}
		ev := apitypes.UsageEvent{
			DedupeKey:        agent + ":ui:" + taskID + ":" + itoa(int64(idx)) + ":" + itoa(at.UnixMilli()),
			Agent:            agent,
			Model:            model,
			SessionID:        taskID,
			OccurredAt:       at,
			InputTokens:      in,
			OutputTokens:     out,
			ReasoningTokens:  re,
			CacheWriteTokens: cw,
			CacheHitTokens:   cr,
			ReportedCostUSD:  float64PtrIfPositive(cost),
			IsTurnStart:      expectTurnStart,
		}
		expectTurnStart = false
		events = append(events, ev)
	}
	return events, nil
}

// readClineHistoryModel 从同目录 api_conversation_history.json 中尽力提取模型标识（只读轻量扫描，不落盘正文）。
func readClineHistoryModel(path string) string {
	info, err := os.Stat(path)
	if err != nil || info.IsDir() || info.Size() > 8*1024*1024 {
		return ""
	}
	raw, err := os.ReadFile(path)
	if err != nil {
		return ""
	}
	var msgs []map[string]interface{}
	if json.Unmarshal(raw, &msgs) == nil {
		for i := len(msgs) - 1; i >= 0; i-- {
			if m := firstNonEmptyStr(strField(msgs[i], "model"), strField(msgs[i], "modelId")); m != "" {
				return m
			}
			if mi := mapField(msgs[i], "modelInfo"); mi != nil {
				if m := firstNonEmptyStr(strField(mi, "id"), strField(mi, "model")); m != "" {
					return m
				}
			}
		}
	}
	return ""
}

// ParseClineCLIMessages 解析 Cline CLI v3 会话文件（~/.cline/data/sessions/<sid>/<sid>.messages.json）。
// Cline CLI 的 metrics.inputTokens 包含缓存读/写，需按互斥桶扣减；metrics.cost 为权威费用。
func ParseClineCLIMessages(path string) ([]apitypes.UsageEvent, error) {
	raw, err := os.ReadFile(path)
	if err != nil {
		return nil, err
	}
	var doc map[string]interface{}
	if err := json.Unmarshal(raw, &doc); err != nil {
		return nil, nil
	}
	info, _ := os.Stat(path)
	fallbackAt := time.Now().UTC()
	if info != nil {
		fallbackAt = info.ModTime().UTC()
	}

	// 读取同目录会话清单 <sid>.json 获取工作目录、标题与默认模型。
	base := filepath.Base(path)
	stem := strings.TrimSuffix(base, ".messages.json")
	manifestPath := filepath.Join(filepath.Dir(path), stem+".json")
	var manifest map[string]interface{}
	if mRaw, err := os.ReadFile(manifestPath); err == nil {
		_ = json.Unmarshal(mRaw, &manifest)
	}

	sid := firstNonEmptyStr(strField(doc, "sessionId"), strField(manifest, "session_id"), stem, "unknown")
	cwd := firstNonEmptyStr(strField(manifest, "workspace_root"), strField(manifest, "cwd"))
	title := ""
	if meta := mapField(manifest, "metadata"); meta != nil {
		title = strings.TrimSpace(strField(meta, "title"))
	}
	currentModel := firstNonEmptyStr(strField(manifest, "model"), "unknown")

	msgs, _ := doc["messages"].([]interface{})
	var events []apitypes.UsageEvent
	pendingTurnStart := false
	assistantIdx := 0
	for _, rawItem := range msgs {
		item, ok := rawItem.(map[string]interface{})
		if !ok {
			continue
		}
		role := strField(item, "role")
		if role == "user" {
			if isClineHumanUserPrompt(item["content"]) {
				pendingTurnStart = true
			}
			continue
		}
		if role != "assistant" {
			continue
		}
		if mi := mapField(item, "modelInfo"); mi != nil {
			if m := strings.TrimSpace(strField(mi, "id")); m != "" {
				currentModel = m
			}
		}
		metrics := mapField(item, "metrics")
		if metrics == nil {
			continue
		}
		rawIn := maxZero(firstInt64Field(metrics, "inputTokens", "input_tokens"))
		rawOut := maxZero(firstInt64Field(metrics, "outputTokens", "output_tokens"))
		cr := maxZero(firstInt64Field(metrics, "cacheReadTokens", "cache_read_tokens"))
		cw := maxZero(firstInt64Field(metrics, "cacheWriteTokens", "cache_write_tokens"))
		rawRe := maxZero(firstInt64Field(metrics, "reasoningTokens", "reasoning_tokens"))
		in := normalizeUncachedInput(rawIn, cr, cw, true)
		out, re := normalizeDisjointOutput(rawOut, rawRe, rawRe > 0)
		cost := float64Field(metrics, "cost")
		if in == 0 && out == 0 && re == 0 && cr == 0 && cw == 0 && cost <= 0 {
			continue
		}
		at := parseTimeField(item, "ts")
		if at.IsZero() {
			at = parseTimeField(item, "timestamp")
		}
		if at.IsZero() {
			at = fallbackAt
		}
		msgID := strings.TrimSpace(strField(item, "id"))
		if msgID == "" {
			msgID = itoa(int64(assistantIdx))
		}
		events = append(events, apitypes.UsageEvent{
			DedupeKey:        "cline-cli:" + sid + ":" + msgID,
			Agent:            "cline",
			Model:            currentModel,
			SessionID:        sid,
			SessionTitle:     title,
			Cwd:              cwd,
			OccurredAt:       at,
			InputTokens:      in,
			OutputTokens:     out,
			ReasoningTokens:  re,
			CacheWriteTokens: cw,
			CacheHitTokens:   cr,
			ReportedCostUSD:  float64PtrIfPositive(cost),
			IsTurnStart:      pendingTurnStart,
		})
		assistantIdx++
		pendingTurnStart = false
	}
	return events, nil
}

func isClineHumanUserPrompt(content interface{}) bool {
	blocks, ok := content.([]interface{})
	if !ok {
		_, isStr := content.(string)
		return isStr
	}
	hasText := false
	for _, b := range blocks {
		m, ok := b.(map[string]interface{})
		if !ok {
			continue
		}
		switch strField(m, "type") {
		case "tool_result":
			return false
		case "text":
			hasText = true
		}
	}
	return hasText
}
