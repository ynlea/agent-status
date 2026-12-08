package mcp

import (
	"bytes"
	"encoding/json"
	"net/url"
	"sort"
	"strings"
	"unicode"
	"unicode/utf8"
)

const (
	MaxCallPayloadBytes        = 32 * 1024 // 32 KiB
	MaxStringRedactWindowBytes = 64 * 1024 // 64 KiB
	MaxErrorBytes              = 1024      // 1 KiB

	MaskDisplay  = "••••••••"
	MaskRedacted = "<REDACTED>"
	MaskPayload  = "[REDACTED]"
)

// Redactor 封装动态已知密钥集合及全套 Zevan 脱敏管线。
type Redactor struct {
	knownSecrets []string
}

// NewRedactor 创建包含已知密钥值的脱敏器（按长度降序排列以避免子串残余）。
func NewRedactor(secrets []string) *Redactor {
	seen := make(map[string]struct{}, len(secrets))
	list := make([]string, 0, len(secrets))
	for _, s := range secrets {
		s = strings.TrimSpace(s)
		if len(s) < 6 {
			continue
		}
		if _, dup := seen[s]; dup {
			continue
		}
		seen[s] = struct{}{}
		list = append(list, s)
	}
	sort.Slice(list, func(i, j int) bool {
		if len(list[i]) != len(list[j]) {
			return len(list[i]) > len(list[j])
		}
		return list[i] < list[j]
	})
	return &Redactor{knownSecrets: list}
}

func (r *Redactor) replaceKnownSecrets(s, mask string) string {
	if r == nil || len(r.knownSecrets) == 0 || s == "" {
		return s
	}
	out := s
	for _, sec := range r.knownSecrets {
		if strings.Contains(out, sec) {
			out = strings.ReplaceAll(out, sec, mask)
		}
	}
	return out
}

// RedactErrorText 执行错误文本与服务日志的三阶段脱敏（加已知密钥精确替换）。
func (r *Redactor) RedactErrorText(raw string) string {
	out := RedactErrorText(raw)
	return r.replaceKnownSecrets(out, MaskRedacted)
}

// RedactConfigText 执行面向展示的配置文本脱敏（保留 ${...} 模板占位符）。
func (r *Redactor) RedactConfigText(raw string) string {
	out := RedactConfigText(raw)
	return r.replaceKnownSecrets(out, MaskDisplay)
}

// TruncateError1KB 对错误消息执行脱敏并按 UTF-8 字符边界截断至 1 KiB。
func (r *Redactor) TruncateError1KB(raw string) string {
	redacted := r.RedactErrorText(raw)
	cut, _ := TruncateUTF8Bytes(redacted, MaxErrorBytes)
	return cut
}

// PreparePayloadForStorage 递归脱敏并序列化调用请求/响应载荷，强制 64 KiB 单字段预截断与 32 KiB 总上限。
func (r *Redactor) PreparePayloadForStorage(raw any) (redactedJSON string, originalBytes int64, truncated bool) {
	var extraSecrets []string
	if r != nil {
		extraSecrets = r.knownSecrets
	}
	return PreparePayloadForStorage(raw, extraSecrets)
}

// RedactStructuredJSON 递归脱敏结构化 JSON 载荷（遮蔽敏感键与已知密钥）并强制长度上限。
// 若脱敏后的合法 JSON 超过 maxBytes（默认 32 KiB），返回 nil 并标记 truncated=true，避免破坏外层 JSON 序列化。
func (r *Redactor) RedactStructuredJSON(raw json.RawMessage, maxBytes int) (json.RawMessage, bool) {
	trimmed := bytes.TrimSpace(raw)
	if len(trimmed) == 0 || bytes.Equal(trimmed, []byte("null")) {
		return nil, false
	}
	if maxBytes <= 0 {
		maxBytes = MaxCallPayloadBytes
	}
	redactor := r
	if redactor == nil {
		redactor = NewRedactor(nil)
	}
	dec := json.NewDecoder(bytes.NewReader(trimmed))
	dec.UseNumber()
	var val any
	if err := dec.Decode(&val); err != nil {
		return nil, true
	}
	var extraTrimmed int64
	var anyPreTrimmed bool
	cleaned := redactPayloadValue(val, redactor, &extraTrimmed, &anyPreTrimmed)
	b, err := json.Marshal(cleaned)
	if err != nil {
		return nil, true
	}
	if len(b) > maxBytes {
		return nil, true
	}
	return json.RawMessage(b), anyPreTrimmed
}

// ---- 敏感键名判断规则 ----

var secretKeySubstrings = []string{
	"token", "key", "secret", "password", "passwd", "auth",
	"signature", "credential", "bearer", "cookie",
}

var secretKeySegments = map[string]struct{}{
	"sig": {}, "pwd": {}, "pat": {}, "jwt": {},
}

// IsSecretKey 判断配置/环境变量/请求头/查询参数/DSN 键名是否敏感。
func IsSecretKey(key string) bool {
	k := strings.ToLower(strings.TrimSpace(key))
	if k == "" {
		return false
	}
	for _, sub := range secretKeySubstrings {
		if strings.Contains(k, sub) {
			return true
		}
	}
	parts := strings.FieldsFunc(k, func(r rune) bool {
		return r == '_' || r == '-' || r == '.'
	})
	for _, p := range parts {
		if _, ok := secretKeySegments[p]; ok {
			return true
		}
	}
	return false
}

// IsSecretArgKey 判断命令行参数键名是否敏感。
func IsSecretArgKey(key string) bool {
	trimmed := strings.TrimSpace(key)
	if trimmed == "-p" {
		return true
	}
	return IsSecretKey(strings.TrimLeft(trimmed, "-"))
}

// normalizePayloadKey 将 camelCase / kebab-case / dot.case 统一转换为小写 snake_case。
func normalizePayloadKey(key string) string {
	trimmed := strings.TrimSpace(key)
	if trimmed == "" {
		return ""
	}
	var b strings.Builder
	b.Grow(len(trimmed) + 4)
	var prev byte
	for i := 0; i < len(trimmed); i++ {
		c := trimmed[i]
		if c == '-' || c == '.' {
			b.WriteByte('_')
			prev = c
			continue
		}
		if c >= 'A' && c <= 'Z' {
			if i > 0 && ((prev >= 'a' && prev <= 'z') || (prev >= '0' && prev <= '9')) {
				b.WriteByte('_')
			}
			b.WriteByte(c + ('a' - 'A'))
			prev = c
			continue
		}
		b.WriteByte(c)
		prev = c
	}
	return b.String()
}

var sensitivePayloadSubstrings = []string{
	"api_key", "apikey", "password", "passwd", "secret",
	"authorization", "cookie", "credential", "private_key",
}

var sensitivePayloadSegments = map[string]struct{}{
	"pwd": {}, "pat": {}, "jwt": {},
}

// IsSensitivePayloadKey 判断 JSON 调用载荷或内联错误中的字段名是否敏感（豁免 token 指标与 progress_token）。
func IsSensitivePayloadKey(key string) bool {
	norm := normalizePayloadKey(key)
	if norm == "" {
		return false
	}
	for _, sub := range sensitivePayloadSubstrings {
		if strings.Contains(norm, sub) {
			return true
		}
	}
	for _, seg := range strings.Split(norm, "_") {
		if _, ok := sensitivePayloadSegments[seg]; ok {
			return true
		}
	}
	if strings.Contains(norm, "token") {
		if norm == "tokens" || norm == "progress_token" ||
			strings.HasSuffix(norm, "_tokens") ||
			strings.HasSuffix(norm, "token_count") ||
			strings.HasSuffix(norm, "token_limit") ||
			strings.HasSuffix(norm, "tokens_used") {
			return false
		}
		return true
	}
	return false
}

// IsCookieHeaderKey 判断是否为 Cookie / Set-Cookie 头部键名。
func IsCookieHeaderKey(key string) bool {
	switch strings.ToLower(strings.TrimSpace(key)) {
	case "cookie", "set-cookie", "set_cookie":
		return true
	default:
		return false
	}
}

func isTemplatePlaceholder(val string) bool {
	v := strings.TrimSpace(val)
	return strings.HasPrefix(v, "${") && strings.HasSuffix(v, "}") && !strings.Contains(v[2:len(v)-1], "${")
}

// ---- 高置信度已知密钥前缀扫描 ----

type tokenPrefixSpec struct {
	prefix  string
	minTail int
}

var knownTokenPrefixes = []tokenPrefixSpec{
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

func isWordByte(b byte) bool {
	return (b >= 'A' && b <= 'Z') || (b >= 'a' && b <= 'z') || (b >= '0' && b <= '9') || b == '_'
}

func isTokenTailByte(b byte) bool {
	return isWordByte(b) || b == '-'
}

func matchKnownSecretTokenAt(s string, pos int) (int, bool) {
	if pos > 0 && isWordByte(s[pos-1]) {
		return 0, false
	}
	rest := s[pos:]
	for _, spec := range knownTokenPrefixes {
		if !strings.HasPrefix(rest, spec.prefix) {
			continue
		}
		j := len(spec.prefix)
		for j < len(rest) && isTokenTailByte(rest[j]) {
			j++
		}
		if j-len(spec.prefix) >= spec.minTail {
			return pos + j, true
		}
	}
	return 0, false
}

// redactBearerAndTokenPrefixes 脱敏 Bearer 凭据及高置信度已知密钥前缀。
func redactBearerAndTokenPrefixes(raw, mask string, preserveTemplate bool) string {
	if raw == "" {
		return raw
	}
	var out strings.Builder
	out.Grow(len(raw))
	i := 0
	for i < len(raw) {
		// 检查 Bearer <token>（忽略大小写）
		if (i == 0 || !isWordByte(raw[i-1])) && len(raw)-i >= 7 && strings.EqualFold(raw[i:i+6], "bearer") && (raw[i+6] == ' ' || raw[i+6] == '\t') {
			prefixEnd := i + 6
			wsEnd := prefixEnd
			for wsEnd < len(raw) && (raw[wsEnd] == ' ' || raw[wsEnd] == '\t') {
				wsEnd++
			}
			if wsEnd < len(raw) {
				quote := byte(0)
				valStart := wsEnd
				if raw[valStart] == '"' || raw[valStart] == '\'' {
					quote = raw[valStart]
					valStart++
				}
				valEnd := valStart
				if quote != 0 {
					for valEnd < len(raw) && raw[valEnd] != quote && raw[valEnd] != '\r' && raw[valEnd] != '\n' {
						valEnd++
					}
				} else {
					for valEnd < len(raw) && !isBearerStopByte(raw[valEnd]) {
						valEnd++
					}
				}
				val := raw[valStart:valEnd]
				if val != "" && val != mask && !(preserveTemplate && isTemplatePlaceholder(val)) {
					out.WriteString(raw[i:wsEnd])
					if quote != 0 {
						out.WriteByte(quote)
					}
					out.WriteString(mask)
					if quote != 0 && valEnd < len(raw) && raw[valEnd] == quote {
						out.WriteByte(quote)
						i = valEnd + 1
					} else {
						i = valEnd
					}
					continue
				}
			}
		}

		// 检查已知密钥前缀
		if end, ok := matchKnownSecretTokenAt(raw, i); ok {
			out.WriteString(mask)
			i = end
			continue
		}

		out.WriteByte(raw[i])
		i++
	}
	return out.String()
}

func isBearerStopByte(b byte) bool {
	return b == ' ' || b == '\t' || b == '\r' || b == '\n' || b == '"' || b == '\'' || b == ',' || b == ';' || b == ')' || b == ']' || b == '}'
}

// ---- URL 与 DSN 脱敏 ----

// RedactURL 脱敏 URL/JDBC 字符串中的 userinfo、query 和 fragment 敏感值。
func RedactURL(raw, mask string, redactAll, preserveTemplate bool) string {
	trimmed := strings.TrimSpace(raw)
	if trimmed == "" {
		return raw
	}
	prefix := ""
	work := trimmed
	if len(work) > 5 && strings.EqualFold(work[:5], "jdbc:") {
		prefix = work[:5]
		work = work[5:]
	}
	schemeIdx := strings.Index(work, "://")
	if schemeIdx <= 0 {
		return raw
	}
	scheme := work[:schemeIdx+3]
	rest := work[schemeIdx+3:]

	// 分离 fragment (#...)
	fragment := ""
	if hashIdx := strings.IndexByte(rest, '#'); hashIdx >= 0 {
		fragment = rest[hashIdx+1:]
		rest = rest[:hashIdx]
	}
	// 分离 query (?...)
	query := ""
	hasQuery := false
	if qIdx := strings.IndexByte(rest, '?'); qIdx >= 0 {
		hasQuery = true
		query = rest[qIdx+1:]
		rest = rest[:qIdx]
	}

	// 处理 authority 与路径（含 JDBC `;` 属性）
	slashIdx := strings.IndexByte(rest, '/')
	semiIdx := strings.IndexByte(rest, ';')
	authEnd := len(rest)
	if slashIdx >= 0 && slashIdx < authEnd {
		authEnd = slashIdx
	}
	if semiIdx >= 0 && semiIdx < authEnd {
		authEnd = semiIdx
	}
	authority := rest[:authEnd]
	pathPart := rest[authEnd:]

	if atIdx := strings.LastIndexByte(authority, '@'); atIdx >= 0 {
		userinfo := authority[:atIdx]
		hostPart := authority[atIdx+1:]
		authority = redactUserinfo(userinfo, mask, redactAll, preserveTemplate) + "@" + hostPart
	}

	// 处理路径中的 JDBC 分号属性
	if prefix != "" && strings.Contains(pathPart, ";") {
		if idx := strings.IndexByte(pathPart, ';'); idx >= 0 {
			pathPart = pathPart[:idx+1] + redactKVPairs(pathPart[idx+1:], ";", mask, redactAll, preserveTemplate)
		}
	}

	var b strings.Builder
	b.WriteString(prefix)
	b.WriteString(scheme)
	b.WriteString(authority)
	b.WriteString(pathPart)
	if hasQuery {
		b.WriteByte('?')
		b.WriteString(redactKVPairs(query, "&", mask, redactAll, preserveTemplate))
	}
	if fragment != "" {
		b.WriteByte('#')
		if strings.Contains(fragment, "=") {
			b.WriteString(redactKVPairs(fragment, "&", mask, redactAll, preserveTemplate))
		} else {
			b.WriteString(fragment)
		}
	}
	return b.String()
}

func redactUserinfo(userinfo, mask string, redactAll, preserveTemplate bool) string {
	if userinfo == "" {
		return ""
	}
	if redactAll {
		return mask
	}
	// 在 ${...} 外寻找冒号
	colonIdx := -1
	inTemplate := false
	for i := 0; i < len(userinfo); i++ {
		if userinfo[i] == '$' && i+1 < len(userinfo) && userinfo[i+1] == '{' {
			inTemplate = true
			i++
			continue
		}
		if inTemplate && userinfo[i] == '}' {
			inTemplate = false
			continue
		}
		if !inTemplate && userinfo[i] == ':' {
			colonIdx = i
			break
		}
	}
	if colonIdx < 0 {
		if preserveTemplate && isTemplatePlaceholder(userinfo) {
			return userinfo
		}
		return mask
	}
	user := userinfo[:colonIdx]
	pass := userinfo[colonIdx+1:]
	if pass == "" {
		return userinfo
	}
	if preserveTemplate && isTemplatePlaceholder(pass) {
		return userinfo
	}
	return user + ":" + mask
}

func redactKVPairs(raw, sep, mask string, redactAll, preserveTemplate bool) string {
	if raw == "" {
		return ""
	}
	parts := strings.Split(raw, sep)
	for i, part := range parts {
		if part == "" {
			continue
		}
		k, v, found := strings.Cut(part, "=")
		if !found {
			if redactAll && strings.TrimSpace(part) != "" {
				parts[i] = mask
			}
			continue
		}
		if v == "" {
			continue
		}
		if redactAll {
			parts[i] = k + "=" + mask
			continue
		}
		decodedKey, _ := url.QueryUnescape(k)
		if IsSecretKey(k) || IsSecretKey(decodedKey) {
			if preserveTemplate && isTemplatePlaceholder(v) {
				continue
			}
			parts[i] = k + "=" + mask
			continue
		}
		if strings.Contains(v, ";") && strings.Contains(v, "=") {
			parts[i] = k + "=" + redactKVPairs(v, ";", mask, false, preserveTemplate)
		}
	}
	return strings.Join(parts, sep)
}

func redactEmbeddedURLs(raw, mask string, stripAllQuery, preserveTemplate bool) string {
	if !strings.Contains(raw, "://") {
		return raw
	}
	var out strings.Builder
	out.Grow(len(raw))
	i := 0
	for i < len(raw) {
		idx := strings.Index(raw[i:], "://")
		if idx < 0 {
			out.WriteString(raw[i:])
			break
		}
		schemePos := i + idx
		// 回溯合法 scheme 起始（含可选 jdbc: 前缀）
		start := schemePos
		for start > i && isSchemeByte(raw[start-1]) {
			start--
		}
		if start >= i+5 && strings.EqualFold(raw[start-5:start], "jdbc:") {
			start -= 5
		}
		if start == schemePos {
			out.WriteString(raw[i : schemePos+3])
			i = schemePos + 3
			continue
		}
		end := schemePos + 3
		for end < len(raw) && !isURLStopByte(raw[end]) {
			end++
		}
		// 去掉末尾常见的标点（句号/逗号/右括号等）
		for end > schemePos+3 && (raw[end-1] == '.' || raw[end-1] == ',' || raw[end-1] == ')' || raw[end-1] == ']' || raw[end-1] == '}') {
			end--
		}
		out.WriteString(raw[i:start])
		out.WriteString(RedactURL(raw[start:end], mask, stripAllQuery, preserveTemplate))
		i = end
	}
	return out.String()
}

func isSchemeByte(b byte) bool {
	return (b >= 'a' && b <= 'z') || (b >= 'A' && b <= 'Z') || (b >= '0' && b <= '9') || b == '+' || b == '-' || b == '.'
}

func isURLStopByte(b byte) bool {
	return b == ' ' || b == '\t' || b == '\r' || b == '\n' || b == '"' || b == '\'' || b == '<' || b == '>'
}

// ---- 内联键值、Cookie、Auth 头与 CLI 参数脱敏 ----

func redactInlineKeyValues(raw, mask string, preserveTemplate bool) string {
	if raw == "" {
		return raw
	}
	var out strings.Builder
	out.Grow(len(raw))
	i := 0
	for i < len(raw) {
		// 1. CLI 短参数 `-p <val>` 或 `--<sensitive> <val>`
		if (i == 0 || unicode.IsSpace(rune(raw[i-1]))) && raw[i] == '-' {
			flagEnd := i
			for flagEnd < len(raw) && !isInlineFlagStop(raw[flagEnd]) {
				flagEnd++
			}
			flag := raw[i:flagEnd]
			if flagEnd < len(raw) && (raw[flagEnd] == ' ' || raw[flagEnd] == '\t') && IsSecretArgKey(flag) {
				wsEnd := flagEnd
				for wsEnd < len(raw) && (raw[wsEnd] == ' ' || raw[wsEnd] == '\t') {
					wsEnd++
				}
				if wsEnd < len(raw) && raw[wsEnd] != '-' {
					valEnd, quote := scanInlineValue(raw, wsEnd, false)
					val := stripQuotes(raw[wsEnd:valEnd], quote)
					if val != "" && !(preserveTemplate && isTemplatePlaceholder(val)) {
						out.WriteString(raw[i:wsEnd])
						writeMaskedValue(&out, mask, quote)
						i = valEnd
						continue
					}
				}
			}
		}

		// 2. JSON 风格 `"key": "val"` 或普通 `key=val` / `key: val`
		if isKeyStart(raw, i) {
			keyQuoted := raw[i] == '"' || raw[i] == '\''
			keyStart := i
			if keyQuoted {
				keyStart++
			}
			keyEnd := keyStart
			if keyQuoted {
				for keyEnd < len(raw) && raw[keyEnd] != raw[i] && raw[keyEnd] != '\r' && raw[keyEnd] != '\n' {
					keyEnd++
				}
			} else {
				for keyEnd < len(raw) && isInlineKeyByte(raw[keyEnd]) {
					keyEnd++
				}
			}
			afterKey := keyEnd
			if keyQuoted && afterKey < len(raw) && raw[afterKey] == raw[i] {
				afterKey++
			}
			keyName := raw[keyStart:keyEnd]

			// 跳过键与分隔符间空白
			sepPos := afterKey
			for sepPos < len(raw) && (raw[sepPos] == ' ' || raw[sepPos] == '\t') {
				sepPos++
			}
			if keyName != "" && sepPos < len(raw) && (raw[sepPos] == '=' || raw[sepPos] == ':') {
				isCookie := IsCookieHeaderKey(keyName)
				isAuthHeader := strings.EqualFold(strings.TrimSpace(keyName), "authorization")
				isSensitive := isCookie || isAuthHeader || IsSensitivePayloadKey(keyName) || IsSecretKey(keyName)
				// 防止误伤普通指标字段（如 progress_token / token_count）
				if !isCookie && !isAuthHeader && strings.Contains(strings.ToLower(keyName), "token") && !IsSensitivePayloadKey(keyName) {
					isSensitive = false
				}
				if isSensitive {
					valPos := sepPos + 1
					for valPos < len(raw) && (raw[valPos] == ' ' || raw[valPos] == '\t') {
						valPos++
					}
					if valPos < len(raw) && raw[valPos] != '\r' && raw[valPos] != '\n' {
						// Authorization 头保留方案前缀（Bearer / Basic / Token / Digest）
						authPrefix := ""
						valScanStart := valPos
						if isAuthHeader {
							quote := byte(0)
							innerStart := valPos
							if raw[innerStart] == '"' || raw[innerStart] == '\'' {
								quote = raw[innerStart]
								innerStart++
							}
							for _, scheme := range []string{"Bearer ", "Basic ", "Token ", "Digest "} {
								if len(raw)-innerStart >= len(scheme) && strings.EqualFold(raw[innerStart:innerStart+len(scheme)], scheme) {
									if quote != 0 {
										authPrefix = string(quote) + raw[innerStart:innerStart+len(scheme)]
										valScanStart = innerStart + len(scheme)
									} else {
										authPrefix = raw[innerStart : innerStart+len(scheme)]
										valScanStart = innerStart + len(scheme)
									}
									break
								}
							}
							if authPrefix != "" && quote != 0 {
								valEnd := valScanStart
								for valEnd < len(raw) && raw[valEnd] != quote && raw[valEnd] != '\r' && raw[valEnd] != '\n' {
									valEnd++
								}
								val := raw[valScanStart:valEnd]
								if val != "" && !(preserveTemplate && isTemplatePlaceholder(val)) {
									out.WriteString(raw[i:valPos])
									out.WriteString(authPrefix)
									out.WriteString(mask)
									if valEnd < len(raw) && raw[valEnd] == quote {
										out.WriteByte(quote)
										i = valEnd + 1
									} else {
										i = valEnd
									}
									continue
								}
							}
						}
						valEnd, quote := scanInlineValue(raw, valScanStart, isCookie)
						val := stripQuotes(raw[valScanStart:valEnd], quote)
						if val != "" && val != mask && !(preserveTemplate && isTemplatePlaceholder(val)) {
							out.WriteString(raw[i:valPos])
							out.WriteString(authPrefix)
							writeMaskedValue(&out, mask, quote)
							i = valEnd
							continue
						}
					}
				}
			}
		}

		out.WriteByte(raw[i])
		i++
	}
	return out.String()
}

func isInlineFlagStop(b byte) bool {
	return b == ' ' || b == '\t' || b == '\r' || b == '\n' || b == '='
}

func isInlineKeyByte(b byte) bool {
	return (b >= 'A' && b <= 'Z') || (b >= 'a' && b <= 'z') || (b >= '0' && b <= '9') || b == '_' || b == '-' || b == '.'
}

func isKeyStart(raw string, i int) bool {
	c := raw[i]
	if c == '"' || c == '\'' {
		return true
	}
	if !((c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z') || c == '_') {
		return false
	}
	if i > 0 && isInlineKeyByte(raw[i-1]) {
		return false
	}
	return true
}

func scanInlineValue(raw string, start int, extendToEOL bool) (int, byte) {
	if start >= len(raw) {
		return start, 0
	}
	if raw[start] == '"' || raw[start] == '\'' {
		q := raw[start]
		end := start + 1
		for end < len(raw) && raw[end] != '\r' && raw[end] != '\n' {
			if raw[end] == '\\' && end+1 < len(raw) {
				end += 2
				continue
			}
			if raw[end] == q {
				return end + 1, q
			}
			end++
		}
		return end, q
	}
	end := start
	if extendToEOL {
		for end < len(raw) && raw[end] != '\r' && raw[end] != '\n' && raw[end] != '"' && raw[end] != '\'' {
			end++
		}
		return end, 0
	}
	for end < len(raw) && !isBearerStopByte(raw[end]) {
		end++
	}
	return end, 0
}

func stripQuotes(s string, q byte) string {
	if q == 0 {
		return s
	}
	s = strings.TrimPrefix(s, string(q))
	s = strings.TrimSuffix(s, string(q))
	return s
}

func writeMaskedValue(b *strings.Builder, mask string, q byte) {
	if q != 0 {
		b.WriteByte(q)
		b.WriteString(mask)
		b.WriteByte(q)
		return
	}
	b.WriteString(mask)
}

// RedactArgs 脱敏命令行参数列表。
func RedactArgs(args []string, mask string, preserveTemplate bool) []string {
	if len(args) == 0 {
		return nil
	}
	out := make([]string, len(args))
	copy(out, args)
	for i := 0; i < len(out); i++ {
		arg := out[i]
		if arg == "" {
			continue
		}
		if strings.Contains(arg, "://") {
			out[i] = RedactURL(arg, mask, false, preserveTemplate)
			continue
		}
		if k, v, found := strings.Cut(arg, "="); found {
			if IsSecretArgKey(k) {
				if !(preserveTemplate && isTemplatePlaceholder(v)) {
					out[i] = k + "=" + mask
				}
				continue
			}
			out[i] = k + "=" + redactPositionalArgValue(v, mask, preserveTemplate)
			continue
		}
		if strings.HasPrefix(arg, "-") && IsSecretArgKey(arg) && i+1 < len(out) && !strings.HasPrefix(out[i+1], "-") {
			if !(preserveTemplate && isTemplatePlaceholder(out[i+1])) {
				out[i+1] = mask
			}
			i++
			continue
		}
		out[i] = redactPositionalArgValue(arg, mask, preserveTemplate)
	}
	return out
}

func redactPositionalArgValue(val, mask string, preserveTemplate bool) string {
	v := val
	if strings.Contains(v, "://") {
		v = redactEmbeddedURLs(v, mask, false, preserveTemplate)
	}
	v = redactBearerAndTokenPrefixes(v, mask, preserveTemplate)
	v = redactInlineKeyValues(v, mask, preserveTemplate)
	return v
}

// RedactErrorText 执行三阶段错误与日志脱敏（mask="<REDACTED>"，不保留模板，强制全量脱敏 URL 查询参数与 userinfo）。
func RedactErrorText(raw string) string {
	if raw == "" {
		return ""
	}
	s := redactEmbeddedURLs(raw, MaskRedacted, true, false)
	s = redactBearerAndTokenPrefixes(s, MaskRedacted, false)
	s = redactInlineKeyValues(s, MaskRedacted, false)
	return s
}

// RedactConfigText 执行面向展示的三阶段配置文本脱敏（mask="••••••••"，保留 ${...} 占位符）。
func RedactConfigText(raw string) string {
	if raw == "" {
		return ""
	}
	s := redactEmbeddedURLs(raw, MaskDisplay, false, true)
	s = redactBearerAndTokenPrefixes(s, MaskDisplay, true)
	s = redactInlineKeyValues(s, MaskDisplay, true)
	return s
}

// TruncateUTF8Bytes 在不超过 maxBytes 的前提下按合法 UTF-8 字符边界截断字符串。
func TruncateUTF8Bytes(s string, maxBytes int) (string, bool) {
	if maxBytes <= 0 {
		return "", len(s) > 0
	}
	if len(s) <= maxBytes {
		return s, false
	}
	cut := maxBytes
	for cut > 0 && !utf8.RuneStart(s[cut]) {
		cut--
	}
	return s[:cut], true
}

// TruncateError1KB 脱敏并截断错误文本至 1 KiB。
func TruncateError1KB(raw string, extraSecrets []string) string {
	return NewRedactor(extraSecrets).TruncateError1KB(raw)
}

// PreparePayloadForStorage 递归脱敏 JSON 载荷并施加 64 KiB 字符串预截断窗口与 32 KiB 最终存储上限。
func PreparePayloadForStorage(raw any, extraSecrets []string) (redactedJSON string, originalBytes int64, truncated bool) {
	if raw == nil {
		return "", 0, false
	}
	redactor := NewRedactor(extraSecrets)

	var val any
	switch x := raw.(type) {
	case json.RawMessage:
		trimmed := bytes.TrimSpace(x)
		if len(trimmed) == 0 {
			return "", 0, false
		}
		dec := json.NewDecoder(bytes.NewReader(trimmed))
		dec.UseNumber()
		if err := dec.Decode(&val); err != nil {
			val = string(trimmed)
		}
	case []byte:
		trimmed := bytes.TrimSpace(x)
		if len(trimmed) == 0 {
			return "", 0, false
		}
		dec := json.NewDecoder(bytes.NewReader(trimmed))
		dec.UseNumber()
		if err := dec.Decode(&val); err != nil {
			val = string(trimmed)
		}
	case string:
		trimmed := strings.TrimSpace(x)
		if trimmed == "" {
			return "", 0, false
		}
		dec := json.NewDecoder(strings.NewReader(trimmed))
		dec.UseNumber()
		if err := dec.Decode(&val); err != nil {
			val = x
		}
	default:
		b, err := json.Marshal(raw)
		if err != nil {
			val = err.Error()
		} else {
			dec := json.NewDecoder(bytes.NewReader(b))
			dec.UseNumber()
			if err := dec.Decode(&val); err != nil {
				val = string(b)
			}
		}
	}

	var extraTrimmed int64
	var anyPreTrimmed bool
	cleaned := redactPayloadValue(val, redactor, &extraTrimmed, &anyPreTrimmed)

	serializedBytes, err := json.Marshal(cleaned)
	if err != nil {
		return "", 0, false
	}
	serialized := string(serializedBytes)
	originalBytes = int64(len(serialized)) + extraTrimmed
	cut, cutTruncated := TruncateUTF8Bytes(serialized, MaxCallPayloadBytes)
	return cut, originalBytes, cutTruncated || anyPreTrimmed
}

func redactPayloadValue(v any, redactor *Redactor, extraTrimmed *int64, anyPreTrimmed *bool) any {
	switch x := v.(type) {
	case map[string]any:
		out := make(map[string]any, len(x))
		for k, val := range x {
			if IsSensitivePayloadKey(k) {
				out[k] = MaskPayload
				continue
			}
			out[k] = redactPayloadValue(val, redactor, extraTrimmed, anyPreTrimmed)
		}
		return out
	case []any:
		out := make([]any, len(x))
		for i, item := range x {
			out[i] = redactPayloadValue(item, redactor, extraTrimmed, anyPreTrimmed)
		}
		return out
	case string:
		work := x
		if len(work) > MaxStringRedactWindowBytes {
			cut, _ := TruncateUTF8Bytes(work, MaxStringRedactWindowBytes)
			*extraTrimmed += int64(len(work) - len(cut))
			*anyPreTrimmed = true
			work = cut
		}
		return redactor.RedactErrorText(work)
	default:
		return v
	}
}
