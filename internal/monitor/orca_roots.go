package monitor

import (
	"os"
	"path/filepath"
	"runtime"
	"strings"
)

// orcaUserDataDirs 返回指定平台下 Orca 的用户数据根目录候选列表。
// 支持 ORCA_USER_DATA_PATH 显式覆盖、各平台默认 Electron userData、Linux 守护目录及 WSL .local/share/orca。
func orcaUserDataDirs(goos, home, appData, xdgConfigHome, orcaUserDataEnv string) []string {
	var out []string
	seen := map[string]struct{}{}
	add := func(p string) {
		out = appendUniquePath(out, seen, p)
	}
	if v := strings.TrimSpace(orcaUserDataEnv); v != "" {
		add(v)
	}
	home = strings.TrimSpace(home)
	if home == "" {
		return out
	}
	switch goos {
	case "windows":
		if v := strings.TrimSpace(appData); v != "" {
			add(filepath.Join(v, "orca"))
		} else {
			add(filepath.Join(home, "AppData", "Roaming", "orca"))
		}
	case "darwin":
		add(filepath.Join(home, "Library", "Application Support", "orca"))
	default:
		if v := strings.TrimSpace(xdgConfigHome); v != "" {
			add(filepath.Join(v, "orca"))
			add(filepath.Join(v, "Orca"))
		}
		add(filepath.Join(home, ".config", "orca"))
		add(filepath.Join(home, ".config", "Orca"))
		add(filepath.Join(home, ".orca"))
		// WSL 下 Orca 托管账号目录位于 <WSL home>/.local/share/orca。
		add(filepath.Join(home, ".local", "share", "orca"))
	}
	return out
}

// appendOrcaNativeRoots 在生产自动发现开启时，为 Claude / Codex 追加 Orca 托管账号目录。
func appendOrcaNativeRoots(agent string, existing []string) []string {
	home, _ := os.UserHomeDir()
	if home == "" {
		return existing
	}
	var extra []string
	switch agent {
	case "claude":
		extra = orcaClaudeProjectRoots(runtime.GOOS, home, os.Getenv("APPDATA"), os.Getenv("XDG_CONFIG_HOME"), os.Getenv("ORCA_USER_DATA_PATH"), existing)
	case "codex":
		extra = orcaCodexSessionRoots(runtime.GOOS, home, os.Getenv("APPDATA"), os.Getenv("XDG_CONFIG_HOME"), os.Getenv("ORCA_USER_DATA_PATH"), existing)
	default:
		return existing
	}
	if len(extra) == 0 {
		return existing
	}
	out := make([]string, 0, len(existing)+len(extra))
	seen := map[string]struct{}{}
	for _, p := range existing {
		out = appendUniquePath(out, seen, p)
	}
	for _, p := range extra {
		out = appendUniquePath(out, seen, p)
	}
	return out
}

// orcaClaudeProjectRoots 发现 Orca 托管 Claude 多账号的独立 projects 目录。
// 覆盖 claude-profiles/<id>/home/projects 与 claude-accounts/<id>/auth/projects，
// 并按真实路径去重，自动跳过指向 ~/.claude/projects 的符号链接/联接点，避免重复遍历。
func orcaClaudeProjectRoots(goos, home, appData, xdgConfigHome, orcaUserDataEnv string, existingRoots []string) []string {
	seenReal := canonicalDirSet(existingRoots)
	var out []string
	addDir := func(dir string) {
		if !isExistingDir(dir) {
			return
		}
		key := canonicalDirKey(dir)
		if _, dup := seenReal[key]; dup {
			return
		}
		seenReal[key] = struct{}{}
		out = append(out, filepath.Clean(dir))
	}

	for _, orcaDir := range orcaUserDataDirs(goos, home, appData, xdgConfigHome, orcaUserDataEnv) {
		for _, acctDir := range listNonHiddenSubdirs(filepath.Join(orcaDir, "claude-profiles")) {
			addDir(filepath.Join(acctDir, "home", "projects"))
			addDir(filepath.Join(acctDir, "projects"))
		}
		for _, acctDir := range listNonHiddenSubdirs(filepath.Join(orcaDir, "claude-accounts")) {
			addDir(filepath.Join(acctDir, "auth", "projects"))
			addDir(filepath.Join(acctDir, "home", "projects"))
			addDir(filepath.Join(acctDir, "projects"))
		}
	}
	return out
}

// orcaCodexSessionRoots 发现 Orca 托管 Codex 多账号及历史运行镜像的 sessions 目录。
// 覆盖 codex-accounts/<id>/home/sessions 与 codex-runtime-home/home/sessions（及旧版 active/host/home/sessions）。
func orcaCodexSessionRoots(goos, home, appData, xdgConfigHome, orcaUserDataEnv string, existingRoots []string) []string {
	seenReal := canonicalDirSet(existingRoots)
	var out []string
	addDir := func(dir string) {
		if !isExistingDir(dir) {
			return
		}
		key := canonicalDirKey(dir)
		if _, dup := seenReal[key]; dup {
			return
		}
		seenReal[key] = struct{}{}
		out = append(out, filepath.Clean(dir))
	}

	for _, orcaDir := range orcaUserDataDirs(goos, home, appData, xdgConfigHome, orcaUserDataEnv) {
		for _, acctDir := range listNonHiddenSubdirs(filepath.Join(orcaDir, "codex-accounts")) {
			addDir(filepath.Join(acctDir, "home", "sessions"))
		}
		addDir(filepath.Join(orcaDir, "codex-runtime-home", "home", "sessions"))
		addDir(filepath.Join(orcaDir, "codex-runtime-home", "active", "host", "home", "sessions"))
	}
	return out
}

// orcaOpenCodeDataRoots 发现 Orca 托管 OpenCode 多账号数据目录。
// 对应 XDG_DATA_HOME=<userData>/managed-data-accounts/opencode/<id>/data 下的 opencode 子目录。
func orcaOpenCodeDataRoots(goos, home, appData, xdgConfigHome, orcaUserDataEnv string, existingRoots []string) []string {
	seenReal := canonicalDirSet(existingRoots)
	var out []string
	addOpenCodeDir := func(dir string) {
		if !isOpenCodeStoreDir(dir) {
			return
		}
		key := canonicalDirKey(dir)
		if _, dup := seenReal[key]; dup {
			return
		}
		seenReal[key] = struct{}{}
		out = append(out, filepath.Clean(dir))
	}

	for _, orcaDir := range orcaUserDataDirs(goos, home, appData, xdgConfigHome, orcaUserDataEnv) {
		for _, acctDir := range listNonHiddenSubdirs(filepath.Join(orcaDir, "managed-data-accounts", "opencode")) {
			addOpenCodeDir(filepath.Join(acctDir, "data", "opencode"))
			addOpenCodeDir(filepath.Join(acctDir, "opencode"))
		}
	}
	return out
}

func listNonHiddenSubdirs(parent string) []string {
	entries, err := os.ReadDir(parent)
	if err != nil {
		return nil
	}
	var out []string
	for _, ent := range entries {
		name := ent.Name()
		if name == "" || strings.HasPrefix(name, ".") {
			continue
		}
		if !ent.IsDir() && ent.Type()&os.ModeSymlink == 0 {
			continue
		}
		p := filepath.Join(parent, name)
		if isExistingDir(p) {
			out = append(out, p)
		}
	}
	return out
}

func isExistingDir(p string) bool {
	st, err := os.Stat(p)
	return err == nil && st.IsDir()
}

func isOpenCodeStoreDir(dir string) bool {
	entries, err := os.ReadDir(dir)
	if err != nil {
		return false
	}
	for _, ent := range entries {
		low := strings.ToLower(ent.Name())
		if !ent.IsDir() && strings.HasPrefix(low, "opencode") && strings.HasSuffix(low, ".db") {
			return true
		}
		if ent.IsDir() && low == "storage" {
			return true
		}
	}
	return false
}

func canonicalDirSet(paths []string) map[string]struct{} {
	seen := make(map[string]struct{}, len(paths))
	for _, p := range paths {
		if strings.TrimSpace(p) == "" {
			continue
		}
		seen[canonicalDirKey(p)] = struct{}{}
	}
	return seen
}

func canonicalDirKey(p string) string {
	clean := filepath.Clean(strings.TrimSpace(p))
	if resolved, err := filepath.EvalSymlinks(clean); err == nil && resolved != "" {
		clean = filepath.Clean(resolved)
	}
	if runtime.GOOS == "windows" {
		return strings.ToLower(clean)
	}
	return clean
}
