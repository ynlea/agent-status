package skillclients

import (
	"errors"
	"reflect"
	"testing"
)

func TestAll30BuiltInPresetsAndAliases(t *testing.T) {
	all := AllPresets()
	wantCount := len(CoreMCPPresetIDs) + len(AdditionalMonitoredPresetIDs)
	if len(all) != wantCount || wantCount != 30 {
		t.Fatalf("expected 30 built-in presets (19 core + 11 additional), got %d", len(all))
	}

	core := CoreMCPPresets()
	coreIDs := make([]string, len(core))
	for i, s := range core {
		coreIDs[i] = s.ID
	}
	if !reflect.DeepEqual(coreIDs, CoreMCPPresetIDs) {
		t.Fatalf("core preset IDs mismatch:\ngot:  %v\nwant: %v", coreIDs, CoreMCPPresetIDs)
	}

	aliases := map[string]string{
		"claude":             "claude-code",
		"CC":                 "claude-code",
		"Claude_Code":        "claude-code",
		"openai codex":       "codex",
		"AGY":                "antigravity",
		"antigravity-cli":    "antigravity",
		"vs code":            "vscode",
		"open-code":          "opencode",
		"gemini":             "gemini-cli",
		"kimi-code":          "kimi",
		"kiro":               "kiro-cli",
		"Trae CN":            "trae",
		"Qoder CN":           "qoder",
		"deepseek harness":   "dsh",
		"claude-dev":         "cline",
		"zed editor":         "zed",
		"github copilot":     "copilot",
		"oh-my-pi":           "omp",
		"qwen code":          "qwen",
		"clawdbot":           "openclaw",
		"hermes-agent":       "hermes",
		"roo code":           "roo",
		"kilocode":           "kilo",
		"sourcegraph-amp":    "amp",
		"factory-droid":      "droid",
		"block goose":        "goose",
		"grok-cli":           "grok",
	}
	for alias, want := range aliases {
		got, ok := ResolveClientID(alias)
		if !ok || got != want {
			t.Errorf("ResolveClientID(%q) = (%q, %v), want (%q, true)", alias, got, ok, want)
		}
	}
}

func TestCrossPlatformGlobalPathsCriticalFacts(t *testing.T) {
	linuxEnv := Env{
		HomeDir:       "/home/alice",
		AppDataDir:    "/home/alice/.config",
		XDGConfigHome: "/home/alice/.xdg",
		GOOS:          "linux",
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
		linuxPaths []string
		macPaths   []string
		winPaths   []string
		globalMode DeployMode
		projMode   DeployMode
	}{
		{
			id:         "claude-code",
			linuxPaths: []string{"/home/alice/.claude/skills"},
			macPaths:   []string{"/Users/alice/.claude/skills"},
			winPaths:   []string{`C:\Users\alice\.claude\skills`},
			globalMode: DeployModeAuto,
			projMode:   DeployModeAuto,
		},
		{
			id:         "codex",
			linuxPaths: []string{"/home/alice/.codex/skills", "/home/alice/.agents/skills"},
			macPaths:   []string{"/Users/alice/.codex/skills", "/Users/alice/.agents/skills"},
			winPaths:   []string{`C:\Users\alice\.codex\skills`, `C:\Users\alice\.agents\skills`},
			globalMode: DeployModeAuto,
			projMode:   DeployModeAuto,
		},
		{
			id:         "cursor",
			linuxPaths: []string{"/home/alice/.cursor/skills", "/home/alice/.agents/skills"},
			macPaths:   []string{"/Users/alice/.cursor/skills", "/Users/alice/.agents/skills"},
			winPaths:   []string{`C:\Users\alice\.cursor\skills`, `C:\Users\alice\.agents\skills`},
			globalMode: DeployModeCopy,
			projMode:   DeployModeAuto,
		},
		{
			id:         "antigravity",
			linuxPaths: []string{"/home/alice/.gemini/config/skills", "/home/alice/.gemini/antigravity-cli/skills"},
			macPaths:   []string{"/Users/alice/.gemini/config/skills", "/Users/alice/.gemini/antigravity-cli/skills"},
			winPaths:   []string{`C:\Users\alice\.gemini\config\skills`, `C:\Users\alice\.gemini\antigravity-cli\skills`},
			globalMode: DeployModeCopy,
			projMode:   DeployModeCopy,
		},
		{
			id:         "opencode",
			linuxPaths: []string{"/home/alice/.xdg/opencode/skills", "/home/alice/.agents/skills"},
			macPaths:   []string{"/Users/alice/.config/opencode/skills", "/Users/alice/.agents/skills"},
			winPaths:   []string{`C:\Users\alice\.config\opencode\skills`, `C:\Users\alice\.agents\skills`},
			globalMode: DeployModeCopy,
			projMode:   DeployModeCopy,
		},
		{
			id:         "trae",
			linuxPaths: []string{"/home/alice/.trae/skills", "/home/alice/.trae-cn/skills"},
			macPaths:   []string{"/Users/alice/.trae/skills", "/Users/alice/.trae-cn/skills"},
			winPaths:   []string{`C:\Users\alice\.trae\skills`, `C:\Users\alice\.trae-cn\skills`},
			globalMode: DeployModeAuto,
			projMode:   DeployModeAuto,
		},
		{
			id:         "qoder",
			linuxPaths: []string{"/home/alice/.qoder/skills", "/home/alice/.qoder-cn/skills"},
			macPaths:   []string{"/Users/alice/.qoder/skills", "/Users/alice/.qoder-cn/skills"},
			winPaths:   []string{`C:\Users\alice\.qoder\skills`, `C:\Users\alice\.qoder-cn\skills`},
			globalMode: DeployModeAuto,
			projMode:   DeployModeAuto,
		},
		{
			id:         "workbuddy",
			linuxPaths: []string{"/home/alice/.workbuddy/skills"},
			macPaths:   []string{"/Users/alice/.workbuddy/skills"},
			winPaths:   []string{`C:\Users\alice\.workbuddy\skills`},
			globalMode: DeployModeCopy,
			projMode:   DeployModeCopy,
		},
		{
			id:         "cline",
			linuxPaths: []string{"/home/alice/.cline/skills", "/home/alice/.agents/skills"},
			macPaths:   []string{"/Users/alice/.cline/skills", "/Users/alice/.agents/skills"},
			winPaths:   []string{`C:\Users\alice\.cline\skills`, `C:\Users\alice\.agents\skills`},
			globalMode: DeployModeCopy,
			projMode:   DeployModeCopy,
		},
		{
			id:         "zed",
			linuxPaths: []string{"/home/alice/.agents/skills"},
			macPaths:   []string{"/Users/alice/.agents/skills"},
			winPaths:   []string{`C:\Users\alice\.agents\skills`},
			globalMode: DeployModeAuto,
			projMode:   DeployModeAuto,
		},
		{
			id:         "hermes",
			linuxPaths: []string{"/home/alice/.hermes/skills", "/home/alice/.agents/skills"},
			macPaths:   []string{"/Users/alice/.hermes/skills", "/Users/alice/.agents/skills"},
			winPaths:   []string{`C:\Users\alice\.hermes\skills`, `C:\Users\alice\.agents\skills`},
			globalMode: DeployModeCopy,
			projMode:   DeployModeCopy,
		},
	}

	for _, tc := range cases {
		t.Run(tc.id, func(t *testing.T) {
			spec, ok := LookupPreset(tc.id)
			if !ok {
				t.Fatalf("preset %q missing", tc.id)
			}
			if got := EffectiveDeployMode(spec, ScopeGlobal, false, ""); got != tc.globalMode {
				t.Errorf("global EffectiveDeployMode = %q, want %q", got, tc.globalMode)
			}
			if got := EffectiveDeployMode(spec, ScopeProject, false, ""); got != tc.projMode {
				t.Errorf("project EffectiveDeployMode = %q, want %q", got, tc.projMode)
			}
			// 跨界 WSL 无论任何代理或覆盖项都必须强制 copy
			if got := EffectiveDeployMode(spec, ScopeGlobal, true, DeployModeSymlink); got != DeployModeCopy {
				t.Errorf("cross-boundary EffectiveDeployMode = %q, want copy", got)
			}

			gotLinux, err := CandidateGlobalPaths(tc.id, linuxEnv)
			if err != nil {
				t.Fatalf("linux CandidateGlobalPaths: %v", err)
			}
			if !reflect.DeepEqual(gotLinux, tc.linuxPaths) {
				t.Errorf("linux paths mismatch:\ngot:  %v\nwant: %v", gotLinux, tc.linuxPaths)
			}

			gotMac, err := CandidateGlobalPaths(tc.id, darwinEnv)
			if err != nil {
				t.Fatalf("darwin CandidateGlobalPaths: %v", err)
			}
			if !reflect.DeepEqual(gotMac, tc.macPaths) {
				t.Errorf("darwin paths mismatch:\ngot:  %v\nwant: %v", gotMac, tc.macPaths)
			}

			gotWin, err := CandidateGlobalPaths(tc.id, winEnv)
			if err != nil {
				t.Fatalf("windows CandidateGlobalPaths: %v", err)
			}
			if !reflect.DeepEqual(gotWin, tc.winPaths) {
				t.Errorf("windows paths mismatch:\ngot:  %v\nwant: %v", gotWin, tc.winPaths)
			}
		})
	}

	// 验证 Zed 项目级也仅使用 .agents/skills
	zedSpec, _ := LookupPreset("zed")
	if !zedSpec.UsesUniversalAsPrimary || !reflect.DeepEqual(zedSpec.ProjectRelPaths, []string{".agents/skills"}) {
		t.Fatalf("unexpected zed spec: %+v", zedSpec)
	}

	// 验证全部 30 个内置预设在 Linux / macOS / Windows 上均可正常解析主目录且元数据合法
	for _, spec := range AllPresets() {
		if spec.MaxScanDepth < 1 {
			t.Errorf("preset %q has invalid MaxScanDepth %d", spec.ID, spec.MaxScanDepth)
		}
		if normalizeDeployMode(spec.DefaultDeployMode) == "" {
			t.Errorf("preset %q has invalid DefaultDeployMode %q", spec.ID, spec.DefaultDeployMode)
		}
		for _, env := range []Env{linuxEnv, darwinEnv, winEnv} {
			primary, err := PrimaryGlobalTarget(spec.ID, env)
			if err != nil || primary.Path == "" {
				t.Errorf("PrimaryGlobalTarget(%q, %s) failed: %+v err=%v", spec.ID, env.GOOS, primary, err)
			}
		}
	}
}

func TestEnvOverridesAcrossAll11Variables(t *testing.T) {
	envMap := map[string]string{
		"CLAUDE_CONFIG_DIR":   "/opt/claude-custom",
		"CODEX_HOME":          "/opt/codex-custom",
		"GEMINI_CLI_HOME":     "/opt/gemini-home",
		"OPENCODE_CONFIG_DIR": "/opt/opencode-cfg",
		"PI_CODING_AGENT_DIR": "/opt/pi-agent",
		"DSH_HOME":            "/opt/dsh-home",
		"CLINE_DIR":           "/opt/cline-dir",
		"COPILOT_HOME":        "/opt/copilot-home",
		"OPENCLAW_STATE_DIR":  "/opt/openclaw-state",
		"HERMES_HOME":         "/opt/hermes-home",
		"GROK_HOME":           "/opt/grok-home",
	}
	env := Env{
		HomeDir: "/home/alice",
		GOOS:    "linux",
		Environ: func(k string) string { return envMap[k] },
	}

	cases := []struct {
		client string
		want   []string
	}{
		{"claude-code", []string{"/opt/claude-custom/skills"}},
		// CODEX_HOME 不平移 ~/.agents/skills
		{"codex", []string{"/opt/codex-custom/skills", "/home/alice/.agents/skills"}},
		// GEMINI_CLI_HOME 同时平移 .gemini/skills 与 .agents/skills
		{"gemini-cli", []string{"/opt/gemini-home/.gemini/skills", "/opt/gemini-home/.agents/skills"}},
		{"opencode", []string{"/opt/opencode-cfg/skills", "/home/alice/.agents/skills"}},
		{"pi", []string{"/opt/pi-agent/skills", "/home/alice/.agents/skills"}},
		{"dsh", []string{"/opt/dsh-home/skills", "/home/alice/.agents/skills"}},
		{"cline", []string{"/opt/cline-dir/skills", "/home/alice/.agents/skills"}},
		{"copilot", []string{"/opt/copilot-home/skills", "/home/alice/.agents/skills"}},
		{"vscode", []string{"/opt/copilot-home/skills", "/home/alice/.agents/skills"}},
		{"openclaw", []string{"/opt/openclaw-state/skills", "/home/alice/.agents/skills"}},
		{"hermes", []string{"/opt/hermes-home/skills", "/home/alice/.agents/skills"}},
		{"grok", []string{"/opt/grok-home/skills", "/home/alice/.agents/skills"}},
		// omp 固定读取 ~/.omp/agent/skills，不受 PI_CODING_AGENT_DIR 影响
		{"omp", []string{"/home/alice/.omp/agent/skills", "/home/alice/.agents/skills"}},
	}

	for _, tc := range cases {
		got, err := CandidateGlobalPaths(tc.client, env)
		if err != nil {
			t.Fatalf("CandidateGlobalPaths(%q): %v", tc.client, err)
		}
		if !reflect.DeepEqual(got, tc.want) {
			t.Errorf("CandidateGlobalPaths(%q) = %v, want %v", tc.client, got, tc.want)
		}
	}
}

func TestDeployFallbackChain(t *testing.T) {
	if got := DeployFallbackChain(DeployModeAuto, "linux", false); !reflect.DeepEqual(got, []DeployMode{DeployModeSymlink}) {
		t.Errorf("linux auto chain = %v, want [symlink]", got)
	}
	if got := DeployFallbackChain(DeployModeAuto, "darwin", false); !reflect.DeepEqual(got, []DeployMode{DeployModeSymlink}) {
		t.Errorf("darwin auto chain = %v, want [symlink]", got)
	}
	if got := DeployFallbackChain(DeployModeAuto, "windows", false); !reflect.DeepEqual(got, []DeployMode{DeployModeSymlink, DeployModeJunction, DeployModeCopy}) {
		t.Errorf("windows auto chain = %v, want [symlink junction copy]", got)
	}
	if got := DeployFallbackChain(DeployModeAuto, "windows", true); !reflect.DeepEqual(got, []DeployMode{DeployModeCopy}) {
		t.Errorf("cross-boundary auto chain = %v, want [copy]", got)
	}
	if got := DeployFallbackChain(DeployModeSymlink, "linux", true); !reflect.DeepEqual(got, []DeployMode{DeployModeCopy}) {
		t.Errorf("cross-boundary symlink override chain = %v, want [copy]", got)
	}
}

func TestDefaultCentralSkillsDirAndOverrides(t *testing.T) {
	winEnv := Env{HomeDir: `C:\Users\alice`, GOOS: "windows"}
	if got := DefaultCentralSkillsDir(winEnv); got != `C:\Users\alice\.qingya\skills` {
		t.Errorf("windows default central dir = %q", got)
	}

	linuxEnv := Env{
		HomeDir: "/home/alice",
		GOOS:    "linux",
		Environ: func(k string) string {
			if k == CentralSkillsDirEnv {
				return "~/custom-skills-root"
			}
			return ""
		},
	}
	if got := DefaultCentralSkillsDir(linuxEnv); got != "/home/alice/custom-skills-root" {
		t.Errorf("env override central dir = %q, want /home/alice/custom-skills-root", got)
	}

	linuxEnv.CentralSkillsDir = "/srv/qingya-skills"
	if got := DefaultCentralSkillsDir(linuxEnv); got != "/srv/qingya-skills" {
		t.Errorf("Env.CentralSkillsDir = %q, want /srv/qingya-skills", got)
	}
	if got := ResolveCentralSkillsDir(linuxEnv, "/explicit/override"); got != "/explicit/override" {
		t.Errorf("explicit override = %q, want /explicit/override", got)
	}
	if got := CentralStoreDir("/srv/qingya-skills"); got != "/srv/qingya-skills/store" {
		t.Errorf("CentralStoreDir = %q", got)
	}
	if got := CentralSnapshotsDir("/srv/qingya-skills"); got != "/srv/qingya-skills/snapshots" {
		t.Errorf("CentralSnapshotsDir = %q", got)
	}
}

func TestCustomSkillClientSpecValidationAndLookup(t *testing.T) {
	env := Env{
		HomeDir: "/home/alice",
		GOOS:    "linux",
		CustomClients: []CustomSkillClientSpec{
			{
				ID:                    "my-agent",
				DisplayName:           "My Internal Agent",
				GlobalDir:             "~/.my-agent/skills",
				ProjectRelDir:         ".my-agent/skills",
				DefaultDeployMode:     DeployModeCopy,
				ReadsUniversalGlobal:  true,
				ReadsUniversalProject: true,
				MaxScanDepth:          2,
			},
		},
	}

	spec, ok := LookupSpec(env, "my-agent")
	if !ok || !spec.Custom || spec.DefaultDeployMode != DeployModeCopy || spec.MaxScanDepth != 2 {
		t.Fatalf("unexpected custom spec: %+v ok=%v", spec, ok)
	}
	paths, err := CandidateGlobalPaths("my-agent", env)
	if err != nil {
		t.Fatalf("CandidateGlobalPaths(my-agent): %v", err)
	}
	want := []string{"/home/alice/.my-agent/skills", "/home/alice/.agents/skills"}
	if !reflect.DeepEqual(paths, want) {
		t.Errorf("custom paths = %v, want %v", paths, want)
	}

	badCases := []struct {
		name string
		spec CustomSkillClientSpec
		want error
	}{
		{
			name: "conflict_builtin",
			spec: CustomSkillClientSpec{ID: "claude", GlobalDir: "/tmp/x"},
			want: ErrInvalidPath,
		},
		{
			name: "traversal_global",
			spec: CustomSkillClientSpec{ID: "x-agent", GlobalDir: "/home/alice/../etc"},
			want: ErrPathTraversal,
		},
		{
			name: "relative_global",
			spec: CustomSkillClientSpec{ID: "x-agent", GlobalDir: "relative/skills"},
			want: ErrInvalidPath,
		},
		{
			name: "traversal_project",
			spec: CustomSkillClientSpec{ID: "x-agent", GlobalDir: "/tmp/x", ProjectRelDir: "../outside"},
			want: ErrPathTraversal,
		},
		{
			name: "abs_project",
			spec: CustomSkillClientSpec{ID: "x-agent", GlobalDir: "/tmp/x", ProjectRelDir: "/etc/skills"},
			want: ErrInvalidPath,
		},
	}
	for _, bc := range badCases {
		t.Run(bc.name, func(t *testing.T) {
			_, err := ValidateCustomClientSpec(bc.spec, env)
			if !errors.Is(err, bc.want) {
				t.Errorf("ValidateCustomClientSpec(%+v) err = %v, want %v", bc.spec, err, bc.want)
			}
		})
	}
}
