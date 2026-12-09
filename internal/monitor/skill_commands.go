package monitor

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"io"
	"net"
	"net/url"
	"os"
	"os/exec"
	"path/filepath"
	"sort"
	"strings"
	"time"
	"unicode/utf8"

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
		if hasPayload {
			includeOrca = sp.IncludeOrca
			includeWSL = sp.IncludeWSL
			includeProjects = sp.IncludeProjectSkills
			// 若前端仅传空对象 {}，默认开启全量安全扫描
			if !includeOrca && !includeWSL && !includeProjects {
				includeOrca = true
				includeWSL = true
				includeProjects = true
			}
		}
		res, err := c.ScanLocalSkills(ctx, includeOrca, includeWSL, includeProjects)
		if err != nil {
			return "", fmt.Errorf("scan skills: %w", err)
		}
		return marshalBoundedScanResult(res)

	case apitypes.CommandTypeSkillImportCommit:
		res, err := c.ImportCommit(ctx, cmd.ID, sp)
		if err != nil {
			return "", err
		}
		return marshalCompactJSON(res)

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

// ScanLocalSkills 只读扫描本机全部编码代理（含 Orca 多账号、WSL 与已注册逻辑项目），
// 按 slug + tree_sha256 计算重复副本分组与冲突清单，绝不修改任何目标目录或 .gitignore。
func (c *SkillController) ScanLocalSkills(
	ctx context.Context,
	includeOrca bool,
	includeWSL bool,
	includeProjects bool,
) (apitypes.SkillScanResult, error) {
	if c == nil {
		return apitypes.SkillScanResult{}, fmt.Errorf("skill controller not initialized")
	}
	_ = ctx

	env := c.currentEnvelope()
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

	hubSlugs := make(map[string]bool)
	if env != nil {
		for _, rec := range env.Skills {
			hubSlugs[rec.Slug] = true
		}
	}
	for _, local := range c.ListLocalStoreSkills() {
		hubSlugs[local.Slug] = true
	}

	clientsOut := make([]apitypes.SkillClientStatus, 0)
	candidates := make([]apitypes.SkillScanCandidate, 0)
	conflicts := make([]apitypes.SkillConflict, 0)
	seenCand := make(map[string]bool)

	for _, tgt := range report.AllTargets {
		if !tgt.Installed && !tgt.Exists {
			continue
		}
		cs := c.inspectClientTargetStatus(clientEnv, tgt, env, ledger, 0)
		discovered, derr := skillclients.ScanSkillsInRoot(tgt, c.storeDir)
		if derr == nil {
			tk := skillTargetKey(tgt)
			refID := skillTargetRefID(tgt)
			for _, d := range discovered {
				dedupeKey := tgt.ClientID + "\x00" + tk + "\x00" + d.Path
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

				candID := makeStableCandidateID(tgt.ClientID, tk, d.Path)
				cand := apitypes.SkillScanCandidate{
					ID:            candID,
					Slug:          slug,
					Name:          name,
					Description:   description,
					ClientID:      tgt.ClientID,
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
						ClientID:        tgt.ClientID,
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
		clientsOut = append(clientsOut, cs)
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
		Candidates:      candidates,
		DuplicateGroups: dupGroups,
		Conflicts:       conflicts,
		ScannedAt:       time.Now().UTC(),
	}, nil
}

// ImportCommit 将扫描向导中确认选中的本地技能安全打包写入中央库、上传归档并提交服务端记录，可选回链原代理目录。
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

	res := apitypes.SkillImportCommitResult{OK: true}
	commitItems := make([]apitypes.SkillImportCommitItem, 0, len(sp.Imports))
	type relinkTask struct {
		sel        apitypes.SkillImportSelection
		centralDir string
		bundleSHA  string
		sourceRoot *skillclients.SkillTargetRoot
	}
	var relinkTasks []relinkTask

	c.reportCommandProgress(cmdID, apitypes.CommandStageAuditing, "正在审计并打包待导入的本地技能", 20, 60)

	for _, sel := range sp.Imports {
		slug := strings.TrimSpace(sel.Slug)
		if !apitypes.ValidSkillSlug(slug) {
			res.Skipped++
			res.Warnings = append(res.Warnings, fmt.Sprintf("invalid slug %q skipped", sel.Slug))
			continue
		}
		srcPath := strings.TrimSpace(sel.SourcePath)
		matchedRoot := findContainingTargetRoot(srcPath, report.AllTargets)
		if matchedRoot == nil {
			res.Skipped++
			res.Warnings = append(res.Warnings, fmt.Sprintf("source_path %q is outside whitelisted skill roots", srcPath))
			continue
		}
		if _, err := skillclients.ValidateContainedPath(matchedRoot.Path, srcPath); err != nil {
			res.Skipped++
			res.Warnings = append(res.Warnings, fmt.Sprintf("unsafe source_path %q: %v", srcPath, err))
			continue
		}

		skillMDPath := filepath.Join(srcPath, skillclients.SkillMarkdownFilename)
		parsed, err := skills.ParseSkillFile(skillMDPath)
		if err != nil {
			res.Skipped++
			res.Warnings = append(res.Warnings, fmt.Sprintf("read SKILL.md for %q failed: %v", slug, err))
			continue
		}
		auditSum, err := skills.AuditDir(srcPath)
		if err != nil {
			res.Skipped++
			res.Warnings = append(res.Warnings, fmt.Sprintf("audit %q failed: %v", slug, err))
			continue
		}
		if auditSum.BlockedByDefault && !sel.AllowHighRisk {
			res.Skipped++
			res.Warnings = append(res.Warnings, fmt.Sprintf("skill %q blocked by high-risk static audit (requires allow_high_risk)", slug))
			continue
		}

		tarBytes, meta, err := skills.PackTarGzBytes(srcPath, &bundleOpts)
		if err != nil {
			res.Skipped++
			res.Warnings = append(res.Warnings, fmt.Sprintf("pack %q failed: %v", slug, err))
			continue
		}

		// 安全解包落盘至本地中央库 <storeDir>/<slug>/，确保绝不带入越界软链或 .git 等排除项。
		if err := os.MkdirAll(c.storeDir, 0o755); err != nil {
			return res, err
		}
		centralDir := filepath.Join(c.storeDir, slug)
		stagedDir := filepath.Join(c.storeDir, fmt.Sprintf(".%s.import.%d", slug, time.Now().UnixNano()))
		if _, err := skills.UnpackTarGz(bytes.NewReader(tarBytes), stagedDir, &bundleOpts); err != nil {
			_ = os.RemoveAll(stagedDir)
			res.Skipped++
			res.Warnings = append(res.Warnings, fmt.Sprintf("stage central copy for %q failed: %v", slug, err))
			continue
		}
		if err := atomicSwapDirectory(stagedDir, centralDir); err != nil {
			_ = os.RemoveAll(stagedDir)
			res.Skipped++
			res.Warnings = append(res.Warnings, fmt.Sprintf("install central copy for %q failed: %v", slug, err))
			continue
		}

		scope := strings.ToLower(strings.TrimSpace(sel.Scope))
		if !apitypes.ValidSkillScope(scope) {
			scope = apitypes.SkillScopeGlobal
		}

		// 非 device_local 技能上传内容寻址归档包供跨设备复用同步。
		if c.rep != nil && c.cfg != nil && strings.TrimSpace(c.cfg.ServerURL) != "" && scope != apitypes.SkillScopeDeviceLocal {
			if _, err := c.rep.UploadSkillBundle(ctx, meta.SHA256, tarBytes); err != nil {
				res.Skipped++
				res.Warnings = append(res.Warnings, fmt.Sprintf("upload bundle for %q failed: %v", slug, c.redactText(err.Error())))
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

		rec := apitypes.SkillRecord{
			ID:            slug,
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
		for _, cid := range targetClients {
			canon := strings.TrimSpace(cid)
			if resolved, ok := skillclients.ResolveClientID(canon); ok {
				canon = resolved
			}
			if canon == "" {
				continue
			}
			aScope := apitypes.SkillScopeGlobal
			projID := ""
			if scope == apitypes.SkillScopeProject {
				aScope = apitypes.SkillScopeProject
				projID = strings.TrimSpace(sel.ProjectID)
			}
			assigns = append(assigns, apitypes.SkillAssignment{
				SkillID:   rec.ID,
				MachineID: c.machineID(),
				ClientID:  canon,
				Scope:     aScope,
				ProjectID: projID,
				Enabled:   true,
			})
		}

		commitItems = append(commitItems, apitypes.SkillImportCommitItem{
			Record:       rec,
			Assignments:  assigns,
			Overwrite:    sel.Overwrite,
			BundleSHA256: meta.SHA256,
		})
		res.Imported++
		res.ImportedIDs = append(res.ImportedIDs, rec.ID)

		if sel.RelinkSources {
			relinkTasks = append(relinkTasks, relinkTask{
				sel:        sel,
				centralDir: centralDir,
				bundleSHA:  meta.SHA256,
				sourceRoot: matchedRoot,
			})
		}
	}

	// 提交元数据记录到中心服务端
	if len(commitItems) > 0 && c.rep != nil && c.cfg != nil && strings.TrimSpace(c.cfg.ServerURL) != "" {
		c.reportCommandProgress(cmdID, apitypes.CommandStageSyncing, "正在提交技能元数据至中心服务端", 70, 60)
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
		res.ConfigVersion = commitResp.ConfigVersion
		if len(commitResp.ImportedIDs) > 0 {
			res.ImportedIDs = commitResp.ImportedIDs
		}
		res.Warnings = append(res.Warnings, commitResp.Warnings...)
	} else {
		res.Created = res.Imported
	}

	// 可选将原散落代理副本安全收口回链到中央库（先拍滚动快照再替换）
	for _, rt := range relinkTasks {
		if rt.sourceRoot == nil || rt.sourceRoot.Origin == skillclients.OriginProject {
			continue
		}
		spec, _ := skillclients.LookupSpec(clientEnv, rt.sourceRoot.ClientID)
		_, _ = skillclients.CreateSnapshot(clientEnv, c.snapshotDir, skillclients.SnapshotRequest{
			ClientID:  rt.sourceRoot.ClientID,
			RootPath:  rt.sourceRoot.Path,
			SkillName: rt.sel.Slug,
			Reason:    "relink_after_import",
			Kind:      skillclients.SnapshotKindBeforeReplace,
			Projects:  projects,
		})
		desiredMode := string(skillclients.EffectiveDeployMode(spec, rt.sourceRoot.Scope, rt.sourceRoot.CrossBoundary, ""))
		tk := skillTargetKey(*rt.sourceRoot)
		refID := skillTargetRefID(*rt.sourceRoot)
		targetPath := filepath.Join(rt.sourceRoot.Path, rt.sel.Slug)
		unlock := skillclients.AcquirePathLock(targetPath, clientEnv.EffectiveGOOS())
		depRes, derr := skills.ApplyDeploy(skills.DeployRequest{
			SkillID:         rt.sel.Slug,
			SkillSlug:       rt.sel.Slug,
			ClientID:        rt.sourceRoot.ClientID,
			TargetKey:       tk,
			RefID:           refID,
			SkillsParentDir: rt.sourceRoot.Path,
			CentralSkillDir: rt.centralDir,
			DeployMode:      desiredMode,
			CrossBoundary:   rt.sourceRoot.CrossBoundary,
			BundleSHA256:    rt.bundleSHA,
			ForceOverwrite:  true,
		}, ledger)
		unlock()
		if derr == nil && depRes != nil && depRes.Applied {
			res.Relinked++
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

	var settings apitypes.SkillSettings
	if env != nil {
		settings = env.Settings
	} else {
		settings = apitypes.DefaultSkillSettings()
	}
	bundleOpts := bundleOptionsFromSettings(settings)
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

// buildSafeGitEnv 构造禁用交互提示与钩子的安全 Git 环境变量，并通过 GIT_CONFIG_* 注入与服务端一致的 HTTP Basic 鉴权头（绝不出现在命令行 argv 中）。
func buildSafeGitEnv(authType, secret string) []string {
	base := make([]string, 0, len(os.Environ())+8)
	for _, kv := range os.Environ() {
		if strings.HasPrefix(kv, "GIT_CONFIG_") || strings.HasPrefix(kv, "GIT_TERMINAL_PROMPT=") {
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
