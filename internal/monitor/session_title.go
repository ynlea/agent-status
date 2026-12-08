package monitor

import (
	"bufio"
	"encoding/json"
	"io"
	"os"
	"path/filepath"
	"strings"
	"unicode"
)

// hasCJK 判断文本是否包含中文汉字，用于识别中文会话首句与纯英文自动标题。
func hasCJK(s string) bool {
	for _, r := range s {
		if unicode.Is(unicode.Han, r) {
			return true
		}
	}
	return false
}

// choosePreferredSessionTitle 在工具自动标题与用户首句提问之间择优：
// - 自动标题为空时退回用户首句；
// - 自动标题不含中文、而用户首句包含中文时，优先展示用户的中文首句，避免无故出现英文标题。
func choosePreferredSessionTitle(autoTitle, firstUserPrompt string, maxRunes int) string {
	autoClean := cleanSessionTitleCandidate(autoTitle, maxRunes)
	promptClean := cleanSessionTitleCandidate(firstUserPrompt, maxRunes)
	if autoClean == "" {
		return promptClean
	}
	if promptClean == "" {
		return autoClean
	}
	if !hasCJK(autoClean) && hasCJK(promptClean) {
		return promptClean
	}
	return autoClean
}

func cleanSessionTitleCandidate(raw string, maxRunes int) string {
	s := extractUserRequestText(raw)
	if s == "" {
		return ""
	}
	if maxRunes <= 0 {
		maxRunes = defaultSummaryRunes
	}
	return ShortSummary(s, maxRunes)
}

// extractUserRequestText 从 Antigravity / Claude 等用户首句里剥离协议包装标签（如 <USER_REQUEST> 与元数据）。
func extractUserRequestText(raw string) string {
	s := strings.TrimSpace(raw)
	if s == "" {
		return ""
	}
	if start := strings.Index(s, "<USER_REQUEST>"); start >= 0 {
		inner := s[start+len("<USER_REQUEST>"):]
		if end := strings.Index(inner, "</USER_REQUEST>"); end >= 0 {
			inner = inner[:end]
		}
		s = strings.TrimSpace(inner)
	}
	if metaIdx := strings.Index(s, "<ADDITIONAL_METADATA>"); metaIdx >= 0 {
		s = strings.TrimSpace(s[:metaIdx])
	}
	if sysIdx := strings.Index(s, "<SYSTEM_MESSAGE>"); sysIdx == 0 {
		return ""
	}
	// 跳过纯斜杠命令或系统注入说明
	if strings.HasPrefix(s, "<command-") || strings.HasPrefix(s, "<local-command-") {
		return ""
	}
	return strings.TrimSpace(s)
}

// firstAntigravityUserPrompt 仅扫描 transcript.jsonl 头部极小范围，提取首条真实用户提问。
func firstAntigravityUserPrompt(transcriptPath string) string {
	f, err := os.Open(transcriptPath)
	if err != nil {
		return ""
	}
	defer f.Close()

	// 只读前 64KB，避免大日志文件拖慢常规扫描。
	r := bufio.NewReader(io.LimitReader(f, 64*1024))
	for lines := 0; lines < 24; lines++ {
		line, err := r.ReadString('\n')
		trim := strings.TrimSpace(line)
		if trim != "" && (strings.Contains(trim, `"USER_INPUT"`) || strings.Contains(trim, `"user"`)) {
			var rec map[string]interface{}
			if json.Unmarshal([]byte(trim), &rec) == nil {
				t := strings.ToLower(strField(rec, "type"))
				role := strings.ToLower(strField(rec, "role"))
				if t == "user_input" || t == "user" || role == "user" {
					text := extractUserRequestText(firstNonEmptyStr(strField(rec, "content"), strField(rec, "text")))
					if text != "" {
						return ShortSummary(text, defaultSummaryRunes)
					}
				}
			}
		}
		if err != nil {
			break
		}
	}
	return ""
}

func antigravityTranscriptPathForRoot(root, convID string) string {
	brainDir := root
	if !strings.EqualFold(filepath.Base(root), "brain") {
		candidate := filepath.Join(root, "brain")
		if st, err := os.Stat(candidate); err == nil && st.IsDir() {
			brainDir = candidate
		}
	}
	return filepath.Join(brainDir, convID, ".system_generated", "logs", "transcript.jsonl")
}
