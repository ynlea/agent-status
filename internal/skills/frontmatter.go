package skills

import (
	"errors"
	"fmt"
	"os"
	"strconv"
	"strings"
	"unicode"
)

var (
	// ErrUnclosedFrontmatter 表示 SKILL.md 存在起始 `---` 分隔符但缺少闭合分隔符。
	ErrUnclosedFrontmatter = errors.New("unclosed YAML frontmatter")
)

// SkillFrontmatter 严格映射 agentskills.io 规范的 6 个标准前置字段，
// 同时将各代理厂商扩展字段（如 Cline 的 disabled、Claude 的 model/context 等）完整保留于 Extensions 中。
type SkillFrontmatter struct {
	Name          string            `json:"name,omitempty"`
	Description   string            `json:"description,omitempty"`
	License       string            `json:"license,omitempty"`
	Compatibility string            `json:"compatibility,omitempty"`
	Metadata      map[string]string `json:"metadata,omitempty"`
	AllowedTools  []string          `json:"allowed_tools,omitempty"`
	Extensions    map[string]any    `json:"extensions,omitempty"`
}

// ParsedSkillMD 表示解析 SKILL.md 后得到的前置元数据、正文与宽容校验提示。
type ParsedSkillMD struct {
	HasFrontmatter bool             `json:"has_frontmatter"`
	Frontmatter    SkillFrontmatter `json:"frontmatter"`
	RawFrontmatter string           `json:"raw_frontmatter,omitempty"`
	Body           string           `json:"body"`
	Warnings       []string         `json:"warnings,omitempty"`
}

// ParseSkillFile 从磁盘读取并解析 SKILL.md 文件。
func ParseSkillFile(path string) (*ParsedSkillMD, error) {
	data, err := os.ReadFile(path)
	if err != nil {
		return nil, err
	}
	return ParseSkillMarkdown(data)
}

// ParseSkillMarkdown 解析 SKILL.md 原始字节内容，提取 6 个标准字段并宽容保留厂商扩展字段。
func ParseSkillMarkdown(content []byte) (*ParsedSkillMD, error) {
	// 去除可选 UTF-8 BOM 并统一换行符为 LF 以便解析。
	text := strings.TrimPrefix(string(content), "\uFEFF")
	text = strings.ReplaceAll(text, "\r\n", "\n")
	text = strings.ReplaceAll(text, "\r", "\n")

	lines := strings.Split(text, "\n")
	if len(lines) == 0 || strings.TrimRight(lines[0], " \t") != "---" {
		res := &ParsedSkillMD{
			HasFrontmatter: false,
			Body:           text,
		}
		res.Warnings = append(res.Warnings, "missing YAML frontmatter")
		res.Warnings = append(res.Warnings, ValidateFrontmatter(res.Frontmatter, "")...)
		return res, nil
	}

	closeIdx := -1
	for i := 1; i < len(lines); i++ {
		trimmed := strings.TrimRight(lines[i], " \t")
		if trimmed == "---" || trimmed == "..." {
			closeIdx = i
			break
		}
	}
	if closeIdx < 0 {
		return nil, ErrUnclosedFrontmatter
	}

	fmLines := lines[1:closeIdx]
	rawFM := strings.Join(fmLines, "\n")
	body := ""
	if closeIdx+1 < len(lines) {
		body = strings.Join(lines[closeIdx+1:], "\n")
	}

	rawMap, parseWarnings := parseYAMLMapping(fmLines)
	fm := SkillFrontmatter{}
	for k, v := range rawMap {
		switch k {
		case "name":
			fm.Name = strings.TrimSpace(yamlValueToString(v))
		case "description":
			fm.Description = strings.TrimRight(yamlValueToString(v), "\n")
			if !strings.Contains(fm.Description, "\n") {
				fm.Description = strings.TrimSpace(fm.Description)
			}
		case "license":
			fm.License = strings.TrimSpace(yamlValueToString(v))
		case "compatibility":
			fm.Compatibility = strings.TrimSpace(yamlValueToString(v))
		case "metadata":
			if m, ok := v.(map[string]any); ok {
				if len(m) > 0 {
					fm.Metadata = make(map[string]string, len(m))
					for mk, mv := range m {
						fm.Metadata[mk] = yamlValueToString(mv)
					}
				}
			} else if v != nil {
				parseWarnings = append(parseWarnings, "metadata field is not a key-value map")
			}
		case "allowed-tools":
			fm.AllowedTools = parseAllowedTools(v)
		default:
			if fm.Extensions == nil {
				fm.Extensions = make(map[string]any)
			}
			fm.Extensions[k] = v
		}
	}

	warnings := append(parseWarnings, ValidateFrontmatter(fm, "")...)
	return &ParsedSkillMD{
		HasFrontmatter: true,
		Frontmatter:    fm,
		RawFrontmatter: rawFM,
		Body:           body,
		Warnings:       warnings,
	}, nil
}

// ValidateFrontmatter 按 agentskills.io 规范对标准字段做宽容校验，返回告警列表而非阻断解析。
func ValidateFrontmatter(fm SkillFrontmatter, dirSlug string) []string {
	var warnings []string

	name := strings.TrimSpace(fm.Name)
	if name == "" {
		warnings = append(warnings, "missing required frontmatter field: name")
	} else {
		if len(name) > 64 {
			warnings = append(warnings, fmt.Sprintf("frontmatter name exceeds 64 characters (%d)", len(name)))
		}
		if !isAgentSkillsNameValid(name) {
			warnings = append(warnings, fmt.Sprintf("frontmatter name %q does not match agentskills.io lowercase-hyphen convention", name))
		}
		if slug := strings.TrimSpace(dirSlug); slug != "" && name != slug {
			warnings = append(warnings, fmt.Sprintf("frontmatter name %q does not match directory name %q", name, slug))
		}
	}

	desc := strings.TrimSpace(fm.Description)
	if desc == "" {
		warnings = append(warnings, "missing required frontmatter field: description")
	} else if len(desc) > 1024 {
		warnings = append(warnings, fmt.Sprintf("frontmatter description exceeds 1024 characters (%d)", len(desc)))
	}

	if len(fm.Compatibility) > 500 {
		warnings = append(warnings, fmt.Sprintf("frontmatter compatibility exceeds 500 characters (%d)", len(fm.Compatibility)))
	}

	return warnings
}

// isAgentSkillsNameValid 检查名称是否符合 agentskills.io 规范：仅小写字母、数字和单连字符，首尾不能为连字符。
func isAgentSkillsNameValid(s string) bool {
	if s == "" || len(s) > 64 {
		return false
	}
	prevHyphen := false
	for i := 0; i < len(s); i++ {
		c := s[i]
		if c == '-' {
			if i == 0 || i == len(s)-1 || prevHyphen {
				return false
			}
			prevHyphen = true
			continue
		}
		if (c >= 'a' && c <= 'z') || (c >= '0' && c <= '9') {
			prevHyphen = false
			continue
		}
		return false
	}
	return true
}

// parseAllowedTools 兼容 agentskills.io 空格分隔字符串（含 Bash(git:*) 等括号参数）与 YAML 列表两种写法。
func parseAllowedTools(v any) []string {
	switch x := v.(type) {
	case nil:
		return nil
	case []any:
		var out []string
		for _, item := range x {
			s := strings.TrimSpace(yamlValueToString(item))
			if s != "" {
				out = append(out, s)
			}
		}
		return out
	default:
		return splitAllowedToolsString(yamlValueToString(x))
	}
}

// splitAllowedToolsString 按空白切分工具声明，同时保持括号内部参数（如 Bash(git status)）完整不被拆断。
func splitAllowedToolsString(raw string) []string {
	raw = strings.TrimSpace(raw)
	if raw == "" {
		return nil
	}
	var out []string
	var cur strings.Builder
	depth := 0
	for _, r := range raw {
		switch {
		case r == '(' || r == '[':
			depth++
			cur.WriteRune(r)
		case r == ')' || r == ']':
			if depth > 0 {
				depth--
			}
			cur.WriteRune(r)
		case depth == 0 && (unicode.IsSpace(r) || r == ','):
			if cur.Len() > 0 {
				out = append(out, cur.String())
				cur.Reset()
			}
		default:
			cur.WriteRune(r)
		}
	}
	if cur.Len() > 0 {
		out = append(out, cur.String())
	}
	return out
}

func yamlValueToString(v any) string {
	switch x := v.(type) {
	case nil:
		return ""
	case string:
		return x
	case bool:
		if x {
			return "true"
		}
		return "false"
	case int64:
		return strconv.FormatInt(x, 10)
	case float64:
		return strconv.FormatFloat(x, 'f', -1, 64)
	default:
		return fmt.Sprint(x)
	}
}

// ---- 纯 Go 轻量 YAML Frontmatter 解析器（零三方依赖） ----

func parseYAMLMapping(lines []string) (map[string]any, []string) {
	out, _, warnings := parseYAMLMapAt(lines, 0, -1)
	return out, warnings
}

func leadingIndent(line string) int {
	n := 0
	for n < len(line) && line[n] == ' ' {
		n++
	}
	return n
}

func isBlankOrComment(line string) bool {
	t := strings.TrimSpace(line)
	return t == "" || strings.HasPrefix(t, "#")
}

// parseYAMLMapAt 解析从 idx 开始、缩进层级大于 parentIndent 的 YAML 映射块。
func parseYAMLMapAt(lines []string, idx int, parentIndent int) (map[string]any, int, []string) {
	result := make(map[string]any)
	var warnings []string
	blockIndent := -1

	for idx < len(lines) {
		line := lines[idx]
		if isBlankOrComment(line) {
			idx++
			continue
		}
		indent := leadingIndent(line)
		if indent <= parentIndent {
			break
		}
		if blockIndent == -1 {
			blockIndent = indent
		} else if indent < blockIndent {
			break
		}

		trimmed := strings.TrimSpace(line)
		// 遇到同级列表项则结束当前映射。
		if strings.HasPrefix(trimmed, "- ") || trimmed == "-" {
			break
		}

		key, rest, ok := splitYAMLKeyValue(trimmed)
		if !ok {
			warnings = append(warnings, fmt.Sprintf("ignored malformed frontmatter line %d", idx+1))
			idx++
			continue
		}
		key = unquoteSimpleKey(key)
		rest = stripInlineYAMLComment(rest)
		rest = strings.TrimSpace(rest)

		// 情况 1：块标量（|、|-、|+、>、>-、>+）
		if isBlockScalarHeader(rest) {
			val, nextIdx := parseYAMLBlockScalar(lines, idx+1, indent, rest)
			result[key] = val
			idx = nextIdx
			continue
		}

		// 情况 2：同键下挂嵌套列表或嵌套映射
		if rest == "" {
			nextNonEmpty := nextSignificantLine(lines, idx+1)
			if nextNonEmpty < len(lines) {
				childIndent := leadingIndent(lines[nextNonEmpty])
				childTrim := strings.TrimSpace(lines[nextNonEmpty])
				if childIndent > indent || (childIndent == indent && (strings.HasPrefix(childTrim, "- ") || childTrim == "-")) {
					if strings.HasPrefix(childTrim, "- ") || childTrim == "-" {
						list, nextIdx, w := parseYAMLListAt(lines, nextNonEmpty, indent)
						result[key] = list
						warnings = append(warnings, w...)
						idx = nextIdx
						continue
					}
					if childIndent > indent {
						subMap, nextIdx, w := parseYAMLMapAt(lines, nextNonEmpty, indent)
						result[key] = subMap
						warnings = append(warnings, w...)
						idx = nextIdx
						continue
					}
				}
			}
			result[key] = ""
			idx++
			continue
		}

		// 情况 3：行内流式列表、流式映射或普通标量
		result[key] = parseYAMLValue(rest)
		idx++
	}

	return result, idx, warnings
}

// parseYAMLListAt 解析缩进不小于 parentIndent 的 YAML 序列块。
func parseYAMLListAt(lines []string, idx int, parentIndent int) ([]any, int, []string) {
	var items []any
	var warnings []string
	listIndent := -1

	for idx < len(lines) {
		line := lines[idx]
		if isBlankOrComment(line) {
			idx++
			continue
		}
		indent := leadingIndent(line)
		if indent < parentIndent {
			break
		}
		trimmed := strings.TrimSpace(line)
		if listIndent == -1 {
			listIndent = indent
		} else if indent != listIndent {
			break
		}
		if trimmed != "-" && !strings.HasPrefix(trimmed, "- ") {
			break
		}

		itemRest := ""
		if len(trimmed) > 2 {
			itemRest = strings.TrimSpace(trimmed[2:])
		}
		itemRest = strings.TrimSpace(stripInlineYAMLComment(itemRest))

		if itemRest == "" {
			nextNonEmpty := nextSignificantLine(lines, idx+1)
			if nextNonEmpty < len(lines) && leadingIndent(lines[nextNonEmpty]) > indent {
				childTrim := strings.TrimSpace(lines[nextNonEmpty])
				if strings.HasPrefix(childTrim, "- ") || childTrim == "-" {
					subList, nextIdx, w := parseYAMLListAt(lines, nextNonEmpty, indent+1)
					items = append(items, subList)
					warnings = append(warnings, w...)
					idx = nextIdx
					continue
				}
				subMap, nextIdx, w := parseYAMLMapAt(lines, nextNonEmpty, indent)
				items = append(items, subMap)
				warnings = append(warnings, w...)
				idx = nextIdx
				continue
			}
			items = append(items, "")
			idx++
			continue
		}

		if isBlockScalarHeader(itemRest) {
			val, nextIdx := parseYAMLBlockScalar(lines, idx+1, indent, itemRest)
			items = append(items, val)
			idx = nextIdx
			continue
		}

		// 列表项本身是一个内联映射开头（如 `- name: foo`）
		if k, vRest, ok := splitYAMLKeyValue(itemRest); ok {
			obj := make(map[string]any)
			k = unquoteSimpleKey(k)
			vRest = strings.TrimSpace(stripInlineYAMLComment(vRest))
			if vRest != "" {
				obj[k] = parseYAMLValue(vRest)
			} else {
				obj[k] = ""
			}
			idx++
			nextNonEmpty := nextSignificantLine(lines, idx)
			if nextNonEmpty < len(lines) && leadingIndent(lines[nextNonEmpty]) > indent {
				more, nextIdx, w := parseYAMLMapAt(lines, nextNonEmpty, indent)
				for mk, mv := range more {
					obj[mk] = mv
				}
				warnings = append(warnings, w...)
				idx = nextIdx
			}
			items = append(items, obj)
			continue
		}

		items = append(items, parseYAMLValue(itemRest))
		idx++
	}

	return items, idx, warnings
}

func nextSignificantLine(lines []string, start int) int {
	for i := start; i < len(lines); i++ {
		if !isBlankOrComment(lines[i]) {
			return i
		}
	}
	return len(lines)
}

func splitYAMLKeyValue(trimmed string) (key string, rest string, ok bool) {
	inSingle := false
	inDouble := false
	for i := 0; i < len(trimmed); i++ {
		c := trimmed[i]
		if c == '\'' && !inDouble {
			inSingle = !inSingle
			continue
		}
		if c == '"' && !inSingle {
			if i == 0 || trimmed[i-1] != '\\' {
				inDouble = !inDouble
			}
			continue
		}
		if !inSingle && !inDouble && c == ':' {
			// YAML 键后的冒号必须是行尾或紧跟空白，避免误拆 URL（如 https://...）。
			if i+1 == len(trimmed) || trimmed[i+1] == ' ' || trimmed[i+1] == '\t' {
				k := strings.TrimSpace(trimmed[:i])
				if k == "" {
					return "", "", false
				}
				return k, trimmed[i+1:], true
			}
		}
	}
	return "", "", false
}

func unquoteSimpleKey(k string) string {
	k = strings.TrimSpace(k)
	if len(k) >= 2 && ((k[0] == '"' && k[len(k)-1] == '"') || (k[0] == '\'' && k[len(k)-1] == '\'')) {
		return k[1 : len(k)-1]
	}
	return k
}

func stripInlineYAMLComment(s string) string {
	inSingle := false
	inDouble := false
	for i := 0; i < len(s); i++ {
		c := s[i]
		if c == '\'' && !inDouble {
			inSingle = !inSingle
			continue
		}
		if c == '"' && !inSingle {
			if i == 0 || s[i-1] != '\\' {
				inDouble = !inDouble
			}
			continue
		}
		if !inSingle && !inDouble && c == '#' {
			if i == 0 || s[i-1] == ' ' || s[i-1] == '\t' {
				return strings.TrimRight(s[:i], " \t")
			}
		}
	}
	return s
}

func isBlockScalarHeader(s string) bool {
	if s == "" {
		return false
	}
	if s[0] != '|' && s[0] != '>' {
		return false
	}
	for i := 1; i < len(s); i++ {
		c := s[i]
		if c != '-' && c != '+' && (c < '1' || c > '9') {
			return false
		}
	}
	return true
}

func parseYAMLBlockScalar(lines []string, idx int, parentIndent int, header string) (string, int) {
	style := header[0] // '|' or '>'
	chomp := byte(0)   // 0=clip, '-'=strip, '+'=keep
	explicitIndent := 0
	for i := 1; i < len(header); i++ {
		c := header[i]
		if c == '-' || c == '+' {
			chomp = c
		} else if c >= '1' && c <= '9' {
			explicitIndent = int(c - '0')
		}
	}

	var rawLines []string
	contentIndent := -1
	if explicitIndent > 0 {
		contentIndent = parentIndent + explicitIndent
	}

	for idx < len(lines) {
		line := lines[idx]
		if strings.TrimSpace(line) == "" {
			rawLines = append(rawLines, "")
			idx++
			continue
		}
		indent := leadingIndent(line)
		if indent <= parentIndent {
			break
		}
		if contentIndent == -1 {
			contentIndent = indent
		}
		if indent < contentIndent {
			break
		}
		rawLines = append(rawLines, line[contentIndent:])
		idx++
	}

	// 统计末尾空行，按 YAML chomping 规则裁剪。
	trailingBlanks := 0
	for len(rawLines) > 0 && rawLines[len(rawLines)-1] == "" {
		trailingBlanks++
		rawLines = rawLines[:len(rawLines)-1]
	}

	var body string
	if style == '|' {
		body = strings.Join(rawLines, "\n")
	} else {
		// Folded 风格（>）：普通相邻非空行折叠为空格，空行与额外缩进行保留换行。
		var b strings.Builder
		for i, l := range rawLines {
			if i == 0 {
				b.WriteString(l)
				continue
			}
			prev := rawLines[i-1]
			curIndented := len(l) > 0 && (l[0] == ' ' || l[0] == '\t')
			prevIndented := len(prev) > 0 && (prev[0] == ' ' || prev[0] == '\t')
			switch {
			case l == "":
				b.WriteByte('\n')
			case prev == "":
				// 上一行是段落空行，直接衔接正文。
				b.WriteByte('\n')
				b.WriteString(l)
			case curIndented || prevIndented:
				b.WriteByte('\n')
				b.WriteString(l)
			default:
				b.WriteByte(' ')
				b.WriteString(l)
			}
		}
		body = b.String()
	}

	switch chomp {
	case '-':
		return body, idx
	case '+':
		if body != "" || trailingBlanks > 0 {
			return body + strings.Repeat("\n", trailingBlanks+1), idx
		}
		return "", idx
	default:
		if body == "" {
			return "", idx
		}
		return body + "\n", idx
	}
}

func parseYAMLValue(raw string) any {
	s := strings.TrimSpace(raw)
	if s == "" {
		return ""
	}
	// 行内流式列表 [...]
	if strings.HasPrefix(s, "[") && strings.HasSuffix(s, "]") {
		inner := strings.TrimSpace(s[1 : len(s)-1])
		if inner == "" {
			return []any{}
		}
		parts := splitFlowTopLevel(inner, ',')
		out := make([]any, 0, len(parts))
		for _, p := range parts {
			p = strings.TrimSpace(p)
			if p == "" {
				continue
			}
			out = append(out, parseYAMLValue(p))
		}
		return out
	}
	// 行内流式映射 {...}
	if strings.HasPrefix(s, "{") && strings.HasSuffix(s, "}") {
		inner := strings.TrimSpace(s[1 : len(s)-1])
		out := make(map[string]any)
		if inner == "" {
			return out
		}
		parts := splitFlowTopLevel(inner, ',')
		for _, p := range parts {
			p = strings.TrimSpace(p)
			if p == "" {
				continue
			}
			if k, v, ok := splitYAMLKeyValue(p); ok {
				out[unquoteSimpleKey(k)] = parseYAMLValue(v)
			}
		}
		return out
	}
	// 双引号字符串
	if len(s) >= 2 && s[0] == '"' && s[len(s)-1] == '"' {
		return unescapeDoubleQuoted(s[1 : len(s)-1])
	}
	// 单引号字符串
	if len(s) >= 2 && s[0] == '\'' && s[len(s)-1] == '\'' {
		return strings.ReplaceAll(s[1:len(s)-1], "''", "'")
	}
	// 标量字面量
	switch strings.ToLower(s) {
	case "true":
		return true
	case "false":
		return false
	case "null", "~":
		return nil
	}
	if iv, err := strconv.ParseInt(s, 10, 64); err == nil {
		return iv
	}
	if fv, err := strconv.ParseFloat(s, 64); err == nil && strings.ContainsAny(s, ".eE") {
		return fv
	}
	return s
}

func splitFlowTopLevel(s string, sep byte) []string {
	var out []string
	var cur strings.Builder
	inSingle := false
	inDouble := false
	depth := 0
	for i := 0; i < len(s); i++ {
		c := s[i]
		if c == '\'' && !inDouble {
			inSingle = !inSingle
			cur.WriteByte(c)
			continue
		}
		if c == '"' && !inSingle {
			if i == 0 || s[i-1] != '\\' {
				inDouble = !inDouble
			}
			cur.WriteByte(c)
			continue
		}
		if !inSingle && !inDouble {
			if c == '[' || c == '{' {
				depth++
			} else if (c == ']' || c == '}') && depth > 0 {
				depth--
			} else if c == sep && depth == 0 {
				out = append(out, cur.String())
				cur.Reset()
				continue
			}
		}
		cur.WriteByte(c)
	}
	if cur.Len() > 0 {
		out = append(out, cur.String())
	}
	return out
}

func unescapeDoubleQuoted(s string) string {
	var b strings.Builder
	b.Grow(len(s))
	for i := 0; i < len(s); i++ {
		if s[i] == '\\' && i+1 < len(s) {
			i++
			switch s[i] {
			case 'n':
				b.WriteByte('\n')
			case 'r':
				b.WriteByte('\r')
			case 't':
				b.WriteByte('\t')
			case '"':
				b.WriteByte('"')
			case '\\':
				b.WriteByte('\\')
			case '/':
				b.WriteByte('/')
			case 'u':
				if i+4 < len(s) {
					if code, err := strconv.ParseUint(s[i+1:i+5], 16, 32); err == nil {
						b.WriteRune(rune(code))
						i += 4
						continue
					}
				}
				b.WriteString("\\u")
			default:
				b.WriteByte('\\')
				b.WriteByte(s[i])
			}
			continue
		}
		b.WriteByte(s[i])
	}
	return b.String()
}
