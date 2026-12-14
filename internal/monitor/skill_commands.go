package monitor

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/url"
	"os"
	"os/exec"
	"path/filepath"
	"sort"
	"strings"
	"time"
	"unicode/utf8"

	"github.com/ynlea/agent-status/internal/mcp"
	"github.com/ynlea/agent-status/internal/skillclients"
	"github.com/ynlea/agent-status/internal/skills"
	"github.com/ynlea/agent-status/pkg/apitypes"
)

const (
	// skillCommandMaxResultBytes 严守服务端 commands.go 的 256 KiB result_json 截断上限，预留安全余量。
	skillCommandMaxResultBytes = 240 * 1024
	// skillReadFileMaxHashBytes 计算只读单文件 SHA-256 时的最大流式读取字节数（16 MiB）。
	skillReadFileMaxHashBytes = 16 << 20
	skillGitFetchTimeout      = 90 * time.Second
	skillGitCheckTimeout      = 15 * time.Second
	skillHTTPArchiveTimeout   = 45 * time.Second
)

var (
	errMonitorUpstreamArchiveNotFound = errors.New("upstream archive not found")
	resolveMonitorSkillProxy          = func() mcp.ResolvedProxy { return mcp.ResolveEffectiveProxy(nil) }
	monitorClawHubSearchBaseURL       = "https://clawhub.ai/api/v1/search"
)

// isSkillCommand 判断命令类型是否属于 9 条技能管理远程交互命令。
func isSkillCommand(cmdType string) bool {
	switch cmdType {
	case apitypes.CommandTypeSkillScan,
		apitypes.CommandTypeSkillImportCommit,
		apitypes.CommandTypeSkillPreviewApply,
		apitypes.CommandTypeSkillFetchSource,
		apitypes.CommandTypeSkillReadFile,
		apitypes.CommandTypeSkillResolveConflict,
		apitypes.CommandTypeSkillCheckUpdates,
		apitypes.CommandTypeSkillListSnapshots,
		apitypes.CommandTypeSkillRestoreSnapshot:
		return true
	default:
		return false
	}
}

func (p *CommandController) runSkillCommand(cmd apitypes.MachineCommand) (string, error) {
	if p.Skills == nil {
		return "", fmt.Errorf("skill controller is not enabled on this monitor")
	}
	resJSON, err := p.Skills.HandleCommand(context.Background(), cmd)
	if err != nil {
		return resJSON, fmt.Errorf("%s", p.Skills.redactText(err.Error()))
	}
	return resJSON, nil
}

// HandleCommand 统一分派并执行全部 9 条 skill_* 远程命令，确保返回合法且 <= 240 KiB 的 result_json。
func (c *SkillController) HandleCommand(ctx context.Context, cmd apitypes.MachineCommand) (string, error) {
	if c == nil {
		return "", fmt.Errorf("skill controller not initialized")
	}
	if ctx == nil {
		ctx = context.Background()
	}

	var sp apitypes.SkillCommandPayload
	hasPayload := cmd.Payload.Skill != nil
	if hasPayload {
		sp = *cmd.Payload.Skill
	}

	switch cmd.Type {
	case apitypes.CommandTypeSkillScan:
		includeOrca, includeWSL, includeProjects := true, true, true
		includeUnmanaged := true
		skipCandidates := false
		if hasPayload {
			includeOrca = sp.IncludeOrca
			includeWSL = sp.IncludeWSL
			includeProjects = sp.IncludeProjectSkills
			includeUnmanaged = sp.IncludeUnmanaged
			skipCandidates = sp.SkipCandidates
			// 若前端仅传空对象 {}（所有开关均未显式设置），默认开启全环境安全扫描
			if !includeOrca && !includeWSL && !includeProjects {
				includeOrca = true
				includeWSL = true
				includeProjects = true
			}
		}
		projID := strings.TrimSpace(sp.ProjectID)
		if projID != "" {
			includeProjects = true
		}
		res, err := c.ScanLocalSkillsWithOptions(ctx, includeOrca, includeWSL, includeProjects, includeUnmanaged, skipCandidates)
		if err != nil {
			return "", fmt.Errorf("scan skills: %w", err)
		}
		if projID != "" {
			res = filterScanResultByProject(res, projID)
		}
		return marshalBoundedScanResult(res)

	case apitypes.CommandTypeSkillImportCommit:
		res, err := c.ImportCommit(ctx, cmd.ID, sp)
		if err != nil {
			return "", err
		}
		return marshalBoundedImportResult(res)

	case apitypes.CommandTypeSkillPreviewApply:
		if sp.Apply {
			c.reportCommandProgress(cmd.ID, apitypes.CommandStageSyncing, "正在同步并收敛本机技能目录", 25, 60)
		}
		res, err := c.PreviewOrApplyTarget(ctx, !sp.Apply, sp.TargetVersion)
		if err != nil {
			return "", err
		}
		return marshalBoundedApplyResult(res)

	case apitypes.CommandTypeSkillFetchSource:
		res, err := c.FetchSource(ctx, cmd.ID, sp)
		if err != nil {
			return "", err
		}
		return marshalBoundedFetchResult(res)

	case apitypes.CommandTypeSkillReadFile:
		res, err := c.ReadSkillFile(sp)
		if err != nil {
			return "", err
		}
		return marshalCompactJSON(res)

	case apitypes.CommandTypeSkillResolveConflict:
		res, err := c.ResolveSkillConflict(ctx, sp)
		if err != nil {
			return "", err
		}
		return marshalCompactJSON(res)

	case apitypes.CommandTypeSkillCheckUpdates:
		res, err := c.CheckSkillUpdates(ctx, sp.SkillIDs)
		if err != nil {
			return "", err
		}
		return marshalCompactJSON(res)

	case apitypes.CommandTypeSkillListSnapshots:
		res, err := c.ListSkillSnapshots(sp.ClientID, sp.SkillSlug)
		if err != nil {
			return "", err
		}
		return marshalCompactJSON(res)

	case apitypes.CommandTypeSkillRestoreSnapshot:
		res, err := c.RestoreSkillSnapshot(sp)
		if err != nil {
			return "", err
		}
		return marshalCompactJSON(res)

	default:
		return "", fmt.Errorf("unsupported skill command: %s", cmd.Type)
	}
}

func (c *SkillController) reportCommandProgress(cmdID, stage, msg string, progress, extendSec int) {
	if c == nil || c.rep == nil || strings.TrimSpace(cmdID) == "" {
		return
	}
	_ = c.rep.ReportCommandProgress(cmdID, stage, msg, progress, extendSec, "")
}

// ScanLocalSkills 只读扫描本机已安装的编码代理（含 Orca 多账号、WSL 与已注册逻辑项目），
// 按 slug + tree_sha256 计算重复副本分组与冲突清单，绝不修改任何目标目录或 .gitignore。
func (c *SkillController) ScanLocalSkills(
	ctx context.Context,
	includeOrca bool,
	includeWSL bool,
	includeProjects bool,
) (apitypes.SkillScanResult, error) {
	return c.ScanLocalSkillsWithOptions(ctx, includeOrca, includeWSL, includeProjects, true, false)
}

// ScanLocalSkillsWithOptions 支持按需控制扫描范围：
// - includeUnmanaged=false：仅扫描本机已添加到受管清单的代理（用于一键导入向导）
// - includeUnmanaged=true：扫描本机实际已安装的代理（绝不因 ~/.agents/skills 存在而拉入未安装预设）
// - skipCandidates=true：仅探测代理目录与计数，跳过逐技能哈希与审计（用于“添加代理”快速扫描）
func (c *SkillController) ScanLocalSkillsWithOptions(
	ctx context.Context,
	includeOrca bool,
	includeWSL bool,
	includeProjects bool,
	includeUnmanaged bool,
	skipCandidates bool,
) (apitypes.SkillScanResult, error) {
	if c == nil {
		return apitypes.SkillScanResult{}, fmt.Errorf("skill controller not initialized")
	}
	_ = ctx

	env := c.currentEnvelope()
	var settings apitypes.SkillSettings
	if env != nil {
		settings = env.Settings
	} else {
		settings = apitypes.DefaultSkillSettings()
	}
	clientEnv := c.effectiveClientsEnv(env)
	var projects []skillclients.ProjectBinding
	if includeProjects {
		projects = c.projectBindingsFromEnvelope(env)
	}
	report := skillclients.DiscoverTargets(clientEnv, skillclients.DiscoverOptions{
		Projects:         projects,
		IncludeOrca:      includeOrca,
		IncludeWSL:       includeWSL,
		IncludeUniversal: true,
	})

	ledger, err := skills.LoadOwnershipLedger(c.ownershipPath)
	if err != nil {
		ledger = skills.NewOwnershipLedger()
	}

	managedSet := managedClientsForMachine(env, c.machineID())
	relevantPeers := collectRelevantPeerClients(report.AllTargets, managedSet)

	hubSlugs := make(map[string]bool)
	if env != nil {
		for _, rec := range env.Skills {
			hubSlugs[rec.Slug] = true
		}
	} else {
		for _, local := range c.ListLocalStoreSkills() {
			hubSlugs[local.Slug] = true
		}
	}

	clientsOut := make([]apitypes.SkillClientStatus, 0)
	candidates := make([]apitypes.SkillScanCandidate, 0)
	conflicts := make([]apitypes.SkillConflict, 0)
	seenCand := make(map[string]bool)

	scanTargetCandidates := func(tgt skillclients.SkillTargetRoot, cs *apitypes.SkillClientStatus, clientIDOverride string) {
		discovered, derr := skillclients.ScanSkillsInRoot(tgt, c.storeDir)
		if derr != nil {
			return
		}
		cid := tgt.ClientID
		if clientIDOverride != "" {
			cid = clientIDOverride
		}
		tk := skillTargetKey(tgt)
		if clientIDOverride == "universal" {
			tk = "universal"
		}
		refID := skillTargetRefID(tgt)
		if clientIDOverride == "universal" {
			refID = "universal"
		}
		for _, d := range discovered {
			dedupeKey := cid + "\x00" + tk + "\x00" + d.Path
			if seenCand[dedupeKey] {
				continue
			}
			seenCand[dedupeKey] = true

			slug := skillSlugFromDiscoveredName(d.Name)
			centralDir := filepath.Join(c.storeDir, slug)
			insp, _ := skills.InspectTarget(d.Path, centralDir, ledger, refID)
			state := apitypes.SkillTargetStateUnmanagedExternal
			if insp != nil {
				state = insp.State
			} else if d.Managed {
				state = apitypes.SkillTargetStateManagedClean
			}

			var (
				name        = slug
				description string
				warnings    []string
				treeHash    string
				fileCount   int
				totalBytes  int64
				auditSum    apitypes.SkillAuditSummary
			)
			if parsed, perr := skills.ParseSkillFile(d.SkillMDPath); perr == nil && parsed != nil {
				if strings.TrimSpace(parsed.Frontmatter.Name) != "" {
					name = parsed.Frontmatter.Name
				}
				description = parsed.Frontmatter.Description
				warnings = append(warnings, parsed.Warnings...)
			}
			if h, herr := skills.HashDir(d.Path); herr == nil && h != nil {
				treeHash = h.TreeSHA256
				fileCount = h.FileCount
				totalBytes = h.TotalBytes
			}
			if a, aerr := skills.AuditDir(d.Path); aerr == nil && a != nil {
				auditSum = *a
			}

			candID := makeStableCandidateID(cid, tk, d.Path)
			cand := apitypes.SkillScanCandidate{
				ID:            candID,
				Slug:          slug,
				Name:          name,
				Description:   description,
				ClientID:      cid,
				TargetKey:     tk,
				Environment:   mapOriginToEnvironment(tgt.Origin),
				SourcePath:    d.Path,
				CanonicalPath: d.CanonicalPath,
				State:         state,
				TreeSHA256:    treeHash,
				FileCount:     fileCount,
				TotalBytes:    totalBytes,
				ReadOnly:      d.ReadOnly,
				ProjectID:     tgt.ProjectID,
				AlreadyInHub:  hubSlugs[slug],
				Audit:         auditSum,
				Warnings:      warnings,
			}
			candidates = append(candidates, cand)

			if state == apitypes.SkillTargetStateManagedDirty {
				cs.ConflictCount++
				conflicts = append(conflicts, apitypes.SkillConflict{
					ID:              candID,
					SkillSlug:       slug,
					MachineID:       c.machineID(),
					ClientID:        cid,
					TargetKey:       tk,
					TargetPath:      d.Path,
					Kind:            apitypes.SkillConflictKindManagedDirty,
					State:           state,
					LocalTreeSHA256: treeHash,
					Message:         "检测到受管副本在本地被修改",
					DetectedAt:      time.Now().UTC(),
				})
			}
		}
	}

	var universalTarget *skillclients.SkillTargetRoot
	for i := range report.AllTargets {
		t := &report.AllTargets[i]
		if t.Universal && t.Scope == skillclients.ScopeGlobal && t.Origin == skillclients.OriginNative {
			universalTarget = t
			break
		}
	}

	for _, tgt := range report.AllTargets {
		// 通用共享目录（~/.agents/skills）统一通过 universal_dir 展示，不再为每个代理重复列出。
		if tgt.Universal && !tgt.Primary {
			continue
		}
		isManaged := isClientManaged(tgt.ClientID, managedSet, settings)
		if !includeUnmanaged {
			if !isManaged {
				continue
			}
			if !tgt.Primary && !tgt.Installed && !tgt.Exists {
				continue
			}
		} else {
			// 探测模式严格按真实安装状态过滤（绝不因 ~/.agents/skills 存在就把未安装预设算进来，
			// 同时过滤旧版自动建出、仅含轻芽受管技能且无代理自身配置文件的空壳目录）。
			if !isManaged && !tgt.Installed && tgt.Origin != skillclients.OriginCustom {
				continue
			}
			if !isManaged && isQingyaOnlyStubTarget(tgt, c.storeDir) {
				continue
			}
			if !tgt.Primary && !tgt.Installed && !tgt.Exists {
				continue
			}
		}

		cs := c.inspectClientTargetStatus(clientEnv, tgt, env, ledger, 0)
		cs.Managed = isManaged
		cs.Universal = tgt.Universal
		cs.SharedWithClients = filterPeerClients(cs.SharedWithClients, tgt.ClientID, relevantPeers)
		if !skipCandidates {
			scanTargetCandidates(tgt, &cs, "")
		}
		clientsOut = append(clientsOut, cs)
	}

	var universalDir *apitypes.SkillClientStatus
	if universalTarget != nil && (universalTarget.Exists || settings.SyncUniversalGlobalDir) {
		u := c.inspectUniversalDirStatus(clientEnv, *universalTarget, env, ledger, relevantPeers, settings.SyncUniversalGlobalDir)
		if !skipCandidates && settings.SyncUniversalGlobalDir && universalTarget.Exists {
			scanTargetCandidates(*universalTarget, &u, "universal")
		}
		universalDir = &u
	}

	// 按 slug + tree_sha256 构造重复副本去重分组（同一 slug 在多个目录出现时聚合展示）。
	bySlug := make(map[string][]apitypes.SkillScanCandidate)
	for _, cand := range candidates {
		bySlug[cand.Slug] = append(bySlug[cand.Slug], cand)
	}
	slugKeys := make([]string, 0, len(bySlug))
	for k := range bySlug {
		slugKeys = append(slugKeys, k)
	}
	sort.Strings(slugKeys)

	dupGroups := make([]apitypes.SkillScanDuplicateGroup, 0)
	for _, slug := range slugKeys {
		group := bySlug[slug]
		if len(group) < 2 {
			continue
		}
		hashes := make(map[string]struct{}, len(group))
		for _, item := range group {
			hashes[item.TreeSHA256] = struct{}{}
		}
		dupGroups = append(dupGroups, apitypes.SkillScanDuplicateGroup{
			Slug:              slug,
			IdenticalContent:  len(hashes) <= 1,
			DistinctHashCount: len(hashes),
			Candidates:        group,
		})
	}

	return apitypes.SkillScanResult{
		MachineID:       c.machineID(),
		CentralStoreDir: c.storeDir,
		Clients:         clientsOut,
		UniversalDir:    universalDir,
		Candidates:      candidates,
		DuplicateGroups: dupGroups,
		Conflicts:       conflicts,
		ScannedAt:       time.Now().UTC(),
	}, nil
}

func filterScanResultByProject(res apitypes.SkillScanResult, projectID string) apitypes.SkillScanResult {
	want := strings.TrimSpace(projectID)
	if want == "" {
		return res
	}
	filteredClients := make([]apitypes.SkillClientStatus, 0, len(res.Clients))
	projectTargetKeys := make(map[string]bool)
	for _, cl := range res.Clients {
		if cl.Environment == apitypes.SkillClientEnvProject && strings.TrimSpace(cl.ProjectID) == want {
			filteredClients = append(filteredClients, cl)
			projectTargetKeys[cl.ClientID+"\x00"+cl.TargetKey] = true
		}
	}
	filteredCandidates := make([]apitypes.SkillScanCandidate, 0, len(res.Candidates))
	bySlug := make(map[string][]apitypes.SkillScanCandidate)
	for _, cand := range res.Candidates {
		if strings.TrimSpace(cand.ProjectID) == want {
			filteredCandidates = append(filteredCandidates, cand)
			bySlug[cand.Slug] = append(bySlug[cand.Slug], cand)
		}
	}
	slugKeys := make([]string, 0, len(bySlug))
	for k := range bySlug {
		slugKeys = append(slugKeys, k)
	}
	sort.Strings(slugKeys)
	dupGroups := make([]apitypes.SkillScanDuplicateGroup, 0)
	for _, slug := range slugKeys {
		group := bySlug[slug]
		if len(group) < 2 {
			continue
		}
		hashes := make(map[string]struct{}, len(group))
		for _, item := range group {
			hashes[item.TreeSHA256] = struct{}{}
		}
		dupGroups = append(dupGroups, apitypes.SkillScanDuplicateGroup{
			Slug:              slug,
			IdenticalContent:  len(hashes) <= 1,
			DistinctHashCount: len(hashes),
			Candidates:        group,
		})
	}
	filteredConflicts := make([]apitypes.SkillConflict, 0, len(res.Conflicts))
	for _, conf := range res.Conflicts {
		if projectTargetKeys[conf.ClientID+"\x00"+conf.TargetKey] {
			filteredConflicts = append(filteredConflicts, conf)
		}
	}
	res.Clients = filteredClients
	res.UniversalDir = nil
	res.Candidates = filteredCandidates
	res.DuplicateGroups = dupGroups
	res.Conflicts = filteredConflicts
	return res
}

// ImportCommit 将扫描向导中确认选中的本地技能逐项独立打包、上传归档并提交服务端记录，
// 单条冲突/高危拦截/失败仅记录该项结果并继续执行后续技能；仅对服务端确认成功的条目写入本地中央库并回链。
func (c *SkillController) ImportCommit(ctx context.Context, cmdID string, sp apitypes.SkillCommandPayload) (apitypes.SkillImportCommitResult, error) {
	if len(sp.Imports) == 0 {
		return apitypes.SkillImportCommitResult{}, fmt.Errorf("imports list is required")
	}
	c.opMu.Lock()
	defer c.opMu.Unlock()

	env := c.currentEnvelope()
	var settings apitypes.SkillSettings
	if env != nil {
		settings = env.Settings
	} else {
		settings = apitypes.DefaultSkillSettings()
	}
	clientEnv := c.effectiveClientsEnv(env)
	projects := c.projectBindingsFromEnvelope(env)
	report := skillclients.DiscoverTargets(clientEnv, skillclients.DiscoverOptions{
		Projects:         projects,
		IncludeOrca:      true,
		IncludeWSL:       true,
		IncludeUniversal: true,
	})
	bundleOpts := bundleOptionsFromSettings(settings)

	ledger, err := skills.LoadOwnershipLedger(c.ownershipPath)
	if err != nil {
		ledger = skills.NewOwnershipLedger()
	}

	res := apitypes.SkillImportCommitResult{
		OK:    true,
		Items: make([]apitypes.SkillImportItemResult, len(sp.Imports)),
	}
	commitItems := make([]apitypes.SkillImportCommitItem, 0, len(sp.Imports))
	type stagedImport struct {
		resultIdx   int
		sel         apitypes.SkillImportSelection
		slug        string
		scope       string
		overwrite   bool
		tarBytes    []byte
		meta        *apitypes.SkillBundleMeta
		sourceRoot  *skillclients.SkillTargetRoot
		confirmedID string
		confirmed   bool
	}
	staged := make([]stagedImport, 0, len(sp.Imports))

	c.reportCommandProgress(cmdID, apitypes.CommandStageAuditing, "正在逐项审计并打包待导入的本地技能", 20, 90)

	for idx, sel := range sp.Imports {
		slug := strings.TrimSpace(sel.Slug)
		scope := strings.ToLower(strings.TrimSpace(sel.Scope))
		if !apitypes.ValidSkillScope(scope) {
			scope = apitypes.SkillScopeGlobal
		}
		overwrite := sel.Overwrite || strings.EqualFold(strings.TrimSpace(sel.ConflictPolicy), apitypes.SkillImportConflictPolicyOverwrite)

		recordLocalFailure := func(status, reason string) {
			res.Skipped++
			if status == apitypes.SkillImportItemStatusFailed {
				res.Failed++
			}
			res.Warnings = append(res.Warnings, reason)
			res.Items[idx] = apitypes.SkillImportItemResult{
				CandidateID: sel.CandidateID,
				Slug:        slug,
				Scope:       scope,
				Status:      status,
				Reason:      reason,
			}
		}

		if !apitypes.ValidSkillSlug(slug) {
			recordLocalFailure(apitypes.SkillImportItemStatusFailed, fmt.Sprintf("技能标识 %q 不合法，已跳过", sel.Slug))
			continue
		}
		srcPath := strings.TrimSpace(sel.SourcePath)
		matchedRoot := findContainingTargetRoot(srcPath, report.AllTargets)
		if matchedRoot == nil {
			recordLocalFailure(apitypes.SkillImportItemStatusFailed, fmt.Sprintf("来源路径 %q 不在受信任技能目录内，已跳过", srcPath))
			continue
		}
		resolvedSrcPath, err := validateImportSourcePath(clientEnv, *matchedRoot, srcPath, c.storeDir, report.AllTargets)
		if err != nil {
			recordLocalFailure(apitypes.SkillImportItemStatusFailed, fmt.Sprintf("来源路径 %q 存在安全限制：%v", srcPath, err))
			continue
		}

		skillMDPath := filepath.Join(resolvedSrcPath, skillclients.SkillMarkdownFilename)
		parsed, err := skills.ParseSkillFile(skillMDPath)
		if err != nil {
			recordLocalFailure(apitypes.SkillImportItemStatusFailed, fmt.Sprintf("读取 %q 的 SKILL.md 失败：%v", slug, err))
			continue
		}
		auditSum, err := skills.AuditDir(resolvedSrcPath)
		if err != nil {
			recordLocalFailure(apitypes.SkillImportItemStatusFailed, fmt.Sprintf("对 %q 执行静态安全审计失败：%v", slug, err))
			continue
		}
		if auditSum.BlockedByDefault && !sel.AllowHighRisk {
			recordLocalFailure(apitypes.SkillImportItemStatusBlockedHighRisk, fmt.Sprintf("技能 %q 命中静态安全审计高危规则，已拦截（需人工确认放行）", slug))
			continue
		}

		tarBytes, meta, err := skills.PackTarGzBytes(resolvedSrcPath, &bundleOpts)
		if err != nil {
			recordLocalFailure(apitypes.SkillImportItemStatusFailed, fmt.Sprintf("打包技能 %q 失败：%v", slug, err))
			continue
		}

		// 非 device_local 技能先上传内容寻址归档包供跨设备复用同步；单条上传失败不阻断后续项。
		if c.rep != nil && c.cfg != nil && strings.TrimSpace(c.cfg.ServerURL) != "" && scope != apitypes.SkillScopeDeviceLocal {
			if _, err := c.rep.UploadSkillBundle(ctx, meta.SHA256, tarBytes); err != nil {
				recordLocalFailure(apitypes.SkillImportItemStatusFailed, fmt.Sprintf("上传技能包 %q 失败：%v", slug, c.redactText(err.Error())))
				continue
			}
			res.UploadedBundles++
		}

		displayName := strings.TrimSpace(parsed.Frontmatter.Name)
		if displayName == "" {
			displayName = slug
		}
		auditCopy := *auditSum
		if sel.AllowHighRisk && auditCopy.BlockedByDefault {
			now := time.Now().UTC()
			auditCopy.Acknowledged = true
			auditCopy.AcknowledgedAt = &now
		}

		// 不硬编码 ID=slug，交由服务端按 (scope, machine_id, project_id, slug) 派生作用域安全 ID，避免跨作用域冲突。
		rec := apitypes.SkillRecord{
			Slug:          slug,
			Name:          displayName,
			Description:   parsed.Frontmatter.Description,
			License:       parsed.Frontmatter.License,
			Compatibility: parsed.Frontmatter.Compatibility,
			AllowedTools:  parsed.Frontmatter.AllowedTools,
			Metadata:      parsed.Frontmatter.Metadata,
			Extensions:    parsed.Frontmatter.Extensions,
			Scope:         scope,
			ProjectID:     strings.TrimSpace(sel.ProjectID),
			Tags:          append([]string(nil), sel.Tags...),
			Enabled:       true,
			BundleSHA256:  meta.SHA256,
			TreeSHA256:    meta.TreeSHA256,
			FileCount:     meta.FileCount,
			TotalBytes:    meta.UncompressedBytes,
			Files:         meta.Files,
			Origin: apitypes.SkillOrigin{
				Kind:             apitypes.SkillSourceKindScanImport,
				RawInput:         srcPath,
				FetcherMachineID: c.machineID(),
			},
			Audit: auditCopy,
		}
		if scope == apitypes.SkillScopeDeviceLocal {
			rec.MachineID = c.machineID()
		}

		var assigns []apitypes.SkillAssignment
		targetClients := sel.TargetClients
		if len(targetClients) == 0 && matchedRoot != nil {
			targetClients = []string{matchedRoot.ClientID}
		}
		seenClients := make(map[string]bool, len(targetClients))
		for _, cid := range targetClients {
			canon := strings.TrimSpace(cid)
			if resolved, ok := skillclients.ResolveClientID(canon); ok {
				canon = resolved
			} else {
				canon = strings.ToLower(canon)
			}
			if canon == "" || seenClients[canon] {
				continue
			}
			seenClients[canon] = true
			aScope := apitypes.SkillScopeGlobal
			projID := ""
			assignMachineID := ""
			switch scope {
			case apitypes.SkillScopeDeviceLocal:
				// 仅本机技能才绑定当前设备；全局与项目级技能默认落通配规则，便于跨设备同步与代理页开关对齐。
				assignMachineID = c.machineID()
			case apitypes.SkillScopeProject:
				aScope = apitypes.SkillScopeProject
				projID = strings.TrimSpace(sel.ProjectID)
			}
			assigns = append(assigns, apitypes.SkillAssignment{
				MachineID: assignMachineID,
				ClientID:  canon,
				Scope:     aScope,
				ProjectID: projID,
				Enabled:   true,
			})
		}

		commitItems = append(commitItems, apitypes.SkillImportCommitItem{
			CandidateID:  sel.CandidateID,
			Record:       rec,
			Assignments:  assigns,
			Overwrite:    overwrite,
			BundleSHA256: meta.SHA256,
		})
		staged = append(staged, stagedImport{
			resultIdx:  idx,
			sel:        sel,
			slug:       slug,
			scope:      scope,
			overwrite:  overwrite,
			tarBytes:   tarBytes,
			meta:       meta,
			sourceRoot: matchedRoot,
		})
	}

	// 提交元数据记录到中心服务端（服务端逐项独立处理，单条冲突不会中断其他技能）
	if len(commitItems) > 0 && c.rep != nil && c.cfg != nil && strings.TrimSpace(c.cfg.ServerURL) != "" {
		c.reportCommandProgress(cmdID, apitypes.CommandStageSyncing, "正在提交技能元数据至中心服务端", 65, 90)
		commitResp, err := c.rep.CommitSkillImport(ctx, apitypes.SkillImportCommitRequest{
			MachineID: c.machineID(),
			Items:     commitItems,
		})
		if err != nil {
			return res, fmt.Errorf("commit imported skills to server: %w", err)
		}
		res.Created = commitResp.Created
		res.Updated = commitResp.Updated
		res.Skipped += commitResp.Skipped
		res.Conflict += commitResp.Conflict
		res.Failed += commitResp.Failed
		res.ConfigVersion = commitResp.ConfigVersion
		if len(commitResp.ImportedIDs) > 0 {
			res.ImportedIDs = append([]string(nil), commitResp.ImportedIDs...)
		}
		res.Warnings = append(res.Warnings, commitResp.Warnings...)

		if len(commitResp.Items) == len(staged) {
			for j := range staged {
				it := commitResp.Items[j]
				res.Items[staged[j].resultIdx] = it
				if it.Status == apitypes.SkillImportItemStatusCreated || it.Status == apitypes.SkillImportItemStatusUpdated {
					staged[j].confirmed = true
					staged[j].confirmedID = it.SkillID
					if staged[j].confirmedID == "" {
						staged[j].confirmedID = staged[j].slug
					}
				}
			}
		} else {
			// 兼容旧版服务端或未回填 items 明细的返回体：按 imported_ids / created+updated 兜底标记成功项。
			for j := range staged {
				skillID := staged[j].slug
				if j < len(commitResp.ImportedIDs) && commitResp.ImportedIDs[j] != "" {
					skillID = commitResp.ImportedIDs[j]
				}
				staged[j].confirmed = true
				staged[j].confirmedID = skillID
				res.Items[staged[j].resultIdx] = apitypes.SkillImportItemResult{
					CandidateID: staged[j].sel.CandidateID,
					Slug:        staged[j].slug,
					SkillID:     skillID,
					Scope:       staged[j].scope,
					Status:      apitypes.SkillImportItemStatusCreated,
				}
			}
		}
	} else {
		for j := range staged {
			staged[j].confirmed = true
			staged[j].confirmedID = staged[j].slug
			res.Created++
			res.ImportedIDs = append(res.ImportedIDs, staged[j].slug)
			res.Items[staged[j].resultIdx] = apitypes.SkillImportItemResult{
				CandidateID: staged[j].sel.CandidateID,
				Slug:        staged[j].slug,
				SkillID:     staged[j].slug,
				Scope:       staged[j].scope,
				Status:      apitypes.SkillImportItemStatusCreated,
			}
		}
	}
	res.Imported = res.Created + res.Updated

	// 仅对服务端已确认创建/更新的条目写入本机中央库，并统一回链其多代理副本（先拍滚动快照再替换）
	if len(staged) > 0 {
		c.reportCommandProgress(cmdID, apitypes.CommandStageUnpacking, "正在写入本机中央库并回链代理目录", 85, 60)
	}
	for _, st := range staged {
		if !st.confirmed {
			continue
		}
		if err := os.MkdirAll(c.storeDir, 0o755); err != nil {
			w := fmt.Sprintf("prepare central store dir failed for %q: %v", st.slug, err)
			res.Warnings = append(res.Warnings, w)
			res.Items[st.resultIdx].Warnings = append(res.Items[st.resultIdx].Warnings, w)
			continue
		}
		centralDir := filepath.Join(c.storeDir, st.slug)
		stagedDir := filepath.Join(c.storeDir, fmt.Sprintf(".%s.import.%d", st.slug, time.Now().UnixNano()))
		if _, err := skills.UnpackTarGz(bytes.NewReader(st.tarBytes), stagedDir, &bundleOpts); err != nil {
			_ = os.RemoveAll(stagedDir)
			w := fmt.Sprintf("stage central copy for %q failed: %v", st.slug, err)
			res.Warnings = append(res.Warnings, w)
			res.Items[st.resultIdx].Warnings = append(res.Items[st.resultIdx].Warnings, w)
			continue
		}
		if err := atomicSwapDirectory(stagedDir, centralDir); err != nil {
			_ = os.RemoveAll(stagedDir)
			w := fmt.Sprintf("install central copy for %q failed: %v", st.slug, err)
			res.Warnings = append(res.Warnings, w)
			res.Items[st.resultIdx].Warnings = append(res.Items[st.resultIdx].Warnings, w)
			continue
		}

		if !st.sel.RelinkSources {
			continue
		}

		relinkPaths := collectUniqueRelinkPaths(st.sel.SourcePath, st.sel.RelinkPaths)
		baselineClean := filepath.Clean(strings.TrimSpace(st.sel.SourcePath))
		for _, rp := range relinkPaths {
			root := findContainingTargetRoot(rp, report.AllTargets)
			if root == nil || root.Origin == skillclients.OriginProject {
				continue
			}
			isBaseline := filepath.Clean(rp) == baselineClean
			if !isBaseline && !st.overwrite {
				// 非基准副本若内容与所选版本不一致且未选覆盖，则跳过该目录并给出明确提示，避免静默覆盖或阻断流程。
				if h, herr := skills.HashDir(rp); herr == nil && h != nil && st.meta != nil && st.meta.TreeSHA256 != "" && h.TreeSHA256 != st.meta.TreeSHA256 {
					w := fmt.Sprintf("已保留 %s 处内容存在差异的本地副本（%s），未覆盖", rp, st.slug)
					res.Warnings = append(res.Warnings, w)
					res.Items[st.resultIdx].Warnings = append(res.Items[st.resultIdx].Warnings, w)
					continue
				}
			}

			spec, _ := skillclients.LookupSpec(clientEnv, root.ClientID)
			_, _ = skillclients.CreateSnapshot(clientEnv, c.snapshotDir, skillclients.SnapshotRequest{
				ClientID:  root.ClientID,
				RootPath:  root.Path,
				SkillName: st.slug,
				Reason:    "relink_after_import",
				Kind:      skillclients.SnapshotKindBeforeReplace,
				Projects:  projects,
			})
			desiredMode := resolveEffectiveDeployMode(
				spec,
				*root,
				apitypes.SkillRecord{Slug: st.slug},
				apitypes.SkillAssignment{},
				settings,
			)
			tk := skillTargetKey(*root)
			refID := skillTargetRefID(*root)
			targetPath := filepath.Join(root.Path, st.slug)
			unlock := skillclients.AcquirePathLock(targetPath, clientEnv.EffectiveGOOS())
			depRes, derr := skills.ApplyDeploy(skills.DeployRequest{
				SkillID:         st.confirmedID,
				SkillSlug:       st.slug,
				ClientID:        root.ClientID,
				TargetKey:       tk,
				RefID:           refID,
				SkillsParentDir: root.Path,
				CentralSkillDir: centralDir,
				DeployMode:      desiredMode,
				CrossBoundary:   root.CrossBoundary,
				BundleSHA256:    st.meta.SHA256,
				ForceOverwrite:  true,
			}, ledger)
			unlock()
			if derr != nil {
				w := fmt.Sprintf("relink %s for %q failed: %v", targetPath, st.slug, derr)
				res.Warnings = append(res.Warnings, w)
				res.Items[st.resultIdx].Warnings = append(res.Items[st.resultIdx].Warnings, w)
				continue
			}
			if depRes != nil && depRes.Applied {
				res.Relinked++
				res.Items[st.resultIdx].Relinked++
			}
		}
	}
	if res.Relinked > 0 {
		_ = skills.SaveOwnershipLedger(c.ownershipPath, ledger)
	}

	c.signalImmediateReport()
	return res, nil
}

// FetchSource 在监测端本机拉取公网或内网私有 Git 技能仓库，执行静态安全审计、打包预览并可选上传归档包中转。
// 强制开启 git core.hooksPath=/dev/null、core.symlinks=false、protocol.file.allow=never 与 SSRF 拦截。
func (c *SkillController) FetchSource(ctx context.Context, cmdID string, sp apitypes.SkillCommandPayload) (apitypes.SkillFetchSourceResult, error) {
	if ctx == nil {
		ctx = context.Background()
	}
	env := c.currentEnvelope()
	var (
		sourceInput     = strings.TrimSpace(sp.SourceInput)
		allowPrivateNet bool
		authType        string
		secretToken     string
		defaultBranch   string
		sourceSubpath   = strings.TrimSpace(sp.Subpath)
		sourceID        = strings.TrimSpace(sp.SourceID)
	)

	if sourceID != "" && env != nil {
		for _, src := range env.Sources {
			if src.ID == sourceID {
				allowPrivateNet = src.AllowPrivateNet
				authType = strings.ToLower(strings.TrimSpace(src.AuthType))
				defaultBranch = strings.TrimSpace(src.DefaultBranch)
				if sourceInput == "" {
					sourceInput = strings.TrimSpace(src.RepoURL)
				}
				if sourceSubpath == "" {
					sourceSubpath = strings.TrimSpace(src.Subpath)
				}
				secretToken = resolveSkillSourceSecret(env, src)
				break
			}
		}
	}

	if sourceInput == "" {
		return apitypes.SkillFetchSourceResult{}, fmt.Errorf("source_input or valid source_id is required")
	}

	parsed, err := skills.ParseSourceInput(sourceInput)
	if err != nil {
		return apitypes.SkillFetchSourceResult{}, fmt.Errorf("parse source_input: %w", err)
	}
	if err := skills.ValidateRemoteSource(parsed, allowPrivateNet); err != nil {
		return apitypes.SkillFetchSourceResult{}, err
	}

	var settings apitypes.SkillSettings
	if env != nil {
		settings = env.Settings
	} else {
		settings = apitypes.DefaultSkillSettings()
	}
	bundleOpts := bundleOptionsFromSettings(settings)

	// 场景 A：支持直接在本机经系统代理拉取 ClawHub 压缩包或 HTTP(S) .zip / .tar.gz 技能归档。
	if parsed.IsArchive || looksLikeMonitorHTTPArchiveURL(parsed.RepoURL) {
		targetURL := parsed.RepoURL
		archiveAllowPrivate := allowPrivateNet
		origin := parsed.ToSkillOrigin()
		origin.SourceID = sourceID
		origin.FetcherMachineID = c.machineID()
		if parsed.MarketName == apitypes.SkillMarketClawHub {
			if overrideURL, overridden := resolveMonitorClawHubDownloadURL(parsed.RepoURL); overridden {
				targetURL = overrideURL
				archiveAllowPrivate = true
			}
		} else {
			origin.Kind = apitypes.SkillSourceKindArchive
		}
		if err := skills.ValidateRemoteFetchURL(targetURL, archiveAllowPrivate); err != nil {
			return apitypes.SkillFetchSourceResult{}, err
		}

		c.reportCommandProgress(cmdID, apitypes.CommandStageFetching, "正在本机下载技能归档包", 15, 60)
		rawArchive, derr := downloadMonitorSkillArchive(ctx, targetURL, archiveAllowPrivate, authType, secretToken, bundleOpts.MaxCompressedBytes)
		if derr != nil {
			// ClawHub 联合索引自 skills.sh 的技能在 zip 接口返回 404 时，回退解析其上游 Git 仓库。
			if parsed.MarketName == apitypes.SkillMarketClawHub && errors.Is(derr, errMonitorUpstreamArchiveNotFound) &&
				parsed.Owner != "" && parsed.SkillSelector != "" {
				if fallbackSpec := resolveMonitorClawHubFederatedSpec(ctx, parsed.Owner, parsed.SkillSelector); fallbackSpec != "" {
					fbPayload := sp
					fbPayload.SourceInput = fallbackSpec
					fbPayload.SourceID = ""
					return c.FetchSource(ctx, cmdID, fbPayload)
				}
			}
			return apitypes.SkillFetchSourceResult{}, fmt.Errorf("download archive failed: %s", redactSecret(derr.Error(), secretToken))
		}

		tmpDir, err := os.MkdirTemp("", "qingya-skill-archive-*")
		if err != nil {
			return apitypes.SkillFetchSourceResult{}, err
		}
		defer os.RemoveAll(tmpDir)

		unpackOpts := bundleOpts
		unpackOpts.StripSingleRootDir = false
		if _, err := skills.UnpackArchiveBytes(rawArchive, tmpDir, &unpackOpts); err != nil {
			return apitypes.SkillFetchSourceResult{}, fmt.Errorf("unpack archive: %w", err)
		}
		skillDir, wrapperHint, ok := resolveMonitorUnpackedSkillRoot(tmpDir)
		if !ok {
			return apitypes.SkillFetchSourceResult{}, fmt.Errorf("SKILL.md not found in downloaded archive")
		}

		c.reportCommandProgress(cmdID, apitypes.CommandStageAuditing, "正在解析 SKILL.md 并执行静态安全审计", 55, 60)
		skillMDPath, _ := findMonitorSkillMDInDir(skillDir)
		parsedMD, err := skills.ParseSkillFile(skillMDPath)
		if err != nil {
			return apitypes.SkillFetchSourceResult{}, fmt.Errorf("parse SKILL.md: %w", err)
		}
		auditSum, err := skills.AuditDir(skillDir)
		if err != nil {
			return apitypes.SkillFetchSourceResult{}, fmt.Errorf("audit skill directory: %w", err)
		}

		c.reportCommandProgress(cmdID, apitypes.CommandStageUnpacking, "正在打包内容寻址归档", 80, 60)
		tarBytes, meta, err := skills.PackTarGzBytes(skillDir, &bundleOpts)
		if err != nil {
			return apitypes.SkillFetchSourceResult{}, fmt.Errorf("pack fetched skill: %w", err)
		}

		uploaded := false
		if sp.UploadBundle && (!auditSum.BlockedByDefault || sp.AllowHighRisk) && c.rep != nil && c.cfg != nil && strings.TrimSpace(c.cfg.ServerURL) != "" {
			if _, err := c.rep.UploadSkillBundle(ctx, meta.SHA256, tarBytes); err != nil {
				return apitypes.SkillFetchSourceResult{}, fmt.Errorf("upload fetched bundle: %s", c.redactText(err.Error()))
			}
			uploaded = true
		}

		suggestedSlug := deriveSuggestedSlug(parsedMD.Frontmatter.Name, wrapperHint, parsed.SkillSelector, parsed.Repo)
		displayName := strings.TrimSpace(parsedMD.Frontmatter.Name)
		if displayName == "" {
			displayName = suggestedSlug
		}
		mdBody, truncated := boundUTF8Text(parsedMD.Body, apitypes.SkillReadFileMaxBytes)

		return apitypes.SkillFetchSourceResult{
			OK:             true,
			MachineID:      c.machineID(),
			UploadedBundle: uploaded,
			Preview: apitypes.SkillFetchPreviewResponse{
				OK:            true,
				SuggestedSlug: suggestedSlug,
				Name:          displayName,
				Description:   parsedMD.Frontmatter.Description,
				License:       parsedMD.Frontmatter.License,
				Compatibility: parsedMD.Frontmatter.Compatibility,
				AllowedTools:  parsedMD.Frontmatter.AllowedTools,
				Metadata:      parsedMD.Frontmatter.Metadata,
				Extensions:    parsedMD.Frontmatter.Extensions,
				MarkdownBody:  mdBody,
				Truncated:     truncated,
				Origin:        origin,
				Bundle:        *meta,
				Audit:         *auditSum,
				Warnings:      parsedMD.Warnings,
			},
		}, nil
	}

	if !parsed.IsSSH {
		if err := validateGitRemoteDNS(ctx, parsed.RepoURL, allowPrivateNet); err != nil {
			return apitypes.SkillFetchSourceResult{}, err
		}
	}

	ref := strings.TrimSpace(sp.Ref)
	if ref == "" {
		ref = parsed.Ref
	}
	if ref == "" {
		ref = defaultBranch
	}
	if strings.HasPrefix(ref, "-") || strings.ContainsAny(ref, "\r\n\x00") {
		return apitypes.SkillFetchSourceResult{}, fmt.Errorf("invalid git ref %q", ref)
	}
	if sourceSubpath == "" {
		sourceSubpath = parsed.Subpath
	}

	c.reportCommandProgress(cmdID, apitypes.CommandStageFetching, "正在安全克隆上游技能仓库", 15, 90)

	tmpDir, err := os.MkdirTemp("", "qingya-skill-fetch-*")
	if err != nil {
		return apitypes.SkillFetchSourceResult{}, err
	}
	defer os.RemoveAll(tmpDir)

	repoDir := filepath.Join(tmpDir, "repo")
	cloneCtx, cancel := context.WithTimeout(ctx, skillGitFetchTimeout)
	defer cancel()

	commitSHA, err := runSafeGitClone(cloneCtx, parsed.RepoURL, ref, repoDir, authType, secretToken)
	if err != nil {
		return apitypes.SkillFetchSourceResult{}, fmt.Errorf("git clone failed: %s", redactSecret(err.Error(), secretToken))
	}

	// 定位仓库内目标技能目录（支持显式 subpath、@skill 选择器或多技能仓库枚举）
	skillDir, relSubpath, availablePaths, err := locateSkillDirInRepo(repoDir, sourceSubpath, parsed.SkillSelector)
	if err != nil {
		return apitypes.SkillFetchSourceResult{}, err
	}
	origin := parsed.ToSkillOrigin()
	origin.SourceID = sourceID
	origin.Ref = ref
	origin.CommitSHA = commitSHA
	origin.Subpath = relSubpath
	origin.FetcherMachineID = c.machineID()
	if sourceID != "" && allowPrivateNet {
		origin.Kind = apitypes.SkillSourceKindPrivateGit
	}

	if skillDir == "" {
		// 多技能仓库且未指定具体技能：返回候选路径清单供用户选择
		return apitypes.SkillFetchSourceResult{
			OK:        true,
			MachineID: c.machineID(),
			Preview: apitypes.SkillFetchPreviewResponse{
				OK:             true,
				Origin:         origin,
				AvailablePaths: availablePaths,
				Warnings:       []string{"repository contains multiple skills; select subpath to inspect"},
			},
		}, nil
	}

	c.reportCommandProgress(cmdID, apitypes.CommandStageAuditing, "正在解析 SKILL.md 并执行静态安全审计", 55, 60)

	skillMDPath := filepath.Join(skillDir, skillclients.SkillMarkdownFilename)
	parsedMD, err := skills.ParseSkillFile(skillMDPath)
	if err != nil {
		return apitypes.SkillFetchSourceResult{}, fmt.Errorf("parse SKILL.md: %w", err)
	}
	auditSum, err := skills.AuditDir(skillDir)
	if err != nil {
		return apitypes.SkillFetchSourceResult{}, fmt.Errorf("audit skill directory: %w", err)
	}

	c.reportCommandProgress(cmdID, apitypes.CommandStageUnpacking, "正在打包内容寻址归档", 80, 60)

	tarBytes, meta, err := skills.PackTarGzBytes(skillDir, &bundleOpts)
	if err != nil {
		return apitypes.SkillFetchSourceResult{}, fmt.Errorf("pack fetched skill: %w", err)
	}

	uploaded := false
	if sp.UploadBundle && (!auditSum.BlockedByDefault || sp.AllowHighRisk) && c.rep != nil && c.cfg != nil && strings.TrimSpace(c.cfg.ServerURL) != "" {
		if _, err := c.rep.UploadSkillBundle(ctx, meta.SHA256, tarBytes); err != nil {
			return apitypes.SkillFetchSourceResult{}, fmt.Errorf("upload fetched bundle: %s", c.redactText(err.Error()))
		}
		uploaded = true
	}

	suggestedSlug := deriveSuggestedSlug(parsedMD.Frontmatter.Name, relSubpath, parsed.SkillSelector, parsed.Repo)
	displayName := strings.TrimSpace(parsedMD.Frontmatter.Name)
	if displayName == "" {
		displayName = suggestedSlug
	}
	mdBody, truncated := boundUTF8Text(parsedMD.Body, apitypes.SkillReadFileMaxBytes)

	return apitypes.SkillFetchSourceResult{
		OK:             true,
		MachineID:      c.machineID(),
		UploadedBundle: uploaded,
		Preview: apitypes.SkillFetchPreviewResponse{
			OK:             true,
			SuggestedSlug:  suggestedSlug,
			Name:           displayName,
			Description:    parsedMD.Frontmatter.Description,
			License:        parsedMD.Frontmatter.License,
			Compatibility:  parsedMD.Frontmatter.Compatibility,
			AllowedTools:   parsedMD.Frontmatter.AllowedTools,
			Metadata:       parsedMD.Frontmatter.Metadata,
			Extensions:     parsedMD.Frontmatter.Extensions,
			MarkdownBody:   mdBody,
			Truncated:      truncated,
			Origin:         origin,
			Bundle:         *meta,
			Audit:          *auditSum,
			Warnings:       parsedMD.Warnings,
			AvailablePaths: availablePaths,
		},
	}, nil
}

// ReadSkillFile 按需只读读取中央库或白名单目标技能目录下的单个文件，严格限长 48 KiB 并防止符号链接越界。
func (c *SkillController) ReadSkillFile(sp apitypes.SkillCommandPayload) (apitypes.SkillReadFileResult, error) {
	env := c.currentEnvelope()
	slug := strings.TrimSpace(sp.SkillSlug)
	if slug == "" && strings.TrimSpace(sp.SkillID) != "" && env != nil {
		for _, rec := range env.Skills {
			if rec.ID == strings.TrimSpace(sp.SkillID) {
				slug = rec.Slug
				break
			}
		}
	}

	var skillDir string
	if targetPath := strings.TrimSpace(sp.TargetPath); targetPath != "" {
		clientEnv := c.effectiveClientsEnv(env)
		projects := c.projectBindingsFromEnvelope(env)
		report := skillclients.DiscoverTargets(clientEnv, skillclients.DiscoverOptions{
			Projects:         projects,
			IncludeOrca:      true,
			IncludeWSL:       true,
			IncludeUniversal: true,
		})
		root := findContainingTargetRoot(targetPath, report.AllTargets)
		if root == nil {
			return apitypes.SkillReadFileResult{}, fmt.Errorf("%w: %q is outside whitelisted skill roots", skillclients.ErrPathNotWhitelisted, targetPath)
		}
		relToRoot, rerr := filepath.Rel(root.Path, targetPath)
		if rerr != nil {
			return apitypes.SkillReadFileResult{}, rerr
		}
		_, resolvedTarget, verr := skillclients.ResolveWhitelistedSkillPath(clientEnv, root.ClientID, root.Path, filepath.ToSlash(relToRoot), false, projects...)
		if verr != nil {
			return apitypes.SkillReadFileResult{}, verr
		}
		// 若叶级技能本身是符号链接，仅允许其指向同一白名单根内或本机中央受管库 store 内，拒绝外部任意越界软链。
		if lst, lerr := os.Lstat(resolvedTarget); lerr == nil && lst.Mode()&os.ModeSymlink != 0 {
			realSkillDir, eerr := filepath.EvalSymlinks(resolvedTarget)
			if eerr != nil {
				return apitypes.SkillReadFileResult{}, eerr
			}
			_, inRootErr := skillclients.ValidateContainedPath(root.Path, realSkillDir)
			_, inStoreErr := skillclients.ValidateContainedPath(c.storeDir, realSkillDir)
			if inRootErr != nil && inStoreErr != nil {
				return apitypes.SkillReadFileResult{}, fmt.Errorf("%w: symlinked skill %q escapes allowed roots", skillclients.ErrSymlinkEscape, targetPath)
			}
			skillDir = realSkillDir
		} else {
			skillDir = resolvedTarget
		}
		if slug == "" {
			slug = filepath.Base(resolvedTarget)
		}
	} else {
		if !apitypes.ValidSkillSlug(slug) {
			return apitypes.SkillReadFileResult{}, fmt.Errorf("valid skill_slug, skill_id, or whitelisted target_path is required")
		}
		skillDir = filepath.Join(c.storeDir, slug)
		if _, err := skillclients.ValidateContainedPath(c.storeDir, skillDir); err != nil {
			return apitypes.SkillReadFileResult{}, err
		}
	}

	relPath := strings.TrimSpace(sp.RelativePath)
	if relPath == "" {
		relPath = skillclients.SkillMarkdownFilename
	}
	if strings.ContainsRune(relPath, 0) || filepath.IsAbs(relPath) || strings.HasPrefix(relPath, "/") || strings.HasPrefix(relPath, `\`) {
		return apitypes.SkillReadFileResult{}, fmt.Errorf("%w: invalid relative_path %q", skillclients.ErrInvalidPath, relPath)
	}
	normRel := strings.ReplaceAll(relPath, "\\", "/")
	for _, seg := range strings.Split(normRel, "/") {
		if seg == ".." {
			return apitypes.SkillReadFileResult{}, fmt.Errorf("%w: %q", skillclients.ErrPathTraversal, relPath)
		}
	}

	fullPath := filepath.Join(skillDir, filepath.FromSlash(normRel))
	if _, err := skillclients.ValidateContainedPath(skillDir, fullPath); err != nil {
		return apitypes.SkillReadFileResult{}, err
	}

	maxBytes := sp.MaxBytes
	if maxBytes <= 0 || maxBytes > apitypes.SkillReadFileMaxBytes {
		maxBytes = apitypes.SkillReadFileMaxBytes
	}

	f, err := os.Open(fullPath)
	if err != nil {
		return apitypes.SkillReadFileResult{}, err
	}
	defer f.Close()

	st, err := f.Stat()
	if err != nil {
		return apitypes.SkillReadFileResult{}, err
	}
	if st.IsDir() {
		return apitypes.SkillReadFileResult{}, fmt.Errorf("%q is a directory", normRel)
	}

	buf, err := io.ReadAll(io.LimitReader(f, int64(maxBytes+1)))
	if err != nil {
		return apitypes.SkillReadFileResult{}, err
	}
	truncated := len(buf) > maxBytes
	if truncated {
		buf = buf[:maxBytes]
	}

	// 计算文件 SHA-256（超出 16 MiB 时跳过全量哈希以免阻塞）
	var fileSHA string
	if st.Size() <= skillReadFileMaxHashBytes {
		h := sha256.New()
		_, _ = h.Write(buf)
		if truncated {
			_, _ = io.Copy(h, io.LimitReader(f, skillReadFileMaxHashBytes))
		}
		fileSHA = hex.EncodeToString(h.Sum(nil))
	}

	isBinary := bytes.IndexByte(buf, 0) >= 0
	if !isBinary && truncated {
		// 截断落在多字节 UTF-8 字符中间时，最多回退 3 字节寻找合法边界。
		for trim := 0; trim <= 3 && len(buf) > 0; trim++ {
			if utf8.Valid(buf) {
				break
			}
			buf = buf[:len(buf)-1]
		}
	}
	if !isBinary && !utf8.Valid(buf) {
		isBinary = true
	}

	content := ""
	readBytes := len(buf)
	if !isBinary {
		content = string(buf)
	} else {
		readBytes = 0
	}

	return apitypes.SkillReadFileResult{
		OK:           true,
		SkillID:      strings.TrimSpace(sp.SkillID),
		SkillSlug:    slug,
		RelativePath: normRel,
		Content:      content,
		TotalBytes:   st.Size(),
		ReadBytes:    readBytes,
		Truncated:    truncated,
		Binary:       isBinary,
		SHA256:       fileSHA,
	}, nil
}

// ResolveSkillConflict 执行三选一冲突处置（keep_local / adopt_to_hub / snapshot_and_overwrite），
// 在覆盖前强制写入滚动快照，在回写中心库时打包上传新归档并更新服务端记录。
func (c *SkillController) ResolveSkillConflict(ctx context.Context, sp apitypes.SkillCommandPayload) (apitypes.SkillResolveConflictResult, error) {
	action := strings.ToLower(strings.TrimSpace(sp.ConflictAction))
	if !apitypes.ValidSkillConflictAction(action) {
		return apitypes.SkillResolveConflictResult{}, fmt.Errorf("invalid conflict_action %q", sp.ConflictAction)
	}

	c.opMu.Lock()
	defer c.opMu.Unlock()

	env := c.currentEnvelope()
	clientEnv := c.effectiveClientsEnv(env)
	projects := c.projectBindingsFromEnvelope(env)

	var (
		conflictID = strings.TrimSpace(sp.ConflictID)
		clientID   = strings.TrimSpace(sp.ClientID)
		targetKey  = strings.TrimSpace(sp.TargetKey)
		targetPath = strings.TrimSpace(sp.TargetPath)
		skillID    = strings.TrimSpace(sp.SkillID)
		skillSlug  = strings.TrimSpace(sp.SkillSlug)
	)

	if conflictID != "" {
		c.stateMu.RLock()
		for _, cf := range c.lastConflicts {
			if cf.ID == conflictID {
				if clientID == "" {
					clientID = cf.ClientID
				}
				if targetKey == "" {
					targetKey = cf.TargetKey
				}
				if targetPath == "" {
					targetPath = cf.TargetPath
				}
				if skillID == "" {
					skillID = cf.SkillID
				}
				if skillSlug == "" {
					skillSlug = cf.SkillSlug
				}
				break
			}
		}
		c.stateMu.RUnlock()
	}

	if skillSlug == "" && targetPath != "" {
		skillSlug = filepath.Base(targetPath)
	}
	if !apitypes.ValidSkillSlug(skillSlug) {
		return apitypes.SkillResolveConflictResult{}, fmt.Errorf("valid skill_slug is required to resolve conflict")
	}
	if clientID == "" {
		return apitypes.SkillResolveConflictResult{}, fmt.Errorf("client_id is required to resolve conflict")
	}

	rootPath := ""
	if targetPath != "" {
		rootPath = filepath.Dir(targetPath)
	}
	targetRoot, resolvedTarget, err := skillclients.ResolveWhitelistedSkillPath(clientEnv, clientID, rootPath, skillSlug, true, projects...)
	if err != nil {
		return apitypes.SkillResolveConflictResult{}, err
	}

	spec, _ := skillclients.LookupSpec(clientEnv, targetRoot.ClientID)
	centralDir := filepath.Join(c.storeDir, skillSlug)
	if err := os.MkdirAll(c.storeDir, 0o755); err != nil {
		return apitypes.SkillResolveConflictResult{}, err
	}

	var rec apitypes.SkillRecord
	var hasRec bool
	if env != nil {
		for _, r := range env.Skills {
			if (skillID != "" && r.ID == skillID) || r.Slug == skillSlug {
				rec = r
				hasRec = true
				break
			}
		}
	}
	if skillID == "" {
		if hasRec {
			skillID = rec.ID
		} else {
			skillID = skillSlug
		}
	}

	tk := targetKey
	if tk == "" {
		tk = skillTargetKey(targetRoot)
	}
	refID := skillTargetRefID(targetRoot)
	desiredMode := string(skillclients.EffectiveDeployMode(spec, targetRoot.Scope, targetRoot.CrossBoundary, ""))
	if env != nil {
		desiredMode = resolveEffectiveDeployMode(spec, targetRoot, rec, apitypes.SkillAssignment{ClientID: targetRoot.ClientID}, env.Settings)
	}

	ledger, err := skills.LoadOwnershipLedger(c.ownershipPath)
	if err != nil {
		ledger = skills.NewOwnershipLedger()
	}

	unlock := skillclients.AcquirePathLock(resolvedTarget, clientEnv.EffectiveGOOS())
	locked := true
	defer func() {
		if locked && unlock != nil {
			unlock()
		}
	}()
	outcome, rerr := skills.ResolveConflict(skills.ResolveConflictRequest{
		Action:          action,
		SkillID:         skillID,
		SkillSlug:       skillSlug,
		ClientID:        targetRoot.ClientID,
		TargetKey:       tk,
		RefID:           refID,
		SkillsParentDir: targetRoot.Path,
		CentralSkillDir: centralDir,
		DeployMode:      desiredMode,
		CrossBoundary:   targetRoot.CrossBoundary,
		BundleSHA256:    rec.BundleSHA256,
		SourceVersion:   rec.Version,
		SnapshotFunc: func(_ string) (string, error) {
			// 为防止 AcquirePathLock 同路径重入死锁，创建快照前先暂释路径锁，完成后即刻重获。
			if locked {
				unlock()
				locked = false
			}
			snap, serr := skillclients.CreateSnapshot(clientEnv, c.snapshotDir, skillclients.SnapshotRequest{
				ClientID:  targetRoot.ClientID,
				RootPath:  targetRoot.Path,
				SkillName: skillSlug,
				Reason:    "conflict_overwrite:" + conflictID,
				Kind:      skillclients.SnapshotKindBeforeReplace,
				Projects:  projects,
			})
			unlock = skillclients.AcquirePathLock(resolvedTarget, clientEnv.EffectiveGOOS())
			locked = true
			if serr != nil {
				return "", serr
			}
			return snap.ID, nil
		},
	}, ledger)
	if locked {
		unlock()
		locked = false
	}
	if rerr != nil {
		return apitypes.SkillResolveConflictResult{}, rerr
	}

	if err := skills.SaveOwnershipLedger(c.ownershipPath, ledger); err != nil {
		c.log().Warn("冲突处理后持久化所有权账本失败", "路径", c.ownershipPath, "错误", err)
	}

	res := apitypes.SkillResolveConflictResult{
		OK:                true,
		ConflictID:        conflictID,
		Action:            outcome.Action,
		SkillID:           skillID,
		SkillSlug:         skillSlug,
		TargetPath:        outcome.TargetPath,
		ResultState:       outcome.ResultState,
		SnapshotID:        outcome.SnapshotID,
		AdoptedTreeSHA256: outcome.AdoptedTreeSHA256,
		Audit:             outcome.Audit,
	}

	// adopt_to_hub：将更新后的中央库技能重新打包上传并回写中心服务端记录。
	if action == apitypes.SkillConflictActionAdoptToHub {
		var settings apitypes.SkillSettings
		if env != nil {
			settings = env.Settings
		} else {
			settings = apitypes.DefaultSkillSettings()
		}
		bundleOpts := bundleOptionsFromSettings(settings)
		if tarBytes, meta, perr := skills.PackTarGzBytes(centralDir, &bundleOpts); perr == nil && meta != nil {
			res.AdoptedBundleSHA256 = meta.SHA256
			if res.AdoptedTreeSHA256 == "" {
				res.AdoptedTreeSHA256 = meta.TreeSHA256
			}
			if c.rep != nil && c.cfg != nil && strings.TrimSpace(c.cfg.ServerURL) != "" {
				if rec.Scope != apitypes.SkillScopeDeviceLocal {
					if _, uerr := c.rep.UploadSkillBundle(ctx, meta.SHA256, tarBytes); uerr != nil {
						return res, fmt.Errorf("upload adopted bundle: %s", c.redactText(uerr.Error()))
					}
				}
				updatedRec := rec
				if !hasRec {
					updatedRec = apitypes.SkillRecord{
						ID:      skillID,
						Slug:    skillSlug,
						Name:    skillSlug,
						Scope:   apitypes.SkillScopeGlobal,
						Enabled: true,
					}
				}
				if parsed, mdErr := skills.ParseSkillFile(filepath.Join(centralDir, skillclients.SkillMarkdownFilename)); mdErr == nil && parsed != nil {
					if strings.TrimSpace(parsed.Frontmatter.Name) != "" {
						updatedRec.Name = parsed.Frontmatter.Name
					}
					updatedRec.Description = parsed.Frontmatter.Description
					updatedRec.License = parsed.Frontmatter.License
					updatedRec.Compatibility = parsed.Frontmatter.Compatibility
					updatedRec.AllowedTools = parsed.Frontmatter.AllowedTools
					updatedRec.Metadata = parsed.Frontmatter.Metadata
					updatedRec.Extensions = parsed.Frontmatter.Extensions
				}
				updatedRec.BundleSHA256 = meta.SHA256
				updatedRec.TreeSHA256 = meta.TreeSHA256
				updatedRec.FileCount = meta.FileCount
				updatedRec.TotalBytes = meta.UncompressedBytes
				updatedRec.Files = meta.Files
				if outcome.Audit != nil {
					updatedRec.Audit = *outcome.Audit
				}
				commitResp, cerr := c.rep.CommitSkillImport(ctx, apitypes.SkillImportCommitRequest{
					MachineID: c.machineID(),
					Items: []apitypes.SkillImportCommitItem{
						{
							Record:       updatedRec,
							Overwrite:    true,
							BundleSHA256: meta.SHA256,
						},
					},
				})
				if cerr != nil {
					return res, fmt.Errorf("commit adopted skill to server: %s", c.redactText(cerr.Error()))
				}
				res.ConfigVersion = commitResp.ConfigVersion
			}
		}
	}

	// 从内存冲突缓存中移除已解决条目，释放 stateMu 后再重建磁盘状态以避免 stateMu 重入死锁
	c.stateMu.Lock()
	remaining := make([]apitypes.SkillConflict, 0, len(c.lastConflicts))
	for _, cf := range c.lastConflicts {
		if (conflictID != "" && cf.ID == conflictID) ||
			(cf.TargetPath == resolvedTarget && cf.ClientID == targetRoot.ClientID) {
			continue
		}
		remaining = append(remaining, cf)
	}
	c.lastConflicts = remaining
	pendingBundles := append([]string(nil), c.lastStatus.PendingBundles...)
	c.stateMu.Unlock()

	refreshedStatus := c.buildStatusLocked(env, remaining, pendingBundles, "")
	c.stateMu.Lock()
	c.lastStatus = refreshedStatus
	c.stateMu.Unlock()

	c.signalImmediateReport()
	return res, nil
}

// CheckSkillUpdates 使用轻量 git ls-remote 检查指定或全部 Git 上游技能是否存在新提交（绝不静默克隆或改盘）。
func (c *SkillController) CheckSkillUpdates(ctx context.Context, skillIDs []string) (apitypes.SkillCheckUpdatesResult, error) {
	if ctx == nil {
		ctx = context.Background()
	}
	env := c.currentEnvelope()
	res := apitypes.SkillCheckUpdatesResult{
		OK:        true,
		Items:     []apitypes.SkillUpdateCheckItem{},
		CheckedAt: time.Now().UTC(),
	}
	if env == nil || len(env.Skills) == 0 {
		return res, nil
	}

	wantSet := make(map[string]bool, len(skillIDs))
	for _, id := range skillIDs {
		if t := strings.TrimSpace(id); t != "" {
			wantSet[t] = true
		}
	}

	sourcesByID := make(map[string]apitypes.SkillSource, len(env.Sources))
	for _, src := range env.Sources {
		sourcesByID[src.ID] = src
	}

	for _, rec := range env.Skills {
		if len(wantSet) > 0 && !wantSet[rec.ID] && !wantSet[rec.Slug] {
			continue
		}
		repoURL := strings.TrimSpace(rec.Origin.RepoURL)
		if repoURL == "" {
			continue
		}
		var allowPrivate bool
		var authType, secret string
		if src, ok := sourcesByID[rec.Origin.SourceID]; ok {
			allowPrivate = src.AllowPrivateNet
			authType = strings.ToLower(strings.TrimSpace(src.AuthType))
			secret = resolveSkillSourceSecret(env, src)
		}

		item := apitypes.SkillUpdateCheckItem{
			SkillID:         rec.ID,
			SkillSlug:       rec.Slug,
			CurrentCommit:   rec.Origin.CommitSHA,
			CurrentTreeHash: rec.TreeSHA256,
		}
		parsedOrigin, perr := skills.ParseSourceInput(repoURL)
		if perr != nil {
			item.Error = perr.Error()
			res.Items = append(res.Items, item)
			continue
		}
		if err := skills.ValidateRemoteSource(parsedOrigin, allowPrivate); err != nil {
			item.Error = err.Error()
			res.Items = append(res.Items, item)
			continue
		}
		if !parsedOrigin.IsSSH {
			if err := validateGitRemoteDNS(ctx, parsedOrigin.RepoURL, allowPrivate); err != nil {
				item.Error = err.Error()
				res.Items = append(res.Items, item)
				continue
			}
		}

		checkCtx, cancel := context.WithTimeout(ctx, skillGitCheckTimeout)
		latestCommit, err := runSafeGitLSRemote(checkCtx, parsedOrigin.RepoURL, rec.Origin.Ref, authType, secret)
		cancel()
		res.CheckedCount++
		if err != nil {
			item.Error = redactSecret(err.Error(), secret)
		} else {
			item.LatestCommit = latestCommit
			if latestCommit != "" && rec.Origin.CommitSHA != "" && !strings.EqualFold(latestCommit, rec.Origin.CommitSHA) {
				item.UpdateAvailable = true
				res.UpdatesFound++
			}
		}
		res.Items = append(res.Items, item)
	}
	return res, nil
}

// ListSkillSnapshots 列出本机 rolling 快照目录中的记录（支持按代理 ID 与技能 slug 过滤），并实时计算每份快照是否与磁盘现状一致。
func (c *SkillController) ListSkillSnapshots(clientID, skillSlug string) (apitypes.SkillListSnapshotsResult, error) {
	snaps, err := skillclients.ListSnapshots(c.snapshotDir, clientID)
	if err != nil {
		return apitypes.SkillListSnapshotsResult{}, err
	}
	wantSlug := strings.TrimSpace(skillSlug)
	items := make([]apitypes.SkillSnapshotMeta, 0, len(snaps))
	for _, s := range snaps {
		if wantSlug != "" && !strings.EqualFold(strings.TrimSpace(s.SkillName), wantSlug) {
			continue
		}
		items = append(items, apitypes.SkillSnapshotMeta{
			ID:             s.ID,
			SkillSlug:      s.SkillName,
			ClientID:       s.ClientID,
			TargetPath:     s.TargetPath,
			Kind:           mapSnapshotKindToAPI(s.Kind),
			TreeSHA256:     s.TreeSHA256,
			FileCount:      s.FileCount,
			TotalBytes:     s.TotalBytes,
			ExistedBefore:  s.ExistedBefore,
			MatchesCurrent: skillSnapshotMatchesDisk(c.snapshotDir, s),
			CreatedAt:      s.CreatedAt,
		})
	}
	return apitypes.SkillListSnapshotsResult{
		MachineID: c.machineID(),
		Items:     items,
	}, nil
}

// RestoreSkillSnapshot 按快照 ID 安全回滚本机技能目录，支持可选 CAS 树哈希校验。
func (c *SkillController) RestoreSkillSnapshot(sp apitypes.SkillCommandPayload) (apitypes.SkillRestoreSnapshotResult, error) {
	snapID := strings.TrimSpace(sp.SnapshotID)
	if snapID == "" {
		return apitypes.SkillRestoreSnapshotResult{}, fmt.Errorf("snapshot_id is required")
	}

	c.opMu.Lock()
	defer c.opMu.Unlock()

	snap, err := skillclients.GetSnapshot(c.snapshotDir, snapID)
	if err != nil {
		return apitypes.SkillRestoreSnapshotResult{}, err
	}

	// 可选 CAS 预期哈希守卫
	if wantHash := strings.TrimSpace(sp.ExpectedTreeSHA256); wantHash != "" {
		curHash := ""
		if h, herr := skills.HashDir(snap.TargetPath); herr == nil && h != nil {
			curHash = h.TreeSHA256
		}
		if !strings.EqualFold(curHash, wantHash) {
			return apitypes.SkillRestoreSnapshotResult{}, fmt.Errorf("target tree hash changed concurrently: current %q != expected %q", curHash, wantHash)
		}
	}

	if skillSnapshotMatchesDisk(c.snapshotDir, snap) {
		return apitypes.SkillRestoreSnapshotResult{
			OK:                 true,
			RestoredID:         snap.ID,
			SkillSlug:          snap.SkillName,
			TargetPath:         snap.TargetPath,
			AlreadyMatched:     true,
			RestoredTreeSHA256: snap.TreeSHA256,
		}, nil
	}

	env := c.currentEnvelope()
	clientEnv := c.effectiveClientsEnv(env)
	projects := c.projectBindingsFromEnvelope(env)
	restRes, err := skillclients.RestoreSnapshot(clientEnv, c.snapshotDir, snapID, skillclients.RestoreSnapshotOptions{
		Projects: projects,
	})
	if err != nil {
		return apitypes.SkillRestoreSnapshotResult{}, err
	}

	restoredHash := ""
	if !restRes.RemovedTarget {
		if h, herr := skills.HashDir(restRes.TargetPath); herr == nil && h != nil {
			restoredHash = h.TreeSHA256
		}
	}

	c.signalImmediateReport()
	return apitypes.SkillRestoreSnapshotResult{
		OK:                   true,
		RestoredID:           restRes.RestoredID,
		SkillSlug:            restRes.SkillName,
		TargetPath:           restRes.TargetPath,
		PreRestoreSnapshotID: restRes.PreRestoreSnapshotID,
		RemovedTarget:        restRes.RemovedTarget,
		RestoredTreeSHA256:   restoredHash,
	}, nil
}

// lookupSkillGitIPs 供单元测试替换 DNS 解析器，默认使用 net.DefaultResolver.LookupIPAddr。
var lookupSkillGitIPs = func(ctx context.Context, host string) ([]net.IPAddr, error) {
	return net.DefaultResolver.LookupIPAddr(ctx, host)
}

// validateGitRemoteDNS 在调用 git clone / git ls-remote 之前对非字面 IP 域名执行 DNS 预解析，
// 逐一校验所有解析结果 IP，阻断通过自定义域名指向回环、RFC1918 内网或云元数据地址的 DNS 重绑定/SSRF。
func validateGitRemoteDNS(ctx context.Context, rawURL string, allowPrivateNet bool) error {
	u, err := url.Parse(strings.TrimSpace(rawURL))
	if err != nil {
		return err
	}
	scheme := strings.ToLower(strings.TrimSpace(u.Scheme))
	if scheme != "http" && scheme != "https" {
		return nil
	}
	host := strings.TrimSpace(u.Hostname())
	if host == "" || net.ParseIP(host) != nil {
		return nil
	}
	lookupCtx, cancel := context.WithTimeout(ctx, 5*time.Second)
	defer cancel()
	addrs, err := lookupSkillGitIPs(lookupCtx, host)
	if err != nil {
		// 若本机启用了系统代理且目标地址由代理转发，允许仅靠代理远端解析域名，同时保留前述静态 URL/元数据拦截。
		if monitorProxyHandlesURL(resolveMonitorSkillProxy(), u) {
			return nil
		}
		return fmt.Errorf("resolve git host %q: %w", host, err)
	}
	if len(addrs) == 0 {
		return fmt.Errorf("resolve git host %q: no IP addresses returned", host)
	}
	for _, a := range addrs {
		if a.IP == nil {
			continue
		}
		checkURL := "https://" + net.JoinHostPort(a.IP.String(), "443")
		if err := skills.ValidateRemoteFetchURL(checkURL, allowPrivateNet); err != nil {
			return fmt.Errorf("git host %q resolved to blocked IP %s: %w", host, a.IP.String(), err)
		}
	}
	return nil
}

// ---- 辅助函数：安全 Git 调用、仓库技能定位、路径归属校验与 240 KiB 结果体积封顶 ----

func runSafeGitClone(ctx context.Context, repoURL, ref, destDir, authType, secret string) (string, error) {
	gitEnv := buildSafeGitEnv(authType, secret)
	baseGitCfg := []string{
		"-c", "core.hooksPath=/dev/null",
		"-c", "core.symlinks=false",
		"-c", "protocol.file.allow=never",
	}

	isCommitSHA := len(ref) == 40 && isHexString(ref)
	cloneWithDepth := func(shallow bool) ([]byte, error) {
		args := append(append([]string(nil), baseGitCfg...), "clone", "--no-tags")
		if shallow {
			args = append(args, "--depth", "1")
		}
		if ref != "" && !isCommitSHA {
			args = append(args, "--branch", ref)
		}
		args = append(args, "--", repoURL, destDir)
		cmd := exec.CommandContext(ctx, "git", args...)
		cmd.Env = gitEnv
		return cmd.CombinedOutput()
	}

	out, err := cloneWithDepth(true)
	if err != nil && strings.Contains(strings.ToLower(string(out)), "shallow") {
		// 兼容部分不支持浅克隆的内网哑 HTTP Git 镜像，保留全部安全选项回退普通克隆。
		_ = os.RemoveAll(destDir)
		out, err = cloneWithDepth(false)
	}
	if err != nil {
		return "", fmt.Errorf("%w: %s", err, strings.TrimSpace(string(out)))
	}

	if isCommitSHA {
		fetchArgs := append(append([]string(nil), baseGitCfg...), "-C", destDir, "fetch", "--depth", "1", "origin", ref)
		fetchCmd := exec.CommandContext(ctx, "git", fetchArgs...)
		fetchCmd.Env = gitEnv
		if fOut, fErr := fetchCmd.CombinedOutput(); fErr != nil {
			return "", fmt.Errorf("git fetch commit %s: %w: %s", ref, fErr, strings.TrimSpace(string(fOut)))
		}
		coArgs := append(append([]string(nil), baseGitCfg...), "-C", destDir, "checkout", "--detach", "FETCH_HEAD")
		coCmd := exec.CommandContext(ctx, "git", coArgs...)
		coCmd.Env = gitEnv
		if cOut, cErr := coCmd.CombinedOutput(); cErr != nil {
			return "", fmt.Errorf("git checkout commit %s: %w: %s", ref, cErr, strings.TrimSpace(string(cOut)))
		}
	}

	revCmd := exec.CommandContext(ctx, "git", "-C", destDir, "rev-parse", "HEAD")
	revCmd.Env = buildSafeGitEnv("", "")
	revOut, revErr := revCmd.Output()
	if revErr != nil {
		return "", nil
	}
	return strings.TrimSpace(string(revOut)), nil
}

func isHexString(s string) bool {
	if s == "" {
		return false
	}
	for i := 0; i < len(s); i++ {
		c := s[i]
		if !((c >= '0' && c <= '9') || (c >= 'a' && c <= 'f') || (c >= 'A' && c <= 'F')) {
			return false
		}
	}
	return true
}

func runSafeGitLSRemote(ctx context.Context, repoURL, ref, authType, secret string) (string, error) {
	targetRef := strings.TrimSpace(ref)
	if targetRef == "" {
		targetRef = "HEAD"
	}
	if strings.HasPrefix(targetRef, "-") || strings.ContainsAny(targetRef, "\r\n\x00") {
		return "", fmt.Errorf("invalid ref %q", targetRef)
	}
	args := []string{
		"-c", "core.hooksPath=/dev/null",
		"-c", "protocol.file.allow=never",
		"ls-remote",
		"--",
		repoURL,
		targetRef,
	}
	cmd := exec.CommandContext(ctx, "git", args...)
	cmd.Env = buildSafeGitEnv(authType, secret)
	out, err := cmd.CombinedOutput()
	if err != nil {
		return "", fmt.Errorf("%w: %s", err, strings.TrimSpace(string(out)))
	}
	for _, line := range strings.Split(strings.TrimSpace(string(out)), "\n") {
		fields := strings.Fields(line)
		if len(fields) >= 1 && len(fields[0]) >= 7 {
			return fields[0], nil
		}
	}
	return "", nil
}

// resolveSkillSourceSecret 按服务端 BuildSkillSyncEnvelope 约定解析私有源凭据：
// 优先读取内联只写令牌键 "skill_source:<id>"，再回退引用共享密钥库键 src.SecretName。
func resolveSkillSourceSecret(env *apitypes.SkillConfigSyncEnvelope, src apitypes.SkillSource) string {
	if env == nil || env.ResolvedSecrets == nil {
		return ""
	}
	if src.ID != "" {
		if v := strings.TrimSpace(env.ResolvedSecrets["skill_source:"+src.ID]); v != "" {
			return v
		}
	}
	if src.SecretName != "" {
		return strings.TrimSpace(env.ResolvedSecrets[src.SecretName])
	}
	return ""
}

// buildSafeGitEnv 构造禁用交互提示与钩子的安全 Git 环境变量，合并本机系统代理并注入 HTTP Basic 鉴权头（绝不出现在命令行 argv 中）。
func buildSafeGitEnv(authType, secret string) []string {
	rp := resolveMonitorSkillProxy()
	merged := mcp.MergeProcessEnvWithProxy(rp)
	base := make([]string, 0, len(merged)+8)
	for _, kv := range merged {
		upper := strings.ToUpper(kv)
		if strings.HasPrefix(upper, "GIT_CONFIG_") || strings.HasPrefix(upper, "GIT_TERMINAL_PROMPT=") {
			continue
		}
		base = append(base, kv)
	}
	base = append(base, "GIT_TERMINAL_PROMPT=0", "GIT_LFS_SKIP_SMUDGE=1")

	tok := strings.TrimSpace(secret)
	normAuth := strings.ToLower(strings.TrimSpace(authType))
	if tok != "" && normAuth != apitypes.SkillSourceAuthSSH && normAuth != apitypes.SkillSourceAuthNone {
		cred := tok
		if !strings.Contains(cred, ":") {
			cred = "x-access-token:" + tok
		}
		header := "Authorization: Basic " + base64.StdEncoding.EncodeToString([]byte(cred))
		base = append(base,
			"GIT_CONFIG_COUNT=1",
			"GIT_CONFIG_KEY_0=http.extraHeader",
			"GIT_CONFIG_VALUE_0="+header,
		)
	}
	return base
}

func monitorProxyHandlesURL(rp mcp.ResolvedProxy, target *url.URL) bool {
	if !rp.HasProxy() || target == nil {
		return false
	}
	proxyFn := mcp.BuildHTTPProxyFunc(rp)
	pURL, err := proxyFn(&http.Request{URL: target})
	return err == nil && pURL != nil
}

func looksLikeMonitorHTTPArchiveURL(raw string) bool {
	u, err := url.Parse(strings.TrimSpace(raw))
	if err != nil {
		return false
	}
	scheme := strings.ToLower(strings.TrimSpace(u.Scheme))
	if scheme != "http" && scheme != "https" {
		return false
	}
	p := strings.ToLower(strings.TrimSpace(u.Path))
	return strings.HasSuffix(p, ".tar.gz") || strings.HasSuffix(p, ".tgz") || strings.HasSuffix(p, ".zip")
}

func resolveMonitorClawHubDownloadURL(rawURL string) (string, bool) {
	base := strings.TrimSpace(os.Getenv("AGENT_STATUS_CLAWHUB_DOWNLOAD_URL"))
	if base == "" {
		return rawURL, false
	}
	parsedRaw, err := url.Parse(rawURL)
	if err != nil {
		return rawURL, false
	}
	parsedBase, err := url.Parse(base)
	if err != nil {
		return rawURL, false
	}
	parsedBase.RawQuery = parsedRaw.RawQuery
	return parsedBase.String(), true
}

func monitorArchiveHTTPClient(allowPrivateNet bool, timeout time.Duration) *http.Client {
	rp := resolveMonitorSkillProxy()
	proxyFn := mcp.BuildHTTPProxyFunc(rp)
	dialer := &net.Dialer{Timeout: 10 * time.Second}
	transport := &http.Transport{
		Proxy: proxyFn,
		DialContext: func(ctx context.Context, network, addr string) (net.Conn, error) {
			// 若本次拨号目标正是本地代理自身地址，直接连接代理，不再对其做公网 SSRF 校验。
			if rp.HasProxy() && isMonitorProxyDialTarget(rp, addr) {
				return dialer.DialContext(ctx, network, addr)
			}
			host, port, err := net.SplitHostPort(addr)
			if err != nil {
				return nil, err
			}
			ips, err := lookupSkillGitIPs(ctx, host)
			if err != nil {
				return nil, err
			}
			var v4IPs, v6IPs []net.IP
			for _, ipAddr := range ips {
				probeURL := "https://" + net.JoinHostPort(ipAddr.IP.String(), "443")
				if verr := skills.ValidateRemoteFetchURL(probeURL, allowPrivateNet); verr != nil {
					return nil, verr
				}
				if ip4 := ipAddr.IP.To4(); ip4 != nil {
					v4IPs = append(v4IPs, ip4)
				} else {
					v6IPs = append(v6IPs, ipAddr.IP)
				}
			}
			candidates := append(v4IPs, v6IPs...)
			if len(candidates) == 0 {
				return nil, fmt.Errorf("%w: no valid IP resolved for %s", skills.ErrSSRFBlocked, host)
			}
			var lastErr error
			for _, ip := range candidates {
				conn, derr := dialer.DialContext(ctx, network, net.JoinHostPort(ip.String(), port))
				if derr == nil {
					return conn, nil
				}
				lastErr = derr
			}
			return nil, lastErr
		},
	}
	return &http.Client{
		Timeout:   timeout,
		Transport: transport,
		CheckRedirect: func(req *http.Request, via []*http.Request) error {
			if len(via) >= 5 {
				return errors.New("too many redirects")
			}
			return skills.ValidateRemoteFetchURL(req.URL.String(), allowPrivateNet)
		},
	}
}

func isMonitorProxyDialTarget(rp mcp.ResolvedProxy, dialAddr string) bool {
	for _, raw := range []string{rp.HTTPSProxy, rp.HTTPProxy, rp.AllProxy, rp.PrimaryURL} {
		raw = strings.TrimSpace(raw)
		if raw == "" {
			continue
		}
		u, err := url.Parse(raw)
		if err != nil || u.Host == "" {
			continue
		}
		if strings.EqualFold(u.Host, dialAddr) {
			return true
		}
	}
	return false
}

func downloadMonitorSkillArchive(ctx context.Context, rawURL string, allowPrivateNet bool, authType, secret string, maxBytes int64) ([]byte, error) {
	client := monitorArchiveHTTPClient(allowPrivateNet, skillHTTPArchiveTimeout)
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, rawURL, nil)
	if err != nil {
		return nil, err
	}
	req.Header.Set("User-Agent", "agent-status-monitor/1.0")
	tok := strings.TrimSpace(secret)
	normAuth := strings.ToLower(strings.TrimSpace(authType))
	if tok != "" && normAuth != apitypes.SkillSourceAuthSSH && normAuth != apitypes.SkillSourceAuthNone {
		cred := tok
		if !strings.Contains(cred, ":") {
			cred = "x-access-token:" + tok
		}
		req.Header.Set("Authorization", "Basic "+base64.StdEncoding.EncodeToString([]byte(cred)))
	}
	resp, err := client.Do(req)
	if err != nil {
		return nil, err
	}
	defer resp.Body.Close()
	if resp.StatusCode == http.StatusNotFound {
		return nil, fmt.Errorf("%w: upstream archive returned HTTP 404", errMonitorUpstreamArchiveNotFound)
	}
	if resp.StatusCode != http.StatusOK {
		return nil, fmt.Errorf("upstream archive returned HTTP %d", resp.StatusCode)
	}
	data, err := io.ReadAll(io.LimitReader(resp.Body, maxBytes+1))
	if err != nil {
		return nil, err
	}
	if int64(len(data)) > maxBytes {
		return nil, fmt.Errorf("%w: exceeds %d bytes", skills.ErrArchiveTooLarge, maxBytes)
	}
	return data, nil
}

func resolveMonitorClawHubFederatedSpec(ctx context.Context, owner, slug string) string {
	base := strings.TrimSpace(os.Getenv("AGENT_STATUS_CLAWHUB_SEARCH_URL"))
	if base == "" {
		base = monitorClawHubSearchBaseURL
	}
	u, err := url.Parse(base)
	if err != nil {
		return ""
	}
	q := u.Query()
	q.Set("q", strings.TrimSpace(owner+" "+slug))
	q.Set("limit", "8")
	u.RawQuery = q.Encode()

	client := monitorArchiveHTTPClient(strings.TrimSpace(os.Getenv("AGENT_STATUS_CLAWHUB_SEARCH_URL")) != "", 8*time.Second)
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, u.String(), nil)
	if err != nil {
		return ""
	}
	req.Header.Set("Accept", "application/json")
	req.Header.Set("User-Agent", "agent-status-monitor/1.0")
	resp, err := client.Do(req)
	if err != nil {
		return ""
	}
	defer resp.Body.Close()
	if resp.StatusCode < 200 || resp.StatusCode >= 300 {
		return ""
	}
	raw, err := io.ReadAll(io.LimitReader(resp.Body, 1<<20))
	if err != nil {
		return ""
	}
	var env map[string]any
	if err := json.Unmarshal(raw, &env); err != nil {
		return ""
	}
	var items []any
	for _, k := range []string{"results", "skills", "items", "data"} {
		if arr, ok := env[k].([]any); ok {
			items = arr
			break
		}
	}
	wantOwner := strings.ToLower(strings.TrimSpace(owner))
	wantSlug := strings.ToLower(strings.TrimSpace(slug))
	for _, elem := range items {
		obj, ok := elem.(map[string]any)
		if !ok {
			continue
		}
		itemSlug := strings.ToLower(strings.TrimSpace(monitorMapStr(obj, "slug", "id", "name")))
		if itemSlug != wantSlug {
			continue
		}
		sidObj, _ := obj["sourceIdentity"].(map[string]any)
		installObj, _ := obj["install"].(map[string]any)
		itemOwner := strings.ToLower(strings.TrimSpace(monitorMapStr(obj, "owner", "author", "handle", "ownerHandle")))
		if itemOwner == "" && sidObj != nil {
			itemOwner = strings.ToLower(strings.TrimSpace(monitorMapStr(sidObj, "owner")))
		}
		if wantOwner != "" && itemOwner != "" && itemOwner != wantOwner {
			continue
		}
		repo := strings.TrimSpace(monitorMapStr(obj, "repo", "repository", "github"))
		if repo == "" && sidObj != nil {
			o := strings.TrimSpace(monitorMapStr(sidObj, "owner"))
			r := strings.TrimSpace(monitorMapStr(sidObj, "repo"))
			if o != "" && r != "" {
				repo = o + "/" + r
			}
		}
		spec := strings.TrimSpace(monitorMapStr(obj, "install_spec", "installSpec"))
		if spec == "" && repo != "" && itemSlug != "" {
			spec = repo + "@" + itemSlug
		}
		if spec == "" && installObj != nil {
			spec = strings.TrimSpace(monitorMapStr(installObj, "sourceUrl", "source_url"))
		}
		if spec != "" {
			if p, perr := skills.ParseSourceInput(spec); perr == nil && p.MarketName != apitypes.SkillMarketClawHub {
				return spec
			}
		}
	}
	return ""
}

func monitorMapStr(m map[string]any, keys ...string) string {
	for _, k := range keys {
		if v, ok := m[k]; ok {
			if s, ok := v.(string); ok && strings.TrimSpace(s) != "" {
				return strings.TrimSpace(s)
			}
		}
	}
	return ""
}

func findMonitorSkillMDInDir(dir string) (string, bool) {
	exact := filepath.Join(dir, skillclients.SkillMarkdownFilename)
	if info, err := os.Stat(exact); err == nil && !info.IsDir() {
		return exact, true
	}
	entries, err := os.ReadDir(dir)
	if err != nil {
		return "", false
	}
	for _, ent := range entries {
		if ent.IsDir() {
			continue
		}
		if strings.EqualFold(ent.Name(), skillclients.SkillMarkdownFilename) {
			return filepath.Join(dir, ent.Name()), true
		}
	}
	return "", false
}

func resolveMonitorUnpackedSkillRoot(tmpDir string) (skillDir string, wrapperHint string, ok bool) {
	if _, found := findMonitorSkillMDInDir(tmpDir); found {
		return tmpDir, "", true
	}
	entries, err := os.ReadDir(tmpDir)
	if err != nil {
		return "", "", false
	}
	var candidateDirs []string
	for _, ent := range entries {
		name := ent.Name()
		if skills.ShouldExcludeEntryName(name) || strings.EqualFold(name, "__MACOSX") {
			continue
		}
		if !ent.IsDir() {
			return "", "", false
		}
		candidateDirs = append(candidateDirs, name)
	}
	if len(candidateDirs) == 1 {
		sub := filepath.Join(tmpDir, candidateDirs[0])
		if _, found := findMonitorSkillMDInDir(sub); found {
			return sub, candidateDirs[0], true
		}
	}
	return "", "", false
}

func redactSecret(raw, secret string) string {
	s := strings.TrimSpace(secret)
	if len(s) < 4 {
		return raw
	}
	return strings.ReplaceAll(raw, s, "***")
}

func locateSkillDirInRepo(repoDir, subpath, selector string) (skillDir string, relSubpath string, availablePaths []string, err error) {
	if sp := strings.Trim(strings.ReplaceAll(strings.TrimSpace(subpath), "\\", "/"), "/"); sp != "" {
		cand := filepath.Join(repoDir, filepath.FromSlash(sp))
		if _, verr := skillclients.ValidateContainedPath(repoDir, cand); verr != nil {
			return "", "", nil, fmt.Errorf("invalid subpath %q: %w", subpath, verr)
		}
		if st, serr := os.Stat(filepath.Join(cand, skillclients.SkillMarkdownFilename)); serr != nil || st.IsDir() {
			return "", "", nil, fmt.Errorf("SKILL.md not found at subpath %q", sp)
		}
		return cand, sp, []string{sp}, nil
	}

	// 枚举仓库内全部包含 SKILL.md 的目录（跳过 .git 与过深目录）
	var found []string
	var walk func(cur, rel string, depth int)
	walk = func(cur, rel string, depth int) {
		if depth > 5 {
			return
		}
		if st, serr := os.Stat(filepath.Join(cur, skillclients.SkillMarkdownFilename)); serr == nil && !st.IsDir() {
			found = append(found, rel)
			return
		}
		entries, rerr := os.ReadDir(cur)
		if rerr != nil {
			return
		}
		sort.Slice(entries, func(i, j int) bool { return entries[i].Name() < entries[j].Name() })
		for _, ent := range entries {
			name := ent.Name()
			if name == "" || strings.HasPrefix(name, ".") || skills.ShouldExcludeEntryName(name) {
				continue
			}
			if !ent.IsDir() {
				continue
			}
			nextRel := name
			if rel != "" {
				nextRel = rel + "/" + name
			}
			walk(filepath.Join(cur, name), nextRel, depth+1)
		}
	}
	walk(repoDir, "", 0)

	if len(found) == 0 {
		return "", "", nil, fmt.Errorf("no SKILL.md found in repository")
	}

	if sel := strings.TrimSpace(selector); sel != "" {
		lowSel := strings.ToLower(sel)
		for _, rel := range found {
			cand := repoDir
			if rel != "" {
				cand = filepath.Join(repoDir, filepath.FromSlash(rel))
			}
			if strings.EqualFold(rel, sel) || strings.EqualFold(filepath.Base(cand), sel) {
				return cand, rel, found, nil
			}
			if parsed, perr := skills.ParseSkillFile(filepath.Join(cand, skillclients.SkillMarkdownFilename)); perr == nil && parsed != nil {
				if strings.ToLower(strings.TrimSpace(parsed.Frontmatter.Name)) == lowSel {
					return cand, rel, found, nil
				}
			}
		}
		return "", "", found, fmt.Errorf("skill selector %q not found in repository (available: %s)", sel, strings.Join(found, ", "))
	}

	if len(found) == 1 {
		rel := found[0]
		if rel == "" {
			return repoDir, "", found, nil
		}
		return filepath.Join(repoDir, filepath.FromSlash(rel)), rel, found, nil
	}
	return "", "", found, nil
}

func deriveSuggestedSlug(fmName, relSubpath, selector, repo string) string {
	for _, cand := range []string{fmName, selector, filepath.Base(strings.TrimSpace(relSubpath)), repo} {
		c := strings.TrimSpace(cand)
		if c == "" || c == "." || c == "/" {
			continue
		}
		s := sanitizeSlugCandidate(c)
		if apitypes.ValidSkillSlug(s) {
			return s
		}
	}
	return "imported-skill"
}

// validateImportSourcePath 校验待导入技能源目录的安全性：
// - 常规目录要求严格位于匹配的白名单根目录下；
// - 若顶层条目本身是用户设置的符号链接（如指向另一代理或用户家目录下的技能目录），
//   先校验父目录无穿越，再解析真实目标并限制其必须位于白名单代理目录、中央库或用户家目录内。
func validateImportSourcePath(
	clientEnv skillclients.Env,
	matchedRoot skillclients.SkillTargetRoot,
	srcPath string,
	storeDir string,
	allTargets []skillclients.SkillTargetRoot,
) (string, error) {
	if _, err := skillclients.ValidateContainedPath(matchedRoot.Path, srcPath); err == nil {
		return srcPath, nil
	}
	parentDir := filepath.Dir(srcPath)
	if filepath.Clean(parentDir) != filepath.Clean(matchedRoot.Path) {
		if _, err := skillclients.ValidateContainedPath(matchedRoot.Path, parentDir); err != nil {
			return "", err
		}
	}
	lst, err := os.Lstat(srcPath)
	if err != nil {
		return "", err
	}
	if lst.Mode()&os.ModeSymlink == 0 {
		return skillclients.ValidateContainedPath(matchedRoot.Path, srcPath)
	}
	realPath, err := filepath.EvalSymlinks(srcPath)
	if err != nil {
		return "", err
	}
	st, err := os.Stat(realPath)
	if err != nil {
		return "", err
	}
	if !st.IsDir() {
		return "", fmt.Errorf("symlink source target %q is not a directory", realPath)
	}
	allowedRoots := make([]string, 0, len(allTargets)+2)
	if strings.TrimSpace(storeDir) != "" {
		allowedRoots = append(allowedRoots, storeDir)
	}
	if strings.TrimSpace(clientEnv.HomeDir) != "" {
		allowedRoots = append(allowedRoots, clientEnv.HomeDir)
	}
	for _, t := range allTargets {
		if strings.TrimSpace(t.Path) != "" {
			allowedRoots = append(allowedRoots, t.Path)
		}
	}
	for _, base := range allowedRoots {
		if _, cerr := skillclients.ValidateContainedPath(base, realPath); cerr == nil {
			return realPath, nil
		}
	}
	return "", fmt.Errorf("symlink target %q escapes allowed user directories", realPath)
}

func collectUniqueRelinkPaths(primary string, extra []string) []string {
	out := make([]string, 0, 1+len(extra))
	seen := make(map[string]bool, 1+len(extra))
	add := func(raw string) {
		p := strings.TrimSpace(raw)
		if p == "" {
			return
		}
		clean := filepath.Clean(p)
		if seen[clean] {
			return
		}
		seen[clean] = true
		out = append(out, p)
	}
	add(primary)
	for _, e := range extra {
		add(e)
	}
	return out
}

func marshalBoundedImportResult(res apitypes.SkillImportCommitResult) (string, error) {
	raw, err := json.Marshal(res)
	if err != nil {
		return "", err
	}
	if len(raw) <= skillCommandMaxResultBytes {
		return string(raw), nil
	}
	trimmed := res
	trimmed.Warnings = nil
	if len(trimmed.Items) > 200 {
		trimmed.Items = trimmed.Items[:200]
	}
	for i := range trimmed.Items {
		trimmed.Items[i].Warnings = nil
	}
	raw, err = json.Marshal(trimmed)
	return string(raw), err
}

// isQingyaOnlyStubTarget 判断一个未在受管清单内的原生目标目录是否仅由旧版轻芽自动创建（无任何代理自身配置文件）：
// 当父目录仅包含 skills 子目录，且 skills 目录内存在条目并全部为轻芽受管软链/受管副本时返回 true。
func isQingyaOnlyStubTarget(tgt skillclients.SkillTargetRoot, storeDir string) bool {
	if tgt.Origin != skillclients.OriginNative || tgt.Universal {
		return false
	}
	skillsDir := filepath.Clean(strings.TrimSpace(tgt.Path))
	if skillsDir == "" || strings.ToLower(filepath.Base(skillsDir)) != "skills" {
		return false
	}
	parentDir := filepath.Dir(skillsDir)
	parentEntries, err := os.ReadDir(parentDir)
	if err != nil || len(parentEntries) != 1 {
		return false
	}
	if !strings.EqualFold(parentEntries[0].Name(), filepath.Base(skillsDir)) {
		return false
	}
	discovered, err := skillclients.ScanSkillsInRoot(tgt, storeDir)
	if err != nil || len(discovered) == 0 {
		return false
	}
	for _, d := range discovered {
		if !d.Managed {
			return false
		}
	}
	return true
}

func findContainingTargetRoot(candidatePath string, targets []skillclients.SkillTargetRoot) *skillclients.SkillTargetRoot {
	trimmed := strings.TrimSpace(candidatePath)
	if trimmed == "" {
		return nil
	}
	absCand, err := filepath.Abs(trimmed)
	if err != nil {
		return nil
	}
	for i := range targets {
		t := &targets[i]
		absRoot, err := filepath.Abs(t.Path)
		if err != nil {
			continue
		}
		rel, err := filepath.Rel(absRoot, absCand)
		if err != nil || rel == "." || rel == ".." || strings.HasPrefix(rel, ".."+string(filepath.Separator)) {
			continue
		}
		return t
	}
	return nil
}

func makeStableCandidateID(clientID, targetKey, sourcePath string) string {
	h := sha256.Sum256([]byte(clientID + "\x00" + targetKey + "\x00" + sourcePath))
	return "cand_" + hex.EncodeToString(h[:8])
}

func mapSnapshotKindToAPI(kind string) string {
	switch kind {
	case skillclients.SnapshotKindBeforeReplace:
		return apitypes.SkillSnapshotKindOverwrite
	case skillclients.SnapshotKindBeforeRemove:
		return apitypes.SkillSnapshotKindRemove
	case skillclients.SnapshotKindPreRestore:
		return apitypes.SkillSnapshotKindPreRestore
	default:
		return apitypes.SkillSnapshotKindApply
	}
}

func skillSnapshotMatchesDisk(snapshotDir string, snap skillclients.SkillSnapshot) bool {
	lst, err := os.Lstat(snap.TargetPath)
	if err != nil {
		return !snap.ExistedBefore && os.IsNotExist(err)
	}
	if !snap.ExistedBefore {
		return false
	}
	if snap.WasSymlink {
		if lst.Mode()&os.ModeSymlink == 0 {
			return false
		}
		lt, rerr := os.Readlink(snap.TargetPath)
		return rerr == nil && lt == snap.SymlinkTarget
	}
	if !lst.IsDir() {
		return false
	}
	if snap.BackupRelDir == "" {
		return false
	}
	payloadDir := filepath.Join(snapshotDir, filepath.FromSlash(snap.BackupRelDir), "payload")
	if _, err := skillclients.ValidateContainedPath(snapshotDir, payloadDir); err != nil {
		return false
	}
	snapHash, serr := skills.HashDir(payloadDir)
	if serr != nil || snapHash == nil {
		return false
	}
	curHash, cerr := skills.HashDir(snap.TargetPath)
	return cerr == nil && curHash != nil && curHash.TreeSHA256 == snapHash.TreeSHA256
}

func marshalBoundedScanResult(res apitypes.SkillScanResult) (string, error) {
	raw, err := json.Marshal(res)
	if err != nil {
		return "", err
	}
	if len(raw) <= skillCommandMaxResultBytes {
		return string(raw), nil
	}
	// 超出 240 KiB 时先裁剪候选审计明细片段与客户端展开列表，确保绝不触发 256 KiB 半截 JSON 破坏。
	trimmed := res
	trimmed.Candidates = append([]apitypes.SkillScanCandidate(nil), res.Candidates...)
	for i := range trimmed.Candidates {
		trimmed.Candidates[i].Audit.Findings = nil
		trimmed.Candidates[i].Description, _ = boundUTF8Text(trimmed.Candidates[i].Description, 256)
	}
	trimmed.Clients = append([]apitypes.SkillClientStatus(nil), res.Clients...)
	for i := range trimmed.Clients {
		trimmed.Clients[i].DeployedSkills = nil
	}
	raw, err = json.Marshal(trimmed)
	if err != nil {
		return "", err
	}
	if len(raw) <= skillCommandMaxResultBytes {
		return string(raw), nil
	}
	trimmed.DuplicateGroups = nil
	if len(trimmed.Candidates) > 100 {
		trimmed.Candidates = trimmed.Candidates[:100]
	}
	raw, err = json.Marshal(trimmed)
	return string(raw), err
}

func marshalBoundedApplyResult(res apitypes.SkillPreviewApplyResult) (string, error) {
	raw, err := json.Marshal(res)
	if err != nil {
		return "", err
	}
	if len(raw) <= skillCommandMaxResultBytes {
		return string(raw), nil
	}
	trimmed := res
	if len(trimmed.Actions) > 200 {
		trimmed.Actions = trimmed.Actions[:200]
	}
	raw, err = json.Marshal(trimmed)
	return string(raw), err
}

func marshalBoundedFetchResult(res apitypes.SkillFetchSourceResult) (string, error) {
	raw, err := json.Marshal(res)
	if err != nil {
		return "", err
	}
	if len(raw) <= skillCommandMaxResultBytes {
		return string(raw), nil
	}
	trimmed := res
	trimmed.Preview.MarkdownBody, _ = boundUTF8Text(trimmed.Preview.MarkdownBody, 16*1024)
	trimmed.Preview.Truncated = true
	if len(trimmed.Preview.Bundle.Files) > 200 {
		trimmed.Preview.Bundle.Files = trimmed.Preview.Bundle.Files[:200]
	}
	raw, err = json.Marshal(trimmed)
	if err != nil {
		return "", err
	}
	if len(raw) <= skillCommandMaxResultBytes {
		return string(raw), nil
	}
	if len(trimmed.Preview.Audit.Findings) > 50 {
		trimmed.Preview.Audit.Findings = trimmed.Preview.Audit.Findings[:50]
	}
	raw, err = json.Marshal(trimmed)
	return string(raw), err
}
