package mcpclients

import (
	"fmt"
	"net/url"
	"sort"
	"strings"

	"github.com/ynlea/agent-status/pkg/apitypes"
)

// MaskDisplay 是配置预览与快照展示时使用的敏感信息脱敏掩码。
const MaskDisplay = "••••••••"

var secretKeySubstrings = []string{
	"token", "key", "secret", "password", "passwd",
	"auth", "signature", "credential", "bearer", "cookie",
}

var secretKeySegments = map[string]bool{
	"sig": true,
	"pwd": true,
	"pat": true,
	"jwt": true,
}

type secretPrefixRule struct {
	prefix  string
	minTail int
}

var knownSecretPrefixes = []secretPrefixRule{
	{prefix: "qy_ent_", minTail: 4},
	{prefix: "zv_adm_", minTail: 4},
	{prefix: "zv_ent_", minTail: 4},
	{prefix: "github_pat_", minTail: 8},
	{prefix: "ghp_", minTail: 8},
	{prefix: "gho_", minTail: 8},
	{prefix: "ghu_", minTail: 8},
	{prefix: "ghs_", minTail: 8},
	{prefix: "ghr_", minTail: 8},
	{prefix: "sk-", minTail: 8},
	{prefix: "rk-", minTail: 8},
	{prefix: "xoxb-", minTail: 8},
	{prefix: "xoxp-", minTail: 8},
	{prefix: "xoxa-", minTail: 8},
	{prefix: "xoxr-", minTail: 8},
	{prefix: "xoxs-", minTail: 8},
	{prefix: "AIza", minTail: 8},
}

// IsSecretKey 判断环境变量、HTTP 请求头、URL 查询参数等键名是否疑似承载凭据。
func IsSecretKey(key string) bool {
	low := strings.ToLower(strings.TrimSpace(key))
	if low == "" {
		return false
	}
	for _, sub := range secretKeySubstrings {
		if strings.Contains(low, sub) {
			return true
		}
	}
	parts := strings.FieldsFunc(low, func(r rune) bool {
		return r == '_' || r == '-' || r == '.'
	})
	for _, p := range parts {
		if secretKeySegments[p] {
			return true
		}
	}
	return false
}

// IsSecretArgKey 判断命令行参数名是否属于敏感参数。
func IsSecretArgKey(flag string) bool {
	trimmed := strings.TrimSpace(flag)
	if trimmed == "-p" {
		return true
	}
	return IsSecretKey(strings.TrimLeft(trimmed, "-"))
}

// IsTemplatePlaceholder 判断值是否已经是模板变量引用（例如 ${ENV_VAR} 或 ${secret:NAME}）。
func IsTemplatePlaceholder(val string) bool {
	s := strings.TrimSpace(val)
	if len(s) < 4 || !strings.HasPrefix(s, "${") || !strings.HasSuffix(s, "}") {
		return false
	}
	// 确认中间未提前闭合
	return strings.IndexByte(s[2:len(s)-1], '}') < 0
}

func containsKnownSecretToken(val string) bool {
	for i := 0; i < len(val); i++ {
		if i > 0 && isTokenWordChar(val[i-1]) {
			continue
		}
		if tailEnd, ok := matchKnownSecretPrefixAt(val, i); ok && tailEnd > i {
			return true
		}
	}
	return false
}

func matchKnownSecretPrefixAt(s string, idx int) (int, bool) {
	rest := s[idx:]
	for _, rule := range knownSecretPrefixes {
		if strings.HasPrefix(rest, rule.prefix) {
			pos := idx + len(rule.prefix)
			startTail := pos
			for pos < len(s) && isTokenTailChar(s[pos]) {
				pos++
			}
			if pos-startTail >= rule.minTail {
				return pos, true
			}
		}
	}
	return idx, false
}

func isTokenWordChar(b byte) bool {
	return (b >= 'a' && b <= 'z') || (b >= 'A' && b <= 'Z') || (b >= '0' && b <= '9') || b == '_'
}

func isTokenTailChar(b byte) bool {
	return isTokenWordChar(b) || b == '-'
}

// RedactConfigText 对配置文本（JSON/TOML/快照预览）执行三阶段脱敏：URL 凭据、Bearer/已知令牌前缀、行内键值凭据。
func RedactConfigText(raw string) string {
	if raw == "" {
		return ""
	}
	s := redactEmbeddedURLs(raw, MaskDisplay, true)
	s = redactBearerAndTokenPrefixes(s, MaskDisplay, true)
	s = redactInlineKeyValues(s, MaskDisplay, true)
	return s
}

func redactEmbeddedURLs(raw, mask string, preserveTemplate bool) string {
	var out strings.Builder
	out.Grow(len(raw))
	i := 0
	for i < len(raw) {
		idx := strings.Index(raw[i:], "://")
		if idx < 0 {
			out.WriteString(raw[i:])
			break
		}
		schemeEnd := i + idx
		schemeStart := schemeEnd
		for schemeStart > i && isSchemeChar(raw[schemeStart-1]) {
			schemeStart--
		}
		if schemeStart == schemeEnd {
			out.WriteString(raw[i : schemeEnd+3])
			i = schemeEnd + 3
			continue
		}
		out.WriteString(raw[i:schemeStart])
		urlEnd := schemeEnd + 3
		for urlEnd < len(raw) && !isURLStopByte(raw[urlEnd]) {
			urlEnd++
		}
		rawURL := raw[schemeStart:urlEnd]
		redactedURL, _ := redactSingleURL(rawURL, mask, preserveTemplate)
		out.WriteString(redactedURL)
		i = urlEnd
	}
	return out.String()
}

func isSchemeChar(b byte) bool {
	return (b >= 'a' && b <= 'z') || (b >= 'A' && b <= 'Z') || (b >= '0' && b <= '9') || b == '+' || b == '-' || b == '.'
}

func isURLStopByte(b byte) bool {
	switch b {
	case ' ', '\t', '\r', '\n', '"', '\'', '<', '>', ',', ';', ')', ']', '}':
		return true
	default:
		return false
	}
}

func redactSingleURL(rawURL, mask string, preserveTemplate bool) (string, []string) {
	u, err := url.Parse(rawURL)
	if err != nil || u == nil || u.Scheme == "" || u.Host == "" {
		return rawURL, nil
	}
	var detected []string
	changed := false

	// 1. 脱敏 userinfo 密码
	if u.User != nil {
		user := u.User.Username()
		if pass, hasPass := u.User.Password(); hasPass {
			if pass != "" && !(preserveTemplate && IsTemplatePlaceholder(pass)) {
				u.User = url.UserPassword(user, mask)
				detected = append(detected, "url_password")
				changed = true
			}
		} else if user != "" && !(preserveTemplate && IsTemplatePlaceholder(user)) {
			u.User = url.User(mask)
			detected = append(detected, "url_userinfo")
			changed = true
		}
	}

	// 2. 脱敏查询参数中的敏感键
	if u.RawQuery != "" {
		parts := strings.Split(u.RawQuery, "&")
		for idx, part := range parts {
			k, v, hasEq := strings.Cut(part, "=")
			if !hasEq || v == "" {
				continue
			}
			decodedK, _ := url.QueryUnescape(k)
			decodedV, _ := url.QueryUnescape(v)
			if IsSecretKey(decodedK) || containsKnownSecretToken(decodedV) {
				if preserveTemplate && IsTemplatePlaceholder(decodedV) {
					continue
				}
				parts[idx] = k + "=" + mask
				detected = append(detected, decodedK)
				changed = true
			}
		}
		if changed {
			u.RawQuery = strings.Join(parts, "&")
		}
	}

	if !changed {
		return rawURL, nil
	}
	// 还原 mask 中被 url.URL.String 编码的字符
	res := strings.ReplaceAll(u.String(), url.PathEscape(mask), mask)
	res = strings.ReplaceAll(res, url.QueryEscape(mask), mask)
	return res, detected
}

func redactBearerAndTokenPrefixes(raw, mask string, preserveTemplate bool) string {
	var out strings.Builder
	out.Grow(len(raw))
	i := 0
	for i < len(raw) {
		// 匹配不区分大小写的 Bearer <token>
		if len(raw)-i >= 7 && strings.EqualFold(raw[i:i+7], "bearer ") && (i == 0 || !isTokenWordChar(raw[i-1])) {
			prefix := raw[i : i+7]
			j := i + 7
			for j < len(raw) && (raw[j] == ' ' || raw[j] == '\t') {
				j++
			}
			quote := byte(0)
			if j < len(raw) && (raw[j] == '"' || raw[j] == '\'') {
				quote = raw[j]
				j++
			}
			tokStart := j
			for j < len(raw) {
				ch := raw[j]
				if quote != 0 {
					if ch == quote {
						break
					}
				} else if ch == ' ' || ch == '\t' || ch == '\r' || ch == '\n' || ch == '"' || ch == '\'' || ch == ',' || ch == '}' || ch == ']' {
					break
				}
				j++
			}
			tok := raw[tokStart:j]
			if tok != "" && !(preserveTemplate && IsTemplatePlaceholder(tok)) {
				out.WriteString(prefix)
				if quote != 0 {
					out.WriteByte(quote)
				}
				out.WriteString(mask)
				if quote != 0 && j < len(raw) && raw[j] == quote {
					out.WriteByte(quote)
					j++
				}
				i = j
				continue
			}
		}

		// 匹配已知高置信度密钥前缀
		if i == 0 || !isTokenWordChar(raw[i-1]) {
			if end, ok := matchKnownSecretPrefixAt(raw, i); ok && end > i {
				out.WriteString(mask)
				i = end
				continue
			}
		}

		out.WriteByte(raw[i])
		i++
	}
	return out.String()
}

func redactInlineKeyValues(raw, mask string, preserveTemplate bool) string {
	lines := strings.Split(raw, "\n")
	for idx, line := range lines {
		lines[idx] = redactInlineLine(line, mask, preserveTemplate)
	}
	return strings.Join(lines, "\n")
}

func redactInlineLine(line, mask string, preserveTemplate bool) string {
	// 场景 1：JSON / TOML 风格的 "key": "value" 或 key = "value"
	trimmed := strings.TrimSpace(line)
	if trimmed == "" || strings.HasPrefix(trimmed, "#") || strings.HasPrefix(trimmed, "//") {
		return line
	}

	// 检查 JSON 风格："key": "value"
	if colonIdx := findJSONKeyColon(line); colonIdx > 0 {
		keyStr := strings.Trim(strings.TrimSpace(line[:colonIdx]), `"`)
		if IsSecretKey(keyStr) {
			rest := line[colonIdx+1:]
			if newRest, ok := replaceQuotedValue(rest, mask, preserveTemplate); ok {
				return line[:colonIdx+1] + newRest
			}
		}
	}

	// 检查 TOML 内联表：{ X-Api-Key = "secret", Authorization = "Bearer ..." }
	if strings.Contains(line, "{") && strings.Contains(line, "}") && strings.Contains(line, "=") {
		if updated, changed := redactTOMLInlineTableLine(line, mask, preserveTemplate); changed {
			line = updated
		}
	}

	// 检查 TOML / env 风格：key = "value" 或 KEY=value
	if eqIdx := strings.IndexByte(line, '='); eqIdx > 0 {
		lhs := strings.TrimSpace(line[:eqIdx])
		keyCandidate := strings.Trim(lhs, `"'`)
		if dot := strings.LastIndexByte(keyCandidate, '.'); dot >= 0 {
			keyCandidate = strings.Trim(keyCandidate[dot+1:], `"'`)
		}
		if IsSecretKey(keyCandidate) {
			rest := line[eqIdx+1:]
			if newRest, ok := replaceQuotedValue(rest, mask, preserveTemplate); ok {
				return line[:eqIdx+1] + newRest
			}
			val := strings.TrimSpace(rest)
			if val != "" && !strings.HasPrefix(val, "{") && !strings.HasPrefix(val, "[") &&
				!(preserveTemplate && IsTemplatePlaceholder(val)) {
				leadingSpace := rest[:len(rest)-len(strings.TrimLeft(rest, " \t"))]
				return line[:eqIdx+1] + leadingSpace + mask
			}
		}
	}
	return line
}

func redactTOMLInlineTableLine(line, mask string, preserveTemplate bool) (string, bool) {
	openIdx := strings.IndexByte(line, '{')
	closeIdx := strings.LastIndexByte(line, '}')
	if openIdx < 0 || closeIdx <= openIdx+1 {
		return line, false
	}
	inner := line[openIdx+1 : closeIdx]
	parts := splitOutsideQuotes(inner, ',')
	changed := false
	for i, part := range parts {
		eqIdx := strings.IndexByte(part, '=')
		if eqIdx <= 0 {
			continue
		}
		keyCandidate := strings.Trim(strings.TrimSpace(part[:eqIdx]), `"'`)
		if !IsSecretKey(keyCandidate) {
			continue
		}
		if newRest, ok := replaceQuotedValue(part[eqIdx+1:], mask, preserveTemplate); ok {
			parts[i] = part[:eqIdx+1] + newRest
			changed = true
		}
	}
	if !changed {
		return line, false
	}
	return line[:openIdx+1] + strings.Join(parts, ",") + line[closeIdx:], true
}

func splitOutsideQuotes(s string, sep byte) []string {
	var parts []string
	start := 0
	inQuote := byte(0)
	for i := 0; i < len(s); i++ {
		ch := s[i]
		if inQuote != 0 {
			if inQuote == '"' && ch == '\\' {
				i++
				continue
			}
			if ch == inQuote {
				inQuote = 0
			}
			continue
		}
		if ch == '"' || ch == '\'' {
			inQuote = ch
			continue
		}
		if ch == sep {
			parts = append(parts, s[start:i])
			start = i + 1
		}
	}
	parts = append(parts, s[start:])
	return parts
}

func findJSONKeyColon(line string) int {
	trimmed := strings.TrimLeft(line, " \t")
	offset := len(line) - len(trimmed)
	if !strings.HasPrefix(trimmed, `"`) {
		return -1
	}
	for i := 1; i < len(trimmed); i++ {
		if trimmed[i] == '\\' {
			i++
			continue
		}
		if trimmed[i] == '"' {
			rest := strings.TrimLeft(trimmed[i+1:], " \t")
			if strings.HasPrefix(rest, ":") {
				return offset + i + 1 + (len(trimmed[i+1:]) - len(rest))
			}
			return -1
		}
	}
	return -1
}

func replaceQuotedValue(rest, mask string, preserveTemplate bool) (string, bool) {
	trimmed := strings.TrimLeft(rest, " \t")
	lead := rest[:len(rest)-len(trimmed)]
	if len(trimmed) < 2 || (trimmed[0] != '"' && trimmed[0] != '\'') {
		return "", false
	}
	quote := trimmed[0]
	end := -1
	for i := 1; i < len(trimmed); i++ {
		if quote == '"' && trimmed[i] == '\\' {
			i++
			continue
		}
		if trimmed[i] == quote {
			end = i
			break
		}
	}
	if end < 0 {
		return "", false
	}
	val := trimmed[1:end]
	if val == "" || val == mask || strings.HasSuffix(val, mask) {
		return "", false
	}
	if preserveTemplate && IsTemplatePlaceholder(val) {
		return "", false
	}
	maskedVal := maskValuePreservingAuthScheme(val, mask, preserveTemplate)
	if maskedVal == val {
		return "", false
	}
	return lead + string(quote) + maskedVal + string(quote) + trimmed[end+1:], true
}

func maskValuePreservingAuthScheme(val, mask string, preserveTemplate bool) string {
	trimmed := strings.TrimSpace(val)
	if trimmed == "" {
		return val
	}
	if preserveTemplate && IsTemplatePlaceholder(trimmed) {
		return val
	}
	for _, scheme := range []string{"Bearer ", "Basic ", "Token ", "Digest "} {
		if len(trimmed) > len(scheme) && strings.EqualFold(trimmed[:len(scheme)], scheme) {
			secretPart := strings.TrimSpace(trimmed[len(scheme):])
			if preserveTemplate && IsTemplatePlaceholder(secretPart) {
				return val
			}
			return trimmed[:len(scheme)] + mask
		}
	}
	return mask
}

// RedactUpstreamDefinition 对扫描出的上游服务定义执行脱敏，并返回检出的敏感键名列表。
func RedactUpstreamDefinition(def apitypes.MCPUpstreamTemplate) (apitypes.MCPUpstreamTemplate, []string) {
	out := def
	secretSet := make(map[string]bool)
	recordSecret := func(k string) {
		k = strings.TrimSpace(k)
		if k != "" {
			secretSet[k] = true
		}
	}

	if len(def.Env) > 0 {
		out.Env = make(map[string]string, len(def.Env))
		for k, v := range def.Env {
			if v != "" && !IsTemplatePlaceholder(v) && (IsSecretKey(k) || containsKnownSecretToken(v)) {
				out.Env[k] = maskValuePreservingAuthScheme(v, MaskDisplay, true)
				recordSecret(k)
			} else {
				out.Env[k] = v
			}
		}
	}

	if len(def.Headers) > 0 {
		out.Headers = make(map[string]string, len(def.Headers))
		for k, v := range def.Headers {
			if v != "" && !IsTemplatePlaceholder(v) && (IsSecretKey(k) || containsKnownSecretToken(v)) {
				masked := maskValuePreservingAuthScheme(v, MaskDisplay, true)
				out.Headers[k] = masked
				if masked != v {
					recordSecret(k)
				}
			} else {
				out.Headers[k] = v
			}
		}
	}

	if def.URL != "" {
		redactedURL, urlKeys := redactSingleURL(def.URL, MaskDisplay, true)
		out.URL = redactedURL
		for _, k := range urlKeys {
			recordSecret(k)
		}
	}

	if len(def.Args) > 0 {
		out.Args = make([]string, len(def.Args))
		copy(out.Args, def.Args)
		for i := 0; i < len(out.Args); i++ {
			arg := out.Args[i]
			if strings.Contains(arg, "://") {
				redactedURL, urlKeys := redactSingleURL(arg, MaskDisplay, true)
				out.Args[i] = redactedURL
				for _, k := range urlKeys {
					recordSecret(k)
				}
				continue
			}
			if k, v, hasEq := strings.Cut(arg, "="); hasEq && IsSecretArgKey(k) {
				if v != "" && !IsTemplatePlaceholder(v) {
					out.Args[i] = k + "=" + MaskDisplay
					recordSecret(strings.TrimLeft(k, "-"))
				}
				continue
			}
			if IsSecretArgKey(arg) && i+1 < len(out.Args) && !strings.HasPrefix(out.Args[i+1], "-") {
				nextVal := out.Args[i+1]
				if nextVal != "" && !IsTemplatePlaceholder(nextVal) {
					out.Args[i+1] = MaskDisplay
					recordSecret(strings.TrimLeft(arg, "-"))
				}
				i++
				continue
			}
			if containsKnownSecretToken(arg) {
				out.Args[i] = redactBearerAndTokenPrefixes(arg, MaskDisplay, true)
				recordSecret("arg_token")
			}
		}
	}

	var detected []string
	for k := range secretSet {
		detected = append(detected, k)
	}
	sort.Strings(detected)
	return out, detected
}

// ExtractSecretsFromUpstream 将上游定义中检出的明文 env/header 密钥提取为加密入库条目，并以 ${secret:NAME} 替换。
func ExtractSecretsFromUpstream(def apitypes.MCPUpstreamTemplate, upstreamID, secretScope string) (apitypes.MCPUpstreamTemplate, []apitypes.MCPImportCommitSecret) {
	out := def
	var secrets []apitypes.MCPImportCommitSecret
	seenNames := make(map[string]bool)

	allocSecretName := func(rawKey string) string {
		base := sanitizeSecretName(upstreamID + "_" + rawKey)
		name := base
		for n := 2; seenNames[name]; n++ {
			suffix := fmt.Sprintf("_%d", n)
			if len(base)+len(suffix) > 64 {
				name = base[:64-len(suffix)] + suffix
			} else {
				name = base + suffix
			}
		}
		seenNames[name] = true
		return name
	}

	if len(def.Env) > 0 {
		out.Env = make(map[string]string, len(def.Env))
		keys := make([]string, 0, len(def.Env))
		for k := range def.Env {
			keys = append(keys, k)
		}
		sort.Strings(keys)
		for _, k := range keys {
			v := def.Env[k]
			if v != "" && !IsTemplatePlaceholder(v) && (IsSecretKey(k) || containsKnownSecretToken(v)) {
				name := allocSecretName(k)
				out.Env[k] = "${secret:" + name + "}"
				secrets = append(secrets, apitypes.MCPImportCommitSecret{
					Name:        name,
					Scope:       secretScope,
					Description: fmt.Sprintf("Imported from %s env %s", upstreamID, k),
					Value:       v,
				})
			} else {
				out.Env[k] = v
			}
		}
	}

	if len(def.Headers) > 0 {
		out.Headers = make(map[string]string, len(def.Headers))
		keys := make([]string, 0, len(def.Headers))
		for k := range def.Headers {
			keys = append(keys, k)
		}
		sort.Strings(keys)
		for _, k := range keys {
			v := def.Headers[k]
			if v != "" && !IsTemplatePlaceholder(v) && (IsSecretKey(k) || containsKnownSecretToken(v)) {
				schemePrefix, rawSecret := splitAuthScheme(v)
				if rawSecret == "" || IsTemplatePlaceholder(rawSecret) {
					out.Headers[k] = v
					continue
				}
				name := allocSecretName(k)
				out.Headers[k] = schemePrefix + "${secret:" + name + "}"
				secrets = append(secrets, apitypes.MCPImportCommitSecret{
					Name:        name,
					Scope:       secretScope,
					Description: fmt.Sprintf("Imported from %s header %s", upstreamID, k),
					Value:       rawSecret,
				})
			} else {
				out.Headers[k] = v
			}
		}
	}

	return out, secrets
}

func splitAuthScheme(v string) (string, string) {
	trimmed := strings.TrimSpace(v)
	for _, scheme := range []string{"Bearer ", "Basic ", "Token ", "Digest "} {
		if len(trimmed) > len(scheme) && strings.EqualFold(trimmed[:len(scheme)], scheme) {
			return trimmed[:len(scheme)], strings.TrimSpace(trimmed[len(scheme):])
		}
	}
	return "", trimmed
}

// sanitizeSecretName 生成满足 ^[A-Za-z_][A-Za-z0-9_.-]{0,63}$ 的密钥名。
func sanitizeSecretName(raw string) string {
	var b strings.Builder
	for i := 0; i < len(raw); i++ {
		c := raw[i]
		if c >= 'a' && c <= 'z' {
			c = c - 'a' + 'A'
		}
		if (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '_' || c == '.' || c == '-' {
			b.WriteByte(c)
		} else {
			b.WriteByte('_')
		}
	}
	s := strings.Trim(b.String(), "_.-")
	if s == "" {
		return "MCP_SECRET"
	}
	if !((s[0] >= 'A' && s[0] <= 'Z') || (s[0] >= 'a' && s[0] <= 'z') || s[0] == '_') {
		s = "MCP_" + s
	}
	if len(s) > 64 {
		s = s[:64]
	}
	return s
}

// endpointSummaryRedacted 生成紧凑且脱敏后的端点摘要文本（用于冲突对比展示）。
func endpointSummaryRedacted(def apitypes.MCPUpstreamTemplate) string {
	redacted, _ := RedactUpstreamDefinition(def)
	switch apitypes.NormalizeMCPTransport(redacted.Transport) {
	case apitypes.MCPTransportStdio:
		parts := make([]string, 0, 1+len(redacted.Args))
		if redacted.Command != "" {
			parts = append(parts, redacted.Command)
		}
		parts = append(parts, redacted.Args...)
		return "stdio: " + strings.Join(parts, " ")
	case apitypes.MCPTransportSSE:
		return "sse: " + redacted.URL
	default:
		return "http: " + redacted.URL
	}
}
