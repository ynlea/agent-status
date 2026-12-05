package monitor

import (
	"bufio"
	"encoding/json"
	"os"
	"strings"
)

func firstString(raw map[string]interface{}, keys ...string) string {
	for _, k := range keys {
		if v, ok := raw[k]; ok {
			if s, ok := v.(string); ok && strings.TrimSpace(s) != "" {
				return s
			}
		}
	}
	return ""
}

// lastPromptFromTranscript reads privacy-safe last user prompt from a Claude-compatible transcript jsonl.
func lastPromptFromTranscript(path string) string {
	f, err := os.Open(path)
	if err != nil {
		return ""
	}
	defer f.Close()

	var last string
	sc := bufio.NewScanner(f)
	buf := make([]byte, 0, 64*1024)
	sc.Buffer(buf, 4*1024*1024)
	for sc.Scan() {
		line := strings.TrimSpace(sc.Text())
		if line == "" {
			continue
		}
		var row map[string]interface{}
		if json.Unmarshal([]byte(line), &row) != nil {
			continue
		}
		if t, _ := row["type"].(string); t == "last-prompt" {
			if p, ok := row["lastPrompt"].(string); ok && strings.TrimSpace(p) != "" {
				last = p
			}
			continue
		}
		if t, _ := row["type"].(string); t != "user" {
			continue
		}
		// skip tool results
		if _, ok := row["toolUseResult"]; ok {
			continue
		}
		msg, _ := row["message"].(map[string]interface{})
		if msg == nil {
			continue
		}
		if text := claudeMessageText(msg); text != "" {
			last = text
		}
	}
	return last
}

// lastAssistantFromTranscript returns the full text of the latest assistant message.
func lastAssistantFromTranscript(path string) string {
	if path == "" {
		return ""
	}
	f, err := os.Open(path)
	if err != nil {
		return ""
	}
	defer f.Close()

	var last string
	sc := bufio.NewScanner(f)
	buf := make([]byte, 0, 64*1024)
	sc.Buffer(buf, 8*1024*1024)
	for sc.Scan() {
		line := strings.TrimSpace(sc.Text())
		if line == "" {
			continue
		}
		var row map[string]interface{}
		if json.Unmarshal([]byte(line), &row) != nil {
			continue
		}
		t, _ := row["type"].(string)
		msg, _ := row["message"].(map[string]interface{})
		role := ""
		if msg != nil {
			role, _ = msg["role"].(string)
		}
		if role == "" {
			role, _ = row["role"].(string)
		}
		if t != "assistant" && role != "assistant" {
			continue
		}
		if msg == nil {
			continue
		}
		if text := claudeMessageText(msg); text != "" {
			last = text
		}
	}
	return last
}

func claudeMessageText(msg map[string]interface{}) string {
	if msg == nil {
		return ""
	}
	switch c := msg["content"].(type) {
	case string:
		return strings.TrimSpace(c)
	case []interface{}:
		var parts []string
		for _, item := range c {
			m, ok := item.(map[string]interface{})
			if !ok {
				continue
			}
			typ, _ := m["type"].(string)
			if typ == "text" || typ == "output_text" || typ == "" {
				if txt, _ := m["text"].(string); strings.TrimSpace(txt) != "" {
					parts = append(parts, txt)
				}
			}
		}
		return strings.TrimSpace(strings.Join(parts, "\n"))
	default:
		return ""
	}
}

func isCancelReason(reason string) bool {
	r := strings.ToLower(strings.TrimSpace(reason))
	if r == "" {
		return false
	}
	for _, key := range []string{
		"interrupt", "interrupted", "cancel", "cancelled", "canceled",
		"abort", "aborted", "user_cancel", "user-cancel", "escape",
	} {
		if r == key || strings.Contains(r, key) {
			return true
		}
	}
	return false
}

// permissionNeedsHuman reports whether PermissionRequest may block on the user.
// Auto modes still emit this hook before tools — those stay "working".
func permissionNeedsHuman(mode string) bool {
	m := strings.ToLower(strings.TrimSpace(mode))
	m = strings.ReplaceAll(m, "_", "")
	m = strings.ReplaceAll(m, "-", "")
	switch m {
	case "bypasspermissions", "bypass",
		"acceptedits",
		"dontask", "allow", "auto":
		return false
	default:
		return true
	}
}
