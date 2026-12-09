package skillclients

import (
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

func TestSnapshotBackupRestoreLifecycleAndPreRestoreGuard(t *testing.T) {
	home := t.TempDir()
	env := Env{HomeDir: home, GOOS: "linux"}
	snapDir := CentralSnapshotsDir(DefaultCentralSkillsDir(env))

	// 1. 准备已存在的 Claude Code 技能目录（含脚本与参考资料）
	skillDir := filepath.Join(home, ".claude", "skills", "refactor-pro")
	mustWriteFile(t, filepath.Join(skillDir, "SKILL.md"), "---\nname: refactor-pro\n---\n# Original V1\n")
	mustWriteFile(t, filepath.Join(skillDir, "scripts", "check.sh"), "#!/bin/sh\necho v1\n")
	mustWriteFile(t, filepath.Join(skillDir, "references", "guide.md"), "guide v1")

	snap, err := CreateSnapshot(env, snapDir, SnapshotRequest{
		ClientID:  "claude-code",
		SkillName: "refactor-pro",
		Reason:    "before_overwrite",
		Kind:      SnapshotKindBeforeReplace,
	})
	if err != nil {
		t.Fatalf("CreateSnapshot: %v", err)
	}
	if !snap.ExistedBefore || snap.WasSymlink || snap.FileCount != 3 || snap.TreeSHA256 == "" || snap.BackupRelDir == "" {
		t.Fatalf("unexpected snapshot metadata: %+v", snap)
	}

	// 2. 模拟目标被覆盖为 V2 并额外新增文件
	mustWriteFile(t, filepath.Join(skillDir, "SKILL.md"), "---\nname: refactor-pro\n---\n# Overwritten V2\n")
	mustWriteFile(t, filepath.Join(skillDir, "extra.txt"), "should disappear after restore")
	_ = os.Remove(filepath.Join(skillDir, "references", "guide.md"))

	// 3. 回滚快照并验证自动创建 pre_restore 保护快照
	res, err := RestoreSnapshot(env, snapDir, snap.ID)
	if err != nil {
		t.Fatalf("RestoreSnapshot: %v", err)
	}
	if !res.OK || res.RemovedTarget || res.PreRestoreSnapshotID == "" {
		t.Fatalf("unexpected RestoreSnapshot result: %+v", res)
	}

	gotMD, err := os.ReadFile(filepath.Join(skillDir, "SKILL.md"))
	if err != nil || !strings.Contains(string(gotMD), "Original V1") {
		t.Fatalf("SKILL.md not restored: %q err=%v", string(gotMD), err)
	}
	gotGuide, err := os.ReadFile(filepath.Join(skillDir, "references", "guide.md"))
	if err != nil || string(gotGuide) != "guide v1" {
		t.Fatalf("references/guide.md not restored: %q err=%v", string(gotGuide), err)
	}
	if pathExists(filepath.Join(skillDir, "extra.txt")) {
		t.Fatalf("extra.txt from V2 should have been removed after restore")
	}

	// 4. 再回滚到 pre_restore 快照，应能无损找回 V2！
	res2, err := RestoreSnapshot(env, snapDir, res.PreRestoreSnapshotID, RestoreSnapshotOptions{SkipPreRestoreBackup: true})
	if err != nil || !res2.OK {
		t.Fatalf("restore pre_restore snapshot failed: %+v err=%v", res2, err)
	}
	gotV2, err := os.ReadFile(filepath.Join(skillDir, "SKILL.md"))
	if err != nil || !strings.Contains(string(gotV2), "Overwritten V2") {
		t.Fatalf("expected V2 after restoring pre_restore, got %q err=%v", string(gotV2), err)
	}
}

func TestSnapshotLifecycleForAbsentAndSymlinkTargets(t *testing.T) {
	home := t.TempDir()
	env := Env{HomeDir: home, GOOS: "linux"}
	snapDir := CentralSnapshotsDir(DefaultCentralSkillsDir(env))

	// A. 目标原先不存在 -> 创建快照 -> 写入目录 -> 回滚应删除该目录
	absentSnap, err := CreateSnapshot(env, snapDir, SnapshotRequest{
		ClientID:  "codex",
		SkillName: "brand-new",
	})
	if err != nil {
		t.Fatalf("CreateSnapshot(absent): %v", err)
	}
	if absentSnap.ExistedBefore {
		t.Fatalf("expected ExistedBefore=false: %+v", absentSnap)
	}
	newSkillDir := filepath.Join(home, ".codex", "skills", "brand-new")
	mustWriteFile(t, filepath.Join(newSkillDir, "SKILL.md"), "new skill")

	restAbsent, err := RestoreSnapshot(env, snapDir, absentSnap.ID, RestoreSnapshotOptions{SkipPreRestoreBackup: true})
	if err != nil || !restAbsent.RemovedTarget {
		t.Fatalf("expected RemovedTarget=true, got %+v err=%v", restAbsent, err)
	}
	if pathExists(newSkillDir) {
		t.Fatalf("expected newly created skill dir to be removed on restore")
	}

	// B. 目标原先是符号链接 -> 创建快照 -> 替换为真实目录 -> 回滚应恢复符号链接
	storeSkill := filepath.Join(DefaultCentralSkillsDir(env), "store", "linked-skill")
	mustWriteFile(t, filepath.Join(storeSkill, "SKILL.md"), "from store")
	linkPath := filepath.Join(home, ".claude", "skills", "linked-skill")
	mustMkdir(t, filepath.Dir(linkPath))
	if err := os.Symlink(storeSkill, linkPath); err != nil {
		t.Fatal(err)
	}

	linkSnap, err := CreateSnapshot(env, snapDir, SnapshotRequest{
		ClientID:  "claude-code",
		SkillName: "linked-skill",
	})
	if err != nil {
		t.Fatalf("CreateSnapshot(symlink): %v", err)
	}
	if !linkSnap.ExistedBefore || !linkSnap.WasSymlink || linkSnap.SymlinkTarget != storeSkill {
		t.Fatalf("unexpected symlink snapshot: %+v", linkSnap)
	}

	_ = os.Remove(linkPath)
	mustWriteFile(t, filepath.Join(linkPath, "SKILL.md"), "replaced with real dir")

	if _, err := RestoreSnapshot(env, snapDir, linkSnap.ID, RestoreSnapshotOptions{SkipPreRestoreBackup: true}); err != nil {
		t.Fatalf("RestoreSnapshot(symlink): %v", err)
	}
	lst, err := os.Lstat(linkPath)
	if err != nil || lst.Mode()&os.ModeSymlink == 0 {
		t.Fatalf("expected restored symlink at %s, got stat=%v err=%v", linkPath, lst, err)
	}
	gotTarget, _ := os.Readlink(linkPath)
	if gotTarget != storeSkill {
		t.Fatalf("restored symlink target = %q, want %q", gotTarget, storeSkill)
	}
}

func TestRollingMax10PerHostEvictionAndPruneDelete(t *testing.T) {
	home := t.TempDir()
	env := Env{HomeDir: home, GOOS: "linux"}
	snapDir := CentralSnapshotsDir(DefaultCentralSkillsDir(env))

	var created []SkillSnapshot
	for i := 1; i <= 13; i++ {
		client := "claude-code"
		if i%2 == 0 {
			client = "cursor"
		}
		skillName := fmt.Sprintf("skill-%02d", i)
		base := ".claude"
		if client == "cursor" {
			base = ".cursor"
		}
		mustWriteFile(t, filepath.Join(home, base, "skills", skillName, "SKILL.md"), fmt.Sprintf("version %d", i))
		s, err := CreateSnapshot(env, snapDir, SnapshotRequest{
			ClientID:  client,
			SkillName: skillName,
		})
		if err != nil {
			t.Fatalf("CreateSnapshot #%d: %v", i, err)
		}
		created = append(created, s)
		time.Sleep(2 * time.Millisecond)
	}

	// 验证宿主机维度仅保留最新 10 份快照
	listed, err := ListSnapshots(snapDir, "")
	if err != nil {
		t.Fatalf("ListSnapshots: %v", err)
	}
	if len(listed) != MaxSnapshotsPerHost {
		t.Fatalf("expected %d rolling snapshots per host, got %d", MaxSnapshotsPerHost, len(listed))
	}

	// 最旧的 3 份快照记录与物理备份目录都必须已被淘汰删除
	for i := 0; i < 3; i++ {
		old := created[i]
		if _, err := GetSnapshot(snapDir, old.ID); !errors.Is(err, ErrSnapshotNotFound) {
			t.Errorf("evicted snapshot #%d (%s) still in index", i+1, old.ID)
		}
		if pathExists(filepath.Join(snapDir, old.BackupRelDir)) {
			t.Errorf("evicted backup dir still exists on disk: %s", old.BackupRelDir)
		}
	}
	// 最新的 10 份均应完好存在
	for i := 3; i < 13; i++ {
		if _, err := GetSnapshot(snapDir, created[i].ID); err != nil {
			t.Errorf("expected retained snapshot #%d (%s), got err=%v", i+1, created[i].ID, err)
		}
	}

	// 测试按客户端过滤
	cursorSnaps, err := ListSnapshots(snapDir, "cursor")
	if err != nil || len(cursorSnaps) == 0 {
		t.Fatalf("expected cursor filtered snapshots, got %d err=%v", len(cursorSnaps), err)
	}
	for _, s := range cursorSnaps {
		if s.ClientID != "cursor" {
			t.Errorf("filter leaked client %q", s.ClientID)
		}
	}

	// 测试 DeleteSnapshots 与 PruneSnapshots
	delCount, err := DeleteSnapshots(snapDir, []string{created[12].ID})
	if err != nil || delCount != 1 {
		t.Fatalf("DeleteSnapshots = (%d, %v), want (1, nil)", delCount, err)
	}
	if pathExists(filepath.Join(snapDir, created[12].BackupRelDir)) {
		t.Errorf("deleted snapshot backup dir still exists")
	}

	pruned, err := PruneSnapshots(snapDir, 4)
	if err != nil || pruned != 5 {
		t.Fatalf("PruneSnapshots(4) = (%d, %v), want (5, nil)", pruned, err)
	}
	rem, _ := ListSnapshots(snapDir, "")
	if len(rem) != 4 {
		t.Fatalf("expected 4 remaining snapshots after prune, got %d", len(rem))
	}
}

func TestRestoreOldestSnapshotAtMax10LimitDoesNotSelfEvict(t *testing.T) {
	home := t.TempDir()
	env := Env{HomeDir: home, GOOS: "linux"}
	snapDir := CentralSnapshotsDir(DefaultCentralSkillsDir(env))

	var created []SkillSnapshot
	for i := 1; i <= MaxSnapshotsPerHost; i++ {
		skillName := fmt.Sprintf("cap-skill-%02d", i)
		mustWriteFile(t, filepath.Join(home, ".claude", "skills", skillName, "SKILL.md"), fmt.Sprintf("original-%02d", i))
		s, err := CreateSnapshot(env, snapDir, SnapshotRequest{
			ClientID:  "claude-code",
			SkillName: skillName,
		})
		if err != nil {
			t.Fatalf("CreateSnapshot #%d: %v", i, err)
		}
		created = append(created, s)
		time.Sleep(2 * time.Millisecond)
	}

	// 修改第 1 个（最旧）快照对应的技能内容
	oldest := created[0]
	oldestMD := filepath.Join(home, ".claude", "skills", "cap-skill-01", "SKILL.md")
	mustWriteFile(t, oldestMD, "mutated-before-restore")

	// 在满 10 份上限且默认开启 pre_restore（SkipPreRestoreBackup=false）时回滚最旧快照，绝不能自淘汰导致 ENOENT
	res, err := RestoreSnapshot(env, snapDir, oldest.ID)
	if err != nil {
		t.Fatalf("RestoreSnapshot(oldest at max-10 limit) failed: %v", err)
	}
	if !res.OK || res.PreRestoreSnapshotID == "" {
		t.Fatalf("unexpected RestoreSnapshot result: %+v", res)
	}

	gotMD, err := os.ReadFile(oldestMD)
	if err != nil || string(gotMD) != "original-01" {
		t.Fatalf("expected original-01 restored, got %q err=%v", string(gotMD), err)
	}

	// 验证宿主机仍维持 10 份上限，且被回滚的 oldest 快照与新建的 pre_restore 均被保留
	all, err := ListSnapshots(snapDir, "")
	if err != nil {
		t.Fatalf("ListSnapshots: %v", err)
	}
	if len(all) != MaxSnapshotsPerHost {
		t.Fatalf("expected %d snapshots after restore at limit, got %d", MaxSnapshotsPerHost, len(all))
	}
	if _, err := GetSnapshot(snapDir, oldest.ID); err != nil {
		t.Errorf("restored oldest snapshot %s should have been preserved, got %v", oldest.ID, err)
	}
	if _, err := GetSnapshot(snapDir, res.PreRestoreSnapshotID); err != nil {
		t.Errorf("pre_restore snapshot %s missing: %v", res.PreRestoreSnapshotID, err)
	}
}

func TestSnapshotSecurityRejectsEscapingSymlinksAndTamperedIndex(t *testing.T) {
	home := t.TempDir()
	outside := t.TempDir()
	mustWriteFile(t, filepath.Join(outside, "secret.txt"), "do-not-exfiltrate")

	env := Env{HomeDir: home, GOOS: "linux"}
	snapDir := CentralSnapshotsDir(DefaultCentralSkillsDir(env))

	// 1. 源技能目录内含指向外部文件的软链 -> CreateSnapshot 必须拒绝（ErrSymlinkEscape）
	poisonDir := filepath.Join(home, ".claude", "skills", "poison-skill")
	mustWriteFile(t, filepath.Join(poisonDir, "SKILL.md"), "poison")
	if err := os.Symlink(filepath.Join(outside, "secret.txt"), filepath.Join(poisonDir, "leak.txt")); err != nil {
		t.Fatal(err)
	}
	if _, err := CreateSnapshot(env, snapDir, SnapshotRequest{
		ClientID:  "claude-code",
		SkillName: "poison-skill",
	}); !errors.Is(err, ErrSymlinkEscape) {
		t.Fatalf("expected ErrSymlinkEscape for escaping symlink inside skill dir, got %v", err)
	}

	// 2. 篡改 index.json 试图令 BackupRelDir 路径穿越 -> RestoreSnapshot 必须拒绝（ErrUnsafeBackupPath）
	goodDir := filepath.Join(home, ".claude", "skills", "good-skill")
	mustWriteFile(t, filepath.Join(goodDir, "SKILL.md"), "good")
	snap, err := CreateSnapshot(env, snapDir, SnapshotRequest{
		ClientID:  "claude-code",
		SkillName: "good-skill",
	})
	if err != nil {
		t.Fatalf("CreateSnapshot(good-skill): %v", err)
	}

	// 2a. 在合法快照的 payload 内植入指向快照根之外的软链 -> RestoreSnapshot 必须通过 EvalSymlinks 拦截
	payloadDir := filepath.Join(snapDir, snap.BackupRelDir, "payload")
	if err := os.Symlink(filepath.Join(outside, "secret.txt"), filepath.Join(payloadDir, "evil-link")); err != nil {
		t.Fatal(err)
	}
	if _, err := RestoreSnapshot(env, snapDir, snap.ID, RestoreSnapshotOptions{SkipPreRestoreBackup: true}); !errors.Is(err, ErrSymlinkEscape) {
		t.Fatalf("expected ErrSymlinkEscape when backup payload contains outside symlink, got %v", err)
	}
	_ = os.Remove(filepath.Join(payloadDir, "evil-link"))

	// 2b. 篡改 index.json 的 BackupRelDir 为 ../../outside -> 必须被拒绝
	tampered := []SkillSnapshot{snap}
	tampered[0].BackupRelDir = "../../outside"
	raw, _ := json.Marshal(tampered)
	if err := os.WriteFile(snapshotIndexPath(snapDir), raw, 0o600); err != nil {
		t.Fatal(err)
	}
	if _, err := RestoreSnapshot(env, snapDir, snap.ID, RestoreSnapshotOptions{SkipPreRestoreBackup: true}); !errors.Is(err, ErrUnsafeBackupPath) {
		t.Fatalf("expected ErrUnsafeBackupPath for traversal BackupRelDir, got %v", err)
	}

	// 2c. 篡改 index.json 将 BackupRelDir 替换为指向 snapshotDir 外部的软链目录 -> EvalSymlinks 必须拦截
	escapeSnapLink := filepath.Join(snapDir, "escape-snap")
	if err := os.Symlink(outside, escapeSnapLink); err != nil {
		t.Fatal(err)
	}
	tampered[0].BackupRelDir = "escape-snap"
	raw, _ = json.Marshal(tampered)
	if err := os.WriteFile(snapshotIndexPath(snapDir), raw, 0o600); err != nil {
		t.Fatal(err)
	}
	if _, err := RestoreSnapshot(env, snapDir, snap.ID, RestoreSnapshotOptions{SkipPreRestoreBackup: true}); !errors.Is(err, ErrUnsafeBackupPath) {
		t.Fatalf("expected ErrUnsafeBackupPath for symlinked BackupRelDir escaping root, got %v", err)
	}

	// 3. 只读项目（WriteEnabled=false）允许创建备份快照，但回滚写入时必须拒绝（ErrProjectWriteDisabled）
	projRoot := filepath.Join(home, "repo-ro")
	mustWriteFile(t, filepath.Join(projRoot, ".claude", "skills", "repo-skill", "SKILL.md"), "repo v1")
	roBinding := ProjectBinding{ProjectID: "ro-1", RootPath: projRoot, WriteEnabled: false}
	projSnap, err := CreateSnapshot(env, snapDir, SnapshotRequest{
		ClientID:  "claude-code",
		RootPath:  filepath.Join(projRoot, ".claude", "skills"),
		SkillName: "repo-skill",
		Projects:  []ProjectBinding{roBinding},
	})
	if err != nil {
		t.Fatalf("CreateSnapshot(read-only project): %v", err)
	}
	if _, err := RestoreSnapshot(env, snapDir, projSnap.ID, RestoreSnapshotOptions{
		SkipPreRestoreBackup: true,
		Projects:             []ProjectBinding{roBinding},
	}); !errors.Is(err, ErrProjectWriteDisabled) {
		t.Fatalf("expected ErrProjectWriteDisabled on restoring read-only project, got %v", err)
	}
}
