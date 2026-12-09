package skillclients

import (
	"io/fs"
	"os"
	"path/filepath"
	"runtime"
	"slices"
	"strings"
	"testing"
	"time"
)

func mustMkdir(t *testing.T, p string) {
	t.Helper()
	if err := os.MkdirAll(p, 0o755); err != nil {
		t.Fatalf("mkdir %s: %v", p, err)
	}
}

func mustWriteFile(t *testing.T, p, content string) {
	t.Helper()
	mustMkdir(t, filepath.Dir(p))
	if err := os.WriteFile(p, []byte(content), 0o644); err != nil {
		t.Fatalf("write %s: %v", p, err)
	}
}

func TestOrcaMultiAccountDiscoveryAndCanonicalDedupe(t *testing.T) {
	home := t.TempDir()
	orcaDir := filepath.Join(home, ".config", "orca")

	// 原生目录
	nativeClaudeSkills := filepath.Join(home, ".claude", "skills")
	nativeCodexSkills := filepath.Join(home, ".codex", "skills")
	mustMkdir(t, nativeClaudeSkills)
	mustMkdir(t, nativeCodexSkills)

	// Orca Claude 多账号：独立 profile + 独立 account + 指向原生目录的重复软链
	orcaClaudeProfile := filepath.Join(orcaDir, "claude-profiles", "work", "home", "skills")
	orcaClaudeAcct := filepath.Join(orcaDir, "claude-accounts", "team-a", "auth", "skills")
	mustMkdir(t, orcaClaudeProfile)
	mustMkdir(t, orcaClaudeAcct)

	dupParent := filepath.Join(orcaDir, "claude-profiles", "mirror", "home")
	mustMkdir(t, dupParent)
	if err := os.Symlink(nativeClaudeSkills, filepath.Join(dupParent, "skills")); err != nil {
		t.Fatalf("symlink mirror: %v", err)
	}

	// Orca Codex 账号 + runtime-home
	orcaCodexAcct := filepath.Join(orcaDir, "codex-accounts", "acct-1", "home", "skills")
	orcaCodexRuntime := filepath.Join(orcaDir, "codex-runtime-home", "home", "skills")
	mustMkdir(t, orcaCodexAcct)
	mustMkdir(t, orcaCodexRuntime)

	// Orca OpenCode 账号（一个已有 skills/，一个仅建了 config/opencode 目录）
	orcaOC1 := filepath.Join(orcaDir, "managed-data-accounts", "opencode", "oc-1", "config", "opencode", "skills")
	orcaOC2Base := filepath.Join(orcaDir, "managed-data-accounts", "opencode", "oc-2", "config", "opencode")
	mustMkdir(t, orcaOC1)
	mustMkdir(t, orcaOC2Base)

	// Orca Antigravity 槽位 + 托管账号 + 跨盘回退槽位
	orcaAgySlot := filepath.Join(orcaDir, "agy-sessions", "slot-alpha", "skills")
	orcaAgyBrainOnly := filepath.Join(orcaDir, "agy-sessions", "slot-beta", "brain")
	orcaAgyManaged := filepath.Join(orcaDir, "antigravity-agy-chat", "antigravity-acp", "skills")
	fallbackSlot := filepath.Join(home, ".gemini", "sessions", "slot-gamma", "skills")
	mustMkdir(t, orcaAgySlot)
	mustMkdir(t, orcaAgyBrainOnly)
	mustMkdir(t, orcaAgyManaged)
	mustMkdir(t, fallbackSlot)

	env := Env{
		HomeDir:    home,
		AppDataDir: filepath.Join(home, ".config"),
		GOOS:       "linux",
	}
	report := DiscoverTargets(env, DiscoverOptions{
		ClientIDs:        []string{"claude-code", "codex", "opencode", "antigravity"},
		IncludeOrca:      true,
		IncludeWSL:       false,
		IncludeUniversal: true,
	})

	gotByClient := map[string][]SkillTargetRoot{}
	for _, target := range report.OrcaTargets {
		if target.Origin != OriginOrcaAccount {
			t.Errorf("expected OriginOrcaAccount, got %q for %s", target.Origin, target.Path)
		}
		gotByClient[target.ClientID] = append(gotByClient[target.ClientID], target)
	}

	// Claude 仅应包含 work 与 team-a，指向原生 ~/.claude/skills 的 mirror 软链必须被去重跳过
	if len(gotByClient["claude-code"]) != 2 {
		t.Fatalf("expected 2 deduplicated claude-code Orca targets, got %d: %+v", len(gotByClient["claude-code"]), gotByClient["claude-code"])
	}
	for _, tgt := range gotByClient["claude-code"] {
		if strings.Contains(tgt.Path, "mirror") {
			t.Errorf("symlinked mirror account should have been deduplicated: %+v", tgt)
		}
	}

	// Codex 应发现 acct-1 与 runtime-home
	if len(gotByClient["codex"]) != 2 {
		t.Fatalf("expected 2 codex Orca targets, got %d: %+v", len(gotByClient["codex"]), gotByClient["codex"])
	}

	// OpenCode 应发现 oc-1 与 oc-2，且强制 copy 模式
	if len(gotByClient["opencode"]) != 2 {
		t.Fatalf("expected 2 opencode Orca targets, got %d: %+v", len(gotByClient["opencode"]), gotByClient["opencode"])
	}
	for _, tgt := range gotByClient["opencode"] {
		if tgt.EffectiveMode != DeployModeCopy {
			t.Errorf("opencode Orca target expected copy mode, got %q", tgt.EffectiveMode)
		}
	}

	// Antigravity 应发现 4 个槽位/托管目录，全部强制 copy 模式
	if len(gotByClient["antigravity"]) != 4 {
		t.Fatalf("expected 4 antigravity Orca targets, got %d: %+v", len(gotByClient["antigravity"]), gotByClient["antigravity"])
	}
	for _, tgt := range gotByClient["antigravity"] {
		if tgt.EffectiveMode != DeployModeCopy {
			t.Errorf("antigravity Orca target expected copy mode, got %q", tgt.EffectiveMode)
		}
	}
}

func TestWindowsNativeVsWSLTargetSeparation(t *testing.T) {
	// 1. 测试 WSL 路径解析与跨界判断
	if !IsCrossBoundaryWSLPath(`\\wsl.localhost\Ubuntu-22.04\home\alice`) {
		t.Error("expected \\\\wsl.localhost path to be detected as cross-boundary")
	}
	if !IsCrossBoundaryWSLPath(`\\wsl$\Debian\home\bob`) {
		t.Error("expected \\\\wsl$ path to be detected as cross-boundary")
	}
	if IsCrossBoundaryWSLPath(`C:\Users\alice\.claude\skills`) {
		t.Error("native Windows path must not be tagged as WSL cross-boundary")
	}
	parsed, ok := ParseWSLHomePath(`\\wsl.localhost\Ubuntu-22.04\home\alice`)
	if !ok || parsed.Distro != "Ubuntu-22.04" || parsed.User != "alice" {
		t.Fatalf("unexpected ParseWSLHomePath: %+v ok=%v", parsed, ok)
	}

	// 2. 测试临时目录模拟 WSL 挂载扫描（自动跳过 docker-desktop）
	wslMount := t.TempDir()
	ubuntuHome := filepath.Join(wslMount, "Ubuntu-22.04", "home", "alice")
	mustMkdir(t, filepath.Join(ubuntuHome, ".claude", "skills"))
	mustMkdir(t, filepath.Join(ubuntuHome, ".local", "share", "orca", "claude-accounts", "wsl-acct", "auth", "skills"))
	mustMkdir(t, filepath.Join(wslMount, "docker-desktop", "home", "root"))

	homes := DiscoverWSLHomesFromBase(wslMount)
	if len(homes) != 1 || homes[0].Distro != "Ubuntu-22.04" || homes[0].User != "alice" {
		t.Fatalf("unexpected DiscoverWSLHomesFromBase result: %+v", homes)
	}

	// 3. 测试 Windows 原生与 WSL 分离建模，且 WSL 不继承 Windows 宿主环境变量
	winHome := `C:\Users\alice`
	env := Env{
		HomeDir:    winHome,
		AppDataDir: `C:\Users\alice\AppData\Roaming`,
		GOOS:       "windows",
		Environ: func(k string) string {
			if k == "CLAUDE_CONFIG_DIR" {
				return `D:\WinClaude`
			}
			return ""
		},
		WSLHomes: []WSLHome{
			{HomeDir: `\\wsl.localhost\Ubuntu-22.04\home\alice`},
			homes[0], // 含真实临时磁盘上的 WSL Orca 目录
		},
	}

	report := DiscoverTargets(env, DiscoverOptions{
		ClientIDs:        []string{"claude-code", "zed"},
		IncludeOrca:      true,
		IncludeWSL:       true,
		IncludeUniversal: true,
	})

	// 原生目标必须包含 D:\WinClaude\skills 且 CrossBoundary=false
	foundWinClaude := false
	for _, tgt := range report.NativeTargets {
		if tgt.CrossBoundary || tgt.Origin == OriginWSL {
			t.Errorf("native target must not be WSL: %+v", tgt)
		}
		if tgt.ClientID == "claude-code" && tgt.Path == `D:\WinClaude\skills` {
			foundWinClaude = true
			if tgt.EffectiveMode != DeployModeAuto {
				t.Errorf("native claude-code expected auto mode, got %q", tgt.EffectiveMode)
			}
		}
	}
	if !foundWinClaude {
		t.Fatalf("missing Windows native claude-code target in %+v", report.NativeTargets)
	}

	// WSL 目标必须独立归类、CrossBoundary=true、强制 copy，且不继承 D:\WinClaude
	foundUNCCode := false
	foundWSLOrca := false
	for _, tgt := range report.WSLTargets {
		if tgt.Origin != OriginWSL || !tgt.CrossBoundary || tgt.EffectiveMode != DeployModeCopy {
			t.Errorf("invalid WSL target flags: %+v", tgt)
		}
		if strings.Contains(tgt.Path, "WinClaude") {
			t.Errorf("WSL target leaked Windows CLAUDE_CONFIG_DIR: %+v", tgt)
		}
		if tgt.ClientID == "claude-code" && tgt.Path == `\\wsl.localhost\Ubuntu-22.04\home\alice\.claude\skills` {
			foundUNCCode = true
		}
		if tgt.ClientID == "claude-code" && strings.Contains(tgt.Path, "wsl-acct") {
			foundWSLOrca = true
		}
	}
	if !foundUNCCode {
		t.Fatalf("missing UNC WSL claude-code target in %+v", report.WSLTargets)
	}
	if !foundWSLOrca {
		t.Fatalf("missing WSL Orca account target in %+v", report.WSLTargets)
	}
}

func TestSharedPhysicalDirectoryDetection(t *testing.T) {
	home := t.TempDir()
	// 模拟已安装 codex、cursor、vscode、copilot 与 zed
	mustMkdir(t, filepath.Join(home, ".codex"))
	mustMkdir(t, filepath.Join(home, ".cursor"))
	mustMkdir(t, filepath.Join(home, ".copilot"))
	mustMkdir(t, filepath.Join(home, ".config", "zed"))
	mustMkdir(t, filepath.Join(home, ".agents", "skills"))

	// 再模拟一个自定义代理把全局目录软链到 ~/.codex/skills，验证基于真实路径的共享识别
	customLink := filepath.Join(home, ".linked-agent-skills")
	codexSkills := filepath.Join(home, ".codex", "skills")
	mustMkdir(t, codexSkills)
	if err := os.Symlink(codexSkills, customLink); err != nil {
		t.Fatalf("symlink custom agent: %v", err)
	}

	env := Env{
		HomeDir:    home,
		AppDataDir: filepath.Join(home, ".config"),
		GOOS:       "linux",
		CustomClients: []CustomSkillClientSpec{
			{ID: "my-linked", DisplayName: "My Linked", GlobalDir: customLink},
		},
	}

	report := DiscoverTargets(env, DiscoverOptions{
		ClientIDs:        []string{"codex", "cursor", "vscode", "copilot", "zed", "claude-code", "my-linked"},
		IncludeOrca:      false,
		IncludeWSL:       false,
		IncludeUniversal: true,
	})

	findShared := func(suffix string) *SharedPhysicalDir {
		for i := range report.SharedDirectories {
			if strings.HasSuffix(report.SharedDirectories[i].CanonicalPath, suffix) {
				return &report.SharedDirectories[i]
			}
		}
		return nil
	}

	agentsShared := findShared("/.agents/skills")
	if agentsShared == nil {
		t.Fatalf("expected ~/.agents/skills in SharedDirectories, got %+v", report.SharedDirectories)
	}
	for _, wantID := range []string{"codex", "cursor", "vscode", "copilot", "zed"} {
		if !slices.Contains(agentsShared.ClientIDs, wantID) {
			t.Errorf("~/.agents/skills missing client %q in %v", wantID, agentsShared.ClientIDs)
		}
	}
	if slices.Contains(agentsShared.ClientIDs, "claude-code") {
		t.Errorf("claude-code does not read ~/.agents/skills, should not appear in %v", agentsShared.ClientIDs)
	}

	copilotShared := findShared("/.copilot/skills")
	if copilotShared == nil {
		t.Fatalf("expected ~/.copilot/skills shared by vscode & copilot, got %+v", report.SharedDirectories)
	}
	if !slices.Contains(copilotShared.ClientIDs, "vscode") || !slices.Contains(copilotShared.ClientIDs, "copilot") {
		t.Errorf("unexpected copilot shared clients: %v", copilotShared.ClientIDs)
	}

	codexShared := findShared("/.codex/skills")
	if codexShared == nil {
		t.Fatalf("expected symlinked ~/.codex/skills shared by codex & my-linked, got %+v", report.SharedDirectories)
	}
	if !slices.Contains(codexShared.ClientIDs, "codex") || !slices.Contains(codexShared.ClientIDs, "my-linked") {
		t.Errorf("unexpected codex symlink shared clients: %v", codexShared.ClientIDs)
	}

	// 确认目标上的 SharedWithClients 已回填且不包含自身
	for _, tgt := range report.NativeTargets {
		if tgt.ClientID == "zed" {
			if len(tgt.SharedWithClients) == 0 || slices.Contains(tgt.SharedWithClients, "zed") {
				t.Errorf("unexpected zed SharedWithClients: %v", tgt.SharedWithClients)
			}
		}
	}
}

func TestProjectSkillScanningReadOnlyVsManagedAndNeverTouchesGitignore(t *testing.T) {
	home := t.TempDir()
	centralStore := filepath.Join(home, ".qingya", "skills", "store")
	projectRoot := filepath.Join(home, "workspace", "demo-repo")

	mustWriteFile(t, filepath.Join(projectRoot, ".gitignore"), "node_modules/\n")
	// 1. 仓库自带未托管技能
	mustWriteFile(t, filepath.Join(projectRoot, ".claude", "skills", "repo-lint", "SKILL.md"), "---\nname: repo-lint\n---\n")
	// 2. 受管副本技能（含 .agent-status-skill.json）
	mustWriteFile(t, filepath.Join(projectRoot, ".claude", "skills", "managed-copy", "SKILL.md"), "---\nname: managed-copy\n---\n")
	mustWriteFile(t, filepath.Join(projectRoot, ".claude", "skills", "managed-copy", ManagedManifestFilename),
		`{"skill_id":"managed-copy","managed_by":"qingya","deployed_sha256":"abc123"}`)
	// 3. 指向中央受管库的单技能软链
	storeSkill := filepath.Join(centralStore, "managed-link")
	mustWriteFile(t, filepath.Join(storeSkill, "SKILL.md"), "---\nname: managed-link\n---\n")
	if err := os.Symlink(storeSkill, filepath.Join(projectRoot, ".claude", "skills", "managed-link")); err != nil {
		t.Fatalf("symlink managed-link: %v", err)
	}
	// 4. Claude 内部保留目录 synced（应被跳过）
	mustWriteFile(t, filepath.Join(projectRoot, ".claude", "skills", "synced", "SKILL.md"), "should be ignored")

	env := Env{HomeDir: home, GOOS: "linux"}
	targets := DiscoverProjectTargets(env, []ProjectBinding{
		{ProjectID: "proj-1", Name: "Demo", RootPath: projectRoot, WriteEnabled: false},
	}, "claude-code")
	if len(targets) != 1 {
		t.Fatalf("expected 1 project target for claude-code, got %d", len(targets))
	}

	skills, err := ScanSkillsInRoot(targets[0], centralStore)
	if err != nil {
		t.Fatalf("ScanSkillsInRoot: %v", err)
	}
	if len(skills) != 3 {
		t.Fatalf("expected 3 skills (synced skipped), got %d: %+v", len(skills), skills)
	}

	byName := map[string]DiscoveredSkill{}
	for _, s := range skills {
		byName[s.Name] = s
	}

	repoSkill := byName["repo-lint"]
	if repoSkill.EntryKind != SkillEntryRepoUnmanaged || repoSkill.Managed || !repoSkill.ReadOnly {
		t.Errorf("repo-lint should be read-only unmanaged repo skill: %+v", repoSkill)
	}
	copySkill := byName["managed-copy"]
	if copySkill.EntryKind != SkillEntryManagedCopy || !copySkill.Managed || copySkill.ReadOnly || copySkill.Manifest == nil || copySkill.Manifest.SkillID != "managed-copy" {
		t.Errorf("managed-copy mismatch: %+v", copySkill)
	}
	linkSkill := byName["managed-link"]
	if linkSkill.EntryKind != SkillEntryManagedSymlink || !linkSkill.Managed || linkSkill.ReadOnly || !linkSkill.IsSymlink {
		t.Errorf("managed-link mismatch: %+v", linkSkill)
	}

	// 验证扫描绝不触碰 .gitignore
	giBytes, err := os.ReadFile(filepath.Join(projectRoot, ".gitignore"))
	if err != nil || string(giBytes) != "node_modules/\n" {
		t.Fatalf(".gitignore was unexpectedly modified: %q err=%v", string(giBytes), err)
	}
}

// fakeDirEntry 与 fakeFileInfo 用于在 POSIX 宿主机上确定性测试 Windows NTFS Junction（fs.ModeIrregular）路径。
type fakeFileInfo struct {
	name string
	mode fs.FileMode
}

func (f fakeFileInfo) Name() string       { return f.name }
func (f fakeFileInfo) Size() int64        { return 0 }
func (f fakeFileInfo) Mode() fs.FileMode  { return f.mode }
func (f fakeFileInfo) ModTime() time.Time { return time.Time{} }
func (f fakeFileInfo) IsDir() bool        { return f.mode.IsDir() }
func (f fakeFileInfo) Sys() any           { return nil }

type fakeDirEntry struct {
	name string
	typ  fs.FileMode
}

func (e fakeDirEntry) Name() string               { return e.name }
func (e fakeDirEntry) IsDir() bool                { return e.typ.IsDir() }
func (e fakeDirEntry) Type() fs.FileMode          { return e.typ }
func (e fakeDirEntry) Info() (fs.FileInfo, error) { return fakeFileInfo{name: e.name, mode: e.typ}, nil }

func TestScanHandlesModeIrregularWindowsNTFSJunctionAndRecursiveCursor(t *testing.T) {
	// 1. 单元测试 IsTraversableDirEntry 对 fs.ModeIrregular 的处理
	junctionEnt := fakeDirEntry{name: "win-junction-skill", typ: fs.ModeIrregular}
	isDir, isLink := IsTraversableDirEntry("/fake/skills", junctionEnt, func(p string) (fs.FileInfo, error) {
		return fakeFileInfo{name: "win-junction-skill", mode: fs.ModeDir | 0o755}, nil
	})
	if !isDir || !isLink {
		t.Fatalf("expected fs.ModeIrregular junction pointing to dir to be traversable (true, true), got (%v, %v)", isDir, isLink)
	}

	regFileEnt := fakeDirEntry{name: "README.md", typ: 0}
	if ok, _ := IsTraversableDirEntry("/fake/skills", regFileEnt, func(string) (fs.FileInfo, error) {
		t.Fatal("stat should not be called for regular files")
		return nil, nil
	}); ok {
		t.Fatal("regular file should not be traversable")
	}

	// 2. 端到端测试 ScanSkillsInRootWithFS 扫描 fs.ModeIrregular NTFS 联接技能
	rootDir := t.TempDir()
	junctionTarget := filepath.Join(t.TempDir(), "real-junction-skill")
	mustWriteFile(t, filepath.Join(junctionTarget, "SKILL.md"), "---\nname: junction-skill\n---\n")
	mustWriteFile(t, filepath.Join(rootDir, "normal-skill", "SKILL.md"), "---\nname: normal-skill\n---\n")

	junctionVirtualPath := filepath.Join(rootDir, "junction-skill")
	fakeFS := DirScannerFS{
		ReadDir: func(name string) ([]fs.DirEntry, error) {
			if name == rootDir {
				return []fs.DirEntry{
					fakeDirEntry{name: "normal-skill", typ: fs.ModeDir},
					fakeDirEntry{name: "junction-skill", typ: fs.ModeIrregular},
					fakeDirEntry{name: ".hidden", typ: fs.ModeDir},
					fakeDirEntry{name: ".system", typ: fs.ModeDir},
				}, nil
			}
			return os.ReadDir(name)
		},
		Stat: func(name string) (fs.FileInfo, error) {
			if name == junctionVirtualPath {
				return fakeFileInfo{name: "junction-skill", mode: fs.ModeDir | 0o755}, nil
			}
			if name == filepath.Join(junctionVirtualPath, SkillMarkdownFilename) {
				return fakeFileInfo{name: SkillMarkdownFilename, mode: 0o644}, nil
			}
			return os.Stat(name)
		},
		Readlink: func(name string) (string, error) {
			if name == junctionVirtualPath {
				return junctionTarget, nil
			}
			return os.Readlink(name)
		},
	}

	skills, err := ScanSkillsInRootWithFS(SkillTargetRoot{
		ClientID:     "dsh",
		Path:         rootDir,
		Scope:        ScopeGlobal,
		Origin:       OriginNative,
		MaxScanDepth: 1,
	}, filepath.Dir(junctionTarget), fakeFS)
	if err != nil {
		t.Fatalf("ScanSkillsInRootWithFS: %v", err)
	}
	if len(skills) != 2 {
		t.Fatalf("expected 2 skills (normal + junction, skipping .hidden & .system), got %d: %+v", len(skills), skills)
	}
	var foundJunction bool
	for _, s := range skills {
		if s.Name == "junction-skill" {
			foundJunction = true
			if !s.IsJunction || s.IsSymlink || !s.Managed || s.EntryKind != SkillEntryManagedSymlink {
				t.Errorf("unexpected junction skill classification: %+v", s)
			}
		}
	}
	if !foundJunction {
		t.Fatalf("junction-skill not discovered: %+v", skills)
	}

	// 3. 测试 Cursor 递归分类目录扫描与符号链接环保护
	cursorRoot := t.TempDir()
	mustWriteFile(t, filepath.Join(cursorRoot, "frontend", "react-helper", "SKILL.md"), "---\nname: react-helper\n---\n")
	mustWriteFile(t, filepath.Join(cursorRoot, "frontend", "react-helper", "scripts", "SKILL.md"), "must not descend into skill scripts")
	if runtime.GOOS != "windows" {
		_ = os.Symlink(cursorRoot, filepath.Join(cursorRoot, "frontend", "loop-back"))
	}

	cursorSkills, err := ScanSkillsInRoot(SkillTargetRoot{
		ClientID:     "cursor",
		Path:         cursorRoot,
		Scope:        ScopeGlobal,
		Origin:       OriginNative,
		MaxScanDepth: DefaultMaxRecursiveDepth,
	}, "")
	if err != nil {
		t.Fatalf("cursor ScanSkillsInRoot: %v", err)
	}
	if len(cursorSkills) != 1 || cursorSkills[0].Name != "frontend/react-helper" {
		t.Fatalf("expected single nested skill frontend/react-helper, got %+v", cursorSkills)
	}
}
