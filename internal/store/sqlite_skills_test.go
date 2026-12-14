package store

import (
	"errors"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/ynlea/agent-status/pkg/apitypes"
)

func runSkillStoreSuite(t *testing.T, newStore func(t *testing.T) Store) {
	t.Run("SettingsAndMonotonicVersion", func(t *testing.T) {
		st := newStore(t)
		defer st.Close()

		if v := st.GetSkillConfigVersion(); v != 1 {
			t.Fatalf("expected initial config_version=1, got %d", v)
		}
		def, err := st.GetSkillSettings()
		if err != nil {
			t.Fatalf("GetSkillSettings failed: %v", err)
		}
		if def.DefaultDeployMode != apitypes.SkillDeployModeAuto || !def.EnablePublicMarkets || def.AutoCheckUpdates {
			t.Fatalf("unexpected default skill settings: %+v", def)
		}

		// 非法策略与越界限额必须被拒绝。
		bad := def
		bad.DefaultDeployMode = "invalid_mode"
		if _, _, err := st.UpdateSkillSettings(bad); !errors.Is(err, ErrSkillInvalidInput) {
			t.Fatalf("expected ErrSkillInvalidInput on bad deploy mode, got %v", err)
		}
		bad2 := def
		bad2.MaxBundleFileCount = 99999
		if _, _, err := st.UpdateSkillSettings(bad2); !errors.Is(err, ErrSkillInvalidInput) {
			t.Fatalf("expected ErrSkillInvalidInput on oversized file count, got %v", err)
		}

		upd := def
		upd.EnablePublicMarkets = false
		upd.AutoCheckUpdates = true
		upd.DefaultDeployMode = apitypes.SkillDeployModeCopy
		upd.AgentDeployModes = map[string]string{"Claude-Code": "symlink"}
		upd.WorkspaceAgents = map[string][]string{
			"mac-studio": {"Codex", "claude-code", "codex"},
			"empty-host": {},
		}
		upd.CustomClients = []apitypes.SkillCustomClientConfig{
			{
				ID:          "my-custom-ide",
				DisplayName: "My IDE",
				GlobalPath:  "~/.my-ide/skills",
				Enabled:     true,
			},
		}
		saved, ver, err := st.UpdateSkillSettings(upd)
		if err != nil {
			t.Fatalf("UpdateSkillSettings failed: %v", err)
		}
		if ver != 2 || saved.ConfigVersion != 2 || saved.EnablePublicMarkets || !saved.AutoCheckUpdates {
			t.Fatalf("unexpected saved settings: ver=%d settings=%+v", ver, saved)
		}
		if saved.AgentDeployModes["claude-code"] != apitypes.SkillDeployModeSymlink {
			t.Fatalf("expected normalized agent deploy mode, got %+v", saved.AgentDeployModes)
		}
		if len(saved.WorkspaceAgents["mac-studio"]) != 2 || saved.WorkspaceAgents["mac-studio"][0] != "claude-code" {
			t.Fatalf("expected normalized workspace_agents for mac-studio, got %+v", saved.WorkspaceAgents)
		}
		if list, exists := saved.WorkspaceAgents["empty-host"]; !exists || len(list) != 0 {
			t.Fatalf("expected explicit empty slice preserved for empty-host, got exists=%v list=%+v", exists, list)
		}
		if len(saved.CustomClients) != 1 || saved.CustomClients[0].DeployMode != apitypes.SkillDeployModeAuto {
			t.Fatalf("unexpected custom clients: %+v", saved.CustomClients)
		}
	})

	t.Run("RecordsAssignmentsAndCascadeDelete", func(t *testing.T) {
		st := newStore(t)
		defer st.Close()

		shaA := strings.Repeat("a", 64)
		treeA := strings.Repeat("b", 64)

		// 非法 slug 与缺失必填字段应拒绝。
		if _, _, err := st.UpsertSkillRecord(apitypes.SkillRecord{Slug: "../bad", Scope: apitypes.SkillScopeGlobal}); !errors.Is(err, ErrSkillInvalidInput) {
			t.Fatalf("expected invalid input for bad slug, got %v", err)
		}
		if _, _, err := st.UpsertSkillRecord(apitypes.SkillRecord{Slug: "demo-skill", Scope: apitypes.SkillScopeDeviceLocal}); !errors.Is(err, ErrSkillInvalidInput) {
			t.Fatalf("expected invalid input for device_local without machine_id, got %v", err)
		}
		if _, _, err := st.UpsertSkillRecord(apitypes.SkillRecord{Slug: "demo-skill", Scope: apitypes.SkillScopeProject}); !errors.Is(err, ErrSkillInvalidInput) {
			t.Fatalf("expected invalid input for project without project_id, got %v", err)
		}

		rec, ver1, err := st.UpsertSkillRecord(apitypes.SkillRecord{
			Slug:         "code-review",
			Name:         "Code Review",
			Description:  "Reviews PR diffs",
			Scope:        apitypes.SkillScopeGlobal,
			Enabled:      true,
			BundleSHA256: shaA,
			TreeSHA256:   treeA,
			FileCount:    3,
			TotalBytes:   2048,
			Tags:         []string{"Review", "QA", "review"},
			Extensions:   map[string]any{"model": "opus"},
			Audit: apitypes.SkillAuditSummary{
				RiskLevel: apitypes.SkillAuditSeverityLow,
				LowCount:  1,
			},
		})
		if err != nil {
			t.Fatalf("UpsertSkillRecord failed: %v", err)
		}
		if ver1 != 2 || rec.ID != "code-review" || len(rec.Tags) != 2 {
			t.Fatalf("unexpected saved record: ver=%d rec=%+v", ver1, rec)
		}

		// 不同 ID 占用相同 (scope, slug) 应触发冲突。
		if _, _, err := st.UpsertSkillRecord(apitypes.SkillRecord{
			ID:    "another-id",
			Slug:  "code-review",
			Scope: apitypes.SkillScopeGlobal,
		}); !errors.Is(err, ErrSkillConflict) {
			t.Fatalf("expected ErrSkillConflict on duplicate scope+slug with different ID, got %v", err)
		}

		// 验证引用的 bundle SHA 列表。
		refs, err := st.ListReferencedSkillBundleSHAs()
		if err != nil {
			t.Fatalf("ListReferencedSkillBundleSHAs failed: %v", err)
		}
		if _, ok := refs[shaA]; !ok {
			t.Fatalf("expected %s in referenced bundles, got %+v", shaA, refs)
		}

		// 分配矩阵 CRUD + 幂等覆盖 + 批量更新。
		asg, ver2, err := st.UpsertSkillAssignment(apitypes.SkillAssignment{
			SkillID:   rec.ID,
			MachineID: "*", // 规范化为 ""
			ClientID:  "Claude-Code",
			Enabled:   true,
		})
		if err != nil {
			t.Fatalf("UpsertSkillAssignment failed: %v", err)
		}
		if ver2 <= ver1 || asg.MachineID != "" || asg.ClientID != "claude-code" || asg.ID == "" {
			t.Fatalf("unexpected assignment: ver=%d asg=%+v", ver2, asg)
		}

		ver3, err := st.BatchUpsertSkillAssignments([]apitypes.SkillAssignment{
			{SkillID: rec.ID, MachineID: "m1", ClientID: "codex", Enabled: true, DeployMode: apitypes.SkillDeployModeCopy},
			{SkillID: rec.ID, MachineID: "m2", ClientID: "cursor", Enabled: false},
		})
		if err != nil || ver3 != ver2+1 {
			t.Fatalf("BatchUpsertSkillAssignments failed: ver=%d err=%v", ver3, err)
		}
		list, err := st.ListSkillAssignments()
		if err != nil || len(list) != 3 {
			t.Fatalf("expected 3 assignments, got len=%d err=%v", len(list), err)
		}

		// 按复合键删除单条分配。
		ver4, err := st.DeleteSkillAssignmentByKey(rec.ID, "m2", "cursor", "", apitypes.SkillScopeGlobal, "")
		if err != nil || ver4 != ver3+1 {
			t.Fatalf("DeleteSkillAssignmentByKey failed: ver=%d err=%v", ver4, err)
		}

		// 删除技能应级联删除其剩余分配。
		ver5, err := st.DeleteSkillRecord(rec.ID)
		if err != nil || ver5 != ver4+1 {
			t.Fatalf("DeleteSkillRecord failed: ver=%d err=%v", ver5, err)
		}
		if _, err := st.GetSkillRecord(rec.ID); !errors.Is(err, ErrSkillNotFound) {
			t.Fatalf("expected ErrSkillNotFound after delete, got %v", err)
		}
		remAsg, err := st.ListSkillAssignments()
		if err != nil || len(remAsg) != 0 {
			t.Fatalf("expected 0 remaining assignments after cascade delete, got %d (err=%v)", len(remAsg), err)
		}
	})

	t.Run("PrivateSourcesSecretsAndSyncEnvelope", func(t *testing.T) {
		st := newStore(t)
		defer st.Close()
		st.SetMCPSecretKey("skills-store-master-key")

		// 准备 MCP 逻辑项目根路径与共享密钥（机级覆盖全局）。
		if _, _, err := st.UpsertMCPDeviceOverride(apitypes.MCPDeviceOverride{
			MachineID:    "m1",
			ProjectRoots: map[string]string{"core-api": "/work/core-api"},
		}); err != nil {
			t.Fatalf("UpsertMCPDeviceOverride failed: %v", err)
		}
		if _, _, err := st.UpsertMCPSecret(apitypes.MCPScopeGlobal, "CORP_GIT_TOKEN", "global git token", "glpat_global_123456"); err != nil {
			t.Fatalf("UpsertMCPSecret global failed: %v", err)
		}
		if _, _, err := st.UpsertMCPSecret("machine:m1", "CORP_GIT_TOKEN", "m1 git token", "glpat_m1_override_9999"); err != nil {
			t.Fatalf("UpsertMCPSecret machine failed: %v", err)
		}

		// 私有源 1：内联加密令牌。
		tok1 := "ghp_inline_private_token_abcd"
		src1, _, err := st.UpsertSkillSource(apitypes.SkillSource{
			ID:              "corp-inline",
			Name:            "Corp Inline Git",
			Kind:            apitypes.SkillSourceKindPrivateGit,
			RepoURL:         "https://git.corp.local/team/skills.git",
			AllowPrivateNet: true,
			Enabled:         true,
		}, &tok1)
		if err != nil {
			t.Fatalf("UpsertSkillSource src1 failed: %v", err)
		}
		if src1.AuthType != apitypes.SkillSourceAuthToken {
			t.Fatalf("expected auto auth_type=token, got %q", src1.AuthType)
		}

		// 更新元数据时 secretToken=nil 必须保留原有加密令牌。
		src1.Description = "Updated description"
		if _, _, err := st.UpsertSkillSource(src1, nil); err != nil {
			t.Fatalf("UpdateSkillSource preserve token failed: %v", err)
		}
		gotTok1, err := st.ResolveSkillSourceToken("corp-inline", "m1")
		if err != nil || gotTok1 != tok1 {
			t.Fatalf("ResolveSkillSourceToken mismatch: got=%q err=%v", gotTok1, err)
		}

		// 私有源 2：引用 MCP 密钥库 SecretName。
		if _, _, err := st.UpsertSkillSource(apitypes.SkillSource{
			ID:         "corp-vault",
			Name:       "Corp Vault Git",
			Kind:       apitypes.SkillSourceKindPrivateGit,
			RepoURL:    "https://gitlab.corp.local/ai/skills.git",
			AuthType:   apitypes.SkillSourceAuthToken,
			SecretName: "CORP_GIT_TOKEN",
			Enabled:    true,
		}, nil); err != nil {
			t.Fatalf("UpsertSkillSource src2 failed: %v", err)
		}

		// 放入全局技能 + m1 本机技能 + m2 本机技能。
		if _, _, err := st.UpsertSkillRecord(apitypes.SkillRecord{Slug: "shared-skill", Scope: apitypes.SkillScopeGlobal, Enabled: true}); err != nil {
			t.Fatalf("upsert shared skill: %v", err)
		}
		if _, _, err := st.UpsertSkillRecord(apitypes.SkillRecord{Slug: "m1-only", Scope: apitypes.SkillScopeDeviceLocal, MachineID: "m1", Enabled: true}); err != nil {
			t.Fatalf("upsert m1 skill: %v", err)
		}
		if _, _, err := st.UpsertSkillRecord(apitypes.SkillRecord{Slug: "m2-only", Scope: apitypes.SkillScopeDeviceLocal, MachineID: "m2", Enabled: true}); err != nil {
			t.Fatalf("upsert m2 skill: %v", err)
		}
		if _, _, err := st.UpsertSkillAssignment(apitypes.SkillAssignment{SkillID: "shared-skill", MachineID: "", ClientID: "claude-code", Enabled: true}); err != nil {
			t.Fatalf("upsert global assignment: %v", err)
		}
		if _, _, err := st.UpsertSkillAssignment(apitypes.SkillAssignment{SkillID: "shared-skill", MachineID: "m2", ClientID: "codex", Enabled: true}); err != nil {
			t.Fatalf("upsert m2 assignment: %v", err)
		}

		env1, err := st.BuildSkillSyncEnvelope("m1")
		if err != nil {
			t.Fatalf("BuildSkillSyncEnvelope(m1) failed: %v", err)
		}
		if len(env1.Skills) != 2 {
			t.Fatalf("expected 2 skills for m1 (global + m1-only), got %d: %+v", len(env1.Skills), env1.Skills)
		}
		if len(env1.Assignments) != 1 {
			t.Fatalf("expected 1 assignment for m1, got %d: %+v", len(env1.Assignments), env1.Assignments)
		}
		if env1.ProjectRoots["core-api"] != "/work/core-api" {
			t.Fatalf("expected project_roots reused from MCP device override, got %+v", env1.ProjectRoots)
		}
		if env1.ResolvedSecrets["skill_source:corp-inline"] != tok1 {
			t.Fatalf("expected inline source token in resolved_secrets, got %+v", env1.ResolvedSecrets)
		}
		if env1.ResolvedSecrets["CORP_GIT_TOKEN"] != "glpat_m1_override_9999" {
			t.Fatalf("expected machine-scoped secret override for m1, got %+v", env1.ResolvedSecrets)
		}
		if len(env1.ConfigHash) != 64 {
			t.Fatalf("expected 64-hex config_hash, got %q", env1.ConfigHash)
		}

		env2, err := st.BuildSkillSyncEnvelope("m2")
		if err != nil {
			t.Fatalf("BuildSkillSyncEnvelope(m2) failed: %v", err)
		}
		if env2.ResolvedSecrets["CORP_GIT_TOKEN"] != "glpat_global_123456" {
			t.Fatalf("expected global secret for m2, got %+v", env2.ResolvedSecrets)
		}

		// 校验危险 repo_url 被拦截。
		if _, _, err := st.UpsertSkillSource(apitypes.SkillSource{
			ID:      "bad-file",
			RepoURL: "file:///etc/passwd",
		}, nil); !errors.Is(err, ErrSkillInvalidInput) {
			t.Fatalf("expected file:// repo_url rejected, got %v", err)
		}
	})

	t.Run("ImportCommitAndMachineReport", func(t *testing.T) {
		st := newStore(t)
		defer st.Close()

		sha1 := strings.Repeat("1", 64)
		res, err := st.CommitSkillImport(apitypes.SkillImportCommitRequest{
			MachineID: "m1",
			Items: []apitypes.SkillImportCommitItem{
				{
					Record: apitypes.SkillRecord{
						Slug:    "imported-skill",
						Name:    "Imported Skill",
						Scope:   apitypes.SkillScopeGlobal,
						Enabled: true,
					},
					BundleSHA256: sha1,
					Assignments: []apitypes.SkillAssignment{
						{ClientID: "claude-code", Enabled: true},
					},
				},
			},
		})
		if err != nil {
			t.Fatalf("CommitSkillImport failed: %v", err)
		}
		if !res.OK || res.Created != 1 || res.Updated != 0 || res.Skipped != 0 || res.ConfigVersion != 2 {
			t.Fatalf("unexpected import result: %+v", res)
		}

		// 未设置 overwrite 时再次导入应跳过且不抬升版本号。
		res2, err := st.CommitSkillImport(apitypes.SkillImportCommitRequest{
			MachineID: "m1",
			Items: []apitypes.SkillImportCommitItem{
				{
					Record: apitypes.SkillRecord{
						Slug:    "imported-skill",
						Name:    "Changed Name",
						Scope:   apitypes.SkillScopeGlobal,
						Enabled: true,
					},
					Overwrite: false,
				},
			},
		})
		if err != nil {
			t.Fatalf("second CommitSkillImport failed: %v", err)
		}
		if res2.Skipped != 1 || res2.Conflict != 1 || res2.ConfigVersion != 2 {
			t.Fatalf("expected skipped=1 conflict=1 and unchanged version=2, got %+v", res2)
		}

		// 批量导入包含非法项 + 同名冲突项 + 合法后续项时，冲突与失败只隔离单条，后续项必须正常入库。
		res3, err := st.CommitSkillImport(apitypes.SkillImportCommitRequest{
			MachineID: "m1",
			Items: []apitypes.SkillImportCommitItem{
				{
					CandidateID: "bad-1",
					Record: apitypes.SkillRecord{
						Slug:  "../invalid",
						Scope: apitypes.SkillScopeGlobal,
					},
				},
				{
					CandidateID: "dup-1",
					Record: apitypes.SkillRecord{
						Slug:    "imported-skill",
						Name:    "Duplicate Conflict",
						Scope:   apitypes.SkillScopeGlobal,
						Enabled: true,
					},
					Overwrite: false,
				},
				{
					CandidateID: "ok-after-conflict",
					Record: apitypes.SkillRecord{
						Slug:    "after-conflict-skill",
						Name:    "After Conflict",
						Scope:   apitypes.SkillScopeGlobal,
						Enabled: true,
					},
					Assignments: []apitypes.SkillAssignment{
						{ClientID: "claude-code", Enabled: true},
					},
				},
			},
		})
		if err != nil {
			t.Fatalf("resilient batch CommitSkillImport failed: %v", err)
		}
		if !res3.OK || res3.Created != 1 || res3.Conflict != 1 || res3.Failed != 1 || res3.Skipped != 2 || len(res3.Items) != 3 {
			t.Fatalf("unexpected resilient batch result: %+v", res3)
		}
		if res3.Items[0].Status != apitypes.SkillImportItemStatusFailed ||
			res3.Items[1].Status != apitypes.SkillImportItemStatusConflict ||
			res3.Items[2].Status != apitypes.SkillImportItemStatusCreated {
			t.Fatalf("unexpected per-item statuses: %+v", res3.Items)
		}

		// 设备状态上报不抬升配置版本号，但返回最新版本号供监测端追平。
		now := time.Now().UTC()
		repVer, err := st.ApplySkillReport(apitypes.SkillReportRequest{
			MachineID:   "m1",
			MachineName: "Dev-Linux",
			Platform:    "linux",
			ReportedAt:  now,
			Status: apitypes.SkillMachineStatus{
				SyncState:         apitypes.SkillSyncStateConflict,
				ConfigVersion:     1,
				CentralStoreDir:   "/home/dev/.qingya/skills",
				ManagedSkillCount: 1,
				DeployedCount:     1,
				Conflicts: []apitypes.SkillConflict{
					{
						ID:         "c1",
						SkillSlug:  "imported-skill",
						ClientID:   "claude-code",
						TargetPath: "/home/dev/.claude/skills/imported-skill",
						Kind:       apitypes.SkillConflictKindManagedDirty,
						State:      apitypes.SkillTargetStateManagedDirty,
					},
				},
			},
		})
		if err != nil {
			t.Fatalf("ApplySkillReport failed: %v", err)
		}
		if repVer != res3.ConfigVersion {
			t.Fatalf("expected latest config_version=%d returned, got %d", res3.ConfigVersion, repVer)
		}

		ms, err := st.GetSkillMachineStatus("m1")
		if err != nil {
			t.Fatalf("GetSkillMachineStatus failed: %v", err)
		}
		if !ms.Online || ms.ConflictCount != 1 || ms.MachineName != "Dev-Linux" {
			t.Fatalf("unexpected machine status: %+v", ms)
		}
		ov, err := st.ListSkillMachines()
		if err != nil || ov.ConfigVersion != res3.ConfigVersion || len(ov.Machines) != 1 {
			t.Fatalf("unexpected machines overview: %+v err=%v", ov, err)
		}

		// 删除设备后，技能状态与设备级分配应一并清理且不再出现在设备列表中（全局技能本身保留）。
		if err := st.DeleteMachine("m1"); err != nil {
			t.Fatalf("DeleteMachine m1 failed: %v", err)
		}
		ovAfterDel, err := st.ListSkillMachines()
		if err != nil || len(ovAfterDel.Machines) != 0 {
			t.Fatalf("expected deleted machine excluded from ListSkillMachines, got %+v err=%v", ovAfterDel, err)
		}
		if _, err := st.GetSkillMachineStatus("m1"); !errors.Is(err, ErrSkillNotFound) {
			t.Fatalf("expected ErrSkillNotFound after DeleteMachine, got %v", err)
		}
		snapAfterDel, err := st.GetSkillConfigSnapshot()
		if err != nil || len(snapAfterDel.Machines) != 0 {
			t.Fatalf("expected deleted machine excluded from GetSkillConfigSnapshot, got %+v err=%v", snapAfterDel.Machines, err)
		}
		for _, a := range snapAfterDel.Assignments {
			if a.MachineID == "m1" {
				t.Fatalf("expected assignments for deleted machine m1 removed, found %+v", a)
			}
		}
	})

	t.Run("ImportScopeNormalizationAndClearMachineOverrides", func(t *testing.T) {
		st := newStore(t)
		defer st.Close()

		// 1. 兼容旧版监测端：全局/项目技能导入时携带导入机 machine_id 应自动归一为通配，仅本机技能保留 machine_id。
		res, err := st.CommitSkillImport(apitypes.SkillImportCommitRequest{
			MachineID: "m1",
			Items: []apitypes.SkillImportCommitItem{
				{
					Record: apitypes.SkillRecord{
						Slug:    "global-imported",
						Name:    "Global Imported",
						Scope:   apitypes.SkillScopeGlobal,
						Enabled: true,
					},
					Assignments: []apitypes.SkillAssignment{
						{MachineID: "m1", ClientID: "antigravity", Scope: apitypes.SkillScopeGlobal, Enabled: true},
					},
				},
				{
					Record: apitypes.SkillRecord{
						Slug:      "local-imported",
						Name:      "Local Imported",
						Scope:     apitypes.SkillScopeDeviceLocal,
						MachineID: "m1",
						Enabled:   true,
					},
					Assignments: []apitypes.SkillAssignment{
						{MachineID: "", ClientID: "antigravity", Scope: apitypes.SkillScopeGlobal, Enabled: true},
					},
				},
			},
		})
		if err != nil || res.Created != 2 {
			t.Fatalf("CommitSkillImport failed: res=%+v err=%v", res, err)
		}
		asgs, err := st.ListSkillAssignments()
		if err != nil {
			t.Fatalf("ListSkillAssignments failed: %v", err)
		}
		bySkill := make(map[string]apitypes.SkillAssignment, len(asgs))
		for _, a := range asgs {
			bySkill[a.SkillID] = a
		}
		if a, ok := bySkill["global-imported"]; !ok || a.MachineID != "" {
			t.Fatalf("expected global imported assignment normalized to wildcard, got %+v", bySkill["global-imported"])
		}
		localID := DefaultSkillRecordID(apitypes.SkillScopeDeviceLocal, "m1", "", "local-imported")
		if a, ok := bySkill[localID]; !ok || a.MachineID != "m1" {
			t.Fatalf("expected device_local imported assignment bound to m1, got %+v", bySkill[localID])
		}

		// 2. 写通配规则并开启 ClearMachineOverrides 时，同维度旧单机覆写应被原子清理，其他代理/技能不受影响。
		if _, _, err := st.UpsertSkillAssignment(apitypes.SkillAssignment{
			SkillID:   "global-imported",
			MachineID: "m1",
			ClientID:  "antigravity",
			Scope:     apitypes.SkillScopeGlobal,
			Enabled:   true,
		}); err != nil {
			t.Fatalf("seed legacy m1 override failed: %v", err)
		}
		if _, _, err := st.UpsertSkillAssignment(apitypes.SkillAssignment{
			SkillID:   "global-imported",
			MachineID: "m1",
			ClientID:  "codex",
			Scope:     apitypes.SkillScopeGlobal,
			Enabled:   true,
		}); err != nil {
			t.Fatalf("seed unrelated codex override failed: %v", err)
		}
		saved, _, err := st.UpsertSkillAssignment(apitypes.SkillAssignment{
			SkillID:               "global-imported",
			MachineID:             "",
			ClientID:              "antigravity",
			Scope:                 apitypes.SkillScopeGlobal,
			Enabled:               false,
			ClearMachineOverrides: true,
		})
		if err != nil || saved.Enabled || saved.ClearMachineOverrides {
			t.Fatalf("expected wildcard saved with enabled=false, got %+v err=%v", saved, err)
		}
		afterSingle, err := st.ListSkillAssignments()
		if err != nil {
			t.Fatalf("ListSkillAssignments after single clear failed: %v", err)
		}
		codexKept := false
		for _, a := range afterSingle {
			if a.SkillID == "global-imported" && a.ClientID == "antigravity" && a.MachineID != "" {
				t.Fatalf("expected legacy m1 antigravity override removed, still found %+v", a)
			}
			if a.SkillID == "global-imported" && a.ClientID == "codex" && a.MachineID == "m1" {
				codexKept = true
			}
		}
		if !codexKept {
			t.Fatalf("expected unrelated codex m1 override preserved, got %+v", afterSingle)
		}

		// 3. 批量写入同样原子清理同维度旧单机覆写。
		if _, err := st.BatchUpsertSkillAssignments([]apitypes.SkillAssignment{
			{
				SkillID:               "global-imported",
				MachineID:             "",
				ClientID:              "codex",
				Scope:                 apitypes.SkillScopeGlobal,
				Enabled:               false,
				ClearMachineOverrides: true,
			},
		}); err != nil {
			t.Fatalf("BatchUpsertSkillAssignments clear overrides failed: %v", err)
		}
		afterBatch, err := st.ListSkillAssignments()
		if err != nil {
			t.Fatalf("ListSkillAssignments after batch clear failed: %v", err)
		}
		for _, a := range afterBatch {
			if a.SkillID == "global-imported" && a.ClientID == "codex" && a.MachineID != "" {
				t.Fatalf("expected legacy m1 codex override removed by batch, still found %+v", a)
			}
		}
	})
}

func TestSkillStoreSQLite(t *testing.T) {
	runSkillStoreSuite(t, func(t *testing.T) Store {
		st, err := NewSQLite(filepath.Join(t.TempDir(), "skills_test.db"))
		if err != nil {
			t.Fatalf("NewSQLite failed: %v", err)
		}
		return st
	})
}

func TestSkillStoreMemory(t *testing.T) {
	runSkillStoreSuite(t, func(t *testing.T) Store {
		return NewMemory(50)
	})
}

func TestSQLiteSkillSourceTokenEncryptedAtRestAndDBDir(t *testing.T) {
	dir := t.TempDir()
	st, err := NewSQLite(filepath.Join(dir, "encrypted_skills.db"))
	if err != nil {
		t.Fatalf("NewSQLite failed: %v", err)
	}
	defer st.Close()
	st.SetMCPSecretKey("super-secret-master-key")

	if gotDir := st.DBDir(); filepath.Clean(gotDir) != filepath.Clean(dir) {
		t.Fatalf("DBDir() = %q, want %q", gotDir, dir)
	}

	plainToken := "ghp_plaintext_must_not_appear_in_sqlite_987654"
	if _, _, err := st.UpsertSkillSource(apitypes.SkillSource{
		ID:      "private-corp",
		Name:    "Private Corp",
		Kind:    apitypes.SkillSourceKindPrivateGit,
		RepoURL: "https://git.example.com/org/skills.git",
		Enabled: true,
	}, &plainToken); err != nil {
		t.Fatalf("UpsertSkillSource failed: %v", err)
	}

	var rawJSON, nonce, ct string
	if err := st.db.QueryRow(`SELECT source_json, token_nonce, token_ciphertext FROM skill_sources WHERE id = 'private-corp'`).
		Scan(&rawJSON, &nonce, &ct); err != nil {
		t.Fatalf("query raw skill_sources failed: %v", err)
	}
	if strings.Contains(rawJSON, plainToken) || strings.Contains(ct, plainToken) || nonce == "" || ct == "" {
		t.Fatalf("expected encrypted token at rest without plaintext leakage: rawJSON=%q nonceLen=%d ctLen=%d", rawJSON, len(nonce), len(ct))
	}

	got, err := st.ResolveSkillSourceToken("private-corp", "")
	if err != nil || got != plainToken {
		t.Fatalf("ResolveSkillSourceToken failed: got=%q err=%v", got, err)
	}
}
