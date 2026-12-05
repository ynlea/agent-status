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
	"syscall"
	"time"

	"github.com/ynlea/agent-status/internal/monitor"
	"github.com/ynlea/agent-status/pkg/apitypes"
	"github.com/ynlea/agent-status/pkg/buildinfo"
)

type sessionSnap struct {
	Agent       string
	SessionID   string
	DisplayName string
	State       apitypes.SessionState
	Message     string
	Source      string
}

func sessionKey(s apitypes.Session) string {
	return s.Agent + "|" + s.SessionID
}

func main() {
	logger := slog.New(slog.NewTextHandler(os.Stdout, &slog.HandlerOptions{Level: slog.LevelInfo}))

	if len(os.Args) >= 2 && os.Args[1] == "claude-hook" {
		os.Args = append([]string{os.Args[0]}, os.Args[2:]...)
		if err := runClaudeHook(logger); err != nil {
			logger.Error("Claude Hook 处理失败", "错误", err)
			os.Exit(1)
		}
		return
	}

	cfgPath := flag.String("config", envOr("AGENT_STATUS_MONITOR_CONFIG", "monitor.json"), "config path")
	printOnly := flag.Bool("print-sessions", false, "scan once and print sessions JSON, no report")
	once := flag.Bool("once", false, "report once and exit")
	showVersion := flag.Bool("version", false, "print monitor version and exit")
	pairToken := flag.String("pair", "", "single-use pairing token to exchange for server credentials")
	pairServer := flag.String("server", envOr("AGENT_STATUS_SERVER_URL", ""), "server URL used with -pair")
	pairName := flag.String("name", "", "optional machine display name used with -pair")
	pairMachineID := flag.String("machine-id", "", "optional machine id used with -pair")
	pairStart := flag.Bool("start", false, "keep running monitor after -pair completes")
	initLocal := flag.Bool("init", false, "initialize local integrations")
	initClaude := flag.Bool("claude", false, "configure Claude Code Hooks; requires --init")
	claudeSettings := flag.String("claude-settings", defaultClaudeSettingsPath(), "Claude Code settings.json path")
	flag.Parse()
	if *showVersion {
		fmt.Println(buildinfo.Version)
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
	if *initLocal || *initClaude {
		if !*initLocal || !*initClaude {
			logger.Error("初始化参数不完整，请使用 --init --claude")
			os.Exit(2)
		}
		executable, err := resolveHookExecutable()
		if err != nil {
			logger.Error("无法确定 Claude Hook 调用的监控端二进制", "错误", err)
			os.Exit(2)
		}
		result, err := configureClaudeHooks(*claudeSettings, executable, *cfgPath)
		if err != nil {
			logger.Error("配置 Claude Code Hooks 失败", "错误", err)
			os.Exit(1)
		}
		logger.Info("Claude Code Hooks 配置完成",
			"设置文件", result.SettingsPath,
			"钩子命令", result.Command,
			"新增事件数", result.Added,
			"更新事件数", result.Updated,
			"备份文件", result.BackupPath,
		)
		return
	}

	cfg, err := monitor.LoadConfig(*cfgPath)
	if err != nil {
		logger.Error("加载监控配置失败", "错误", err, "路径", *cfgPath)
		os.Exit(2)
	}
	if abs, err := filepath.Abs(*cfgPath); err == nil {
		cfg.ConfigPath = abs
	} else {
		cfg.ConfigPath = *cfgPath
	}

	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()

	var fileSrc *monitor.CodexFileSource
	if cfg.FileWatchEnabled() {
		fileSrc = monitor.NewCodexFileSource(cfg.CodexSessionsDir, logger, monitor.CodexFileWatchOptions{})
		if err := fileSrc.Start(ctx); err != nil {
			logger.Warn("Codex 会话文件监听启动失败，将使用定时扫描", "错误", err)
			fileSrc = nil
		} else {
			defer fileSrc.Stop()
		}
	}

	if *printOnly {
		sessions, err := collect(cfg, fileSrc)
		if err != nil {
			logger.Error("采集会话状态失败", "错误", err)
			os.Exit(1)
		}
		enc := json.NewEncoder(os.Stdout)
		enc.SetIndent("", "  ")
		_ = enc.Encode(sessions)
		return
	}

	rep := monitor.NewReporter(cfg)
	prev := map[string]sessionSnap{}
	var reportMu sync.Mutex

	doReport := func(reason string) {
		reportMu.Lock()
		defer reportMu.Unlock()
		if err := reportOnce(logger, cfg, rep, prev, fileSrc); err != nil {
			logger.Warn("上报会话状态失败", "原因", reason, "错误", err)
		}
	}

	if *once {
		doReport("once")
		if cfg.UsageScanEnabled() {
			us := monitor.NewUsageSyncer(cfg, rep, logger)
			if err := us.SyncOnce(); err != nil {
				logger.Warn("用量单次同步失败", "错误", err)
			}
		}
		return
	}

	logger.Info("监控端已启动",
		"服务地址", cfg.ServerURL,
		"机器名称", cfg.MachineName,
		"启用 Codex 文件监听", fileSrc != nil && fileSrc.Ready(),
		"启用文件扫描兜底", true,
		"定时上报秒数", cfg.ReportIntervalSec,
		"启用用量采集", cfg.UsageScanEnabled(),
		"用量扫描秒数", cfg.UsageIntervalSec,
		"用量发现秒数", cfg.UsageDiscoverSec,
	)

	stop := make(chan os.Signal, 1)
	signal.Notify(stop, syscall.SIGINT, syscall.SIGTERM)

	var us *monitor.UsageSyncer
	if cfg.UsageScanEnabled() {
		us = monitor.NewUsageSyncer(cfg, rep, logger)
		go us.RunLoop(ctx.Done())
	}

	// 监测端远程运维命令通道（self_update / update_usage_config / rescan_usage / get_usage_config）。
	cc := &monitor.CommandController{
		Cfg:              cfg,
		Rep:              rep,
		Usage:            us,
		Logger:           logger,
		OnRequestRestart: cancel,
	}
	go cc.RunLoop(ctx.Done())
	logger.Info("已启用远程运维命令通道",
		"命令拉取秒数", cfg.CommandPollSec,
	)

	ticker := time.NewTicker(time.Duration(cfg.ReportIntervalSec) * time.Second)
	defer ticker.Stop()

	// initial + event-driven + periodic fallback
	doReport("startup")

	changes := make(chan struct{}, 1)
	if fileSrc != nil {
		source := fileSrc.Changes()
		go func() {
			for {
				select {
				case <-ctx.Done():
					return
				case <-source:
					select {
					case changes <- struct{}{}:
					default:
					}
				}
			}
		}()
	}

	for {
		select {
		case <-stop:
			logger.Info("监控端已停止")
			return
		case <-ctx.Done():
			logger.Info("监控端收到重启/退出指令，正在优雅退出")
			return
		case <-changes:
			// coalesce bursty filesystem events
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
		case <-ticker.C:
			doReport("interval")
		}
	}
}

func collect(cfg *monitor.Config, fileSrc *monitor.CodexFileSource) ([]apitypes.Session, error) {
	var codex []apitypes.Session
	if fileSrc != nil && fileSrc.Ready() {
		codex = fileSrc.Snapshot()
	} else {
		var err error
		codex, err = monitor.ScanCodex(cfg.CodexSessionsDir)
		if err != nil {
			return nil, err
		}
	}
	for i := range codex {
		if codex[i].Source == "" {
			codex[i].Source = "codex-file"
		}
	}

	sessions := make([]apitypes.Session, 0, len(codex)+8)
	sessions = append(sessions, codex...)
	cs, err := monitor.LoadClaudeState(cfg.StateFile)
	if err != nil {
		return nil, err
	}
	for _, s := range cs.List() {
		if s.Source == "" {
			s.Source = "claude-hook"
		}
		sessions = append(sessions, s)
	}
	// pi sessions: non-invasive file scan of ~/.pi/agent/sessions.
	piSessions, err := monitor.ScanPi(cfg.PiSessionsDir)
	if err != nil {
		return nil, err
	}
	for _, s := range piSessions {
		if s.Source == "" {
			s.Source = "pi-file"
		}
		sessions = append(sessions, s)
	}
	return sessions, nil
}

func reportOnce(logger *slog.Logger, cfg *monitor.Config, rep *monitor.Reporter, prev map[string]sessionSnap, fileSrc *monitor.CodexFileSource) error {
	sessions, err := collect(cfg, fileSrc)
	if err != nil {
		return err
	}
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
			Agent:       s.Agent,
			SessionID:   s.SessionID,
			DisplayName: s.DisplayName,
			State:       s.State,
			Message:     s.Message,
			Source:      src,
		}
	}

	if len(prev) == 0 {
		for k, v := range curr {
			prev[k] = v
		}
		logger.Info("会话基线已建立",
			"会话数", len(curr),
			"Codex 文件监听", sourceCount["codex-file-watch"],
			"Codex 文件扫描", sourceCount["codex-file"],
			"Claude Hook", sourceCount["claude-hook"],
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
				"说明", now.Message,
			)
			continue
		}
		if old.State != now.State || old.DisplayName != now.DisplayName || old.Message != now.Message || old.Source != now.Source {
			logger.Info("会话状态已变化",
				"来源", now.Source,
				"代理", now.Agent,
				"会话标识", now.SessionID,
				"显示名称", now.DisplayName,
				"原状态", old.State,
				"新状态", now.State,
				"原来源", old.Source,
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

func runClaudeHook(logger *slog.Logger) error {
	cfgPath := flag.String("config", envOr("AGENT_STATUS_MONITOR_CONFIG", "monitor.json"), "config path")
	// Hook bridges other than Claude Code (DeepSeek Harness) reuse this
	// subcommand; they pass --agent so sessions are not reported as claude.
	agent := flag.String("agent", "claude", "reporting agent name")
	flag.Parse()

	statePath := ""
	if cfg, err := monitor.LoadConfig(*cfgPath); err == nil {
		statePath = cfg.StateFile
	} else {
		home, _ := os.UserHomeDir()
		statePath = home + "/.agent-status/claude-sessions.json"
		logger.Debug("未加载监控配置，使用默认 Claude 状态路径", "错误", err)
	}

	var raw map[string]interface{}
	if err := json.NewDecoder(os.Stdin).Decode(&raw); err != nil {
		return fmt.Errorf("stdin json: %w", err)
	}
	ev := monitor.HookEventFromMap(raw)
	if strings.TrimSpace(*agent) != "" {
		ev.Agent = *agent
	}
	cs, err := monitor.LoadClaudeState(statePath)
	if err != nil {
		return err
	}
	sess, err := cs.ApplyHookEvent(ev)
	if err != nil {
		return err
	}
	if cfg, err := monitor.LoadConfig(*cfgPath); err == nil {
		rep := monitor.NewReporter(cfg)
		sessions, _ := collect(cfg, nil)
		if err := rep.Report(sessions); err != nil {
			logger.Warn("Claude Hook 上报失败", "错误", err)
		} else {
			logger.Info("Claude Hook 已上报",
				"来源", sess.Source,
				"代理", sess.Agent,
				"会话标识", sess.SessionID,
				"显示名称", sess.DisplayName,
				"状态", sess.State,
				"说明", sess.Message,
			)
		}
	}
	return nil
}

func envOr(k, def string) string {
	if v := os.Getenv(k); v != "" {
		return v
	}
	return def
}
