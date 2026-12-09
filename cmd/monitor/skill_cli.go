package main

import (
	"context"
	"flag"
	"fmt"
	"io"
	"log/slog"
	"strings"
	"time"

	"github.com/ynlea/agent-status/internal/monitor"
	"github.com/ynlea/agent-status/internal/skillclients"
	"github.com/ynlea/agent-status/pkg/apitypes"
)

// skillCLIEnvOverride 仅用于 CLI 单元测试注入隔离的主目录、WSL 与系统环境。
var skillCLIEnvOverride *skillclients.Env

// runSkillSubcommand 实现 `agent-status-monitor skill <subcommand>` 无界面命令行工具：
// status | scan | sync | list | snapshots | rollback。
func runSkillSubcommand(logger *slog.Logger, args []string, out io.Writer) error {
	if out == nil {
		out = io.Discard
	}
	if len(args) == 0 {
		printSkillUsage(out)
		return nil
	}
	sub := strings.ToLower(strings.TrimSpace(args[0]))
	rest := args[1:]

	switch sub {
	case "help", "-h", "--help":
		printSkillUsage(out)
		return nil
	case "status":
		return runSkillStatusCLI(logger, rest, out)
	case "scan":
		return runSkillScanCLI(logger, rest, out)
	case "sync":
		return runSkillSyncCLI(logger, rest, out)
	case "list":
		return runSkillListCLI(logger, rest, out)
	case "snapshots":
		return runSkillSnapshotsCLI(logger, rest, out)
	case "rollback":
		return runSkillRollbackCLI(logger, rest, out)
	default:
		printSkillUsage(out)
		return fmt.Errorf("unknown skill subcommand: %s", sub)
	}
}

func printSkillUsage(out io.Writer) {
	fmt.Fprintln(out, "用法: agent-status-monitor skill <subcommand> [flags]")
	fmt.Fprintln(out, "")
	fmt.Fprintln(out, "可用子命令:")
	fmt.Fprintln(out, "  status      查看本地技能中央库路径、同步版本、代理汇总与冲突状态")
	fmt.Fprintln(out, "  scan        只读扫描本机全部编码代理技能目录（含去重与冲突检测）")
	fmt.Fprintln(out, "  sync        拉取最新期望配置并收敛分发（支持 -dry-run 只读预览）")
	fmt.Fprintln(out, "  list        列出本地受管中央技能库中的全部技能")
	fmt.Fprintln(out, "  snapshots   查看、删除或裁剪本机滚动技能快照")
	fmt.Fprintln(out, "  rollback    按快照 ID 安全回滚指定技能目录")
}

func loadSkillConfigOptional(cfgPath, dataDirOverride string) (*monitor.Config, bool) {
	cfg, err := monitor.LoadConfig(cfgPath)
	loaded := err == nil && cfg != nil
	if !loaded {
		cfg = &monitor.Config{}
	}
	if strings.TrimSpace(dataDirOverride) != "" {
		cfg.SkillsDataDir = strings.TrimSpace(dataDirOverride)
	}
	return cfg, loaded
}

func newSkillCLIController(cfg *monitor.Config, rep *monitor.Reporter, logger *slog.Logger) *monitor.SkillController {
	if logger == nil {
		logger = newMCPCLILogger(io.Discard)
	}
	ctrl := monitor.NewSkillController(cfg, rep, logger)
	if skillCLIEnvOverride != nil {
		envCopy := *skillCLIEnvOverride
		ctrl.ClientsEnv = &envCopy
	}
	return ctrl
}

func runSkillStatusCLI(logger *slog.Logger, args []string, out io.Writer) error {
	fs := flag.NewFlagSet("skill status", flag.ContinueOnError)
	fs.SetOutput(io.Discard)
	cfgPath := fs.String("config", envOr("AGENT_STATUS_MONITOR_CONFIG", "monitor.json"), "config path")
	dataDir := fs.String("data-dir", "", "optional skills data dir override")
	jsonOut := fs.Bool("json", false, "output JSON")
	if err := fs.Parse(args); err != nil {
		return err
	}

	cfg, cfgLoaded := loadSkillConfigOptional(*cfgPath, *dataDir)
	ctrl := newSkillCLIController(cfg, nil, logger)
	st := ctrl.CurrentStatus()

	doc := map[string]any{
		"config_loaded":       cfgLoaded,
		"machine_id":          cfg.MachineID,
		"data_dir":            ctrl.DataDir(),
		"central_store_dir":   ctrl.StoreDir(),
		"snapshot_dir":        ctrl.SnapshotDir(),
		"config_version":      ctrl.SyncedVersion(),
		"sync_state":          st.SyncState,
		"managed_skill_count": st.ManagedSkillCount,
		"deployed_count":      st.DeployedCount,
		"unmanaged_count":     st.UnmanagedCount,
		"conflict_count":      st.ConflictCount,
		"snapshot_count":      st.SnapshotCount,
		"clients":             st.Clients,
		"conflicts":           st.Conflicts,
	}
	if *jsonOut {
		return writeIndentedJSON(out, doc)
	}

	fmt.Fprintf(out, "技能中央库: %s\n", ctrl.StoreDir())
	fmt.Fprintf(out, "同步版本:   v%d (%s)\n", ctrl.SyncedVersion(), st.SyncState)
	fmt.Fprintf(out, "受管技能:   %d｜已部署: %d｜未托管: %d｜冲突: %d｜快照: %d\n",
		st.ManagedSkillCount, st.DeployedCount, st.UnmanagedCount, st.ConflictCount, st.SnapshotCount)
	if len(st.Clients) > 0 {
		fmt.Fprintln(out, "")
		fmt.Fprintln(out, "已检测代理目录:")
		for _, cl := range st.Clients {
			fmt.Fprintf(out, "  - %-14s [%s] mode=%s managed=%d unmanaged=%d dir=%s\n",
				cl.ClientID, cl.Environment, cl.EffectiveDeployMode, cl.ManagedCount, cl.UnmanagedCount, cl.SkillsDir)
		}
	}
	return nil
}

func runSkillScanCLI(logger *slog.Logger, args []string, out io.Writer) error {
	fs := flag.NewFlagSet("skill scan", flag.ContinueOnError)
	fs.SetOutput(io.Discard)
	cfgPath := fs.String("config", envOr("AGENT_STATUS_MONITOR_CONFIG", "monitor.json"), "config path")
	dataDir := fs.String("data-dir", "", "optional skills data dir override")
	includeProjects := fs.Bool("projects", true, "include registered project skill directories")
	noOrca := fs.Bool("no-orca", false, "skip Orca multi-account directories")
	noWSL := fs.Bool("no-wsl", false, "skip WSL directories")
	jsonOut := fs.Bool("json", false, "output JSON")
	if err := fs.Parse(args); err != nil {
		return err
	}

	cfg, _ := loadSkillConfigOptional(*cfgPath, *dataDir)
	ctrl := newSkillCLIController(cfg, nil, logger)
	res, err := ctrl.ScanLocalSkills(context.Background(), !*noOrca, !*noWSL, *includeProjects)
	if err != nil {
		return err
	}
	if *jsonOut {
		return writeIndentedJSON(out, res)
	}

	fmt.Fprintf(out, "本机扫描完成: 代理目标 %d 个｜发现技能 %d 条｜重复分组 %d 组｜冲突 %d 条\n",
		len(res.Clients), len(res.Candidates), len(res.DuplicateGroups), len(res.Conflicts))
	for _, cand := range res.Candidates {
		ro := ""
		if cand.ReadOnly {
			ro = " [只读]"
		}
		fmt.Fprintf(out, "  - %-20s %-12s state=%-18s risk=%-6s path=%s%s\n",
			cand.Slug, cand.ClientID, cand.State, cand.Audit.RiskLevel, cand.SourcePath, ro)
	}
	return nil
}

func runSkillSyncCLI(logger *slog.Logger, args []string, out io.Writer) error {
	fs := flag.NewFlagSet("skill sync", flag.ContinueOnError)
	fs.SetOutput(io.Discard)
	cfgPath := fs.String("config", envOr("AGENT_STATUS_MONITOR_CONFIG", "monitor.json"), "config path")
	dataDir := fs.String("data-dir", "", "optional skills data dir override")
	dryRun := fs.Bool("dry-run", false, "preview changes without writing to agent directories")
	jsonOut := fs.Bool("json", false, "output JSON")
	if err := fs.Parse(args); err != nil {
		return err
	}

	cfg, _ := loadSkillConfigOptional(*cfgPath, *dataDir)
	var rep *monitor.Reporter
	if strings.TrimSpace(cfg.ServerURL) != "" {
		rep = monitor.NewReporter(cfg)
	}
	ctrl := newSkillCLIController(cfg, rep, logger)

	ctx, cancel := context.WithTimeout(context.Background(), 60*time.Second)
	defer cancel()

	if *dryRun {
		res, err := ctrl.PreviewOrApply(ctx, true)
		if err != nil {
			return err
		}
		if *jsonOut {
			return writeIndentedJSON(out, res)
		}
		fmt.Fprintf(out, "同步预览 (dry-run) v%d: 计划操作 %d 项｜冲突 %d 项｜跳过 %d 项\n",
			res.ConfigVersion, len(res.Actions), res.ConflictCount, res.SkippedCount)
		for _, a := range res.Actions {
			fmt.Fprintf(out, "  - [%s] %-18s -> %-12s (%s) %s\n", a.Action, a.SkillSlug, a.ClientID, a.DeployMode, a.TargetPath)
		}
		return nil
	}

	st, notModified, err := ctrl.SyncNow(ctx)
	if err != nil {
		return err
	}
	if rep != nil {
		_, _ = ctrl.ReportNow(ctx)
	}
	doc := map[string]any{
		"ok":           true,
		"not_modified": notModified,
		"status":       st,
	}
	if *jsonOut {
		return writeIndentedJSON(out, doc)
	}
	fmt.Fprintf(out, "技能同步完成: v%d (%s)｜未变更=%v｜已部署=%d｜冲突=%d\n",
		st.ConfigVersion, st.SyncState, notModified, st.DeployedCount, st.ConflictCount)
	return nil
}

func runSkillListCLI(logger *slog.Logger, args []string, out io.Writer) error {
	fs := flag.NewFlagSet("skill list", flag.ContinueOnError)
	fs.SetOutput(io.Discard)
	cfgPath := fs.String("config", envOr("AGENT_STATUS_MONITOR_CONFIG", "monitor.json"), "config path")
	dataDir := fs.String("data-dir", "", "optional skills data dir override")
	scopeFilter := fs.String("scope", "", "optional scope filter (global|device_local|project)")
	jsonOut := fs.Bool("json", false, "output JSON")
	if err := fs.Parse(args); err != nil {
		return err
	}

	cfg, _ := loadSkillConfigOptional(*cfgPath, *dataDir)
	ctrl := newSkillCLIController(cfg, nil, logger)
	all := ctrl.ListLocalStoreSkills()

	wantScope := strings.ToLower(strings.TrimSpace(*scopeFilter))
	items := make([]monitor.LocalStoreSkill, 0, len(all))
	for _, it := range all {
		if wantScope != "" && strings.ToLower(it.Scope) != wantScope {
			continue
		}
		items = append(items, it)
	}
	if *jsonOut {
		return writeIndentedJSON(out, map[string]any{
			"store_dir": ctrl.StoreDir(),
			"items":     items,
		})
	}
	fmt.Fprintf(out, "本地中央库 (%s) 共 %d 个技能:\n", ctrl.StoreDir(), len(items))
	for _, it := range items {
		hashShort := it.TreeSHA256
		if len(hashShort) > 12 {
			hashShort = hashShort[:12]
		}
		fmt.Fprintf(out, "  - %-22s files=%-3d sha=%-12s scope=%-12s %s\n",
			it.Slug, it.FileCount, hashShort, it.Scope, it.Description)
	}
	return nil
}

func runSkillSnapshotsCLI(logger *slog.Logger, args []string, out io.Writer) error {
	fs := flag.NewFlagSet("skill snapshots", flag.ContinueOnError)
	fs.SetOutput(io.Discard)
	cfgPath := fs.String("config", envOr("AGENT_STATUS_MONITOR_CONFIG", "monitor.json"), "config path")
	dataDir := fs.String("data-dir", "", "optional skills data dir override")
	clientFilter := fs.String("client", "", "optional client id filter")
	skillFilter := fs.String("skill", "", "optional skill slug filter")
	deleteID := fs.String("delete", "", "delete snapshot by ID")
	pruneKeep := fs.Int("prune", -1, "prune old snapshots keeping latest N")
	jsonOut := fs.Bool("json", false, "output JSON")
	if err := fs.Parse(args); err != nil {
		return err
	}

	cfg, _ := loadSkillConfigOptional(*cfgPath, *dataDir)
	ctrl := newSkillCLIController(cfg, nil, logger)

	if id := strings.TrimSpace(*deleteID); id != "" {
		n, err := skillclients.DeleteSnapshots(ctrl.SnapshotDir(), []string{id})
		if err != nil {
			return err
		}
		if *jsonOut {
			return writeIndentedJSON(out, map[string]any{"ok": true, "deleted_count": n, "id": id})
		}
		fmt.Fprintf(out, "已删除 %d 份快照 (%s)\n", n, id)
		return nil
	}

	if *pruneKeep >= 0 {
		n, err := skillclients.PruneSnapshots(ctrl.SnapshotDir(), *pruneKeep)
		if err != nil {
			return err
		}
		if *jsonOut {
			return writeIndentedJSON(out, map[string]any{"ok": true, "deleted_count": n, "keep_latest": *pruneKeep})
		}
		fmt.Fprintf(out, "已清理 %d 份历史快照（保留最新 %d 份）\n", n, *pruneKeep)
		return nil
	}

	res, err := ctrl.ListSkillSnapshots(*clientFilter, *skillFilter)
	if err != nil {
		return err
	}
	if *jsonOut {
		return writeIndentedJSON(out, res)
	}
	fmt.Fprintf(out, "本机滚动快照 (%s) 共 %d 份:\n", ctrl.SnapshotDir(), len(res.Items))
	for _, s := range res.Items {
		matchMark := ""
		if s.MatchesCurrent {
			matchMark = " [与当前一致]"
		}
		fmt.Fprintf(out, "  - %-36s %-12s %-18s kind=%-11s files=%d %s%s\n",
			s.ID, s.ClientID, s.SkillSlug, s.Kind, s.FileCount, s.CreatedAt.Format(time.RFC3339), matchMark)
	}
	return nil
}

func runSkillRollbackCLI(logger *slog.Logger, args []string, out io.Writer) error {
	fs := flag.NewFlagSet("skill rollback", flag.ContinueOnError)
	fs.SetOutput(io.Discard)
	cfgPath := fs.String("config", envOr("AGENT_STATUS_MONITOR_CONFIG", "monitor.json"), "config path")
	dataDir := fs.String("data-dir", "", "optional skills data dir override")
	snapID := fs.String("id", "", "snapshot ID to restore")
	expectedHash := fs.String("expected-hash", "", "optional CAS expected current tree sha256")
	jsonOut := fs.Bool("json", false, "output JSON")
	if err := fs.Parse(args); err != nil {
		return err
	}

	id := strings.TrimSpace(*snapID)
	if id == "" && fs.NArg() > 0 {
		id = strings.TrimSpace(fs.Arg(0))
	}
	if id == "" {
		return fmt.Errorf("snapshot -id is required")
	}

	cfg, _ := loadSkillConfigOptional(*cfgPath, *dataDir)
	ctrl := newSkillCLIController(cfg, nil, logger)
	res, err := ctrl.RestoreSkillSnapshot(apitypes.SkillCommandPayload{
		SnapshotID:         id,
		ExpectedTreeSHA256: strings.TrimSpace(*expectedHash),
	})
	if err != nil {
		return err
	}
	if *jsonOut {
		return writeIndentedJSON(out, res)
	}
	fmt.Fprintf(out, "快照回滚成功: id=%s skill=%s target=%s pre_restore=%s removed=%v\n",
		res.RestoredID, res.SkillSlug, res.TargetPath, res.PreRestoreSnapshotID, res.RemovedTarget)
	return nil
}
