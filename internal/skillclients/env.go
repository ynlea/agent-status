package skillclients

import (
	"os"
	"path"
	"path/filepath"
	"runtime"
	"sort"
	"strings"
	"sync"
	"time"
)

const (
	// CentralSkillsDirEnv 允许通过环境变量覆盖轻芽受管中央技能库根目录（默认 ~/.qingya/skills）。
	CentralSkillsDirEnv = "QINGYA_SKILLS_DIR"

	// WSL 发现模式（与 internal/monitor/usage_wsl.go 保持同源语义）。
	WSLModeBoth       = "both"
	WSLModeNativeOnly = "native-only"
	WSLModeWSLOnly    = "wsl-only"
)

// WSLHome 表示一个从 Windows 宿主机可见的 WSL 发行版 Linux 用户家目录。
type WSLHome struct {
	Distro  string `json:"distro"`
	User    string `json:"user"`
	HomeDir string `json:"home_dir"`
}

// Env 描述用于解析跨平台代理技能目录、环境变量覆写、Orca 多账号与 WSL 目标的运行环境。
// 测试可直接构造 Env 结构体而无需修改宿主机进程环境变量。
type Env struct {
	HomeDir          string
	AppDataDir       string
	XDGConfigHome    string
	GOOS             string
	Environ          func(string) string // 可注入的环境变量查询函数；显式指定 HomeDir/GOOS 且为 nil 时不回退宿主机环境
	CustomClients    []CustomSkillClientSpec
	WSLHomes         []WSLHome
	OrcaDataDirs     []string
	CentralSkillsDir string // 可选覆盖中央受管技能库路径，默认 ~/.qingya/skills
	WSLMode          string // both（默认）/ native-only / wsl-only
}

// DetectEnv 自动探测当前宿主机的目录、环境变量与 WSL 用户家目录。
func DetectEnv() Env {
	home, _ := os.UserHomeDir()
	appData, _ := os.UserConfigDir()
	if appData == "" && home != "" {
		appData = defaultAppDataDir(runtime.GOOS, home)
	}
	env := Env{
		HomeDir:       home,
		AppDataDir:    appData,
		XDGConfigHome: strings.TrimSpace(os.Getenv("XDG_CONFIG_HOME")),
		GOOS:          runtime.GOOS,
		Environ:       os.Getenv,
		WSLMode:       WSLModeBoth,
	}
	if runtime.GOOS == "windows" {
		env.WSLHomes = DiscoverWSLHomes()
	}
	return env
}

// EffectiveGOOS 返回归一化后的目标操作系统标识。
func (e Env) EffectiveGOOS() string {
	g := strings.ToLower(strings.TrimSpace(e.GOOS))
	if g == "" {
		return runtime.GOOS
	}
	return g
}

// LookupEnv 读取环境变量值。若 Env 显式提供了 Environ 函数则直接调用；
// 若既未提供 Environ 又显式传入了 HomeDir 或 GOOS，则视为隔离单测环境，不读取宿主机环境变量。
func (e Env) LookupEnv(key string) string {
	k := strings.TrimSpace(key)
	if k == "" {
		return ""
	}
	if e.Environ != nil {
		return strings.TrimSpace(e.Environ(k))
	}
	if strings.TrimSpace(e.HomeDir) == "" && strings.TrimSpace(e.GOOS) == "" {
		return strings.TrimSpace(os.Getenv(k))
	}
	return ""
}

func (e Env) normalized() Env {
	out := e
	goosProvided := strings.TrimSpace(out.GOOS) != ""
	homeProvided := strings.TrimSpace(out.HomeDir) != ""

	if !goosProvided {
		out.GOOS = runtime.GOOS
	} else {
		out.GOOS = strings.ToLower(strings.TrimSpace(out.GOOS))
	}

	if out.Environ == nil {
		if !homeProvided && !goosProvided {
			out.Environ = os.Getenv
		} else {
			out.Environ = func(string) string { return "" }
		}
	}

	if !homeProvided {
		out.HomeDir, _ = os.UserHomeDir()
	} else {
		out.HomeDir = strings.TrimSpace(out.HomeDir)
	}

	if strings.TrimSpace(out.XDGConfigHome) == "" {
		out.XDGConfigHome = out.LookupEnv("XDG_CONFIG_HOME")
	} else {
		out.XDGConfigHome = strings.TrimSpace(out.XDGConfigHome)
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
	} else {
		out.AppDataDir = strings.TrimSpace(out.AppDataDir)
	}

	out.WSLMode = normalizeWSLMode(out.WSLMode)
	if len(out.WSLHomes) > 0 {
		normHomes := make([]WSLHome, 0, len(out.WSLHomes))
		for _, wh := range out.WSLHomes {
			if nh, ok := normalizeWSLHome(wh); ok {
				normHomes = append(normHomes, nh)
			}
		}
		out.WSLHomes = normHomes
	}
	return out
}

func normalizeWSLMode(raw string) string {
	switch strings.ToLower(strings.TrimSpace(raw)) {
	case "native-only", "native", "off", "disabled", "none":
		return WSLModeNativeOnly
	case "wsl-only", "wsl":
		return WSLModeWSLOnly
	default:
		return WSLModeBoth
	}
}

func normalizeWSLHome(in WSLHome) (WSLHome, bool) {
	home := strings.TrimSpace(in.HomeDir)
	if home == "" {
		return WSLHome{}, false
	}
	out := WSLHome{
		Distro:  strings.TrimSpace(in.Distro),
		User:    strings.TrimSpace(in.User),
		HomeDir: home,
	}
	if parsed, ok := ParseWSLHomePath(home); ok {
		if out.Distro == "" {
			out.Distro = parsed.Distro
		}
		if out.User == "" {
			out.User = parsed.User
		}
	}
	if out.Distro == "" {
		out.Distro = "wsl"
	}
	if out.User == "" {
		out.User = osPathBase(home)
	}
	return out, true
}

// DefaultCentralSkillsDir 返回当前环境下的默认中央受管技能库目录（~/.qingya/skills，支持环境/结构体覆盖）。
func DefaultCentralSkillsDir(env Env) string {
	return ResolveCentralSkillsDir(env, "")
}

// ResolveCentralSkillsDir 按「显式参数 > Env.CentralSkillsDir > QINGYA_SKILLS_DIR > ~/.qingya/skills」解析中央受管技能库路径。
func ResolveCentralSkillsDir(env Env, override string) string {
	nenv := env.normalized()
	if v := strings.TrimSpace(override); v != "" {
		return expandUserPath(nenv, v)
	}
	if v := strings.TrimSpace(nenv.CentralSkillsDir); v != "" {
		return expandUserPath(nenv, v)
	}
	if v := nenv.LookupEnv(CentralSkillsDirEnv); v != "" {
		return expandUserPath(nenv, v)
	}
	if nenv.HomeDir == "" {
		return ""
	}
	return joinOSPath(nenv.GOOS, nenv.HomeDir, ".qingya", "skills")
}

// CentralStoreDir 返回中央受管技能内容目录（<skillsDataDir>/store）。
func CentralStoreDir(skillsDataDir string) string {
	base := strings.TrimSpace(skillsDataDir)
	if base == "" {
		return ""
	}
	goos := runtime.GOOS
	if looksLikeWindowsPath(base) {
		goos = "windows"
	}
	return joinOSPath(goos, base, "store")
}

// CentralSnapshotsDir 返回中央受管滚动快照目录（<skillsDataDir>/snapshots）。
func CentralSnapshotsDir(skillsDataDir string) string {
	base := strings.TrimSpace(skillsDataDir)
	if base == "" {
		return ""
	}
	goos := runtime.GOOS
	if looksLikeWindowsPath(base) {
		goos = "windows"
	}
	return joinOSPath(goos, base, "snapshots")
}

// EffectiveOrcaDataDirs 返回指定环境下 Orca 用户数据目录候选列表（含显式配置、环境变量与各平台默认目录）。
func EffectiveOrcaDataDirs(env Env) []string {
	nenv := env.normalized()
	var out []string
	seen := make(map[string]struct{}, 8)
	add := func(p string) {
		trimmed := strings.TrimSpace(p)
		if trimmed == "" {
			return
		}
		key := normalizeComparePath(trimmed, nenv.GOOS)
		if _, dup := seen[key]; dup {
			return
		}
		seen[key] = struct{}{}
		out = append(out, trimmed)
	}

	for _, dir := range nenv.OrcaDataDirs {
		add(expandUserPath(nenv, dir))
	}
	if v := nenv.LookupEnv("ORCA_USER_DATA_PATH"); v != "" {
		add(expandUserPath(nenv, v))
	}
	if nenv.HomeDir == "" {
		return out
	}

	switch nenv.GOOS {
	case "windows":
		if nenv.AppDataDir != "" {
			add(joinOSPath(nenv.GOOS, nenv.AppDataDir, "orca"))
		} else {
			add(joinOSPath(nenv.GOOS, nenv.HomeDir, "AppData", "Roaming", "orca"))
		}
	case "darwin":
		add(joinOSPath(nenv.GOOS, nenv.HomeDir, "Library", "Application Support", "orca"))
	default:
		if nenv.XDGConfigHome != "" {
			add(joinOSPath(nenv.GOOS, nenv.XDGConfigHome, "orca"))
			add(joinOSPath(nenv.GOOS, nenv.XDGConfigHome, "Orca"))
		}
		add(joinOSPath(nenv.GOOS, nenv.HomeDir, ".config", "orca"))
		add(joinOSPath(nenv.GOOS, nenv.HomeDir, ".config", "Orca"))
		add(joinOSPath(nenv.GOOS, nenv.HomeDir, ".orca"))
		// WSL 下 Orca 托管账号目录位于 <WSL home>/.local/share/orca。
		add(joinOSPath(nenv.GOOS, nenv.HomeDir, ".local", "share", "orca"))
	}
	return out
}

var (
	wslHomeCacheMu sync.Mutex
	wslHomeCacheAt time.Time
	wslHomeCache   []WSLHome
)

// DiscoverWSLHomes 在 Windows 宿主机自动探测 \\wsl.localhost 与 \\wsl$ 下的 Linux 用户家目录（5 分钟缓存）。
func DiscoverWSLHomes() []WSLHome {
	if runtime.GOOS != "windows" {
		return nil
	}
	wslHomeCacheMu.Lock()
	defer wslHomeCacheMu.Unlock()
	if !wslHomeCacheAt.IsZero() && time.Since(wslHomeCacheAt) < 5*time.Minute {
		out := make([]WSLHome, len(wslHomeCache))
		copy(out, wslHomeCache)
		return out
	}
	homes := DiscoverWSLHomesFromBase(`\\wsl.localhost`)
	if len(homes) == 0 {
		homes = DiscoverWSLHomesFromBase(`\\wsl$`)
	}
	wslHomeCache = homes
	wslHomeCacheAt = time.Now()
	out := make([]WSLHome, len(homes))
	copy(out, homes)
	return out
}

// DiscoverWSLHomesFromBase 从指定 WSL 挂载根目录枚举 <distro>/home/<user> 列表。
// 独立于 runtime.GOOS，可在 Linux/macOS 单测中通过临时目录验证。
func DiscoverWSLHomesFromBase(wslRoot string) []WSLHome {
	root := strings.TrimSpace(wslRoot)
	if root == "" {
		return nil
	}
	distros, err := os.ReadDir(root)
	if err != nil {
		return nil
	}
	var out []WSLHome
	seen := make(map[string]struct{})
	for _, d := range distros {
		isDir, _ := IsTraversableDirEntry(root, d, os.Stat)
		if !isDir {
			continue
		}
		distroName := d.Name()
		if strings.HasPrefix(distroName, "docker-desktop") || strings.HasPrefix(distroName, ".") {
			continue
		}
		homeRoot := filepath.Join(root, distroName, "home")
		users, err := os.ReadDir(homeRoot)
		if err != nil {
			continue
		}
		for _, u := range users {
			userDir, _ := IsTraversableDirEntry(homeRoot, u, os.Stat)
			if !userDir || strings.HasPrefix(u.Name(), ".") {
				continue
			}
			userPath := filepath.Join(homeRoot, u.Name())
			key := normalizeComparePath(userPath, "windows")
			if _, dup := seen[key]; dup {
				continue
			}
			seen[key] = struct{}{}
			out = append(out, WSLHome{
				Distro:  distroName,
				User:    u.Name(),
				HomeDir: userPath,
			})
		}
	}
	sort.Slice(out, func(i, j int) bool {
		if out[i].Distro != out[j].Distro {
			return out[i].Distro < out[j].Distro
		}
		if out[i].User != out[j].User {
			return out[i].User < out[j].User
		}
		return out[i].HomeDir < out[j].HomeDir
	})
	return out
}

// IsCrossBoundaryWSLPath 判断路径是否位于 Windows 访问 WSL 的跨文件系统边界 UNC 路径下。
func IsCrossBoundaryWSLPath(raw string) bool {
	norm := strings.ToLower(normalizeSlashPath(raw))
	return strings.HasPrefix(norm, "//wsl.localhost/") || strings.HasPrefix(norm, "//wsl$/")
}

// ParseWSLHomePath 解析 \\wsl.localhost\<distro>\home\<user> 或 \\wsl$\<distro>\home\<user> 路径。
func ParseWSLHomePath(raw string) (WSLHome, bool) {
	trimmed := strings.TrimSpace(raw)
	if trimmed == "" {
		return WSLHome{}, false
	}
	norm := normalizeSlashPath(trimmed)
	low := strings.ToLower(norm)
	var rest string
	switch {
	case strings.HasPrefix(low, "//wsl.localhost/"):
		rest = norm[len("//wsl.localhost/"):]
	case strings.HasPrefix(low, "//wsl$/"):
		rest = norm[len("//wsl$/"):]
	default:
		return WSLHome{}, false
	}
	parts := strings.Split(rest, "/")
	if len(parts) < 3 || parts[0] == "" || !strings.EqualFold(parts[1], "home") || parts[2] == "" {
		return WSLHome{}, false
	}
	return WSLHome{
		Distro:  parts[0],
		User:    parts[2],
		HomeDir: trimmed,
	}, true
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

func effectiveXDGConfigHome(nenv Env) string {
	if nenv.XDGConfigHome != "" {
		return expandUserPath(nenv, nenv.XDGConfigHome)
	}
	if nenv.HomeDir == "" {
		return ""
	}
	return joinOSPath(nenv.GOOS, nenv.HomeDir, ".config")
}

func expandUserPath(nenv Env, raw string) string {
	s := strings.TrimSpace(raw)
	if s == "" {
		return ""
	}
	if s == "~" {
		return nenv.HomeDir
	}
	if strings.HasPrefix(s, "~/") || strings.HasPrefix(s, `~\`) {
		if nenv.HomeDir == "" {
			return s
		}
		rest := s[2:]
		return joinOSPath(nenv.GOOS, nenv.HomeDir, rest)
	}
	return s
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

// joinOSPath 按目标 GOOS 与基础路径风格拼接跨平台路径。
// 在非 Windows 主机以 POSIX 临时目录模拟 GOOS=windows 时，保留 POSIX 分隔符以支持真实落盘单测；
// 若基础路径本身为 Windows 盘符或 UNC 路径（如 \\wsl.localhost\...），始终使用反斜杠拼接。
func joinOSPath(goos, base string, elems ...string) string {
	useWinSep := looksLikeWindowsPath(base) || (goos == "windows" && runtime.GOOS == "windows")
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

// normalizeSlashPath 统一将路径转为正斜杠形式，去除 \\?\ 前缀与尾部多余斜杠，保留 UNC 前导双斜杠。
func normalizeSlashPath(raw string) string {
	s := strings.TrimSpace(raw)
	if s == "" {
		return ""
	}
	s = strings.ReplaceAll(s, "\\", "/")
	s = strings.TrimPrefix(s, "//?/")
	for strings.Contains(s, "//") {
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

// normalizeComparePath 生成用于白名单比对与目录去重的规范化比较键。
func normalizeComparePath(raw, goos string) string {
	s := normalizeSlashPath(raw)
	if s == "" {
		return ""
	}
	if strings.EqualFold(goos, "windows") || IsCrossBoundaryWSLPath(s) {
		return strings.ToLower(s)
	}
	if len(s) >= 2 && isASCIIAlpha(s[0]) && s[1] == ':' {
		return strings.ToLower(s[:1]) + s[1:]
	}
	return s
}

// canonicalDirKey 解析目录真实路径（若尚不存在则尽量解析最近存在的祖先目录）并生成平台一致的去重键。
func canonicalDirKey(raw, goos string) string {
	trimmed := strings.TrimSpace(raw)
	if trimmed == "" {
		return ""
	}
	// 纯模拟 Windows 路径在 POSIX 主机上不做本地 EvalSymlinks。
	if runtime.GOOS != "windows" && looksLikeWindowsPath(trimmed) {
		return normalizeComparePath(trimmed, "windows")
	}
	clean := filepath.Clean(trimmed)
	if resolved, err := filepath.EvalSymlinks(clean); err == nil && resolved != "" {
		return normalizeComparePath(resolved, goos)
	}
	// 向上查找最近存在的祖先目录，保证 macOS /var -> /private/var 等符号链接在目录尚未创建时也能对齐。
	var tail []string
	cur := clean
	for {
		parent := filepath.Dir(cur)
		if parent == cur {
			break
		}
		tail = append(tail, filepath.Base(cur))
		cur = parent
		if resolved, err := filepath.EvalSymlinks(cur); err == nil && resolved != "" {
			for i := len(tail) - 1; i >= 0; i-- {
				resolved = filepath.Join(resolved, tail[i])
			}
			return normalizeComparePath(resolved, goos)
		}
	}
	return normalizeComparePath(clean, goos)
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

func pathExists(p string) bool {
	if strings.TrimSpace(p) == "" {
		return false
	}
	_, err := os.Stat(p)
	return err == nil
}

func dirExists(p string) bool {
	if strings.TrimSpace(p) == "" {
		return false
	}
	st, err := os.Stat(p)
	return err == nil && st.IsDir()
}

func isRegularFileExists(p string) bool {
	if strings.TrimSpace(p) == "" {
		return false
	}
	st, err := os.Stat(p)
	return err == nil && !st.IsDir()
}

func osPathBase(p string) string {
	norm := normalizeSlashPath(p)
	if norm == "" {
		return ""
	}
	return path.Base(norm)
}
