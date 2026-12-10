package mcp

import (
	"os"
	"path/filepath"
	"testing"

	"github.com/ynlea/agent-status/pkg/apitypes"
)

func TestEffectiveConfigLayeringLoopbackAndExpansion(t *testing.T) {
	port := 19876
	disabled := false
	overrideCmd := "/opt/custom/bin"
	overrideURL := "http://127.0.0.1:9999/mcp"

	env := &apitypes.MCPConfigSyncEnvelope{
		Version:   7,
		MachineID: "mac-1",
		Settings:  apitypes.DefaultMCPGatewaySettings(),
		Upstreams: []apitypes.MCPUpstreamTemplate{
			{
				ID:        "docs",
				Scope:     apitypes.MCPScopeGlobal,
				Transport: apitypes.MCPTransportStreamableHTTP,
				URL:       "https://docs.example.com/mcp",
				Headers: map[string]string{
					"Authorization": "Bearer ${secret:DOCS_TOKEN}",
					"X-Remove":      "gone",
				},
				Enabled: true,
			},
			{
				ID:        "fs",
				Scope:     apitypes.MCPScopeGlobal,
				Transport: apitypes.MCPTransportStdio,
				Command:   "fs-mcp",
				Env: map[string]string{
					"KEEP":   "1",
					"REMOVE": "2",
				},
				Enabled: true,
			},
		},
		Projects: []apitypes.MCPProject{
			{
				ID:   "alpha",
				Name: "Alpha App",
				Upstreams: []apitypes.MCPUpstreamTemplate{
					{
						ID:        "db",
						Scope:     "alpha",
						Transport: apitypes.MCPTransportStdio,
						Command:   "db-mcp",
						Args:      []string{"--dir", "${PROJECT_DIR}", "--ws", "${WORKSPACE}", "--root", "${PROJECT_ROOT}"},
						Enabled:   true,
					},
				},
			},
		},
		DeviceOverride: apitypes.MCPDeviceOverride{
			MachineID:  "mac-1",
			ListenHost: "0.0.0.0", // 非回环地址必须被强制回落为 127.0.0.1
			ListenPort: &port,
			ProjectRoots: map[string]string{
				"alpha": "/work/alpha",
			},
			UpstreamOverrides: map[string]apitypes.MCPUpstreamOverride{
				"global/docs": {
					URL:          &overrideURL,
					Headers:      map[string]string{"X-Device": "${LOCAL_TAG:-mac}"},
					UnsetHeaders: []string{"X-Remove"},
				},
				"global/fs": {
					Enabled:  &disabled,
					Command:  &overrideCmd,
					Env:      map[string]string{"EXTRA": "yes"},
					UnsetEnv: []string{"REMOVE"},
				},
			},
			LocalUpstreams: []apitypes.MCPUpstreamTemplate{
				{
					ID:        "local-tool",
					Transport: apitypes.MCPTransportStdio,
					Command:   "local-bin",
					Enabled:   true,
				},
			},
		},
		EntryTokens: []apitypes.MCPEntryToken{
			{
				ID:         "tok-1",
				Name:       "claude",
				Token:      "qy_ent_aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
				ClientKind: "claude-code",
				IsDefault:  true,
			},
		},
		ResolvedSecrets: map[string]string{
			"DOCS_TOKEN": "super-secret-docs-token",
		},
	}

	cfg := ResolveEffectiveConfig(env, nil)
	if cfg.ListenHost != "127.0.0.1" {
		t.Fatalf("non-loopback ListenHost should fall back to 127.0.0.1, got %q", cfg.ListenHost)
	}
	if cfg.ListenAddr != "127.0.0.1:19876" || cfg.EndpointURL != "http://127.0.0.1:19876/mcp" {
		t.Fatalf("unexpected listen addr/url: %q / %q", cfg.ListenAddr, cfg.EndpointURL)
	}

	// 检查 global/fs 覆写合并与 UnsetEnv
	fs := cfg.Upstreams["global/fs"]
	if fs.Def.Enabled || fs.Def.Command != "/opt/custom/bin" {
		t.Fatalf("unexpected fs override: %+v", fs.Def)
	}
	if fs.Def.Env["KEEP"] != "1" || fs.Def.Env["EXTRA"] != "yes" || fs.Def.Env["REMOVE"] != "" {
		t.Fatalf("unexpected fs env merge: %+v", fs.Def.Env)
	}

	// 检查本地服务 local-tool
	local := cfg.Upstreams["global/local-tool"]
	if !local.LocalOnly || local.Scope != apitypes.MCPScopeGlobal {
		t.Fatalf("expected LocalOnly global upstream, got %+v", local)
	}

	// 检查模板展开（secret / env / default / PROJECT_DIR / WORKSPACE / PROJECT_ROOT）
	docsExp := ExpandUpstreamRuntime(cfg.Upstreams["global/docs"], ExpandContext{
		Secrets: cfg.ResolvedSecrets,
		LookupEnv: func(k string) (string, bool) {
			return "", false
		},
	})
	if docsExp.Headers["Authorization"] != "Bearer super-secret-docs-token" {
		t.Fatalf("secret expansion failed: %+v", docsExp.Headers)
	}
	if docsExp.Headers["X-Device"] != "mac" {
		t.Fatalf("default env expansion failed: %+v", docsExp.Headers)
	}
	if _, exists := docsExp.Headers["X-Remove"]; exists {
		t.Fatal("X-Remove should have been unset")
	}

	dbExp := ExpandUpstreamRuntime(cfg.Upstreams["alpha/db"], ExpandContext{
		ProjectID:   "alpha",
		ProjectRoot: cfg.ProjectRootFor("alpha"),
		Secrets:     cfg.ResolvedSecrets,
	})
	if len(dbExp.Args) != 6 || dbExp.Args[1] != "/work/alpha" || dbExp.Args[3] != "/work/alpha" || dbExp.Args[5] != "/work/alpha" {
		t.Fatalf("project dir placeholders not expanded: %+v", dbExp.Args)
	}

	// 缺失密钥提示
	missRes := ExpandTemplate("Bearer ${secret:NO_SUCH_SECRET}", ExpandContext{
		Secrets:   map[string]string{},
		LookupEnv: func(string) (string, bool) { return "", false },
	})
	if len(missRes.MissingSecrets) != 1 || missRes.MissingSecrets[0] != "NO_SUCH_SECRET" {
		t.Fatalf("expected missing secret NO_SUCH_SECRET, got %+v", missRes)
	}

	// 指纹稳定性：修改描述/可见性/过滤器不改变 CatalogFingerprint
	baseDef := cfg.Upstreams["global/docs"].Def
	fp1 := CatalogFingerprint(baseDef, "")
	modified := baseDef
	modified.Description = "updated desc"
	modified.Icon = "sparkles"
	modified.Tools.Deny = []string{"danger_*"}
	modified.Agents.Only = []string{"claude-code"}
	fp2 := CatalogFingerprint(modified, "")
	if fp1 != fp2 {
		t.Fatalf("CatalogFingerprint changed on non-catalog metadata edit: %s != %s", fp1, fp2)
	}
}

func TestTokensAuthFallbackAndClientAliases(t *testing.T) {
	dir := t.TempDir()
	path := filepath.Join(dir, "fallback.json")
	t1, err := LoadOrCreateFallbackToken(path)
	if err != nil {
		t.Fatalf("LoadOrCreateFallbackToken create: %v", err)
	}
	info, err := os.Stat(path)
	if err != nil || info.Mode().Perm() != 0o600 {
		t.Fatalf("expected 0600 file mode, got %v err=%v", info.Mode().Perm(), err)
	}
	t2, err := LoadOrCreateFallbackToken(path)
	if err != nil || t1.Token != t2.Token {
		t.Fatalf("fallback token did not persist identically: %q vs %q err=%v", t1.Token, t2.Token, err)
	}

	compiled := CompileEntryTokens([]apitypes.MCPEntryToken{
		t1,
		{ID: "t2", Name: "cursor", Token: "qy_ent_11112222333344445555666677778888", ClientKind: "cursor"},
	})
	if matched, ok := MatchEntryToken(compiled, t1.Token); !ok || matched.Meta.ID != t1.ID {
		t.Fatalf("expected t1 match, got ok=%v matched=%+v", ok, matched)
	}
	if _, ok := MatchEntryToken(compiled, "qy_ent_wrong"); ok {
		t.Fatal("wrong token should not match")
	}

	// 客户端别名规范化与可见性
	aliasChecks := map[string]string{
		"CC":               "claude-code",
		"Claude Code":      "claude-code",
		"codex-mcp-client": "codex",
		"agy":              "antigravity",
		"VS Code":          "vscode",
		"Open Code":        "opencode",
		"Trae CN":          "trae",
		"default":          "unknown",
		"":                 "unknown",
	}
	for raw, want := range aliasChecks {
		if got := NormalizeVisibilityAgentID(raw); got != want {
			t.Errorf("NormalizeVisibilityAgentID(%q) = %q, want %q", raw, got, want)
		}
	}

	if !IsVisibleToAgent(apitypes.MCPAgentVisibilityRules{Only: []string{"claude-code"}}, "Claude Code") {
		t.Fatal("expected claude-code visible via alias")
	}
	if IsVisibleToAgent(apitypes.MCPAgentVisibilityRules{Only: []string{"claude-code"}}, "unknown") {
		t.Fatal("expected unknown client blocked when agents.only is set")
	}
	if IsVisibleToAgent(apitypes.MCPAgentVisibilityRules{Deny: []string{"antigravity"}}, "agy") {
		t.Fatal("expected denied client blocked via alias")
	}
	if !IsVisibleToAgent(apitypes.MCPAgentVisibilityRules{Deny: []string{"antigravity"}}, "codex") {
		t.Fatal("expected non-denied client visible when only deny is set")
	}
	if IsVisibleToAgent(apitypes.MCPAgentVisibilityRules{Only: []string{"antigravity", "codex"}, Deny: []string{"antigravity"}}, "antigravity") {
		t.Fatal("expected deny to override only")
	}
	if got := ResolveClientVisibilityID("", "agy", "default", "Cursor"); got != "antigravity" {
		t.Fatalf("ResolveClientVisibilityID priority wrong: %q", got)
	}
}

func TestMatchProjectByPathAndPaths(t *testing.T) {
	env := &apitypes.MCPConfigSyncEnvelope{
		Version:   1,
		MachineID: "m-path",
		Settings:  apitypes.DefaultMCPGatewaySettings(),
		Projects: []apitypes.MCPProject{
			{
				ID: "outer",
				Upstreams: []apitypes.MCPUpstreamTemplate{
					{ID: "svc-outer", Transport: apitypes.MCPTransportStreamableHTTP, URL: "http://127.0.0.1:9001", Enabled: true},
				},
			},
			{
				ID: "inner",
				Upstreams: []apitypes.MCPUpstreamTemplate{
					{ID: "svc-inner", Transport: apitypes.MCPTransportStreamableHTTP, URL: "http://127.0.0.1:9002", Enabled: true},
				},
			},
			{
				ID: "empty-same-root",
				Upstreams: []apitypes.MCPUpstreamTemplate{
					{ID: "svc-off", Transport: apitypes.MCPTransportStreamableHTTP, URL: "http://127.0.0.1:9003", Enabled: false},
				},
			},
			{
				ID: "win-proj",
				Upstreams: []apitypes.MCPUpstreamTemplate{
					{ID: "svc-win", Transport: apitypes.MCPTransportStreamableHTTP, URL: "http://127.0.0.1:9004", Enabled: true},
				},
			},
		},
		DeviceOverride: apitypes.MCPDeviceOverride{
			ProjectRoots: map[string]string{
				"outer":           "/work/mono",
				"inner":           "/work/mono/sub",
				"empty-same-root": "/work/mono/sub",
				"win-proj":        `C:\Users\Dev\MyRepo`,
			},
		},
	}

	cfg := ResolveEffectiveConfig(env, nil)

	// 1. 最长目录前缀优先，且跳过无可用上游的同根项目
	if pid, ok := cfg.MatchProjectByPath("/work/mono/sub/pkg/main.go", "claude-code", true); !ok || pid != "inner" {
		t.Fatalf("expected inner for nested path, got pid=%q ok=%v", pid, ok)
	}
	if pid, ok := cfg.MatchProjectByPath("/work/mono/other", "claude-code", true); !ok || pid != "outer" {
		t.Fatalf("expected outer for /work/mono/other, got pid=%q ok=%v", pid, ok)
	}

	// 2. 边界保护：/work/mono-2 不应误匹配 /work/mono
	if pid, ok := cfg.MatchProjectByPath("/work/mono-2/file.go", "claude-code", true); ok || pid != "" {
		t.Fatalf("sibling path should not match outer, got pid=%q ok=%v", pid, ok)
	}

	// 3. onlyEligible=false 时同根两项目冲突应保守返回空
	if pid, ok := cfg.MatchProjectByPath("/work/mono/sub", "claude-code", false); ok || pid != "" {
		t.Fatalf("ambiguous same-root match should return empty, got pid=%q ok=%v", pid, ok)
	}

	// 4. Windows 反斜杠与大小写无关匹配
	if pid, ok := cfg.MatchProjectByPath(`c:\users\dev\myrepo\src\app.ts`, "claude-code", true); !ok || pid != "win-proj" {
		t.Fatalf("expected win-proj for windows path, got pid=%q ok=%v", pid, ok)
	}

	// 5. 多路径汇总：指向同项目成功，指向不同项目返回空
	if pid, ok := cfg.MatchProjectByPaths([]string{"/tmp/ignore", "/work/mono/sub/a.go", "/work/mono/sub/b.go"}, "claude-code", true); !ok || pid != "inner" {
		t.Fatalf("expected inner for consistent paths, got pid=%q ok=%v", pid, ok)
	}
	if pid, ok := cfg.MatchProjectByPaths([]string{"/work/mono/sub/a.go", "/work/mono/other/b.go"}, "claude-code", true); ok || pid != "" {
		t.Fatalf("expected empty for conflicting project paths, got pid=%q ok=%v", pid, ok)
	}
}
