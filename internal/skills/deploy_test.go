package skills

import (
	"errors"
	"os"
	"path/filepath"
	"testing"

	"github.com/ynlea/agent-status/pkg/apitypes"
)

func createTestCentralSkill(t *testing.T, root, slug, content string) string {
	t.Helper()
	dir := filepath.Join(root, slug)
	if err := os.MkdirAll(filepath.Join(dir, "scripts"), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(dir, "SKILL.md"), []byte(content), 0o644); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(dir, "scripts", "check.sh"), []byte("#!/bin/sh\necho ok\n"), 0o755); err != nil {
		t.Fatal(err)
	}
	return dir
}

func TestDeployMergeProjectionTrackedCopyAndFailClosed(t *testing.T) {
	centralRoot := t.TempDir()
	agentSkillsDir := filepath.Join(t.TempDir(), ".claude", "skills")
	centralSkill := createTestCentralSkill(t, centralRoot, "code-review", "---\nname: code-review\ndescription: v1\n---\n# V1\n")

	// 预先放一个未托管技能与同目录私有目录，验证 merge 投影绝不破坏父目录或兄弟目录。
	unmanagedDir := filepath.Join(agentSkillsDir, "my-custom-skill")
	if err := os.MkdirAll(unmanagedDir, 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(unmanagedDir, "SKILL.md"), []byte("user local skill"), 0o644); err != nil {
		t.Fatal(err)
	}

	ledger := NewOwnershipLedger()

	// 1. 受管副本部署（Absent -> ManagedClean）
	res, err := ApplyDeploy(DeployRequest{
		SkillID:         "code-review",
		SkillSlug:       "code-review",
		ClientID:        "antigravity",
		SkillsParentDir: agentSkillsDir,
		CentralSkillDir: centralSkill,
		DeployMode:      apitypes.SkillDeployModeCopy,
	}, ledger)
	if err != nil {
		t.Fatalf("ApplyDeploy copy failed: %v", err)
	}
	if !res.Applied || res.Action != apitypes.SkillApplyActionCreate || res.ResultState != TargetStateManagedClean || res.EffectiveMode != apitypes.SkillDeployModeCopy {
		t.Fatalf("unexpected deploy result: %+v", res)
	}

	// 验证父目录是真实目录（绝不是软链），兄弟未托管目录完好无损。
	parentInfo, err := os.Lstat(agentSkillsDir)
	if err != nil || parentInfo.Mode()&os.ModeSymlink != 0 || !parentInfo.IsDir() {
		t.Fatalf("skills parent dir must remain a real directory: info=%v err=%v", parentInfo, err)
	}
	if _, err := os.Stat(filepath.Join(unmanagedDir, "SKILL.md")); err != nil {
		t.Fatalf("sibling unmanaged skill must remain intact: %v", err)
	}

	// 验证 .agent-status-skill.json 清单校验通过
	manifest, treeHash, clean, err := VerifyTrackedCopy(res.TargetPath)
	if err != nil || !clean || manifest == nil || treeHash != res.CentralTreeSHA256 {
		t.Fatalf("VerifyTrackedCopy failed: manifest=%+v hash=%s clean=%v err=%v", manifest, treeHash, clean, err)
	}

	// 2. 再次部署应为 Noop
	resNoop, err := ApplyDeploy(DeployRequest{
		SkillID:         "code-review",
		SkillSlug:       "code-review",
		ClientID:        "antigravity",
		SkillsParentDir: agentSkillsDir,
		CentralSkillDir: centralSkill,
		DeployMode:      apitypes.SkillDeployModeCopy,
	}, ledger)
	if err != nil || resNoop.Action != apitypes.SkillApplyActionNoop || resNoop.Applied {
		t.Fatalf("expected noop on second deploy, got res=%+v err=%v", resNoop, err)
	}

	// 3. 中央库升级至 v2，干净受管副本自动安全更新
	if err := os.WriteFile(filepath.Join(centralSkill, "SKILL.md"), []byte("---\nname: code-review\ndescription: v2\n---\n# V2\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	resUpd, err := ApplyDeploy(DeployRequest{
		SkillID:         "code-review",
		SkillSlug:       "code-review",
		ClientID:        "antigravity",
		SkillsParentDir: agentSkillsDir,
		CentralSkillDir: centralSkill,
		DeployMode:      apitypes.SkillDeployModeCopy,
	}, ledger)
	if err != nil || !resUpd.Applied || resUpd.Action != apitypes.SkillApplyActionUpdate {
		t.Fatalf("expected clean update, got res=%+v err=%v", resUpd, err)
	}

	// 4. 模拟本地脏改（例如用户手工改写或 Cline 写入 disabled: true），Fail-Closed 必须拦截覆盖与删除！
	dirtyContent := "---\nname: code-review\ndescription: local edit\ndisabled: true\n---\n# Local Edit\n"
	if err := os.WriteFile(filepath.Join(res.TargetPath, "SKILL.md"), []byte(dirtyContent), 0o644); err != nil {
		t.Fatal(err)
	}

	if err := os.WriteFile(filepath.Join(centralSkill, "SKILL.md"), []byte("---\nname: code-review\ndescription: v3\n---\n# V3\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	resDirty, err := ApplyDeploy(DeployRequest{
		SkillID:         "code-review",
		SkillSlug:       "code-review",
		ClientID:        "antigravity",
		SkillsParentDir: agentSkillsDir,
		CentralSkillDir: centralSkill,
		DeployMode:      apitypes.SkillDeployModeCopy,
	}, ledger)
	if err != nil {
		t.Fatalf("ApplyDeploy dirty returned unexpected error: %v", err)
	}
	if resDirty.Applied || resDirty.Action != apitypes.SkillApplyActionConflict || resDirty.Conflict == nil || resDirty.Conflict.Kind != apitypes.SkillConflictKindManagedDirty {
		t.Fatalf("expected fail-closed managed_dirty conflict, got %+v", resDirty)
	}
	gotLocal, _ := os.ReadFile(filepath.Join(res.TargetPath, "SKILL.md"))
	if string(gotLocal) != dirtyContent {
		t.Fatalf("dirty local file must NOT be overwritten")
	}

	// 同样拦截移除脏改副本
	remDirty, err := ApplyRemove(RemoveRequest{
		SkillID:         "code-review",
		SkillSlug:       "code-review",
		ClientID:        "antigravity",
		SkillsParentDir: agentSkillsDir,
		CentralSkillDir: centralSkill,
	}, ledger)
	if err != nil || remDirty.RemovedFromFS || remDirty.Action != apitypes.SkillApplyActionConflict {
		t.Fatalf("expected fail-closed remove conflict on dirty copy, got res=%+v err=%v", remDirty, err)
	}

	// 5. 同名未托管目录 -> Fail-Closed 拦截（绝不静默覆盖）
	unmanagedCentral := createTestCentralSkill(t, centralRoot, "my-custom-skill", "---\nname: my-custom-skill\ndescription: hub\n---\n")
	resExt, err := ApplyDeploy(DeployRequest{
		SkillID:         "my-custom-skill",
		SkillSlug:       "my-custom-skill",
		ClientID:        "antigravity",
		SkillsParentDir: agentSkillsDir,
		CentralSkillDir: unmanagedCentral,
		DeployMode:      apitypes.SkillDeployModeCopy,
	}, ledger)
	if err != nil || resExt.Applied || resExt.Action != apitypes.SkillApplyActionConflict || resExt.Conflict == nil || resExt.Conflict.Kind != apitypes.SkillConflictKindUnmanagedExternal {
		t.Fatalf("expected unmanaged_external conflict, got res=%+v err=%v", resExt, err)
	}
}

func TestSharedPhysicalDirectoryRefcountArbitration(t *testing.T) {
	centralRoot := t.TempDir()
	sharedAgentsDir := filepath.Join(t.TempDir(), ".agents", "skills")
	centralSkill := createTestCentralSkill(t, centralRoot, "shared-skill", "---\nname: shared-skill\ndescription: shared\n---\n")

	ledger := NewOwnershipLedger()

	// Codex 与 Zed 共享同一物理目录 ~/.agents/skills
	r1, err := ApplyDeploy(DeployRequest{
		SkillID:         "shared-skill",
		SkillSlug:       "shared-skill",
		ClientID:        "codex",
		SkillsParentDir: sharedAgentsDir,
		CentralSkillDir: centralSkill,
		DeployMode:      apitypes.SkillDeployModeAuto,
	}, ledger)
	if err != nil || !r1.Applied || r1.SharedRefCount != 1 {
		t.Fatalf("codex deploy failed: res=%+v err=%v", r1, err)
	}

	r2, err := ApplyDeploy(DeployRequest{
		SkillID:         "shared-skill",
		SkillSlug:       "shared-skill",
		ClientID:        "zed",
		SkillsParentDir: sharedAgentsDir,
		CentralSkillDir: centralSkill,
		DeployMode:      apitypes.SkillDeployModeAuto,
	}, ledger)
	if err != nil || r2.Action != apitypes.SkillApplyActionNoop || r2.SharedRefCount != 2 {
		t.Fatalf("zed shared deploy expected noop + refcount=2: res=%+v err=%v", r2, err)
	}

	// 验证账本持久化往返
	ledgerPath := filepath.Join(t.TempDir(), "ownership.json")
	if err := SaveOwnershipLedger(ledgerPath, ledger); err != nil {
		t.Fatal(err)
	}
	reloaded, err := LoadOwnershipLedger(ledgerPath)
	if err != nil || reloaded.ActiveRefCount(r1.CanonicalKey) != 2 {
		t.Fatalf("reloaded ledger refcount mismatch: err=%v count=%d", err, reloaded.ActiveRefCount(r1.CanonicalKey))
	}

	// 关闭 Codex 的技能 -> 仍有 Zed 引用，状态应为 SharedByOtherAgent，绝不删除磁盘对象！
	rem1, err := ApplyRemove(RemoveRequest{
		SkillID:         "shared-skill",
		SkillSlug:       "shared-skill",
		ClientID:        "codex",
		SkillsParentDir: sharedAgentsDir,
		CentralSkillDir: centralSkill,
	}, reloaded)
	if err != nil || rem1.RemovedFromFS || rem1.PreviousState != TargetStateSharedByOtherAgent || rem1.Action != apitypes.SkillApplyActionDecrementRef || rem1.SharedRefCount != 1 {
		t.Fatalf("expected shared_by_other_agent decrement_ref, got res=%+v err=%v", rem1, err)
	}
	if _, err := os.Lstat(r1.TargetPath); err != nil {
		t.Fatalf("shared physical target must still exist while zed references it: %v", err)
	}

	// 再关闭 Zed 的技能 -> 引用计数归零，磁盘对象被安全移除！
	rem2, err := ApplyRemove(RemoveRequest{
		SkillID:         "shared-skill",
		SkillSlug:       "shared-skill",
		ClientID:        "zed",
		SkillsParentDir: sharedAgentsDir,
		CentralSkillDir: centralSkill,
	}, reloaded)
	if err != nil || !rem2.RemovedFromFS || rem2.Action != apitypes.SkillApplyActionRemove || rem2.SharedRefCount != 0 {
		t.Fatalf("expected physical removal when refcount hits zero, got res=%+v err=%v", rem2, err)
	}
	if _, err := os.Lstat(r1.TargetPath); !os.IsNotExist(err) {
		t.Fatalf("expected target removed after final ref released, err=%v", err)
	}
}

func TestResolveConflictThreeWays(t *testing.T) {
	// 1. keep_local：保留本地修改文件并解除托管
	t.Run("keep_local", func(t *testing.T) {
		centralRoot := t.TempDir()
		parentDir := filepath.Join(t.TempDir(), "skills")
		central := createTestCentralSkill(t, centralRoot, "alpha", "---\nname: alpha\ndescription: hub\n---\n")
		ledger := NewOwnershipLedger()

		dep, err := ApplyDeploy(DeployRequest{
			SkillID: "alpha", SkillSlug: "alpha", ClientID: "cursor",
			SkillsParentDir: parentDir, CentralSkillDir: central, DeployMode: apitypes.SkillDeployModeCopy,
		}, ledger)
		if err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(filepath.Join(dep.TargetPath, "SKILL.md"), []byte("my local draft"), 0o644); err != nil {
			t.Fatal(err)
		}

		out, err := ResolveConflict(ResolveConflictRequest{
			Action:          apitypes.SkillConflictActionKeepLocal,
			SkillID:         "alpha",
			SkillSlug:       "alpha",
			ClientID:        "cursor",
			SkillsParentDir: parentDir,
			CentralSkillDir: central,
		}, ledger)
		if err != nil || out.ResultState != TargetStateUnmanagedExternal {
			t.Fatalf("keep_local failed: out=%+v err=%v", out, err)
		}
		got, _ := os.ReadFile(filepath.Join(dep.TargetPath, "SKILL.md"))
		if string(got) != "my local draft" {
			t.Fatalf("keep_local altered user content: %q", string(got))
		}
		if ledger.ActiveRefCount(dep.CanonicalKey) != 0 {
			t.Fatalf("expected ledger ref detached after keep_local")
		}
	})

	// 2. adopt_to_hub：将本地修改回写中心库并收敛为 ManagedClean
	t.Run("adopt_to_hub", func(t *testing.T) {
		centralRoot := t.TempDir()
		parentDir := filepath.Join(t.TempDir(), "skills")
		central := createTestCentralSkill(t, centralRoot, "beta", "---\nname: beta\ndescription: old\n---\n")
		ledger := NewOwnershipLedger()

		dep, err := ApplyDeploy(DeployRequest{
			SkillID: "beta", SkillSlug: "beta", ClientID: "cline",
			SkillsParentDir: parentDir, CentralSkillDir: central, DeployMode: apitypes.SkillDeployModeCopy,
		}, ledger)
		if err != nil {
			t.Fatal(err)
		}
		improved := "---\nname: beta\ndescription: improved locally\n---\n# Better\n"
		if err := os.WriteFile(filepath.Join(dep.TargetPath, "SKILL.md"), []byte(improved), 0o644); err != nil {
			t.Fatal(err)
		}

		out, err := ResolveConflict(ResolveConflictRequest{
			Action:          apitypes.SkillConflictActionAdoptToHub,
			SkillID:         "beta",
			SkillSlug:       "beta",
			ClientID:        "cline",
			SkillsParentDir: parentDir,
			CentralSkillDir: central,
		}, ledger)
		if err != nil || out.ResultState != TargetStateManagedClean || out.AdoptedTreeSHA256 == "" || out.Audit == nil {
			t.Fatalf("adopt_to_hub failed: out=%+v err=%v", out, err)
		}
		centralContent, _ := os.ReadFile(filepath.Join(central, "SKILL.md"))
		if string(centralContent) != improved {
			t.Fatalf("expected central store updated with local content, got %q", string(centralContent))
		}
		insp, err := InspectTarget(dep.TargetPath, central, ledger, "cline")
		if err != nil || insp.State != TargetStateManagedClean {
			t.Fatalf("expected target back to ManagedClean after adopt, got insp=%+v err=%v", insp, err)
		}
	})

	// 3. snapshot_and_overwrite：无快照拒绝覆盖，有快照先完整备份再以中心库覆盖
	t.Run("snapshot_and_overwrite", func(t *testing.T) {
		centralRoot := t.TempDir()
		parentDir := filepath.Join(t.TempDir(), "skills")
		snapRoot := t.TempDir()
		central := createTestCentralSkill(t, centralRoot, "gamma", "---\nname: gamma\ndescription: hub-truth\n---\n")
		ledger := NewOwnershipLedger()

		// 构造一个同名未托管本地目录
		target := filepath.Join(parentDir, "gamma")
		if err := os.MkdirAll(target, 0o755); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(filepath.Join(target, "SKILL.md"), []byte("precious local content"), 0o644); err != nil {
			t.Fatal(err)
		}

		// 未提供快照机制时硬拦截（Fail-Closed）
		_, err := ResolveConflict(ResolveConflictRequest{
			Action:          apitypes.SkillConflictActionSnapshotAndOverwrite,
			SkillID:         "gamma",
			SkillSlug:       "gamma",
			ClientID:        "claude-code",
			SkillsParentDir: parentDir,
			CentralSkillDir: central,
			DeployMode:      apitypes.SkillDeployModeCopy,
		}, ledger)
		if !errors.Is(err, ErrSnapshotRequired) {
			t.Fatalf("expected ErrSnapshotRequired without snapshot dir/func, got %v", err)
		}

		// 提供 SnapshotDir 后先备份再覆盖
		out, err := ResolveConflict(ResolveConflictRequest{
			Action:          apitypes.SkillConflictActionSnapshotAndOverwrite,
			SkillID:         "gamma",
			SkillSlug:       "gamma",
			ClientID:        "claude-code",
			SkillsParentDir: parentDir,
			CentralSkillDir: central,
			DeployMode:      apitypes.SkillDeployModeCopy,
			SnapshotDir:     snapRoot,
		}, ledger)
		if err != nil || out.SnapshotID == "" || out.ResultState != TargetStateManagedClean {
			t.Fatalf("snapshot_and_overwrite failed: out=%+v err=%v", out, err)
		}
		// 校验快照中完整保存了覆盖前的本地内容
		snapSaved, err := os.ReadFile(filepath.Join(snapRoot, out.SnapshotID, "SKILL.md"))
		if err != nil || string(snapSaved) != "precious local content" {
			t.Fatalf("expected snapshot backup to contain original local content, got %q err=%v", string(snapSaved), err)
		}
		// 校验目标已被中心库内容覆盖
		nowContent, _ := os.ReadFile(filepath.Join(target, "SKILL.md"))
		if string(nowContent) != "---\nname: gamma\ndescription: hub-truth\n---\n" {
			t.Fatalf("expected target overwritten with central content, got %q", string(nowContent))
		}
	})
}

func TestSymlinkDeployExternalSymlinkProtectionAndSafeRemoval(t *testing.T) {
	centralRoot := t.TempDir()
	agentDir := filepath.Join(t.TempDir(), ".claude", "skills")
	centralSkill := createTestCentralSkill(t, centralRoot, "link-skill", "---\nname: link-skill\ndescription: symlinked\n---\n")
	ledger := NewOwnershipLedger()

	// 1. 软链模式部署
	res, err := ApplyDeploy(DeployRequest{
		SkillID:         "link-skill",
		SkillSlug:       "link-skill",
		ClientID:        "claude-code",
		SkillsParentDir: agentDir,
		CentralSkillDir: centralSkill,
		DeployMode:      apitypes.SkillDeployModeSymlink,
	}, ledger)
	if err != nil {
		t.Fatalf("symlink deploy failed: %v", err)
	}
	if !res.Applied || res.EffectiveMode != apitypes.SkillDeployModeSymlink {
		t.Fatalf("unexpected symlink deploy result: %+v", res)
	}
	linfo, err := os.Lstat(res.TargetPath)
	if err != nil || linfo.Mode()&os.ModeSymlink == 0 {
		t.Fatalf("expected target to be a symlink: info=%v err=%v", linfo, err)
	}

	// 2. 移除软链时绝不删除中央库本体
	rem, err := ApplyRemove(RemoveRequest{
		SkillID:         "link-skill",
		SkillSlug:       "link-skill",
		ClientID:        "claude-code",
		SkillsParentDir: agentDir,
		CentralSkillDir: centralSkill,
	}, ledger)
	if err != nil || !rem.RemovedFromFS {
		t.Fatalf("symlink remove failed: rem=%+v err=%v", rem, err)
	}
	if _, err := os.Stat(filepath.Join(centralSkill, "SKILL.md")); err != nil {
		t.Fatalf("central skill must remain intact after removing symlink: %v", err)
	}

	// 3. 指向外部目录的符号链接必须被识别为 UnmanagedExternal 并拦截覆盖与删除
	externalDir := t.TempDir()
	_ = os.WriteFile(filepath.Join(externalDir, "SKILL.md"), []byte("external"), 0o644)
	extLinkPath := filepath.Join(agentDir, "link-skill")
	if err := os.Symlink(externalDir, extLinkPath); err != nil {
		t.Fatal(err)
	}
	insp, err := InspectTarget(extLinkPath, centralSkill, ledger, "claude-code")
	if err != nil || insp.State != TargetStateUnmanagedExternal {
		t.Fatalf("expected external symlink to be UnmanagedExternal, got insp=%+v err=%v", insp, err)
	}
	blocked, err := ApplyDeploy(DeployRequest{
		SkillID:         "link-skill",
		SkillSlug:       "link-skill",
		ClientID:        "claude-code",
		SkillsParentDir: agentDir,
		CentralSkillDir: centralSkill,
		DeployMode:      apitypes.SkillDeployModeSymlink,
	}, ledger)
	if err != nil || blocked.Applied || blocked.Action != apitypes.SkillApplyActionConflict {
		t.Fatalf("expected external symlink overwrite blocked, got %+v err=%v", blocked, err)
	}
}

func TestCopySkillTreeStopsInternalSymlinkCycle(t *testing.T) {
	src := t.TempDir()
	if err := os.MkdirAll(filepath.Join(src, "sub"), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(src, "SKILL.md"), []byte("---\nname: cyclic\ndescription: loop test\n---\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(src, "sub", "note.txt"), []byte("hello"), 0o644); err != nil {
		t.Fatal(err)
	}
	// 构造指向父目录的内部符号链接环 sub/loop -> ..
	if err := os.Symlink("..", filepath.Join(src, "sub", "loop")); err != nil {
		t.Skipf("symlink unavailable: %v", err)
	}

	agentDir := filepath.Join(t.TempDir(), "skills")
	ledger := NewOwnershipLedger()
	res, err := ApplyDeploy(DeployRequest{
		SkillID:         "cyclic",
		SkillSlug:       "cyclic",
		ClientID:        "antigravity",
		SkillsParentDir: agentDir,
		CentralSkillDir: src,
		DeployMode:      apitypes.SkillDeployModeCopy,
	}, ledger)
	if err != nil {
		t.Fatalf("ApplyDeploy should terminate safely on internal symlink cycle, got err: %v", err)
	}
	if !res.Applied || res.ResultState != TargetStateManagedClean {
		t.Fatalf("unexpected deploy result with internal symlink cycle: %+v", res)
	}
	if _, err := os.Stat(filepath.Join(res.TargetPath, "sub", "note.txt")); err != nil {
		t.Fatalf("expected normal nested file copied: %v", err)
	}
	if _, err := os.Lstat(filepath.Join(res.TargetPath, "sub", "loop", "sub", "loop")); !os.IsNotExist(err) {
		t.Fatalf("expected symlink cycle not to recurse infinitely")
	}
}

func TestResolveConflictAdoptToHubExternalSymlinkConverges(t *testing.T) {
	t.Run("repoint_symlink", func(t *testing.T) {
		outside := t.TempDir()
		extSrc := createTestCentralSkill(t, outside, "ext-src", "---\nname: ext-skill\ndescription: from external\n---\n# Ext\n")
		centralDir := filepath.Join(t.TempDir(), "store", "ext-skill")
		agentDir := filepath.Join(t.TempDir(), ".claude", "skills")
		if err := os.MkdirAll(agentDir, 0o755); err != nil {
			t.Fatal(err)
		}
		targetPath := filepath.Join(agentDir, "ext-skill")
		if err := os.Symlink(extSrc, targetPath); err != nil {
			t.Skipf("symlink unavailable: %v", err)
		}

		ledger := NewOwnershipLedger()
		out, err := ResolveConflict(ResolveConflictRequest{
			Action:          apitypes.SkillConflictActionAdoptToHub,
			SkillID:         "ext-skill",
			SkillSlug:       "ext-skill",
			ClientID:        "claude-code",
			SkillsParentDir: agentDir,
			CentralSkillDir: centralDir,
			DeployMode:      apitypes.SkillDeployModeSymlink,
		}, ledger)
		if err != nil || out.ResultState != TargetStateManagedClean {
			t.Fatalf("adopt_to_hub on external symlink failed: out=%+v err=%v", out, err)
		}

		// 立即再次检查与规划，必须稳定收敛为 ManagedClean + Noop！
		insp, err := InspectTarget(targetPath, centralDir, ledger, "claude-code")
		if err != nil || insp.State != TargetStateManagedClean || insp.DeployMode != apitypes.SkillDeployModeSymlink {
			t.Fatalf("expected target converged to ManagedClean symlink, got insp=%+v err=%v", insp, err)
		}
		plan, err := PlanDeploy(DeployRequest{
			SkillID:         "ext-skill",
			SkillSlug:       "ext-skill",
			ClientID:        "claude-code",
			SkillsParentDir: agentDir,
			CentralSkillDir: centralDir,
			DeployMode:      apitypes.SkillDeployModeSymlink,
		}, ledger)
		if err != nil || plan.Action != apitypes.SkillApplyActionNoop {
			t.Fatalf("expected PlanDeploy noop after adopt_to_hub, got plan=%+v err=%v", plan, err)
		}
		// 外部原目录保持完好无损
		if _, err := os.Stat(filepath.Join(extSrc, "SKILL.md")); err != nil {
			t.Fatalf("external source dir must remain intact: %v", err)
		}
	})

	t.Run("convert_to_managed_copy", func(t *testing.T) {
		outside := t.TempDir()
		extSrc := createTestCentralSkill(t, outside, "ext-src2", "---\nname: ext-copy\ndescription: from external copy\n---\n")
		centralDir := filepath.Join(t.TempDir(), "store", "ext-copy")
		agentDir := filepath.Join(t.TempDir(), ".gemini", "config", "skills")
		if err := os.MkdirAll(agentDir, 0o755); err != nil {
			t.Fatal(err)
		}
		targetPath := filepath.Join(agentDir, "ext-copy")
		if err := os.Symlink(extSrc, targetPath); err != nil {
			t.Skipf("symlink unavailable: %v", err)
		}

		ledger := NewOwnershipLedger()
		out, err := ResolveConflict(ResolveConflictRequest{
			Action:          apitypes.SkillConflictActionAdoptToHub,
			SkillID:         "ext-copy",
			SkillSlug:       "ext-copy",
			ClientID:        "antigravity",
			SkillsParentDir: agentDir,
			CentralSkillDir: centralDir,
			DeployMode:      apitypes.SkillDeployModeCopy,
		}, ledger)
		if err != nil || out.ResultState != TargetStateManagedClean {
			t.Fatalf("adopt_to_hub copy conversion failed: out=%+v err=%v", out, err)
		}

		insp, err := InspectTarget(targetPath, centralDir, ledger, "antigravity")
		if err != nil || insp.State != TargetStateManagedClean || insp.DeployMode != apitypes.SkillDeployModeCopy {
			t.Fatalf("expected target converted to ManagedClean copy, got insp=%+v err=%v", insp, err)
		}
	})
}
