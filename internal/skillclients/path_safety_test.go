package skillclients

import (
	"errors"
	"os"
	"path/filepath"
	"sync"
	"sync/atomic"
	"testing"
	"time"
)

func TestValidateTargetRootAndWhitelistSecurity(t *testing.T) {
	home := t.TempDir()
	projRoot := filepath.Join(home, "repos", "app")
	mustMkdir(t, projRoot)
	customDir := filepath.Join(home, "my-skills")
	mustMkdir(t, customDir)

	env := Env{
		HomeDir:    home,
		AppDataDir: filepath.Join(home, ".config"),
		GOOS:       "linux",
		CustomClients: []CustomSkillClientSpec{
			{ID: "my-custom", DisplayName: "My Custom", GlobalDir: customDir},
		},
		WSLHomes: []WSLHome{
			{HomeDir: `\\wsl.localhost\Ubuntu\home\alice`},
		},
	}

	readOnlyProj := ProjectBinding{ProjectID: "p1", RootPath: projRoot, WriteEnabled: false}
	writableProj := ProjectBinding{ProjectID: "p1", RootPath: projRoot, WriteEnabled: true}

	// 1. 允许白名单内默认主路径、Trae CN、自定义代理与 WSL 目标
	if tgt, err := ValidateTargetRoot(env, "claude-code", "", true); err != nil || tgt.Path != filepath.Join(home, ".claude", "skills") {
		t.Fatalf("default claude-code target failed: %+v err=%v", tgt, err)
	}
	if tgt, err := ValidateTargetRoot(env, "trae", filepath.Join(home, ".trae-cn", "skills"), true); err != nil || tgt.Label != "Trae CN" {
		t.Fatalf("trae-cn target failed: %+v err=%v", tgt, err)
	}
	if tgt, err := ValidateTargetRoot(env, "my-custom", customDir, true); err != nil || tgt.Origin != OriginCustom {
		t.Fatalf("custom target failed: %+v err=%v", tgt, err)
	}
	if tgt, err := ValidateTargetRoot(env, "claude-code", `\\wsl.localhost\Ubuntu\home\alice\.claude\skills`, true); err != nil || !tgt.CrossBoundary || tgt.EffectiveMode != DeployModeCopy {
		t.Fatalf("WSL target failed: %+v err=%v", tgt, err)
	}

	// 2. 项目级写入权限守卫：WriteEnabled=false 允许只读，拒绝写入；WriteEnabled=true 允许写入
	projSkillsDir := filepath.Join(projRoot, ".claude", "skills")
	if _, err := ValidateTargetRoot(env, "claude-code", projSkillsDir, false, readOnlyProj); err != nil {
		t.Fatalf("read-only project validation should succeed: %v", err)
	}
	if _, err := ValidateTargetRoot(env, "claude-code", projSkillsDir, true, readOnlyProj); !errors.Is(err, ErrProjectWriteDisabled) {
		t.Fatalf("expected ErrProjectWriteDisabled, got %v", err)
	}
	if _, err := ValidateTargetRoot(env, "claude-code", projSkillsDir, true, writableProj); err != nil {
		t.Fatalf("writable project validation should succeed: %v", err)
	}

	// 3. 拒绝空字节、.. 穿越、非白名单路径与跨代理混用
	badRoots := []struct {
		client string
		path   string
		want   error
	}{
		{"claude-code", filepath.Join(home, ".claude", "skills") + "/../evil", ErrPathTraversal},
		{"claude-code", filepath.Join(home, ".claude", "skills") + `\..\evil`, ErrPathTraversal},
		{"claude-code", filepath.Join(home, ".claude", "skills") + "\x00evil", ErrPathTraversal},
		{"claude-code", "/etc/passwd", ErrPathNotWhitelisted},
		{"claude-code", filepath.Join(home, ".cursor", "skills"), ErrPathNotWhitelisted},
		{"unknown-agent", filepath.Join(home, ".claude", "skills"), ErrPathNotWhitelisted},
	}
	for _, bc := range badRoots {
		if _, err := ValidateTargetRoot(env, bc.client, bc.path, true); !errors.Is(err, bc.want) {
			t.Errorf("ValidateTargetRoot(%q, %q) err = %v, want %v", bc.client, bc.path, err, bc.want)
		}
	}
}

func TestResolveWhitelistedSkillPathRejectsTraversalReservedAndDepth(t *testing.T) {
	home := t.TempDir()
	env := Env{HomeDir: home, GOOS: "linux"}

	// 合法单层技能
	if _, p, err := ResolveWhitelistedSkillPath(env, "claude-code", "", "code-review", true); err != nil || p != filepath.Join(home, ".claude", "skills", "code-review") {
		t.Fatalf("expected valid claude skill path, got %q err=%v", p, err)
	}
	// Cursor 允许分类递归子目录
	if _, p, err := ResolveWhitelistedSkillPath(env, "cursor", "", "frontend/react-helper", true); err != nil || p != filepath.Join(home, ".cursor", "skills", "frontend", "react-helper") {
		t.Fatalf("expected valid nested cursor skill path, got %q err=%v", p, err)
	}

	badSkillNames := []struct {
		client string
		skill  string
		want   error
	}{
		{"claude-code", "", ErrInvalidPath},
		{"claude-code", "../escape", ErrPathTraversal},
		{"claude-code", "a/../../escape", ErrPathTraversal},
		{"claude-code", "good\x00bad", ErrPathTraversal},
		{"claude-code", "/etc/passwd", ErrInvalidPath},
		{"claude-code", `C:\Windows\System32`, ErrInvalidPath},
		{"claude-code", "synced", ErrReservedSkillName},
		{"claude-code", "SYNCED", ErrReservedSkillName},
		{"claude-code", ".hidden", ErrReservedSkillName},
		{"dsh", ".system", ErrReservedSkillName},
		{"claude-code", "nested/too-deep", ErrInvalidPath},
		{"cursor", "a/b/c/d/e-too-deep", ErrInvalidPath},
	}
	for _, tc := range badSkillNames {
		if _, _, err := ResolveWhitelistedSkillPath(env, tc.client, "", tc.skill, true); !errors.Is(err, tc.want) {
			t.Errorf("ResolveWhitelistedSkillPath(%q, %q) err = %v, want %v", tc.client, tc.skill, err, tc.want)
		}
	}

	// 中间分类父目录若被符号链接劫持到白名单根之外，必须被 EvalSymlinks 拦截
	outside := t.TempDir()
	cursorSkillsRoot := filepath.Join(home, ".cursor", "skills")
	mustMkdir(t, cursorSkillsRoot)
	if err := os.Symlink(outside, filepath.Join(cursorSkillsRoot, "evil-cat")); err != nil {
		t.Fatalf("symlink evil-cat: %v", err)
	}
	if _, _, err := ResolveWhitelistedSkillPath(env, "cursor", cursorSkillsRoot, "evil-cat/my-skill", true); !errors.Is(err, ErrSymlinkEscape) {
		t.Fatalf("expected ErrSymlinkEscape for escaped parent symlink, got %v", err)
	}
}

func TestValidateContainedPathBlocksSymlinkEscapeAndLoops(t *testing.T) {
	root := t.TempDir()
	outside := t.TempDir()
	mustWriteFile(t, filepath.Join(outside, "secret.txt"), "top-secret")

	// 1. 指向外部已存在文件的软链
	escapeLink := filepath.Join(root, "escape-link")
	if err := os.Symlink(filepath.Join(outside, "secret.txt"), escapeLink); err != nil {
		t.Fatal(err)
	}
	if _, err := ValidateContainedPath(root, escapeLink); !errors.Is(err, ErrSymlinkEscape) {
		t.Fatalf("expected ErrSymlinkEscape for outside symlink, got %v", err)
	}

	// 2. 指向外部不存在路径的悬空软链
	danglingEscape := filepath.Join(root, "dangling-escape")
	if err := os.Symlink(filepath.Join(outside, "future-file"), danglingEscape); err != nil {
		t.Fatal(err)
	}
	if _, err := ValidateContainedPath(root, danglingEscape); !errors.Is(err, ErrSymlinkEscape) {
		t.Fatalf("expected ErrSymlinkEscape for dangling outside symlink, got %v", err)
	}

	// 2b. 悬空软链通过逃逸的中间目录软链指向外部不存在路径（root/dirlink -> outside, root/dangling -> dirlink/missing）
	escapeDirLink := filepath.Join(root, "dirlink")
	if err := os.Symlink(outside, escapeDirLink); err != nil {
		t.Fatal(err)
	}
	danglingViaDirLink := filepath.Join(root, "dangling-via-dirlink")
	if err := os.Symlink(filepath.Join("dirlink", "missing"), danglingViaDirLink); err != nil {
		t.Fatal(err)
	}
	if _, err := ValidateContainedPath(root, danglingViaDirLink); !errors.Is(err, ErrSymlinkEscape) {
		t.Fatalf("expected ErrSymlinkEscape for dangling symlink through escaping dirlink, got %v", err)
	}

	nestedDangling := filepath.Join(root, "sub", "deep-dangling")
	mustMkdir(t, filepath.Dir(nestedDangling))
	if err := os.Symlink(filepath.Join("..", "dirlink", "missing", "deep"), nestedDangling); err != nil {
		t.Fatal(err)
	}
	if _, err := ValidateContainedPath(root, nestedDangling); !errors.Is(err, ErrSymlinkEscape) {
		t.Fatalf("expected ErrSymlinkEscape for nested dangling symlink through escaping dirlink, got %v", err)
	}

	// 3. 符号链接环
	loopA := filepath.Join(root, "loopA")
	loopB := filepath.Join(root, "loopB")
	if err := os.Symlink(loopB, loopA); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink(loopA, loopB); err != nil {
		t.Fatal(err)
	}
	if _, err := ValidateContainedPath(root, loopA); !errors.Is(err, ErrSymlinkLoop) {
		t.Fatalf("expected ErrSymlinkLoop, got %v", err)
	}

	// 4. 合法内部路径（尚不存在，含经由符号链接别名的根目录，模拟 macOS /var -> /private/var）
	if _, err := ValidateContainedPath(root, filepath.Join(root, "sub", "ok.txt")); err != nil {
		t.Fatalf("expected valid contained path, got %v", err)
	}
	rootAlias := filepath.Join(t.TempDir(), "root-alias")
	if err := os.Symlink(root, rootAlias); err != nil {
		t.Fatal(err)
	}
	if _, err := ValidateContainedPath(rootAlias, filepath.Join(rootAlias, "sub", "future.txt")); err != nil {
		t.Fatalf("expected valid path under symlinked root alias, got %v", err)
	}
}

func TestAcquirePathLockSerializesSymlinkAliasesAndCleansUp(t *testing.T) {
	base := t.TempDir()
	realDir := filepath.Join(base, "real-skill")
	aliasLink := filepath.Join(base, "alias-skill")
	mustMkdir(t, realDir)
	if err := os.Symlink(realDir, aliasLink); err != nil {
		t.Fatal(err)
	}

	var active int32
	var maxConcurrent int32
	var wg sync.WaitGroup
	paths := []string{realDir, aliasLink, realDir, aliasLink}
	for _, p := range paths {
		wg.Add(1)
		go func(target string) {
			defer wg.Done()
			unlock := AcquirePathLock(target, "linux")
			defer unlock()
			cur := atomic.AddInt32(&active, 1)
			for {
				prev := atomic.LoadInt32(&maxConcurrent)
				if cur <= prev || atomic.CompareAndSwapInt32(&maxConcurrent, prev, cur) {
					break
				}
			}
			time.Sleep(15 * time.Millisecond)
			atomic.AddInt32(&active, -1)
		}(p)
	}
	wg.Wait()

	if maxConcurrent != 1 {
		t.Fatalf("expected mutual exclusion across symlink aliases (maxConcurrent=1), got %d", maxConcurrent)
	}

	// 确认锁引用计数释放后不会泄漏 map 条目
	key := pathLockKey(realDir, "linux")
	pathLocksMu.Lock()
	_, leaked := pathLocks[key]
	pathLocksMu.Unlock()
	if leaked {
		t.Fatalf("path lock entry leaked for key %q", key)
	}
}
