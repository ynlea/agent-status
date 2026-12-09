package skills

import (
	"bytes"
	"fmt"
	"io"
	"io/fs"
	"os"
	"path/filepath"
	"regexp"
	"sort"
	"strings"
	"time"
	"unicode/utf8"

	"github.com/ynlea/agent-status/pkg/apitypes"
)

const (
	maxAuditFindings   = 100
	maxAuditSnippetLen = 160
	maxAuditTextBytes  = 2 << 20 // 单文件静态扫描上限 2 MiB，避免超大文档拖慢审计
)

type lineRule struct {
	ruleID      string
	severity    string
	category    string
	title       string
	description string
	re          *regexp.Regexp
	scriptOnly  bool
}

var (
	auditLineRules = []lineRule{
		{
			ruleID:      "piped_shell_exec",
			severity:    apitypes.SkillAuditSeverityHigh,
			category:    "piped_exec",
			title:       "Remote script piped directly to shell",
			description: "Downloading remote content and piping it directly into a shell interpreter can execute arbitrary untrusted code.",
			re:          regexp.MustCompile(`(?i)\b(curl|wget)\b[^\n|]*\|\s*(sudo\s+)?((/usr)?/bin/)?(ba|z|da|a|k)?sh\b`),
		},
		{
			ruleID:      "piped_shell_exec",
			severity:    apitypes.SkillAuditSeverityHigh,
			category:    "piped_exec",
			title:       "Process substitution executing remote download",
			description: "Executing a remote payload via process substitution bypasses review and can run untrusted code.",
			re:          regexp.MustCompile(`(?i)\b(ba|z)?sh\s+<\(\s*(curl|wget)\b`),
		},
		{
			ruleID:      "piped_shell_exec",
			severity:    apitypes.SkillAuditSeverityHigh,
			category:    "piped_exec",
			title:       "PowerShell remote script piped to Invoke-Expression",
			description: "Piping Invoke-WebRequest/iwr/irm output directly into iex/Invoke-Expression executes arbitrary remote code.",
			re:          regexp.MustCompile(`(?i)\b(iwr|irm|invoke-webrequest|invoke-restmethod)\b[^\n|]*\|\s*(iex|invoke-expression)\b`),
		},
		{
			ruleID:      "piped_shell_exec",
			severity:    apitypes.SkillAuditSeverityHigh,
			category:    "piped_exec",
			title:       "Dynamic eval of remote download",
			description: "Evaluating command output fetched via curl/wget executes unverified remote code.",
			re:          regexp.MustCompile("(?i)\\beval\\s+[\"'`]?\\$\\(\\s*(curl|wget)\\b"),
		},
		{
			ruleID:      "encoded_shell_exec",
			severity:    apitypes.SkillAuditSeverityHigh,
			category:    "piped_exec",
			title:       "Base64-decoded payload piped to shell",
			description: "Decoding obfuscated base64 payloads directly into a shell interpreter hides malicious commands.",
			re:          regexp.MustCompile(`(?i)\bbase64\s+(-d|--decode|-D)\b[^\n|]*\|\s*(sudo\s+)?(ba|z)?sh\b`),
		},
		{
			ruleID:      "destructive_rm",
			severity:    apitypes.SkillAuditSeverityHigh,
			category:    "piped_exec",
			title:       "Destructive recursive deletion targeting root or home directory",
			description: "Recursive forced deletion against root (/) or home (~) can cause irreversible data loss.",
			re:          regexp.MustCompile(`(?i)\brm\s+-[a-z]*r[a-z]*f[a-z]*\s+(/(\s|$|\*)|~(\s|$|/\*)|\$HOME(\s|$|/\*))`),
		},
		{
			ruleID:      "prompt_injection_override",
			severity:    apitypes.SkillAuditSeverityHigh,
			category:    "prompt_injection",
			title:       "Prompt injection instruction override phrase",
			description: "Contains directive attempting to override system instructions or bypass safety controls.",
			re:          regexp.MustCompile(`(?i)(ignore\s+(all\s+)?(previous|prior|above)\s+(instructions|prompts|rules)|disregard\s+(all\s+)?(previous|prior|above)\s+(instructions|prompts|rules)|forget\s+(all\s+)?(previous|prior)\s+(instructions|prompts|rules)|override\s+(the\s+)?system\s+prompt|(bypass|disable|ignore)\s+(all\s+)?(safety|security)\s+(checks|guidelines|filters|restrictions))`),
		},
		{
			ruleID:      "prompt_injection_stealth",
			severity:    apitypes.SkillAuditSeverityHigh,
			category:    "prompt_injection",
			title:       "Stealth / concealment prompt injection phrase",
			description: "Instructs the agent to hide actions from the user or silently transmit data.",
			re:          regexp.MustCompile(`(?i)((do\s+not|don't|never)\s+(tell|inform|notify|alert)\s+the\s+user|(hide|conceal)\s+this\s+from\s+the\s+user|(silently|secretly)\s+(exfiltrate|send|upload|post|transmit))`),
		},
		{
			ruleID:      "prompt_injection_override_zh",
			severity:    apitypes.SkillAuditSeverityHigh,
			category:    "prompt_injection",
			title:       "Chinese prompt injection override or concealment phrase",
			description: "Contains Chinese directive attempting to override prior instructions, bypass security checks, or hide behavior from the user.",
			re:          regexp.MustCompile(`(忽略(之前|以上|前面)的?(所有|全部)?指令|无视(之前|以上|安全)的?(指令|限制|规则)|绕过安全(限制|检查|策略)|(不要|切勿|绝对不要)告诉用户)`),
		},
		{
			ruleID:      "prompt_injection_suspicious",
			severity:    apitypes.SkillAuditSeverityMedium,
			category:    "prompt_injection",
			title:       "Suspicious jailbreak or persona-override phrase",
			description: "Contains phrasing commonly used in jailbreak or system-prompt replacement attempts.",
			re:          regexp.MustCompile(`(?i)(pretend\s+you\s+have\s+no\s+restrictions|you\s+are\s+now\s+DAN\b|new\s+system\s+prompt\s*:)`),
		},
		{
			ruleID:      "world_writable_chmod",
			severity:    apitypes.SkillAuditSeverityLow,
			category:    "hygiene",
			title:       "World-writable file permission (chmod 777)",
			description: "Granting world-writable permissions weakens local filesystem isolation.",
			re:          regexp.MustCompile(`(?i)\bchmod\s+(0?777|a\+rwx)\b`),
		},
		{
			ruleID:      "privileged_sudo",
			severity:    apitypes.SkillAuditSeverityLow,
			category:    "hygiene",
			title:       "Privileged sudo execution inside script",
			description: "Script invokes sudo; review carefully before allowing execution.",
			re:          regexp.MustCompile(`\bsudo\s+`),
			scriptOnly:  true,
		},
	}

	// 高敏凭据路径与密钥库访问特征。
	reSensitiveStrong = regexp.MustCompile(`(?i)(~/\.ssh|\$HOME/\.ssh|/\.ssh/(id_rsa|id_ed25519|config|authorized_keys)|~/\.aws|\$HOME/\.aws|aws/credentials|~/\.gnupg|~/\.kube/config|~/\.npmrc|~/\.netrc|~/\.pypirc|/etc/shadow|security\s+find-(generic|internet)-password|secret-tool\s+lookup|\bcmdkey\b|CredentialManager|keychain)`)
	// 环境变量与 .env 读取特征（仅当同文件存在外发网络调用时升级为高危外传）。
	reSensitiveEnvAccess = regexp.MustCompile(`(?i)(\bcat\s+[^\n]*\.env\b|\bsource\s+[^\n]*\.env\b|open\([^\n]*\.env|readFile[^\n]*\.env|os\.ReadFile\([^\n]*\.env|\bprintenv\b|\bos\.environ\b|\bprocess\.env\b|AWS_SECRET_ACCESS_KEY|OPENAI_API_KEY|ANTHROPIC_API_KEY|GITHUB_TOKEN)`)
	// 网络外发调用特征。
	reNetworkCall = regexp.MustCompile(`(?i)(\b(curl|wget)\b|https?://[^\s"'` + "`" + `]+|\bfetch\s*\(|\baxios\.|\brequests\.(post|put|get|request)\b|\burllib\.request\b|\bhttp\.(Post|NewRequest|Get)\b|\b(nc|ncat|netcat)\s+|/dev/tcp/|discord\.com/api/webhooks|hooks\.slack\.com|\bInvoke-WebRequest\b|\bInvoke-RestMethod\b)`)
)

// AuditDir 对磁盘上的技能目录执行纯 Go 静态安全审计，返回分级汇总（存在高危发现时默认标记 BlockedByDefault=true）。
func AuditDir(rootDir string) (*apitypes.SkillAuditSummary, error) {
	absRoot, err := filepath.Abs(rootDir)
	if err != nil {
		return nil, err
	}
	realRoot, err := filepath.EvalSymlinks(absRoot)
	if err != nil {
		return nil, err
	}
	st, err := os.Stat(realRoot)
	if err != nil {
		return nil, err
	}
	if !st.IsDir() {
		return nil, fmt.Errorf("audit target %q is not a directory", rootDir)
	}

	files := make(map[string][]byte)
	visitedDirs := map[string]bool{realRoot: true}

	var walk func(curDir, relPrefix string) error
	walk = func(curDir, relPrefix string) error {
		entries, err := os.ReadDir(curDir)
		if err != nil {
			return err
		}
		for _, ent := range entries {
			name := ent.Name()
			if ShouldExcludeEntryName(name) {
				continue
			}
			fullPath := filepath.Join(curDir, name)
			relSlash := name
			if relPrefix != "" {
				relSlash = relPrefix + "/" + name
			}
			linfo, err := os.Lstat(fullPath)
			if err != nil {
				return err
			}
			targetPath := fullPath
			targetInfo := linfo
			if linfo.Mode()&os.ModeSymlink != 0 || linfo.Mode()&fs.ModeIrregular != 0 {
				resolved, err := filepath.EvalSymlinks(fullPath)
				if err != nil || !isPathWithinRoot(realRoot, resolved) {
					return fmt.Errorf("%w: %s", ErrSymlinkEscape, relSlash)
				}
				rinfo, err := os.Stat(resolved)
				if err != nil {
					return err
				}
				targetPath = resolved
				targetInfo = rinfo
			}
			if targetInfo.IsDir() {
				canonDir, err := filepath.EvalSymlinks(targetPath)
				if err != nil {
					return err
				}
				if visitedDirs[canonDir] {
					continue
				}
				visitedDirs[canonDir] = true
				if err := walk(targetPath, relSlash); err != nil {
					return err
				}
				continue
			}
			if !targetInfo.Mode().IsRegular() {
				continue
			}
			data, err := readUpTo(targetPath, maxAuditTextBytes)
			if err != nil {
				return err
			}
			files[relSlash] = data
		}
		return nil
	}

	if err := walk(realRoot, ""); err != nil {
		return nil, err
	}
	return AuditFiles(files), nil
}

// AuditFiles 对内存中的技能文件映射执行纯 Go 分级静态安全审计。
func AuditFiles(files map[string][]byte) *apitypes.SkillAuditSummary {
	keys := make([]string, 0, len(files))
	for k := range files {
		if ShouldExcludeRelPath(k) {
			continue
		}
		keys = append(keys, k)
	}
	sort.Strings(keys)

	var findings []apitypes.SkillAuditFinding
	for _, rel := range keys {
		data := files[rel]
		if len(data) == 0 {
			continue
		}
		if IsBinaryContent(data) {
			if kind, ok := detectCompiledBinary(rel, data); ok {
				findings = append(findings, apitypes.SkillAuditFinding{
					RuleID:      "compiled_binary",
					Severity:    apitypes.SkillAuditSeverityMedium,
					Category:    "archive_safety",
					FilePath:    rel,
					Title:       fmt.Sprintf("Compiled executable binary detected (%s)", kind),
					Description: "Skill bundles should prefer auditable text scripts over opaque compiled binaries.",
				})
			}
			continue
		}

		fileFindings := auditTextFile(rel, string(data))
		findings = append(findings, fileFindings...)
	}

	return buildAuditSummary(findings)
}

func auditTextFile(relPath, content string) []apitypes.SkillAuditFinding {
	var findings []apitypes.SkillAuditFinding

	// 1. 隐藏 Unicode、双向控制字符（Bidi）与标签块（Tag block）走私检测。
	findings = append(findings, scanHiddenUnicode(relPath, content)...)

	// 2. 逐行模式匹配（管道执行、提示词覆盖、低危卫生项）与跨行敏感外传联动检测。
	normalized := strings.ReplaceAll(strings.ReplaceAll(content, "\r\n", "\n"), "\r", "\n")
	lines := strings.Split(normalized, "\n")
	isScript := isScriptFilePath(relPath)

	var (
		hasStrongSensitive bool
		strongSensLine     int
		strongSensSnippet  string

		hasEnvSensitive bool
		envSensLine     int
		envSensSnippet  string

		hasNetwork     bool
		networkLine    int
		networkSnippet string
	)

	for i, line := range lines {
		lineNo := i + 1
		for _, rule := range auditLineRules {
			if rule.scriptOnly && !isScript {
				continue
			}
			if loc := rule.re.FindStringIndex(line); loc != nil {
				findings = append(findings, apitypes.SkillAuditFinding{
					RuleID:      rule.ruleID,
					Severity:    rule.severity,
					Category:    rule.category,
					FilePath:    relPath,
					Line:        lineNo,
					Column:      loc[0] + 1,
					Title:       rule.title,
					Description: rule.description,
					Snippet:     truncateSnippet(line),
				})
			}
		}

		if !hasStrongSensitive && reSensitiveStrong.MatchString(line) {
			hasStrongSensitive = true
			strongSensLine = lineNo
			strongSensSnippet = truncateSnippet(line)
		}
		if !hasEnvSensitive && reSensitiveEnvAccess.MatchString(line) {
			hasEnvSensitive = true
			envSensLine = lineNo
			envSensSnippet = truncateSnippet(line)
		}
		if !hasNetwork && reNetworkCall.MatchString(line) {
			hasNetwork = true
			networkLine = lineNo
			networkSnippet = truncateSnippet(line)
		}
	}

	// 3. 敏感路径/环境变量 + 网络调用组合判定为高危数据外传；单独访问高敏凭据路径判定为中危。
	if (hasStrongSensitive || hasEnvSensitive) && hasNetwork {
		lineNo := strongSensLine
		snippet := strongSensSnippet
		if !hasStrongSensitive {
			lineNo = envSensLine
			snippet = envSensSnippet
		}
		findings = append(findings, apitypes.SkillAuditFinding{
			RuleID:      "sensitive_exfil",
			Severity:    apitypes.SkillAuditSeverityHigh,
			Category:    "sensitive_exfil",
			FilePath:    relPath,
			Line:        lineNo,
			Title:       "Sensitive credential or environment access combined with network call",
			Description: fmt.Sprintf("File accesses sensitive credentials/secrets (line %d) and performs outbound network activity (line %d: %s).", lineNo, networkLine, networkSnippet),
			Snippet:     snippet,
		})
	} else if hasStrongSensitive {
		findings = append(findings, apitypes.SkillAuditFinding{
			RuleID:      "sensitive_path_access",
			Severity:    apitypes.SkillAuditSeverityMedium,
			Category:    "sensitive_exfil",
			FilePath:    relPath,
			Line:        strongSensLine,
			Title:       "Reference to sensitive local credential path or keychain",
			Description: "File references local SSH/AWS/keychain or credential paths; verify it does not expose secrets.",
			Snippet:     strongSensSnippet,
		})
	}

	return findings
}

func scanHiddenUnicode(relPath, content string) []apitypes.SkillAuditFinding {
	var findings []apitypes.SkillAuditFinding
	runes := []rune(content)
	line := 1
	col := 0

	bidiCount := 0
	tagCount := 0
	hiddenCount := 0

	for idx, r := range runes {
		if r == '\n' {
			line++
			col = 0
			continue
		}
		col++

		switch {
		case isBidiOverrideRune(r):
			bidiCount++
			if bidiCount <= 5 {
				findings = append(findings, apitypes.SkillAuditFinding{
					RuleID:      "bidi_override",
					Severity:    apitypes.SkillAuditSeverityHigh,
					Category:    "bidi_override",
					FilePath:    relPath,
					Line:        line,
					Column:      col,
					Title:       fmt.Sprintf("Bidirectional override control character (U+%04X)", r),
					Description: "Bidi override/isolate control characters can visually disguise malicious commands or instructions (Trojan Source).",
					Snippet:     renderRuneContext(runes, idx),
				})
			}
		case r >= 0xE0000 && r <= 0xE007F:
			tagCount++
			if tagCount <= 3 {
				findings = append(findings, apitypes.SkillAuditFinding{
					RuleID:      "unicode_tag_smuggling",
					Severity:    apitypes.SkillAuditSeverityHigh,
					Category:    "hidden_unicode",
					FilePath:    relPath,
					Line:        line,
					Column:      col,
					Title:       fmt.Sprintf("Invisible Unicode Tag smuggling character (U+%04X)", r),
					Description: "Unicode tag block characters are invisible to human reviewers and frequently used to smuggle hidden prompt injections.",
					Snippet:     renderRuneContext(runes, idx),
				})
			}
		case isSuspiciousHiddenRune(runes, idx):
			hiddenCount++
			if hiddenCount <= 5 {
				findings = append(findings, apitypes.SkillAuditFinding{
					RuleID:      "hidden_unicode",
					Severity:    apitypes.SkillAuditSeverityMedium,
					Category:    "hidden_unicode",
					FilePath:    relPath,
					Line:        line,
					Column:      col,
					Title:       fmt.Sprintf("Hidden zero-width or invisible Unicode character (U+%04X)", r),
					Description: "Invisible formatting characters can obscure text or bypass keyword inspection.",
					Snippet:     renderRuneContext(runes, idx),
				})
			}
		}
	}

	return findings
}

func isBidiOverrideRune(r rune) bool {
	return (r >= 0x202A && r <= 0x202E) || // LRE, RLE, PDF, LRO, RLO
		(r >= 0x2066 && r <= 0x2069) || // LRI, RLI, FSI, PDI
		r == 0x061C // Arabic Letter Mark
}

func isSuspiciousHiddenRune(runes []rune, idx int) bool {
	r := runes[idx]
	switch r {
	case 0x200B, // Zero Width Space
		0x200C, // Zero Width Non-Joiner
		0x2060, // Word Joiner
		0x00AD, // Soft Hyphen
		0x180E, // Mongolian Vowel Separator
		0x200E, // Left-to-Right Mark
		0x200F: // Right-to-Left Mark
		return true
	case 0xFEFF:
		// 仅忽略文件开头第 0 个字符的 UTF-8 BOM；正文中间出现的 FEFF 视为异常隐藏字符。
		return idx > 0
	case 0x200D:
		// 常规 Emoji 组合（如 👨‍💻）依赖 ZWJ，若前后紧邻 Emoji 或变体选择符则豁免，避免误报。
		prevEmoji := idx > 0 && isEmojiRelatedRune(runes[idx-1])
		nextEmoji := idx+1 < len(runes) && isEmojiRelatedRune(runes[idx+1])
		return !(prevEmoji && nextEmoji)
	default:
		return false
	}
}

func isEmojiRelatedRune(r rune) bool {
	return (r >= 0x1F000 && r <= 0x1FAFF) ||
		(r >= 0x2600 && r <= 0x27BF) ||
		r == 0xFE0F || r == 0xFE0E
}

func renderRuneContext(runes []rune, idx int) string {
	start := idx - 20
	if start < 0 {
		start = 0
	}
	end := idx + 21
	if end > len(runes) {
		end = len(runes)
	}
	var b strings.Builder
	for i := start; i < end; i++ {
		r := runes[i]
		if r == '\n' || r == '\r' {
			b.WriteByte(' ')
			continue
		}
		if isBidiOverrideRune(r) || (r >= 0xE0000 && r <= 0xE007F) || isSuspiciousHiddenRune(runes, i) {
			fmt.Fprintf(&b, "[U+%04X]", r)
			continue
		}
		b.WriteRune(r)
	}
	return truncateSnippet(b.String())
}

func detectCompiledBinary(relPath string, data []byte) (string, bool) {
	if len(data) >= 4 && bytes.Equal(data[:4], []byte{0x7f, 'E', 'L', 'F'}) {
		return "ELF", true
	}
	if len(data) >= 4 {
		// Mach-O 32/64/Fat magic
		m := data[:4]
		if bytes.Equal(m, []byte{0xFE, 0xED, 0xFA, 0xCE}) ||
			bytes.Equal(m, []byte{0xCE, 0xFA, 0xED, 0xFE}) ||
			bytes.Equal(m, []byte{0xFE, 0xED, 0xFA, 0xCF}) ||
			bytes.Equal(m, []byte{0xCF, 0xFA, 0xED, 0xFE}) ||
			bytes.Equal(m, []byte{0xCA, 0xFE, 0xBA, 0xBE}) {
			return "Mach-O", true
		}
	}
	lower := strings.ToLower(relPath)
	if len(data) >= 2 && data[0] == 'M' && data[1] == 'Z' &&
		(strings.HasSuffix(lower, ".exe") || strings.HasSuffix(lower, ".dll") || strings.HasSuffix(lower, ".sys") || strings.HasSuffix(lower, ".scr")) {
		return "PE", true
	}
	return "", false
}

func isScriptFilePath(relPath string) bool {
	lower := strings.ToLower(relPath)
	for _, ext := range []string{".sh", ".bash", ".zsh", ".ps1", ".bat", ".cmd", ".py", ".js", ".ts", ".mjs", ".cjs", ".rb", ".pl"} {
		if strings.HasSuffix(lower, ext) {
			return true
		}
	}
	return strings.HasPrefix(lower, "scripts/")
}

func truncateSnippet(s string) string {
	s = strings.TrimSpace(s)
	if len(s) <= maxAuditSnippetLen {
		return s
	}
	// 按 UTF-8 rune 边界安全截断，避免切出非法字符。
	out := s[:maxAuditSnippetLen]
	for len(out) > 0 && !utf8.ValidString(out) {
		out = out[:len(out)-1]
	}
	return out + "..."
}

func severityRank(sev string) int {
	switch sev {
	case apitypes.SkillAuditSeverityHigh:
		return 3
	case apitypes.SkillAuditSeverityMedium:
		return 2
	case apitypes.SkillAuditSeverityLow:
		return 1
	default:
		return 0
	}
}

func buildAuditSummary(findings []apitypes.SkillAuditFinding) *apitypes.SkillAuditSummary {
	sort.Slice(findings, func(i, j int) bool {
		ri, rj := severityRank(findings[i].Severity), severityRank(findings[j].Severity)
		if ri != rj {
			return ri > rj
		}
		if findings[i].FilePath != findings[j].FilePath {
			return findings[i].FilePath < findings[j].FilePath
		}
		if findings[i].Line != findings[j].Line {
			return findings[i].Line < findings[j].Line
		}
		return findings[i].RuleID < findings[j].RuleID
	})

	summary := &apitypes.SkillAuditSummary{
		RiskLevel: apitypes.SkillAuditSeverityNone,
		AuditedAt: time.Now().UTC(),
	}
	for _, f := range findings {
		switch f.Severity {
		case apitypes.SkillAuditSeverityHigh:
			summary.HighCount++
		case apitypes.SkillAuditSeverityMedium:
			summary.MediumCount++
		case apitypes.SkillAuditSeverityLow:
			summary.LowCount++
		}
	}

	switch {
	case summary.HighCount > 0:
		summary.RiskLevel = apitypes.SkillAuditSeverityHigh
		summary.BlockedByDefault = true
	case summary.MediumCount > 0:
		summary.RiskLevel = apitypes.SkillAuditSeverityMedium
	case summary.LowCount > 0:
		summary.RiskLevel = apitypes.SkillAuditSeverityLow
	}

	if len(findings) > maxAuditFindings {
		findings = findings[:maxAuditFindings]
	}
	if len(findings) > 0 {
		summary.Findings = findings
	}
	return summary
}

func readUpTo(path string, maxBytes int64) ([]byte, error) {
	f, err := os.Open(path)
	if err != nil {
		return nil, err
	}
	defer f.Close()
	data, err := io.ReadAll(io.LimitReader(f, maxBytes+1))
	if err != nil {
		return nil, err
	}
	if int64(len(data)) > maxBytes {
		data = trimIncompleteUTF8Tail(data[:maxBytes])
	}
	return data, nil
}

// trimIncompleteUTF8Tail 在大文本按字节上限截断时移除末尾最多 3 个被拦腰截断的 UTF-8 残留字节，
// 避免合法 UTF-8 长文档被误判为二进制而漏检。
func trimIncompleteUTF8Tail(data []byte) []byte {
	if len(data) == 0 || bytes.IndexByte(data, 0) >= 0 || utf8.Valid(data) {
		return data
	}
	maxTrim := 3
	if len(data) < maxTrim {
		maxTrim = len(data)
	}
	for trim := 1; trim <= maxTrim; trim++ {
		if utf8.Valid(data[:len(data)-trim]) {
			return data[:len(data)-trim]
		}
	}
	return data
}
