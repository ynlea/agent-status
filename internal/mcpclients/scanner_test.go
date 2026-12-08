package mcpclients

import (
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/ynlea/agent-status/pkg/apitypes"
)

func TestScannerClassificationSelfSkipDedupConflictsAndRedaction(t *testing.T) {
	home := t.TempDir()
	appData := filepath.Join(home, "appdata")
	projRoot := filepath.Join(home, "workspace", "MyProject")
	env := Env{HomeDir: home, AppDataDir: appData, GOOS: "linux"}

	mustWrite := func(p, content string) {
		t.Helper()
		if err := os.MkdirAll(filepath.Dir(p), 0o755); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(p, []byte(content), 0o600); err != nil {
			t.Fatal(err)
		}
	}

	// 1. Claude Code 配置：含网关自身（应跳过）、远程 HTTP（应归 global）、本地 stdio（应归 device_override）、以及项目级配置
	mustWrite(filepath.Join(home, ".claude.json"), `{
  "mcpServers": {
    "qingya": {
      "type": "http",
      "url": "http://127.0.0.1:18790/mcp",
      "headers": { "Authorization": "Bearer qy_ent_self1234" }
    },
    "zevan-old": {
      "type": "http",
      "url": "http://localhost:18765/gateway"
    },
    "GitHub Remote": {
      "type": "http",
      "url": "https://api.githubcopilot.com/mcp?api_key=raw_query_secret",
      "headers": {
        "Authorization": "Bearer ghp_1234567890abcdef",
        "X-Custom": "plain"
      }
    },
    "filesystem": {
      "command": "npx",
      "args": ["-y", "@modelcontextprotocol/server-filesystem", "${workspaceFolder}", "--api-key", "supersecretval"],
      "env": {
        "GITHUB_TOKEN": "ghp_9999999999abcdef",
        "ALREADY_REF": "${LOCAL_VAR}",
        "LOG_LEVEL": "info"
      }
    }
  },
  "projects": {
    "`+projRoot+`": {
      "mcpServers": {
        "proj-sse": {
          "url": "https://events.example.com/v1/sse"
        }
      }
    }
  }
}`)

	// 2. Cursor 配置（JSONC）：
	// - 与 Claude Code 完全相同的 GitHub Remote（应去重，冲突组 HasDifference=false）
	// - 与 Claude Code 不同参数的 filesystem（保留两条候选，冲突组 HasDifference=true）
	// - 一个本机回环的非网关 HTTP 服务（不应跳过，且归类为 device_override）
	mustWrite(filepath.Join(home, ".cursor", "mcp.json"), `{
  // Cursor JSONC 注释
  "mcpServers": {
    "GitHub Remote": {
      "url": "https://api.githubcopilot.com/mcp?api_key=raw_query_secret",
      "headers": {
        "Authorization": "Bearer ghp_1234567890abcdef",
        "X-Custom": "plain",
      },
    },
    "filesystem": {
      "command": "npx",
      "args": ["-y", "@modelcontextprotocol/server-filesystem", "/opt/other"],
    },
    "local-rag": {
      "url": "http://127.0.0.1:9000/mcp",
    },
  },
}`)

	// 3. Codex TOML：验证 env_http_headers / bearer_token_env_var / env_vars / startup_timeout_sec
	mustWrite(filepath.Join(home, ".codex", "config.toml"), `
[mcp_servers.qingya]
url = "http://127.0.0.1:18790/mcp"
http_headers = { Authorization = "Bearer qy_ent_self1234" }

[mcp_servers.codex_remote]
url = "https://mcp.codex.example.com/mcp"
bearer_token_env_var = "CODEX_API_TOKEN"
env_http_headers = { X-Tenant = "TENANT_ID" }
startup_timeout_sec = 45

[mcp_servers.codex_stdio]
command = "python3"
args = ["server.py"]
env_vars = ["OPENAI_API_KEY"]
`)

	// 4. OpenCode：验证数组形式 command
	mustWrite(filepath.Join(home, ".config", "opencode", "opencode.json"), `{
  "mcp": {
    "opencode-local": {
      "type": "local",
      "command": ["uvx", "mcp-server-git", "--repository", "${workspaceRoot}"]
    }
  }
}`)

	report, err := ScanDetailed(env, ScanOptions{
		MachineID:         "mac-01",
		GatewayURL:        "http://127.0.0.1:18790/mcp",
		ServerKey:         "qingya",
		ProjectRoots:      []string{projRoot},
		ExistingGlobalIDs: map[string]bool{"github-remote": true},
		ExistingDeviceIDs: map[string]bool{"codex-stdio": true},
	})
	if err != nil {
		t.Fatalf("ScanDetailed failed: %v", err)
	}

	// 检查自网关条目已被彻底过滤
	for _, c := range report.Result.Candidates {
		if c.RawName == "qingya" || c.RawName == "zevan-old" {
			t.Fatalf("self-gateway entry %q must never be imported", c.RawName)
		}
	}

	// 按 SuggestedID 索引检查候选
	bySuggested := make(map[string][]apitypes.MCPImportCandidate)
	for _, c := range report.Result.Candidates {
		bySuggested[c.SuggestedID] = append(bySuggested[c.SuggestedID], c)
	}

	// GitHub Remote 在两个客户端定义完全一致 -> 去重为 1 条，且归类为 global + 脱敏 + exists_global
	ghList := bySuggested["github-remote"]
	if len(ghList) != 1 {
		t.Fatalf("expected github-remote deduped to 1 candidate, got %d", len(ghList))
	}
	gh := ghList[0]
	if !gh.IsRemote || gh.DefaultTarget != apitypes.MCPImportTargetGlobal {
		t.Errorf("remote HTTP must default to global: isRemote=%v target=%q", gh.IsRemote, gh.DefaultTarget)
	}
	if gh.Conflict != apitypes.MCPImportConflictExistsGlobal {
		t.Errorf("expected conflict exists_global, got %q", gh.Conflict)
	}
	if strings.Contains(gh.RedactedDefinition.Headers["Authorization"], "ghp_") ||
		strings.Contains(gh.RedactedDefinition.URL, "raw_query_secret") {
		t.Errorf("secrets leaked in RedactedDefinition: %+v", gh.RedactedDefinition)
	}
	if !containsStr(gh.DetectedSecrets, "Authorization") || !containsStr(gh.DetectedSecrets, "api_key") {
		t.Errorf("expected Authorization & api_key in DetectedSecrets, got %v", gh.DetectedSecrets)
	}

	// filesystem 在两个客户端参数不同 -> 保留 2 条，均归类为 device_override，变量归一化为 ${PROJECT_ROOT}
	fsList := bySuggested["filesystem"]
	if len(fsList) != 2 {
		t.Fatalf("expected 2 differing filesystem candidates, got %d", len(fsList))
	}
	for _, fs := range fsList {
		if fs.IsRemote || fs.DefaultTarget != apitypes.MCPImportTargetDeviceOverride {
			t.Errorf("stdio must default to device_override: %+v", fs)
		}
	}
	// 检查 Claude Code 的 filesystem 脱敏与占位符保留
	var claudeFS apitypes.MCPImportCandidate
	for _, fs := range fsList {
		if fs.SourceClient == "claude-code" {
			claudeFS = fs
		}
	}
	if claudeFS.RedactedDefinition.Env["ALREADY_REF"] != "${LOCAL_VAR}" {
		t.Errorf("template placeholder should be preserved, got %q", claudeFS.RedactedDefinition.Env["ALREADY_REF"])
	}
	if claudeFS.RedactedDefinition.Env["GITHUB_TOKEN"] != MaskDisplay {
		t.Errorf("GITHUB_TOKEN should be redacted, got %q", claudeFS.RedactedDefinition.Env["GITHUB_TOKEN"])
	}
	if !containsStr(claudeFS.RedactedDefinition.Args, "${PROJECT_ROOT}") {
		t.Errorf("expected ${workspaceFolder} normalized to ${PROJECT_ROOT}, got %v", claudeFS.RedactedDefinition.Args)
	}
	if containsStr(claudeFS.RedactedDefinition.Args, "supersecretval") {
		t.Errorf("secret CLI arg leaked in preview: %v", claudeFS.RedactedDefinition.Args)
	}

	// local-rag 是回环 HTTP（非网关端口）-> 不跳过，且归类为 device_override
	ragList := bySuggested["local-rag"]
	if len(ragList) != 1 || ragList[0].IsRemote || ragList[0].DefaultTarget != apitypes.MCPImportTargetDeviceOverride {
		t.Fatalf("loopback non-gateway HTTP expected device_override, got %+v", ragList)
	}

	// proj-sse 是远程 SSE -> 推断为 sse 且默认 global
	sseList := bySuggested["proj-sse"]
	if len(sseList) != 1 || sseList[0].Transport != apitypes.MCPTransportSSE || sseList[0].DefaultTarget != apitypes.MCPImportTargetGlobal {
		t.Fatalf("expected remote SSE -> global, got %+v", sseList)
	}

	// Codex TOML 归一化检查
	codexRem := bySuggested["codex-remote"]
	if len(codexRem) != 1 {
		t.Fatalf("expected codex-remote, got %+v", codexRem)
	}
	if codexRem[0].RedactedDefinition.Headers["Authorization"] != "Bearer ${CODEX_API_TOKEN}" ||
		codexRem[0].RedactedDefinition.Headers["X-Tenant"] != "${TENANT_ID}" ||
		codexRem[0].RedactedDefinition.StartupTimeoutSec != 45 {
		t.Errorf("unexpected codex_remote normalization: %+v", codexRem[0].RedactedDefinition)
	}
	codexStd := bySuggested["codex-stdio"]
	if len(codexStd) != 1 || codexStd[0].Conflict != apitypes.MCPImportConflictExistsDevice ||
		codexStd[0].RedactedDefinition.Env["OPENAI_API_KEY"] != "${OPENAI_API_KEY}" {
		t.Errorf("unexpected codex_stdio normalization: %+v", codexStd)
	}

	// OpenCode 数组 command 检查
	ocList := bySuggested["opencode-local"]
	if len(ocList) != 1 || ocList[0].RedactedDefinition.Command != "uvx" ||
		!containsStr(ocList[0].RedactedDefinition.Args, "${PROJECT_ROOT}") {
		t.Errorf("unexpected opencode array command parsing: %+v", ocList)
	}

	// 冲突分组验证：github-remote (HasDifference=false) 与 filesystem (HasDifference=true)
	conflictByID := make(map[string]ConflictGroup)
	for _, g := range report.ConflictGroups {
		conflictByID[g.SuggestedID] = g
	}
	if g, ok := conflictByID["github-remote"]; !ok || g.HasDifference || len(g.Sources) != 2 {
		t.Errorf("expected github-remote identical conflict group, got %+v (ok=%v)", g, ok)
	}
	if g, ok := conflictByID["filesystem"]; !ok || !g.HasDifference || len(g.Sources) != 2 {
		t.Errorf("expected filesystem differing conflict group, got %+v (ok=%v)", g, ok)
	}

	// BuildImportCommit：支持用户在预览中翻转作用域 + 抽离加密密钥
	commitReq, warnings, err := BuildImportCommit(env, ScanOptions{
		MachineID:  "mac-01",
		GatewayURL: "http://127.0.0.1:18790/mcp",
		ServerKey:  "qingya",
	}, []apitypes.MCPImportSelection{
		{
			CandidateID:    gh.ID,
			Target:         apitypes.MCPImportTargetGlobal,
			ExtractSecrets: true,
		},
		{
			CandidateID:    claudeFS.ID,
			Target:         apitypes.MCPImportTargetDeviceOverride,
			UpstreamID:     "my-fs",
			ExtractSecrets: true,
		},
	})
	if err != nil {
		t.Fatalf("BuildImportCommit failed: %v (warnings=%v)", err, warnings)
	}
	if len(commitReq.GlobalUpstreams) != 1 || len(commitReq.DeviceLocalUpstreams) != 1 {
		t.Fatalf("unexpected commit split: global=%d local=%d", len(commitReq.GlobalUpstreams), len(commitReq.DeviceLocalUpstreams))
	}
	// 验证明文密钥已被提取到 commitReq.Secrets 并以 ${secret:...} 替换
	if !strings.HasPrefix(commitReq.GlobalUpstreams[0].Headers["Authorization"], "Bearer ${secret:") {
		t.Errorf("expected Bearer ${secret:...} replacement, got %q", commitReq.GlobalUpstreams[0].Headers["Authorization"])
	}
	if !strings.HasPrefix(commitReq.DeviceLocalUpstreams[0].Env["GITHUB_TOKEN"], "${secret:") {
		t.Errorf("expected ${secret:...} env replacement, got %q", commitReq.DeviceLocalUpstreams[0].Env["GITHUB_TOKEN"])
	}
	if len(commitReq.Secrets) != 2 {
		t.Fatalf("expected 2 extracted secrets, got %+v", commitReq.Secrets)
	}
	var sawGlobalSecret, sawMachineSecret bool
	for _, s := range commitReq.Secrets {
		if s.Scope == "global" && s.Value == "ghp_1234567890abcdef" {
			sawGlobalSecret = true
		}
		if s.Scope == "machine:mac-01" && s.Value == "ghp_9999999999abcdef" {
			sawMachineSecret = true
		}
	}
	if !sawGlobalSecret || !sawMachineSecret {
		t.Errorf("unexpected extracted secrets: %+v", commitReq.Secrets)
	}
}

func TestReadBoundedFileRejectsTooLargeAndInvalidUTF8(t *testing.T) {
	dir := t.TempDir()

	// 非法 UTF-8
	badUTF8 := filepath.Join(dir, "bad.json")
	if err := os.WriteFile(badUTF8, []byte{0xff, 0xfe, 0x00}, 0o600); err != nil {
		t.Fatal(err)
	}
	if _, _, err := ReadBoundedFile(badUTF8); err == nil {
		t.Fatal("expected error for invalid UTF-8 file")
	}

	// 超过 16 MiB（使用稀疏文件快速验证，不实际占用磁盘）
	huge := filepath.Join(dir, "huge.json")
	f, err := os.Create(huge)
	if err != nil {
		t.Fatal(err)
	}
	if err := f.Truncate(MaxConfigFileBytes + 10); err != nil {
		f.Close()
		t.Fatal(err)
	}
	f.Close()

	if _, _, err := ReadBoundedFile(huge); err == nil {
		t.Fatal("expected ErrConfigTooLarge for >16MiB file")
	}
}

func TestProjectScopeSourcesAndAgentsServersDir(t *testing.T) {
	home := t.TempDir()
	projRoot := filepath.Join(home, "repos", "demo-app")
	env := Env{HomeDir: home, AppDataDir: filepath.Join(home, "appdata"), GOOS: "linux"}

	mustWrite := func(p, content string) {
		t.Helper()
		if err := os.MkdirAll(filepath.Dir(p), 0o755); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(p, []byte(content), 0o600); err != nil {
			t.Fatal(err)
		}
	}

	mustWrite(filepath.Join(projRoot, ".mcp.json"), `{
  "mcpServers": {
    "proj-http": { "url": "https://api.proj.example.com/mcp" }
  }
}`)
	mustWrite(filepath.Join(projRoot, ".vscode", "mcp.json"), `{
  "servers": {
    "vscode-stdio": { "command": "node", "args": ["tool.js"] }
  }
}`)
	mustWrite(filepath.Join(projRoot, ".codex", "config.toml"), `
[mcp_servers.codex_proj]
url = "https://codex.proj.example.com/sse"
`)
	mustWrite(filepath.Join(projRoot, ".agents", "servers", "custom-single.json"), `{
  "command": "python3",
  "args": ["agent_tool.py"]
}`)
	mustWrite(filepath.Join(projRoot, ".agents", "servers", "wrapped.json"), `{
  "mcpServers": {
    "agent-wrapped": { "url": "https://wrapped.example.com/mcp" }
  }
}`)

	includeUser := false
	report, err := ScanDetailed(env, ScanOptions{
		IncludeUserFiles: &includeUser,
		ProjectRoots:     []string{projRoot},
	})
	if err != nil {
		t.Fatalf("ScanDetailed project scope failed: %v", err)
	}

	got := make(map[string]apitypes.MCPImportCandidate)
	for _, c := range report.Result.Candidates {
		got[c.SuggestedID] = c
	}
	for _, want := range []struct {
		id        string
		transport string
		target    string
	}{
		{"proj-http", apitypes.MCPTransportStreamableHTTP, apitypes.MCPImportTargetGlobal},
		{"vscode-stdio", apitypes.MCPTransportStdio, apitypes.MCPImportTargetDeviceOverride},
		{"codex-proj", apitypes.MCPTransportSSE, apitypes.MCPImportTargetGlobal},
		{"custom-single", apitypes.MCPTransportStdio, apitypes.MCPImportTargetDeviceOverride},
		{"agent-wrapped", apitypes.MCPTransportStreamableHTTP, apitypes.MCPImportTargetGlobal},
	} {
		c, ok := got[want.id]
		if !ok {
			t.Errorf("missing project candidate %q (got keys=%v)", want.id, sortedMapKeys(got))
			continue
		}
		if c.Transport != want.transport || c.DefaultTarget != want.target {
			t.Errorf("candidate %q: transport=%q target=%q, want %q / %q", want.id, c.Transport, c.DefaultTarget, want.transport, want.target)
		}
	}
}

func containsStr(list []string, target string) bool {
	for _, s := range list {
		if s == target {
			return true
		}
	}
	return false
}
