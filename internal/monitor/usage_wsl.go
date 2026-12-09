package monitor

import (
	"os"
	"path/filepath"
	"runtime"
	"sort"
	"strings"
	"sync"
	"time"
)

// WSL 扫描模式常量（仅 Windows 生效，Linux/macOS 保持原生路径）。
const (
	WSLModeBoth        = "both"
	WSLModeNativeOnly  = "native-only"
	WSLModeWSLOnly     = "wsl-only"
	WSLModeWSLFirst    = "wsl-first"
	WSLModeNativeFirst = "native-first"
)

func normalizeWSLMode(raw string) string {
	switch strings.ToLower(strings.TrimSpace(raw)) {
	case "native-only", "native", "off", "disabled", "none":
		return WSLModeNativeOnly
	case "wsl-only", "wsl":
		return WSLModeWSLOnly
	case "wsl-first":
		return WSLModeWSLFirst
	case "native-first":
		return WSLModeNativeFirst
	case "both", "":
		return WSLModeBoth
	default:
		return WSLModeBoth
	}
}

var (
	wslHomeCacheMu sync.Mutex
	wslHomeCacheAt time.Time
	wslHomeCache   []string
)

// discoverWSLHomes 在 Windows 上自动探测 \\wsl.localhost 与 \\wsl$ 下的 Linux 用户家目录。
// 结果缓存 5 分钟，避免高频访问 UNC 路径带来开销。
func discoverWSLHomes() []string {
	if runtime.GOOS != "windows" {
		return nil
	}
	wslHomeCacheMu.Lock()
	defer wslHomeCacheMu.Unlock()
	if time.Since(wslHomeCacheAt) < 5*time.Minute && !wslHomeCacheAt.IsZero() {
		out := make([]string, len(wslHomeCache))
		copy(out, wslHomeCache)
		return out
	}
	homes := discoverWSLHomesFromBase(`\\wsl.localhost`)
	if len(homes) == 0 {
		homes = discoverWSLHomesFromBase(`\\wsl$`)
	}
	wslHomeCache = homes
	wslHomeCacheAt = time.Now()
	out := make([]string, len(homes))
	copy(out, homes)
	return out
}

// discoverWSLHomesFromBase 扫描给定 WSL 挂载根下的 <distro>/home/<user> 目录。
// 独立于 runtime.GOOS，便于在 Linux 单测中用临时目录完整验证。
func discoverWSLHomesFromBase(wslRoot string) []string {
	if strings.TrimSpace(wslRoot) == "" {
		return nil
	}
	distros, err := os.ReadDir(wslRoot)
	if err != nil {
		return nil
	}
	var out []string
	seen := map[string]struct{}{}
	for _, d := range distros {
		if !d.IsDir() {
			continue
		}
		distroName := d.Name()
		if strings.HasPrefix(distroName, "docker-desktop") {
			continue
		}
		homeRoot := filepath.Join(wslRoot, distroName, "home")
		users, err := os.ReadDir(homeRoot)
		if err == nil {
			for _, u := range users {
				if !u.IsDir() || strings.HasPrefix(u.Name(), ".") {
					continue
				}
				p := filepath.Join(homeRoot, u.Name())
				if _, dup := seen[p]; !dup {
					seen[p] = struct{}{}
					out = append(out, p)
				}
			}
		}
	}
	sort.Strings(out)
	return out
}

// linuxDefaultUsageRootsForHome 按标准 Linux 布局生成指定家目录（如 WSL 用户家目录）下某代理的默认路径。
func linuxDefaultUsageRootsForHome(home, agent string) []string {
	if strings.TrimSpace(home) == "" {
		return nil
	}
	var out []string
	seen := map[string]struct{}{}
	add := func(p string) {
		out = appendUniquePath(out, seen, p)
	}
	switch strings.ToLower(strings.TrimSpace(agent)) {
	case "claude":
		add(filepath.Join(home, ".claude", "projects"))
		for _, p := range orcaClaudeProjectRoots("linux", home, "", "", "", out) {
			add(p)
		}
	case "codex":
		add(filepath.Join(home, ".codex", "sessions"))
		for _, p := range orcaCodexSessionRoots("linux", home, "", "", "", out) {
			add(p)
		}
	case "pi":
		add(filepath.Join(home, ".pi", "agent", "sessions"))
	case "omp":
		add(filepath.Join(home, ".omp", "agent", "sessions"))
	case "omo":
		add(filepath.Join(home, ".omo", "agent", "sessions"))
		add(filepath.Join(home, ".senpi", "agent", "sessions"))
	case "opencode":
		add(filepath.Join(home, ".local", "share", "opencode"))
		for _, p := range orcaOpenCodeDataRoots("linux", home, "", "", "", out) {
			add(p)
		}
	case "gemini":
		add(filepath.Join(home, ".gemini", "tmp"))
	case "dsh":
		add(filepath.Join(home, ".dsh", "sessions"))
	case "antigravity":
		for _, p := range linuxAntigravityRootsForHome(home) {
			add(p)
		}
	case "copilot":
		add(filepath.Join(home, ".copilot"))
	case "kimi":
		add(filepath.Join(home, ".kimi", "sessions"))
		add(filepath.Join(home, ".kimi-code", "sessions"))
	case "qwen":
		add(filepath.Join(home, ".qwen", "projects"))
	case "openclaw":
		for _, dir := range []string{".openclaw", ".clawdbot", ".moltbot", ".moldbot"} {
			add(filepath.Join(home, dir, "agents"))
		}
	case "hermes":
		add(filepath.Join(home, ".hermes"))
	case "cline":
		add(filepath.Join(home, ".cline", "data", "sessions"))
		add(filepath.Join(home, ".vscode-server", "data", "User", "globalStorage", "saoudrizwan.claude-dev", "tasks"))
		add(filepath.Join(home, ".config", "Code", "User", "globalStorage", "saoudrizwan.claude-dev", "tasks"))
	case "roo":
		add(filepath.Join(home, ".vscode-server", "data", "User", "globalStorage", "rooveterinaryinc.roo-cline", "tasks"))
		add(filepath.Join(home, ".config", "Code", "User", "globalStorage", "rooveterinaryinc.roo-cline", "tasks"))
	case "kilo":
		add(filepath.Join(home, ".local", "share", "kilo"))
		add(filepath.Join(home, ".vscode-server", "data", "User", "globalStorage", "kilocode.kilo-code", "tasks"))
		add(filepath.Join(home, ".config", "Code", "User", "globalStorage", "kilocode.kilo-code", "tasks"))
	case "amp":
		add(filepath.Join(home, ".local", "share", "amp", "threads"))
	case "droid":
		add(filepath.Join(home, ".factory", "sessions"))
	case "goose":
		add(filepath.Join(home, ".local", "share", "goose"))
		add(filepath.Join(home, ".local", "share", "Block", "goose"))
	case "zed":
		add(filepath.Join(home, ".local", "share", "zed", "threads"))
	case "kiro":
		add(filepath.Join(home, ".kiro", "sessions", "cli"))
		add(filepath.Join(home, ".local", "share", "kiro-cli"))
	case "grok":
		add(filepath.Join(home, ".grok"))
	case "zcode":
		add(filepath.Join(home, ".zcode"))
	case "codebuddy":
		add(filepath.Join(home, ".codebuddy", "projects"))
	case "workbuddy":
		add(filepath.Join(home, ".workbuddy", "projects"))
		add(filepath.Join(home, ".workbuddy-ai", "projects"))
	}
	return out
}

// mergeNativeAndWSLRoots 按 usage_wsl_mode 合并原生路径与 WSL 路径。
func mergeNativeAndWSLRoots(nativeRoots, wslRoots []string, mode string, existsFn func(string) bool) []string {
	if existsFn == nil {
		existsFn = func(p string) bool {
			_, err := os.Stat(p)
			return err == nil
		}
	}
	anyExists := func(paths []string) bool {
		for _, p := range paths {
			if existsFn(p) {
				return true
			}
		}
		return false
	}
	dedupe := func(lists ...[]string) []string {
		var out []string
		seen := map[string]struct{}{}
		for _, list := range lists {
			for _, p := range list {
				out = appendUniquePath(out, seen, p)
			}
		}
		return out
	}

	switch normalizeWSLMode(mode) {
	case WSLModeNativeOnly:
		return dedupe(nativeRoots)
	case WSLModeWSLOnly:
		return dedupe(wslRoots)
	case WSLModeWSLFirst:
		if anyExists(wslRoots) {
			return dedupe(wslRoots)
		}
		return dedupe(nativeRoots)
	case WSLModeNativeFirst:
		if anyExists(nativeRoots) {
			return dedupe(nativeRoots)
		}
		return dedupe(wslRoots)
	default: // both
		return dedupe(nativeRoots, wslRoots)
	}
}
