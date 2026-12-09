package main

import (
	"bytes"
	"context"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/ynlea/agent-status/internal/monitor"
	"github.com/ynlea/agent-status/internal/server"
	"github.com/ynlea/agent-status/internal/skillclients"
	"github.com/ynlea/agent-status/internal/skills"
	"github.com/ynlea/agent-status/internal/store"
	"github.com/ynlea/agent-status/pkg/apitypes"
)

func TestSkillCLISubcommandsEndToEnd(t *testing.T) {
	home := t.TempDir()
	dataDir := filepath.Join(home, ".qingya", "skills")

	oldOverride := skillCLIEnvOverride
	skillCLIEnvOverride = &skillclients.Env{
		HomeDir:          home,
		AppDataDir:       filepath.Join(home, ".config"),
		GOOS:             "linux",
		CentralSkillsDir: dataDir,
	}
	t.Cleanup(func() { skillCLIEnvOverride = oldOverride })

	// 准备一个测试技能归档包 + 本地模拟服务端
	srcDir := t.TempDir()
	if err := os.WriteFile(filepath.Join(srcDir, "SKILL.md"), []byte("---\nname: cli-demo\ndescription: CLI test skill\n---\n# CLI Demo V1\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	tarBytes, meta, err := skills.PackTarGzBytes(srcDir, nil)
	if err != nil {
		t.Fatal(err)
	}

	envDoc := apitypes.SkillConfigSyncEnvelope{
		Version:     2,
		ConfigHash:  "cli-hash-2",
		MachineID:   "cli-node",
		GeneratedAt: time.Now().UTC(),
		Settings: func() apitypes.SkillSettings {
			s := apitypes.DefaultSkillSettings()
			s.ManagedClients = map[string][]string{"cli-node": {"claude-code"}}
			return s
		}(),
		Skills: []apitypes.SkillRecord{
			{
				ID:           "cli-demo",
				Slug:         "cli-demo",
				Name:         "cli-demo",
				Description:  "CLI test skill",
				Scope:        apitypes.SkillScopeGlobal,
				Enabled:      true,
				BundleSHA256: meta.SHA256,
				TreeSHA256:   meta.TreeSHA256,
			},
		},
		Assignments: []apitypes.SkillAssignment{
			{SkillID: "cli-demo", MachineID: "cli-node", ClientID: "claude-code", Scope: apitypes.SkillScopeGlobal, Enabled: true},
		},
	}

	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch {
		case r.Method == http.MethodGet && r.URL.Path == "/api/v1/skills/sync":
			w.Header().Set("Content-Type", "application/json")
			_ = json.NewEncoder(w).Encode(envDoc)
		case r.Method == http.MethodGet && r.URL.Path == "/api/v1/skills/bundles/"+meta.SHA256:
			w.Header().Set("Content-Type", "application/gzip")
			_, _ = w.Write(tarBytes)
		case r.Method == http.MethodPost && r.URL.Path == "/api/v1/skills/report":
			w.Header().Set("Content-Type", "application/json")
			_ = json.NewEncoder(w).Encode(apitypes.SkillReportResponse{OK: true, ConfigVersion: 2})
		default:
			http.NotFound(w, r)
		}
	}))
	defer srv.Close()

	cfgPath := filepath.Join(home, "monitor.json")
	cfgRaw, _ := json.Marshal(map[string]any{
		"server_url":      srv.URL,
		"key":             "cli-key",
		"machine_id":      "cli-node",
		"machine_name":    "CLI Node",
		"skills_data_dir": dataDir,
	})
	if err := os.WriteFile(cfgPath, cfgRaw, 0o600); err != nil {
		t.Fatal(err)
	}

	// 预先放一个未托管本地技能在 cursor 供 scan 发现
	cursorSkill := filepath.Join(home, ".cursor", "skills", "local-note")
	if err := os.MkdirAll(cursorSkill, 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(cursorSkill, "SKILL.md"), []byte("---\nname: local-note\n---\n# Local Note\n"), 0o644); err != nil {
		t.Fatal(err)
	}

	runCLI := func(args ...string) string {
		t.Helper()
		var buf bytes.Buffer
		if err := runSkillSubcommand(newMCPCLILogger(nil), args, &buf); err != nil {
			t.Fatalf("skill %v failed: %v\nout:\n%s", args, err, buf.String())
		}
		return buf.String()
	}

	// 1. help
	helpOut := runCLI("help")
	if !strings.Contains(helpOut, "status") || !strings.Contains(helpOut, "rollback") {
		t.Fatalf("unexpected help output:\n%s", helpOut)
	}

	// 2. sync -json（从服务端拉取归档、落盘到中央库并投影到 claude-code）
	syncOut := runCLI("sync", "-config", cfgPath, "-json")
	var syncDoc map[string]any
	if err := json.Unmarshal([]byte(syncOut), &syncDoc); err != nil {
		t.Fatalf("invalid sync JSON: %v\n%s", err, syncOut)
	}
	if ok, _ := syncDoc["ok"].(bool); !ok {
		t.Fatalf("expected sync ok=true: %s", syncOut)
	}

	// 2b. sync -dry-run
	dryOut := runCLI("sync", "-config", cfgPath, "-dry-run", "-json")
	var dryRes apitypes.SkillPreviewApplyResult
	if err := json.Unmarshal([]byte(dryOut), &dryRes); err != nil || !dryRes.DryRun {
		t.Fatalf("invalid sync -dry-run output: %v\n%s", err, dryOut)
	}

	// 3. status -json 与人类可读输出
	statusOut := runCLI("status", "-config", cfgPath, "-json")
	var statusDoc map[string]any
	if err := json.Unmarshal([]byte(statusOut), &statusDoc); err != nil {
		t.Fatalf("invalid status JSON: %v\n%s", err, statusOut)
	}
	if statusDoc["machine_id"] != "cli-node" || statusDoc["managed_skill_count"] != float64(1) {
		t.Fatalf("unexpected status doc: %+v", statusDoc)
	}
	if humanStatus := runCLI("status", "-config", cfgPath); !strings.Contains(humanStatus, "技能中央库") {
		t.Fatalf("unexpected human status output:\n%s", humanStatus)
	}

	// 4. list -json
	listOut := runCLI("list", "-config", cfgPath, "-json")
	var listDoc struct {
		StoreDir string `json:"store_dir"`
		Items    []struct {
			Slug string `json:"slug"`
		} `json:"items"`
	}
	if err := json.Unmarshal([]byte(listOut), &listDoc); err != nil || len(listDoc.Items) != 1 || listDoc.Items[0].Slug != "cli-demo" {
		t.Fatalf("unexpected list output: %v\n%s", err, listOut)
	}

	// 5. scan -json（应同时发现 claude-code 受管 cli-demo 与 cursor 未托管 local-note）
	scanOut := runCLI("scan", "-config", cfgPath, "-json")
	var scanRes apitypes.SkillScanResult
	if err := json.Unmarshal([]byte(scanOut), &scanRes); err != nil {
		t.Fatalf("invalid scan JSON: %v\n%s", err, scanOut)
	}
	if len(scanRes.Candidates) < 2 {
		t.Fatalf("expected >= 2 scanned candidates, got %+v", scanRes.Candidates)
	}

	// 6. snapshots 与 rollback：先为 cursor/local-note 创建快照，改写文件，再通过 CLI rollback 恢复
	snap, err := skillclients.CreateSnapshot(*skillCLIEnvOverride, skillclients.CentralSnapshotsDir(dataDir), skillclients.SnapshotRequest{
		ClientID:  "cursor",
		SkillName: "local-note",
		Reason:    "cli_test",
	})
	if err != nil {
		t.Fatalf("CreateSnapshot: %v", err)
	}
	if err := os.WriteFile(filepath.Join(cursorSkill, "SKILL.md"), []byte("---\nname: local-note\n---\n# Mutated\n"), 0o644); err != nil {
		t.Fatal(err)
	}

	snapsOut := runCLI("snapshots", "-config", cfgPath, "-client", "cursor", "-json")
	var snapsRes apitypes.SkillListSnapshotsResult
	if err := json.Unmarshal([]byte(snapsOut), &snapsRes); err != nil || len(snapsRes.Items) != 1 || snapsRes.Items[0].ID != snap.ID {
		t.Fatalf("unexpected snapshots output: %v\n%s", err, snapsOut)
	}

	rbOut := runCLI("rollback", "-config", cfgPath, "-id", snap.ID, "-json")
	var rbRes apitypes.SkillRestoreSnapshotResult
	if err := json.Unmarshal([]byte(rbOut), &rbRes); err != nil || !rbRes.OK || rbRes.RestoredID != snap.ID {
		t.Fatalf("unexpected rollback output: %v\n%s", err, rbOut)
	}
	restoredMD, _ := os.ReadFile(filepath.Join(cursorSkill, "SKILL.md"))
	if !strings.Contains(string(restoredMD), "Local Note") {
		t.Fatalf("expected Local Note restored by CLI rollback, got %q", string(restoredMD))
	}

	// snapshots -prune 1 与 -delete
	pruneOut := runCLI("snapshots", "-config", cfgPath, "-prune", "1", "-json")
	if !strings.Contains(pruneOut, `"ok": true`) {
		t.Fatalf("unexpected prune output:\n%s", pruneOut)
	}

	// 未知子命令应返回错误
	var errBuf bytes.Buffer
	if err := runSkillSubcommand(newMCPCLILogger(nil), []string{"unknown-sub"}, &errBuf); err == nil {
		t.Fatalf("expected error for unknown skill subcommand")
	}
}

func TestSkillMonitorServerRealEndToEnd(t *testing.T) {
	const apiKey = "e2e-skill-secret"
	dbPath := filepath.Join(t.TempDir(), "e2e.db")
	st, err := store.NewSQLite(dbPath)
	if err != nil {
		t.Fatalf("NewSQLite: %v", err)
	}
	t.Cleanup(func() { _ = st.Close() })
	st.SetMCPSecretKey(apiKey)

	srv := &server.Server{
		Key:       apiKey,
		SecretKey: apiKey,
		Store:     st,
		Hub:       server.NewHub(),
	}
	ts := httptest.NewServer(srv.Routes())
	defer ts.Close()

	// 1. 机器 A 扫描本机技能 -> 通过真实 POST /api/v1/skills/bundles/{sha256} + POST /api/v1/skills/import/commit 入库
	homeA := t.TempDir()
	dataDirA := filepath.Join(homeA, ".qingya", "skills")
	srcSkillA := filepath.Join(homeA, ".claude", "skills", "team-lint")
	if err := os.MkdirAll(srcSkillA, 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(srcSkillA, "SKILL.md"), []byte("---\nname: team-lint\ndescription: Shared team linter\n---\n# Team Lint\n"), 0o644); err != nil {
		t.Fatal(err)
	}

	cfgA := &monitor.Config{ServerURL: ts.URL, Key: apiKey, MachineID: "mac-a", MachineName: "Mac A", SkillsDataDir: dataDirA}
	repA := monitor.NewReporter(cfgA)
	repA.Client = ts.Client()
	ctrlA := monitor.NewSkillController(cfgA, repA, nil)
	ctrlA.ClientsEnv = &skillclients.Env{HomeDir: homeA, AppDataDir: filepath.Join(homeA, ".config"), GOOS: "linux", CentralSkillsDir: dataDirA}

	impRes, err := ctrlA.ImportCommit(context.Background(), "", apitypes.SkillCommandPayload{
		Imports: []apitypes.SkillImportSelection{
			{
				Slug:          "team-lint",
				SourcePath:    srcSkillA,
				Scope:         apitypes.SkillScopeGlobal,
				TargetClients: []string{"claude-code"},
				RelinkSources: true,
			},
		},
	})
	if err != nil {
		t.Fatalf("machine A ImportCommit against real server failed: %v", err)
	}
	if !impRes.OK || impRes.Imported != 1 || impRes.UploadedBundles != 1 || impRes.ConfigVersion < 1 {
		t.Fatalf("unexpected real ImportCommit result: %+v", impRes)
	}

	// 将该技能也分配给机器 B，并在机器 B 显式添加接管 antigravity（跨设备同步验证）
	curSettings, err := st.GetSkillSettings()
	if err != nil {
		t.Fatalf("GetSkillSettings: %v", err)
	}
	curSettings.ManagedClients = map[string][]string{"mac-b": {"antigravity"}}
	if _, _, err := st.UpdateSkillSettings(curSettings); err != nil {
		t.Fatalf("UpdateSkillSettings for mac-b: %v", err)
	}
	if _, _, err := st.UpsertSkillAssignment(apitypes.SkillAssignment{
		SkillID:   impRes.ImportedIDs[0],
		MachineID: "mac-b",
		ClientID:  "antigravity",
		Scope:     apitypes.SkillScopeGlobal,
		Enabled:   true,
	}); err != nil {
		t.Fatalf("UpsertSkillAssignment for mac-b: %v", err)
	}

	// 2. 机器 B 通过真实 GET /api/v1/skills/sync + GET /api/v1/skills/bundles/{sha256} + POST /api/v1/skills/report 自动同步落盘
	homeB := t.TempDir()
	dataDirB := filepath.Join(homeB, ".qingya", "skills")
	cfgB := &monitor.Config{ServerURL: ts.URL, Key: apiKey, MachineID: "mac-b", MachineName: "Mac B", SkillsDataDir: dataDirB}
	repB := monitor.NewReporter(cfgB)
	repB.Client = ts.Client()
	ctrlB := monitor.NewSkillController(cfgB, repB, nil)
	ctrlB.ClientsEnv = &skillclients.Env{HomeDir: homeB, AppDataDir: filepath.Join(homeB, ".config"), GOOS: "linux", CentralSkillsDir: dataDirB}

	stB, notMod, err := ctrlB.SyncNow(context.Background())
	if err != nil {
		t.Fatalf("machine B SyncNow against real server failed: %v", err)
	}
	if notMod || stB.ConfigVersion < impRes.ConfigVersion {
		t.Fatalf("unexpected machine B sync status: notMod=%v status=%+v", notMod, stB)
	}
	// Antigravity 目标必须自动使用受管副本模式
	agySkillB := filepath.Join(homeB, ".gemini", "config", "skills", "team-lint")
	if _, exists, err := skills.ReadTrackedManifest(agySkillB); err != nil || !exists {
		t.Fatalf("expected tracked copy manifest on machine B antigravity dir, exists=%v err=%v", exists, err)
	}
	// 再次同步命中真实 304 Not Modified
	if _, notMod2, err := ctrlB.SyncNow(context.Background()); err != nil || !notMod2 {
		t.Fatalf("expected 304 on second sync, got notMod=%v err=%v", notMod2, err)
	}
	// 上报并校验服务端落库
	repResp, err := ctrlB.ReportNow(context.Background())
	if err != nil || !repResp.OK {
		t.Fatalf("machine B ReportNow failed: %+v err=%v", repResp, err)
	}
	saved, err := st.GetSkillMachineStatus("mac-b")
	if err != nil || saved.DeployedCount < 1 {
		t.Fatalf("expected persisted machine B status in SQLite, err=%v status=%+v", err, saved)
	}
}
