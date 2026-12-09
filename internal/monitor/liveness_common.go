package monitor

import (
	"strings"
)

// shellWrapperNames are intermediate command wrappers that hooks may spawn under on Unix/Windows.
// ResolveHookOwnerPID walks past these to bind the marker to the real agent PID.
var shellWrapperNames = map[string]struct{}{
	"sh":         {},
	"bash":       {},
	"zsh":        {},
	"dash":       {},
	"ash":        {},
	"fish":       {},
	"csh":        {},
	"tcsh":       {},
	"ksh":        {},
	"env":        {},
	"cmd":        {},
	"cmd.exe":    {},
	"pwsh":       {},
	"pwsh.exe":   {},
	"powershell": {},
}

func baseExeName(comm string) string {
	s := strings.TrimSpace(comm)
	if idx := strings.LastIndexAny(s, `/\`); idx >= 0 {
		s = s[idx+1:]
	}
	return strings.ToLower(strings.TrimSpace(s))
}

func isShellWrapperComm(comm string) bool {
	base := strings.TrimSuffix(baseExeName(comm), ".exe")
	_, ok := shellWrapperNames[base]
	return ok
}

// walkOwnerPID walks process ancestry upward using lookup(pid) -> (ppid, comm, ok).
// It skips intermediate shell wrappers (e.g. Claude running hook via `sh -c` or Windows `cmd /c`)
// and stops on an agent-name match or the first non-shell ancestor.
// If startPID is missing from the process snapshot (already exited) or only shell wrappers
// are observed with no non-shell ancestor, returns 0 so callers fall back to staleness windows
// instead of binding to a dead or short-lived PID.
func walkOwnerPID(startPID int, agent string, lookup func(int) (int, string, bool)) int {
	if startPID <= 1 {
		return 0
	}
	want := strings.ToLower(strings.TrimSpace(agent))
	cur := startPID
	firstNonShell := 0
	for depth := 0; depth < 6 && cur > 1; depth++ {
		ppid, comm, ok := lookup(cur)
		if !ok {
			break
		}
		normComm := baseExeName(comm)
		if want != "" && (strings.Contains(normComm, want) || (want == "antigravity" && (normComm == "agy" || normComm == "agy.exe"))) {
			return cur
		}
		if !isShellWrapperComm(normComm) && firstNonShell == 0 {
			firstNonShell = cur
		}
		if ppid <= 1 || ppid == cur {
			break
		}
		cur = ppid
	}
	return firstNonShell
}

// MatchProcessAgent identifies an agent slug from a process comm / cmdline string.
// Ordering is strict: omp MUST precede pi, omo MUST precede opencode.
func MatchProcessAgent(comm, cmdline string) string {
	hay := strings.ToLower(strings.TrimSpace(comm + " " + cmdline))
	if hay == "" {
		return ""
	}
	// Prefix-specific matches first to prevent substring collisions (omp vs pi, omo vs opencode).
	ordered := []struct {
		slug     string
		patterns []string
	}{
		{"omp", []string{"oh-my-pi", "/omp", " omp", "omp.exe"}},
		{"omo", []string{"oh-my-opencode", "/omo", " omo", "omo.exe"}},
		{"codebuddy", []string{"codebuddy"}},
		{"workbuddy", []string{"workbuddy"}},
		{"antigravity", []string{"antigravity", "/agy", `\agy`, " agy", "agy.exe"}},
		{"openclaw", []string{"openclaw", "clawdbot"}},
		{"opencode", []string{"opencode"}},
		{"claude", []string{"claude"}},
		{"codex", []string{"codex"}},
		{"gemini", []string{"gemini"}},
		{"copilot", []string{"copilot"}},
		{"kimi", []string{"kimi"}},
		{"qwen", []string{"qwen"}},
		{"droid", []string{"droid", "factory"}},
		{"grok", []string{"grok"}},
		{"kiro", []string{"kiro"}},
		{"goose", []string{"goose"}},
		{"hermes", []string{"hermes"}},
		{"kilo", []string{"kilo"}},
		{"roo", []string{"roo-cline", "roocode"}},
		{"cline", []string{"cline"}},
		{"amp", []string{"/amp", " amp", "amp.exe"}},
		{"zcode", []string{"zcode"}},
		{"zed", []string{"zed-editor", "/zed", " zed"}},
		{"dsh", []string{"/dsh", " dsh", "deepseek-harness"}},
		{"pi", []string{"@mariozechner/pi-coding-agent", "pi-coding-agent", "/pi", " pi", "pi.exe"}},
	}
	for _, item := range ordered {
		for _, pat := range item.patterns {
			if strings.Contains(hay, pat) || strings.EqualFold(strings.TrimSpace(comm), item.slug) {
				return item.slug
			}
		}
	}
	return ""
}
