package mcp

import (
	"bytes"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"io"
	"sort"
	"strings"
	"unicode"
	"unicode/utf8"

	"github.com/ynlea/agent-status/pkg/apitypes"
)

const (
	toolSchemaBaseOverheadTokens = 8
	maxSchemaDepth               = 32
	schemaDepthOverflowTokens    = 4
)

// FormatExposedToolName 组装 <upstream>__<suffix> 并在超出字节预算时使用全称 SHA-256 前 6 位进行确定性截断。
func FormatExposedToolName(upstream, suffix string, budget int) string {
	if budget < 16 {
		budget = 16
	}
	if budget > 64 {
		budget = 64
	}
	candidate := upstream + "__" + suffix
	if len(candidate) <= budget {
		return candidate
	}
	sum := sha256.Sum256([]byte(candidate))
	hash6 := hex.EncodeToString(sum[:])[:6]
	tail := "_" + hash6 // 7 bytes
	prefix := upstream + "__"
	if len(prefix)+len(tail) >= budget {
		keep := budget - len(tail)
		if keep < 0 {
			keep = 0
		}
		if keep > len(candidate) {
			keep = len(candidate)
		}
		for keep > 0 && !utf8.RuneStart(candidate[keep]) {
			keep--
		}
		return candidate[:keep] + tail
	}
	maxOrigBytes := budget - len(prefix) - len(tail)
	cut := maxOrigBytes
	if cut > len(suffix) {
		cut = len(suffix)
	}
	for cut > 0 && !utf8.RuneStart(suffix[cut]) {
		cut--
	}
	return prefix + suffix[:cut] + tail
}

// MatchGlob 执行支持通配符 '*' 的非递归回溯匹配（任意字符序列）。
func MatchGlob(pattern, value string) bool {
	pIdx, vIdx := 0, 0
	starIdx, matchIdx := -1, 0
	pRunes := []rune(pattern)
	vRunes := []rune(value)

	for vIdx < len(vRunes) {
		if pIdx < len(pRunes) && pRunes[pIdx] == vRunes[vIdx] {
			pIdx++
			vIdx++
		} else if pIdx < len(pRunes) && pRunes[pIdx] == '*' {
			starIdx = pIdx
			matchIdx = vIdx
			pIdx++
		} else if starIdx != -1 {
			pIdx = starIdx + 1
			matchIdx++
			vIdx = matchIdx
		} else {
			return false
		}
	}
	for pIdx < len(pRunes) && pRunes[pIdx] == '*' {
		pIdx++
	}
	return pIdx == len(pRunes)
}

// IsToolAllowed 校验工具是否通过上游的 allow/deny 过滤规则（deny 始终优先于 allow）。
func IsToolAllowed(rules apitypes.MCPToolFilterRules, originalToolName string) bool {
	if len(rules.Allow) > 0 {
		matched := false
		for _, pat := range rules.Allow {
			pat = strings.TrimSpace(pat)
			if pat == "" {
				continue
			}
			if MatchGlob(pat, originalToolName) {
				matched = true
				break
			}
		}
		if !matched {
			return false
		}
	}
	for _, pat := range rules.Deny {
		pat = strings.TrimSpace(pat)
		if pat == "" {
			continue
		}
		if MatchGlob(pat, originalToolName) {
			return false
		}
	}
	return true
}

// IsProjectToolDisabled 判断项目级 disabled_tools 是否禁用该工具。
// 规则：仅对项目作用域上游（definedIn != "global"）生效，绝不禁用全局上游工具。
func IsProjectToolDisabled(project *apitypes.MCPProject, definedIn, upstream, originalName, origExposedName, effectiveExposedName string) bool {
	if project == nil || definedIn == "" || definedIn == apitypes.MCPScopeGlobal || len(project.DisabledTools) == 0 {
		return false
	}
	scopedPair := upstream + "::" + originalName
	for _, raw := range project.DisabledTools {
		entry := strings.TrimSpace(raw)
		if entry == "" {
			continue
		}
		if entry == scopedPair || entry == origExposedName || entry == effectiveExposedName {
			return true
		}
	}
	return false
}

// ParseScopedResourceURI 解析带上游前缀的资源 URI（支持 `<upstream>::<uri>`、`qingya://<upstream>/<uri>`、`zevan://<upstream>/<uri>`）。
func ParseScopedResourceURI(uri string) (upstream, rawURI string, ok bool) {
	u := strings.TrimSpace(uri)
	if u == "" {
		return "", "", false
	}
	for _, scheme := range []string{"qingya://", "zevan://"} {
		if strings.HasPrefix(u, scheme) {
			rest := strings.TrimPrefix(u, scheme)
			up, inner, found := strings.Cut(rest, "/")
			up = strings.TrimSpace(up)
			if found && up != "" && inner != "" {
				return up, inner, true
			}
			return "", "", false
		}
	}
	if up, inner, found := strings.Cut(u, "::"); found {
		up = strings.TrimSpace(up)
		if up != "" && inner != "" {
			return up, inner, true
		}
	}
	return "", "", false
}

// ParseScopedPromptName 解析带上游前缀的提示词名（支持 `<upstream>__<prompt>` 或 `<upstream>::<prompt>`）。
func ParseScopedPromptName(name string) (upstream, rawPrompt string, ok bool) {
	n := strings.TrimSpace(name)
	if n == "" {
		return "", "", false
	}
	if up, inner, found := strings.Cut(n, "__"); found {
		up = strings.TrimSpace(up)
		if up != "" && inner != "" {
			return up, inner, true
		}
	}
	if up, inner, found := strings.Cut(n, "::"); found {
		up = strings.TrimSpace(up)
		if up != "" && inner != "" {
			return up, inner, true
		}
	}
	return "", "", false
}

// CanonicalizeJSON 递归按字典序重排 JSON 对象键，保留数组顺序，确保 tools/list 字节级确定性。
func CanonicalizeJSON(raw json.RawMessage) json.RawMessage {
	trimmed := bytes.TrimSpace(raw)
	if len(trimmed) == 0 {
		return json.RawMessage(`{"type":"object","properties":{}}`)
	}
	dec := json.NewDecoder(bytes.NewReader(trimmed))
	dec.UseNumber()
	var val any
	if err := dec.Decode(&val); err != nil {
		return trimmed
	}
	var buf bytes.Buffer
	writeCanonicalJSON(&buf, val)
	return json.RawMessage(buf.Bytes())
}

func writeCanonicalJSON(buf *bytes.Buffer, v any) {
	switch x := v.(type) {
	case nil:
		buf.WriteString("null")
	case bool:
		if x {
			buf.WriteString("true")
		} else {
			buf.WriteString("false")
		}
	case json.Number:
		buf.WriteString(x.String())
	case string:
		b, _ := json.Marshal(x)
		buf.Write(b)
	case []any:
		buf.WriteByte('[')
		for i, item := range x {
			if i > 0 {
				buf.WriteByte(',')
			}
			writeCanonicalJSON(buf, item)
		}
		buf.WriteByte(']')
	case map[string]any:
		keys := make([]string, 0, len(x))
		for k := range x {
			keys = append(keys, k)
		}
		sort.Strings(keys)
		buf.WriteByte('{')
		for i, k := range keys {
			if i > 0 {
				buf.WriteByte(',')
			}
			kb, _ := json.Marshal(k)
			buf.Write(kb)
			buf.WriteByte(':')
			writeCanonicalJSON(buf, x[k])
		}
		buf.WriteByte('}')
	default:
		b, _ := json.Marshal(x)
		buf.Write(b)
	}
}

// ---- 确定性词元估算器（完全对齐 Zevan TokenAccumulator 黄金测试向量） ----

// TokenAccumulator 按 Zevan 规则累加文本与 JSON Schema 的确定性词元估算值。
type TokenAccumulator struct {
	wordTokens  int
	cjkChars    int
	punctChars  int
	fixedTokens int
}

// isCJKChar 判断字符是否落入 Zevan 定义的中日韩/全角 Unicode 区间。
func isCJKChar(r rune) bool {
	return (r >= 0x3000 && r <= 0x303F) ||
		(r >= 0x3040 && r <= 0x30FF) ||
		(r >= 0x3400 && r <= 0x4DBF) ||
		(r >= 0x4E00 && r <= 0x9FFF) ||
		(r >= 0xAC00 && r <= 0xD7AF) ||
		(r >= 0xF900 && r <= 0xFAFF) ||
		(r >= 0xFF00 && r <= 0xFFEF) ||
		(r >= 0x20000 && r <= 0x2A6DF)
}

func isASCIIAlphaNum(r rune) bool {
	return (r >= '0' && r <= '9') || (r >= 'A' && r <= 'Z') || (r >= 'a' && r <= 'z')
}

// PushText 累加一段文本的词元计数。
func (a *TokenAccumulator) PushText(text string) {
	asciiRun := 0
	for _, ch := range text {
		if isASCIIAlphaNum(ch) {
			asciiRun++
			continue
		}
		if asciiRun > 0 {
			a.wordTokens += (asciiRun + 3) / 4
			asciiRun = 0
		}
		if isCJKChar(ch) {
			a.cjkChars++
		} else if !unicode.IsSpace(ch) {
			a.punctChars++
		}
	}
	if asciiRun > 0 {
		a.wordTokens += (asciiRun + 3) / 4
	}
}

// PushMap 累加 JSON 对象（注意：对象本身不递增 depth，仅对子节点传入 depth+1）。
func (a *TokenAccumulator) PushMap(obj map[string]any, depth int) {
	commas := len(obj) - 1
	if commas < 0 {
		commas = 0
	}
	a.punctChars += 2 + commas
	for k, v := range obj {
		a.punctChars += 3
		a.PushText(k)
		a.PushValue(v, depth+1)
	}
}

// PushValue 累加任意 JSON 值节点；达到 MAX_SCHEMA_DEPTH(32) 时计入固定溢出开销 4。
func (a *TokenAccumulator) PushValue(val any, depth int) {
	if depth >= maxSchemaDepth {
		a.fixedTokens += schemaDepthOverflowTokens
		return
	}
	switch x := val.(type) {
	case nil:
		a.wordTokens++
	case bool:
		if x {
			a.wordTokens++
		} else {
			a.wordTokens += 2
		}
	case json.Number:
		a.PushText(x.String())
	case float64:
		b, _ := json.Marshal(x)
		a.PushText(string(b))
	case int:
		b, _ := json.Marshal(x)
		a.PushText(string(b))
	case int64:
		b, _ := json.Marshal(x)
		a.PushText(string(b))
	case string:
		a.punctChars += 2
		a.PushText(x)
	case []any:
		commas := len(x) - 1
		if commas < 0 {
			commas = 0
		}
		a.punctChars += 2 + commas
		for _, item := range x {
			a.PushValue(item, depth+1)
		}
	case map[string]any:
		a.PushMap(x, depth)
	}
}

// Finish 返回当前累计的总词元估算值。
func (a *TokenAccumulator) Finish() int {
	return a.wordTokens + (a.cjkChars*3+1)/2 + (a.punctChars+1)/2 + a.fixedTokens
}

// EstimateTextTokens 估算单段文本的词元数（空串返回 0）。
func EstimateTextTokens(text string) int {
	if text == "" {
		return 0
	}
	var acc TokenAccumulator
	acc.PushText(text)
	return acc.Finish()
}

// EstimateSchemaTokens 估算工具 inputSchema JSON 的词元数。
func EstimateSchemaTokens(schema json.RawMessage) int {
	trimmed := bytes.TrimSpace(schema)
	if len(trimmed) == 0 {
		return 0
	}
	dec := json.NewDecoder(bytes.NewReader(trimmed))
	dec.UseNumber()
	var val any
	if err := dec.Decode(&val); err != nil && err != io.EOF {
		return EstimateTextTokens(string(trimmed))
	}
	var acc TokenAccumulator
	if m, ok := val.(map[string]any); ok {
		acc.PushMap(m, 0)
	} else {
		acc.PushValue(val, 0)
	}
	return acc.Finish()
}

// EstimateToolTokens 估算单个暴露工具（名称 + 描述 + Schema + 8 基础开销）的词元数。
func EstimateToolTokens(effectiveName, effectiveDescription string, schema json.RawMessage) int {
	nameTokens := EstimateTextTokens(effectiveName)
	descTokens := EstimateTextTokens(strings.TrimSpace(effectiveDescription))
	schemaTokens := EstimateSchemaTokens(schema)
	total := toolSchemaBaseOverheadTokens + nameTokens + descTokens + schemaTokens
	if total < 1 {
		return 1
	}
	return total
}
