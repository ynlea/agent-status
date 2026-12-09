package monitor

import (
	"bytes"
	"context"
	"encoding/json"
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/ynlea/agent-status/internal/skillclients"
	"github.com/ynlea/agent-status/internal/skills"
	"github.com/ynlea/agent-status/pkg/apitypes"
)

func buildTestSkillBundle(t *testing.T, files map[string]string) ([]byte, *apitypes.SkillBundleMeta) {
	t.Helper()
	src := t.TempDir()
	for rel, content := range files {
		full := filepath.Join(src, filepath.FromSlash(rel))
		if err := os.MkdirAll(filepath.Dir(full), 0o755); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(full, []byte(content), 0o644); err != nil {
			t.Fatal(err)
		}
	}
	tarBytes, meta, err := skills.PackTarGzBytes(src, nil)
	if err != nil {
		t.Fatalf("PackTarGzBytes: %v", err)
	}
	return tarBytes, meta
}

func TestSkillControllerSyncDownloadDeploySharedRefcountAndConflicts(t *testing.T) {
	home := t.TempDir()
	dataDir := filepath.Join(home, ".qingya", "skills")
	wslMount := t.TempDir()
	wslHome := filepath.Join(wslMount, "Ubuntu", "home", "alice")
	projectRoot := filepath.Join(home, "repos", "demo")
	if err := os.MkdirAll(filepath.Join(home, ".claude"), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.MkdirAll(filepath.Join(home, ".gemini", "config"), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.MkdirAll(filepath.Join(home, ".cursor"), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.MkdirAll(filepath.Join(home, ".codex"), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.MkdirAll(filepath.Join(home, ".config", "zed"), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.MkdirAll(filepath.Join(wslHome, ".claude"), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.MkdirAll(projectRoot, 0o755); err != nil {
		t.Fatal(err)
	}
	gitignorePath := filepath.Join(projectRoot, ".gitignore")
	if err := os.WriteFile(gitignorePath, []byte("dist/\n"), 0o644); err != nil {
		t.Fatal(err)
	}

	tarBytes, meta := buildTestSkillBundle(t, map[string]string{
		"SKILL.md":        "---\nname: code-review\ndescription: Clean code reviewer\n---\n# Code Review\n",
		"scripts/lint.sh": "#!/bin/sh\necho ok\n",
	})

	// 预先在 cursor 全局放一个未托管同名目录以验证 Fail-Closed 冲突拦截
	unmanagedCursorDir := filepath.Join(home, ".cursor", "skills", "code-review")
	if err := os.MkdirAll(unmanagedCursorDir, 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(unmanagedCursorDir, "SKILL.md"), []byte("user local unmanaged"), 0o644); err != nil {
		t.Fatal(err)
	}

	var mu sync.Mutex
	curEnv := apitypes.SkillConfigSyncEnvelope{
		Version:     1,
		ConfigHash:  "hash-v1",
		MachineID:   "dev-box",
		GeneratedAt: time.Now().UTC(),
		Settings: func() apitypes.SkillSettings {
			s := apitypes.DefaultSkillSettings()
			s.ManagedClients = map[string][]string{
				"dev-box": {"antigravity", "claude-code", "codex", "cursor", "zed"},
			}
			return s
		}(),
		Skills: []apitypes.SkillRecord{
			{
				ID:           "skill-cr",
				Slug:         "code-review",
				Name:         "code-review",
				Description:  "Clean code reviewer",
				Scope:        apitypes.SkillScopeGlobal,
				Enabled:      true,
				BundleSHA256: meta.SHA256,
				TreeSHA256:   meta.TreeSHA256,
				FileCount:    meta.FileCount,
				TotalBytes:   meta.UncompressedBytes,
			},
		},
		Assignments: []apitypes.SkillAssignment{
			{SkillID: "skill-cr", MachineID: "*", ClientID: "claude-code", Scope: apitypes.SkillScopeGlobal, Enabled: true},
			{SkillID: "skill-cr", MachineID: "dev-box", ClientID: "antigravity", Scope: apitypes.SkillScopeGlobal, Enabled: true},
			{SkillID: "skill-cr", MachineID: "dev-box", ClientID: "cursor", Scope: apitypes.SkillScopeGlobal, Enabled: true},
			// 共享 ~/.agents/skills：同时由 zed 与 codex(universal) 引用
			{SkillID: "skill-cr", MachineID: "dev-box", ClientID: "zed", Scope: apitypes.SkillScopeGlobal, Enabled: true},
			{SkillID: "skill-cr", MachineID: "dev-box", ClientID: "codex", TargetKey: "universal", Scope: apitypes.SkillScopeGlobal, Enabled: true},
			// 跨界 WSL 目标强制 copy
			{SkillID: "skill-cr", MachineID: "dev-box", ClientID: "claude-code", TargetKey: "wsl:Ubuntu/alice", Scope: apitypes.SkillScopeGlobal, Enabled: true},
			// 显式启用的项目级分发
			{SkillID: "skill-cr", MachineID: "dev-box", ClientID: "claude-code", Scope: apitypes.SkillScopeProject, ProjectID: "proj-demo", Enabled: true},
		},
		ProjectRoots: map[string]string{
			"proj-demo": projectRoot,
		},
	}

	var reportCount atomic.Int32
	var lastReport apitypes.SkillReportRequest
	var bundleGets atomic.Int32
	var serverNextVersion atomic.Int64
	serverNextVersion.Store(1)

	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch {
		case r.Method == http.MethodGet && r.URL.Path == "/api/v1/skills/sync":
			mu.Lock()
			envCopy := curEnv
			mu.Unlock()
			if r.URL.Query().Get("since_version") == "1" && envCopy.Version == 1 {
				w.WriteHeader(http.StatusNotModified)
				return
			}
			w.Header().Set("Content-Type", "application/json")
			_ = json.NewEncoder(w).Encode(envCopy)

		case r.Method == http.MethodGet && r.URL.Path == "/api/v1/skills/bundles/"+meta.SHA256:
			bundleGets.Add(1)
			w.Header().Set("Content-Type", "application/gzip")
			_, _ = w.Write(tarBytes)

		case r.Method == http.MethodPost && r.URL.Path == "/api/v1/skills/report":
			var req apitypes.SkillReportRequest
			if err := json.NewDecoder(r.Body).Decode(&req); err != nil {
				http.Error(w, err.Error(), http.StatusBadRequest)
				return
			}
			mu.Lock()
			lastReport = req
			mu.Unlock()
			reportCount.Add(1)
			w.Header().Set("Content-Type", "application/json")
			_ = json.NewEncoder(w).Encode(apitypes.SkillReportResponse{
				OK:            true,
				ConfigVersion: serverNextVersion.Load(),
			})

		default:
			http.NotFound(w, r)
		}
	}))
	defer srv.Close()

	cfg := &Config{
		ServerURL:     srv.URL,
		Key:           "secret-monitor-key",
		MachineID:     "dev-box",
		MachineName:   "Dev Box",
		SkillsDataDir: dataDir,
	}
	rep := NewReporter(cfg)
	rep.Client = srv.Client()
	ctrl := NewSkillController(cfg, rep, nil)
	ctrl.ClientsEnv = &skillclients.Env{
		HomeDir:          home,
		AppDataDir:       filepath.Join(home, ".config"),
		GOOS:             "linux",
		CentralSkillsDir: dataDir,
		WSLHomes:         []skillclients.WSLHome{{Distro: "Ubuntu", User: "alice", HomeDir: wslHome}},
	}

	// 1. 首次 SyncNow：下载归档并完成分发
	st, notMod, err := ctrl.SyncNow(context.Background())
	if err != nil {
		t.Fatalf("SyncNow v1 failed: %v", err)
	}
	if notMod || st.ConfigVersion != 1 {
		t.Fatalf("unexpected SyncNow v1 result: notMod=%v version=%d", notMod, st.ConfigVersion)
	}
	if bundleGets.Load() != 1 {
		t.Fatalf("expected 1 bundle download, got %d", bundleGets.Load())
	}

	// 1a. 离线缓存 sync-envelope.json 权限应为 0600
	if info, err := os.Stat(ctrl.CachePath()); err != nil || info.Mode().Perm() != 0o600 {
		t.Fatalf("sync-envelope.json expected 0600, got info=%v err=%v", info, err)
	}

	// 1b. Claude Code 原生目录应为软链
	claudeLink := filepath.Join(home, ".claude", "skills", "code-review")
	if lst, err := os.Lstat(claudeLink); err != nil || lst.Mode()&os.ModeSymlink == 0 {
		t.Fatalf("expected symlink at claude-code target %s, got %v err=%v", claudeLink, lst, err)
	}

	// 1c. Antigravity 与 WSL 目标必须为带 .agent-status-skill.json 的受管副本
	for _, copyTarget := range []string{
		filepath.Join(home, ".gemini", "config", "skills", "code-review"),
		filepath.Join(wslHome, ".claude", "skills", "code-review"),
	} {
		lst, err := os.Lstat(copyTarget)
		if err != nil || !lst.IsDir() || lst.Mode()&os.ModeSymlink != 0 {
			t.Fatalf("expected tracked copy dir at %s, got %v err=%v", copyTarget, lst, err)
		}
		if _, exists, err := skills.ReadTrackedManifest(copyTarget); err != nil || !exists {
			t.Fatalf("expected tracked manifest at %s, exists=%v err=%v", copyTarget, exists, err)
		}
	}

	// 1d. Cursor 未托管同名目录必须被 Fail-Closed 拦截（绝不覆盖）
	if st.SyncState != apitypes.SkillSyncStateConflict || st.ConflictCount < 1 {
		t.Fatalf("expected conflict state for unmanaged cursor dir, got state=%q count=%d", st.SyncState, st.ConflictCount)
	}
	gotUnmanaged, _ := os.ReadFile(filepath.Join(unmanagedCursorDir, "SKILL.md"))
	if string(gotUnmanaged) != "user local unmanaged" {
		t.Fatalf("unmanaged cursor skill was overwritten: %q", string(gotUnmanaged))
	}

	// 1e. 项目级分发成功，且绝不触碰 .gitignore
	if _, err := os.Stat(filepath.Join(projectRoot, ".claude", "skills", "code-review", "SKILL.md")); err != nil {
		t.Fatalf("expected project skill deployed: %v", err)
	}
	giRaw, _ := os.ReadFile(gitignorePath)
	if string(giRaw) != "dist/\n" {
		t.Fatalf(".gitignore was unexpectedly modified: %q", string(giRaw))
	}

	// 2. 二次 SyncNow 命中 304 Not Modified，不重复下载归档
	_, notMod2, err := ctrl.SyncNow(context.Background())
	if err != nil || !notMod2 {
		t.Fatalf("expected 304 notModified=true, got notMod=%v err=%v", notMod2, err)
	}
	if bundleGets.Load() != 1 {
		t.Fatalf("bundle should not be re-downloaded on 304, got %d", bundleGets.Load())
	}

	// 3. 共享物理目录引用计数仲裁：关闭 codex(universal)，zed 仍引用 ~/.agents/skills/code-review -> 绝不删盘！
	agentsSkill := filepath.Join(home, ".agents", "skills", "code-review")
	if _, err := os.Stat(filepath.Join(agentsSkill, "SKILL.md")); err != nil {
		t.Fatalf("expected shared ~/.agents/skills/code-review deployed: %v", err)
	}
	mu.Lock()
	curEnv.Version = 2
	for i := range curEnv.Assignments {
		if curEnv.Assignments[i].ClientID == "codex" {
			curEnv.Assignments[i].Enabled = false
		}
	}
	mu.Unlock()
	serverNextVersion.Store(2)

	if _, _, err := ctrl.SyncNow(context.Background()); err != nil {
		t.Fatalf("SyncNow v2 failed: %v", err)
	}
	if _, err := os.Stat(filepath.Join(agentsSkill, "SKILL.md")); err != nil {
		t.Fatalf("shared skill should remain while zed still references it: %v", err)
	}

	// 再关闭 zed -> 最后一个引用归零，磁盘软链被安全清理
	mu.Lock()
	curEnv.Version = 3
	for i := range curEnv.Assignments {
		if curEnv.Assignments[i].ClientID == "zed" {
			curEnv.Assignments[i].Enabled = false
		}
	}
	mu.Unlock()
	serverNextVersion.Store(3)

	if _, _, err := ctrl.SyncNow(context.Background()); err != nil {
		t.Fatalf("SyncNow v3 failed: %v", err)
	}
	if _, err := os.Lstat(agentsSkill); !os.IsNotExist(err) {
		t.Fatalf("expected shared skill removed after last ref dropped, got err=%v", err)
	}
	// 验证删除最后一个受管目标前自动生成了 before_remove 快照，可支持安全回滚
	removeSnaps, err := ctrl.ListSkillSnapshots("zed", "code-review")
	if err != nil || len(removeSnaps.Items) != 1 || removeSnaps.Items[0].Kind != apitypes.SkillSnapshotKindRemove {
		t.Fatalf("expected 1 before_remove snapshot for zed/code-review, got %+v err=%v", removeSnaps.Items, err)
	}

	// 4. ReportNow 上报与服务端版本号追平
	serverNextVersion.Store(4)
	resp, err := ctrl.ReportNow(context.Background())
	if err != nil || !resp.OK || resp.ConfigVersion != 4 {
		t.Fatalf("ReportNow failed: %+v err=%v", resp, err)
	}
	if reportCount.Load() != 1 {
		t.Fatalf("expected 1 report POST, got %d", reportCount.Load())
	}
	mu.Lock()
	repMid := lastReport.MachineID
	mu.Unlock()
	if repMid != "dev-box" {
		t.Fatalf("unexpected report machine_id: %q", repMid)
	}

	// 5. 重启离线恢复缓存验证 + 生命周期 Start/Close
	ctrl2 := NewSkillController(cfg, rep, nil)
	if ctrl2.SyncedVersion() != 3 {
		t.Fatalf("restarted controller expected cached version 3, got %d", ctrl2.SyncedVersion())
	}
	ctrl2.ClientsEnv = ctrl.ClientsEnv
	ctrl2.SyncInterval = 50 * time.Millisecond
	ctrl2.ReportInterval = 50 * time.Millisecond
	ctrl2.ReportDebounce = 10 * time.Millisecond
	ctx, cancel := context.WithCancel(context.Background())
	if err := ctrl2.Start(ctx); err != nil {
		t.Fatalf("Start: %v", err)
	}
	time.Sleep(80 * time.Millisecond)
	cancel()
	if err := ctrl2.Close(context.Background()); err != nil {
		t.Fatalf("Close: %v", err)
	}
	// 确认 Close 幂等
	if err := ctrl2.Close(context.Background()); err != nil {
		t.Fatalf("second Close: %v", err)
	}
}

func TestReporterBundleUploadDownloadIntegrityChecks(t *testing.T) {
	tarBytes, meta := buildTestSkillBundle(t, map[string]string{
		"SKILL.md": "---\nname: demo\n---\nhello\n",
	})

	var uploaded []byte
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch {
		case r.Method == http.MethodPost && r.URL.Path == "/api/v1/skills/bundles/"+meta.SHA256:
			uploaded, _ = io.ReadAll(r.Body)
			w.Header().Set("Content-Type", "application/json")
			_ = json.NewEncoder(w).Encode(apitypes.SkillBundleUploadResponse{
				OK:     true,
				Bundle: *meta,
			})
		case r.Method == http.MethodGet && r.URL.Path == "/api/v1/skills/bundles/"+meta.SHA256:
			_, _ = w.Write(tarBytes)
		case r.Method == http.MethodGet && strings.HasPrefix(r.URL.Path, "/api/v1/skills/bundles/"):
			// 返回损坏字节测试 SHA-256 校验拦截
			_, _ = w.Write([]byte("corrupted-bytes"))
		default:
			http.NotFound(w, r)
		}
	}))
	defer srv.Close()

	rep := NewReporter(&Config{ServerURL: srv.URL, Key: "k", MachineID: "m1"})
	rep.Client = srv.Client()

	upResp, err := rep.UploadSkillBundle(context.Background(), meta.SHA256, tarBytes)
	if err != nil || !upResp.OK || !bytes.Equal(uploaded, tarBytes) {
		t.Fatalf("UploadSkillBundle failed: resp=%+v err=%v", upResp, err)
	}

	got, err := rep.DownloadSkillBundle(context.Background(), meta.SHA256, 0)
	if err != nil || !bytes.Equal(got, tarBytes) {
		t.Fatalf("DownloadSkillBundle failed: err=%v len=%d", err, len(got))
	}

	// 路径穿越哈希必须被客户端拒绝
	if _, err := rep.DownloadSkillBundle(context.Background(), "../../etc/passwd", 0); err == nil {
		t.Fatalf("expected invalid sha256 error for traversal")
	}
	// 内容篡改必须触发 SHA-256 不匹配错误
	badHash := strings.Repeat("a", 64)
	if _, err := rep.DownloadSkillBundle(context.Background(), badHash, 0); err == nil || !strings.Contains(err.Error(), "sha256 mismatch") {
		t.Fatalf("expected sha256 mismatch error, got %v", err)
	}
}

func TestSkillControllerOptInManagedClientsAndCleanRelease(t *testing.T) {
	home := t.TempDir()
	dataDir := filepath.Join(home, ".qingya", "skills")

	// 仅真实安装 claude-code，同时存在 ~/.agents/skills（内含 1 个未纳管技能）与一个用户自有未纳管技能
	if err := os.MkdirAll(filepath.Join(home, ".claude"), 0o755); err != nil {
		t.Fatal(err)
	}
	userOwnSkill := filepath.Join(home, ".claude", "skills", "user-own-skill")
	if err := os.MkdirAll(userOwnSkill, 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(userOwnSkill, "SKILL.md"), []byte("---\nname: user-own-skill\ndescription: User own\n---\n# Own\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	universalSkill := filepath.Join(home, ".agents", "skills", "shared-tool")
	if err := os.MkdirAll(universalSkill, 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(universalSkill, "SKILL.md"), []byte("---\nname: shared-tool\ndescription: Shared tool\n---\n# Shared\n"), 0o644); err != nil {
		t.Fatal(err)
	}

	tarBytes, meta := buildTestSkillBundle(t, map[string]string{
		"SKILL.md": "---\nname: optin-demo\ndescription: Opt-in test\n---\n# OptIn\n",
	})

	var mu sync.Mutex
	curEnv := apitypes.SkillConfigSyncEnvelope{
		Version:     1,
		ConfigHash:  "hash-optin-1",
		MachineID:   "m-optin",
		GeneratedAt: time.Now().UTC(),
		Settings:    apitypes.DefaultSkillSettings(), // ManagedClients 为空 -> 默认不接管任何代理
		Skills: []apitypes.SkillRecord{
			{
				ID:           "global:optin-demo",
				Slug:         "optin-demo",
				Name:         "optin-demo",
				Scope:        apitypes.SkillScopeGlobal,
				Enabled:      true,
				BundleSHA256: meta.SHA256,
				TreeSHA256:   meta.TreeSHA256,
			},
		},
		Assignments: []apitypes.SkillAssignment{
			{SkillID: "global:optin-demo", MachineID: "m-optin", ClientID: "claude-code", Scope: apitypes.SkillScopeGlobal, Enabled: true},
			{SkillID: "global:optin-demo", MachineID: "m-optin", ClientID: "windsurf", Scope: apitypes.SkillScopeGlobal, Enabled: true},
		},
	}

	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch {
		case r.Method == http.MethodGet && r.URL.Path == "/api/v1/skills/sync":
			mu.Lock()
			cp := curEnv
			mu.Unlock()
			_ = json.NewEncoder(w).Encode(cp)
		case r.Method == http.MethodGet && r.URL.Path == "/api/v1/skills/bundles/"+meta.SHA256:
			_, _ = w.Write(tarBytes)
		case r.Method == http.MethodPost && r.URL.Path == "/api/v1/skills/report":
			mu.Lock()
			v := curEnv.Version
			mu.Unlock()
			_ = json.NewEncoder(w).Encode(apitypes.SkillReportResponse{OK: true, ConfigVersion: v})
		default:
			http.NotFound(w, r)
		}
	}))
	defer srv.Close()

	cfg := &Config{ServerURL: srv.URL, Key: "k", MachineID: "m-optin", SkillsDataDir: dataDir}
	rep := NewReporter(cfg)
	rep.Client = srv.Client()
	ctrl := NewSkillController(cfg, rep, nil)
	ctrl.ClientsEnv = &skillclients.Env{HomeDir: home, AppDataDir: filepath.Join(home, ".config"), GOOS: "linux", CentralSkillsDir: dataDir}

	// 1. 默认未添加任何代理：绝不部署、绝不创建未安装代理目录、也不上报 20+ 幽灵代理
	st1, _, err := ctrl.SyncNow(context.Background())
	if err != nil {
		t.Fatalf("SyncNow v1 failed: %v", err)
	}
	if len(st1.Clients) != 0 {
		t.Fatalf("expected 0 managed clients by default, got %d: %+v", len(st1.Clients), st1.Clients)
	}
	if st1.UniversalDir == nil || !st1.UniversalDir.Universal || st1.UniversalDir.Managed {
		t.Fatalf("expected separate unmanaged UniversalDir, got %+v", st1.UniversalDir)
	}
	if _, err := os.Stat(filepath.Join(home, ".claude", "skills", "optin-demo")); !os.IsNotExist(err) {
		t.Fatalf("unmanaged claude-code should not receive skills")
	}
	if _, err := os.Stat(filepath.Join(home, ".codeium", "windsurf")); !os.IsNotExist(err) {
		t.Fatalf("uninstalled windsurf dir must not be created")
	}

	// 2. 探测已安装代理（includeUnmanaged=true）：只发现真实安装的 claude-code，绝不拉入因 ~/.agents/skills 存在的未安装代理
	probe, err := ctrl.ScanLocalSkillsWithOptions(context.Background(), false, false, false, true, true)
	if err != nil {
		t.Fatalf("probe scan failed: %v", err)
	}
	if len(probe.Clients) != 1 || probe.Clients[0].ClientID != "claude-code" || probe.Clients[0].Managed {
		t.Fatalf("expected only installed unmanaged claude-code, got %+v", probe.Clients)
	}

	// 3. 用户手动添加 claude-code 后再次同步 -> 仅部署到 claude-code，不碰 windsurf
	mu.Lock()
	curEnv.Version = 2
	curEnv.ConfigHash = "hash-optin-2"
	curEnv.Settings.ManagedClients = map[string][]string{"m-optin": {"claude-code"}}
	mu.Unlock()

	st2, _, err := ctrl.SyncNow(context.Background())
	if err != nil {
		t.Fatalf("SyncNow v2 failed: %v", err)
	}
	if len(st2.Clients) != 1 || st2.Clients[0].ClientID != "claude-code" || !st2.Clients[0].Managed {
		t.Fatalf("expected only managed claude-code in status, got %+v", st2.Clients)
	}
	if st2.DeployedCount != 1 {
		t.Fatalf("expected deduplicated DeployedCount=1, got %d", st2.DeployedCount)
	}
	claudeSkill := filepath.Join(home, ".claude", "skills", "optin-demo")
	if _, err := os.Lstat(claudeSkill); err != nil {
		t.Fatalf("expected claude-code skill deployed after opt-in: %v", err)
	}
	if _, err := os.Stat(filepath.Join(home, ".codeium", "windsurf")); !os.IsNotExist(err) {
		t.Fatalf("un-added windsurf dir must still not be created")
	}

	// 4. 用户取消接管 claude-code -> 清理轻芽投放的软链（删除前留存快照），且绝不删除用户自有未纳管目录
	mu.Lock()
	curEnv.Version = 3
	curEnv.ConfigHash = "hash-optin-3"
	curEnv.Settings.ManagedClients = nil
	mu.Unlock()

	st3, _, err := ctrl.SyncNow(context.Background())
	if err != nil {
		t.Fatalf("SyncNow v3 failed: %v", err)
	}
	if len(st3.Clients) != 0 {
		t.Fatalf("expected 0 managed clients after release, got %+v", st3.Clients)
	}
	if _, err := os.Lstat(claudeSkill); !os.IsNotExist(err) {
		t.Fatalf("releasing agent should remove Qingya-managed symlink, got err=%v", err)
	}
	if _, err := os.Stat(filepath.Join(userOwnSkill, "SKILL.md")); err != nil {
		t.Fatalf("releasing agent must preserve unmanaged user skills: %v", err)
	}
	if st3.SnapshotCount < 1 {
		t.Fatalf("expected before_remove snapshot recorded on release, got %d", st3.SnapshotCount)
	}
}
