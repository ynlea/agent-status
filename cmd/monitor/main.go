package main

import (
	"context"
	"encoding/json"
	"flag"
	"fmt"
	"log/slog"
	"os"
	"os/signal"
	"path/filepath"
	"strings"
	"sync"
	"sync/atomic"
	"syscall"
	"time"

	"github.com/ynlea/agent-status/internal/monitor"
	"github.com/ynlea/agent-status/pkg/apitypes"
	"github.com/ynlea/agent-status/pkg/buildinfo"
)

type sessionSnap struct {
	Agent           string
	SessionID       string
	DisplayName     string
	State           apitypes.SessionState
	Confidence      string
	AttentionReason string
	Message         string
	Source          string
}

func sessionKey(s apitypes.Session) string {
	return s.Agent + "|" + s.SessionID
}

func main() {
	logger := slog.New(slog.NewTextHandler(os.Stdout, &slog.HandlerOptions{Level: slog.LevelInfo}))

	if len(os.Args) >= 2 {
		switch os.Args[1] {
		case "hook":
			os.Args = append([]string{os.Args[0]}, os.Args[2:]...)
			runHookSubcommand()
			return
		case "setup":
			os.Args = append([]string{os.Args[0]}, os.Args[2:]...)
			if err := runSetupSubcommand(logger); err != nil {
				logger.Error("状态接入配置失败", "错误", err)
				os.Exit(1)
			}
			return
		case "doctor":
			os.Args = append([]string{os.Args[0]}, os.Args[2:]...)
			if err := runDoctorSubcommand(); err != nil {
				logger.Error("诊断执行失败", "错误", err)
				os.Exit(1)
			}
			return
		case "quota":
			os.Args = append([]string{os.Args[0]}, os.Args[2:]...)
			if err := runQuotaSubcommand(logger); err != nil {
				logger.Error("订阅额度查询失败", "错误", err)
				os.Exit(1)
			}
			return
		case "statusline":
			os.Args = append([]string{os.Args[0]}, os.Args[2:]...)
			runStatuslineSubcommand()
			return
		case "mcp":
			os.Args = append([]string{os.Args[0]}, os.Args[2:]...)
			cliLogger := newMCPCLILogger(os.Stderr)
			if err := runMCPSubcommand(cliLogger, os.Args[1:], os.Stdout); err != nil {
				cliLogger.Error("MCP 网关命令执行失败", "错误", err)
				os.Exit(1)
			}
			return
		case "skill":
			os.Args = append([]string{os.Args[0]}, os.Args[2:]...)
			cliLogger := newMCPCLILogger(os.Stderr)
			if err := runSkillSubcommand(cliLogger, os.Args[1:], os.Stdout); err != nil {
				cliLogger.Error("技能管理命令执行失败", "错误", err)
				os.Exit(1)
			}
			return
		}
	}

	cfgPath := flag.String("config", envOr("AGENT_STATUS_MONITOR_CONFIG", "monitor.json"), "config path")
	printOnly := flag.Bool("print-sessions", false, "scan once and print sessions JSON, no report")
	once := flag.Bool("once", false, "report once and exit")
	showVersion := flag.Bool("version", false, "print monitor version and exit")
	selfCheck := flag.Bool("self-check", false, "verify binary startup, config, and server connectivity then exit")
	pairToken := flag.String("pair", "", "single-use pairing token to exchange for server credentials")
	pairServer := flag.String("server", envOr("AGENT_STATUS_SERVER_URL", ""), "server URL used with -pair")
	pairName := flag.String("name", "", "optional machine display name used with -pair")
	pairMachineID := flag.String("machine-id", "", "optional machine id used with -pair")
	pairStart := flag.Bool("start", false, "keep running monitor after -pair completes")
	localServer := flag.Bool("local-server", false, "run embedded local server and monitor in a single process")
	localAddr := flag.String("local-addr", defaultLocalListenAddr, "preferred loopback listen address for -local-server")
	localDB := flag.String("local-db", "", "SQLite database path for -local-server (defaults next to -config)")
	localReadyFile := flag.String("local-ready-file", "", "optional atomic readiness JSON file path for -local-server")
	flag.Parse()

	if *showVersion {
		fmt.Println(buildinfo.Version)
		return
	}
	if *selfCheck {
		cfg, err := monitor.LoadConfig(*cfgPath)
		if err != nil {
			fmt.Fprintf(os.Stderr, "self-check load config failed: %v\n", err)
			os.Exit(1)
		}
		if err := monitor.RunSelfCheck(cfg); err != nil {
			fmt.Fprintf(os.Stderr, "self-check failed: %v\n", err)
			os.Exit(1)
		}
		_ = json.NewEncoder(os.Stdout).Encode(map[string]interface{}{
			"ok":      true,
			"version": buildinfo.Version,
		})
		return
	}
	if strings.TrimSpace(*pairToken) != "" {
		if strings.TrimSpace(*pairServer) == "" {
			logger.Error("使用 -pair 配对时必须指定 -server 服务地址")
			os.Exit(2)
		}
		res, err := monitor.PairAndWriteConfig(*cfgPath, *pairServer, *pairToken, *pairMachineID, *pairName)
		if err != nil {
			logger.Error("一次性配对失败", "错误", err)
			os.Exit(1)
		}
		logger.Info("设备配对成功，已写入配置文件",
			"配置路径", *cfgPath,
			"服务地址", *pairServer,
			"设备标识", res.MachineID,
			"设备名称", res.MachineName,
		)
		if !*pairStart {
			return
		}
	}

	startupExePath := monitor.ResolveStartupExecutable()
	// 诊断/单次执行标志（-print-sessions / -once）及本地单进程模式（-local-server）绝不参与升级启动计数或触发回滚。
	trackUpgradeBoot := !*printOnly && !*once && !*localServer && strings.TrimSpace(os.Getenv(monitor.EnvUpgradeReadyFile)) == ""
	var upgradeGuard *monitor.ManagedUpgradeGuard
	if !*localServer {
		upgradeGuard = monitor.NewManagedUpgradeGuard(startupExePath, trackUpgradeBoot, logger)
	}

	var (
		cfg *monitor.Config
		err error
	)
	if *localServer {
		cfg, err = monitor.LoadConfigForLocalServer(*cfgPath)
	} else {
		cfg, err = monitor.LoadConfig(*cfgPath)
	}
	if err != nil {
		logger.Error("加载监控配置失败", "错误", err, "路径", *cfgPath)
		upgradeGuard.HandleConfigLoadFailure(err)
		os.Exit(2)
	}
	if abs, err := filepath.Abs(*cfgPath); err == nil {
		cfg.ConfigPath = abs
	} else {
		cfg.ConfigPath = *cfgPath
	}

	ctx, cancel := context.WithCancel(context.Background())

	var (
		embeddedSrv      *embeddedLocalServer
		stopEmbeddedOnce sync.Once
		stopEngine       func()
		stopMCP          func()
		stopSkills       func()
	)
	stopEmbeddedServer := func() {
		stopEmbeddedOnce.Do(func() {
			if embeddedSrv == nil {
				return
			}
			shutCtx, shutCancel := context.WithTimeout(context.Background(), defaultLocalHTTPShutdownTimeout)
			defer shutCancel()
			if err := embeddedSrv.Shutdown(shutCtx); err != nil {
				logger.Warn("关闭内嵌本地服务出现警告", "错误", err)
			}
		})
	}
	// 优雅退出严格按顺序收口：停监测循环 -> 停状态引擎 -> 停技能控制器 -> 排空并关闭 MCP 网关 -> 关闭内嵌本地服务与 SQLite 并移除就绪文件。
	shutdownGracefully := func() {
		cancel()
		if stopEngine != nil {
			stopEngine()
		}
		if stopSkills != nil {
			stopSkills()
		}
		if stopMCP != nil {
			stopMCP()
		}
		stopEmbeddedServer()
	}
	defer shutdownGracefully()

	engine := monitor.NewStateEngine(cfg, logger)

	if *printOnly {
		sessions := engine.Snapshot()
		enc := json.NewEncoder(os.Stdout)
		enc.SetIndent("", "  ")
		_ = enc.Encode(sessions)
		return
	}

	if *localServer {
		embeddedSrv, err = startEmbeddedLocalServer(localServerOptions{
			PreferredAddr: *localAddr,
			DBPath:        *localDB,
			ConfigPath:    cfg.ConfigPath,
			ReadyFile:     *localReadyFile,
			Key:           cfg.Key,
			MachineID:     cfg.MachineID,
			Logger:        logger,
			OnServeError: func(_ error) {
				cancel()
			},
		})
		if err != nil {
			logger.Error("启动内嵌本地服务失败", "错误", err)
			os.Exit(1)
		}
		// 仅在内存中回填实际绑定的本机回环地址，不回写配置文件，确保所有上报与命令通道直连内嵌服务端。
		cfg.ServerURL = embeddedSrv.BaseURL
	}

	rep := monitor.NewReporter(cfg)
	upgradeGuard.SetReporter(rep)
	upgradeGuard.RecordBootOrRollback()

	if err := engine.Start(ctx); err != nil {
		logger.Warn("状态引擎监听初始化部分降级", "错误", err)
	}
	var stopEngineOnce sync.Once
	stopEngine = func() { stopEngineOnce.Do(engine.Stop) }

	prev := map[string]sessionSnap{}
	var reportMu sync.Mutex

	doReport := func(reason string) {
		reportMu.Lock()
		defer reportMu.Unlock()
		if err := reportOnce(logger, engine, rep, prev); err != nil {
			logger.Warn("上报会话状态失败", "原因", reason, "错误", err)
			return
		}
		if !*once {
			upgradeGuard.HandleFirstHealthyReport(ctx)
		}
	}

	// 托管模式下若存在待验证升级标记，在观察期内未能成功上报则自动还原旧版并触发重启。
	upgradeGuard.StartWatchdog(ctx, monitor.UpgradeVerifyTimeout())

	if *once {
		doReport("once")
		var qs *monitor.QuotaSyncer
		if cfg.QuotaSyncEnabled() {
			qs = monitor.NewQuotaSyncer(cfg, rep, logger)
			if _, err := qs.SyncOnce(ctx, "", true); err != nil {
				logger.Warn("订阅额度单次同步失败", "错误", err)
			}
		}
		if cfg.UsageScanEnabled() {
			us := monitor.NewUsageSyncer(cfg, rep, logger)
			if qs != nil {
				us.AccountResolver = qs.CurrentAccountKey
			}
			if err := us.SyncOnce(); err != nil {
				logger.Warn("用量单次同步失败", "错误", err)
			}
		}
		return
	}

	logger.Info("监控端已启动",
		"服务地址", cfg.ServerURL,
		"机器名称", cfg.MachineName,
		"本地信号目录", cfg.EffectiveMarkersDir(),
		"启用 Codex 文件监听", engine.CodexWatchReady(),
		"定时上报秒数", cfg.ReportIntervalSec,
		"启用用量采集", cfg.UsageScanEnabled(),
		"用量扫描秒数", cfg.UsageIntervalSec,
		"用量发现秒数", cfg.UsageDiscoverSec,
	)

	stop := make(chan os.Signal, 1)
	signal.Notify(stop, syscall.SIGINT, syscall.SIGTERM)
	defer signal.Stop(stop)

	var qs *monitor.QuotaSyncer
	if cfg.QuotaSyncEnabled() {
		qs = monitor.NewQuotaSyncer(cfg, rep, logger)
		go qs.RunLoop(ctx.Done())
	}

	var us *monitor.UsageSyncer
	if cfg.UsageScanEnabled() {
		us = monitor.NewUsageSyncer(cfg, rep, logger)
		if qs != nil {
			us.AccountResolver = qs.CurrentAccountKey
		}
		go us.RunLoop(ctx.Done())
	}

	// 内嵌原生 MCP 网关（仅在常驻监测模式下启动，-print-sessions/-once/-self-check/-version 绝不启动）。
	mcpCtrl := monitor.NewMCPController(cfg, rep, logger)
	mcpCtrl.SetStateEngine(engine)
	rep.MCPGatewaySummary = mcpCtrl.MachineSummary
	if err := mcpCtrl.Start(ctx); err != nil {
		logger.Warn("本地 MCP 网关初始化降级", "错误", err)
	}
	var stopMCPOnce sync.Once
	stopMCP = func() {
		stopMCPOnce.Do(func() {
			if mcpCtrl == nil {
				return
			}
			drainTimeout := mcpCtrl.DrainTimeout()
			shutCtx, shutCancel := context.WithTimeout(context.Background(), drainTimeout+3*time.Second)
			defer shutCancel()
			if err := mcpCtrl.Close(shutCtx); err != nil {
				logger.Warn("优雅排空并关闭本地 MCP 网关出现警告", "错误", err)
			}
		})
	}

	// 本地技能管理控制器（仅在常驻监测模式下启动，负责同步环、归档下载与多代理 Fail-Closed 分发收敛）。
	skillCtrl := monitor.NewSkillController(cfg, rep, logger)
	if err := skillCtrl.Start(ctx); err != nil {
		logger.Warn("本地技能控制器初始化降级", "错误", err)
	}
	var stopSkillsOnce sync.Once
	stopSkills = func() {
		stopSkillsOnce.Do(func() {
			if skillCtrl == nil {
				return
			}
			shutCtx, shutCancel := context.WithTimeout(context.Background(), 5*time.Second)
			defer shutCancel()
			if err := skillCtrl.Close(shutCtx); err != nil {
				logger.Warn("优雅关闭本地技能控制器出现警告", "错误", err)
			}
		})
	}

	// 监测端远程运维命令通道（self_update / usage config / status config & hooks / quota / mcp_* / skill_*）。
	var restartRequested atomic.Bool
	var restartCmdIDMu sync.Mutex
	var restartCmdID string
	cc := &monitor.CommandController{
		Cfg:                cfg,
		Rep:                rep,
		Usage:              us,
		Quota:              qs,
		State:              engine,
		MCP:                mcpCtrl,
		Skills:             skillCtrl,
		Logger:             logger,
		SelfUpdateExecPath: startupExePath,
		DisableSelfUpdate:  *localServer,
	}
	if !*localServer {
		cc.OnSelfUpdateRestart = func(cmdID string) {
			restartCmdIDMu.Lock()
			restartCmdID = cmdID
			restartCmdIDMu.Unlock()
			restartRequested.Store(true)
			cancel()
		}
		cc.OnRequestRestart = func() {
			restartRequested.Store(true)
			cancel()
		}
	}
	go cc.RunLoop(ctx.Done())
	logger.Info("已启用远程运维命令通道",
		"命令拉取秒数", cfg.CommandPollSec,
		"受托管模式", monitor.IsSupervised(),
	)

	ticker := time.NewTicker(time.Duration(cfg.ReportIntervalSec) * time.Second)
	defer ticker.Stop()

	// initial + event-driven + periodic fallback
	doReport("startup")

	changes := engine.Changes()
	for {
		select {
		case <-stop:
			shutdownGracefully()
			logger.Info("监控端已停止")
			return
		case <-ctx.Done():
			if !*localServer && restartRequested.Load() {
				stopSkills()
				stopMCP()
				stopEngine()
				if monitor.IsSupervised() {
					// 兼容早期安装脚本写入 Restart=on-failure 的旧 systemd 服务，用非零退出码可靠触发重启。
					if monitor.NeedsNonZeroExitForRestart() {
						logger.Info("监测端运行在旧版托管服务下，以非零状态退出以触发重启", "版本", buildinfo.Version)
						os.Exit(42)
					}
					logger.Info("监测端已由托管器接管重启，准备退出", "版本", buildinfo.Version)
					return
				}
				readyFile := startupExePath + ".ready"
				verifyTimeout := monitor.UpgradeVerifyTimeout()
				pid, err := monitor.SpawnDetachedWithVerify(
					startupExePath,
					[]string{"-config", cfg.ConfigPath},
					map[string]string{monitor.EnvUpgradeReadyFile: readyFile},
					readyFile,
					verifyTimeout,
				)
				if err != nil {
					logger.Error("新版本启动验证失败，准备自动回滚旧版本", "路径", startupExePath, "错误", err)
					restartCmdIDMu.Lock()
					cmdID := restartCmdID
					restartCmdIDMu.Unlock()
					rbMsg := "新版本启动异常，已自动回滚至旧版本"
					if rbErr := monitor.RestoreBackupBinary(startupExePath, startupExePath+".bak"); rbErr != nil {
						logger.Error("还原旧版本失败", "错误", rbErr)
						errDetail := err.Error() + "; rollback: " + rbErr.Error()
						reported := false
						if cmdID != "" {
							if repErr := rep.CompleteCommandWithDetails(
								cmdID,
								apitypes.CommandStatusFailed,
								apitypes.CommandStageRestarting,
								"新版本启动失败且回滚失败: "+rbErr.Error(),
								errDetail,
								"",
							); repErr == nil {
								reported = true
							}
						}
						if reported || cmdID == "" {
							monitor.RemoveUpgradeMarker(startupExePath)
						} else {
							m, _ := monitor.LoadUpgradeMarker(startupExePath)
							if m == nil {
								m = &monitor.UpgradeMarker{CommandID: cmdID, MachineID: cfg.MachineID}
							}
							m.RolledBack = true
							m.RollbackFailed = true
							m.RollbackErr = errDetail
							_ = monitor.SaveUpgradeMarker(startupExePath, m)
						}
						os.Exit(1)
					}
					_ = os.Remove(readyFile)
					// 先保存回滚标记再向服务端回报；仅在服务端确认后才清除标记，避免离线回滚丢状态。
					marker, _ := monitor.LoadUpgradeMarker(startupExePath)
					if marker == nil {
						marker = &monitor.UpgradeMarker{
							CommandID:  cmdID,
							MachineID:  cfg.MachineID,
							BackupPath: startupExePath + ".bak",
						}
					}
					if marker.CommandID == "" {
						marker.CommandID = cmdID
					}
					marker.RolledBack = true
					marker.RollbackErr = err.Error()
					_ = monitor.SaveUpgradeMarker(startupExePath, marker)
					if cmdID != "" {
						if repErr := rep.CompleteCommandWithDetails(
							cmdID,
							apitypes.CommandStatusRolledBack,
							apitypes.CommandStageRolledBack,
							rbMsg,
							err.Error(),
							"",
						); repErr != nil {
							logger.Warn("独立模式回报回滚状态失败，保留标记待旧版重连后补报", "命令标识", cmdID, "错误", repErr)
						} else {
							monitor.RemoveUpgradeMarker(startupExePath)
						}
					} else {
						monitor.RemoveUpgradeMarker(startupExePath)
					}
					if oldPID, spawnErr := monitor.SpawnDetached(startupExePath, []string{"-config", cfg.ConfigPath}); spawnErr != nil {
						logger.Error("回滚后拉起旧版本失败", "错误", spawnErr)
						os.Exit(1)
					} else {
						logger.Info("已回滚并重新拉起旧版本进程", "进程号", oldPID, "路径", startupExePath)
					}
					return
				}
				logger.Info("自更新已拉起并确认新版本上线，当前旧进程退出", "新进程号", pid, "路径", startupExePath)
				return
			}
			shutdownGracefully()
			logger.Info("监控端收到重启/退出指令，正在优雅退出")
			return
		case <-changes:
			// coalesce bursty marker / filesystem events
			time.Sleep(150 * time.Millisecond)
			for {
				select {
				case <-changes:
					continue
				default:
				}
				break
			}
			doReport("实时事件")
			if us != nil {
				us.NotifyActivity()
			}
		case <-ticker.C:
			doReport("interval")
		}
	}
}

func reportOnce(logger *slog.Logger, engine *monitor.StateEngine, rep *monitor.Reporter, prev map[string]sessionSnap) error {
	sessions := engine.Snapshot()
	if err := rep.Report(sessions); err != nil {
		return err
	}
	logSessionDiffs(logger, prev, sessions)
	return nil
}

func logSessionDiffs(logger *slog.Logger, prev map[string]sessionSnap, sessions []apitypes.Session) {
	curr := make(map[string]sessionSnap, len(sessions))
	sourceCount := map[string]int{}
	for _, s := range sessions {
		src := s.Source
		if src == "" {
			src = "unknown"
		}
		sourceCount[src]++
		curr[sessionKey(s)] = sessionSnap{
			Agent:           s.Agent,
			SessionID:       s.SessionID,
			DisplayName:     s.DisplayName,
			State:           s.State,
			Confidence:      s.Confidence,
			AttentionReason: s.AttentionReason,
			Message:         s.Message,
			Source:          src,
		}
	}

	if len(prev) == 0 {
		for k, v := range curr {
			prev[k] = v
		}
		logger.Info("会话基线已建立",
			"会话数", len(curr),
			"来源分布", sourceCount,
		)
		return
	}

	for k, now := range curr {
		old, ok := prev[k]
		if !ok {
			logger.Info("检测到新增会话",
				"来源", now.Source,
				"代理", now.Agent,
				"会话标识", now.SessionID,
				"显示名称", now.DisplayName,
				"状态", now.State,
				"可信度", now.Confidence,
				"确认原因", now.AttentionReason,
				"说明", now.Message,
			)
			continue
		}
		if old.State != now.State || old.DisplayName != now.DisplayName || old.Message != now.Message || old.Source != now.Source || old.AttentionReason != now.AttentionReason {
			logger.Info("会话状态已变化",
				"来源", now.Source,
				"代理", now.Agent,
				"会话标识", now.SessionID,
				"显示名称", now.DisplayName,
				"原状态", old.State,
				"新状态", now.State,
				"可信度", now.Confidence,
				"确认原因", now.AttentionReason,
				"说明", now.Message,
			)
		}
	}
	for k, old := range prev {
		if _, ok := curr[k]; !ok {
			logger.Info("会话已移除",
				"来源", old.Source,
				"代理", old.Agent,
				"会话标识", old.SessionID,
				"显示名称", old.DisplayName,
				"最后状态", old.State,
			)
		}
	}

	for k := range prev {
		delete(prev, k)
	}
	for k, v := range curr {
		prev[k] = v
	}
}

// runHookSubcommand implements `agent-status-monitor hook --agent <slug> [--event <name>]`.
// Strictly fail-open: writes local atomic marker only (<10ms, zero network I/O, zero secrets),
// emits agent-required stdout (e.g. `{}` for antigravity), and always exits 0.
func runHookSubcommand() {
	fs := flag.NewFlagSet("hook", flag.ContinueOnError)
	cfgPath := fs.String("config", envOr("AGENT_STATUS_MONITOR_CONFIG", "monitor.json"), "config path")
	agent := fs.String("agent", "claude", "reporting agent slug")
	event := fs.String("event", "", "optional explicit hook event name")
	markersDirFlag := fs.String("markers-dir", "", "optional markers directory override")
	_ = fs.Parse(os.Args[1:])

	markersDir := strings.TrimSpace(*markersDirFlag)
	if markersDir == "" {
		if cfg, err := monitor.LoadConfig(*cfgPath); err == nil {
			markersDir = cfg.EffectiveMarkersDir()
		} else {
			home, _ := os.UserHomeDir()
			markersDir = filepath.Join(home, ".agent-status", "markers")
		}
	}
	_, _ = monitor.ProcessHookCommand(*agent, *event, markersDir, os.Stdin, os.Stdout, 0)
}

func runSetupSubcommand(logger *slog.Logger) error {
	fs := flag.NewFlagSet("setup", flag.ContinueOnError)
	cfgPath := fs.String("config", envOr("AGENT_STATUS_MONITOR_CONFIG", "monitor.json"), "config path")
	detectOnly := fs.Bool("detect", false, "detect installed agents and hook status without writing")
	allFlag := fs.Bool("all", false, "install/uninstall hooks & plugins for all detected supported agents")
	agentFlag := fs.String("agent", "", "comma-separated agent slugs to install/uninstall (e.g. claude,codex,opencode)")
	uninstallFlag := fs.Bool("uninstall", false, "remove managed hooks/plugins cleanly")
	jsonOut := fs.Bool("json", false, "output JSON")
	if err := fs.Parse(os.Args[1:]); err != nil {
		return err
	}

	cfg, _ := monitor.LoadConfig(*cfgPath)
	opts := monitor.SetupOptions{}

	if *detectOnly || (!*allFlag && strings.TrimSpace(*agentFlag) == "") {
		snap := monitor.BuildStatusConfigSnapshot(cfg, opts, nil)
		if *jsonOut {
			enc := json.NewEncoder(os.Stdout)
			enc.SetIndent("", "  ")
			return enc.Encode(snap)
		}
		fmt.Printf("本地信号目录: %s\n", snap.MarkersDir)
		fmt.Printf("%-14s %-14s %-8s %-10s %s\n", "代理", "通道类型", "已安装", "Hook/插件", "说明")
		for _, a := range snap.Agents {
			inst := "否"
			if a.Installed {
				inst = "是"
			}
			hookStr := "只读自动"
			if a.SupportsHook {
				if a.HookInstalled {
					hookStr = "已接入"
				} else {
					hookStr = "未接入"
				}
			}
			fmt.Printf("%-14s %-14s %-8s %-10s %s\n", a.Agent, a.Paradigm, inst, hookStr, a.Note)
		}
		return nil
	}

	var targets []string
	if *allFlag {
		for _, a := range monitor.DetectStatusAgents(cfg, opts) {
			if !a.SupportsHook {
				continue
			}
			if *uninstallFlag {
				if a.HookInstalled {
					targets = append(targets, a.Agent)
				}
			} else if a.Installed {
				targets = append(targets, a.Agent)
			}
		}
	} else {
		for _, part := range strings.Split(*agentFlag, ",") {
			if s := strings.TrimSpace(part); s != "" {
				targets = append(targets, s)
			}
		}
	}

	results := make([]apitypes.MonitorStatusOpResult, 0, len(targets))
	for _, slug := range targets {
		var res apitypes.MonitorStatusOpResult
		if *uninstallFlag {
			res = monitor.UninstallStatusAgent(slug, opts)
		} else {
			res = monitor.SetupStatusAgent(slug, opts)
		}
		results = append(results, res)
	}

	if *jsonOut {
		snap := monitor.BuildStatusConfigSnapshot(cfg, opts, results)
		enc := json.NewEncoder(os.Stdout)
		enc.SetIndent("", "  ")
		return enc.Encode(snap)
	}
	if len(results) == 0 {
		logger.Info("未匹配到需要操作的代理")
		return nil
	}
	for _, r := range results {
		status := "成功"
		if !r.OK {
			status = "失败"
		}
		fmt.Printf("[%s] %s (%s): %s", status, r.Agent, r.Action, r.Message)
		if r.ConfigPath != "" {
			fmt.Printf(" -> %s", r.ConfigPath)
		}
		if r.BackupPath != "" {
			fmt.Printf(" (备份: %s)", r.BackupPath)
		}
		fmt.Println()
	}
	return nil
}

func runDoctorSubcommand() error {
	fs := flag.NewFlagSet("doctor", flag.ContinueOnError)
	cfgPath := fs.String("config", envOr("AGENT_STATUS_MONITOR_CONFIG", "monitor.json"), "config path")
	jsonOut := fs.Bool("json", false, "output JSON")
	if err := fs.Parse(os.Args[1:]); err != nil {
		return err
	}
	cfg, _ := monitor.LoadConfig(*cfgPath)
	rep := monitor.RunStatusDoctor(cfg, monitor.SetupOptions{})
	if *jsonOut {
		enc := json.NewEncoder(os.Stdout)
		enc.SetIndent("", "  ")
		return enc.Encode(rep)
	}
	fmt.Printf("监控端诊断结果: ok=%v\n", rep.OK)
	fmt.Printf("二进制路径: %s (存在=%v)\n", rep.BinaryPath, rep.BinaryExists)
	fmt.Printf("信号目录:   %s (可写=%v, 往返校验=%v)\n", rep.MarkersDir, rep.MarkersWritable, rep.MarkerRoundTrip)
	fmt.Printf("已探测代理: %d 个 (已接入 Hook/插件: %d 个)\n", rep.InstalledAgents, rep.HookedAgents)
	for _, w := range rep.Warnings {
		fmt.Printf("提示: %s\n", w)
	}
	return nil
}

// runQuotaSubcommand 实现 `agent-status-monitor quota [--agent <slug>] [--json]`，
// 便于本地直接查看当前机器已登录代理的订阅额度与诊断信息。
func runQuotaSubcommand(logger *slog.Logger) error {
	fs := flag.NewFlagSet("quota", flag.ContinueOnError)
	cfgPath := fs.String("config", envOr("AGENT_STATUS_MONITOR_CONFIG", "monitor.json"), "config path")
	agentFlag := fs.String("agent", "", "optional single agent slug (e.g. antigravity, codex, claude)")
	jsonOut := fs.Bool("json", false, "output JSON")
	if err := fs.Parse(os.Args[1:]); err != nil {
		return err
	}
	cfg, _ := monitor.LoadConfig(*cfgPath)
	qs := monitor.NewQuotaSyncer(cfg, nil, logger)
	ctx, cancel := context.WithTimeout(context.Background(), 45*time.Second)
	defer cancel()
	snaps, diags := qs.Collect(ctx, *agentFlag, true)
	if *jsonOut {
		enc := json.NewEncoder(os.Stdout)
		enc.SetIndent("", "  ")
		return enc.Encode(map[string]interface{}{
			"quotas":      snaps,
			"diagnostics": diags,
		})
	}
	if len(snaps) == 0 {
		fmt.Println("当前机器未检测到已登录的订阅代理额度。")
	}
	for _, s := range snaps {
		fmt.Printf("[%s] 状态=%s 来源=%s", s.Agent, s.Status, s.Source)
		if s.PlanTier != "" {
			fmt.Printf(" 套餐=%s", s.PlanTier)
		}
		if s.AccountLabel != "" {
			fmt.Printf(" 账号=%s", s.AccountLabel)
		}
		fmt.Println()
		for _, b := range s.Buckets {
			rem := "-"
			if b.RemainingPct != nil {
				rem = fmt.Sprintf("%.1f%%", *b.RemainingPct)
			}
			grp := ""
			if b.Group != "" {
				grp = b.Group + " / "
			}
			idle := ""
			if b.Idle {
				idle = " (未消耗)"
			}
			fmt.Printf("  - %s%s [%s]: 剩余 %s%s", grp, b.Label, b.Window, rem, idle)
			if b.ResetsAt != nil {
				fmt.Printf(" (重置: %s)", b.ResetsAt.Local().Format("01-02 15:04"))
			}
			fmt.Println()
		}
	}
	return nil
}

// runStatuslineSubcommand 实现 `agent-status-monitor statusline --agent <claude|antigravity>`，
// 读取工具 statusLine 标准输入中的限额字段并写入本地缓存（严格零网络、失败静默退出 0）。
func runStatuslineSubcommand() {
	fs := flag.NewFlagSet("statusline", flag.ContinueOnError)
	cfgPath := fs.String("config", envOr("AGENT_STATUS_MONITOR_CONFIG", "monitor.json"), "config path")
	agent := fs.String("agent", "", "agent slug (claude|antigravity)")
	pushDirFlag := fs.String("push-dir", "", "optional quota push dir override")
	_ = fs.Parse(os.Args[1:])

	pushDir := strings.TrimSpace(*pushDirFlag)
	if pushDir == "" {
		if cfg, err := monitor.LoadConfig(*cfgPath); err == nil {
			pushDir = cfg.EffectiveQuotaPushDir()
		} else {
			home, _ := os.UserHomeDir()
			pushDir = filepath.Join(home, ".agent-status", "quota-push")
		}
	}
	_ = monitor.ProcessStatuslineQuota(*agent, pushDir, os.Stdin, time.Now().UTC())
}

func envOr(k, def string) string {
	if v := os.Getenv(k); v != "" {
		return v
	}
	return def
}
