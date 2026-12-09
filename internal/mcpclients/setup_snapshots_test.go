package mcpclients

import (
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"sync"
	"testing"
)

func TestPreviewApplyRestoreLifecycleForPreExistingFile(t *testing.T) {
	home := t.TempDir()
	snapDir := filepath.Join(home, "backups")
	env := Env{HomeDir: home, AppDataDir: filepath.Join(home, "appdata"), GOOS: "linux"}

	claudePath := filepath.Join(home, ".claude.json")
	origContent := "{\n  \"theme\": \"light\",\n  \"mcpServers\": {\n    \"github\": {\n      \"url\": \"https://api.github.com/mcp\",\n      \"headers\": {\n        \"Authorization\": \"Bearer ghp_secret12345678\"\n      }\n    }\n  }\n}\n"
	if err := os.WriteFile(claudePath, []byte(origContent), 0o640); err != nil {
		t.Fatal(err)
	}

	// 1. DetectClients 检测已安装且存在可复用旧服务
	statuses := DetectClients(env, "http://127.0.0.1:18790/mcp", "qingya", []string{"github"})
	var claudeStatus *int
	for i := range statuses {
		if statuses[i].Client == "claude-code" {
			idx := i
			claudeStatus = &idx
		}
	}
	if claudeStatus == nil {
		t.Fatal("claude-code missing from DetectClients")
	}
	st := statuses[*claudeStatus]
	if !st.Installed || !st.FileExists || st.Configured || len(st.ReusableOldMCPs) != 1 || st.ReusableOldMCPs[0] != "github" {
		t.Fatalf("unexpected DetectClients status: %+v", st)
	}

	// 2. PreviewClientDetailed 验证 diff、脱敏预览与 ExpectedSHA256
	req := SetupRequest{
		Client:           "claude-code",
		GatewayURL:       "http://127.0.0.1:18790/mcp",
		Token:            "qy_ent_aaaabbbbccccdddd",
		ArchiveOldMCPs:   true,
		EnabledUpstreams: []string{"github"},
		RedactPreview:    true,
	}
	detail, err := PreviewClientDetailed(env, req)
	if err != nil {
		t.Fatalf("PreviewClientDetailed error: %v", err)
	}
	if !detail.Result.OK || detail.Result.UpToDate || detail.ExpectedSHA256 == "" {
		t.Fatalf("unexpected preview detail: %+v", detail)
	}
	if !strings.Contains(detail.Result.DiffText, "--- a/") || !strings.Contains(detail.Result.DiffText, `+"qingya"`[:1]) {
		t.Errorf("expected unified diff, got:\n%s", detail.Result.DiffText)
	}
	if strings.Contains(detail.Result.ProposedContent, "qy_ent_aaaabbbbccccdddd") ||
		strings.Contains(detail.Result.CurrentContent, "ghp_secret12345678") {
		t.Errorf("expected redacted preview, got current=%s proposed=%s", detail.Result.CurrentContent, detail.Result.ProposedContent)
	}

	// 3. ApplyClient 写入配置并保存快照
	req.ExpectedSHA256 = detail.ExpectedSHA256
	applyRes, err := ApplyClient(env, snapDir, req)
	if err != nil {
		t.Fatalf("ApplyClient error: %v", err)
	}
	if !applyRes.OK || applyRes.Unchanged || applyRes.Snapshot == nil || !applyRes.Snapshot.ExistedBefore {
		t.Fatalf("unexpected ApplyClient result: %+v", applyRes)
	}
	if len(applyRes.ArchivedUpstreams) != 1 || applyRes.ArchivedUpstreams[0] != "github" {
		t.Fatalf("expected github archived, got %v", applyRes.ArchivedUpstreams)
	}

	// 验证二次应用完全幂等，不生成多余快照
	req.ExpectedSHA256 = ""
	applyRes2, err := ApplyClient(env, snapDir, req)
	if err != nil {
		t.Fatalf("second ApplyClient error: %v", err)
	}
	if !applyRes2.Unchanged || applyRes2.Snapshot != nil {
		t.Fatalf("expected idempotent apply without snapshot, got %+v", applyRes2)
	}

	// 4. GetSnapshotContent 默认脱敏
	snapContent, err := GetSnapshotContent(env, snapDir, applyRes.Snapshot.ID, false)
	if err != nil {
		t.Fatalf("GetSnapshotContent error: %v", err)
	}
	if strings.Contains(snapContent.SnapshotContent, "ghp_secret12345678") ||
		strings.Contains(snapContent.CurrentContent, "qy_ent_aaaabbbbccccdddd") {
		t.Errorf("snapshot preview leaked secrets: %+v", snapContent)
	}
	if snapContent.Snapshot.MatchesCurrent {
		t.Errorf("snapshot should not match current before restore")
	}

	// 5. RestoreSnapshot 精确字节还原并创建 pre_restore 保护快照
	restRes, err := RestoreSnapshot(env, snapDir, applyRes.Snapshot.ID)
	if err != nil {
		t.Fatalf("RestoreSnapshot error: %v", err)
	}
	if !restRes.OK || restRes.RemovedFile || restRes.AlreadyMatched || !restRes.BackupCreated || restRes.PreRestoreSnapshotID == "" {
		t.Fatalf("unexpected RestoreSnapshot result: %+v", restRes)
	}
	restoredBytes, err := os.ReadFile(claudePath)
	if err != nil {
		t.Fatal(err)
	}
	if string(restoredBytes) != origContent {
		t.Fatalf("restored content mismatch:\ngot:\n%s\nwant:\n%s", string(restoredBytes), origContent)
	}

	// 6. 再次 Restore 同一快照 -> AlreadyMatched=true，不写盘不新建快照
	restRes2, err := RestoreSnapshot(env, snapDir, applyRes.Snapshot.ID)
	if err != nil {
		t.Fatalf("second RestoreSnapshot error: %v", err)
	}
	if !restRes2.AlreadyMatched || restRes2.BackupCreated {
		t.Fatalf("expected AlreadyMatched=true, got %+v", restRes2)
	}

	// 7. 乒乓回滚到 pre_restore 快照 -> 复用已有备份（ReusedExistingBackup=true），不膨胀快照数量
	pingRes, err := RestoreSnapshot(env, snapDir, restRes.PreRestoreSnapshotID)
	if err != nil {
		t.Fatalf("ping-pong restore error: %v", err)
	}
	if !pingRes.ReusedExistingBackup || pingRes.BackupCreated {
		t.Fatalf("expected backup reuse on ping-pong restore, got %+v", pingRes)
	}
	snaps, err := ListSnapshots(env, snapDir, "claude-code")
	if err != nil {
		t.Fatal(err)
	}
	if len(snaps) != 2 {
		t.Fatalf("expected exactly 2 deduped snapshots after ping-pong, got %d", len(snaps))
	}
}

func TestRestoreNewlyCreatedFileSurgicalPruningJSONAndTOML(t *testing.T) {
	home := t.TempDir()
	snapDir := filepath.Join(home, "backups")
	env := Env{HomeDir: home, AppDataDir: filepath.Join(home, "appdata"), GOOS: "linux"}

	// 场景 A：新建 zcode（2 级容器 mcp.servers），无后续修改 -> 回滚后直接删除整个文件
	applyA, err := ApplyClient(env, snapDir, SetupRequest{
		Client:     "zcode",
		GatewayURL: "http://127.0.0.1:18790/mcp",
		Token:      "qy_ent_zcode1111",
		ServerKey:  "my-qy",
	})
	if err != nil {
		t.Fatalf("apply zcode failed: %v", err)
	}
	if applyA.Snapshot == nil || applyA.Snapshot.ExistedBefore {
		t.Fatalf("expected ExistedBefore=false snapshot, got %+v", applyA.Snapshot)
	}
	zcodePath := filepath.Join(home, ".zcode", "cli", "config.json")
	if !isRegularFileExists(zcodePath) {
		t.Fatalf("expected zcode config created at %s", zcodePath)
	}

	restA, err := RestoreSnapshot(env, snapDir, applyA.Snapshot.ID)
	if err != nil {
		t.Fatalf("restore zcode failed: %v", err)
	}
	if !restA.RemovedFile {
		t.Fatalf("expected newly created empty file removed, got %+v", restA)
	}
	if isRegularFileExists(zcodePath) {
		t.Fatalf("zcode file should have been deleted")
	}

	// 场景 B：新建 zcode 后用户在 mcp 下补充了其他字段 -> 回滚时仅精准移除 my-qy 与空 servers，保留用户字段！
	applyB, err := ApplyClient(env, snapDir, SetupRequest{
		Client:     "zcode",
		GatewayURL: "http://127.0.0.1:18790/mcp",
		Token:      "qy_ent_zcode2222",
		ServerKey:  "my-qy",
	})
	if err != nil {
		t.Fatal(err)
	}
	modified := `{
  "mcp": {
    "theme": "dark",
    "servers": {
      "my-qy": {
        "type": "http",
        "url": "http://127.0.0.1:18790/mcp",
        "headers": {
          "Authorization": "Bearer qy_ent_zcode2222"
        }
      }
    }
  }
}
`
	if err := os.WriteFile(zcodePath, []byte(modified), 0o600); err != nil {
		t.Fatal(err)
	}

	// 预览新建文件快照恢复后的文本
	snapView, err := GetSnapshotContent(env, snapDir, applyB.Snapshot.ID, true)
	if err != nil {
		t.Fatal(err)
	}
	if strings.Contains(snapView.RestoredPreviewContent, "my-qy") ||
		strings.Contains(snapView.RestoredPreviewContent, `"servers"`) ||
		!strings.Contains(snapView.RestoredPreviewContent, `"theme": "dark"`) {
		t.Fatalf("unexpected RestoredPreviewContent:\n%s", snapView.RestoredPreviewContent)
	}

	restB, err := RestoreSnapshot(env, snapDir, applyB.Snapshot.ID)
	if err != nil {
		t.Fatal(err)
	}
	if restB.RemovedFile {
		t.Fatalf("must NOT remove file when user added other keys")
	}
	afterB, err := os.ReadFile(zcodePath)
	if err != nil {
		t.Fatal(err)
	}
	if strings.Contains(string(afterB), "my-qy") || strings.Contains(string(afterB), "servers") || !strings.Contains(string(afterB), `"theme": "dark"`) {
		t.Fatalf("surgical prune produced unexpected content:\n%s", string(afterB))
	}

	// 场景 C：新建 Codex TOML，随后用户追加其他配置 -> 回滚时仅删除网关节，保留用户节；若无其他配置则删除文件
	applyC, err := ApplyClient(env, snapDir, SetupRequest{
		Client:     "codex",
		GatewayURL: "http://127.0.0.1:18790/mcp",
		Token:      "qy_ent_codex3333",
	})
	if err != nil {
		t.Fatal(err)
	}
	codexPath := filepath.Join(home, ".codex", "config.toml")
	curCodex, err := os.ReadFile(codexPath)
	if err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(codexPath, append([]byte("model = \"o3\"\n\n"), curCodex...), 0o600); err != nil {
		t.Fatal(err)
	}
	restC, err := RestoreSnapshot(env, snapDir, applyC.Snapshot.ID)
	if err != nil {
		t.Fatal(err)
	}
	if restC.RemovedFile {
		t.Fatal("must keep codex config when model key was added by user")
	}
	afterC, _ := os.ReadFile(codexPath)
	if strings.Contains(string(afterC), "mcp_servers") || !strings.Contains(string(afterC), `model = "o3"`) {
		t.Fatalf("unexpected codex surgical prune:\n%s", string(afterC))
	}
}

func TestCASConflictDetectionAndRetry(t *testing.T) {
	home := t.TempDir()
	snapDir := filepath.Join(home, "backups")
	env := Env{HomeDir: home, GOOS: "linux"}
	cursorPath := filepath.Join(home, ".cursor", "mcp.json")
	if err := os.MkdirAll(filepath.Dir(cursorPath), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(cursorPath, []byte(`{"mcpServers":{}}`), 0o600); err != nil {
		t.Fatal(err)
	}

	// 1. 传入过期 ExpectedSHA256 立即触发 ErrCASConflict
	_, err := ApplyClient(env, snapDir, SetupRequest{
		Client:         "cursor",
		GatewayURL:     "http://127.0.0.1:18790/mcp",
		Token:          "qy_ent_11112222",
		ExpectedSHA256: "0000000000000000000000000000000000000000000000000000000000000000",
	})
	if !errors.Is(err, ErrCASConflict) {
		t.Fatalf("expected ErrCASConflict for stale expected hash, got %v", err)
	}

	// 2. 持续并发修改耗尽 3 次 CAS 尝试 -> 失败并保持外部写入不被覆盖
	mutCount := 0
	testBeforeCASCheckHook = func(stage int, targetPath string) {
		if stage == 2 {
			mutCount++
			_ = os.WriteFile(targetPath, []byte(fmt.Sprintf(`{"external": %d}`, mutCount)), 0o600)
		}
	}
	defer func() { testBeforeCASCheckHook = nil }()

	_, err = ApplyClient(env, snapDir, SetupRequest{
		Client:     "cursor",
		GatewayURL: "http://127.0.0.1:18790/mcp",
		Token:      "qy_ent_11112222",
	})
	if !errors.Is(err, ErrCASConflict) {
		t.Fatalf("expected ErrCASConflict after 3 CAS attempts, got %v", err)
	}
	if mutCount != MaxApplyCASAttempts {
		t.Fatalf("expected %d CAS attempts, got %d", MaxApplyCASAttempts, mutCount)
	}
	finalData, _ := os.ReadFile(cursorPath)
	if !strings.Contains(string(finalData), `"external": 3`) {
		t.Fatalf("external write should not have been clobbered: %s", string(finalData))
	}

	// 3. 仅首次 CAS 检查时外部修改一次，第 2 次重试后成功并保留外部新键
	once := false
	testBeforeCASCheckHook = func(stage int, targetPath string) {
		if stage == 1 && !once {
			once = true
			_ = os.WriteFile(targetPath, []byte(`{"from_concurrent": true, "mcpServers": {}}`), 0o600)
		}
	}
	applyRes, err := ApplyClient(env, snapDir, SetupRequest{
		Client:     "cursor",
		GatewayURL: "http://127.0.0.1:18790/mcp",
		Token:      "qy_ent_11112222",
	})
	if err != nil || !applyRes.OK {
		t.Fatalf("expected retry to succeed, got res=%+v err=%v", applyRes, err)
	}
	merged, _ := os.ReadFile(cursorPath)
	if !strings.Contains(string(merged), `"from_concurrent": true`) || !strings.Contains(string(merged), `"qingya"`) {
		t.Fatalf("expected both concurrent key and qingya entry: %s", string(merged))
	}

	// 4. RestoreSnapshot 传入错误 expectedSHA256 也应拒绝回滚
	if _, err := RestoreSnapshot(env, snapDir, applyRes.Snapshot.ID, "deadbeef"); !errors.Is(err, ErrCASConflict) {
		t.Fatalf("expected ErrCASConflict on restore with mismatched hash, got %v", err)
	}
}

func TestSymlinkSafeAtomicWriteAndCycleLimits(t *testing.T) {
	if runtime.GOOS == "windows" {
		t.Skip("symlink creation requires elevated privilege on Windows")
	}

	home := t.TempDir()
	realDir := t.TempDir()
	realFile := filepath.Join(realDir, "real_claude.json")
	if err := os.WriteFile(realFile, []byte(`{"existing": true}`), 0o640); err != nil {
		t.Fatal(err)
	}

	linkPath := filepath.Join(home, ".claude.json")
	if err := os.Symlink(realFile, linkPath); err != nil {
		t.Fatal(err)
	}

	env := Env{HomeDir: home, GOOS: "linux"}
	snapDir := filepath.Join(home, "backups")
	if _, err := ApplyClient(env, snapDir, SetupRequest{
		Client:     "claude-code",
		GatewayURL: "http://127.0.0.1:18790/mcp",
		Token:      "qy_ent_symlink1234",
	}); err != nil {
		t.Fatalf("ApplyClient through symlink failed: %v", err)
	}

	// 原符号链接必须保持为符号链接而非被普通文件替换
	lst, err := os.Lstat(linkPath)
	if err != nil {
		t.Fatal(err)
	}
	if lst.Mode()&os.ModeSymlink == 0 {
		t.Fatalf("symlink %s was overwritten by regular file", linkPath)
	}

	// 真实目标文件更新且权限保留 0640
	rst, err := os.Stat(realFile)
	if err != nil {
		t.Fatal(err)
	}
	if rst.Mode().Perm() != 0o640 {
		t.Errorf("expected preserved perm 0640, got %o", rst.Mode().Perm())
	}
	data, _ := os.ReadFile(realFile)
	if !strings.Contains(string(data), `"qingya"`) || !strings.Contains(string(data), `"existing": true`) {
		t.Fatalf("unexpected real file contents: %s", string(data))
	}

	// 验证符号链接循环检测
	loopA := filepath.Join(realDir, "loopA")
	loopB := filepath.Join(realDir, "loopB")
	_ = os.Symlink(loopB, loopA)
	_ = os.Symlink(loopA, loopB)
	if err := AtomicWriteFile(loopA, []byte("x")); !errors.Is(err, ErrSymlinkLoop) {
		t.Fatalf("expected ErrSymlinkLoop, got %v", err)
	}

	// 验证超过 16 跳符号链接深度保护
	prev := filepath.Join(realDir, "hop0")
	_ = os.WriteFile(prev, []byte("{}"), 0o600)
	for i := 1; i <= 18; i++ {
		next := filepath.Join(realDir, fmt.Sprintf("hop%d", i))
		_ = os.Symlink(prev, next)
		prev = next
	}
	if err := AtomicWriteFile(prev, []byte("x")); !errors.Is(err, ErrSymlinkDepth) {
		t.Fatalf("expected ErrSymlinkDepth, got %v", err)
	}
}

func TestSnapshotCap10DedupTraversalAndDelete(t *testing.T) {
	home := t.TempDir()
	snapDir := filepath.Join(home, "backups")
	env := Env{HomeDir: home, GOOS: "linux"}
	cursorPath := filepath.Join(home, ".cursor", "mcp.json")
	if err := os.MkdirAll(filepath.Dir(cursorPath), 0o755); err != nil {
		t.Fatal(err)
	}

	// 连续写入 15 个不同版本，验证每目标滚动封顶 10 份且淘汰旧 .bak 文件
	for i := 0; i < 15; i++ {
		content := fmt.Sprintf(`{"version": %d, "mcpServers": {}}`, i)
		if err := os.WriteFile(cursorPath, []byte(content), 0o600); err != nil {
			t.Fatal(err)
		}
		if _, err := ApplyClient(env, snapDir, SetupRequest{
			Client:     "cursor",
			GatewayURL: "http://127.0.0.1:18790/mcp",
			Token:      fmt.Sprintf("qy_ent_token_%04d", i),
		}); err != nil {
			t.Fatalf("apply %d failed: %v", i, err)
		}
	}

	snaps, err := ListSnapshots(env, snapDir, "cursor")
	if err != nil {
		t.Fatal(err)
	}
	if len(snaps) != MaxSnapshotsPerTarget {
		t.Fatalf("expected capped %d snapshots, got %d", MaxSnapshotsPerTarget, len(snaps))
	}

	// 检查磁盘上的 .bak 文件数也不超过 10
	bakEntries, err := os.ReadDir(filepath.Join(snapDir, "cursor"))
	if err != nil {
		t.Fatal(err)
	}
	if len(bakEntries) != MaxSnapshotsPerTarget {
		t.Fatalf("expected %d .bak files after eviction, got %d", MaxSnapshotsPerTarget, len(bakEntries))
	}

	// 路径穿越防护测试
	for _, badRel := range []string{"", "../outside.bak", "/etc/passwd", `C:\evil.bak`, "cursor/../../escape.bak", "bad\x00name"} {
		if _, err := resolveSafeBackupPath(snapDir, badRel); !errors.Is(err, ErrUnsafeBackupPath) {
			t.Errorf("resolveSafeBackupPath(%q) should fail with ErrUnsafeBackupPath, got %v", badRel, err)
		}
	}

	// DeleteSnapshots 与 PruneSnapshots 绝不能修改或删除客户端真实配置文件
	beforeDelete, _ := os.ReadFile(cursorPath)
	delRes, err := DeleteSnapshots(snapDir, []string{snaps[0].ID})
	if err != nil || delRes.DeletedCount != 1 {
		t.Fatalf("DeleteSnapshots failed: res=%+v err=%v", delRes, err)
	}
	pruneRes, err := PruneSnapshots(snapDir, "cursor", 3)
	if err != nil || pruneRes.DeletedCount != 6 {
		t.Fatalf("PruneSnapshots failed: res=%+v err=%v", pruneRes, err)
	}
	afterDelete, _ := os.ReadFile(cursorPath)
	if string(beforeDelete) != string(afterDelete) {
		t.Fatal("deleting snapshots must never touch client config file")
	}

	// 剩余 3 份快照
	rem, _ := ListSnapshots(env, snapDir, "cursor")
	if len(rem) != 3 {
		t.Fatalf("expected 3 remaining snapshots, got %d", len(rem))
	}
}

func TestConcurrentPreviewAndApplyRaceFree(t *testing.T) {
	home := t.TempDir()
	snapDir := filepath.Join(home, "backups")
	env := Env{HomeDir: home, GOOS: "linux"}

	var wg sync.WaitGroup
	errs := make(chan error, 16)
	for i := 0; i < 8; i++ {
		i := i
		wg.Add(2)
		go func() {
			defer wg.Done()
			if _, err := ApplyClient(env, snapDir, SetupRequest{
				Client:     "cursor",
				GatewayURL: "http://127.0.0.1:18790/mcp",
				Token:      fmt.Sprintf("qy_ent_race_%04d", i),
			}); err != nil {
				errs <- err
			}
		}()
		go func() {
			defer wg.Done()
			if _, err := PreviewClient(env, SetupRequest{
				Client:     "cursor",
				GatewayURL: "http://127.0.0.1:18790/mcp",
				Token:      "qy_ent_race_preview",
			}); err != nil {
				errs <- err
			}
		}()
	}
	wg.Wait()
	close(errs)
	for err := range errs {
		t.Fatalf("concurrent error: %v", err)
	}

	// 最终磁盘文件必须是合法 JSON
	raw, exists, err := ReadBoundedFile(filepath.Join(home, ".cursor", "mcp.json"))
	if err != nil || !exists {
		t.Fatalf("final file read error: exists=%v err=%v", exists, err)
	}
	if _, err := ParseOrderedJSONC(raw); err != nil {
		t.Fatalf("final file corrupted JSON: %v\n%s", err, string(raw))
	}
}

func TestRedactTOMLInlineTableAndPreviewTruncation(t *testing.T) {
	rawTOML := `[mcp_servers.qingya]
url = "http://127.0.0.1:18790/mcp"
http_headers = { Authorization = "Bearer qy_ent_12345678", X-Api-Key = "raw_custom_secret", X-Normal = "visible" }
`
	redacted := RedactConfigText(rawTOML)
	if strings.Contains(redacted, "qy_ent_12345678") || strings.Contains(redacted, "raw_custom_secret") {
		t.Fatalf("TOML inline table secret leaked:\n%s", redacted)
	}
	if !strings.Contains(redacted, `X-Normal = "visible"`) {
		t.Fatalf("non-secret TOML inline value should remain visible:\n%s", redacted)
	}

	// 验证预览多字节 UTF-8 截断不破坏字符边界
	home := t.TempDir()
	env := Env{HomeDir: home, GOOS: "linux"}
	cursorPath := filepath.Join(home, ".cursor", "mcp.json")
	if err := os.MkdirAll(filepath.Dir(cursorPath), 0o755); err != nil {
		t.Fatal(err)
	}
	longNote := strings.Repeat("轻芽网关配置", 200)
	if err := os.WriteFile(cursorPath, []byte(`{"note": "`+longNote+`", "mcpServers": {}}`), 0o600); err != nil {
		t.Fatal(err)
	}
	prev, err := PreviewClient(env, SetupRequest{
		Client:          "cursor",
		GatewayURL:      "http://127.0.0.1:18790/mcp",
		Token:           "qy_ent_trunc1234",
		MaxContentBytes: 128,
	})
	if err != nil {
		t.Fatalf("PreviewClient truncation error: %v", err)
	}
	if !prev.Truncated {
		t.Fatal("expected Truncated=true")
	}
	if len(prev.CurrentContent) > 128 || len(prev.ProposedContent) > 128 {
		t.Fatalf("truncated lengths exceeded cap: current=%d proposed=%d", len(prev.CurrentContent), len(prev.ProposedContent))
	}
}

func TestSnapshotBinaryDetectionAndSafeBackupSymlinkEscape(t *testing.T) {
	dir := t.TempDir()
	binFile := filepath.Join(dir, "binary.bak")
	if err := os.WriteFile(binFile, []byte{'a', 'b', 0x00, 'c'}, 0o600); err != nil {
		t.Fatal(err)
	}
	_, total, _, isBin, err := readPreviewText(binFile, 1024)
	if err != nil || !isBin || total != 4 {
		t.Fatalf("expected binary detection: total=%d isBin=%v err=%v", total, isBin, err)
	}

	if runtime.GOOS != "windows" {
		outside := filepath.Join(t.TempDir(), "secret.txt")
		_ = os.WriteFile(outside, []byte("top-secret"), 0o600)
		snapDir := filepath.Join(dir, "snaps")
		_ = os.MkdirAll(filepath.Join(snapDir, "cursor"), 0o755)
		escapeLink := filepath.Join(snapDir, "cursor", "escape.bak")
		_ = os.Symlink(outside, escapeLink)
		if _, err := resolveSafeBackupPath(snapDir, "cursor/escape.bak"); !errors.Is(err, ErrUnsafeBackupPath) {
			t.Fatalf("expected ErrUnsafeBackupPath for symlink escape, got %v", err)
		}
	}
}

func TestUnapplyClientPreservesUserKeysAndCreatesSnapshot(t *testing.T) {
	home := t.TempDir()
	snapDir := filepath.Join(home, "backups")
	env := Env{HomeDir: home, GOOS: "linux"}

	// 1. JSON 客户端：已有其他 MCP 服务 + 用户后续新增键，UnapplyClient 仅移除轻芽网关条目并留存快照
	claudePath := filepath.Join(home, ".claude.json")
	if err := os.WriteFile(claudePath, []byte(`{"theme":"dark","mcpServers":{"github":{"url":"https://api.githubcopilot.com/mcp"}}}`), 0o600); err != nil {
		t.Fatal(err)
	}
	if _, err := ApplyClient(env, snapDir, SetupRequest{
		Client:     "claude-code",
		GatewayURL: "http://127.0.0.1:18790/mcp",
		Token:      "qy_ent_test123",
	}); err != nil {
		t.Fatalf("ApplyClient claude-code: %v", err)
	}
	res, err := UnapplyClient(env, snapDir, SetupRequest{
		Client:     "claude-code",
		GatewayURL: "http://127.0.0.1:18790/mcp",
	})
	if err != nil || !res.OK || res.Configured || res.Unchanged || res.Snapshot == nil {
		t.Fatalf("unexpected UnapplyClient result: res=%+v err=%v", res, err)
	}
	if res.Snapshot.Kind != "remove" {
		t.Fatalf("expected remove snapshot kind, got %q", res.Snapshot.Kind)
	}
	afterJSON, err := os.ReadFile(claudePath)
	if err != nil {
		t.Fatal(err)
	}
	if strings.Contains(string(afterJSON), `"qingya"`) {
		t.Fatalf("gateway entry should be removed: %s", string(afterJSON))
	}
	if !strings.Contains(string(afterJSON), `"github"`) || !strings.Contains(string(afterJSON), `"theme": "dark"`) {
		t.Fatalf("user config should remain intact: %s", string(afterJSON))
	}

	// 2. 再次执行 UnapplyClient 应幂等返回 Unchanged=true
	res2, err := UnapplyClient(env, snapDir, SetupRequest{
		Client:     "claude-code",
		GatewayURL: "http://127.0.0.1:18790/mcp",
	})
	if err != nil || !res2.Unchanged {
		t.Fatalf("expected idempotent Unchanged=true, got res=%+v err=%v", res2, err)
	}

	// 3. Codex TOML：仅含网关条目时，UnapplyClient 移除后清空文档并删除空文件
	if _, err := ApplyClient(env, snapDir, SetupRequest{
		Client:     "codex",
		GatewayURL: "http://127.0.0.1:18790/mcp",
		Token:      "qy_ent_codex",
	}); err != nil {
		t.Fatalf("ApplyClient codex: %v", err)
	}
	codexRes, err := UnapplyClient(env, snapDir, SetupRequest{
		Client:     "codex",
		GatewayURL: "http://127.0.0.1:18790/mcp",
	})
	if err != nil || !codexRes.OK || codexRes.Unchanged {
		t.Fatalf("UnapplyClient codex failed: res=%+v err=%v", codexRes, err)
	}
	codexPath := filepath.Join(home, ".codex", "config.toml")
	if _, statErr := os.Stat(codexPath); !os.IsNotExist(statErr) {
		t.Fatalf("expected empty codex config.toml to be removed, statErr=%v", statErr)
	}
}
