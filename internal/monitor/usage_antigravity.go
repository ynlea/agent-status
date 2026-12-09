package monitor

import (
	"bufio"
	"encoding/json"
	"io"
	"net/url"
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"time"

	"github.com/ynlea/agent-status/pkg/apitypes"
)

// defaultAntigravityRoots 收集 Antigravity 默认目录与 Orca 托管独立会话槽位目录。
// 支持 Windows/macOS/Linux 的 orca/agy-sessions、跨盘回退 .gemini/sessions 与 Orca 托管账号目录。
func defaultAntigravityRoots(goos, home, geminiCLIHome, appData, xdgConfigHome, orcaUserDataEnv string) []string {
	home = strings.TrimSpace(home)
	if home == "" {
		return nil
	}
	var out []string
	seen := map[string]struct{}{}
	add := func(p string) {
		out = appendUniquePath(out, seen, p)
	}

	base := strings.TrimSpace(geminiCLIHome)
	if base == "" {
		base = filepath.Join(home, ".gemini")
	}
	for _, sub := range []string{"antigravity-cli", "antigravity", "antigravity-ide", "antigravity-insiders"} {
		add(filepath.Join(base, sub))
	}

	// Orca v1.4.295+ 为每个 Antigravity 对话分配独立 --app-data-dir 槽位目录。
	for _, orcaDir := range orcaUserDataDirs(goos, home, appData, xdgConfigHome, orcaUserDataEnv) {
		for _, slot := range discoverAntigravitySlotDirs(filepath.Join(orcaDir, "agy-sessions")) {
			add(slot)
		}
		// 兼容 Orca 托管 API Key / gcloud 账号的 Antigravity 目录（仅在真实存在时纳入）。
		for _, managed := range []string{
			filepath.Join(orcaDir, "antigravity-agy-chat", "antigravity-acp"),
			filepath.Join(orcaDir, "antigravity-chat", "antigravity-acp"),
		} {
			if isAntigravityStoreDir(managed) {
				add(managed)
			}
		}
	}

	// 兼容 Windows 跨盘符场景下 Orca 回退写入的 <geminiDir>/sessions/<slot>。
	for _, slot := range discoverAntigravitySlotDirs(filepath.Join(base, "sessions")) {
		add(slot)
	}
	defaultGemini := filepath.Join(home, ".gemini")
	if filepath.Clean(base) != filepath.Clean(defaultGemini) {
		for _, slot := range discoverAntigravitySlotDirs(filepath.Join(defaultGemini, "sessions")) {
			add(slot)
		}
	}
	return out
}

// linuxAntigravityRootsForHome 生成标准 Linux / WSL 家目录下的 Antigravity 扫描根（含 Orca 槽位）。
func linuxAntigravityRootsForHome(home string) []string {
	return defaultAntigravityRoots("linux", home, "", "", "", "")
}

// expandAntigravityOverrideRoots 在显式配置父容器目录（如 orca/agy-sessions）时自动展开有效槽位子目录。
func expandAntigravityOverrideRoots(roots []string) []string {
	var out []string
	seen := map[string]struct{}{}
	for _, r := range roots {
		out = appendUniquePath(out, seen, r)
		if !strings.EqualFold(filepath.Base(r), "brain") && !isAntigravityStoreDir(r) {
			for _, slot := range discoverAntigravitySlotDirs(r) {
				out = appendUniquePath(out, seen, slot)
			}
		}
	}
	return out
}

// discoverAntigravitySlotDirs 枚举容器目录下包含 brain 或 conversation_summaries.db 的有效槽位目录。
func discoverAntigravitySlotDirs(container string) []string {
	entries, err := os.ReadDir(container)
	if err != nil {
		return nil
	}
	var out []string
	for _, ent := range entries {
		name := ent.Name()
		if name == "" || strings.HasPrefix(name, ".") {
			continue
		}
		if !ent.IsDir() && ent.Type()&os.ModeSymlink == 0 {
			continue
		}
		slotDir := filepath.Join(container, name)
		if isAntigravityStoreDir(slotDir) {
			out = append(out, slotDir)
		}
	}
	return out
}

func isAntigravityStoreDir(dir string) bool {
	if st, err := os.Stat(filepath.Join(dir, "brain")); err == nil && st.IsDir() {
		return true
	}
	if st, err := os.Stat(filepath.Join(dir, "conversation_summaries.db")); err == nil && !st.IsDir() {
		return true
	}
	return false
}

// CollectAntigravityUsageFiles 收集 Antigravity CLI / IDE 的会话 transcript.jsonl 日志。
func CollectAntigravityUsageFiles(roots []string) []string {
	var out []string
	seen := map[string]struct{}{}
	for _, root := range roots {
		if strings.TrimSpace(root) == "" {
			continue
		}
		brainDir := root
		if !strings.EqualFold(filepath.Base(root), "brain") {
			candidate := filepath.Join(root, "brain")
			if st, err := os.Stat(candidate); err == nil && st.IsDir() {
				brainDir = candidate
			}
		}
		entries, err := os.ReadDir(brainDir)
		if err != nil {
			continue
		}
		for _, ent := range entries {
			if !ent.IsDir() && ent.Type()&os.ModeSymlink == 0 {
				continue
			}
			p := filepath.Join(brainDir, ent.Name(), ".system_generated", "logs", "transcript.jsonl")
			if st, err := os.Stat(p); err == nil && !st.IsDir() {
				if _, dup := seen[p]; !dup {
					seen[p] = struct{}{}
					out = append(out, p)
				}
			}
		}
	}
	return out
}

// antigravitySessionMeta 保存同级 conversation_summaries.db 中的会话元信息与运行状态。
type antigravitySessionMeta struct {
	Cwd                string
	Title              string
	AgentName          string
	ParentSessionID    string
	Status             string
	NotFullyIdle       bool
	HasNotFullyIdleCol bool
	Killed             bool
	LastModifiedAt     time.Time
}

// loadAntigravityWorkspaces 保留目录映射便捷入口。
func loadAntigravityWorkspaces(roots []string) map[string]string {
	meta := loadAntigravityMeta(roots)
	out := make(map[string]string, len(meta))
	for k, v := range meta {
		if v.Cwd != "" {
			out[k] = v.Cwd
		}
	}
	return out
}

// loadAntigravityMeta 从同级 conversation_summaries.db 批量只读提取工作目录、标题与父会话映射。
func loadAntigravityMeta(roots []string) map[string]antigravitySessionMeta {
	out := map[string]antigravitySessionMeta{}
	parentMap := map[string]string{}
	for _, root := range roots {
		if strings.TrimSpace(root) == "" {
			continue
		}
		dbPath := filepath.Join(root, "conversation_summaries.db")
		if strings.EqualFold(filepath.Base(root), "brain") {
			dbPath = filepath.Join(filepath.Dir(root), "conversation_summaries.db")
		}
		if st, err := os.Stat(dbPath); err != nil || st.IsDir() {
			continue
		}
		db, err := openReadOnlySQLite(dbPath)
		if err != nil {
			continue
		}
		if sqliteTableExists(db, "conversation_summaries") {
			titleExpr := "''"
			if sqliteColumnExists(db, "conversation_summaries", "title") {
				titleExpr = "COALESCE(title, '')"
			}
			agentNameExpr := "''"
			if sqliteColumnExists(db, "conversation_summaries", "agent_name") {
				agentNameExpr = "COALESCE(agent_name, '')"
			}
			parentExpr := "''"
			if sqliteColumnExists(db, "conversation_summaries", "parent_conversation_id") {
				parentExpr = "COALESCE(parent_conversation_id, '')"
			}
			statusExpr := "''"
			if sqliteColumnExists(db, "conversation_summaries", "status") {
				statusExpr = "COALESCE(status, '')"
			}
			hasNotFullyIdleCol := sqliteColumnExists(db, "conversation_summaries", "not_fully_idle")
			notFullyIdleExpr := "'0'"
			if hasNotFullyIdleCol {
				notFullyIdleExpr = "COALESCE(CAST(not_fully_idle AS TEXT), '0')"
			}
			killedExpr := "'0'"
			if sqliteColumnExists(db, "conversation_summaries", "killed") {
				killedExpr = "COALESCE(CAST(killed AS TEXT), '0')"
			}
			lastModExpr := "''"
			if sqliteColumnExists(db, "conversation_summaries", "last_modified_time") {
				lastModExpr = "COALESCE(CAST(last_modified_time AS TEXT), '')"
			}
			q := `SELECT conversation_id, COALESCE(workspace_uris, ''), ` + titleExpr + `, ` + agentNameExpr + `, ` + parentExpr + `, ` + statusExpr + `, ` + notFullyIdleExpr + `, ` + killedExpr + `, ` + lastModExpr + ` FROM conversation_summaries`
			rows, err := db.Query(q)
			if err == nil {
				for rows.Next() {
					var convID, rawURIs, title, agentName, parentID, status, rawNotIdle, rawKilled, rawLastMod string
					if rows.Scan(&convID, &rawURIs, &title, &agentName, &parentID, &status, &rawNotIdle, &rawKilled, &rawLastMod) == nil && convID != "" {
						m := out[convID]
						rowMod := parseFlexibleTimestamp(rawLastMod, time.Time{})
						isNewer := m.LastModifiedAt.IsZero() || (!rowMod.IsZero() && !rowMod.Before(m.LastModifiedAt))
						if cwd := firstWorkspacePathFromURIs(rawURIs); cwd != "" && (m.Cwd == "" || isNewer) {
							m.Cwd = cwd
						}
						if t := strings.TrimSpace(title); t != "" && (m.Title == "" || isNewer) {
							m.Title = t
						}
						if an := strings.TrimSpace(agentName); an != "" && (m.AgentName == "" || isNewer) {
							m.AgentName = an
						}
						if p := strings.TrimSpace(parentID); p != "" && p != convID && (m.ParentSessionID == "" || isNewer) {
							m.ParentSessionID = p
							parentMap[convID] = p
						}
						if isNewer {
							if s := strings.TrimSpace(status); s != "" {
								m.Status = s
							}
							if hasNotFullyIdleCol {
								m.HasNotFullyIdleCol = true
								m.NotFullyIdle = parseSQLiteBool(rawNotIdle)
							}
							m.Killed = parseSQLiteBool(rawKilled)
							if !rowMod.IsZero() {
								m.LastModifiedAt = rowMod
							}
						}
						out[convID] = m
					}
				}
				_ = rows.Close()
			}
		}
		if sqliteTableExists(db, "conversation_parents") {
			rows, err := db.Query(`SELECT conversation_id, parent_id FROM conversation_parents WHERE parent_id != ''`)
			if err == nil {
				for rows.Next() {
					var convID, parentID string
					if rows.Scan(&convID, &parentID) == nil && convID != "" && parentID != "" && parentID != convID {
						m := out[convID]
						if m.ParentSessionID == "" {
							m.ParentSessionID = parentID
						}
						if parentMap[convID] == "" {
							parentMap[convID] = parentID
						}
						out[convID] = m
					}
				}
				_ = rows.Close()
			}
		}
		_ = db.Close()
	}
	// 解析多层父会话链至根会话，确保嵌套子代理统一归并。
	for convID, m := range out {
		cur := m.ParentSessionID
		if cur == "" {
			continue
		}
		seen := map[string]struct{}{convID: {}, cur: {}}
		for depth := 0; depth < 8; depth++ {
			next := parentMap[cur]
			if next == "" {
				break
			}
			if _, loop := seen[next]; loop {
				break
			}
			seen[next] = struct{}{}
			cur = next
		}
		if cur != convID {
			m.ParentSessionID = cur
			if m.Cwd == "" {
				if pm, ok := out[cur]; ok && pm.Cwd != "" {
					m.Cwd = pm.Cwd
				}
			}
			out[convID] = m
		}
	}
	// 对主会话：若自动生成标题为空或纯英文，则检查 transcript 首条用户提问，含中文时优先取中文首句。
	for convID, m := range out {
		if m.ParentSessionID != "" {
			continue
		}
		if m.Title != "" && hasCJK(m.Title) {
			continue
		}
		for _, root := range roots {
			if strings.TrimSpace(root) == "" {
				continue
			}
			tp := antigravityTranscriptPathForRoot(root, convID)
			if prompt := firstAntigravityUserPrompt(tp); prompt != "" {
				m.Title = choosePreferredSessionTitle(m.Title, prompt, defaultSummaryRunes)
				out[convID] = m
				break
			}
		}
	}
	return out
}

func firstWorkspacePathFromURIs(raw string) string {
	raw = strings.TrimSpace(raw)
	if raw == "" {
		return ""
	}
	var candidates []string
	if strings.HasPrefix(raw, "[") {
		_ = json.Unmarshal([]byte(raw), &candidates)
	}
	if len(candidates) == 0 {
		for _, part := range strings.Split(raw, ",") {
			if s := strings.TrimSpace(part); s != "" {
				candidates = append(candidates, s)
			}
		}
	}
	for _, uri := range candidates {
		uri = strings.TrimSpace(uri)
		if uri == "" {
			continue
		}
		if strings.HasPrefix(uri, "file://") {
			if parsed, err := url.Parse(uri); err == nil && parsed.Path != "" {
				p := parsed.Path
				if runtime.GOOS == "windows" && len(p) >= 3 && p[0] == '/' && p[2] == ':' {
					p = p[1:]
				}
				return filepath.Clean(p)
			}
			return strings.TrimPrefix(uri, "file://")
		}
		if strings.HasPrefix(uri, "/") || (len(uri) >= 2 && uri[1] == ':') {
			return filepath.Clean(uri)
		}
	}
	return ""
}

func antigravityConvIDFromPath(path string) string {
	// .../brain/<convID>/.system_generated/logs/transcript.jsonl
	logsDir := filepath.Dir(path)
	sysDir := filepath.Dir(logsDir)
	convDir := filepath.Dir(sysDir)
	id := filepath.Base(convDir)
	if id == "" || id == "." || id == string(filepath.Separator) {
		return strings.TrimSuffix(filepath.Base(path), ".jsonl")
	}
	return id
}

// ParseAntigravityUsageFile 按字节偏移增量读取 Antigravity transcript.jsonl。
// 已实测验证：Antigravity 的 input_tokens 不含 cache_read_tokens，直接映射即可。
func ParseAntigravityUsageFile(path string, fromOffset int64, cwd string) (events []apitypes.UsageEvent, newOffset int64, err error) {
	return ParseAntigravityUsageFileWithMeta(path, fromOffset, antigravitySessionMeta{Cwd: cwd})
}

// ParseAntigravityUsageFileWithMeta 按字节偏移增量读取并附加会话标题与父会话信息。
func ParseAntigravityUsageFileWithMeta(path string, fromOffset int64, meta antigravitySessionMeta) (events []apitypes.UsageEvent, newOffset int64, err error) {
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

	convID := antigravityConvIDFromPath(path)
	convTiming := loadAntigravityConvTiming(path)
	if meta.ParentSessionID == "" && (strings.TrimSpace(meta.Title) == "" || !hasCJK(meta.Title)) {
		if prompt := firstAntigravityUserPrompt(path); prompt != "" {
			meta.Title = choosePreferredSessionTitle(meta.Title, prompt, defaultSummaryRunes)
		}
	}
	seen := map[string]struct{}{}
	r := bufio.NewReader(f)
	pos := fromOffset
	expectTurnStart := fromOffset == 0
	for {
		lineStart := pos
		line, readErr := r.ReadString('\n')
		if len(line) > 0 {
			pos += int64(len(line))
			trim := strings.TrimSpace(line)
			if trim != "" {
				hasUsage := strings.Contains(trim, "input_tokens") || strings.Contains(trim, "output_tokens")
				if hasUsage {
					if ev, ok := parseAntigravityLine(trim, convID, meta, lineStart, convTiming); ok {
						if _, dup := seen[ev.DedupeKey]; !dup {
							seen[ev.DedupeKey] = struct{}{}
							if expectTurnStart {
								ev.IsTurnStart = true
								expectTurnStart = false
							}
							events = append(events, ev)
						}
					}
				} else if strings.Contains(trim, `"user"`) || strings.Contains(trim, `"USER_INPUT"`) {
					var rec map[string]interface{}
					if json.Unmarshal([]byte(trim), &rec) == nil {
						t := strings.ToLower(strField(rec, "type"))
						role := strings.ToLower(strField(rec, "role"))
						if t == "user" || t == "user_input" || role == "user" {
							expectTurnStart = true
						}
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
			return events, pos, readErr
		}
	}
	return events, pos, nil
}

func parseAntigravityLine(line, convID string, meta antigravitySessionMeta, lineStart int64, convTiming map[int64]agStepTiming) (apitypes.UsageEvent, bool) {
	var rec map[string]interface{}
	if err := json.Unmarshal([]byte(line), &rec); err != nil {
		return apitypes.UsageEvent{}, false
	}
	in := maxZero(int64Field(rec, "input_tokens"))
	out := maxZero(int64Field(rec, "output_tokens"))
	ch := maxZero(int64Field(rec, "cache_read_tokens"))
	cw := maxZero(int64Field(rec, "cache_write_tokens"))
	re := maxZero(int64Field(rec, "reasoning_tokens"))
	if in == 0 && out == 0 && ch == 0 && cw == 0 && re == 0 {
		return apitypes.UsageEvent{}, false
	}
	at := parseTimeField(rec, "created_at")
	if at.IsZero() {
		at = parseTimeField(rec, "timestamp")
	}
	if at.IsZero() {
		at = time.Now().UTC()
	}
	stepKey := "off:" + itoa(lineStart)
	var stepIdx int64
	hasStep := false
	if _, ok := rec["step_index"]; ok {
		stepIdx = int64Field(rec, "step_index")
		stepKey = "step:" + itoa(stepIdx)
		hasStep = true
	}
	parentSID := strings.TrimSpace(meta.ParentSessionID)
	if parentSID == convID {
		parentSID = ""
	}
	durMs := maxZero(firstInt64Field(rec, "duration_ms", "latency_ms"))
	ttftMs := maxZero(firstInt64Field(rec, "ttft_ms", "time_to_first_token_ms"))
	streamMs := maxZero(firstInt64Field(rec, "streaming_ms", "generation_ms"))
	responseModel := firstNonEmptyStr(strField(rec, "response_model"), strField(rec, "served_model"))
	if hasStep && len(convTiming) > 0 {
		if ct, ok := convTiming[stepIdx]; ok {
			if ttftMs == 0 && ct.TTFTMs > 0 {
				ttftMs = ct.TTFTMs
			}
			if streamMs == 0 && ct.StreamingMs > 0 {
				streamMs = ct.StreamingMs
			}
			if durMs == 0 && ct.DurationMs > 0 {
				durMs = ct.DurationMs
			}
			if responseModel == "" && ct.ResponseModel != "" {
				responseModel = ct.ResponseModel
			}
		}
	}
	model := firstNonEmptyStr(strField(rec, "model"), responseModel, "unknown")
	if durMs == 0 && ttftMs > 0 && streamMs > 0 {
		durMs = ttftMs + streamMs
	}
	return apitypes.UsageEvent{
		DedupeKey:        "antigravity:" + convID + ":" + stepKey,
		Agent:            "antigravity",
		Model:            model,
		ResponseModel:    responseModel,
		SessionID:        convID,
		ParentSessionID:  parentSID,
		SessionTitle:     strings.TrimSpace(meta.Title),
		Cwd:              strings.TrimSpace(meta.Cwd),
		OccurredAt:       at,
		InputTokens:      in,
		OutputTokens:     out,
		ReasoningTokens:  re,
		CacheWriteTokens: cw,
		CacheHitTokens:   ch,
		DurationMs:       durMs,
		TTFTMs:           ttftMs,
		StreamingMs:      streamMs,
	}, true
}
