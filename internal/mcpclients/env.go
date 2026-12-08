package mcpclients

import (
	"os"
	"path"
	"path/filepath"
	"runtime"
	"strings"
)

// Env 描述用于解析客户端配置文件路径的操作系统环境，支持测试时跨平台注入。
type Env struct {
	HomeDir    string
	AppDataDir string
	GOOS       string
}

// DetectEnv 自动探测当前运行环境的用户目录与配置目录。
func DetectEnv() Env {
	home, _ := os.UserHomeDir()
	appData, _ := os.UserConfigDir()
	if appData == "" && home != "" {
		appData = defaultAppDataDir(runtime.GOOS, home)
	}
	return Env{
		HomeDir:    home,
		AppDataDir: appData,
		GOOS:       runtime.GOOS,
	}
}

func (e Env) normalized() Env {
	out := e
	if strings.TrimSpace(out.GOOS) == "" {
		out.GOOS = runtime.GOOS
	} else {
		out.GOOS = strings.ToLower(strings.TrimSpace(out.GOOS))
	}

	homeProvided := strings.TrimSpace(out.HomeDir) != ""
	if !homeProvided {
		out.HomeDir, _ = os.UserHomeDir()
	}

	if strings.TrimSpace(out.AppDataDir) == "" {
		if !homeProvided && out.GOOS == runtime.GOOS {
			if dir, err := os.UserConfigDir(); err == nil && dir != "" {
				out.AppDataDir = dir
			}
		}
		if strings.TrimSpace(out.AppDataDir) == "" && out.HomeDir != "" {
			out.AppDataDir = defaultAppDataDir(out.GOOS, out.HomeDir)
		}
	}
	return out
}

func defaultAppDataDir(goos, homeDir string) string {
	switch goos {
	case "darwin":
		return joinOSPath(goos, homeDir, "Library", "Application Support")
	case "windows":
		return joinOSPath(goos, homeDir, "AppData", "Roaming")
	default:
		return joinOSPath(goos, homeDir, ".config")
	}
}

func looksLikeWindowsPath(p string) bool {
	if strings.Contains(p, "\\") {
		return true
	}
	if len(p) >= 2 && isASCIIAlpha(p[0]) && p[1] == ':' {
		return true
	}
	return false
}

func isASCIIAlpha(b byte) bool {
	return (b >= 'a' && b <= 'z') || (b >= 'A' && b <= 'Z')
}

// joinOSPath 根据目标 GOOS 与基础路径风格拼接跨平台路径。
// 当在非 Windows 主机上以 POSIX 临时目录模拟 GOOS=windows 时，保留 POSIX 分隔符以便真实落盘测试。
func joinOSPath(goos, base string, elems ...string) string {
	useWinSep := goos == "windows" && (runtime.GOOS == "windows" || looksLikeWindowsPath(base))
	if useWinSep {
		b := strings.TrimRight(strings.ReplaceAll(base, "/", "\\"), "\\")
		parts := make([]string, 0, len(elems)+1)
		if b != "" {
			parts = append(parts, b)
		}
		for _, el := range elems {
			cleaned := strings.Trim(strings.ReplaceAll(el, "/", "\\"), "\\")
			if cleaned != "" {
				parts = append(parts, cleaned)
			}
		}
		return strings.Join(parts, "\\")
	}
	all := make([]string, 0, len(elems)+1)
	all = append(all, strings.ReplaceAll(base, "\\", "/"))
	for _, el := range elems {
		all = append(all, strings.ReplaceAll(el, "\\", "/"))
	}
	return path.Clean(strings.Join(all, "/"))
}

// normalizeSlashPath 统一将路径转换为正斜杠格式，去除 \\?\ 前缀与尾部多余斜杠。
func normalizeSlashPath(raw string) string {
	s := strings.TrimSpace(raw)
	if s == "" {
		return ""
	}
	s = strings.ReplaceAll(s, "\\", "/")
	s = strings.TrimPrefix(s, "//?/")
	for strings.Contains(s, "//") {
		// 保留 UNC 路径前导双斜杠（若存在）
		if strings.HasPrefix(s, "//") {
			rest := s[2:]
			for strings.Contains(rest, "//") {
				rest = strings.ReplaceAll(rest, "//", "/")
			}
			s = "//" + rest
			break
		}
		s = strings.ReplaceAll(s, "//", "/")
	}
	if len(s) > 1 && !(len(s) == 3 && isASCIIAlpha(s[0]) && s[1] == ':' && s[2] == '/') {
		s = strings.TrimRight(s, "/")
	}
	return s
}

// normalizeComparePath 生成用于白名单比对与快照归组的规范路径。
func normalizeComparePath(raw, goos string) string {
	s := normalizeSlashPath(raw)
	if s == "" {
		return ""
	}
	if strings.EqualFold(goos, "windows") {
		return strings.ToLower(s)
	}
	if len(s) >= 2 && isASCIIAlpha(s[0]) && s[1] == ':' {
		return strings.ToLower(s[:1]) + s[1:]
	}
	return s
}

// hasParentTraversal 检查路径是否包含空字节或向上级目录穿越（..）。
func hasParentTraversal(raw string) bool {
	if strings.ContainsRune(raw, 0) {
		return true
	}
	normalized := strings.ReplaceAll(raw, "\\", "/")
	for _, seg := range strings.Split(normalized, "/") {
		if seg == ".." {
			return true
		}
	}
	return false
}

// snapshotTargetKey 构造客户端配置快照的唯一目标键（客户端规范 ID + 规范路径）。
func snapshotTargetKey(clientID, targetPath, goos string) string {
	canon, ok := ResolvePresetClientID(clientID)
	if !ok {
		canon = strings.ToLower(strings.TrimSpace(clientID))
	}
	return canon + "\x00" + normalizeComparePath(targetPath, goos)
}

func pathExists(p string) bool {
	if p == "" {
		return false
	}
	_, err := os.Stat(p)
	return err == nil
}

func isRegularFileExists(p string) bool {
	if p == "" {
		return false
	}
	st, err := os.Stat(p)
	return err == nil && !st.IsDir()
}

func dirExists(p string) bool {
	if p == "" {
		return false
	}
	st, err := os.Stat(p)
	return err == nil && st.IsDir()
}

func osPathBase(p string) string {
	norm := normalizeSlashPath(p)
	if norm == "" {
		return ""
	}
	return path.Base(norm)
}

func osPathDir(p string) string {
	if looksLikeWindowsPath(p) && runtime.GOOS != "windows" {
		norm := normalizeSlashPath(p)
		dir := path.Dir(norm)
		return strings.ReplaceAll(dir, "/", "\\")
	}
	return filepath.Dir(p)
}
