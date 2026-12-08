package main

import (
	"context"
	"encoding/json"
	"flag"
	"fmt"
	"io"
	"log/slog"
	"net"
	"net/netip"
	"sort"
	"strings"
	"time"

	"github.com/ynlea/agent-status/internal/mcpclients"
	"github.com/ynlea/agent-status/internal/monitor"
	"github.com/ynlea/agent-status/pkg/apitypes"
)

// mcpCLIEnvOverride 仅用于 CLI 单元测试注入隔离的主目录与系统环境。
var mcpCLIEnvOverride *mcpclients.Env

// newMCPCLILogger 创建面向 stderr 的静默 CLI 日志器（仅输出 Warn 及以上级别），
// 确保 `agent-status-monitor mcp <subcommand> -json` 的 stdout 严格只包含纯 CLI/JSON 输出。
func newMCPCLILogger(errOut io.Writer) *slog.Logger {
	if errOut == nil {
		errOut = io.Discard
	}
	return slog.New(slog.NewTextHandler(errOut, &slog.HandlerOptions{Level: slog.LevelWarn}))
}

type stringSliceFlag []string

func (s *stringSliceFlag) String() string {
	return strings.Join(*s, ",")
}

func (s *stringSliceFlag) Set(v string) error {
	trimmed := strings.TrimSpace(v)
	if trimmed != "" {
		*s = append(*s, trimmed)
	}
	return nil
}

// runMCPSubcommand 实现 `agent-status-monitor mcp <subcommand>` 无界面 CLI 工具链：
// status | sync | detect | scan | setup | snapshots | rollback | override | sleep-all。
func runMCPSubcommand(logger *slog.Logger, args []string, out io.Writer) error {
	if out == nil {
		out = io.Discard
	}
	if len(args) == 0 {
		printMCPUsage(out)
		return nil
	}
	sub := strings.ToLower(strings.TrimSpace(args[0]))
	rest := args[1:]

	switch sub {
	case "help", "-h", "--help":
		printMCPUsage(out)
		return nil
	case "status":
		return runMCPStatusCLI(logger, rest, out)
	case "sync":
		return runMCPSyncCLI(logger, rest, out)
	case "detect":
		return runMCPDetectCLI(logger, rest, out)
	case "scan":
		return runMCPScanCLI(logger, rest, out)
	case "setup":
		return runMCPSetupCLI(logger, rest, out)
	case "snapshots":
		return runMCPSnapshotsCLI(logger, rest, out)
	case "rollback":
		return runMCPRollbackCLI(logger, rest, out)
	case "override":
		return runMCPOverrideCLI(logger, rest, out)
	case "sleep-all":
		return runMCPSleepAllCLI(logger, rest, out)
	default:
		printMCPUsage(out)
		return fmt.Errorf("unknown mcp subcommand: %s", sub)
	}
}

func printMCPUsage(out io.Writer) {
	fmt.Fprintln(out, "用法: agent-status-monitor mcp <subcommand> [flags]")
	fmt.Fprintln(out, "")
	fmt.Fprintln(out, "可用子命令:")
	fmt.Fprintln(out, "  status      查看本地 MCP 网关生效配置、监听状态与脱敏令牌摘要")
	fmt.Fprintln(out, "  sync        立即从中心服务端拉取并缓存本机 MCP 配置同步包")
	fmt.Fprintln(out, "  detect      探测本机 16 个预设客户端的安装与接入状态")
	fmt.Fprintln(out, "  scan        只读扫描本机现有客户端 MCP 配置并生成脱敏导入候选")
	fmt.Fprintln(out, "  setup       预览（-dry-run）或一键写入指定客户端的 MCP 网关配置")
	fmt.Fprintln(out, "  snapshots   查看、删除或清理客户端配置回滚快照")
	fmt.Fprintln(out, "  rollback    按快照 ID 安全回滚客户端配置文件")
	fmt.Fprintln(out, "  override    查看或修改当前设备的服务端 MCP 单机覆写（端口/开关/项目路径）")
	fmt.Fprintln(out, "  sleep-all   向运行中的本机监测端下发休眠全部托管与 stdio 服务的指令")
}

func loadMCPConfigOptional(cfgPath, dataDirOverride string) (*monitor.Config, bool) {
	cfg, err := monitor.LoadConfig(cfgPath)
	loaded := err == nil && cfg != nil
	if !loaded {
		cfg = &monitor.Config{}
	}
	if strings.TrimSpace(dataDirOverride) != "" {
		cfg.MCPDataDir = strings.TrimSpace(dataDirOverride)
	}
	return cfg, loaded
}

func newMCPCLIController(cfg *monitor.Config, rep *monitor.Reporter, logger *slog.Logger) *monitor.MCPController {
	if logger == nil {
		logger = newMCPCLILogger(io.Discard)
	}
	ctrl := monitor.NewMCPController(cfg, rep, logger)
	if mcpCLIEnvOverride != nil {
		envCopy := *mcpCLIEnvOverride
		ctrl.ClientsEnv = &envCopy
	}
	return ctrl
}

func cliClientsEnv() mcpclients.Env {
	if mcpCLIEnvOverride != nil {
		return *mcpCLIEnvOverride
	}
	return mcpclients.DetectEnv()
}

func writeIndentedJSON(out io.Writer, v interface{}) error {
	enc := json.NewEncoder(out)
	enc.SetEscapeHTML(false)
	enc.SetIndent("", "  ")
	return enc.Encode(v)
}

func runMCPStatusCLI(logger *slog.Logger, args []string, out io.Writer) error {
	fs := flag.NewFlagSet("mcp status", flag.ContinueOnError)
	fs.SetOutput(io.Discard)
	cfgPath := fs.String("config", envOr("AGENT_STATUS_MONITOR_CONFIG", "monitor.json"), "config path")
	dataDir := fs.String("data-dir", "", "optional mcp data dir override")
	jsonOut := fs.Bool("json", false, "output JSON")
	if err := fs.Parse(args); err != nil {
		return err
	}

	cfg, cfgLoaded := loadMCPConfigOptional(*cfgPath, *dataDir)
	ctrl := newMCPCLIController(cfg, nil, logger)
	eff := ctrl.Gateway().EffectiveConfig()

	listening := false
	if eff != nil && eff.ListenAddr != "" {
		if conn, err := net.DialTimeout("tcp", eff.ListenAddr, 400*time.Millisecond); err == nil {
			listening = true
			_ = conn.Close()
		}
	}

	type maskedTokenInfo struct {
		ID          string `json:"id"`
		Name        string `json:"name"`
		TokenSuffix string `json:"token_suffix"`
		IsDefault   bool   `json:"is_default,omitempty"`
		ClientKind  string `json:"client_kind,omitempty"`
	}
	tokens := make([]maskedTokenInfo, 0)
	upstreams := make([]string, 0)
	projects := make([]string, 0)
	projectRoots := map[string]string{}
	if eff != nil {
		for _, t := range eff.EntryTokens {
			tokens = append(tokens, maskedTokenInfo{
				ID:          t.Meta.ID,
				Name:        t.Meta.Name,
				TokenSuffix: t.Meta.TokenSuffix,
				IsDefault:   t.Meta.IsDefault,
				ClientKind:  t.Meta.ClientKind,
			})
		}
		for sid := range eff.Upstreams {
			upstreams = append(upstreams, sid)
		}
		sort.Strings(upstreams)
		projects = append(projects, eff.ProjectIDs...)
		for k, v := range eff.ProjectRoots {
			projectRoots[k] = v
		}
	}

	statusDoc := map[string]interface{}{
		"config_loaded":  cfgLoaded,
		"machine_id":     cfg.MachineID,
		"enabled":        eff != nil && eff.Enabled,
		"listening":      listening,
		"listen_addr":    ctrl.Gateway().ListenAddr(),
		"endpoint_url":   ctrl.Gateway().EndpointURL(),
		"server_key":     eff.ServerKey,
		"config_version": eff.Version,
		"config_hash":    eff.ConfigHash,
		"data_dir":       ctrl.DataDir(),
		"cache_path":     ctrl.CachePath(),
		"upstreams":      upstreams,
		"projects":       projects,
		"project_roots":  projectRoots,
		"entry_tokens":   tokens,
	}

	if *jsonOut {
		return writeIndentedJSON(out, statusDoc)
	}
	fmt.Fprintf(out, "MCP 网关启用:   %v (本地监听中=%v)\n", eff.Enabled, listening)
	fmt.Fprintf(out, "本地接入地址:   %s (server_key=%s)\n", ctrl.Gateway().EndpointURL(), eff.ServerKey)
	fmt.Fprintf(out, "配置版本:       v%d (hash=%s)\n", eff.Version, eff.ConfigHash)
	fmt.Fprintf(out, "数据目录:       %s\n", ctrl.DataDir())
	fmt.Fprintf(out, "上游服务数:     %d | 逻辑项目数: %d | 入口令牌数: %d\n", len(upstreams), len(projects), len(tokens))
	if len(projectRoots) > 0 {
		fmt.Fprintln(out, "本机项目路径映射:")
		keys := make([]string, 0, len(projectRoots))
		for k := range projectRoots {
			keys = append(keys, k)
		}
		sort.Strings(keys)
		for _, k := range keys {
			fmt.Fprintf(out, "  - %s -> %s\n", k, projectRoots[k])
		}
	}
	return nil
}

func runMCPSyncCLI(logger *slog.Logger, args []string, out io.Writer) error {
	fs := flag.NewFlagSet("mcp sync", flag.ContinueOnError)
	fs.SetOutput(io.Discard)
	cfgPath := fs.String("config", envOr("AGENT_STATUS_MONITOR_CONFIG", "monitor.json"), "config path")
	dataDir := fs.String("data-dir", "", "optional mcp data dir override")
	jsonOut := fs.Bool("json", false, "output JSON")
	if err := fs.Parse(args); err != nil {
		return err
	}

	cfg, err := monitor.LoadConfig(*cfgPath)
	if err != nil {
		return fmt.Errorf("load config %s: %w", *cfgPath, err)
	}
	if strings.TrimSpace(*dataDir) != "" {
		cfg.MCPDataDir = strings.TrimSpace(*dataDir)
	}
	rep := monitor.NewReporter(cfg)
	ctrl := newMCPCLIController(cfg, rep, logger)

	ctx, cancel := context.WithTimeout(context.Background(), 25*time.Second)
	defer cancel()
	sum, notModified, err := ctrl.SyncNow(ctx)
	if err != nil {
		return err
	}
	eff := ctrl.Gateway().EffectiveConfig()
	res := map[string]interface{}{
		"ok":             true,
		"not_modified":   notModified,
		"config_version": eff.Version,
		"config_hash":    eff.ConfigHash,
		"listen_addr":    ctrl.Gateway().ListenAddr(),
		"endpoint_url":   ctrl.Gateway().EndpointURL(),
		"cache_path":     ctrl.CachePath(),
		"upstream_count": len(eff.Upstreams),
		"project_count":  len(eff.Projects),
		"summary":        sum,
	}
	if *jsonOut {
		return writeIndentedJSON(out, res)
	}
	if notModified {
		fmt.Fprintf(out, "MCP 配置已是最新（v%d），无需更新。\n", eff.Version)
	} else {
		fmt.Fprintf(out, "已同步 MCP 配置至 v%d，本地缓存已保存至 %s。\n", eff.Version, ctrl.CachePath())
	}
	fmt.Fprintf(out, "本地接入地址: %s | 上游数: %d | 项目数: %d\n", ctrl.Gateway().EndpointURL(), len(eff.Upstreams), len(eff.Projects))
	return nil
}

func runMCPDetectCLI(logger *slog.Logger, args []string, out io.Writer) error {
	fs := flag.NewFlagSet("mcp detect", flag.ContinueOnError)
	fs.SetOutput(io.Discard)
	cfgPath := fs.String("config", envOr("AGENT_STATUS_MONITOR_CONFIG", "monitor.json"), "config path")
	dataDir := fs.String("data-dir", "", "optional mcp data dir override")
	clientFlag := fs.String("client", "", "optional single client preset id")
	jsonOut := fs.Bool("json", false, "output JSON")
	if err := fs.Parse(args); err != nil {
		return err
	}

	cfg, _ := loadMCPConfigOptional(*cfgPath, *dataDir)
	ctrl := newMCPCLIController(cfg, nil, logger)
	eff := ctrl.Gateway().EffectiveConfig()

	var statuses []apitypes.MCPClientSetupStatus
	if strings.TrimSpace(*clientFlag) != "" {
		st, err := mcpclients.DetectClient(cliClientsEnv(), *clientFlag, ctrl.Gateway().EndpointURL(), eff.ServerKey)
		if err != nil {
			return err
		}
		statuses = []apitypes.MCPClientSetupStatus{st}
	} else {
		statuses = ctrl.RefreshClientStatuses()
	}

	if *jsonOut {
		return writeIndentedJSON(out, map[string]interface{}{
			"endpoint_url": ctrl.Gateway().EndpointURL(),
			"server_key":   eff.ServerKey,
			"clients":      statuses,
		})
	}
	fmt.Fprintf(out, "本地 MCP 网关地址: %s (server_key=%s)\n", ctrl.Gateway().EndpointURL(), eff.ServerKey)
	fmt.Fprintf(out, "%-14s %-8s %-8s %-8s %s\n", "客户端", "已安装", "已接入", "格式", "默认配置路径")
	for _, st := range statuses {
		fmt.Fprintf(out, "%-14s %-8v %-8v %-8s %s\n", st.Client, st.Installed, st.Configured, st.Format, st.DefaultPath)
	}
	return nil
}

func runMCPScanCLI(logger *slog.Logger, args []string, out io.Writer) error {
	fs := flag.NewFlagSet("mcp scan", flag.ContinueOnError)
	fs.SetOutput(io.Discard)
	cfgPath := fs.String("config", envOr("AGENT_STATUS_MONITOR_CONFIG", "monitor.json"), "config path")
	dataDir := fs.String("data-dir", "", "optional mcp data dir override")
	noCandidates := fs.Bool("no-candidates", false, "only detect clients without scanning import candidates")
	var projectRoots stringSliceFlag
	fs.Var(&projectRoots, "project-root", "additional project workspace root to scan (repeatable)")
	jsonOut := fs.Bool("json", false, "output JSON")
	if err := fs.Parse(args); err != nil {
		return err
	}

	cfg, _ := loadMCPConfigOptional(*cfgPath, *dataDir)
	ctrl := newMCPCLIController(cfg, nil, logger)
	res, err := ctrl.ScanClients(!*noCandidates, projectRoots)
	if err != nil {
		return err
	}
	if *jsonOut {
		return writeIndentedJSON(out, res)
	}
	installedCount, configuredCount := 0, 0
	for _, c := range res.Clients {
		if c.Installed {
			installedCount++
		}
		if c.Configured {
			configuredCount++
		}
	}
	fmt.Fprintf(out, "已探测客户端: %d 个（已安装 %d，已接入 %d），扫描到可导入服务候选: %d 条\n",
		len(res.Clients), installedCount, configuredCount, len(res.Candidates))
	for _, cand := range res.Candidates {
		fmt.Fprintf(out, "  - [%s] %s -> %s (%s, 默认目标=%s, 冲突=%s)\n",
			cand.SourceClient, cand.RawName, cand.SuggestedID, cand.Transport, cand.DefaultTarget, cand.Conflict)
	}
	return nil
}

func runMCPSetupCLI(logger *slog.Logger, args []string, out io.Writer) error {
	fs := flag.NewFlagSet("mcp setup", flag.ContinueOnError)
	fs.SetOutput(io.Discard)
	cfgPath := fs.String("config", envOr("AGENT_STATUS_MONITOR_CONFIG", "monitor.json"), "config path")
	dataDir := fs.String("data-dir", "", "optional mcp data dir override")
	clientFlag := fs.String("client", "", "target preset client id (required)")
	targetPath := fs.String("path", "", "optional candidate config file path")
	serverKey := fs.String("server-key", "", "optional server key override (default qingya)")
	tokenID := fs.String("token-id", "", "optional entry token id or name")
	projectID := fs.String("project", "", "optional project id for project-isolated mode (?project=<id>)")
	archiveOld := fs.Bool("archive-old", false, "archive/remove reusable old MCP entries")
	var archiveKeys stringSliceFlag
	fs.Var(&archiveKeys, "archive-key", "explicit old MCP key to remove (repeatable)")
	dryRun := fs.Bool("dry-run", false, "preview unified diff without modifying disk")
	preview := fs.Bool("preview", false, "alias for -dry-run")
	jsonOut := fs.Bool("json", false, "output JSON")
	if err := fs.Parse(args); err != nil {
		return err
	}
	if strings.TrimSpace(*clientFlag) == "" {
		return fmt.Errorf("-client is required")
	}

	cfg, _ := loadMCPConfigOptional(*cfgPath, *dataDir)
	ctrl := newMCPCLIController(cfg, nil, logger)

	mp := apitypes.MCPCommandPayload{
		Client:         strings.TrimSpace(*clientFlag),
		TargetPath:     strings.TrimSpace(*targetPath),
		ServerKey:      strings.TrimSpace(*serverKey),
		TokenID:        strings.TrimSpace(*tokenID),
		ProjectID:      strings.TrimSpace(*projectID),
		ArchiveOldMCPs: *archiveOld,
		ArchiveKeys:    archiveKeys,
	}

	isDryRun := *dryRun || *preview
	req, err := ctrl.ResolveSetupRequest(mp, isDryRun)
	if err != nil {
		return err
	}

	if isDryRun {
		res, err := mcpclients.PreviewClient(cliClientsEnv(), req)
		if err != nil {
			return err
		}
		if *jsonOut {
			return writeIndentedJSON(out, res)
		}
		fmt.Fprintf(out, "[预览] 客户端=%s 路径=%s 已最新=%v\n", res.Client, res.TargetPath, res.UpToDate)
		if res.DiffText != "" {
			fmt.Fprintln(out, res.DiffText)
		} else {
			fmt.Fprintln(out, "无需修改。")
		}
		return nil
	}

	res, err := mcpclients.ApplyClient(cliClientsEnv(), ctrl.SnapshotDir(), req)
	if err != nil {
		return err
	}
	if *jsonOut {
		return writeIndentedJSON(out, res)
	}
	fmt.Fprintf(out, "[成功] 客户端=%s 路径=%s 键名=%s 无变更=%v", res.Client, res.TargetPath, res.ServerKey, res.Unchanged)
	if res.Snapshot != nil {
		fmt.Fprintf(out, " 快照=%s", res.Snapshot.ID)
	}
	fmt.Fprintln(out)
	return nil
}

func runMCPSnapshotsCLI(logger *slog.Logger, args []string, out io.Writer) error {
	fs := flag.NewFlagSet("mcp snapshots", flag.ContinueOnError)
	fs.SetOutput(io.Discard)
	cfgPath := fs.String("config", envOr("AGENT_STATUS_MONITOR_CONFIG", "monitor.json"), "config path")
	dataDir := fs.String("data-dir", "", "optional mcp data dir override")
	clientFlag := fs.String("client", "", "optional client id filter")
	deleteID := fs.String("delete", "", "delete a specific snapshot by id")
	prune := fs.Bool("prune", false, "prune old snapshots keeping latest N per target")
	keepLatest := fs.Int("keep", 3, "number of latest snapshots to keep when -prune is set")
	jsonOut := fs.Bool("json", false, "output JSON")
	if err := fs.Parse(args); err != nil {
		return err
	}

	cfg, _ := loadMCPConfigOptional(*cfgPath, *dataDir)
	ctrl := newMCPCLIController(cfg, nil, logger)

	if strings.TrimSpace(*deleteID) != "" {
		res, err := mcpclients.DeleteSnapshots(ctrl.SnapshotDir(), []string{*deleteID})
		if err != nil {
			return err
		}
		if *jsonOut {
			return writeIndentedJSON(out, res)
		}
		fmt.Fprintf(out, "已删除快照 %s（删除数量=%d）。\n", res.ID, res.DeletedCount)
		return nil
	}
	if *prune {
		res, err := mcpclients.PruneSnapshots(ctrl.SnapshotDir(), *clientFlag, *keepLatest)
		if err != nil {
			return err
		}
		if *jsonOut {
			return writeIndentedJSON(out, res)
		}
		fmt.Fprintf(out, "快照清理完成（删除数量=%d，每目标保留最新 %d 份）。\n", res.DeletedCount, *keepLatest)
		return nil
	}

	items, err := mcpclients.ListSnapshots(cliClientsEnv(), ctrl.SnapshotDir(), *clientFlag)
	if err != nil {
		return err
	}
	if items == nil {
		items = []apitypes.MCPClientSnapshot{}
	}
	if *jsonOut {
		return writeIndentedJSON(out, apitypes.MCPClientSnapshotsResult{Items: items})
	}
	if len(items) == 0 {
		fmt.Fprintln(out, "当前无客户端配置回滚快照。")
		return nil
	}
	for _, s := range items {
		fmt.Fprintf(out, "%s | client=%s | kind=%s | matches_current=%v | %s | %s\n",
			s.ID, s.Client, s.Kind, s.MatchesCurrent, s.CreatedAt.Local().Format("2006-01-02 15:04:05"), s.TargetPath)
	}
	return nil
}

func runMCPRollbackCLI(logger *slog.Logger, args []string, out io.Writer) error {
	fs := flag.NewFlagSet("mcp rollback", flag.ContinueOnError)
	fs.SetOutput(io.Discard)
	cfgPath := fs.String("config", envOr("AGENT_STATUS_MONITOR_CONFIG", "monitor.json"), "config path")
	dataDir := fs.String("data-dir", "", "optional mcp data dir override")
	snapshotID := fs.String("id", "", "snapshot id to restore (required)")
	expectedSHA := fs.String("expected-sha256", "", "optional current file SHA256 CAS guard")
	jsonOut := fs.Bool("json", false, "output JSON")
	if err := fs.Parse(args); err != nil {
		return err
	}
	if strings.TrimSpace(*snapshotID) == "" {
		return fmt.Errorf("-id is required")
	}

	cfg, _ := loadMCPConfigOptional(*cfgPath, *dataDir)
	ctrl := newMCPCLIController(cfg, nil, logger)
	res, err := mcpclients.RestoreSnapshot(cliClientsEnv(), ctrl.SnapshotDir(), *snapshotID, *expectedSHA)
	if err != nil {
		return err
	}
	if *jsonOut {
		return writeIndentedJSON(out, res)
	}
	fmt.Fprintf(out, "[回滚完成] 快照=%s 客户端=%s 路径=%s 已一致=%v 删除新建文件=%v",
		res.RestoredID, res.Client, res.TargetPath, res.AlreadyMatched, res.RemovedFile)
	if res.PreRestoreSnapshotID != "" {
		fmt.Fprintf(out, " 回滚前保护快照=%s", res.PreRestoreSnapshotID)
	}
	fmt.Fprintln(out)
	return nil
}

func runMCPOverrideCLI(logger *slog.Logger, args []string, out io.Writer) error {
	fs := flag.NewFlagSet("mcp override", flag.ContinueOnError)
	fs.SetOutput(io.Discard)
	cfgPath := fs.String("config", envOr("AGENT_STATUS_MONITOR_CONFIG", "monitor.json"), "config path")
	dataDir := fs.String("data-dir", "", "optional mcp data dir override")
	show := fs.Bool("show", false, "print current device override")
	enable := fs.Bool("enable", false, "enable MCP gateway on this device")
	disable := fs.Bool("disable", false, "disable MCP gateway on this device")
	clearEnabled := fs.Bool("clear-enabled", false, "clear per-device enabled override (inherit global)")
	host := fs.String("host", "", "loopback listen host override (127.0.0.1 or ::1)")
	port := fs.Int("port", -1, "listen port override (1024..65535; 0 clears override)")
	serverKey := fs.String("server-key", "", "custom server_key override")
	clearServerKey := fs.Bool("clear-server-key", false, "clear server_key override")
	var setRoots stringSliceFlag
	var unsetRoots stringSliceFlag
	fs.Var(&setRoots, "project-root", "set project workspace path mapping in <project_id>=<abs_path> format (repeatable)")
	fs.Var(&unsetRoots, "unset-project-root", "remove project workspace path mapping by project_id (repeatable)")
	jsonOut := fs.Bool("json", false, "output JSON")
	if err := fs.Parse(args); err != nil {
		return err
	}
	if *enable && *disable {
		return fmt.Errorf("-enable and -disable cannot be set together")
	}

	cfg, err := monitor.LoadConfig(*cfgPath)
	if err != nil {
		return fmt.Errorf("load config %s: %w", *cfgPath, err)
	}
	if strings.TrimSpace(*dataDir) != "" {
		cfg.MCPDataDir = strings.TrimSpace(*dataDir)
	}
	rep := monitor.NewReporter(cfg)
	ctx, cancel := context.WithTimeout(context.Background(), 25*time.Second)
	defer cancel()

	ov, err := rep.GetMCPDeviceOverride(ctx, cfg.MachineID)
	if err != nil {
		return err
	}

	mutated := *enable || *disable || *clearEnabled ||
		strings.TrimSpace(*host) != "" || *port >= 0 ||
		strings.TrimSpace(*serverKey) != "" || *clearServerKey ||
		len(setRoots) > 0 || len(unsetRoots) > 0

	if !mutated || *show {
		if *jsonOut {
			return writeIndentedJSON(out, ov)
		}
		fmt.Fprintf(out, "设备 %s 的 MCP 单机覆写:\n", cfg.MachineID)
		return writeIndentedJSON(out, ov)
	}

	if *enable {
		v := true
		ov.Enabled = &v
	} else if *disable {
		v := false
		ov.Enabled = &v
	} else if *clearEnabled {
		ov.Enabled = nil
	}
	if h := strings.TrimSpace(*host); h != "" {
		trimmed := strings.Trim(h, "[]")
		if strings.EqualFold(trimmed, "localhost") {
			trimmed = apitypes.MCPDefaultListenHost
		}
		ip, err := netip.ParseAddr(trimmed)
		if err != nil || !ip.IsLoopback() {
			return fmt.Errorf("listen_host must be loopback (127.0.0.1 or ::1), got %q", h)
		}
		ov.ListenHost = ip.String()
	}
	if *port == 0 {
		ov.ListenPort = nil
	} else if *port > 0 {
		if *port < 1024 || *port > 65535 {
			return fmt.Errorf("listen_port must be in 1024..65535, got %d", *port)
		}
		p := *port
		ov.ListenPort = &p
	}
	if *clearServerKey {
		ov.ServerKey = ""
	} else if sk := strings.TrimSpace(*serverKey); sk != "" {
		ov.ServerKey = sk
	}
	if len(setRoots) > 0 {
		if ov.ProjectRoots == nil {
			ov.ProjectRoots = make(map[string]string, len(setRoots))
		}
		for _, kv := range setRoots {
			k, v, ok := strings.Cut(kv, "=")
			k = strings.TrimSpace(k)
			v = strings.TrimSpace(v)
			if !ok || k == "" || v == "" {
				return fmt.Errorf("invalid -project-root %q: expected <project_id>=<path>", kv)
			}
			ov.ProjectRoots[k] = v
		}
	}
	for _, k := range unsetRoots {
		delete(ov.ProjectRoots, strings.TrimSpace(k))
	}

	mutResp, err := rep.PutMCPDeviceOverride(ctx, cfg.MachineID, ov)
	if err != nil {
		return err
	}
	// 立即拉取并更新本机离线缓存，确保无界面主机配置同步一致。
	ctrl := newMCPCLIController(cfg, rep, logger)
	_, _, _ = ctrl.SyncNow(ctx)

	if *jsonOut {
		return writeIndentedJSON(out, mutResp)
	}
	fmt.Fprintf(out, "已更新设备 %s 的 MCP 单机覆写（配置版本=v%d）。\n", cfg.MachineID, mutResp.Version)
	return nil
}

func runMCPSleepAllCLI(_ *slog.Logger, args []string, out io.Writer) error {
	fs := flag.NewFlagSet("mcp sleep-all", flag.ContinueOnError)
	fs.SetOutput(io.Discard)
	cfgPath := fs.String("config", envOr("AGENT_STATUS_MONITOR_CONFIG", "monitor.json"), "config path")
	includeAlwaysOn := fs.Bool("include-always-on", false, "also sleep always_on managed/stdio services")
	wait := fs.Bool("wait", true, "wait for running monitor daemon to finish command")
	timeout := fs.Duration("timeout", 15*time.Second, "max wait timeout")
	jsonOut := fs.Bool("json", false, "output JSON")
	if err := fs.Parse(args); err != nil {
		return err
	}

	cfg, err := monitor.LoadConfig(*cfgPath)
	if err != nil {
		return fmt.Errorf("load config %s: %w", *cfgPath, err)
	}
	rep := monitor.NewReporter(cfg)

	ctx, cancel := context.WithTimeout(context.Background(), *timeout+5*time.Second)
	defer cancel()

	enq, err := rep.EnqueueCommand(ctx, cfg.MachineID, apitypes.EnqueueCommandRequest{
		App:  apitypes.CommandAppMonitor,
		Type: apitypes.CommandTypeMCPSleepAllServices,
		Payload: apitypes.CommandPayload{
			MCP: &apitypes.MCPCommandPayload{
				IncludeAlwaysOn: *includeAlwaysOn,
			},
		},
	})
	if err != nil {
		return err
	}

	if !*wait {
		if *jsonOut {
			return writeIndentedJSON(out, enq)
		}
		fmt.Fprintf(out, "已下发全部休眠指令: command_id=%s status=%s\n", enq.CommandID, enq.Status)
		return nil
	}

	deadline := time.Now().Add(*timeout)
	var lastCmd apitypes.MachineCommand
	for {
		cmd, err := rep.GetCommand(ctx, enq.CommandID)
		if err == nil {
			lastCmd = cmd
			if apitypes.CommandTerminal(cmd.Status) {
				break
			}
		}
		if time.Now().After(deadline) {
			break
		}
		time.Sleep(200 * time.Millisecond)
	}

	if lastCmd.Status == apitypes.CommandStatusSucceeded && strings.TrimSpace(lastCmd.ResultJSON) != "" {
		var actionRes apitypes.MCPLifecycleActionResult
		if json.Unmarshal([]byte(lastCmd.ResultJSON), &actionRes) == nil {
			if *jsonOut {
				return writeIndentedJSON(out, actionRes)
			}
			fmt.Fprintf(out, "已完成全部服务休眠（休眠服务数=%d）。\n", actionRes.SleptCount)
			return nil
		}
	}
	if lastCmd.Status == apitypes.CommandStatusFailed {
		return fmt.Errorf("sleep-all failed: %s", lastCmd.ErrorMessage)
	}
	if *jsonOut {
		return writeIndentedJSON(out, map[string]interface{}{
			"command_id": enq.CommandID,
			"status":     lastCmd.Status,
			"command":    lastCmd,
		})
	}
	fmt.Fprintf(out, "休眠指令已入队（command_id=%s, 当前状态=%s）。\n", enq.CommandID, lastCmd.Status)
	return nil
}
