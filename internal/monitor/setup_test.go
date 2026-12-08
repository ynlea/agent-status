package monitor

import (
	"encoding/json"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/ynlea/agent-status/pkg/apitypes"
)

func TestSetupDetectCoversAll26Agents(t *testing.T) {
	home := t.TempDir()
	// Pretend claude and opencode are installed locally.
	_ = os.MkdirAll(filepath.Join(home, ".claude"), 0o755)
	_ = os.MkdirAll(filepath.Join(home, ".config", "opencode"), 0o755)

	cfg := &Config{MarkersDir: filepath.Join(home, ".agent-status", "markers")}
	agents := DetectStatusAgents(cfg, SetupOptions{HomeDir: home, WorkDir: home, BinaryPath: "/usr/local/bin/agent-status-monitor"})
	if len(agents) != 26 {
		t.Fatalf("detected agents count=%d want 26", len(agents))
	}
	bySlug := map[string]apitypes.MonitorStatusAgentInfo{}
	for _, a := range agents {
		bySlug[a.Agent] = a
	}
	if !bySlug["claude"].Installed || bySlug["claude"].HookInstalled {
		t.Fatalf("claude detect unexpected: %+v", bySlug["claude"])
	}
	if !bySlug["opencode"].Installed || !bySlug["opencode"].SupportsHook {
		t.Fatalf("opencode detect unexpected: %+v", bySlug["opencode"])
	}
	if bySlug["zed"].SupportsHook || bySlug["zed"].Paradigm != ParadigmPassive {
		t.Fatalf("zed should be passive non-hook: %+v", bySlug["zed"])
	}
}

func TestSetupInstallPreserveUserConfigSafetyAndUninstall(t *testing.T) {
	home := t.TempDir()
	workDir := t.TempDir()
	t.Setenv("XDG_CONFIG_HOME", filepath.Join(home, ".config"))
	opts := SetupOptions{
		HomeDir:    home,
		WorkDir:    workDir,
		BinaryPath: "/opt/bin/agent-status-monitor",
		MarkersDir: filepath.Join(home, ".agent-status", "markers"),
		GOOS:       "linux",
	}

	// 1. Claude: pre-seed existing user settings & custom hook; verify backup, idempotency, preservation, and clean uninstall.
	claudeSettings := filepath.Join(home, ".claude", "settings.json")
	_ = os.MkdirAll(filepath.Dir(claudeSettings), 0o755)
	seed := `{"theme":"dark","hooks":{"PreToolUse":[{"hooks":[{"type":"command","command":"my-custom-lint"}]}]}}`
	_ = os.WriteFile(claudeSettings, []byte(seed), 0o600)

	r1 := SetupStatusAgent("claude", opts)
	if !r1.OK || r1.BackupPath == "" {
		t.Fatalf("claude setup failed or missing backup: %+v", r1)
	}
	// Idempotent second run must not duplicate our hooks.
	r2 := SetupStatusAgent("claude", opts)
	if !r2.OK {
		t.Fatalf("claude second setup failed: %+v", r2)
	}
	raw, _ := os.ReadFile(claudeSettings)
	if !strings.Contains(string(raw), "my-custom-lint") || strings.Count(string(raw), "--event PreToolUse") != 1 || !strings.Contains(string(raw), "--event SubagentStart") {
		t.Fatalf("claude settings corrupted, duplicated, or missing SubagentStart: %s", string(raw))
	}
	u1 := UninstallStatusAgent("claude", opts)
	if !u1.OK {
		t.Fatalf("claude uninstall failed: %+v", u1)
	}
	rawAfter, _ := os.ReadFile(claudeSettings)
	if !strings.Contains(string(rawAfter), "my-custom-lint") || strings.Contains(string(rawAfter), "agent-status-monitor") {
		t.Fatalf("claude uninstall should preserve user hook & remove managed hooks: %s", string(rawAfter))
	}

	// 2. Antigravity safety contract: top-level "agent-status" group with ONLY PreInvocation and Stop — NEVER PreToolUse, preserving sibling namespaces!
	agyPath := filepath.Join(home, ".gemini", "config", "hooks.json")
	_ = os.MkdirAll(filepath.Dir(agyPath), 0o755)
	_ = os.WriteFile(agyPath, []byte(`{"other-tool":{"Stop":[{"type":"command","command":"echo ok"}]}}`+"\n"), 0o600)
	agyRes := SetupStatusAgent("antigravity", opts)
	if !agyRes.OK {
		t.Fatalf("antigravity setup failed: %+v", agyRes)
	}
	agyRaw, _ := os.ReadFile(agyRes.ConfigPath)
	if strings.Contains(string(agyRaw), "PreToolUse") || !strings.Contains(string(agyRaw), `"agent-status"`) || !strings.Contains(string(agyRaw), `"other-tool"`) || !strings.Contains(string(agyRaw), "PreInvocation") || !strings.Contains(string(agyRaw), "Stop") {
		t.Fatalf("antigravity hooks violated safety/namespace contract: %s", string(agyRaw))
	}
	if u := UninstallStatusAgent("antigravity", opts); !u.OK {
		t.Fatalf("antigravity uninstall failed: %+v", u)
	}
	agyAfter, _ := os.ReadFile(agyRes.ConfigPath)
	if strings.Contains(string(agyAfter), `"agent-status"`) || !strings.Contains(string(agyAfter), `"other-tool"`) {
		t.Fatalf("antigravity uninstall should preserve sibling groups: %s", string(agyAfter))
	}

	// 3. Copilot safety contract: NEVER permissionRequest!
	copRes := SetupStatusAgent("copilot", opts)
	if !copRes.OK {
		t.Fatalf("copilot setup failed: %+v", copRes)
	}
	copRaw, _ := os.ReadFile(copRes.ConfigPath)
	if strings.Contains(string(copRaw), "permissionRequest") || !strings.Contains(string(copRaw), "notification") || !strings.Contains(string(copRaw), "subagentStart") {
		t.Fatalf("copilot hooks violated safety/subagent contract: %s", string(copRaw))
	}

	// 4. CodeBuddy Windows Git Bash slash normalization!
	winOpts := opts
	winOpts.GOOS = "windows"
	winOpts.BinaryPath = `C:\Program Files\agent-status\agent-status-monitor.exe`
	cbRes := SetupStatusAgent("codebuddy", winOpts)
	if !cbRes.OK {
		t.Fatalf("codebuddy setup failed: %+v", cbRes)
	}
	cbRaw, _ := os.ReadFile(cbRes.ConfigPath)
	if strings.Contains(string(cbRaw), `C:\\Program Files`) || !strings.Contains(string(cbRaw), `C:/Program Files/agent-status/agent-status-monitor.exe`) {
		t.Fatalf("codebuddy Windows path should use forward slashes: %s", string(cbRaw))
	}

	// 5. Codex TOML managed block preserves existing model config & uninstalls cleanly.
	codexTOML := filepath.Join(home, ".codex", "config.toml")
	_ = os.MkdirAll(filepath.Dir(codexTOML), 0o755)
	_ = os.WriteFile(codexTOML, []byte("model = \"gpt-5\"\n"), 0o600)
	if res := SetupStatusAgent("codex", opts); !res.OK {
		t.Fatalf("codex setup failed: %+v", res)
	}
	codexRaw, _ := os.ReadFile(codexTOML)
	if !strings.Contains(string(codexRaw), `model = "gpt-5"`) || !strings.Contains(string(codexRaw), managedBlockStart) {
		t.Fatalf("codex toml invalid: %s", string(codexRaw))
	}
	if res := UninstallStatusAgent("codex", opts); !res.OK {
		t.Fatalf("codex uninstall failed: %+v", res)
	}
	codexAfter, _ := os.ReadFile(codexTOML)
	if !strings.Contains(string(codexAfter), `model = "gpt-5"`) || strings.Contains(string(codexAfter), managedBlockStart) {
		t.Fatalf("codex uninstall left junk or lost user config: %s", string(codexAfter))
	}

	// 6. Goose YAML + Kiro flat JSON + OpenCode dual 1.x/2.x + Hermes Python + OMP 4-state.
	for _, slug := range []string{"goose", "kiro", "opencode", "hermes", "omp", "openclaw", "amp"} {
		res := SetupStatusAgent(slug, opts)
		if !res.OK {
			t.Fatalf("%s setup failed: %+v", slug, res)
		}
	}
	// Verify OpenCode wrote BOTH 1.x and 2.x plugin files and caches subagent parent metadata.
	for _, p := range []string{
		filepath.Join(home, ".config", "opencode", "plugin", "agent-status.js"),
		filepath.Join(home, ".config", "opencode", "plugins", "agent-status", "tui.js"),
	} {
		data, err := os.ReadFile(p)
		if err != nil || !strings.Contains(string(data), ManagedSentinel) || !strings.Contains(string(data), "sessionMetaCache") {
			t.Fatalf("expected managed opencode plugin with sessionMetaCache at %s, err=%v", p, err)
		}
	}

	// 7. Unmanaged plugin file protection: NEVER overwrite user-authored plugin without sentinel.
	userPi := filepath.Join(home, ".pi", "agent", "extensions", "agent-status.js")
	_ = os.MkdirAll(filepath.Dir(userPi), 0o755)
	_ = os.WriteFile(userPi, []byte("// user custom code\n"), 0o644)
	if res := SetupStatusAgent("pi", opts); res.OK {
		t.Fatalf("expected unmanaged user plugin to be protected from overwrite")
	}
	if res := UninstallStatusAgent("pi", opts); res.OK {
		t.Fatalf("expected unmanaged user plugin to be protected from deletion")
	}

	// 8. Passive/log agent skips cleanly.
	if res := SetupStatusAgent("zed", opts); !res.OK || res.Action != "skip" {
		t.Fatalf("zed setup should skip cleanly: %+v", res)
	}
}

func TestDoctorAndRemoteStatusCommands(t *testing.T) {
	home := t.TempDir()
	fakeBin := filepath.Join(home, "agent-status-monitor")
	_ = os.WriteFile(fakeBin, []byte("#!/bin/sh\n"), 0o755)
	_ = os.MkdirAll(filepath.Join(home, ".claude"), 0o755)
	cfgPath := filepath.Join(home, "monitor.json")
	_ = os.WriteFile(cfgPath, []byte(`{"server_url":"http://127.0.0.1:8080","key":"secret"}`+"\n"), 0o600)

	cfg := &Config{
		ServerURL:  "http://127.0.0.1:8080",
		Key:        "secret",
		ConfigPath: cfgPath,
		MarkersDir: filepath.Join(home, ".agent-status", "markers"),
	}
	opts := SetupOptions{
		HomeDir:    home,
		WorkDir:    home,
		BinaryPath: fakeBin,
		MarkersDir: cfg.MarkersDir,
	}

	doc := RunStatusDoctor(cfg, opts)
	if !doc.OK || !doc.BinaryExists || !doc.MarkersWritable || !doc.MarkerRoundTrip {
		t.Fatalf("doctor unexpected: %+v", doc)
	}

	// Exercise remote get_status_config + setup_status_hooks through CommandController.
	cc := &CommandController{
		Cfg:              cfg,
		SetupOptsForTest: &opts,
	}
	rawSnap, err := cc.runMonitorCommand(apitypes.MachineCommand{Type: apitypes.CommandTypeGetStatusConfig})
	if err != nil {
		t.Fatalf("get_status_config err: %v", err)
	}
	var snap apitypes.MonitorStatusConfigSnapshot
	if err := json.Unmarshal([]byte(rawSnap), &snap); err != nil || len(snap.Agents) != 26 {
		t.Fatalf("bad get_status_config snapshot: err=%v len=%d", err, len(snap.Agents))
	}

	disabled := []string{"zed"}
	rawSetup, err := cc.runMonitorCommand(apitypes.MachineCommand{
		Type: apitypes.CommandTypeSetupStatusHooks,
		Payload: apitypes.CommandPayload{
			StatusDisabledAgents: &disabled,
			StatusModes:          map[string]string{"codex": StatusModeFile},
			InstallAgents:        []string{"claude"},
		},
	})
	if err != nil {
		t.Fatalf("setup_status_hooks err: %v", err)
	}
	var after apitypes.MonitorStatusConfigSnapshot
	if err := json.Unmarshal([]byte(rawSetup), &after); err != nil {
		t.Fatal(err)
	}
	if len(after.Results) != 1 || !after.Results[0].OK {
		t.Fatalf("expected claude install result ok, got %+v", after.Results)
	}
	if !cfg.StatusAgentDisabled("zed") || cfg.StatusAgentMode("codex") != StatusModeFile {
		t.Fatalf("in-memory status config not updated")
	}
	// Verify persisted monitor.json retained server_url/key AND saved status fields.
	savedRaw, _ := os.ReadFile(cfgPath)
	if !strings.Contains(string(savedRaw), `"status_disabled_agents"`) || !strings.Contains(string(savedRaw), `"status_modes"`) || !strings.Contains(string(savedRaw), `"server_url"`) {
		t.Fatalf("monitor.json persistence incomplete: %s", string(savedRaw))
	}
}
