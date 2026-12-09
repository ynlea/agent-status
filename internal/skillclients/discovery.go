package skillclients

import (
	"encoding/json"
	"fmt"
	"io"
	"io/fs"
	"os"
	"path/filepath"
	"sort"
	"strings"
)

const (
	// ManagedManifestFilename 是受管副本模式下写入目标技能目录的轻量追踪清单文件名。
	ManagedManifestFilename = ".agent-status-skill.json"
	// SkillMarkdownFilename 是标准 agentskills.io 技能入口文件名。
	SkillMarkdownFilename = "SKILL.md"
	// maxManifestReadBytes 限制读取受管追踪清单的最大字节数，避免异常大文件占用内存。
	maxManifestReadBytes = 64 * 1024
	// maxHardScanDepth 是递归扫描子目录的绝对安全深度上限。
	maxHardScanDepth = 8
)

// SkillEntryKind 描述目标代理技能目录下单个技能目录条目的物理形态与托管状态。
type SkillEntryKind string

const (
	SkillEntryManagedSymlink  SkillEntryKind = "managed_symlink"  // 指向中央受管库的单技能软链或联接
	SkillEntryManagedCopy     SkillEntryKind = "managed_copy"     // 附带 .agent-status-skill.json 的受管副本
	SkillEntryExternalSymlink SkillEntryKind = "external_symlink" // 指向外部路径的未托管软链或联接
	SkillEntryUnmanagedDir    SkillEntryKind = "unmanaged_dir"    // 全局作用域下的未托管真实目录
	SkillEntryRepoUnmanaged   SkillEntryKind = "repo_unmanaged"   // 项目仓库自带的未托管技能（只读识别）
)

// ManagedSkillManifest 是受管副本目录内 .agent-status-skill.json 的结构定义。
type ManagedSkillManifest struct {
	SkillID        string `json:"skill_id"`
	ManagedBy      string `json:"managed_by"`
	DeployedSHA256 string `json:"deployed_sha256,omitempty"`
	SourceVersion  string `json:"source_version,omitempty"`
	ClientID       string `json:"client_id,omitempty"`
	Scope          Scope  `json:"scope,omitempty"`
	DeployedAt     string `json:"deployed_at,omitempty"`
}

// ProjectBinding 描述本机上已注册的逻辑项目根目录及其写入授权状态。
type ProjectBinding struct {
	ProjectID    string `json:"project_id"`
	Name         string `json:"name,omitempty"`
	RootPath     string `json:"root_path"`
	WriteEnabled bool   `json:"write_enabled"` // 仅用户显式开启后允许写入受管技能；默认只读发现
}

// DiscoveredSkill 表示在某个代理技能根目录中扫描到的单个技能条目。
type DiscoveredSkill struct {
	Name          string                `json:"name"` // 相对技能根路径的逻辑名（扁平为目录名，递归时为正斜杠相对路径）
	Path          string                `json:"path"`
	CanonicalPath string                `json:"canonical_path"`
	SkillMDPath   string                `json:"skill_md_path"`
	ClientID      string                `json:"client_id"`
	RootPath      string                `json:"root_path"`
	Scope         Scope                 `json:"scope"`
	Origin        OriginKind            `json:"origin"`
	EntryKind     SkillEntryKind        `json:"entry_kind"`
	IsSymlink     bool                  `json:"is_symlink,omitempty"`
	IsJunction    bool                  `json:"is_junction,omitempty"` // Windows NTFS 目录联接（fs.ModeIrregular + Stat IsDir）
	LinkTarget    string                `json:"link_target,omitempty"`
	Managed       bool                  `json:"managed"`
	ReadOnly      bool                  `json:"read_only"` // 项目仓库自带未托管技能标记为只读
	Manifest      *ManagedSkillManifest `json:"manifest,omitempty"`
}

// SharedPhysicalDir 描述多个编码代理共享同一个规范物理技能目录的联动关系。
type SharedPhysicalDir struct {
	CanonicalPath string     `json:"canonical_path"`
	DisplayPath   string     `json:"display_path"`
	Scope         Scope      `json:"scope"`
	Origin        OriginKind `json:"origin"`
	Universal     bool       `json:"universal"`
	ClientIDs     []string   `json:"client_ids"`
	TargetLabels  []string   `json:"target_labels"`
	ActiveClients []string   `json:"active_clients,omitempty"`
}

// DiscoverOptions 控制跨环境目标目录发现的范围。
type DiscoverOptions struct {
	ClientIDs        []string
	Projects         []ProjectBinding
	IncludeOrca      bool
	IncludeWSL       bool
	IncludeUniversal bool
}

// DefaultDiscoverOptions 返回包含原生、Orca 多账号、WSL 与通用目录的默认发现选项。
func DefaultDiscoverOptions() DiscoverOptions {
	return DiscoverOptions{
		IncludeOrca:      true,
		IncludeWSL:       true,
		IncludeUniversal: true,
	}
}

// DiscoveryReport 汇总原生、Orca 多账号、WSL 跨界与项目级技能目标，并附带共享物理目录映射。
type DiscoveryReport struct {
	NativeTargets     []SkillTargetRoot   `json:"native_targets"`
	OrcaTargets       []SkillTargetRoot   `json:"orca_targets,omitempty"`
	WSLTargets        []SkillTargetRoot   `json:"wsl_targets,omitempty"`
	ProjectTargets    []SkillTargetRoot   `json:"project_targets,omitempty"`
	AllTargets        []SkillTargetRoot   `json:"all_targets"`
	SharedDirectories []SharedPhysicalDir `json:"shared_directories,omitempty"`
}

// DirScannerFS 封装扫描目录所需的最小文件系统钩子，便于单测在 Linux/macOS 上确定性模拟
// Windows NTFS Junction（fs.ModeIrregular）等特殊目录项。
type DirScannerFS struct {
	ReadDir  func(name string) ([]fs.DirEntry, error)
	Stat     func(name string) (fs.FileInfo, error)
	Lstat    func(name string) (fs.FileInfo, error)
	Readlink func(name string) (string, error)
	ReadFile func(name string) ([]byte, error)
}

func defaultDirScannerFS() DirScannerFS {
	return DirScannerFS{
		ReadDir:  os.ReadDir,
		Stat:     os.Stat,
		Lstat:    os.Lstat,
		Readlink: os.Readlink,
		ReadFile: readManifestBounded,
	}
}

func (f DirScannerFS) withDefaults() DirScannerFS {
	def := defaultDirScannerFS()
	if f.ReadDir == nil {
		f.ReadDir = def.ReadDir
	}
	if f.Stat == nil {
		f.Stat = def.Stat
	}
	if f.Lstat == nil {
		f.Lstat = def.Lstat
	}
	if f.Readlink == nil {
		f.Readlink = def.Readlink
	}
	if f.ReadFile == nil {
		f.ReadFile = def.ReadFile
	}
	return f
}

func readManifestBounded(p string) ([]byte, error) {
	f, err := os.Open(p)
	if err != nil {
		return nil, err
	}
	defer f.Close()
	return io.ReadAll(io.LimitReader(f, maxManifestReadBytes+1))
}

// IsTraversableDirEntry 安全判断 os.ReadDir 返回的目录项是否可作为目录遍历。
// 显式兼容 Go 1.23+ 在 Windows 上将 NTFS 目录联接（Junction）标记为 fs.ModeIrregular
// （既非 IsDir() 也非 os.ModeSymlink）的行为，通过 statFn(os.Stat) 跟随验证目标是否为目录。
func IsTraversableDirEntry(parent string, ent fs.DirEntry, statFn func(string) (fs.FileInfo, error)) (isDir bool, isLinkOrJunction bool) {
	if ent == nil {
		return false, false
	}
	if ent.IsDir() {
		return true, false
	}
	typ := ent.Type()
	// 常规文件（Type() == 0）直接跳过，避免不必要的 Stat 系统调用。
	if typ == 0 {
		return false, false
	}
	// 符号链接、Windows NTFS 联接（fs.ModeIrregular）或其他重解析点均通过 Stat 确认真实目标类型。
	if statFn == nil {
		statFn = os.Stat
	}
	fullPath := filepath.Join(parent, ent.Name())
	st, err := statFn(fullPath)
	if err != nil || st == nil || !st.IsDir() {
		return false, false
	}
	return true, true
}

// listNonHiddenSubdirsSafe 枚举父目录下的非隐藏子目录，完整支持常规目录、符号链接与 Windows NTFS 联接。
func listNonHiddenSubdirsSafe(parent string) []string {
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
		ok, _ := IsTraversableDirEntry(parent, ent, os.Stat)
		if ok {
			out = append(out, filepath.Join(parent, name))
		}
	}
	sort.Strings(out)
	return out
}

// ScanSkillsInRoot 在指定代理技能根目录下发现所有包含 SKILL.md 的技能条目。
// 严格遵循只读扫描原则：绝不创建或修改目录内容及 .gitignore 文件。
func ScanSkillsInRoot(root SkillTargetRoot, centralStoreDir string) ([]DiscoveredSkill, error) {
	return ScanSkillsInRootWithFS(root, centralStoreDir, defaultDirScannerFS())
}

// ScanSkillsInRootWithFS 使用可注入文件系统钩子扫描目标技能根目录（支持单测模拟 Windows NTFS 联接）。
func ScanSkillsInRootWithFS(root SkillTargetRoot, centralStoreDir string, fsys DirScannerFS) ([]DiscoveredSkill, error) {
	if strings.TrimSpace(root.Path) == "" {
		return nil, fmt.Errorf("%w: empty skill target root", ErrInvalidPath)
	}
	fsys = fsys.withDefaults()

	rootStat, err := fsys.Stat(root.Path)
	if err != nil {
		if os.IsNotExist(err) {
			return nil, nil
		}
		return nil, err
	}
	if !rootStat.IsDir() {
		return nil, nil
	}

	maxDepth := root.MaxScanDepth
	if maxDepth <= 0 {
		maxDepth = 1
	}
	if maxDepth > maxHardScanDepth {
		maxDepth = maxHardScanDepth
	}

	reserved := make(map[string]bool, 4)
	if spec, ok := LookupPreset(root.ClientID); ok {
		for _, r := range spec.ReservedNames {
			reserved[strings.ToLower(strings.TrimSpace(r))] = true
		}
	}
	// 通用运行时临时目录名始终跳过
	reserved[".trash"] = true
	reserved[".staging"] = true

	goos := "linux"
	if looksLikeWindowsPath(root.Path) {
		goos = "windows"
	}
	canonCentralStore := ""
	if strings.TrimSpace(centralStoreDir) != "" {
		canonCentralStore = canonicalDirKey(centralStoreDir, goos)
	}

	visited := map[string]bool{
		canonicalDirKey(root.Path, goos): true,
	}

	var results []DiscoveredSkill
	var walk func(curDir, relPrefix string, depth int) error
	walk = func(curDir, relPrefix string, depth int) error {
		entries, err := fsys.ReadDir(curDir)
		if err != nil {
			return nil
		}
		sort.Slice(entries, func(i, j int) bool {
			return entries[i].Name() < entries[j].Name()
		})

		for _, ent := range entries {
			name := ent.Name()
			if name == "" || strings.HasPrefix(name, ".") {
				continue
			}
			if depth == 1 && reserved[strings.ToLower(name)] {
				continue
			}

			isDir, isLinkOrJunction := IsTraversableDirEntry(curDir, ent, fsys.Stat)
			if !isDir {
				continue
			}

			entryPath := filepath.Join(curDir, name)
			relName := name
			if relPrefix != "" {
				relName = relPrefix + "/" + name
			}

			typ := ent.Type()
			isSymlink := typ&os.ModeSymlink != 0
			isJunction := !isSymlink && typ&fs.ModeIrregular != 0
			if !isSymlink && !isJunction && isLinkOrJunction {
				if lst, lerr := fsys.Lstat(entryPath); lerr == nil && lst != nil {
					if lst.Mode()&os.ModeSymlink != 0 {
						isSymlink = true
					} else if lst.Mode()&fs.ModeIrregular != 0 {
						isJunction = true
					}
				}
				if !isSymlink && !isJunction {
					isJunction = true
				}
			}

			var linkTarget string
			if isSymlink || isJunction {
				if lt, rerr := fsys.Readlink(entryPath); rerr == nil && lt != "" {
					if !isAbsoluteCrossPlatformPath(lt) {
						lt = filepath.Clean(filepath.Join(curDir, lt))
					}
					linkTarget = lt
				}
			}

			canonPath := canonicalDirKey(entryPath, goos)
			if linkTarget != "" && canonPath == normalizeComparePath(entryPath, goos) {
				canonPath = canonicalDirKey(linkTarget, goos)
			}

			// 检查当前子目录是否包含 SKILL.md（命中即作为完整技能，不再下钻 scripts/references）
			skillMDPath := filepath.Join(entryPath, SkillMarkdownFilename)
			if st, serr := fsys.Stat(skillMDPath); serr == nil && st != nil && !st.IsDir() {
				item := classifyDiscoveredSkill(
					root,
					relName,
					entryPath,
					canonPath,
					skillMDPath,
					isSymlink,
					isJunction,
					linkTarget,
					canonCentralStore,
					goos,
					fsys,
				)
				results = append(results, item)
				continue
			}

			// 若允许递归分类目录（如 Cursor），且未触发循环引用，则继续下钻。
			if depth < maxDepth {
				if visited[canonPath] {
					continue
				}
				visited[canonPath] = true
				_ = walk(entryPath, relName, depth+1)
				delete(visited, canonPath)
			}
		}
		return nil
	}

	if err := walk(root.Path, "", 1); err != nil {
		return nil, err
	}
	return results, nil
}

func classifyDiscoveredSkill(
	root SkillTargetRoot,
	relName string,
	entryPath string,
	canonPath string,
	skillMDPath string,
	isSymlink bool,
	isJunction bool,
	linkTarget string,
	canonCentralStore string,
	goos string,
	fsys DirScannerFS,
) DiscoveredSkill {
	item := DiscoveredSkill{
		Name:          relName,
		Path:          entryPath,
		CanonicalPath: canonPath,
		SkillMDPath:   skillMDPath,
		ClientID:      root.ClientID,
		RootPath:      root.Path,
		Scope:         root.Scope,
		Origin:        root.Origin,
		IsSymlink:     isSymlink,
		IsJunction:    isJunction,
		LinkTarget:    linkTarget,
	}

	// 1. 符号链接或 NTFS 联接：若指向中央受管 store 内则判定为受管链接，否则判定为外部链接。
	if isSymlink || isJunction {
		targetCheck := canonPath
		if linkTarget != "" {
			targetCheck = canonicalDirKey(linkTarget, goos)
		}
		if canonCentralStore != "" && isCanonicalChildPath(canonCentralStore, targetCheck) {
			item.EntryKind = SkillEntryManagedSymlink
			item.Managed = true
			item.ReadOnly = false
			return item
		}
		item.EntryKind = SkillEntryExternalSymlink
		item.Managed = false
		item.ReadOnly = root.Scope == ScopeProject
		return item
	}

	// 2. 真实目录：检查 .agent-status-skill.json 受管副本追踪清单。
	manifestPath := filepath.Join(entryPath, ManagedManifestFilename)
	if raw, err := fsys.ReadFile(manifestPath); err == nil && len(raw) > 0 && len(raw) <= maxManifestReadBytes {
		var m ManagedSkillManifest
		if jerr := json.Unmarshal(raw, &m); jerr == nil && isQingyaManagedManifest(m) {
			item.EntryKind = SkillEntryManagedCopy
			item.Managed = true
			item.ReadOnly = false
			item.Manifest = &m
			return item
		}
	}

	// 3. 未托管真实目录：项目作用域下识别为仓库自带只读技能，绝不覆盖。
	if root.Scope == ScopeProject {
		item.EntryKind = SkillEntryRepoUnmanaged
		item.Managed = false
		item.ReadOnly = true
		return item
	}
	item.EntryKind = SkillEntryUnmanagedDir
	item.Managed = false
	item.ReadOnly = false
	return item
}

func isQingyaManagedManifest(m ManagedSkillManifest) bool {
	if strings.TrimSpace(m.SkillID) == "" {
		return false
	}
	by := strings.ToLower(strings.TrimSpace(m.ManagedBy))
	return by == "qingya" || by == "agent-status" || by == "qingya-skills"
}

func isCanonicalChildPath(parentCanon, childCanon string) bool {
	p := strings.TrimRight(parentCanon, "/")
	c := strings.TrimRight(childCanon, "/")
	if p == "" || c == "" || p == c {
		return false
	}
	return strings.HasPrefix(c, p+"/")
}

// DiscoverTargets 执行全环境技能目标发现（原生 + Orca 多账号 + WSL 跨界 + 已注册逻辑项目），
// 并自动计算多代理共享物理目录映射关系。
func DiscoverTargets(env Env, opts DiscoverOptions) DiscoveryReport {
	nenv := env.normalized()
	specs := selectSpecsForDiscovery(nenv, opts.ClientIDs)
	specIDs := make([]string, 0, len(specs))
	for _, s := range specs {
		specIDs = append(specIDs, s.ID)
	}

	var report DiscoveryReport

	// 1. 原生（含用户自定义）全局目录
	if nenv.WSLMode != WSLModeWSLOnly {
		for _, spec := range specs {
			targets, err := CandidateGlobalTargets(spec.ID, nenv)
			if err != nil {
				continue
			}
			for _, t := range targets {
				if !opts.IncludeUniversal && t.Universal && !t.Primary {
					continue
				}
				report.NativeTargets = append(report.NativeTargets, t)
			}
		}

		// 2. Orca 多账号与独立槽位目录（按规范真实路径与原生目录去重）
		if opts.IncludeOrca {
			report.OrcaTargets = DiscoverOrcaTargets(nenv, report.NativeTargets, specIDs...)
		}
	}

	// 3. Windows -> WSL 分离目标（自动标记 CrossBoundary=true 并强制 copy 模式）
	if opts.IncludeWSL && nenv.WSLMode != WSLModeNativeOnly {
		report.WSLTargets = DiscoverWSLTargets(nenv, specIDs...)
		if !opts.IncludeUniversal && len(report.WSLTargets) > 0 {
			filtered := make([]SkillTargetRoot, 0, len(report.WSLTargets))
			for _, t := range report.WSLTargets {
				if t.Universal && !t.Primary {
					continue
				}
				filtered = append(filtered, t)
			}
			report.WSLTargets = filtered
		}
	}

	// 4. 注册逻辑项目的项目级目录
	if len(opts.Projects) > 0 {
		projTargets := DiscoverProjectTargets(nenv, opts.Projects, specIDs...)
		if !opts.IncludeUniversal {
			filtered := make([]SkillTargetRoot, 0, len(projTargets))
			for _, t := range projTargets {
				if t.Universal && !t.Primary {
					continue
				}
				filtered = append(filtered, t)
			}
			projTargets = filtered
		}
		report.ProjectTargets = projTargets
	}

	// 汇总全部目标并计算共享物理目录
	total := len(report.NativeTargets) + len(report.OrcaTargets) + len(report.WSLTargets) + len(report.ProjectTargets)
	report.AllTargets = make([]SkillTargetRoot, 0, total)
	report.AllTargets = append(report.AllTargets, report.NativeTargets...)
	report.AllTargets = append(report.AllTargets, report.OrcaTargets...)
	report.AllTargets = append(report.AllTargets, report.WSLTargets...)
	report.AllTargets = append(report.AllTargets, report.ProjectTargets...)

	report.SharedDirectories = DetectSharedPhysicalDirs(report.AllTargets, nenv.GOOS)
	annotateSharedClients(report.NativeTargets, report.SharedDirectories, nenv.GOOS)
	annotateSharedClients(report.OrcaTargets, report.SharedDirectories, nenv.GOOS)
	annotateSharedClients(report.WSLTargets, report.SharedDirectories, nenv.GOOS)
	annotateSharedClients(report.ProjectTargets, report.SharedDirectories, nenv.GOOS)
	annotateSharedClients(report.AllTargets, report.SharedDirectories, nenv.GOOS)

	return report
}

func selectSpecsForDiscovery(nenv Env, clientIDs []string) []SkillClientSpec {
	if len(clientIDs) == 0 {
		return AllSpecs(nenv)
	}
	var out []SkillClientSpec
	seen := make(map[string]bool, len(clientIDs))
	for _, raw := range clientIDs {
		spec, ok := LookupSpec(nenv, raw)
		if !ok || seen[spec.ID] {
			continue
		}
		seen[spec.ID] = true
		out = append(out, spec)
	}
	return out
}

// DiscoverOrcaTargets 发现 Orca 托管的多账号与独立会话槽位技能根目录：
// - Claude: claude-profiles/<id>/{home,}/skills 与 claude-accounts/<id>/{auth,home,}/skills
// - Codex: codex-accounts/<id>/home/skills 与 codex-runtime-home/{home,active/host/home}/skills
// - OpenCode: managed-data-accounts/opencode/<id>/{config/opencode,config,data/opencode,opencode,}/skills
// - Antigravity: agy-sessions/<slot>/{skills,config/skills}、antigravity-{agy-,}chat/antigravity-acp/skills 与跨盘回退 .gemini/sessions/<slot>/skills
// 全程按规范真实路径去重，自动跳过指向原生目录的软链或联接点。
func DiscoverOrcaTargets(env Env, existingTargets []SkillTargetRoot, clientIDs ...string) []SkillTargetRoot {
	nenv := env.normalized()
	wantSet := make(map[string]bool)
	if len(clientIDs) > 0 {
		for _, raw := range clientIDs {
			if spec, ok := LookupSpec(nenv, raw); ok {
				wantSet[spec.ID] = true
			}
		}
	} else {
		wantSet["claude-code"] = true
		wantSet["codex"] = true
		wantSet["opencode"] = true
		wantSet["antigravity"] = true
	}

	seenByClient := make(map[string]map[string]struct{}, 4)
	markSeen := func(clientID, p string) bool {
		if strings.TrimSpace(p) == "" {
			return true
		}
		key := canonicalDirKey(p, nenv.GOOS)
		if key == "" {
			return true
		}
		if seenByClient[clientID] == nil {
			seenByClient[clientID] = make(map[string]struct{})
		}
		if _, dup := seenByClient[clientID][key]; dup {
			return true
		}
		seenByClient[clientID][key] = struct{}{}
		return false
	}

	for _, t := range existingTargets {
		markSeen(t.ClientID, t.Path)
	}

	orcaDirs := EffectiveOrcaDataDirs(nenv)
	var out []SkillTargetRoot

	appendOrcaTarget := func(spec SkillClientSpec, accountID, dir string) {
		if strings.TrimSpace(dir) == "" {
			return
		}
		if markSeen(spec.ID, dir) {
			return
		}
		crossBoundary := IsCrossBoundaryWSLPath(dir)
		exists := dirExists(dir)
		depth := spec.MaxScanDepth
		if depth <= 0 {
			depth = 1
		}
		label := fmt.Sprintf("%s (Orca: %s)", spec.DisplayName, accountID)
		target := SkillTargetRoot{
			ClientID:      spec.ID,
			DisplayName:   spec.DisplayName,
			Label:         label,
			Path:          filepath.Clean(dir),
			CanonicalPath: canonicalDirKey(dir, nenv.GOOS),
			Scope:         ScopeGlobal,
			Origin:        OriginOrcaAccount,
			Primary:       false,
			Universal:     false,
			CrossBoundary: crossBoundary,
			EffectiveMode: EffectiveDeployMode(spec, ScopeGlobal, crossBoundary, ""),
			AccountID:     accountID,
			Exists:        exists,
			Installed:     true,
			MaxScanDepth:  depth,
		}
		if crossBoundary {
			if wh, ok := ParseWSLHomePath(dir); ok {
				target.WSLDistro = wh.Distro
				target.WSLUser = wh.User
			}
		}
		out = append(out, target)
	}

	// 1. Claude Code Orca profiles / accounts
	if wantSet["claude-code"] {
		if spec, ok := LookupPreset("claude-code"); ok {
			nativeClaudeCfg := canonicalDirKey(envOrHomeDir(nenv, "CLAUDE_CONFIG_DIR", ".claude"), nenv.GOOS)
			for _, orcaDir := range orcaDirs {
				for _, acctDir := range listNonHiddenSubdirsSafe(filepath.Join(orcaDir, "claude-profiles")) {
					acctID := filepath.Base(acctDir)
					discoverOrcaAccountSkills(
						acctDir,
						[]string{filepath.Join(acctDir, "home"), acctDir},
						[]string{"projects", "settings.json"},
						nativeClaudeCfg,
						nenv.GOOS,
						func(skillsDir string) { appendOrcaTarget(spec, "profile/"+acctID, skillsDir) },
					)
				}
				for _, acctDir := range listNonHiddenSubdirsSafe(filepath.Join(orcaDir, "claude-accounts")) {
					acctID := filepath.Base(acctDir)
					discoverOrcaAccountSkills(
						acctDir,
						[]string{filepath.Join(acctDir, "auth"), filepath.Join(acctDir, "home"), acctDir},
						[]string{"projects", "settings.json"},
						nativeClaudeCfg,
						nenv.GOOS,
						func(skillsDir string) { appendOrcaTarget(spec, acctID, skillsDir) },
					)
				}
			}
		}
	}

	// 2. Codex Orca accounts / runtime-home
	if wantSet["codex"] {
		if spec, ok := LookupPreset("codex"); ok {
			nativeCodexCfg := canonicalDirKey(envOrHomeDir(nenv, "CODEX_HOME", ".codex"), nenv.GOOS)
			for _, orcaDir := range orcaDirs {
				for _, acctDir := range listNonHiddenSubdirsSafe(filepath.Join(orcaDir, "codex-accounts")) {
					acctID := filepath.Base(acctDir)
					discoverOrcaAccountSkills(
						acctDir,
						[]string{filepath.Join(acctDir, "home"), acctDir},
						[]string{"sessions", "config.toml"},
						nativeCodexCfg,
						nenv.GOOS,
						func(skillsDir string) { appendOrcaTarget(spec, acctID, skillsDir) },
					)
				}
				runtimeBases := []struct {
					label string
					base  string
				}{
					{label: "runtime-home", base: filepath.Join(orcaDir, "codex-runtime-home", "home")},
					{label: "runtime-home/active", base: filepath.Join(orcaDir, "codex-runtime-home", "active", "host", "home")},
				}
				for _, rb := range runtimeBases {
					skillsDir := filepath.Join(rb.base, "skills")
					if dirExists(skillsDir) {
						appendOrcaTarget(spec, rb.label, skillsDir)
					} else if dirExists(filepath.Join(rb.base, "sessions")) && canonicalDirKey(rb.base, nenv.GOOS) != nativeCodexCfg {
						appendOrcaTarget(spec, rb.label, skillsDir)
					}
				}
			}
		}
	}

	// 3. OpenCode Orca managed-data-accounts
	if wantSet["opencode"] {
		if spec, ok := LookupPreset("opencode"); ok {
			nativeOC := canonicalDirKey(joinOSPath(nenv.GOOS, configDirForOS(nenv), "opencode"), nenv.GOOS)
			for _, orcaDir := range orcaDirs {
				for _, acctDir := range listNonHiddenSubdirsSafe(filepath.Join(orcaDir, "managed-data-accounts", "opencode")) {
					acctID := filepath.Base(acctDir)
					foundExisting := false
					candidates := []string{
						filepath.Join(acctDir, "config", "opencode", "skills"),
						filepath.Join(acctDir, "config", "skills"),
						filepath.Join(acctDir, "data", "opencode", "skills"),
						filepath.Join(acctDir, "opencode", "skills"),
						filepath.Join(acctDir, "skills"),
					}
					for _, c := range candidates {
						if dirExists(c) {
							appendOrcaTarget(spec, acctID, c)
							foundExisting = true
						}
					}
					if !foundExisting {
						// 若账号配置根目录已存在且独立于原生配置，则暴露其默认 skills 目录以便纳管部署。
						for _, base := range []string{
							filepath.Join(acctDir, "config", "opencode"),
							filepath.Join(acctDir, "data", "opencode"),
						} {
							if dirExists(base) && canonicalDirKey(base, nenv.GOOS) != nativeOC {
								appendOrcaTarget(spec, acctID, filepath.Join(base, "skills"))
								break
							}
						}
					}
				}
			}
		}
	}

	// 4. Antigravity Orca slots & managed accounts
	if wantSet["antigravity"] {
		if spec, ok := LookupPreset("antigravity"); ok {
			for _, orcaDir := range orcaDirs {
				for _, slotDir := range listNonHiddenSubdirsSafe(filepath.Join(orcaDir, "agy-sessions")) {
					slotID := filepath.Base(slotDir)
					found := false
					for _, c := range []string{
						filepath.Join(slotDir, "config", "skills"),
						filepath.Join(slotDir, "skills"),
					} {
						if dirExists(c) {
							appendOrcaTarget(spec, "slot/"+slotID, c)
							found = true
						}
					}
					if !found && isAntigravitySlotDir(slotDir) {
						appendOrcaTarget(spec, "slot/"+slotID, filepath.Join(slotDir, "skills"))
					}
				}
				for _, managed := range []struct {
					label string
					dir   string
				}{
					{label: "agy-chat", dir: filepath.Join(orcaDir, "antigravity-agy-chat", "antigravity-acp")},
					{label: "chat", dir: filepath.Join(orcaDir, "antigravity-chat", "antigravity-acp")},
				} {
					skillsDir := filepath.Join(managed.dir, "skills")
					if dirExists(skillsDir) || isAntigravitySlotDir(managed.dir) {
						appendOrcaTarget(spec, managed.label, skillsDir)
					}
				}
			}
			// 兼容 Windows 跨盘符场景下 Orca 回退写入的 ~/.gemini/sessions/<slot>
			if nenv.HomeDir != "" {
				fallbackSessions := joinOSPath(nenv.GOOS, nenv.HomeDir, ".gemini", "sessions")
				for _, slotDir := range listNonHiddenSubdirsSafe(fallbackSessions) {
					slotID := filepath.Base(slotDir)
					skillsDir := filepath.Join(slotDir, "skills")
					if dirExists(skillsDir) || isAntigravitySlotDir(slotDir) {
						appendOrcaTarget(spec, "session-slot/"+slotID, skillsDir)
					}
				}
			}
		}
	}

	return out
}

func discoverOrcaAccountSkills(
	acctDir string,
	configBases []string,
	markerNames []string,
	nativeCfgCanon string,
	goos string,
	emit func(skillsDir string),
) {
	foundExisting := false
	for _, base := range configBases {
		skillsDir := filepath.Join(base, "skills")
		if dirExists(skillsDir) {
			emit(skillsDir)
			foundExisting = true
		}
	}
	if foundExisting {
		return
	}
	for _, base := range configBases {
		if !dirExists(base) {
			continue
		}
		if nativeCfgCanon != "" && canonicalDirKey(base, goos) == nativeCfgCanon {
			continue
		}
		for _, m := range markerNames {
			if pathExists(filepath.Join(base, m)) {
				emit(filepath.Join(base, "skills"))
				return
			}
		}
	}
	_ = acctDir
}

func isAntigravitySlotDir(dir string) bool {
	if dirExists(filepath.Join(dir, "brain")) {
		return true
	}
	if isRegularFileExists(filepath.Join(dir, "conversation_summaries.db")) {
		return true
	}
	return false
}

// DiscoverWSLTargets 为每个 WSL 发行版用户家目录独立发现 Linux 布局的技能目录（含 WSL 侧 Orca 账号），
// 全部标记为 OriginWSL、CrossBoundary=true 并强制 EffectiveMode=copy，与 Windows 原生目标严格分离。
func DiscoverWSLTargets(env Env, clientIDs ...string) []SkillTargetRoot {
	nenv := env.normalized()
	if nenv.WSLMode == WSLModeNativeOnly || len(nenv.WSLHomes) == 0 {
		return nil
	}
	specs := selectSpecsForDiscovery(nenv, clientIDs)
	specIDs := make([]string, 0, len(specs))
	for _, s := range specs {
		specIDs = append(specIDs, s.ID)
	}

	var out []SkillTargetRoot
	seen := make(map[string]struct{})

	for _, wh := range nenv.WSLHomes {
		// 每个 WSL 用户家目录使用独立的 Linux 布局环境，绝不继承 Windows 宿主机环境变量。
		wslEnv := Env{
			HomeDir:    wh.HomeDir,
			AppDataDir: joinOSPath("linux", wh.HomeDir, ".config"),
			GOOS:       "linux",
			Environ:    func(string) string { return "" },
			WSLMode:    WSLModeNativeOnly,
		}

		var perHomeTargets []SkillTargetRoot
		for _, spec := range specs {
			if spec.Custom {
				continue
			}
			targets, err := CandidateGlobalTargets(spec.ID, wslEnv)
			if err != nil {
				continue
			}
			for _, t := range targets {
				t.Origin = OriginWSL
				t.CrossBoundary = true
				t.EffectiveMode = DeployModeCopy // 跨界 WSL 一律强制受管副本
				t.WSLDistro = wh.Distro
				t.WSLUser = wh.User
				t.Label = fmt.Sprintf("%s (WSL: %s/%s)", t.Label, wh.Distro, wh.User)
				t.CanonicalPath = canonicalDirKey(t.Path, "windows")
				dedupeKey := t.ClientID + "\x00" + t.CanonicalPath
				if _, dup := seen[dedupeKey]; dup {
					continue
				}
				seen[dedupeKey] = struct{}{}
				perHomeTargets = append(perHomeTargets, t)
			}
		}

		// 同步发现该 WSL 用户家目录下的 Orca 托管账号目录（如 <wslHome>/.local/share/orca）
		orcaTargets := DiscoverOrcaTargets(wslEnv, perHomeTargets, specIDs...)
		for _, t := range orcaTargets {
			t.Origin = OriginWSL
			t.CrossBoundary = true
			t.EffectiveMode = DeployModeCopy
			t.WSLDistro = wh.Distro
			t.WSLUser = wh.User
			t.Label = fmt.Sprintf("%s (WSL: %s/%s)", t.Label, wh.Distro, wh.User)
			t.CanonicalPath = canonicalDirKey(t.Path, "windows")
			dedupeKey := t.ClientID + "\x00" + t.CanonicalPath
			if _, dup := seen[dedupeKey]; dup {
				continue
			}
			seen[dedupeKey] = struct{}{}
			perHomeTargets = append(perHomeTargets, t)
		}

		out = append(out, perHomeTargets...)
	}
	return out
}

// DiscoverProjectTargets 为已注册的逻辑项目列表解析各代理的项目级技能目录。
func DiscoverProjectTargets(env Env, projects []ProjectBinding, clientIDs ...string) []SkillTargetRoot {
	nenv := env.normalized()
	if len(projects) == 0 {
		return nil
	}
	specs := selectSpecsForDiscovery(nenv, clientIDs)

	var out []SkillTargetRoot
	seenRoot := make(map[string]struct{}, len(projects))
	for _, b := range projects {
		cleanRoot, err := validateProjectBindingRoot(b.RootPath)
		if err != nil {
			continue
		}
		rootKey := canonicalDirKey(cleanRoot, nenv.GOOS)
		if _, dup := seenRoot[rootKey]; dup {
			continue
		}
		seenRoot[rootKey] = struct{}{}

		binding := b
		binding.RootPath = cleanRoot
		for _, spec := range specs {
			targets, err := CandidateProjectTargets(spec.ID, binding, nenv)
			if err != nil {
				continue
			}
			out = append(out, targets...)
		}
	}
	return out
}

// DetectSharedPhysicalDirs 检测哪些目标指向同一个规范物理技能目录（例如 ~/.agents/skills、~/.copilot/skills 或指向同一真实目录的软链）。
// 仅返回被 >= 2 个不同代理共享的物理目录分组，供部署引擎进行引用计数仲裁并在界面提示联动。
func DetectSharedPhysicalDirs(targets []SkillTargetRoot, goos string) []SharedPhysicalDir {
	type groupAcc struct {
		canonPath   string
		displayPath string
		scope       Scope
		origin      OriginKind
		universal   bool
		clients     map[string]bool
		active      map[string]bool
		labels      []string
		labelSeen   map[string]bool
	}

	groups := make(map[string]*groupAcc)
	for _, t := range targets {
		canon := strings.TrimSpace(t.CanonicalPath)
		if canon == "" {
			canon = canonicalDirKey(t.Path, goos)
		}
		if canon == "" {
			continue
		}
		g := groups[canon]
		if g == nil {
			g = &groupAcc{
				canonPath:   canon,
				displayPath: t.Path,
				scope:       t.Scope,
				origin:      t.Origin,
				universal:   t.Universal,
				clients:     make(map[string]bool),
				active:      make(map[string]bool),
				labelSeen:   make(map[string]bool),
			}
			groups[canon] = g
		}
		if t.Universal {
			g.universal = true
		}
		g.clients[t.ClientID] = true
		if t.Installed || (t.Exists && !t.Universal) {
			g.active[t.ClientID] = true
		}
		if t.Label != "" && !g.labelSeen[t.Label] {
			g.labelSeen[t.Label] = true
			g.labels = append(g.labels, t.Label)
		}
	}

	var out []SharedPhysicalDir
	for _, g := range groups {
		if len(g.clients) < 2 {
			continue
		}
		cids := make([]string, 0, len(g.clients))
		for cid := range g.clients {
			cids = append(cids, cid)
		}
		sort.Strings(cids)

		active := make([]string, 0, len(g.active))
		for cid := range g.active {
			active = append(active, cid)
		}
		sort.Strings(active)
		sort.Strings(g.labels)

		out = append(out, SharedPhysicalDir{
			CanonicalPath: g.canonPath,
			DisplayPath:   g.displayPath,
			Scope:         g.scope,
			Origin:        g.origin,
			Universal:     g.universal,
			ClientIDs:     cids,
			TargetLabels:  g.labels,
			ActiveClients: active,
		})
	}

	sort.Slice(out, func(i, j int) bool {
		return out[i].CanonicalPath < out[j].CanonicalPath
	})
	return out
}

func annotateSharedClients(targets []SkillTargetRoot, shared []SharedPhysicalDir, goos string) {
	if len(targets) == 0 || len(shared) == 0 {
		return
	}
	byCanon := make(map[string][]string, len(shared))
	for _, s := range shared {
		byCanon[s.CanonicalPath] = s.ClientIDs
	}
	for i := range targets {
		canon := targets[i].CanonicalPath
		if canon == "" {
			canon = canonicalDirKey(targets[i].Path, goos)
		}
		cids, ok := byCanon[canon]
		if !ok {
			continue
		}
		peers := make([]string, 0, len(cids)-1)
		for _, cid := range cids {
			if cid != targets[i].ClientID {
				peers = append(peers, cid)
			}
		}
		targets[i].SharedWithClients = peers
	}
}
