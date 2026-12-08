package store

import (
	"strings"
	"unicode"

	"github.com/ynlea/agent-status/pkg/apitypes"
)

var genericStatusTitles = map[string]struct{}{
	"工作中":           {},
	"已完成":           {},
	"需确认":           {},
	"空闲":            {},
	"停止":            {},
	"会话更新":          {},
	"task_started":  {},
	"task_complete": {},
	"user_message":  {},
	"turn_aborted":  {},
	"stopped":       {},
	"stop":          {},
	"working":       {},
	"done":          {},
	"idle":          {},
	"confirm":       {},
}

func storeHasCJK(s string) bool {
	for _, r := range s {
		if unicode.Is(unicode.Han, r) {
			return true
		}
	}
	return false
}

func cwdBaseName(cwd string) string {
	c := strings.TrimSpace(cwd)
	if c == "" {
		return ""
	}
	norm := strings.ReplaceAll(c, "\\", "/")
	parts := strings.Split(strings.Trim(norm, "/"), "/")
	if len(parts) == 0 {
		return ""
	}
	return strings.TrimSpace(parts[len(parts)-1])
}

func looksLikeUUID(s string) bool {
	if len(s) != 36 {
		return false
	}
	for i, r := range s {
		if i == 8 || i == 13 || i == 18 || i == 23 {
			if r != '-' {
				return false
			}
			continue
		}
		if !((r >= '0' && r <= '9') || (r >= 'a' && r <= 'f') || (r >= 'A' && r <= 'F')) {
			return false
		}
	}
	return true
}

// isDirLikeOrGenericTitle 判断标题是否只是目录兜底名、裸会话 ID 或无意义状态词。
func isDirLikeOrGenericTitle(title, cwd, sessionID string) bool {
	t := strings.TrimSpace(title)
	if t == "" {
		return true
	}
	if base := cwdBaseName(cwd); base != "" && strings.EqualFold(t, base) {
		return true
	}
	sid := strings.TrimSpace(sessionID)
	if sid != "" && (strings.EqualFold(t, sid) || strings.EqualFold(t, shortSessionLabel(sid))) {
		return true
	}
	if looksLikeUUID(t) {
		return true
	}
	low := strings.ToLower(t)
	if _, ok := genericStatusTitles[low]; ok {
		return true
	}
	for _, pfx := range []string{"agy-", "claude-pid-", "codex-pid-", "pi-pid-", "omp-pid-", "openclaw-pid-"} {
		if strings.HasPrefix(low, pfx) {
			return true
		}
	}
	return false
}

// pickBestSessionTitle 保护真实会话标题不被项目目录名覆盖，并在中文标题出现时优先升级英文自动标题。
func pickBestSessionTitle(existingTitle, incomingTitle, cwd, sessionID string) string {
	cur := strings.TrimSpace(existingTitle)
	inc := strings.TrimSpace(incomingTitle)
	if inc == "" {
		return cur
	}
	if cur == "" {
		return inc
	}
	curGeneric := isDirLikeOrGenericTitle(cur, cwd, sessionID)
	incGeneric := isDirLikeOrGenericTitle(inc, cwd, sessionID)
	if curGeneric && !incGeneric {
		return inc
	}
	if !curGeneric && incGeneric {
		return cur
	}
	if !curGeneric && !incGeneric {
		if !storeHasCJK(cur) && storeHasCJK(inc) {
			return inc
		}
		return cur
	}
	return cur
}

// extractSessionTitleFromStatus 从实时状态会话中提炼真正的会话标题，避免把项目目录名当成会话标题。
func extractSessionTitleFromStatus(s apitypes.Session) string {
	if strings.TrimSpace(s.ParentSessionID) != "" {
		if d := strings.TrimSpace(s.DisplayName); d != "" && !isDirLikeOrGenericTitle(d, s.Cwd, s.SessionID) {
			return d
		}
		if m := strings.TrimSpace(s.Message); m != "" && !isDirLikeOrGenericTitle(m, s.Cwd, s.SessionID) {
			return m
		}
		return strings.TrimSpace(s.DisplayName)
	}
	if m := strings.TrimSpace(s.Message); m != "" && !isDirLikeOrGenericTitle(m, s.Cwd, s.SessionID) {
		return m
	}
	if d := strings.TrimSpace(s.DisplayName); d != "" && !isDirLikeOrGenericTitle(d, s.Cwd, s.SessionID) {
		return d
	}
	return strings.TrimSpace(s.DisplayName)
}

// compactPlainSummary 将助手回复或状态说明压成适合时间线展示的纯文本单段摘要。
func compactPlainSummary(raw string, maxRunes int) string {
	if maxRunes <= 0 {
		maxRunes = 96
	}
	raw = strings.ReplaceAll(raw, "\r\n", "\n")
	raw = strings.ReplaceAll(raw, "\r", "\n")
	var chosen string
	inFence := false
	for _, line := range strings.Split(raw, "\n") {
		trim := strings.TrimSpace(line)
		if strings.HasPrefix(trim, "```") {
			inFence = !inFence
			continue
		}
		if inFence || trim == "" {
			continue
		}
		trim = strings.TrimLeft(trim, "#>*+-• ")
		trim = strings.ReplaceAll(trim, "**", "")
		trim = strings.ReplaceAll(trim, "__", "")
		trim = strings.ReplaceAll(trim, "`", "")
		trim = strings.TrimSpace(trim)
		if trim == "" || trim == "---" {
			continue
		}
		chosen = trim
		break
	}
	if chosen == "" {
		return ""
	}
	chosen = strings.Join(strings.Fields(chosen), " ")
	runes := []rune(chosen)
	if len(runes) <= maxRunes {
		return chosen
	}
	return strings.TrimSpace(string(runes[:maxRunes-1])) + "…"
}

// buildHistoryTransitionDetail 为状态变更记录生成有实际信息量的摘要，避免反复刷同一句会话标题。
func buildHistoryTransitionDetail(s apitypes.Session, to apitypes.SessionState, sessionTitle string) string {
	switch to {
	case apitypes.StateConfirm:
		if reason := strings.TrimSpace(s.AttentionReason); reason != "" {
			return compactPlainSummary(reason, 96)
		}
		if reply := compactPlainSummary(s.LastAssistantMessage, 96); reply != "" && !strings.EqualFold(reply, strings.TrimSpace(sessionTitle)) {
			return reply
		}
	case apitypes.StateDone:
		if reply := compactPlainSummary(s.LastAssistantMessage, 96); reply != "" && !strings.EqualFold(reply, strings.TrimSpace(sessionTitle)) {
			return reply
		}
	case apitypes.StateWorking:
		if msg := strings.TrimSpace(s.Message); msg != "" &&
			!isDirLikeOrGenericTitle(msg, s.Cwd, s.SessionID) &&
			!strings.EqualFold(msg, strings.TrimSpace(sessionTitle)) {
			return compactPlainSummary(msg, 96)
		}
	}
	return ""
}
