package mcpclients

import (
	"bytes"
	"fmt"
	"strings"

	toml "github.com/pelletier/go-toml/v2"
)

// parseTOMLDocument 使用 pelletier/go-toml/v2 解析 TOML 文本为通用 map。
func parseTOMLDocument(raw []byte) (map[string]any, error) {
	cleaned := strings.TrimPrefix(string(raw), "\uFEFF")
	if strings.TrimSpace(cleaned) == "" {
		return map[string]any{}, nil
	}
	var doc map[string]any
	if err := toml.Unmarshal([]byte(cleaned), &doc); err != nil {
		return nil, fmt.Errorf("invalid TOML: %w", err)
	}
	if doc == nil {
		doc = map[string]any{}
	}
	return doc, nil
}

// extractTOMLMCPServers 读取 Codex TOML 文档中的 [mcp_servers] 表。
func extractTOMLMCPServers(raw []byte) (map[string]map[string]any, error) {
	doc, err := parseTOMLDocument(raw)
	if err != nil {
		return nil, err
	}
	rawTable, exists := doc["mcp_servers"]
	if !exists || rawTable == nil {
		return map[string]map[string]any{}, nil
	}
	table, ok := rawTable.(map[string]any)
	if !ok {
		return nil, fmt.Errorf("TOML key mcp_servers must be a table")
	}
	out := make(map[string]map[string]any, len(table))
	for k, v := range table {
		if entry, ok := v.(map[string]any); ok {
			out[k] = entry
		}
	}
	return out, nil
}

// formatTOMLKey 将 TOML 键名按规范格式化（合法裸键直接输出，其余按基本字符串转义）。
func formatTOMLKey(k string) string {
	if isBareTOMLKey(k) {
		return k
	}
	return formatTOMLString(k)
}

func isBareTOMLKey(k string) bool {
	if k == "" {
		return false
	}
	for i := 0; i < len(k); i++ {
		c := k[i]
		isValid := (c >= 'a' && c <= 'z') ||
			(c >= 'A' && c <= 'Z') ||
			(c >= '0' && c <= '9') ||
			c == '_' || c == '-'
		if !isValid {
			return false
		}
	}
	return true
}

func formatTOMLString(s string) string {
	var b strings.Builder
	b.Grow(len(s) + 2)
	b.WriteByte('"')
	for _, r := range s {
		switch r {
		case '\\':
			b.WriteString(`\\`)
		case '"':
			b.WriteString(`\"`)
		case '\b':
			b.WriteString(`\b`)
		case '\t':
			b.WriteString(`\t`)
		case '\n':
			b.WriteString(`\n`)
		case '\f':
			b.WriteString(`\f`)
		case '\r':
			b.WriteString(`\r`)
		default:
			if r >= 0 && r < 0x20 || r == 0x7f {
				fmt.Fprintf(&b, `\u%04X`, r)
			} else {
				b.WriteRune(r)
			}
		}
	}
	b.WriteByte('"')
	return b.String()
}

func buildCodexServerSectionLines(serverKey, mcpURL, token string) []string {
	lines := []string{
		fmt.Sprintf("[mcp_servers.%s]", formatTOMLKey(serverKey)),
		fmt.Sprintf("url = %s", formatTOMLString(mcpURL)),
	}
	if strings.TrimSpace(token) != "" {
		lines = append(lines, fmt.Sprintf("http_headers = { Authorization = %s }", formatTOMLString("Bearer "+token)))
	}
	return lines
}

type tomlSection struct {
	headerPath   []string
	isArrayTable bool
	lines        []string
}

// splitTOMLSections 在感知多行字符串（""" / ”'）的前提下，将 TOML 文本拆分为节块以保留注释与布局。
func splitTOMLSections(text string) []tomlSection {
	norm := strings.ReplaceAll(strings.TrimPrefix(text, "\uFEFF"), "\r\n", "\n")
	if strings.TrimSpace(norm) == "" {
		return nil
	}
	rawLines := strings.Split(strings.TrimSuffix(norm, "\n"), "\n")

	var sections []tomlSection
	cur := tomlSection{}
	hasCur := false

	inMultiBasic := false
	inMultiLiteral := false

	for _, line := range rawLines {
		if !inMultiBasic && !inMultiLiteral {
			if hdrPath, isArr, ok := parseTOMLHeaderLine(line); ok {
				if hasCur {
					sections = append(sections, cur)
				}
				cur = tomlSection{
					headerPath:   hdrPath,
					isArrayTable: isArr,
					lines:        []string{line},
				}
				hasCur = true
				continue
			}
		}
		if !hasCur {
			hasCur = true
		}
		cur.lines = append(cur.lines, line)
		inMultiBasic, inMultiLiteral = advanceTOMLMultilineState(line, inMultiBasic, inMultiLiteral)
	}
	if hasCur {
		sections = append(sections, cur)
	}
	return sections
}

func advanceTOMLMultilineState(line string, inMultiBasic, inMultiLiteral bool) (bool, bool) {
	inBasic := false
	inLiteral := false
	for i := 0; i < len(line); {
		if inMultiBasic {
			if line[i] == '\\' {
				i += 2
				continue
			}
			if strings.HasPrefix(line[i:], `"""`) {
				inMultiBasic = false
				i += 3
				continue
			}
			i++
			continue
		}
		if inMultiLiteral {
			if strings.HasPrefix(line[i:], `'''`) {
				inMultiLiteral = false
				i += 3
				continue
			}
			i++
			continue
		}
		if inBasic {
			if line[i] == '\\' {
				i += 2
				continue
			}
			if line[i] == '"' {
				inBasic = false
			}
			i++
			continue
		}
		if inLiteral {
			if line[i] == '\'' {
				inLiteral = false
			}
			i++
			continue
		}
		if line[i] == '#' {
			break
		}
		if strings.HasPrefix(line[i:], `"""`) {
			inMultiBasic = true
			i += 3
			continue
		}
		if strings.HasPrefix(line[i:], `'''`) {
			inMultiLiteral = true
			i += 3
			continue
		}
		if line[i] == '"' {
			inBasic = true
			i++
			continue
		}
		if line[i] == '\'' {
			inLiteral = true
			i++
			continue
		}
		i++
	}
	return inMultiBasic, inMultiLiteral
}

func parseTOMLHeaderLine(line string) ([]string, bool, bool) {
	trimmed := strings.TrimSpace(line)
	if len(trimmed) < 3 || trimmed[0] != '[' {
		return nil, false, false
	}
	isArr := strings.HasPrefix(trimmed, "[[")
	start := 1
	if isArr {
		start = 2
	}
	endIdx := -1
	inBasic := false
	inLiteral := false
	for i := start; i < len(trimmed); i++ {
		ch := trimmed[i]
		if inBasic {
			if ch == '\\' && i+1 < len(trimmed) {
				i++
				continue
			}
			if ch == '"' {
				inBasic = false
			}
			continue
		}
		if inLiteral {
			if ch == '\'' {
				inLiteral = false
			}
			continue
		}
		if ch == '"' {
			inBasic = true
			continue
		}
		if ch == '\'' {
			inLiteral = true
			continue
		}
		if ch == ']' {
			if isArr {
				if i+1 < len(trimmed) && trimmed[i+1] == ']' {
					endIdx = i
					break
				}
				return nil, false, false
			}
			endIdx = i
			break
		}
	}
	if endIdx < 0 {
		return nil, false, false
	}
	closeLen := 1
	if isArr {
		closeLen = 2
	}
	rest := strings.TrimSpace(trimmed[endIdx+closeLen:])
	if rest != "" && !strings.HasPrefix(rest, "#") {
		return nil, false, false
	}
	keys, ok := parseTOMLDottedKeys(trimmed[start:endIdx])
	if !ok || len(keys) == 0 {
		return nil, false, false
	}
	return keys, isArr, true
}

func parseTOMLDottedKeys(raw string) ([]string, bool) {
	s := strings.TrimSpace(raw)
	if s == "" {
		return nil, false
	}
	var keys []string
	i := 0
	for i < len(s) {
		for i < len(s) && (s[i] == ' ' || s[i] == '\t') {
			i++
		}
		if i >= len(s) {
			return nil, false
		}
		var seg string
		switch s[i] {
		case '"':
			var b strings.Builder
			i++
			closed := false
			for i < len(s) {
				if s[i] == '\\' && i+1 < len(s) {
					switch s[i+1] {
					case '"', '\\':
						b.WriteByte(s[i+1])
					case 'n':
						b.WriteByte('\n')
					case 't':
						b.WriteByte('\t')
					case 'r':
						b.WriteByte('\r')
					default:
						b.WriteByte(s[i+1])
					}
					i += 2
					continue
				}
				if s[i] == '"' {
					i++
					closed = true
					break
				}
				b.WriteByte(s[i])
				i++
			}
			if !closed {
				return nil, false
			}
			seg = b.String()
		case '\'':
			start := i + 1
			end := strings.IndexByte(s[start:], '\'')
			if end < 0 {
				return nil, false
			}
			seg = s[start : start+end]
			i = start + end + 1
		default:
			start := i
			for i < len(s) && s[i] != '.' && s[i] != ' ' && s[i] != '\t' {
				i++
			}
			seg = s[start:i]
			if !isBareTOMLKey(seg) {
				return nil, false
			}
		}
		keys = append(keys, seg)
		for i < len(s) && (s[i] == ' ' || s[i] == '\t') {
			i++
		}
		if i == len(s) {
			break
		}
		if s[i] != '.' {
			return nil, false
		}
		i++
	}
	return keys, true
}

// filterTOMLSectionAssignments 移除节内匹配指定前缀键路径的赋值语句（支持多行数组/内联表/多行字符串）。
func filterTOMLSectionAssignments(lines []string, isHeaderPresent bool, matchPrefix func(keys []string) bool) ([]string, bool) {
	startIdx := 0
	out := make([]string, 0, len(lines))
	if isHeaderPresent && len(lines) > 0 {
		out = append(out, lines[0])
		startIdx = 1
	}

	removed := false
	inMultiBasic := false
	inMultiLiteral := false
	skipping := false
	braceDepth := 0
	bracketDepth := 0

	for i := startIdx; i < len(lines); i++ {
		line := lines[i]
		if skipping {
			inMultiBasic, inMultiLiteral, braceDepth, bracketDepth = trackTOMLValueDepth(
				line, inMultiBasic, inMultiLiteral, braceDepth, bracketDepth,
			)
			if !inMultiBasic && !inMultiLiteral && braceDepth <= 0 && bracketDepth <= 0 {
				skipping = false
			}
			continue
		}
		if !inMultiBasic && !inMultiLiteral {
			if keys, valPart, ok := parseTOMLAssignmentLine(line); ok && matchPrefix(keys) {
				removed = true
				inMultiBasic, inMultiLiteral, braceDepth, bracketDepth = trackTOMLValueDepth(
					valPart, false, false, 0, 0,
				)
				if inMultiBasic || inMultiLiteral || braceDepth > 0 || bracketDepth > 0 {
					skipping = true
				}
				continue
			}
		}
		out = append(out, line)
		inMultiBasic, inMultiLiteral = advanceTOMLMultilineState(line, inMultiBasic, inMultiLiteral)
	}
	return out, removed
}

func parseTOMLAssignmentLine(line string) ([]string, string, bool) {
	trimmed := strings.TrimSpace(line)
	if trimmed == "" || strings.HasPrefix(trimmed, "#") || strings.HasPrefix(trimmed, "[") {
		return nil, "", false
	}
	eqIdx := -1
	inBasic := false
	inLiteral := false
	for i := 0; i < len(trimmed); i++ {
		ch := trimmed[i]
		if inBasic {
			if ch == '\\' && i+1 < len(trimmed) {
				i++
				continue
			}
			if ch == '"' {
				inBasic = false
			}
			continue
		}
		if inLiteral {
			if ch == '\'' {
				inLiteral = false
			}
			continue
		}
		if ch == '"' {
			inBasic = true
			continue
		}
		if ch == '\'' {
			inLiteral = true
			continue
		}
		if ch == '#' {
			break
		}
		if ch == '=' {
			eqIdx = i
			break
		}
	}
	if eqIdx <= 0 {
		return nil, "", false
	}
	keys, ok := parseTOMLDottedKeys(trimmed[:eqIdx])
	if !ok || len(keys) == 0 {
		return nil, "", false
	}
	return keys, trimmed[eqIdx+1:], true
}

func trackTOMLValueDepth(s string, inMultiBasic, inMultiLiteral bool, braceDepth, bracketDepth int) (bool, bool, int, int) {
	inBasic := false
	inLiteral := false
	for i := 0; i < len(s); {
		if inMultiBasic {
			if s[i] == '\\' {
				i += 2
				continue
			}
			if strings.HasPrefix(s[i:], `"""`) {
				inMultiBasic = false
				i += 3
				continue
			}
			i++
			continue
		}
		if inMultiLiteral {
			if strings.HasPrefix(s[i:], `'''`) {
				inMultiLiteral = false
				i += 3
				continue
			}
			i++
			continue
		}
		if inBasic {
			if s[i] == '\\' {
				i += 2
				continue
			}
			if s[i] == '"' {
				inBasic = false
			}
			i++
			continue
		}
		if inLiteral {
			if s[i] == '\'' {
				inLiteral = false
			}
			i++
			continue
		}
		if s[i] == '#' {
			break
		}
		if strings.HasPrefix(s[i:], `"""`) {
			inMultiBasic = true
			i += 3
			continue
		}
		if strings.HasPrefix(s[i:], `'''`) {
			inMultiLiteral = true
			i += 3
			continue
		}
		switch s[i] {
		case '"':
			inBasic = true
		case '\'':
			inLiteral = true
		case '{':
			braceDepth++
		case '}':
			if braceDepth > 0 {
				braceDepth--
			}
		case '[':
			bracketDepth++
		case ']':
			if bracketDepth > 0 {
				bracketDepth--
			}
		}
		i++
	}
	return inMultiBasic, inMultiLiteral, braceDepth, bracketDepth
}

func joinTOMLSections(sections []tomlSection) string {
	var blocks []string
	for _, sec := range sections {
		lines := trimSectionOuterBlanks(sec.lines)
		if len(lines) == 0 {
			continue
		}
		blocks = append(blocks, strings.Join(lines, "\n"))
	}
	if len(blocks) == 0 {
		return ""
	}
	return strings.Join(blocks, "\n\n") + "\n"
}

func trimSectionOuterBlanks(lines []string) []string {
	start := 0
	for start < len(lines) && strings.TrimSpace(lines[start]) == "" {
		start++
	}
	end := len(lines)
	for end > start && strings.TrimSpace(lines[end-1]) == "" {
		end--
	}
	return lines[start:end]
}

func sectionHasMeaningfulBody(sec tomlSection) bool {
	start := 0
	if len(sec.headerPath) > 0 {
		start = 1
	}
	for i := start; i < len(sec.lines); i++ {
		if strings.TrimSpace(sec.lines[i]) != "" {
			return true
		}
	}
	return false
}

// mergeCodexTOMLConfig 在保留无关节块与注释的前提下，更新 [mcp_servers.<serverKey>] 并按需归档旧上游。
func mergeCodexTOMLConfig(existing []byte, fileExists bool, opts MergeOptions) (MergeResult, error) {
	serverKey := effectiveServerKey(opts.ServerKey)
	doc, err := parseTOMLDocument(existing)
	if err != nil {
		return MergeResult{}, err
	}
	if rawTable, exists := doc["mcp_servers"]; exists && rawTable != nil {
		if _, ok := rawTable.(map[string]any); !ok {
			return MergeResult{}, fmt.Errorf("TOML key mcp_servers must be a table")
		}
	}

	existingServers, err := extractTOMLMCPServers(existing)
	if err != nil {
		return MergeResult{}, err
	}

	// 计算需归档的旧条目（跳过网关自身条目）
	archiveSet := make(map[string]bool)
	var archived []string
	for _, rawKey := range dedupeTrimStrings(opts.ArchiveUpstreams) {
		entry, exists := existingServers[rawKey]
		if !exists {
			continue
		}
		entryURL := extractMapURL(entry)
		if IsGatewayEntry(rawKey, entryURL, serverKey, opts.MCPURL) {
			continue
		}
		archiveSet[rawKey] = true
		archived = append(archived, rawKey)
	}

	removeKeys := make(map[string]bool, len(archiveSet)+1)
	for k := range archiveSet {
		removeKeys[k] = true
	}
	removeKeys[serverKey] = true

	sections := splitTOMLSections(string(existing))
	insertAt := -1
	kept := make([]tomlSection, 0, len(sections)+1)

	for _, sec := range sections {
		if len(sec.headerPath) >= 2 && sec.headerPath[0] == "mcp_servers" {
			key := sec.headerPath[1]
			if removeKeys[key] {
				if key == serverKey && len(sec.headerPath) == 2 && insertAt < 0 {
					insertAt = len(kept)
				}
				continue
			}
		}
		if len(sec.headerPath) == 1 && sec.headerPath[0] == "mcp_servers" && !sec.isArrayTable {
			filtered, _ := filterTOMLSectionAssignments(sec.lines, true, func(keys []string) bool {
				return len(keys) >= 1 && removeKeys[keys[0]]
			})
			sec.lines = filtered
			// 若显式 [mcp_servers] 节体被清空，则省略该空头（隐式表由子表头承担）
			if !sectionHasMeaningfulBody(sec) {
				continue
			}
		} else if len(sec.headerPath) == 0 {
			filtered, _ := filterTOMLSectionAssignments(sec.lines, false, func(keys []string) bool {
				return len(keys) >= 2 && keys[0] == "mcp_servers" && removeKeys[keys[1]]
			})
			sec.lines = filtered
			if !sectionHasMeaningfulBody(sec) {
				continue
			}
		}
		kept = append(kept, sec)
	}

	newSec := tomlSection{
		headerPath: []string{"mcp_servers", serverKey},
		lines:      buildCodexServerSectionLines(serverKey, opts.MCPURL, opts.Token),
	}
	if insertAt >= 0 && insertAt <= len(kept) {
		kept = append(kept[:insertAt], append([]tomlSection{newSec}, kept[insertAt:]...)...)
	} else {
		kept = append(kept, newSec)
	}

	nextText := joinTOMLSections(kept)
	nextBytes := []byte(nextText)

	// 二次校验：用 pelletier/go-toml/v2 验证产物合法性，并兜底处理罕见的根级内联表 mcp_servers = { ... }。
	parsedCheck, checkErr := parseTOMLDocument(nextBytes)
	needsFallback := checkErr != nil
	if !needsFallback {
		if ms, ok := parsedCheck["mcp_servers"].(map[string]any); ok {
			for k := range archiveSet {
				if _, stillThere := ms[k]; stillThere {
					needsFallback = true
					break
				}
			}
		}
	}
	if needsFallback {
		fallbackBytes, fbErr := mergeCodexTOMLFallback(doc, serverKey, opts.MCPURL, opts.Token, archiveSet)
		if fbErr != nil {
			return MergeResult{}, fbErr
		}
		nextBytes = fallbackBytes
	}

	// 检查幂等性：规范化行尾后完全一致时视为未变化
	unchanged := fileExists && bytes.Equal(normalizeLineEndings(existing), nextBytes)
	if unchanged {
		nextBytes = append([]byte(nil), existing...)
	}

	return MergeResult{
		NextBytes:         nextBytes,
		Unchanged:         unchanged,
		ArchivedUpstreams: archived,
		ServerKey:         serverKey,
	}, nil
}

func mergeCodexTOMLFallback(doc map[string]any, serverKey, mcpURL, token string, archiveSet map[string]bool) ([]byte, error) {
	clone := make(map[string]any, len(doc))
	for k, v := range doc {
		clone[k] = v
	}
	ms, _ := clone["mcp_servers"].(map[string]any)
	newMS := make(map[string]any, len(ms)+1)
	for k, v := range ms {
		if archiveSet[k] || k == serverKey {
			continue
		}
		newMS[k] = v
	}
	entry := map[string]any{"url": mcpURL}
	if strings.TrimSpace(token) != "" {
		entry["http_headers"] = map[string]any{
			"Authorization": "Bearer " + token,
		}
	}
	newMS[serverKey] = entry
	clone["mcp_servers"] = newMS
	out, err := toml.Marshal(clone)
	if err != nil {
		return nil, err
	}
	if len(out) > 0 && out[len(out)-1] != '\n' {
		out = append(out, '\n')
	}
	return out, nil
}

// removeCodexTOMLEntry 从 Codex TOML 文件中精准移除网关条目并清理空的 [mcp_servers] 容器。
func removeCodexTOMLEntry(existing []byte, serverKey string) ([]byte, bool, bool, error) {
	key := effectiveServerKey(serverKey)
	doc, err := parseTOMLDocument(existing)
	if err != nil {
		return nil, false, false, err
	}
	servers, err := extractTOMLMCPServers(existing)
	if err != nil {
		return nil, false, false, err
	}
	if _, exists := servers[key]; !exists {
		return existing, false, len(doc) == 0 && strings.TrimSpace(string(existing)) == "", nil
	}

	sections := splitTOMLSections(string(existing))
	kept := make([]tomlSection, 0, len(sections))
	for _, sec := range sections {
		if len(sec.headerPath) >= 2 && sec.headerPath[0] == "mcp_servers" && sec.headerPath[1] == key {
			continue
		}
		if len(sec.headerPath) == 1 && sec.headerPath[0] == "mcp_servers" && !sec.isArrayTable {
			filtered, _ := filterTOMLSectionAssignments(sec.lines, true, func(keys []string) bool {
				return len(keys) >= 1 && keys[0] == key
			})
			sec.lines = filtered
			if !sectionHasMeaningfulBody(sec) {
				continue
			}
		} else if len(sec.headerPath) == 0 {
			filtered, _ := filterTOMLSectionAssignments(sec.lines, false, func(keys []string) bool {
				return len(keys) >= 2 && keys[0] == "mcp_servers" && keys[1] == key
			})
			sec.lines = filtered
			if !sectionHasMeaningfulBody(sec) {
				continue
			}
		}
		kept = append(kept, sec)
	}

	nextText := joinTOMLSections(kept)
	nextBytes := []byte(nextText)

	parsedCheck, checkErr := parseTOMLDocument(nextBytes)
	stillPresent := false
	if checkErr == nil {
		if ms, ok := parsedCheck["mcp_servers"].(map[string]any); ok {
			_, stillPresent = ms[key]
		}
	}
	if checkErr != nil || stillPresent {
		// 内联表兜底清理
		if ms, ok := doc["mcp_servers"].(map[string]any); ok {
			delete(ms, key)
			if len(ms) == 0 {
				delete(doc, "mcp_servers")
			}
		}
		if len(doc) == 0 {
			return nil, true, true, nil
		}
		out, err := toml.Marshal(doc)
		if err != nil {
			return nil, false, false, err
		}
		if len(out) > 0 && out[len(out)-1] != '\n' {
			out = append(out, '\n')
		}
		return out, true, false, nil
	}

	emptyDoc := len(parsedCheck) == 0 && strings.TrimSpace(nextText) == ""
	return nextBytes, true, emptyDoc, nil
}

func normalizeLineEndings(b []byte) []byte {
	return bytes.ReplaceAll(bytes.TrimPrefix(b, []byte("\uFEFF")), []byte("\r\n"), []byte("\n"))
}
