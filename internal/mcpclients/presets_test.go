package mcpclients

import (
	"os"
	"path/filepath"
	"reflect"
	"strings"
	"testing"

	"github.com/ynlea/agent-status/pkg/apitypes"
)

func TestAll16PresetsMatchCanonicalListAndPathsAcrossOS(t *testing.T) {
	specs := SupportedPresets()
	if len(specs) != 16 {
		t.Fatalf("expected 16 supported presets, got %d", len(specs))
	}
	gotIDs := make([]string, len(specs))
	for i, s := range specs {
		gotIDs[i] = s.ID
	}
	if !reflect.DeepEqual(gotIDs, apitypes.MCPPresetClientIDs) {
		t.Fatalf("supported preset IDs mismatch:\ngot:  %v\nwant: %v", gotIDs, apitypes.MCPPresetClientIDs)
	}

	linuxEnv := Env{
		HomeDir:    "/home/alice",
		AppDataDir: "/home/alice/.xdg-config",
		GOOS:       "linux",
	}
	darwinEnv := Env{
		HomeDir:    "/Users/alice",
		AppDataDir: "/Users/alice/Library/Application Support",
		GOOS:       "darwin",
	}
	winEnv := Env{
		HomeDir:    `C:\Users\alice`,
		AppDataDir: `C:\Users\alice\AppData\Roaming`,
		GOOS:       "windows",
	}

	cases := []struct {
		id         string
		format     string
		dialect    Dialect
		container  []string
		linuxPaths []string
		macPaths   []string
		winPaths   []string
	}{
		{
			id: "claude-code", format: "json", dialect: DialectTypeHttpUrl, container: []string{"mcpServers"},
			linuxPaths: []string{"/home/alice/.claude.json"},
			macPaths:   []string{"/Users/alice/.claude.json"},
			winPaths:   []string{`C:\Users\alice\.claude.json`},
		},
		{
			id: "codex", format: "toml", dialect: DialectCodexToml, container: []string{"mcp_servers"},
			linuxPaths: []string{"/home/alice/.codex/config.toml"},
			macPaths:   []string{"/Users/alice/.codex/config.toml"},
			winPaths:   []string{`C:\Users\alice\.codex\config.toml`},
		},
		{
			id: "cursor", format: "json", dialect: DialectBareUrl, container: []string{"mcpServers"},
			linuxPaths: []string{"/home/alice/.cursor/mcp.json"},
			macPaths:   []string{"/Users/alice/.cursor/mcp.json"},
			winPaths:   []string{`C:\Users\alice\.cursor\mcp.json`},
		},
		{
			id: "antigravity", format: "json", dialect: DialectServerUrl, container: []string{"mcpServers"},
			linuxPaths: []string{"/home/alice/.gemini/config/mcp_config.json"},
			macPaths:   []string{"/Users/alice/.gemini/config/mcp_config.json"},
			winPaths:   []string{`C:\Users\alice\.gemini\config\mcp_config.json`},
		},
		{
			id: "windsurf", format: "json", dialect: DialectServerUrl, container: []string{"mcpServers"},
			linuxPaths: []string{"/home/alice/.codeium/windsurf/mcp_config.json"},
			macPaths:   []string{"/Users/alice/.codeium/windsurf/mcp_config.json"},
			winPaths:   []string{`C:\Users\alice\.codeium\windsurf\mcp_config.json`},
		},
		{
			id: "vscode", format: "json", dialect: DialectTypeHttpUrl, container: []string{"servers"},
			linuxPaths: []string{"/home/alice/.xdg-config/Code/User/mcp.json"},
			macPaths:   []string{"/Users/alice/Library/Application Support/Code/User/mcp.json"},
			winPaths:   []string{`C:\Users\alice\AppData\Roaming\Code\User\mcp.json`},
		},
		{
			id: "opencode", format: "json", dialect: DialectOpenCodeRemote, container: []string{"mcp"},
			linuxPaths: []string{"/home/alice/.config/opencode/opencode.json"},
			macPaths:   []string{"/Users/alice/.config/opencode/opencode.json"},
			winPaths:   []string{`C:\Users\alice\.config\opencode\opencode.json`},
		},
		{
			id: "gemini-cli", format: "json", dialect: DialectHttpUrl, container: []string{"mcpServers"},
			linuxPaths: []string{"/home/alice/.gemini/settings.json"},
			macPaths:   []string{"/Users/alice/.gemini/settings.json"},
			winPaths:   []string{`C:\Users\alice\.gemini\settings.json`},
		},
		{
			id: "kimi", format: "json", dialect: DialectKimiHttp, container: []string{"mcpServers"},
			linuxPaths: []string{"/home/alice/.kimi-code/mcp.json"},
			macPaths:   []string{"/Users/alice/.kimi-code/mcp.json"},
			winPaths:   []string{`C:\Users\alice\.kimi-code\mcp.json`},
		},
		{
			id: "kiro-cli", format: "json", dialect: DialectTypeHttpUrl, container: []string{"mcpServers"},
			linuxPaths: []string{"/home/alice/.kiro/settings/mcp.json"},
			macPaths:   []string{"/Users/alice/.kiro/settings/mcp.json"},
			winPaths:   []string{`C:\Users\alice\.kiro\settings\mcp.json`},
		},
		{
			id: "pi", format: "json", dialect: DialectBareUrl, container: []string{"mcpServers"},
			linuxPaths: []string{"/home/alice/.pi/agent/mcp.json"},
			macPaths:   []string{"/Users/alice/.pi/agent/mcp.json"},
			winPaths:   []string{`C:\Users\alice\.pi\agent\mcp.json`},
		},
		{
			id: "trae", format: "json", dialect: DialectBareUrl, container: []string{"mcpServers"},
			linuxPaths: []string{"/home/alice/.xdg-config/Trae/User/mcp.json"},
			macPaths:   []string{"/Users/alice/Library/Application Support/Trae/User/mcp.json"},
			winPaths: []string{
				`C:\Users\alice\AppData\Roaming\Trae\User\mcp.json`,
				`C:\Users\alice\AppData\Roaming\Trae CN\User\mcp.json`,
			},
		},
		{
			id: "qoder", format: "json", dialect: DialectTypeHttpUrl, container: []string{"mcpServers"},
			linuxPaths: []string{"/home/alice/.qoder/settings.json"},
			macPaths:   []string{"/Users/alice/.qoder/settings.json"},
			winPaths:   []string{`C:\Users\alice\.qoder\settings.json`},
		},
		{
			id: "zcode", format: "json", dialect: DialectTypeHttpUrl, container: []string{"mcp", "servers"},
			linuxPaths: []string{"/home/alice/.zcode/cli/config.json"},
			macPaths:   []string{"/Users/alice/.zcode/cli/config.json"},
			winPaths:   []string{`C:\Users\alice\.zcode\cli\config.json`},
		},
		{
			id: "codebuddy", format: "json", dialect: DialectTypeHttpUrl, container: []string{"mcpServers"},
			linuxPaths: []string{"/home/alice/.codebuddy/mcp.json"},
			macPaths:   []string{"/Users/alice/.codebuddy/mcp.json"},
			winPaths:   []string{`C:\Users\alice\.codebuddy\mcp.json`},
		},
		{
			id: "workbuddy", format: "json", dialect: DialectTypeHttpUrl, container: []string{"mcpServers"},
			linuxPaths: []string{"/home/alice/.workbuddy/mcp.json"},
			macPaths:   []string{"/Users/alice/.workbuddy/mcp.json"},
			winPaths:   []string{`C:\Users\alice\.workbuddy\mcp.json`},
		},
	}

	for _, tc := range cases {
		t.Run(tc.id, func(t *testing.T) {
			spec, ok := LookupPreset(tc.id)
			if !ok || !spec.Supported {
				t.Fatalf("preset %q not found or unsupported", tc.id)
			}
			if spec.Format != tc.format {
				t.Errorf("format = %q, want %q", spec.Format, tc.format)
			}
			if spec.Dialect != tc.dialect {
				t.Errorf("dialect = %q, want %q", spec.Dialect, tc.dialect)
			}
			if !reflect.DeepEqual(spec.ContainerPath, tc.container) {
				t.Errorf("container = %v, want %v", spec.ContainerPath, tc.container)
			}

			gotLinux, err := CandidatePaths(tc.id, linuxEnv)
			if err != nil {
				t.Fatalf("linux CandidatePaths: %v", err)
			}
			if !reflect.DeepEqual(gotLinux, tc.linuxPaths) {
				t.Errorf("linux paths = %v, want %v", gotLinux, tc.linuxPaths)
			}

			gotMac, err := CandidatePaths(tc.id, darwinEnv)
			if err != nil {
				t.Fatalf("darwin CandidatePaths: %v", err)
			}
			if !reflect.DeepEqual(gotMac, tc.macPaths) {
				t.Errorf("darwin paths = %v, want %v", gotMac, tc.macPaths)
			}

			gotWin, err := CandidatePaths(tc.id, winEnv)
			if err != nil {
				t.Fatalf("windows CandidatePaths: %v", err)
			}
			if !reflect.DeepEqual(gotWin, tc.winPaths) {
				t.Errorf("windows paths = %v, want %v", gotWin, tc.winPaths)
			}
		})
	}
}

func TestTraeCNDetectionOnLinuxAndDarwin(t *testing.T) {
	tmp := t.TempDir()
	env := Env{
		HomeDir:    tmp,
		AppDataDir: filepath.Join(tmp, "appdata"),
		GOOS:       "darwin",
	}

	// 不存在 Trae CN 目录时仅返回国际版 Trae
	paths, err := CandidatePaths("trae", env)
	if err != nil {
		t.Fatal(err)
	}
	if len(paths) != 1 {
		t.Fatalf("expected 1 path without Trae CN, got %v", paths)
	}

	// 创建 Trae CN 目录后自动追加 Trae CN 候选路径
	if err := os.MkdirAll(filepath.Join(env.AppDataDir, "Trae CN"), 0o755); err != nil {
		t.Fatal(err)
	}
	paths, err = CandidatePaths("trae", env)
	if err != nil {
		t.Fatal(err)
	}
	if len(paths) != 2 || !strings.HasSuffix(paths[1], "/Trae CN/User/mcp.json") {
		t.Fatalf("expected Trae CN appended, got %v", paths)
	}
}

func TestAliasesAndVisibilityOnlyPresets(t *testing.T) {
	aliasCases := map[string]string{
		"CC":                  "claude-code",
		"Claude_Code":         "claude-code",
		"openai codex":        "codex",
		"cursor_vscode":       "cursor",
		"AGY":                 "antigravity",
		"codeium-windsurf":    "windsurf",
		"Visual Studio Code":  "vscode",
		"open_code":           "opencode",
		"Gemini":              "gemini-cli",
		"kimi cli":            "kimi",
		"kiro ide":            "kiro-cli",
		"pi-mcp-adapter":      "pi",
		"Trae CN":             "trae",
		"qodercli":            "qoder",
		"z code":              "zcode",
		"codebuddy_ai":        "codebuddy",
		"workbuddy-intl":      "workbuddy",
		"deepseek harness":    "dsh",
		"claude-dev":          "cline",
		"Zed Editor":          "zed",
	}
	for alias, want := range aliasCases {
		got, ok := ResolvePresetClientID(alias)
		if !ok || got != want {
			t.Errorf("ResolvePresetClientID(%q) = (%q, %v), want (%q, true)", alias, got, ok, want)
		}
	}

	// 仅可见性预设：支持识别但不可自动写入，候选路径为空
	env := Env{HomeDir: t.TempDir(), GOOS: "linux"}
	for _, id := range []string{"dsh", "cline", "zed"} {
		st, err := DetectClient(env, id, "", "")
		if err != nil {
			t.Fatalf("DetectClient(%q) unexpected err: %v", id, err)
		}
		if st.Supported || len(st.CandidatePaths) != 0 {
			t.Errorf("unsupported preset %q returned supported=%v paths=%v", id, st.Supported, st.CandidatePaths)
		}
		if _, _, err := ResolveWhitelistedPath(id, "", env); err == nil {
			t.Errorf("ResolveWhitelistedPath(%q) should fail for unsupported preset", id)
		}
	}

	if got := NormalizeVisibilityAgentID("  "); got != "unknown" {
		t.Errorf("blank visibility = %q, want unknown", got)
	}
	if got := NormalizeVisibilityAgentID("DEFAULT"); got != "unknown" {
		t.Errorf("default visibility = %q, want unknown", got)
	}
	if got := NormalizeVisibilityAgentID("VS Code"); got != "vscode" {
		t.Errorf("VS Code visibility = %q, want vscode", got)
	}
	if got := NormalizeVisibilityAgentID("CustomAgent"); got != "customagent" {
		t.Errorf("CustomAgent visibility = %q, want customagent", got)
	}

	if k, ok := NormalizeClientKind("Claude-Code"); !ok || k != "claude-code" {
		t.Errorf("NormalizeClientKind failed: %q %v", k, ok)
	}
	for _, bad := range []string{"", "-abc", "abc-", "bad_char", strings.Repeat("a", 33)} {
		if _, ok := NormalizeClientKind(bad); ok {
			t.Errorf("NormalizeClientKind(%q) should be invalid", bad)
		}
	}
}

func TestResolveWhitelistedPathRejectsArbitraryAndTraversal(t *testing.T) {
	tmp := t.TempDir()
	env := Env{HomeDir: tmp, AppDataDir: filepath.Join(tmp, "cfg"), GOOS: "linux"}

	// 默认返回主路径
	_, p, err := ResolveWhitelistedPath("cursor", "", env)
	if err != nil {
		t.Fatal(err)
	}
	want := filepath.Join(tmp, ".cursor", "mcp.json")
	if p != want {
		t.Fatalf("got %q, want %q", p, want)
	}

	// 拒绝任意路径与 .. 穿越（直接字符串拼接以保留原始 ".." 片段）
	for _, bad := range []string{"/etc/passwd", tmp + "/.cursor/../.cursor/mcp.json", "../mcp.json"} {
		if _, _, err := ResolveWhitelistedPath("cursor", bad, env); err == nil {
			t.Errorf("expected error for path %q", bad)
		}
	}

	// Windows 大小写不敏感匹配白名单
	winEnv := Env{HomeDir: `C:\Users\Alice`, AppDataDir: `C:\Users\Alice\AppData\Roaming`, GOOS: "windows"}
	_, wp, err := ResolveWhitelistedPath("trae", `c:/users/alice/appdata/roaming/trae cn/user/mcp.json`, winEnv)
	if err != nil {
		t.Fatalf("expected case-insensitive windows match, got %v", err)
	}
	if wp != `C:\Users\Alice\AppData\Roaming\Trae CN\User\mcp.json` {
		t.Fatalf("unexpected resolved windows path: %q", wp)
	}
}
