package monitor

import (
	"bytes"
	"encoding/json"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strings"
	"time"

	"github.com/ynlea/agent-status/pkg/apitypes"
	"github.com/ynlea/agent-status/pkg/buildinfo"
)

const (
	managedBlockStart = "# agent-status-managed:start"
	managedBlockEnd   = "# agent-status-managed:end"
	managedCmdMarker  = " hook --agent "
)

// SetupOptions allows tests and CLI callers to override home/workdir/binary/markers paths.
type SetupOptions struct {
	HomeDir    string
	WorkDir    string
	BinaryPath string
	MarkersDir string
	GOOS       string // defaults to runtime.GOOS; override in cross-platform unit tests
}

func (o SetupOptions) home() string {
	if strings.TrimSpace(o.HomeDir) != "" {
		return o.HomeDir
	}
	h, _ := os.UserHomeDir()
	return h
}

func (o SetupOptions) workDir() string {
	if strings.TrimSpace(o.WorkDir) != "" {
		return o.WorkDir
	}
	wd, _ := os.Getwd()
	return wd
}

func (o SetupOptions) goos() string {
	if strings.TrimSpace(o.GOOS) != "" {
		return o.GOOS
	}
	return runtime.GOOS
}

func (o SetupOptions) binary() string {
	if strings.TrimSpace(o.BinaryPath) != "" {
		return o.BinaryPath
	}
	exe, err := os.Executable()
	if err == nil && exe != "" {
		if real, rerr := filepath.EvalSymlinks(exe); rerr == nil {
			exe = real
		}
		return exe
	}
	return "agent-status-monitor"
}

// DoctorReport summarizes local monitor health for `agent-status-monitor doctor`.
type DoctorReport struct {
	OK               bool                              `json:"ok"`
	BinaryPath       string                            `json:"binary_path"`
	BinaryExists     bool                              `json:"binary_exists"`
	MarkersDir       string                            `json:"markers_dir"`
	MarkersWritable  bool                              `json:"markers_writable"`
	MarkerRoundTrip  bool                              `json:"marker_round_trip"`
	InstalledAgents  int                               `json:"installed_agents"`
	HookedAgents     int                               `json:"hooked_agents"`
	UnhookedEditable []string                          `json:"unhooked_editable,omitempty"`
	Warnings         []string                          `json:"warnings,omitempty"`
	Agents           []apitypes.MonitorStatusAgentInfo `json:"agents"`
}

// BuildStatusConfigSnapshot returns the full remote/local snapshot of status config & all 26 agents.
func BuildStatusConfigSnapshot(cfg *Config, opts SetupOptions, results []apitypes.MonitorStatusOpResult) apitypes.MonitorStatusConfigSnapshot {
	markersDir := opts.MarkersDir
	if markersDir == "" && cfg != nil {
		markersDir = cfg.EffectiveMarkersDir()
	}
	disabled := []string{}
	modes := map[string]string{}
	cfgPath := ""
	if cfg != nil {
		cfg.mu.RLock()
		disabled = append(disabled, cfg.StatusDisabledAgents...)
		for k, v := range cfg.StatusModes {
			modes[k] = v
		}
		cfgPath = cfg.ConfigPath
		cfg.mu.RUnlock()
	}
	return apitypes.MonitorStatusConfigSnapshot{
		Version:              buildinfo.Version,
		OS:                   opts.goos(),
		Arch:                 runtime.GOARCH,
		ConfigPath:           cfgPath,
		MarkersDir:           markersDir,
		StatusDisabledAgents: disabled,
		StatusModes:          modes,
		Agents:               DetectStatusAgents(cfg, opts),
		Results:              results,
	}
}

// DetectStatusAgents probes all 26 supported agents for local presence and hook/plugin wiring.
func DetectStatusAgents(cfg *Config, opts SetupOptions) []apitypes.MonitorStatusAgentInfo {
	home := opts.home()
	out := make([]apitypes.MonitorStatusAgentInfo, 0, len(allAgentSpecs))
	for _, spec := range allAgentSpecs {
		cfgPaths := agentConfigPaths(spec.Slug, home, opts.workDir(), opts.goos())
		primaryPath := ""
		if len(cfgPaths) > 0 {
			primaryPath = cfgPaths[0]
		}
		installed := detectAgentInstalled(spec.Slug, home, opts.workDir(), cfg, cfgPaths)
		hooked := false
		if spec.SupportsHook {
			hooked = detectHookOrPluginInstalled(spec.Slug, cfgPaths)
		}
		mode := StatusModeAuto
		disabled := false
		if cfg != nil {
			mode = cfg.StatusAgentMode(spec.Slug)
			disabled = cfg.StatusAgentDisabled(spec.Slug)
		}
		out = append(out, apitypes.MonitorStatusAgentInfo{
			Agent:            spec.Slug,
			Paradigm:         spec.Paradigm,
			Installed:        installed,
			HookInstalled:    hooked,
			SupportsHook:     spec.SupportsHook,
			SupportsConfirm:  spec.SupportsConfirm,
			SupportsDone:     spec.SupportsDone,
			SupportsSubagent: spec.SupportsSubagent,
			Mode:             mode,
			Disabled:         disabled,
			ConfigPath:       primaryPath,
			Note:             spec.Note,
			Capabilities:     spec.CapabilitiesList(),
		})
	}
	return out
}

// SetupStatusAgent idempotently installs the managed hook or plugin for one agent with backup.
func SetupStatusAgent(agent string, opts SetupOptions) apitypes.MonitorStatusOpResult {
	slug := sanitizeAgentSlug(agent)
	spec, ok := LookupAgentSpec(slug)
	if !ok {
		return apitypes.MonitorStatusOpResult{Agent: slug, Action: "install", OK: false, Message: "不支持的代理类型: " + slug}
	}
	if !spec.SupportsHook {
		return apitypes.MonitorStatusOpResult{
			Agent:   slug,
			Action:  "skip",
			OK:      true,
			Message: "该代理通过只读本地日志自动监控，无需写入配置",
		}
	}

	home := opts.home()
	paths := agentConfigPaths(slug, home, opts.workDir(), opts.goos())
	if len(paths) == 0 {
		return apitypes.MonitorStatusOpResult{Agent: slug, Action: "install", OK: false, Message: "无法确定配置路径"}
	}
	bin := opts.binary()

	switch slug {
	case "claude", "dsh", "qwen", "droid", "grok", "codebuddy", "workbuddy":
		events := []string{
			"SessionStart", "UserPromptSubmit", "PreToolUse", "PostToolUse",
			"PostToolUseFailure", "PermissionRequest", "Notification",
			"SubagentStart", "Stop", "SubagentStop", "StopFailure", "SessionEnd",
		}
		return installJSONNestedHooks(slug, paths[0], bin, events, opts.goos(), slug == "codebuddy")

	case "gemini":
		events := []string{"SessionStart", "BeforeAgent", "BeforeTool", "AfterTool", "Notification", "AfterAgent", "SessionEnd"}
		return installJSONNestedHooks(slug, paths[0], bin, events, opts.goos(), false)

	case "copilot":
		// 严禁接入 deciding permissionRequest，仅接入只读生命周期与 notification。
		events := []string{"sessionStart", "userPromptSubmitted", "preToolUse", "postToolUse", "notification", "subagentStart", "agentStop", "subagentStop", "sessionEnd"}
		return installJSONNestedHooks(slug, paths[0], bin, events, opts.goos(), false)

	case "antigravity":
		// Antigravity hooks.json 采用顶层命名分组；严禁接入 PreToolUse（空 {} 会静默拒绝工具调用）。
		return installAntigravityHooks(paths[0], bin, opts.goos())

	case "kiro":
		events := []string{"agentSpawn", "userPromptSubmit", "preToolUse", "postToolUse", "stop"}
		return installJSONFlatHooks(slug, paths[0], bin, events, opts.goos())

	case "codex":
		events := []string{"SessionStart", "UserPromptSubmit", "PermissionRequest", "Stop", "SessionEnd"}
		return installTOMLHooks(slug, paths[0], bin, events, opts.goos())

	case "kimi":
		events := []string{"SessionStart", "UserPromptSubmit", "PreToolUse", "PostToolUse", "PermissionRequest", "Stop", "SessionEnd"}
		return installTOMLHooks(slug, paths[0], bin, events, opts.goos())

	case "goose":
		events := []string{"SessionStart", "PrePrompt", "PreToolUse", "PostToolUse", "PostResponse", "SessionEnd"}
		return installYAMLHooks(slug, paths[0], bin, events, opts.goos())

	case "pi":
		return installManagedPluginFile(slug, paths[0], PiFamilyPluginJS("pi"))
	case "omp":
		return installManagedPluginFile(slug, paths[0], OmpPluginJS())
	case "omo":
		return installManagedPluginFile(slug, paths[0], PiFamilyPluginJS("omo"))
	case "opencode":
		// 同步写入 OpenCode 1.x 与 2.x 兼容插件路径，确保任意版本均生效。
		content := OpenCodePluginJS("opencode")
		res1 := installManagedPluginFile(slug, paths[0], content)
		if !res1.OK {
			return res1
		}
		if len(paths) > 1 {
			res2 := installManagedPluginFile(slug, paths[1], content)
			if !res2.OK {
				return res2
			}
			res1.Message = "已写入 OpenCode 1.x 与 2.x 插件路径"
		}
		return res1
	case "kilo":
		return installManagedPluginFile(slug, paths[0], OpenCodePluginJS("kilo"))
	case "hermes":
		resYAML := installManagedPluginFile(slug, paths[0], HermesPluginYAML())
		if !resYAML.OK {
			return resYAML
		}
		if len(paths) > 1 {
			resPY := installManagedPluginFile(slug, paths[1], HermesPluginPY())
			if !resPY.OK {
				return resPY
			}
			resYAML.Message = "已写入 Hermes 插件（plugin.yaml + plugin.py）"
		}
		return resYAML
	case "openclaw":
		return installManagedPluginFile(slug, paths[0], OpenClawPluginJS())
	case "amp":
		return installManagedPluginFile(slug, paths[0], AmpPluginTS())
	default:
		return apitypes.MonitorStatusOpResult{Agent: slug, Action: "skip", OK: true, Message: "无需安装"}
	}
}

// UninstallStatusAgent cleanly removes only our managed hooks/plugins, preserving user config.
func UninstallStatusAgent(agent string, opts SetupOptions) apitypes.MonitorStatusOpResult {
	slug := sanitizeAgentSlug(agent)
	spec, ok := LookupAgentSpec(slug)
	if !ok {
		return apitypes.MonitorStatusOpResult{Agent: slug, Action: "uninstall", OK: false, Message: "不支持的代理类型: " + slug}
	}
	if !spec.SupportsHook {
		return apitypes.MonitorStatusOpResult{Agent: slug, Action: "skip", OK: true, Message: "该代理无受管配置"}
	}

	paths := agentConfigPaths(slug, opts.home(), opts.workDir(), opts.goos())
	if len(paths) == 0 {
		return apitypes.MonitorStatusOpResult{Agent: slug, Action: "uninstall", OK: false, Message: "无法确定配置路径"}
	}

	switch slug {
	case "claude", "dsh", "qwen", "droid", "grok", "codebuddy", "workbuddy", "gemini", "copilot":
		return uninstallJSONNestedHooks(slug, paths[0])
	case "antigravity":
		return uninstallAntigravityHooks(paths[0])
	case "kiro":
		return uninstallJSONFlatHooks(slug, paths[0])
	case "codex", "kimi", "goose":
		return uninstallManagedBlockFile(slug, paths[0])
	case "pi", "omp", "omo", "opencode", "kilo", "hermes", "openclaw", "amp":
		var removed []string
		for _, p := range paths {
			r := uninstallManagedPluginFile(slug, p)
			if !r.OK {
				return r
			}
			if r.ConfigPath != "" {
				removed = append(removed, r.ConfigPath)
			}
		}
		msg := "已清理受管插件文件"
		if len(removed) == 0 {
			msg = "未发现已安装的受管插件"
		}
		return apitypes.MonitorStatusOpResult{
			Agent:      slug,
			Action:     "uninstall",
			OK:         true,
			ConfigPath: paths[0],
			Message:    msg,
		}
	default:
		return apitypes.MonitorStatusOpResult{Agent: slug, Action: "skip", OK: true, Message: "无需卸载"}
	}
}

// RunStatusDoctor verifies binary path, marker bus write/read round-trip, and detected agent status.
func RunStatusDoctor(cfg *Config, opts SetupOptions) DoctorReport {
	bin := opts.binary()
	binExists := false
	if st, err := os.Stat(bin); err == nil && !st.IsDir() {
		binExists = true
	} else if _, err := exec.LookPath(bin); err == nil {
		binExists = true
	}

	markersDir := opts.MarkersDir
	if markersDir == "" && cfg != nil {
		markersDir = cfg.EffectiveMarkersDir()
	}
	if markersDir == "" {
		markersDir = filepath.Join(opts.home(), ".agent-status", "markers")
	}

	writable := false
	roundTrip := false
	testID := fmt.Sprintf("doctor-%d", time.Now().UnixNano())
	if _, err := WriteMarkerAtomic(markersDir, MarkerEntry{
		Agent:       "doctor",
		SessionID:   testID,
		DisplayName: "doctor-probe",
		State:       apitypes.StateIdle,
		Confidence:  apitypes.ConfidenceExact,
		Source:      "doctor",
		UpdatedAt:   time.Now().UTC(),
	}); err == nil {
		writable = true
		if got, ok := ReadMarker(markersDir, "doctor", testID); ok && got.SessionID == testID {
			roundTrip = true
		}
		_ = RemoveMarker(markersDir, "doctor", testID)
		_ = os.Remove(filepath.Join(markersDir, "doctor"))
	}

	agents := DetectStatusAgents(cfg, opts)
	installedCount := 0
	hookedCount := 0
	var unhooked []string
	var warnings []string
	for _, a := range agents {
		if a.Installed {
			installedCount++
			if a.SupportsHook {
				if a.HookInstalled {
					hookedCount++
				} else {
					unhooked = append(unhooked, a.Agent)
				}
			}
		}
	}
	if !binExists {
		warnings = append(warnings, "未找到监控端可执行文件: "+bin)
	}
	if !writable || !roundTrip {
		warnings = append(warnings, "本地信号目录不可写或读写校验失败: "+markersDir)
	}
	if len(unhooked) > 0 {
		warnings = append(warnings, "已检测到但尚未接入 Hook/插件的代理: "+strings.Join(unhooked, ", "))
	}

	return DoctorReport{
		OK:               binExists && writable && roundTrip,
		BinaryPath:       bin,
		BinaryExists:     binExists,
		MarkersDir:       markersDir,
		MarkersWritable:  writable,
		MarkerRoundTrip:  roundTrip,
		InstalledAgents:  installedCount,
		HookedAgents:     hookedCount,
		UnhookedEditable: unhooked,
		Warnings:         warnings,
		Agents:           agents,
	}
}

func agentConfigPaths(slug, home, workDir, goos string) []string {
	if home == "" {
		return nil
	}
	xdgConfig := strings.TrimSpace(os.Getenv("XDG_CONFIG_HOME"))
	if xdgConfig == "" {
		xdgConfig = filepath.Join(home, ".config")
	}
	switch slug {
	case "claude":
		return []string{filepath.Join(home, ".claude", "settings.json")}
	case "codex":
		return []string{filepath.Join(home, ".codex", "config.toml")}
	case "gemini":
		return []string{filepath.Join(home, ".gemini", "settings.json")}
	case "dsh":
		return []string{filepath.Join(home, ".dsh", "settings.json")}
	case "copilot":
		return []string{filepath.Join(home, ".copilot", "hooks.json")}
	case "kimi":
		return []string{filepath.Join(home, ".kimi-code", "config.toml")}
	case "qwen":
		return []string{filepath.Join(home, ".qwen", "settings.json")}
	case "droid":
		return []string{filepath.Join(home, ".factory", "settings.json")}
	case "grok":
		return []string{filepath.Join(home, ".grok", "settings.json")}
	case "codebuddy":
		return []string{filepath.Join(home, ".codebuddy", "settings.json")}
	case "workbuddy":
		return []string{filepath.Join(home, ".workbuddy", "settings.json")}
	case "antigravity":
		return []string{filepath.Join(home, ".gemini", "config", "hooks.json")}
	case "kiro":
		return []string{filepath.Join(home, ".kiro", "settings", "hooks.json")}
	case "goose":
		if goos == "windows" {
			if appData := strings.TrimSpace(os.Getenv("APPDATA")); appData != "" {
				return []string{filepath.Join(appData, "Block", "goose", "config", "config.yaml")}
			}
		}
		return []string{filepath.Join(xdgConfig, "goose", "config.yaml")}
	case "pi":
		return []string{filepath.Join(home, ".pi", "agent", "extensions", "agent-status.js")}
	case "omp":
		return []string{filepath.Join(home, ".omp", "agent", "extensions", "agent-status.js")}
	case "omo":
		return []string{filepath.Join(home, ".omo", "agent", "extensions", "agent-status.js")}
	case "opencode":
		return []string{
			filepath.Join(xdgConfig, "opencode", "plugin", "agent-status.js"),
			filepath.Join(xdgConfig, "opencode", "plugins", "agent-status", "tui.js"),
		}
	case "kilo":
		return []string{filepath.Join(xdgConfig, "kilo", "plugin", "agent-status.js")}
	case "hermes":
		return []string{
			filepath.Join(home, ".hermes", "plugins", "agent-status", "plugin.yaml"),
			filepath.Join(home, ".hermes", "plugins", "agent-status", "plugin.py"),
		}
	case "openclaw":
		return []string{filepath.Join(home, ".openclaw", "plugins", "agent-status.js")}
	case "amp":
		base := workDir
		if base == "" {
			base = home
		}
		return []string{filepath.Join(base, ".amp", "plugins", "agent-status.ts")}
	default:
		return nil
	}
}

func detectAgentInstalled(slug, home, workDir string, cfg *Config, cfgPaths []string) bool {
	// 1. Check agent config/home directories (without using PATH when HomeDir is explicitly sandboxed in tests).
	checkDirs := map[string][]string{
		"claude":      {filepath.Join(home, ".claude")},
		"codex":       {filepath.Join(home, ".codex")},
		"gemini":      {filepath.Join(home, ".gemini")},
		"dsh":         {filepath.Join(home, ".dsh")},
		"copilot":     {filepath.Join(home, ".copilot")},
		"kimi":        {filepath.Join(home, ".kimi-code"), filepath.Join(home, ".kimi")},
		"qwen":        {filepath.Join(home, ".qwen")},
		"droid":       {filepath.Join(home, ".factory")},
		"grok":        {filepath.Join(home, ".grok")},
		"codebuddy":   {filepath.Join(home, ".codebuddy")},
		"workbuddy":   {filepath.Join(home, ".workbuddy"), filepath.Join(home, ".workbuddy-ai")},
		"antigravity": {filepath.Join(home, ".gemini", "antigravity-cli"), filepath.Join(home, ".gemini", "antigravity")},
		"kiro":        {filepath.Join(home, ".kiro")},
		"goose":       {filepath.Join(home, ".config", "goose"), filepath.Join(home, ".local", "share", "goose")},
		"pi":          {filepath.Join(home, ".pi")},
		"omp":         {filepath.Join(home, ".omp")},
		"omo":         {filepath.Join(home, ".omo"), filepath.Join(home, ".senpi")},
		"opencode":    {filepath.Join(home, ".config", "opencode"), filepath.Join(home, ".local", "share", "opencode")},
		"kilo":        {filepath.Join(home, ".config", "kilo"), filepath.Join(home, ".local", "share", "kilo")},
		"hermes":      {filepath.Join(home, ".hermes")},
		"openclaw":    {filepath.Join(home, ".openclaw"), filepath.Join(home, ".clawdbot")},
		"amp":         {filepath.Join(home, ".local", "share", "amp"), filepath.Join(workDir, ".amp")},
		"cline":       {filepath.Join(home, ".cline")},
		"zcode":       {filepath.Join(home, ".zcode")},
	}
	for _, dir := range checkDirs[slug] {
		if dir != "" {
			if _, err := os.Stat(dir); err == nil {
				return true
			}
		}
	}
	for _, p := range cfgPaths {
		if _, err := os.Stat(p); err == nil {
			return true
		}
	}
	if cfg != nil {
		for _, r := range cfg.StatusDataRoots(slug) {
			if _, err := os.Stat(r); err == nil {
				return true
			}
		}
	}
	return false
}

func detectHookOrPluginInstalled(slug string, cfgPaths []string) bool {
	if len(cfgPaths) == 0 {
		return false
	}
	for _, p := range cfgPaths {
		data, err := os.ReadFile(p)
		if err != nil {
			continue
		}
		text := string(data)
		if strings.Contains(text, ManagedSentinel) || strings.Contains(text, managedCmdMarker+slug) {
			return true
		}
	}
	return false
}

func formatHookCommand(bin, slug, event, goos string, forceSlash bool) string {
	b := bin
	if forceSlash || (goos == "windows" && slug == "codebuddy") {
		b = strings.ReplaceAll(filepath.ToSlash(b), `\`, `/`)
	}
	// Quote binary path when it contains spaces.
	if strings.ContainsAny(b, " \t") && !strings.HasPrefix(b, `"`) {
		b = `"` + b + `"`
	}
	if event != "" {
		return fmt.Sprintf("%s hook --agent %s --event %s", b, slug, event)
	}
	return fmt.Sprintf("%s hook --agent %s", b, slug)
}

func isManagedHookCommand(cmd, slug string) bool {
	return strings.Contains(cmd, managedCmdMarker+slug) || strings.Contains(cmd, "claude-hook")
}

func backupIfExists(path string) (string, error) {
	data, err := os.ReadFile(path)
	if err != nil {
		if os.IsNotExist(err) {
			return "", nil
		}
		return "", err
	}
	bak := fmt.Sprintf("%s.bak.%s", path, time.Now().Format("20060102-150405"))
	if err := os.WriteFile(bak, data, 0o600); err != nil {
		return "", err
	}
	return bak, nil
}

func writeFileAtomic(path string, data []byte, perm os.FileMode) error {
	if err := os.MkdirAll(filepath.Dir(path), 0o755); err != nil {
		return err
	}
	tmp := fmt.Sprintf("%s.tmp.%d", path, os.Getpid())
	if err := os.WriteFile(tmp, data, perm); err != nil {
		return err
	}
	if err := os.Rename(tmp, path); err != nil {
		_ = os.Remove(tmp)
		return err
	}
	return nil
}

func readJSONObject(path string) (map[string]interface{}, error) {
	data, err := os.ReadFile(path)
	if err != nil {
		if os.IsNotExist(err) {
			return map[string]interface{}{}, nil
		}
		return nil, err
	}
	data = bytes.TrimSpace(bytes.TrimPrefix(data, []byte{0xEF, 0xBB, 0xBF}))
	if len(data) == 0 {
		return map[string]interface{}{}, nil
	}
	var root map[string]interface{}
	if err := json.Unmarshal(data, &root); err != nil {
		return nil, fmt.Errorf("解析 JSON 配置失败: %w", err)
	}
	if root == nil {
		root = map[string]interface{}{}
	}
	return root, nil
}

func installJSONNestedHooks(slug, path, bin string, events []string, goos string, forceSlash bool) apitypes.MonitorStatusOpResult {
	root, err := readJSONObject(path)
	if err != nil {
		return apitypes.MonitorStatusOpResult{Agent: slug, Action: "install", OK: false, ConfigPath: path, Message: err.Error()}
	}
	bak, err := backupIfExists(path)
	if err != nil {
		return apitypes.MonitorStatusOpResult{Agent: slug, Action: "install", OK: false, ConfigPath: path, Message: "备份失败: " + err.Error()}
	}

	hooksMap, ok := root["hooks"].(map[string]interface{})
	if !ok || hooksMap == nil {
		hooksMap = map[string]interface{}{}
	}

	for _, ev := range events {
		cmd := formatHookCommand(bin, slug, ev, goos, forceSlash)
		groups, _ := hooksMap[ev].([]interface{})
		filtered := make([]interface{}, 0, len(groups)+1)
		for _, g := range groups {
			gm, ok := g.(map[string]interface{})
			if !ok {
				filtered = append(filtered, g)
				continue
			}
			// Drop any previous managed entry for this agent while preserving all user hooks.
			if groupContainsOnlyManaged(gm, slug) {
				continue
			}
			if subHooks, ok := gm["hooks"].([]interface{}); ok {
				kept := make([]interface{}, 0, len(subHooks))
				for _, sh := range subHooks {
					shm, ok := sh.(map[string]interface{})
					if ok && isManagedHookCommand(strField(shm, "command"), slug) {
						continue
					}
					kept = append(kept, sh)
				}
				if len(kept) > 0 {
					gm["hooks"] = kept
					filtered = append(filtered, gm)
				}
				continue
			}
			filtered = append(filtered, g)
		}
		filtered = append(filtered, map[string]interface{}{
			"hooks": []interface{}{
				map[string]interface{}{
					"type":    "command",
					"command": cmd,
				},
			},
		})
		hooksMap[ev] = filtered
	}
	root["hooks"] = hooksMap

	out, err := json.MarshalIndent(root, "", "  ")
	if err != nil {
		return apitypes.MonitorStatusOpResult{Agent: slug, Action: "install", OK: false, ConfigPath: path, Message: err.Error()}
	}
	out = append(out, '\n')
	if err := writeFileAtomic(path, out, 0o600); err != nil {
		return apitypes.MonitorStatusOpResult{Agent: slug, Action: "install", OK: false, ConfigPath: path, Message: err.Error()}
	}
	return apitypes.MonitorStatusOpResult{
		Agent:      slug,
		Action:     "install",
		OK:         true,
		ConfigPath: path,
		BackupPath: bak,
		Message:    fmt.Sprintf("已配置 %d 个生命周期 Hook", len(events)),
	}
}

func groupContainsOnlyManaged(gm map[string]interface{}, slug string) bool {
	if cmd := strField(gm, "command"); cmd != "" && isManagedHookCommand(cmd, slug) {
		return true
	}
	subHooks, ok := gm["hooks"].([]interface{})
	if !ok || len(subHooks) == 0 {
		return false
	}
	for _, sh := range subHooks {
		shm, ok := sh.(map[string]interface{})
		if !ok || !isManagedHookCommand(strField(shm, "command"), slug) {
			return false
		}
	}
	return true
}

func uninstallJSONNestedHooks(slug, path string) apitypes.MonitorStatusOpResult {
	if _, err := os.Stat(path); os.IsNotExist(err) {
		return apitypes.MonitorStatusOpResult{Agent: slug, Action: "uninstall", OK: true, ConfigPath: path, Message: "配置文件不存在，无需清理"}
	}
	root, err := readJSONObject(path)
	if err != nil {
		return apitypes.MonitorStatusOpResult{Agent: slug, Action: "uninstall", OK: false, ConfigPath: path, Message: err.Error()}
	}
	hooksMap, ok := root["hooks"].(map[string]interface{})
	if !ok || len(hooksMap) == 0 {
		return apitypes.MonitorStatusOpResult{Agent: slug, Action: "uninstall", OK: true, ConfigPath: path, Message: "未发现受管 Hook"}
	}
	bak, err := backupIfExists(path)
	if err != nil {
		return apitypes.MonitorStatusOpResult{Agent: slug, Action: "uninstall", OK: false, ConfigPath: path, Message: err.Error()}
	}

	removed := 0
	for ev, rawList := range hooksMap {
		groups, ok := rawList.([]interface{})
		if !ok {
			continue
		}
		keptGroups := make([]interface{}, 0, len(groups))
		for _, g := range groups {
			gm, ok := g.(map[string]interface{})
			if !ok {
				keptGroups = append(keptGroups, g)
				continue
			}
			if groupContainsOnlyManaged(gm, slug) {
				removed++
				continue
			}
			if subHooks, ok := gm["hooks"].([]interface{}); ok {
				kept := make([]interface{}, 0, len(subHooks))
				for _, sh := range subHooks {
					shm, ok := sh.(map[string]interface{})
					if ok && isManagedHookCommand(strField(shm, "command"), slug) {
						removed++
						continue
					}
					kept = append(kept, sh)
				}
				if len(kept) > 0 {
					gm["hooks"] = kept
					keptGroups = append(keptGroups, gm)
				}
				continue
			}
			keptGroups = append(keptGroups, g)
		}
		if len(keptGroups) == 0 {
			delete(hooksMap, ev)
		} else {
			hooksMap[ev] = keptGroups
		}
	}
	if len(hooksMap) == 0 {
		delete(root, "hooks")
	} else {
		root["hooks"] = hooksMap
	}
	out, err := json.MarshalIndent(root, "", "  ")
	if err != nil {
		return apitypes.MonitorStatusOpResult{Agent: slug, Action: "uninstall", OK: false, ConfigPath: path, Message: err.Error()}
	}
	out = append(out, '\n')
	if err := writeFileAtomic(path, out, 0o600); err != nil {
		return apitypes.MonitorStatusOpResult{Agent: slug, Action: "uninstall", OK: false, ConfigPath: path, Message: err.Error()}
	}
	return apitypes.MonitorStatusOpResult{
		Agent:      slug,
		Action:     "uninstall",
		OK:         true,
		ConfigPath: path,
		BackupPath: bak,
		Message:    fmt.Sprintf("已移除 %d 条受管 Hook（用户自定义钩子已保留）", removed),
	}
}

func installJSONFlatHooks(slug, path, bin string, events []string, goos string) apitypes.MonitorStatusOpResult {
	root, err := readJSONObject(path)
	if err != nil {
		return apitypes.MonitorStatusOpResult{Agent: slug, Action: "install", OK: false, ConfigPath: path, Message: err.Error()}
	}
	bak, err := backupIfExists(path)
	if err != nil {
		return apitypes.MonitorStatusOpResult{Agent: slug, Action: "install", OK: false, ConfigPath: path, Message: err.Error()}
	}
	hooksMap, ok := root["hooks"].(map[string]interface{})
	if !ok || hooksMap == nil {
		hooksMap = map[string]interface{}{}
	}
	for _, ev := range events {
		cmd := formatHookCommand(bin, slug, ev, goos, false)
		list, _ := hooksMap[ev].([]interface{})
		kept := make([]interface{}, 0, len(list)+1)
		for _, item := range list {
			im, ok := item.(map[string]interface{})
			if ok && isManagedHookCommand(strField(im, "command"), slug) {
				continue
			}
			kept = append(kept, item)
		}
		kept = append(kept, map[string]interface{}{"command": cmd})
		hooksMap[ev] = kept
	}
	root["hooks"] = hooksMap
	out, err := json.MarshalIndent(root, "", "  ")
	if err != nil {
		return apitypes.MonitorStatusOpResult{Agent: slug, Action: "install", OK: false, ConfigPath: path, Message: err.Error()}
	}
	out = append(out, '\n')
	if err := writeFileAtomic(path, out, 0o600); err != nil {
		return apitypes.MonitorStatusOpResult{Agent: slug, Action: "install", OK: false, ConfigPath: path, Message: err.Error()}
	}
	return apitypes.MonitorStatusOpResult{
		Agent:      slug,
		Action:     "install",
		OK:         true,
		ConfigPath: path,
		BackupPath: bak,
		Message:    fmt.Sprintf("已配置 %d 个扁平 Hook", len(events)),
	}
}

func installAntigravityHooks(path, bin, goos string) apitypes.MonitorStatusOpResult {
	root, err := readJSONObject(path)
	if err != nil {
		return apitypes.MonitorStatusOpResult{Agent: "antigravity", Action: "install", OK: false, ConfigPath: path, Message: err.Error()}
	}
	bak, err := backupIfExists(path)
	if err != nil {
		return apitypes.MonitorStatusOpResult{Agent: "antigravity", Action: "install", OK: false, ConfigPath: path, Message: "备份失败: " + err.Error()}
	}
	// Antigravity hooks.json 使用顶层命名空间对象；独立写入 "agent-status" 分组，不触碰其他工具的钩子，且严禁挂载 PreToolUse。
	root["agent-status"] = map[string]interface{}{
		"PreInvocation": []interface{}{
			map[string]interface{}{
				"type":    "command",
				"command": formatHookCommand(bin, "antigravity", "PreInvocation", goos, false),
				"timeout": 10,
			},
		},
		"Stop": []interface{}{
			map[string]interface{}{
				"type":    "command",
				"command": formatHookCommand(bin, "antigravity", "Stop", goos, false),
				"timeout": 10,
			},
		},
	}
	out, err := json.MarshalIndent(root, "", "  ")
	if err != nil {
		return apitypes.MonitorStatusOpResult{Agent: "antigravity", Action: "install", OK: false, ConfigPath: path, Message: err.Error()}
	}
	out = append(out, '\n')
	if err := writeFileAtomic(path, out, 0o600); err != nil {
		return apitypes.MonitorStatusOpResult{Agent: "antigravity", Action: "install", OK: false, ConfigPath: path, Message: err.Error()}
	}
	return apitypes.MonitorStatusOpResult{
		Agent:      "antigravity",
		Action:     "install",
		OK:         true,
		ConfigPath: path,
		BackupPath: bak,
		Message:    "已写入 Antigravity 顶层分组 agent-status（PreInvocation + Stop）",
	}
}

func uninstallAntigravityHooks(path string) apitypes.MonitorStatusOpResult {
	if _, err := os.Stat(path); os.IsNotExist(err) {
		return apitypes.MonitorStatusOpResult{Agent: "antigravity", Action: "uninstall", OK: true, ConfigPath: path, Message: "配置文件不存在，无需清理"}
	}
	root, err := readJSONObject(path)
	if err != nil {
		return apitypes.MonitorStatusOpResult{Agent: "antigravity", Action: "uninstall", OK: false, ConfigPath: path, Message: err.Error()}
	}
	if _, ok := root["agent-status"]; !ok {
		return apitypes.MonitorStatusOpResult{Agent: "antigravity", Action: "uninstall", OK: true, ConfigPath: path, Message: "未发现受管 Antigravity 分组"}
	}
	bak, err := backupIfExists(path)
	if err != nil {
		return apitypes.MonitorStatusOpResult{Agent: "antigravity", Action: "uninstall", OK: false, ConfigPath: path, Message: err.Error()}
	}
	delete(root, "agent-status")
	out, err := json.MarshalIndent(root, "", "  ")
	if err != nil {
		return apitypes.MonitorStatusOpResult{Agent: "antigravity", Action: "uninstall", OK: false, ConfigPath: path, Message: err.Error()}
	}
	out = append(out, '\n')
	if err := writeFileAtomic(path, out, 0o600); err != nil {
		return apitypes.MonitorStatusOpResult{Agent: "antigravity", Action: "uninstall", OK: false, ConfigPath: path, Message: err.Error()}
	}
	return apitypes.MonitorStatusOpResult{
		Agent:      "antigravity",
		Action:     "uninstall",
		OK:         true,
		ConfigPath: path,
		BackupPath: bak,
		Message:    "已移除 Antigravity 受管分组 agent-status（其余分组已保留）",
	}
}

func uninstallJSONFlatHooks(slug, path string) apitypes.MonitorStatusOpResult {
	if _, err := os.Stat(path); os.IsNotExist(err) {
		return apitypes.MonitorStatusOpResult{Agent: slug, Action: "uninstall", OK: true, ConfigPath: path, Message: "配置文件不存在，无需清理"}
	}
	root, err := readJSONObject(path)
	if err != nil {
		return apitypes.MonitorStatusOpResult{Agent: slug, Action: "uninstall", OK: false, ConfigPath: path, Message: err.Error()}
	}
	hooksMap, ok := root["hooks"].(map[string]interface{})
	if !ok {
		return apitypes.MonitorStatusOpResult{Agent: slug, Action: "uninstall", OK: true, ConfigPath: path, Message: "未发现受管 Hook"}
	}
	bak, err := backupIfExists(path)
	if err != nil {
		return apitypes.MonitorStatusOpResult{Agent: slug, Action: "uninstall", OK: false, ConfigPath: path, Message: err.Error()}
	}
	removed := 0
	for ev, rawList := range hooksMap {
		list, ok := rawList.([]interface{})
		if !ok {
			continue
		}
		kept := make([]interface{}, 0, len(list))
		for _, item := range list {
			im, ok := item.(map[string]interface{})
			if ok && isManagedHookCommand(strField(im, "command"), slug) {
				removed++
				continue
			}
			kept = append(kept, item)
		}
		if len(kept) == 0 {
			delete(hooksMap, ev)
		} else {
			hooksMap[ev] = kept
		}
	}
	if len(hooksMap) == 0 {
		delete(root, "hooks")
	} else {
		root["hooks"] = hooksMap
	}
	out, err := json.MarshalIndent(root, "", "  ")
	if err != nil {
		return apitypes.MonitorStatusOpResult{Agent: slug, Action: "uninstall", OK: false, ConfigPath: path, Message: err.Error()}
	}
	out = append(out, '\n')
	if err := writeFileAtomic(path, out, 0o600); err != nil {
		return apitypes.MonitorStatusOpResult{Agent: slug, Action: "uninstall", OK: false, ConfigPath: path, Message: err.Error()}
	}
	return apitypes.MonitorStatusOpResult{
		Agent:      slug,
		Action:     "uninstall",
		OK:         true,
		ConfigPath: path,
		BackupPath: bak,
		Message:    fmt.Sprintf("已移除 %d 条受管 Hook", removed),
	}
}

func installTOMLHooks(slug, path, bin string, events []string, goos string) apitypes.MonitorStatusOpResult {
	var b strings.Builder
	b.WriteString(managedBlockStart + "\n")
	for _, ev := range events {
		cmd := formatHookCommand(bin, slug, ev, goos, false)
		escaped := strings.ReplaceAll(cmd, `\`, `\\`)
		escaped = strings.ReplaceAll(escaped, `"`, `\"`)
		fmt.Fprintf(&b, "[[hooks.%s]]\ncommand = \"%s\"\n", ev, escaped)
	}
	b.WriteString(managedBlockEnd + "\n")
	return upsertManagedBlockFile(slug, path, b.String(), fmt.Sprintf("已写入 %d 个 TOML Hook", len(events)))
}

func installYAMLHooks(slug, path, bin string, events []string, goos string) apitypes.MonitorStatusOpResult {
	var b strings.Builder
	b.WriteString(managedBlockStart + "\n")
	b.WriteString("hooks:\n")
	for _, ev := range events {
		cmd := formatHookCommand(bin, slug, ev, goos, false)
		escaped := strings.ReplaceAll(cmd, `"`, `\"`)
		fmt.Fprintf(&b, "  %s:\n    - command: \"%s\"\n", ev, escaped)
	}
	b.WriteString(managedBlockEnd + "\n")
	return upsertManagedBlockFile(slug, path, b.String(), fmt.Sprintf("已写入 %d 个 YAML Hook", len(events)))
}

func upsertManagedBlockFile(slug, path, block, okMsg string) apitypes.MonitorStatusOpResult {
	existing := ""
	if data, err := os.ReadFile(path); err == nil {
		existing = string(data)
	} else if !os.IsNotExist(err) {
		return apitypes.MonitorStatusOpResult{Agent: slug, Action: "install", OK: false, ConfigPath: path, Message: err.Error()}
	}
	bak, err := backupIfExists(path)
	if err != nil {
		return apitypes.MonitorStatusOpResult{Agent: slug, Action: "install", OK: false, ConfigPath: path, Message: err.Error()}
	}
	cleaned := stripManagedBlock(existing)
	var next string
	if strings.TrimSpace(cleaned) == "" {
		next = block
	} else {
		next = strings.TrimRight(cleaned, "\r\n") + "\n\n" + block
	}
	if err := writeFileAtomic(path, []byte(next), 0o600); err != nil {
		return apitypes.MonitorStatusOpResult{Agent: slug, Action: "install", OK: false, ConfigPath: path, Message: err.Error()}
	}
	return apitypes.MonitorStatusOpResult{
		Agent:      slug,
		Action:     "install",
		OK:         true,
		ConfigPath: path,
		BackupPath: bak,
		Message:    okMsg,
	}
}

func uninstallManagedBlockFile(slug, path string) apitypes.MonitorStatusOpResult {
	data, err := os.ReadFile(path)
	if err != nil {
		if os.IsNotExist(err) {
			return apitypes.MonitorStatusOpResult{Agent: slug, Action: "uninstall", OK: true, ConfigPath: path, Message: "配置文件不存在，无需清理"}
		}
		return apitypes.MonitorStatusOpResult{Agent: slug, Action: "uninstall", OK: false, ConfigPath: path, Message: err.Error()}
	}
	text := string(data)
	if !strings.Contains(text, managedBlockStart) {
		return apitypes.MonitorStatusOpResult{Agent: slug, Action: "uninstall", OK: true, ConfigPath: path, Message: "未发现受管配置块"}
	}
	bak, err := backupIfExists(path)
	if err != nil {
		return apitypes.MonitorStatusOpResult{Agent: slug, Action: "uninstall", OK: false, ConfigPath: path, Message: err.Error()}
	}
	cleaned := stripManagedBlock(text)
	if err := writeFileAtomic(path, []byte(cleaned), 0o600); err != nil {
		return apitypes.MonitorStatusOpResult{Agent: slug, Action: "uninstall", OK: false, ConfigPath: path, Message: err.Error()}
	}
	return apitypes.MonitorStatusOpResult{
		Agent:      slug,
		Action:     "uninstall",
		OK:         true,
		ConfigPath: path,
		BackupPath: bak,
		Message:    "已移除受管 Hook 配置块（其余配置已保留）",
	}
}

func stripManagedBlock(text string) string {
	startIdx := strings.Index(text, managedBlockStart)
	if startIdx < 0 {
		return text
	}
	endIdx := strings.Index(text[startIdx:], managedBlockEnd)
	if endIdx < 0 {
		return text
	}
	endPos := startIdx + endIdx + len(managedBlockEnd)
	for endPos < len(text) && (text[endPos] == '\r' || text[endPos] == '\n') {
		endPos++
	}
	prefix := strings.TrimRight(text[:startIdx], "\r\n")
	suffix := strings.TrimLeft(text[endPos:], "\r\n")
	if prefix == "" {
		return suffix
	}
	if suffix == "" {
		return prefix + "\n"
	}
	return prefix + "\n\n" + suffix
}

func installManagedPluginFile(slug, path, content string) apitypes.MonitorStatusOpResult {
	var bak string
	if data, err := os.ReadFile(path); err == nil {
		if !isManagedFileContent(string(data)) {
			return apitypes.MonitorStatusOpResult{
				Agent:      slug,
				Action:     "install",
				OK:         false,
				ConfigPath: path,
				Message:    "目标位置已存在非受管的同名文件，为避免覆盖用户代码已跳过",
			}
		}
		bak, _ = backupIfExists(path)
	}
	if err := writeFileAtomic(path, []byte(content), 0o644); err != nil {
		return apitypes.MonitorStatusOpResult{Agent: slug, Action: "install", OK: false, ConfigPath: path, Message: err.Error()}
	}
	return apitypes.MonitorStatusOpResult{
		Agent:      slug,
		Action:     "install",
		OK:         true,
		ConfigPath: path,
		BackupPath: bak,
		Message:    "已写入受管本地 marker 插件",
	}
}

func uninstallManagedPluginFile(slug, path string) apitypes.MonitorStatusOpResult {
	data, err := os.ReadFile(path)
	if err != nil {
		if os.IsNotExist(err) {
			return apitypes.MonitorStatusOpResult{Agent: slug, Action: "uninstall", OK: true, Message: "未发现已安装插件"}
		}
		return apitypes.MonitorStatusOpResult{Agent: slug, Action: "uninstall", OK: false, ConfigPath: path, Message: err.Error()}
	}
	if !isManagedFileContent(string(data)) {
		return apitypes.MonitorStatusOpResult{
			Agent:      slug,
			Action:     "uninstall",
			OK:         false,
			ConfigPath: path,
			Message:    "目标文件不是受管插件，已跳过删除",
		}
	}
	if err := os.Remove(path); err != nil {
		return apitypes.MonitorStatusOpResult{Agent: slug, Action: "uninstall", OK: false, ConfigPath: path, Message: err.Error()}
	}
	return apitypes.MonitorStatusOpResult{
		Agent:      slug,
		Action:     "uninstall",
		OK:         true,
		ConfigPath: path,
		Message:    "已卸载受管插件",
	}
}
