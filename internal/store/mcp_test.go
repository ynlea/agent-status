package store

import (
	"encoding/base64"
	"errors"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/ynlea/agent-status/pkg/apitypes"
)

func TestMCPCryptoRoundTripTamperAndMasking(t *testing.T) {
	// 空密钥材料必须返回显式错误。
	if _, err := DeriveMCPMasterKey(""); !errors.Is(err, ErrMCPSecretKeyNotSet) {
		t.Fatalf("expected ErrMCPSecretKeyNotSet for empty ikm, got %v", err)
	}
	if _, _, err := EncryptMCPSecret(nil, "aad", "secret"); !errors.Is(err, ErrMCPSecretKeyNotSet) {
		t.Fatalf("expected ErrMCPSecretKeyNotSet for nil key, got %v", err)
	}

	k1, err := DeriveMCPMasterKey("test-master-secret-key")
	if err != nil || len(k1) != 32 {
		t.Fatalf("DeriveMCPMasterKey failed: len=%d err=%v", len(k1), err)
	}
	k1Again, err := DeriveMCPMasterKey("test-master-secret-key")
	if err != nil || string(k1) != string(k1Again) {
		t.Fatalf("DeriveMCPMasterKey not deterministic")
	}
	k2, err := DeriveMCPMasterKey("another-master-secret-key")
	if err != nil || string(k1) == string(k2) {
		t.Fatalf("different IKMs should derive different master keys")
	}

	aad := mcpSecretAAD("global", "GITHUB_TOKEN")
	plain := "ghp_1234567890abcdefghijklmnop"
	nonce1, ct1, err := EncryptMCPSecret(k1, aad, plain)
	if err != nil {
		t.Fatalf("EncryptMCPSecret failed: %v", err)
	}
	nonce2, ct2, err := EncryptMCPSecret(k1, aad, plain)
	if err != nil {
		t.Fatalf("second EncryptMCPSecret failed: %v", err)
	}
	if nonce1 == nonce2 || ct1 == ct2 {
		t.Fatalf("expected unique random nonce & ciphertext per write")
	}

	got, err := DecryptMCPSecret(k1, aad, nonce1, ct1)
	if err != nil || got != plain {
		t.Fatalf("DecryptMCPSecret mismatch: got=%q err=%v", got, err)
	}

	// 篡改密文必须校验失败。
	rawCT, _ := base64.StdEncoding.DecodeString(ct1)
	rawCT[0] ^= 0xff
	tamperedCT := base64.StdEncoding.EncodeToString(rawCT)
	if _, err := DecryptMCPSecret(k1, aad, nonce1, tamperedCT); err == nil {
		t.Fatalf("expected error on tampered ciphertext")
	}

	// 更换 AAD（模拟跨行/跨列密文移植攻击）必须校验失败。
	if _, err := DecryptMCPSecret(k1, mcpSecretAAD("machine:m1", "GITHUB_TOKEN"), nonce1, ct1); err == nil {
		t.Fatalf("expected error on mismatched AAD")
	}
	if _, err := DecryptMCPSecret(k2, aad, nonce1, ct1); err == nil {
		t.Fatalf("expected error on wrong master key")
	}

	// MaskSecret 脱敏规则核验。
	maskCases := []struct {
		in   string
		want string
	}{
		{"a", "····"},
		{"abcd", "····"},
		{"1234567890", "···90"},
		{"qy_ent_0123456789abcdef0123456789abcdef", "qy_ent_···cdef"},
		{"sk-proj-1234567890abcd", "sk-···abcd"},
		{"ghp_1234567890wxyz", "ghp_···wxyz"},
		{"gho_1234567890wxyz", "gho_···wxyz"},
		{"github_pat_11AABBCCDD9988", "github_pat_···9988"},
		{"xoxb-1234567890-9999", "xoxb-···9999"},
		{"xoxp-1234567890-8888", "xoxp-···8888"},
		{"AIzaSyDummyKeyValue1234", "AIza···1234"},
		{"my_custom_long_token_7788", "my···7788"},
	}
	for _, tc := range maskCases {
		if got := MaskSecret(tc.in); got != tc.want {
			t.Errorf("MaskSecret(%q) = %q, want %q", tc.in, got, tc.want)
		}
	}

	// 入口令牌格式核验：qy_ent_<32-hex>。
	rawTok, hashTok, suf, err := GenerateMCPEntryToken()
	if err != nil {
		t.Fatalf("GenerateMCPEntryToken failed: %v", err)
	}
	if !strings.HasPrefix(rawTok, "qy_ent_") || len(rawTok) != 39 {
		t.Fatalf("unexpected entry token format: %q (len=%d)", rawTok, len(rawTok))
	}
	if len(hashTok) != 64 || suf != "···"+rawTok[len(rawTok)-4:] {
		t.Fatalf("unexpected token hash/suffix: hash=%q suffix=%q", hashTok, suf)
	}
}

func runMCPStoreSuite(t *testing.T, newStore func(t *testing.T) Store) {
	t.Run("SettingsAndUpstreamsAndProjects", func(t *testing.T) {
		st := newStore(t)
		defer st.Close()
		st.SetMCPSecretKey("unit-test-secret-key")

		if v := st.GetMCPConfigVersion(); v != 1 {
			t.Fatalf("expected initial config_version=1, got %d", v)
		}

		// 非法设置必须被拒绝。
		bad := apitypes.DefaultMCPGatewaySettings()
		bad.ToolNameBudget = 12
		if _, _, err := st.UpdateMCPSettings(bad); !errors.Is(err, ErrMCPInvalidInput) {
			t.Fatalf("expected invalid tool_name_budget error, got %v", err)
		}
		bad = apitypes.DefaultMCPGatewaySettings()
		bad.DefaultListenPort = 80
		if _, _, err := st.UpdateMCPSettings(bad); !errors.Is(err, ErrMCPInvalidInput) {
			t.Fatalf("expected invalid port error, got %v", err)
		}
		bad = apitypes.DefaultMCPGatewaySettings()
		bad.DrainTimeoutSec = 120
		if _, _, err := st.UpdateMCPSettings(bad); !errors.Is(err, ErrMCPInvalidInput) {
			t.Fatalf("expected invalid drain_timeout_sec error, got %v", err)
		}

		// 合法设置更新递增版本号，并自动确保默认全局入口令牌存在。
		good := apitypes.DefaultMCPGatewaySettings()
		good.ToolNameBudget = 48
		good.DefaultListenPort = 18791
		savedSettings, ver, err := st.UpdateMCPSettings(good)
		if err != nil || ver != 2 || savedSettings.ToolNameBudget != 48 {
			t.Fatalf("UpdateMCPSettings failed: saved=%+v ver=%d err=%v", savedSettings, ver, err)
		}
		tokens, err := st.ListMCPEntryTokens()
		if err != nil || len(tokens) != 1 || !tokens[0].IsDefault || tokens[0].Token != "" {
			t.Fatalf("expected 1 auto-created default token without plaintext, got %+v err=%v", tokens, err)
		}

		// 拒绝 Docker 托管运行时。
		if _, _, err := st.UpsertMCPUpstream(apitypes.MCPUpstreamTemplate{
			ID:        "bad-docker",
			Transport: apitypes.MCPTransportStreamableHTTP,
			URL:       "http://127.0.0.1:9000/mcp",
			Enabled:   true,
			Managed: &apitypes.MCPManagedProcessConfig{
				Enabled: true,
				Runtime: "docker",
				Command: "docker",
			},
		}); !errors.Is(err, ErrMCPInvalidInput) {
			t.Fatalf("expected docker runtime rejection, got %v", err)
		}

		// 新增全局模板并挂载工具覆写，验证删除模板时级联清理孤立工具覆写。
		up, ver, err := st.UpsertMCPUpstream(apitypes.MCPUpstreamTemplate{
			ID:        "github",
			Scope:     apitypes.MCPScopeGlobal,
			Title:     "GitHub",
			Transport: apitypes.MCPTransportStreamableHTTP,
			URL:       "https://api.githubcopilot.com/mcp/",
			Headers:   map[string]string{"Authorization": "Bearer ${secret:GITHUB_TOKEN}"},
			Enabled:   true,
		})
		if err != nil || up.ID != "github" || ver != 3 {
			t.Fatalf("UpsertMCPUpstream failed: up=%+v ver=%d err=%v", up, ver, err)
		}
		if _, _, err := st.UpsertMCPToolOverride(apitypes.MCPToolOverride{
			ServiceID:        "global/github",
			OriginalToolName: "create_issue",
			ScopeType:        apitypes.MCPOverrideScopeDefault,
			AliasSuffix:      "new_issue",
			Description:      "Create a GitHub issue",
		}); err != nil {
			t.Fatalf("UpsertMCPToolOverride failed: %v", err)
		}
		if _, err := st.DeleteMCPUpstream("global", "github"); err != nil {
			t.Fatalf("DeleteMCPUpstream failed: %v", err)
		}
		ovList, err := st.ListMCPToolOverrides("global/github")
		if err != nil || len(ovList) != 0 {
			t.Fatalf("expected orphaned tool_overrides to be deleted, got %+v err=%v", ovList, err)
		}

		// 项目 CRUD（包含下划线项目名，校验不会误删 myXproj 的工具覆写）。
		p1, _, err := st.UpsertMCPProject(apitypes.MCPProject{
			ID:          "my_proj",
			Name:        "My Project",
			Description: "Repo A",
			Upstreams: []apitypes.MCPUpstreamTemplate{
				{ID: "docs", Transport: apitypes.MCPTransportSSE, URL: "http://127.0.0.1:7001/sse", Enabled: true},
			},
		})
		if err != nil || len(p1.Upstreams) != 1 || p1.Upstreams[0].Scope != "my_proj" {
			t.Fatalf("UpsertMCPProject p1 failed: %+v err=%v", p1, err)
		}
		if _, _, err := st.UpsertMCPProject(apitypes.MCPProject{
			ID:   "myxproj",
			Name: "Sibling Project",
			Upstreams: []apitypes.MCPUpstreamTemplate{
				{ID: "docs", Transport: apitypes.MCPTransportSSE, URL: "http://127.0.0.1:7002/sse", Enabled: true},
			},
		}); err != nil {
			t.Fatalf("UpsertMCPProject p2 failed: %v", err)
		}
		// 更新项目元数据且省略 Upstreams（nil）时，保留已有项目上游。
		p1Updated, _, err := st.UpsertMCPProject(apitypes.MCPProject{
			ID:   "my_proj",
			Name: "My Project Renamed",
		})
		if err != nil || len(p1Updated.Upstreams) != 1 {
			t.Fatalf("expected existing project upstreams preserved when Upstreams is nil, got %+v err=%v", p1Updated, err)
		}

		// 两个项目各自绑定工具覆写；删除 my_proj 不应误删 myxproj/docs 的覆写。
		_, _, _ = st.UpsertMCPToolOverride(apitypes.MCPToolOverride{
			ServiceID: "my_proj/docs", OriginalToolName: "search", ScopeType: "default", AliasSuffix: "find",
		})
		_, _, _ = st.UpsertMCPToolOverride(apitypes.MCPToolOverride{
			ServiceID: "myxproj/docs", OriginalToolName: "search", ScopeType: "default", AliasSuffix: "find2",
		})
		if _, err := st.DeleteMCPProject("my_proj"); err != nil {
			t.Fatalf("DeleteMCPProject failed: %v", err)
		}
		remOverrides, _ := st.ListMCPToolOverrides("")
		if len(remOverrides) != 1 || remOverrides[0].ServiceID != "myxproj/docs" {
			t.Fatalf("expected myxproj/docs override preserved, got %+v", remOverrides)
		}
	})

	t.Run("SecretsTokensSyncAndDeviceOverrides", func(t *testing.T) {
		st := newStore(t)
		defer st.Close()
		st.SetMCPSecretKey("sync-master-key")

		// 设备覆写必须强制回环地址。
		if _, _, err := st.UpsertMCPDeviceOverride(apitypes.MCPDeviceOverride{
			MachineID:  "linux-headless",
			ListenHost: "0.0.0.0",
		}); !errors.Is(err, ErrMCPInvalidInput) {
			t.Fatalf("expected non-loopback listen_host rejection, got %v", err)
		}
		port := 19888
		ov, _, err := st.UpsertMCPDeviceOverride(apitypes.MCPDeviceOverride{
			MachineID:    "linux-headless",
			ListenHost:   "127.0.0.1",
			ListenPort:   &port,
			ProjectRoots: map[string]string{"web-app": "/srv/web-app"},
			LocalUpstreams: []apitypes.MCPUpstreamTemplate{
				{ID: "fs", Transport: apitypes.MCPTransportStdio, Command: "npx", Args: []string{"-y", "@modelcontextprotocol/server-filesystem"}, Enabled: true},
			},
		})
		if err != nil || ov.ListenPort == nil || *ov.ListenPort != 19888 || len(ov.LocalUpstreams) != 1 {
			t.Fatalf("UpsertMCPDeviceOverride failed: %+v err=%v", ov, err)
		}
		// 未配置过的设备返回零值对象（带 machine_id）。
		emptyOv, err := st.GetMCPDeviceOverride("unknown-dev")
		if err != nil || emptyOv.MachineID != "unknown-dev" || emptyOv.ListenPort != nil {
			t.Fatalf("unexpected zero override: %+v err=%v", emptyOv, err)
		}

		// 批量更新全局与单机本机上游的代理可见性（仅触发一次版本递增）。
		if _, _, err := st.UpsertMCPUpstream(apitypes.MCPUpstreamTemplate{
			ID:        "docs",
			Scope:     apitypes.MCPScopeGlobal,
			Transport: apitypes.MCPTransportStreamableHTTP,
			URL:       "https://docs.example.com/mcp",
			Enabled:   true,
		}); err != nil {
			t.Fatalf("seed global upstream for batch visibility failed: %v", err)
		}
		verBefore := st.GetMCPConfigVersion()
		batchRes, err := st.BatchUpdateMCPAgentVisibility(apitypes.MCPAgentVisibilityBatchRequest{
			ClientID: "Claude Code",
			Items: []apitypes.MCPAgentVisibilityBatchItem{
				{Scope: apitypes.MCPScopeGlobal, UpstreamID: "docs", Enabled: false},
				{Scope: "device_local", MachineID: "linux-headless", UpstreamID: "fs", Enabled: false},
			},
		})
		if err != nil {
			t.Fatalf("BatchUpdateMCPAgentVisibility failed: %v", err)
		}
		if !batchRes.OK || batchRes.Version != verBefore+1 || len(batchRes.UpdatedUpstreams) != 1 || len(batchRes.UpdatedOverrides) != 1 {
			t.Fatalf("unexpected batchRes: %+v (verBefore=%d)", batchRes, verBefore)
		}
		if len(batchRes.UpdatedUpstreams[0].Agents.Deny) != 1 || batchRes.UpdatedUpstreams[0].Agents.Deny[0] != "claude-code" {
			t.Fatalf("expected global docs denied for claude-code, got %+v", batchRes.UpdatedUpstreams[0].Agents)
		}
		if len(batchRes.UpdatedOverrides[0].LocalUpstreams) != 1 || len(batchRes.UpdatedOverrides[0].LocalUpstreams[0].Agents.Deny) != 1 || batchRes.UpdatedOverrides[0].LocalUpstreams[0].Agents.Deny[0] != "claude-code" {
			t.Fatalf("expected local fs denied for claude-code, got %+v", batchRes.UpdatedOverrides[0].LocalUpstreams)
		}

		// 全局与机级密钥：列表脱敏，同步包解密且机级覆盖全局。
		gMeta, _, err := st.UpsertMCPSecret("global", "API_KEY", "global key", "sk-global-1234567890abcd")
		if err != nil || gMeta.MaskedHint != "sk-···abcd" || !gMeta.HasValue {
			t.Fatalf("UpsertMCPSecret global failed: %+v err=%v", gMeta, err)
		}
		_, _, err = st.UpsertMCPSecret("machine:linux-headless", "API_KEY", "device override", "sk-device-9999999999wxyz")
		if err != nil {
			t.Fatalf("UpsertMCPSecret machine failed: %v", err)
		}
		_, _, err = st.UpsertMCPSecret("global", "SHARED_ONLY", "", "ghp_shared_secret_5566")
		if err != nil {
			t.Fatalf("UpsertMCPSecret shared failed: %v", err)
		}

		// 令牌生命周期：创建、列表脱敏、更新、轮换、查看明文、禁止删除最后一个全局令牌。
		defTok, _, created, err := st.EnsureDefaultMCPEntryToken()
		if err != nil || !created || defTok.Token == "" {
			t.Fatalf("EnsureDefaultMCPEntryToken failed: tok=%+v created=%v err=%v", defTok, created, err)
		}
		// 启用状态下删除唯一全局令牌必须返回冲突。
		if _, err := st.DeleteMCPEntryToken(defTok.ID); !errors.Is(err, ErrMCPConflict) {
			t.Fatalf("expected ErrMCPConflict deleting last global token, got %v", err)
		}
		mTok, _, err := st.CreateMCPEntryToken(apitypes.MCPEntryTokenUpsertRequest{
			Name:       "headless-claude",
			ClientKind: "claude-code",
			MachineID:  "linux-headless",
		}, false)
		if err != nil || mTok.Token == "" {
			t.Fatalf("CreateMCPEntryToken machine failed: %+v err=%v", mTok, err)
		}
		otherTok, _, err := st.CreateMCPEntryToken(apitypes.MCPEntryTokenUpsertRequest{
			Name:      "other-box",
			MachineID: "mac-other",
		}, false)
		if err != nil {
			t.Fatalf("CreateMCPEntryToken other failed: %v", err)
		}
		rotated, _, err := st.RotateMCPEntryToken(mTok.ID)
		if err != nil || rotated.Token == "" || rotated.Token == mTok.Token {
			t.Fatalf("RotateMCPEntryToken failed: %+v err=%v", rotated, err)
		}
		revealed, err := st.RevealMCPEntryToken(mTok.ID)
		if err != nil || revealed.Token != rotated.Token {
			t.Fatalf("RevealMCPEntryToken mismatch: got=%q want=%q err=%v", revealed.Token, rotated.Token, err)
		}

		// 快照绝不暴露任何明文。
		snap, err := st.GetMCPConfigSnapshot()
		if err != nil {
			t.Fatalf("GetMCPConfigSnapshot failed: %v", err)
		}
		for _, tok := range snap.EntryTokens {
			if tok.Token != "" {
				t.Fatalf("snapshot leaked plaintext entry token: %+v", tok)
			}
		}

		// 同步包仅下发适用本机的令牌，并解密合并密钥。
		env, err := st.BuildMCPSyncEnvelope("linux-headless")
		if err != nil {
			t.Fatalf("BuildMCPSyncEnvelope failed: %v", err)
		}
		if env.ConfigHash == "" {
			t.Fatalf("expected non-empty ConfigHash")
		}
		if env.ResolvedSecrets["API_KEY"] != "sk-device-9999999999wxyz" {
			t.Fatalf("expected machine secret override, got %q", env.ResolvedSecrets["API_KEY"])
		}
		if env.ResolvedSecrets["SHARED_ONLY"] != "ghp_shared_secret_5566" {
			t.Fatalf("expected global secret inherited, got %q", env.ResolvedSecrets["SHARED_ONLY"])
		}
		if len(env.EntryTokens) != 2 {
			t.Fatalf("expected 2 tokens for linux-headless (global + machine), got %d", len(env.EntryTokens))
		}
		for _, tok := range env.EntryTokens {
			if tok.ID == otherTok.ID {
				t.Fatalf("sync envelope leaked another machine's token")
			}
			if !strings.HasPrefix(tok.Token, "qy_ent_") {
				t.Fatalf("sync envelope missing decrypted token plaintext: %+v", tok)
			}
		}
	})

	t.Run("ImportCommitTelemetryAnalyticsAndCascadeDelete", func(t *testing.T) {
		st := newStore(t)
		defer st.Close()
		st.SetMCPSecretKey("import-and-calls-key")

		// 原子提交导入。
		impRes, err := st.CommitMCPImport(apitypes.MCPImportCommitRequest{
			MachineID: "dev-1",
			GlobalUpstreams: []apitypes.MCPUpstreamTemplate{
				{ID: "linear", Transport: apitypes.MCPTransportStreamableHTTP, URL: "https://mcp.linear.app/mcp", Enabled: true},
			},
			ProjectUpstreams: []apitypes.MCPUpstreamTemplate{
				{ID: "pg", Scope: "billing", Transport: apitypes.MCPTransportStdio, Command: "uvx", Args: []string{"mcp-postgres"}, Enabled: true},
			},
			DeviceLocalUpstreams: []apitypes.MCPUpstreamTemplate{
				{ID: "local-fs", Transport: apitypes.MCPTransportStdio, Command: "npx", Args: []string{"fs"}, Enabled: true},
			},
			Secrets: []apitypes.MCPImportCommitSecret{
				{Name: "LINEAR_KEY", Scope: "global", Value: "lin_api_1234567890abcd"},
			},
		})
		if err != nil || !impRes.OK || impRes.Created != 3 || impRes.SecretsCreated != 1 {
			t.Fatalf("CommitMCPImport failed: %+v err=%v", impRes, err)
		}
		// 重复导入（Overwrite=false）跳过冲突项且不报错。
		impDup, err := st.CommitMCPImport(apitypes.MCPImportCommitRequest{
			MachineID: "dev-1",
			Overwrite: false,
			GlobalUpstreams: []apitypes.MCPUpstreamTemplate{
				{ID: "linear", Transport: apitypes.MCPTransportStreamableHTTP, URL: "https://mcp.linear.app/mcp", Enabled: true},
			},
		})
		if err != nil || impDup.Skipped != 1 || impDup.Created != 0 {
			t.Fatalf("expected duplicate skipped on overwrite=false, got %+v err=%v", impDup, err)
		}

		// 完整运行态 + 调用摘要上报（验证 call_id 去重与心跳不覆盖详细目录）。
		now := time.Now().UTC().Truncate(time.Second)
		accepted, ver, err := st.ApplyMCPGatewayReport(apitypes.MCPGatewayReportRequest{
			MachineID:   "dev-1",
			MachineName: "Linux Box",
			Platform:    "linux",
			ReportedAt:  now,
			Summary: apitypes.MCPMachineSummary{
				Enabled:        true,
				State:          apitypes.MCPGatewayStateRunning,
				ListenAddr:     "127.0.0.1:18790",
				ActiveSessions: 2,
				UpstreamCount:  3,
			},
			Upstreams: []apitypes.MCPUpstreamRuntime{
				{ServiceID: "global/linear", Scope: "global", UpstreamID: "linear", Transport: "streamable_http", Status: "running", Health: "running", ExposedTools: 5, TotalTools: 5},
			},
			ActiveSessions: []apitypes.MCPActiveSession{
				{SessionID: "mcp-s1", ClientName: "Claude Code", ClientKind: "claude-code", AutoMode: true, ConnectedAt: now, LastActiveAt: now},
			},
			ClientStatuses: []apitypes.MCPClientSetupStatus{
				{Client: "claude-code", Format: "json", Supported: true, Installed: true, Configured: true},
			},
			Calls: []apitypes.MCPCallSummary{
				{CallID: "c1", SessionID: "mcp-s1", AgentSessionID: "agent-sess-42", ClientName: "Claude Code", ClientKind: "claude-code", ProjectID: "billing", UpstreamID: "linear", ServiceID: "global/linear", ToolName: "linear__list_issues", OriginalToolName: "list_issues", Status: apitypes.MCPCallStatusOK, DurationMs: 120, OccurredAt: now.Add(-2 * time.Minute)},
				{CallID: "c2", SessionID: "mcp-s1", AgentSessionID: "agent-sess-42", ClientName: "Claude Code", ClientKind: "claude-code", ProjectID: "billing", UpstreamID: "linear", ServiceID: "global/linear", ToolName: "linear__list_issues", OriginalToolName: "list_issues", Status: apitypes.MCPCallStatusToolError, DurationMs: 480, ErrorSummary: "rate limit", OccurredAt: now.Add(-1 * time.Minute)},
				{CallID: "c3", SessionID: "mcp-s2", AgentSessionID: "agent-sess-99", ClientName: "Cursor", ClientKind: "cursor", UpstreamID: "pg", ServiceID: "billing/pg", ToolName: "pg__query", Status: apitypes.MCPCallStatusBlocked, DurationMs: 5, OccurredAt: now.Add(-45 * 24 * time.Hour)},
			},
		})
		if err != nil || accepted != 3 || ver != impRes.ConfigVersion {
			t.Fatalf("ApplyMCPGatewayReport failed: accepted=%d ver=%d err=%v", accepted, ver, err)
		}
		// 重复上报同一批 call_id，去重后 accepted == 0。
		dupAccepted, _, err := st.ApplyMCPGatewayReport(apitypes.MCPGatewayReportRequest{
			MachineID: "dev-1",
			Summary:   apitypes.MCPMachineSummary{Enabled: true, State: apitypes.MCPGatewayStateRunning, ActiveSessions: 2},
			Calls: []apitypes.MCPCallSummary{
				{CallID: "c1", UpstreamID: "linear", ToolName: "linear__list_issues", Status: apitypes.MCPCallStatusOK},
			},
		})
		if err != nil || dupAccepted != 0 {
			t.Fatalf("expected 0 accepted on duplicate calls, got %d err=%v", dupAccepted, err)
		}

		// 心跳 ApplyReport 更新轻量摘要但不得覆盖 Upstreams / ClientStatuses。
		st.ApplyReport(apitypes.ReportRequest{
			MachineID:   "dev-1",
			MachineName: "Linux Box",
			Platform:    "linux",
			ReportedAt:  now.Add(time.Second),
			MCPGateway: &apitypes.MCPMachineSummary{
				Enabled:        true,
				State:          apitypes.MCPGatewayStateRunning,
				ActiveSessions: 4,
				InFlightCalls:  1,
			},
		})
		machines := st.ListMachines()
		if len(machines) != 1 || machines[0].MCPGateway == nil || machines[0].MCPGateway.ActiveSessions != 4 {
			t.Fatalf("expected Machine.MCPGateway populated from heartbeat, got %+v", machines)
		}
		detail, err := st.GetMCPMachineDetail("dev-1")
		if err != nil || detail.Summary.ActiveSessions != 4 || len(detail.Upstreams) != 1 || len(detail.ClientStatuses) != 1 {
			t.Fatalf("heartbeat should preserve upstreams/client_statuses: %+v err=%v", detail, err)
		}

		// 会话联动查询：用 session_id 传编程代理会话 ID（agent-sess-42）可精确命中。
		callsResp, err := st.ListMCPCalls(apitypes.MCPCallsQuery{
			SessionID: "agent-sess-42",
			Status:    apitypes.MCPCallStatusOK,
		})
		if err != nil || len(callsResp.Items) != 1 || callsResp.Counts.All != 2 || callsResp.Counts.OK != 1 || callsResp.Counts.ToolError != 1 {
			t.Fatalf("ListMCPCalls session linkage failed: %+v err=%v", callsResp, err)
		}

		// 分布统计：按 tool 与按 project 分组。
		ana, err := st.MCPAnalytics(apitypes.MCPAnalyticsQuery{
			SessionID: "agent-sess-42",
			GroupBy:   "tool",
		})
		if err != nil || ana.Counts.All != 2 || len(ana.Groups) != 1 || ana.Groups[0].Key != "linear__list_issues" || ana.Groups[0].ErrorCount != 1 || ana.Groups[0].AvgDurationMs != 300 || ana.Groups[0].P95DurationMs != 480 {
			t.Fatalf("MCPAnalytics tool failed: %+v err=%v", ana, err)
		}

		// Cleanup 应按保留天数自动清理超过 30 天的旧调用 c3。
		st.Cleanup(86400, 100, 0)
		afterCleanup, err := st.ListMCPCalls(apitypes.MCPCallsQuery{MachineID: "dev-1"})
		if err != nil || afterCleanup.Total != 2 {
			t.Fatalf("expected old call c3 pruned by Cleanup, got total=%d err=%v", afterCleanup.Total, err)
		}

		// 准备 dev-1 专属密钥与令牌，随后 DeleteMachine 验证彻底级联删除，但不影响全局密钥。
		_, _, _ = st.UpsertMCPSecret("machine:dev-1", "DEV_ONLY", "", "dev-secret-99999")
		_, _, _ = st.CreateMCPEntryToken(apitypes.MCPEntryTokenUpsertRequest{Name: "dev1-tok", MachineID: "dev-1"}, false)
		if err := st.DeleteMachine("dev-1"); err != nil {
			t.Fatalf("DeleteMachine failed: %v", err)
		}
		if _, err := st.GetMCPMachineDetail("dev-1"); !errors.Is(err, ErrMCPNotFound) {
			t.Fatalf("expected dev-1 deleted from MCP detail, got %v", err)
		}
		devCalls, _ := st.ListMCPCalls(apitypes.MCPCallsQuery{MachineID: "dev-1"})
		if devCalls.Total != 0 {
			t.Fatalf("expected dev-1 calls deleted, got %d", devCalls.Total)
		}
		devSecrets, _ := st.ListMCPSecrets("machine:dev-1")
		if len(devSecrets) != 0 {
			t.Fatalf("expected dev-1 secrets deleted, got %+v", devSecrets)
		}
		globalSecrets, _ := st.ListMCPSecrets("global")
		if len(globalSecrets) != 1 || globalSecrets[0].Name != "LINEAR_KEY" {
			t.Fatalf("expected global secret preserved after DeleteMachine, got %+v", globalSecrets)
		}
		remTokens, _ := st.ListMCPEntryTokens()
		for _, tok := range remTokens {
			if tok.MachineID == "dev-1" {
				t.Fatalf("expected dev-1 entry token deleted, still found %+v", tok)
			}
		}
	})
}

func TestMCPStoreSQLite(t *testing.T) {
	runMCPStoreSuite(t, func(t *testing.T) Store {
		st, err := NewSQLite(filepath.Join(t.TempDir(), "mcp.db"))
		if err != nil {
			t.Fatalf("NewSQLite failed: %v", err)
		}
		return st
	})
}

func TestMCPStoreMemory(t *testing.T) {
	runMCPStoreSuite(t, func(t *testing.T) Store {
		return NewMemory(100)
	})
}

// TestSQLiteMCPSecretEncryptedAtRest 验证 SQLite 磁盘表中绝不落盘任何密钥与入口令牌明文。
func TestSQLiteMCPSecretEncryptedAtRest(t *testing.T) {
	st, err := NewSQLite(filepath.Join(t.TempDir(), "at_rest.db"))
	if err != nil {
		t.Fatalf("NewSQLite failed: %v", err)
	}
	defer st.Close()
	st.SetMCPSecretKey("at-rest-key")

	plainSecret := "sk-super-secret-plaintext-value-998877"
	if _, _, err := st.UpsertMCPSecret("global", "OPENAI_API_KEY", "test", plainSecret); err != nil {
		t.Fatalf("UpsertMCPSecret failed: %v", err)
	}
	tok, _, err := st.CreateMCPEntryToken(apitypes.MCPEntryTokenUpsertRequest{Name: "claude"}, false)
	if err != nil {
		t.Fatalf("CreateMCPEntryToken failed: %v", err)
	}

	var nonce, ct, hint string
	if err := st.db.QueryRow(`SELECT nonce, ciphertext, masked_hint FROM mcp_secrets WHERE scope='global' AND name='OPENAI_API_KEY'`).Scan(&nonce, &ct, &hint); err != nil {
		t.Fatalf("query mcp_secrets failed: %v", err)
	}
	if strings.Contains(ct, plainSecret) || strings.Contains(hint, plainSecret) || nonce == "" || ct == "" {
		t.Fatalf("secret not properly encrypted at rest: hint=%q ct=%q", hint, ct)
	}

	var tokNonce, tokCT, tokHash string
	if err := st.db.QueryRow(`SELECT token_nonce, token_ciphertext, token_hash FROM mcp_entry_tokens WHERE id=?`, tok.ID).Scan(&tokNonce, &tokCT, &tokHash); err != nil {
		t.Fatalf("query mcp_entry_tokens failed: %v", err)
	}
	if strings.Contains(tokCT, tok.Token) || strings.Contains(tokHash, tok.Token) || tokNonce == "" || tokCT == "" {
		t.Fatalf("entry token not properly encrypted at rest")
	}
}
